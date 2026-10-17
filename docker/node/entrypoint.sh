#!/bin/bash
# Entrypoint unico para TODOS os nos (leader inicial e followers). O papel nao e fixo:
#  - data dir vazio + INITIAL_ROLE=primary -> initdb normal (roda docker-entrypoint-initdb.d)
#  - data dir vazio + standby              -> espera um primary entre os PEERS e clona dele
#  - data dir existente:
#       outro primary no cluster e eu sou standby -> reaponto primary_conninfo para ele
#       outro primary no cluster e eu era primary -> FENCING=on : fui deposto, apago tudo e reclono
#                                                    FENCING=off: sobe como primary (split-brain!)
#       nenhum outro primary                      -> sobe como estava
set -euo pipefail

source /usr/local/bin/common.sh

PGDATA="${PGDATA:-/var/lib/postgresql/data}"
SELF_HOST="${NODE_HOST}"
export SELF_HOST

conninfo() {
    echo "host=$1 port=5432 user=${REPL_USER} password=${REPL_PASSWORD} application_name=${NODE_NAME}"
}

set_primary_conninfo() {
    sed -i '/^primary_conninfo/d' "$PGDATA/postgresql.auto.conf"
    echo "primary_conninfo = '$(conninfo "$1")'" >> "$PGDATA/postgresql.auto.conf"
}

clone_from() {
    local primary="$1"
    echo "[node:${NODE_NAME}] clonando de ${primary}..."
    find "$PGDATA" -mindepth 1 -delete
    PGPASSWORD="$REPL_PASSWORD" pg_basebackup \
        --host="$primary" \
        --port=5432 \
        --username="$REPL_USER" \
        --pgdata="$PGDATA" \
        --wal-method=stream \
        --write-recovery-conf \
        --progress \
        --verbose
    # application_name precisa casar com o synchronous_standby_names do primary.
    set_primary_conninfo "$primary"
    chown -R postgres:postgres "$PGDATA"
    chmod 0700 "$PGDATA"
    echo "[node:${NODE_NAME}] clone concluido."
}

if [ -z "$(ls -A "$PGDATA" 2>/dev/null)" ]; then
    if [ "${INITIAL_ROLE:-standby}" = "primary" ]; then
        echo "[node:${NODE_NAME}] data dir vazio -> initdb como primary."
        exec docker-entrypoint.sh "$@"
    fi
    echo "[node:${NODE_NAME}] data dir vazio -> aguardando um primary para clonar..."
    until primary=$(find_primary); do
        sleep 2
    done
    clone_from "$primary"
else
    primary=$(find_primary || true)
    if [ -n "$primary" ] && [ -f "$PGDATA/standby.signal" ]; then
        echo "[node:${NODE_NAME}] standby existente -> seguindo ${primary}."
        set_primary_conninfo "$primary"
    elif [ -n "$primary" ] && [ "${FENCING:-off}" = "on" ]; then
        echo "[node:${NODE_NAME}] FENCING: ${primary} e o primary atual e eu era primary. Reclonando como standby."
        clone_from "$primary"
    else
        [ -n "$primary" ] && echo "[node:${NODE_NAME}] ATENCAO: ${primary} tambem e primary e FENCING=off -> SPLIT-BRAIN."
        echo "[node:${NODE_NAME}] data dir existente -> subindo como estava."
    fi
fi

exec docker-entrypoint.sh "$@"
