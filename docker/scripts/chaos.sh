#!/bin/bash
# Injeta falhas de rede nos containers (roda no host). Ver README, secao "Experimentos".
#
#   chaos.sh latency <container> <ms>   adiciona atraso de saida na rede do container (tc netem)
#   chaos.sh latency-clear <container>  remove o atraso
#   chaos.sh partition <container>      desconecta o container da rede do cluster
#   chaos.sh heal <container>           reconecta
#   chaos.sh throttle <origem> <destino> <taxa>  limita a banda origem->destino (ex.: 40mbit),
#                                       sem afetar o trafego para os demais nos
#   chaos.sh throttle-clear <origem>    remove o limite (mesmo efeito de latency-clear)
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
    throttle)
        dst="${3:?uso: chaos.sh throttle <origem> <destino> <taxa>}"
        rate="${4:?uso: chaos.sh throttle <origem> <destino> <taxa>}"
        ip=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$NETWORK\").IPAddress}}" "$dst")
        [ -n "$ip" ] || { echo "$dst sem IP na rede $NETWORK (container rodando?)"; exit 1; }
        # prio com priomap todo na banda 1:2 (trafego normal, sem limite); o filtro manda so o
        # trafego para o destino a banda 1:3, que tem netem com limite de taxa.
        docker exec -u root "$node" sh -c "
            tc qdisc del dev $IFACE root 2>/dev/null || true
            tc qdisc add dev $IFACE root handle 1: prio bands 3 priomap 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1
            tc qdisc add dev $IFACE parent 1:3 handle 30: netem rate $rate limit 10000
            tc filter add dev $IFACE parent 1: protocol ip prio 1 u32 match ip dst $ip/32 flowid 1:3"
        echo "$node -> $dst ($ip): banda limitada a $rate"
        ;;
    throttle-clear)
        docker exec -u root "$node" tc qdisc del dev "$IFACE" root 2>/dev/null || true
        echo "$node: limite de banda removido"
        ;;
    *)
        sed -n '2,11p' "$0"
        exit 1
        ;;
esac
