#!/bin/bash
# Mostra, por no: papel, timeline e ids de produtos. Roda no host (usa docker exec).
# Split-brain = mais de um PRIMARY, com timelines e ids diferentes.
NODES="${NODES:-postgres-leader postgres-follower-1 postgres-follower-2 postgres-follower-3}"

for n in $NODES; do
    if ! docker exec "$n" pg_isready -q -U app -d products >/dev/null 2>&1; then
        echo "== $n | DOWN"
        continue
    fi
    q() { docker exec "$n" psql -U app -d products -At -c "$1"; }
    role=$(q "SELECT CASE WHEN pg_is_in_recovery() THEN 'standby' ELSE 'PRIMARY' END")
    if [ "$role" = "PRIMARY" ]; then
        tl=$(q "SELECT ('x' || substr(pg_walfile_name(pg_current_wal_lsn()), 1, 8))::bit(32)::int")
    else
        tl=$(q "SELECT coalesce((SELECT received_tli FROM pg_stat_wal_receiver), (SELECT timeline_id FROM pg_control_checkpoint()))")
    fi
    ids=$(q "SELECT coalesce(string_agg(id::text, ',' ORDER BY id), '-') FROM products")
    echo "== $n | $role | timeline=$tl | ids=$ids"
done
