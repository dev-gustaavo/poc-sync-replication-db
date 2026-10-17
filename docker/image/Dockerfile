# postgres:17 + ferramentas do laboratorio:
#  - curl: o monitor chama a API do Docker (STONITH) pelo socket unix
#  - iproute2: `tc netem` injeta latencia na rede do container (docker/scripts/chaos.sh)
FROM postgres:17
RUN apt-get update \
    && apt-get install -y --no-install-recommends curl iproute2 \
    && rm -rf /var/lib/apt/lists/*
