#!/bin/bash
# Roda uma unica vez, no primeiro boot do leader (docker-entrypoint-initdb.d).
# Cria o papel de replicacao e libera conexoes de replicacao no pg_hba.
set -euo pipefail

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    CREATE ROLE ${REPL_USER} WITH REPLICATION LOGIN PASSWORD '${REPL_PASSWORD}';
EOSQL

# Permite que os followers se conectem ao stream de replicacao.
echo "host replication ${REPL_USER} all scram-sha-256" >> "$PGDATA/pg_hba.conf"

# Replicacao SINCRONA (valor INICIAL): o commit so retorna depois que os 3 followers confirmam.
# Habilitada so aqui (fim do init) para nao travar a criacao do banco no initdb.
# Apos um failover o monitor reescreve este valor no novo primary (ver docker/monitor/monitor.sh).
# Retencao de WAL para standbys SEM slot. Fica no postgresql.conf (e nao em -c) para poder ser
# alterada com ALTER SYSTEM em runtime (replica-lab.sh wal ...). Os clones herdam o arquivo.
echo "wal_keep_size = 1GB" >> "$PGDATA/postgresql.conf"

echo "synchronous_standby_names = 'FIRST 3 (f1, f2, f3)'" >> "$PGDATA/postgresql.conf"

echo "[leader] replication role '${REPL_USER}' criado e pg_hba liberado."
