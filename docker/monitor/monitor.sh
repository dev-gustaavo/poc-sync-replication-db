#!/bin/bash
# Monitor de failover (caseiro, ponto unico de falha — ver README).
# Loop: descobre o primary; se sumiu por FAIL_THRESHOLD checagens seguidas, promove o standby
# com maior LSN recebido, reaponta os demais e reconfigura a replicacao sincrona.
#
# FENCING=on liga a protecao contra split-brain:
#  - antes de promover, desliga (STONITH) todo no que nao responde;
#  - se aparecerem 2 primaries, desliga o de menor timeline.
# FENCING=off (padrao): so detecta e loga, para estudar o split-brain.
set -uo pipefail

source /usr/local/bin/common.sh

INTERVAL="${INTERVAL:-2}"
FAIL_THRESHOLD="${FAIL_THRESHOLD:-3}"
FENCING="${FENCING:-off}"
DOCKER_SOCK="${DOCKER_SOCK:-/var/run/docker.sock}"

log() { echo "[monitor $(date +%T)] $*"; }

# fence <host>: STONITH. Para o container pela API do Docker (por fora do no, sem depender dele).
# 204 = parado agora, 304 = ja estava parado, 404 = container nem existe: nos tres casos ele nao escreve.
# O volume (dados) permanece; o no so volta se alguem der start — e o entrypoint o reclona.
fence() {
    local host="$1" code
    code=$(curl -s -o /dev/null -w '%{http_code}' --unix-socket "$DOCKER_SOCK" \
        -X POST "http://localhost/containers/${host}/stop?t=0")
    case "$code" in
        204|304|404)
            log "STONITH: $host desligado (http $code)"
            return 0
            ;;
        *)
            log "STONITH FALHOU em $host (http $code)"
            return 1
            ;;
    esac
}

# resolve_split_brain <primaries...>: vencedor = maior timeline (empate: o primary anterior).
resolve_split_brain() {
    local winner="" best_tl=-1 h tl
    for h in "$@"; do
        tl=$(timeline_of "$h")
        tl="${tl:-0}"
        log "split-brain: $h timeline=$tl"
        if [ "$tl" -gt "$best_tl" ] || { [ "$tl" -eq "$best_tl" ] && [ "$h" = "$current" ]; }; then
            winner="$h"
            best_tl="$tl"
        fi
    done
    log "FENCING: vencedor = $winner; desligando os demais (dados exclusivos deles ficam no volume ate o reclone)"
    for h in "$@"; do
        [ "$h" = "$winner" ] && continue
        fence "$h"
    done
    current="$winner"
}

# repoint <standby> <novo_primary>: troca host do primary_conninfo (recarrega, sem restart).
repoint() {
    local standby="$1" primary="$2" old new
    old=$(node_query "$standby" "SHOW primary_conninfo") || return 1
    new=$(echo "$old" | sed -E "s/host=[^ ]+/host=${primary}/")
    node_query "$standby" "ALTER SYSTEM SET primary_conninfo = '${new}'" >/dev/null || return 1
    node_query "$standby" "SELECT pg_reload_conf()" >/dev/null
    log "$standby agora segue $primary"
}

failover() {
    local h lsn streaming best="" best_lsn=-1
    local standbys=()

    for h in $PEERS; do
        [ "$(role_of "$h")" = "standby" ] || continue
        standbys+=("$h")
        # Algum standby ainda recebe WAL? Entao o primary esta vivo (so o monitor nao o enxerga).
        streaming=$(node_query "$h" "SELECT count(*) FROM pg_stat_wal_receiver WHERE status = 'streaming'")
        if [ "${streaming:-0}" -gt 0 ]; then
            log "$h ainda esta em streaming -> primary vivo para os standbys, failover ABORTADO"
            return 1
        fi
        lsn=$(node_query "$h" "SELECT COALESCE(pg_wal_lsn_diff(pg_last_wal_receive_lsn(), '0/0'), 0)::bigint")
        lsn="${lsn:-0}"
        log "candidato $h lsn=$lsn"
        if [ "$lsn" -gt "$best_lsn" ]; then
            best="$h"
            best_lsn="$lsn"
        fi
    done

    if [ -z "$best" ]; then
        log "nenhum standby disponivel, impossivel promover"
        return 1
    fi

    if [ "$FENCING" = "on" ]; then
        # STONITH antes da promocao: segurança > disponibilidade (se nao der para desligar, nao promove).
        for h in $PEERS; do
            [ "$(role_of "$h")" = "down" ] || continue
            fence "$h" || { log "fencing falhou: failover ABORTADO"; return 1; }
        done
    fi

    log "FAILOVER: promovendo $best (maior LSN recebido)"
    node_query "$best" "SELECT pg_promote(true, 30)" >/dev/null
    if [ "$(role_of "$best")" != "primary" ]; then
        log "promocao de $best falhou"
        return 1
    fi

    # Reaponta os demais e coleta application_name deles para a lista sincrona.
    local names=() app other
    for other in "${standbys[@]}"; do
        [ "$other" = "$best" ] && continue
        app=$(node_query "$other" "SHOW primary_conninfo" | sed -nE 's/.*application_name=([^ ]+).*/\1/p')
        repoint "$other" "$best" && [ -n "$app" ] && names+=("$app")
    done

    # O postgresql.conf herdado diz FIRST 3 (f1,f2,f3): com o leader morto isso travaria todo commit.
    if [ "${#names[@]}" -gt 0 ]; then
        local list
        list=$(IFS=,; echo "${names[*]}")
        node_query "$best" "ALTER SYSTEM SET synchronous_standby_names = 'FIRST ${#names[@]} (${list})'" >/dev/null
    else
        node_query "$best" "ALTER SYSTEM SET synchronous_standby_names = ''" >/dev/null
    fi
    node_query "$best" "SELECT pg_reload_conf()" >/dev/null
    log "FAILOVER concluido: novo primary = $best | sync = ${names[*]:-(nenhum)}"
    return 0
}

fails=0
current=""

while true; do
    primaries=()
    for h in $PEERS; do
        [ "$(role_of "$h")" = "primary" ] && primaries+=("$h")
    done

    case "${#primaries[@]}" in
        1)
            fails=0
            if [ "$current" != "${primaries[0]}" ]; then
                log "primary atual: ${primaries[0]}"
                current="${primaries[0]}"
            fi
            # Auto-cura: standby apontando para primary antigo e reapontado.
            for h in $PEERS; do
                [ "$h" = "$current" ] && continue
                [ "$(role_of "$h")" = "standby" ] || continue
                conn=$(node_query "$h" "SHOW primary_conninfo")
                case "$conn" in *"host=${current} "*) ;; *) repoint "$h" "$current" ;; esac
            done
            ;;
        0)
            fails=$((fails + 1))
            log "nenhum primary respondendo (${fails}/${FAIL_THRESHOLD})"
            if [ "$fails" -ge "$FAIL_THRESHOLD" ]; then
                failover && { fails=0; current=""; }
            fi
            ;;
        *)
            if [ "$FENCING" = "on" ]; then
                log "SPLIT-BRAIN detectado: ${primaries[*]}"
                resolve_split_brain "${primaries[@]}"
            else
                log "CRITICO: SPLIT-BRAIN, multiplos primaries: ${primaries[*]} (FENCING=off: nada sera feito)"
            fi
            ;;
    esac
    sleep "$INTERVAL"
done
