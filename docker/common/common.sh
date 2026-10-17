#!/bin/bash
# Funcoes compartilhadas entre o entrypoint dos nos e o monitor.
# Espera: PEERS (hosts separados por espaco), DB_USER, DB_PASSWORD, DB_NAME.
# SELF_HOST (opcional) e excluido de find_primary.

# node_query <host> <sql>: roda SQL no no, saida crua; falha silenciosa se inalcancavel.
node_query() {
    PGCONNECT_TIMEOUT=2 PGPASSWORD="$DB_PASSWORD" \
        psql -X -At -h "$1" -p 5432 -U "$DB_USER" -d "$DB_NAME" -c "$2" 2>/dev/null
}

# role_of <host>: primary | standby | down
role_of() {
    local out
    out=$(node_query "$1" "SELECT CASE WHEN pg_is_in_recovery() THEN 'standby' ELSE 'primary' END" || true)
    echo "${out:-down}"
}

# find_primary: imprime o primeiro peer (exceto SELF_HOST) que esta como primary.
find_primary() {
    local h
    for h in $PEERS; do
        [ "$h" = "${SELF_HOST:-}" ] && continue
        if [ "$(role_of "$h")" = "primary" ]; then
            echo "$h"
            return 0
        fi
    done
    return 1
}

# timeline_of <host>: timeline atual do no (sobe a cada promocao). Usada para eleger vencedor no split-brain.
# Usa o nome do segmento de WAL corrente (8 primeiros hex = timeline); pg_control_checkpoint
# so atualiza no proximo checkpoint, logo apos promover ainda mostraria a timeline antiga.
# So vale para primaries (pg_current_wal_lsn nao existe em standby).
timeline_of() {
    node_query "$1" "SELECT ('x' || substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8))::bit(32)::int" || true
}
