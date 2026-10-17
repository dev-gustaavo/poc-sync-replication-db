#!/bin/bash
# Injeta falhas de rede nos containers (roda no host). Ver README, secao "Experimentos".
#
#   chaos.sh latency <container> <ms>   adiciona atraso de saida na rede do container (tc netem)
#   chaos.sh latency-clear <container>  remove o atraso
#   chaos.sh partition <container>      desconecta o container da rede do cluster
#   chaos.sh heal <container>           reconecta
set -euo pipefail

NETWORK="${NETWORK:-poc-replication-db_replnet}"
IFACE="${IFACE:-eth0}"

cmd="${1:-}"
node="${2:-}"

case "$cmd" in
    latency)
        ms="${3:?uso: chaos.sh latency <container> <ms>}"
        docker exec -u root "$node" tc qdisc replace dev "$IFACE" root netem delay "${ms}ms"
        echo "$node: +${ms}ms em todo trafego de saida"
        ;;
    latency-clear)
        docker exec -u root "$node" tc qdisc del dev "$IFACE" root 2>/dev/null || true
        echo "$node: latencia removida"
        ;;
    partition)
        docker network disconnect "$NETWORK" "$node"
        echo "$node: isolado da rede $NETWORK (processo segue vivo; use 'docker exec' para falar com ele)"
        ;;
    heal)
        docker network connect "$NETWORK" "$node"
        echo "$node: reconectado a $NETWORK"
        ;;
    *)
        sed -n '2,8p' "$0"
        exit 1
        ;;
esac
