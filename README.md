# POC — Replicação e failover em PostgreSQL

Laboratório para **provocar e observar** o que acontece num cluster PostgreSQL com
replicação: latência, partição de rede, queda de follower, queda do leader, promoção de um
novo leader, split-brain e como evitá-lo (fencing).

O cluster tem 1 leader + 3 followers + 1 réplica sob demanda (experiências 8 e 9; replicação física por streaming, **síncrona**), um
**monitor** que faz failover automático e uma **API de produtos** (Spring Boot) que serve de
cliente: ela escreve no primary, lê dos standbys e descobre sozinha quem é quem.

> Ambiente de estudo. Credenciais fixas, monitor com acesso ao socket do Docker e nenhuma
> preocupação com segurança. Não use em produção.

## Sumário

1. [Arquitetura](#arquitetura)
2. [Subir](#subir)
3. [A aplicação e seus endpoints](#a-aplicação-e-seus-endpoints)
4. [Ferramentas de observação](#ferramentas-de-observação)
5. [Experimentos](#experimentos) (8 e 9: réplica nova sob carga e reciclagem do WAL)
6. [Fencing](#fencing-evitando-o-split-brain)
7. [Limitações](#limitações-conscientes)
8. [Referência](#referência)

---

## Arquitetura

```
                    ┌──────────────┐  POST/PUT/DELETE → primary
    cliente ───────▶│ products-api │  GET            → standbys (round-robin)
                    │ (Spring Boot)│  descobre papéis via pg_is_in_recovery()
                    └──────┬───────┘
          ┌────────────────┼────────────────┬────────────────┐
   ┌──────▼──────┐  ┌──────▼──────┐  ┌──────▼──────┐  ┌──────▼──────┐
   │postgres-    │  │ follower-1  │  │ follower-2  │  │ follower-3  │
   │leader :5432 │─▶│   :5433     │  │   :5434     │  │   :5435     │
   │(primary ini)│─▶│  (standby)  │  │  (standby)  │  │  (standby)  │
   └─────────────┘  └─────────────┘  └─────────────┘  └─────────────┘
          ▲                ▲   (a cada 2s: quem é primary? está vivo?)
          └────── pg-monitor (detecta falha, [desliga], promove, reaponta) ──────
```

**Os papéis não são fixos.** Os nomes dos containers (`postgres-leader`,
`postgres-follower-N`) descrevem só o estado *inicial*. Depois de um failover, qualquer nó
pode ser o primary.

| Peça | O que faz |
|------|-----------|
| **Primary** | Único nó que aceita escrita. Replicação síncrona `FIRST 3 (f1, f2, f3)`: um commit só retorna depois que os três followers confirmam. |
| **Standbys** | Somente leitura. Clonados com `pg_basebackup`, seguem o WAL em streaming. |
| **Monitor** (`docker/monitor/monitor.sh`) | Loop de 2s. Sem primary por 3 checagens (~6s) dispara o failover (detalhes na [experiência 5](#5-promoção-de-um-novo-leader)). |
| **API** | Recebe a lista de **todos** os nós (`DB_NODE_URLS`) e descobre primary/standbys em runtime. Escrita → primary, leitura → standbys. Nó que cai sai da rotação; a topologia é reavaliada a cada 2s e quando uma conexão falha. |
| **Fencing** (`FENCING=on`) | Desliga (STONITH) nós que não respondem antes de promover, e reclona o ex-leader quando ele volta. Desligado por padrão, para você poder estudar o split-brain. |

Os standbys percebem um primary morto/isolado em ~10s (`wal_receiver_timeout=10s`, o padrão é
60s) para acelerar os experimentos de partição.

---

## Subir

```bash
docker compose up --build -d        # FENCING=off (padrão)
FENCING=on docker compose up -d     # com fencing (recria os containers)
docker compose down -v              # destrói tudo, inclusive os volumes
```

Ordem: leader sobe e fica healthy → followers clonam o leader → monitor e API sobem.

Verifique que está tudo sincronizado:

```bash
./docker/scripts/cluster-status.sh
docker exec postgres-leader psql -U app -d products -c \
  "SELECT application_name, sync_state FROM pg_stat_replication;"   # f1, f2, f3 = sync
```

Ao trocar `FENCING`, rode `docker compose up -d` de novo com o novo valor; o Compose recria
os containers afetados. Os dados ficam nos volumes.

---

## A aplicação e seus endpoints

API de produtos (Java 21, Spring Boot 3.4, JPA). `ddl-auto=update` cria a tabela `products`
no primary; o streaming propaga o DDL.

| Método | Rota             | Vai para    | Descrição                                          |
|--------|------------------|-------------|----------------------------------------------------|
| POST   | `/products`      | primary     | Cadastra produto (201)                             |
| GET    | `/products`      | standby     | Lista produtos                                     |
| PUT    | `/products/{id}` | primary     | Edita nome e preço (404 se não existir)            |
| DELETE | `/products/{id}` | primary     | Exclui um produto (204; 404 se não existir)        |
| DELETE | `/products`      | primary     | **Apaga todos** (204). Um único `DELETE` = uma transação, um commit síncrono, muito WAL |
| GET    | `/cluster`       | —           | Topologia como a API enxerga: `[{"node":"postgres-leader","role":"PRIMARY"}, ...]`, com roles `PRIMARY`, `STANDBY`, `DOWN`, `UNKNOWN` |

```bash
curl -X POST localhost:8080/products -H 'Content-Type: application/json' \
     -d '{"name":"Teclado","price":199.90}'
curl localhost:8080/products
curl localhost:8080/cluster
```

Comportamento sob falha:

- **Sem primary** (failover em andamento ou cluster fora): escritas retornam **503**.
- **Leitura** não depende do primary: continua em 200 enquanto houver algum standby (ou o
  próprio primary como último recurso).
- **Follower caído com replicação síncrona**: a escrita **fica pendurada** (sem timeout, é o
  commit esperando ack). Use `curl --max-time 10` nos testes.
- O boot da API precisa de um primary (o `ddl-auto=update` roda no startup).

Logs que contam a história:

```bash
docker compose logs -f api | grep -E "ROUTING|TOPOLOGY"
# [ROUTING] WRITE -> postgres-leader
# [ROUTING] READ  -> postgres-follower-2
# [TOPOLOGY] postgres-follower-1: STANDBY -> PRIMARY
```

---

## Ferramentas de observação

| Ferramenta | Para quê |
|------------|----------|
| `./docker/scripts/cluster-status.sh` | Papel, **timeline** e ids de produtos de cada nó. Dois `PRIMARY` com timelines diferentes = split-brain. |
| `curl localhost:8080/cluster` | O que a **API** acha que é verdade. |
| `docker compose logs -f monitor` | Decisões do monitor: detecção, candidatos (LSN), STONITH, promoção. |
| `./docker/scripts/chaos.sh` | Injeta falhas de rede: `latency <nó> <ms>`, `latency-clear <nó>`, `partition <nó>`, `heal <nó>`, `throttle <origem> <destino> <taxa>`, `throttle-clear <origem>`. |
| `./docker/scripts/load.sh` | Volume: `seed [MB]` (carga inicial), `write [MB/s] [seg]` (escrita contínua via `pgbench`), `stats`. |
| `./docker/scripts/replication-watch.sh` | Painel ao vivo: WAL gerado (MB/s), `pg_wal` do primary, progresso do `pg_basebackup`, atraso e **folga de segmentos** por réplica, slots. `CSV=arquivo` grava a série. |
| `./docker/scripts/replica-lab.sh` | Réplica nova (`postgres-follower-4`): `add`, `stop`/`start`, `remove`, `throttle`, `wal` (retenção), `checkpoint`, `logs`. |

Nomes para os comandos `docker`: `postgres-leader`, `postgres-follower-1/2/3`, `pg-monitor`,
`products-api`. A rede é `poc-replication-db_replnet`.

Atalho para falar com um nó: `docker exec -it <nó> psql -U app -d products`.

---

## Experimentos

Cada experimento tem **hipótese → como provocar → o que observar → como desfazer**. Comece
sempre de um cluster saudável (`cluster-status.sh` com 1 `PRIMARY` e 3 `standby`).

Medidor de latência de escrita usado abaixo:

```bash
w() { curl -s -o /dev/null -w "POST: %{time_total}s (http %{http_code})\n" --max-time 15 \
      -X POST localhost:8080/products -H 'Content-Type: application/json' \
      -d '{"name":"x","price":1}'; }
```

### 1. Latência

**Hipótese:** com replicação síncrona, o commit é tão lento quanto o *follower mais lento*.

```bash
w; w                                             # linha de base
./docker/scripts/chaos.sh latency postgres-follower-2 300
w; w                                             # sobe ~300ms+
curl -w "GET: %{time_total}s\n" -so /dev/null localhost:8080/products   # leitura não sente
```

**Desfazer:**

```bash
./docker/scripts/chaos.sh latency-clear postgres-follower-2
```

### 2. Partição de rede

Partição é diferente de queda: o nó **continua vivo**, só ninguém o alcança.

#### 2a. Follower isolado

```bash
./docker/scripts/chaos.sh partition postgres-follower-2
w                                                # trava até o --max-time: falta ack do f2
curl -s localhost:8080/products | head -c 100    # leitura segue em 200
curl -s localhost:8080/cluster                   # follower-2 aparece DOWN
./docker/scripts/chaos.sh heal postgres-follower-2   # a escrita pendurada é liberada
```

O efeito é o mesmo da [experiência 3](#3-falha-de-um-follower).

#### 2b. Leader isolado (o caso perigoso)

O leader **segue vivo** e o monitor o dá como morto.

```bash
docker compose logs -f monitor                   # em outro terminal
./docker/scripts/chaos.sh partition postgres-leader
```

O monitor loga `nenhum primary respondendo`. Enquanto algum standby ainda estiver em
*streaming* ele **aborta** o failover (heurística: "o primary está vivo para os standbys").
Em ~10s os standbys desistem e o failover segue.

- **`FENCING=off`:** o monitor promove um follower, mas o leader original continua vivo e
  aceitando escrita do "seu lado" da partição:

  ```bash
  # escrita no lado isolado (SET synchronous_commit=local evita a espera de ack)
  docker exec -it postgres-leader psql -U app -d products -c \
    "SET synchronous_commit = local; INSERT INTO products(name, price) VALUES ('lado-isolado', 1);"
  w                                              # escrita pela API vai ao novo primary
  ./docker/scripts/chaos.sh heal postgres-leader
  ./docker/scripts/cluster-status.sh             # 2 PRIMARY, timelines diferentes
  ```

  Isso é **split-brain sem o leader jamais ter caído**. Continue na [experiência 6](#6-split-brain).

- **`FENCING=on`:** o monitor **desliga o leader pela API do Docker (STONITH)** antes de
  promover. A escrita no lado isolado falha porque o container está parado.

### 3. Falha de um follower

**Hipótese:** com `FIRST 3`, perder *um* follower derruba a escrita.

```bash
docker compose stop postgres-follower-2
w                                                # trava (sem ack do f2)
curl -s localhost:8080/products | head -c 100    # leitura segue
```

O monitor **não** faz nada: o primary está saudável.

**Desfazer:** `docker compose start postgres-follower-2`. A escrita pendurada é liberada.

### 4. Falha do leader

```bash
while true; do w; sleep 1; done                  # em outro terminal
docker compose stop postgres-leader              # ou: docker kill postgres-leader
```

Linha do tempo esperada:

| ~Tempo | O que acontece |
|--------|----------------|
| 0s | Leader some. Escritas passam a retornar **503**; leituras seguem 200. |
| ~6s | Monitor completa 3 checagens sem primary e começa o failover. |
| ~7–10s | Novo primary eleito, standbys reapontados. Escritas voltam (201). |

Depois do failover:

```bash
curl -s localhost:8080/cluster
./docker/scripts/cluster-status.sh
```

**Observação — buraco no id:** se o último id era 5, o próximo pode ser 34. O Postgres
pré-grava 32 valores da sequence no WAL; o standby só conhece esse valor. Nenhum dado foi
perdido: ids são únicos e crescentes, nunca garantidamente contíguos.

**Desfazer:** veja a [experiência 6](#6-split-brain) (o ex-leader voltando) ou
`docker compose down -v && docker compose up -d` para recomeçar.

### 5. Promoção de um novo leader

É o que o monitor faz na experiência 4. Acompanhe em `docker compose logs -f monitor`:

```
nenhum primary respondendo (3/3)
candidato postgres-follower-1 lsn=84363224
candidato postgres-follower-2 lsn=84363224
FAILOVER: promovendo postgres-follower-1 (maior LSN recebido)
postgres-follower-2 agora segue postgres-follower-1
FAILOVER concluido: novo primary = postgres-follower-1 | sync = f2 f3
```

Passos do failover:

1. **Aborta** se algum standby ainda está em `streaming` (o primary está vivo para eles; só o
   monitor não o enxerga).
2. **Escolhe o standby com maior LSN recebido**: quem tem mais WAL perde menos e os outros
   ficam atrás dele, conseguindo segui-lo sem `pg_rewind`.
3. *(com `FENCING=on`)* **STONITH** em todo nó que não responde.
4. `pg_promote()`: o standby sai de recovery e abre uma **nova timeline**.
5. **Reaponta** os demais (`ALTER SYSTEM SET primary_conninfo` + reload).
6. **Reescreve `synchronous_standby_names`** só com os standbys vivos. O valor herdado,
   `FIRST 3 (f1,f2,f3)`, exigiria o próprio promovido e o leader morto, e travaria todo commit.

Para verificar o resultado:

```bash
docker exec postgres-follower-1 psql -U app -d products -c \
  "SELECT application_name, sync_state FROM pg_stat_replication;"
docker exec postgres-follower-1 psql -U app -d products -c "SHOW synchronous_standby_names;"
```

Também dá para promover à mão (`SELECT pg_promote()` num standby) e ver o monitor reagir: você
criou um segundo primary.

### 6. Split-brain

**Definição:** dois nós aceitando escrita ao mesmo tempo. Não é "réplica defasada": a réplica
defasada só atrasa e se atualiza sozinha; no split-brain os históricos **bifurcam**.

```bash
# FENCING=off
docker compose stop postgres-leader
# espere o failover (~10s) e cadastre produtos pela API: eles vão ao novo primary
docker compose start postgres-leader             # volta SEM saber que foi substituído
docker compose logs -f monitor                   # SPLIT-BRAIN, multiplos primaries
./docker/scripts/cluster-status.sh
```

O que esperar em `cluster-status.sh`:

```
== postgres-leader     | PRIMARY | timeline=1 | ids=1,2,3,4,5
== postgres-follower-1 | PRIMARY | timeline=2 | ids=1,2,3,4,5,34,35,36
== postgres-follower-2 | standby | timeline=2 | ids=1,2,3,4,5,34,35,36
```

**A API esconde o problema:** ela continua usando o primary que já usava e marca o outro como
`DOWN`. Para divergir de fato, escreva direto no ex-leader:

```bash
docker exec -it postgres-leader psql -U app -d products
products=# INSERT INTO products(name, price) VALUES ('so-no-leader', 1);
```

Esse `INSERT` **trava**: o ex-leader ainda tem `FIRST 3 (f1,f2,f3)` e nenhum standby conectado
a ele. Se você cancelar com `Ctrl+C` verá
*"canceling wait for synchronous replication… the transaction has already committed
locally"*: o dado **ficou** no ex-leader e não chegará a ninguém. Para escrever sem travar:

```sql
SET synchronous_commit = local;
INSERT INTO products(name, price) VALUES ('so-no-leader', 1);
```

Rode `cluster-status.sh` e veja a linha existir só no ex-leader. Uma escrita que a API
confirmou ao cliente ("201 Created") num dos lados pode ser descartada na reconciliação.

**Como se resolve (manual):**

1. Escolher o vencedor (normalmente quem recebeu o tráfego real e tem a timeline mais nova).
2. Cortar escrita no perdedor.
3. Medir a divergência (o que existe só nele) antes de destruí-lo.
4. Reconciliar à mão o que for válido (reinserir no vencedor com novos ids).
5. Reconstruir o perdedor como standby do vencedor: `pg_rewind` (exige `wal_log_hints=on` ou
   checksums ligados *antes* da divergência) ou apagar o data dir e rodar `pg_basebackup`.
6. Reconfigurar a replicação e recolocar o nó na lista síncrona.

Não existe merge automático.

### 7. Evitando o split-brain

Repita as experiências 2b e 6 com fencing ligado:

```bash
docker compose down -v
FENCING=on docker compose up -d --build
```

**Experiência 6 com fencing**

```bash
docker compose stop postgres-leader
# failover, cadastre via API
docker compose start postgres-leader
docker logs -f postgres-leader
```

O entrypoint vê que já existe outro primary e que ele era primary:

```
[node:leader] FENCING: postgres-follower-1 e o primary atual e eu era primary. Reclonando como standby.
```

Ele apaga o data dir, clona do primary atual e vira standby. Confira com
`cluster-status.sh` (1 `PRIMARY`) e `pg_stat_replication` (o ex-leader aparece como
`async`, veja [limitações](#limitações-conscientes)).

**Experiência 2b com fencing (partição)**

```bash
./docker/scripts/chaos.sh partition postgres-leader
docker compose logs -f monitor
```

```
STONITH: postgres-leader desligado (http 204)
FAILOVER: promovendo postgres-follower-1 (maior LSN recebido)
```

O leader foi desligado *antes* da promoção, então não há segundo primary. Os dados exclusivos
dele ficam no volume do container parado até alguém dar `start` (e então ele é reclonado).

**Dois primaries mesmo assim?** (por exemplo, `pg_promote()` manual): com fencing o monitor
desliga o de **menor timeline** (`FENCING: vencedor = ...`).


### 8. Réplica nova com o leader recebendo escrita

**Hipótese:** dá para adicionar uma réplica sem parar a escrita. O `pg_basebackup` copia os
arquivos enquanto o WAL gerado *durante* a cópia chega por uma segunda conexão (stream); ao
terminar, a réplica aplica esse WAL e entra em `streaming`, alcançando o primary com as escritas
ainda acontecendo.

Com poucos dados tudo acontece em 1 segundo e não há o que ver. Por isso o laboratório usa uma
tabela de carga (`ingest_events`, ~1 KB/linha, fora da API) e limita a banda primary → réplica.

**Preparar (uma vez):**

```bash
docker compose down -v                     # o wal_keep_size agora vem do postgresql.conf (initdb)
PG_FSYNC=off docker compose up -d --build  # ver nota sobre disco abaixo
./docker/scripts/load.sh seed 1024         # ~1 GB em ingest_events
```

**Rodar** (3 terminais):

```bash
# T1: painel (opcional: CSV=/tmp/exp8.csv para guardar a série)
./docker/scripts/replication-watch.sh
# T2: escrita contínua, ~5 MB/s de WAL por 10 min
./docker/scripts/load.sh write 5 600
# T3: a réplica nova, com banda limitada a ~20 MB/s
./docker/scripts/replica-lab.sh add --throttle 160mbit
```

**O que observar no painel, em ordem:**

| Fase | Painel |
|------|--------|
| Cópia | `pg_basebackup em andamento`: fase `streaming database files`, `progresso` subindo. Em `pg_stat_replication` aparece `pg_basebackup` (`state=backup`, a cópia) e, em slots, `pg_basebackup_<pid>` **temporário**: é ele que garante que o WAL da cópia não seja reciclado. |
| Fim da cópia | Linha some; f4 faz *recovery* do WAL recebido durante a cópia (`docker logs`: `redo starts`… `consistent recovery state reached`). |
| Alcance | `f4` aparece com `state=catchup` e `falta_aplicar` caindo; depois `streaming`, `async`, atraso ~0 **com `gerando X MB/s` ainda > 0**. `linhas: N de M` converge. |

f4 fica `async`: não está em `synchronous_standby_names` e por isso o atraso dela não segura os
commits. Se estivesse na lista síncrona, o Postgres só a consideraria depois de chegar a
`streaming`.

Variações:

- `--max-rate 10M`: limita só a cópia dos arquivos (o stream de WAL fica livre).
- `CLONE_CHECKPOINT=spread` (variável de ambiente ao rodar `add`): o clone espera um checkpoint
  "espalhado" antes de copiar o primeiro byte. Com o padrão do Postgres
  (`checkpoint_completion_target=0.9`, `checkpoint_timeout=5min`), são minutos parados em
  `waiting for checkpoint to finish`. O laboratório usa `fast` por padrão.

**Desfazer:** `./docker/scripts/replica-lab.sh remove` (container, volume e slot).

### 9. Réplica quebrada pela reciclagem do WAL

**Hipótese:** sem slot, o primary guarda só `wal_keep_size` de WAL além do necessário para ele
mesmo. Réplica que fica para trás disso pede um segmento que já foi apagado/reciclado no
checkpoint e **não se recupera sozinha**: só reclonando.

A coluna **`folga`** do painel é a distância, em segmentos de 16 MB, entre o segmento que a
réplica ainda precisa ler (`seg_que_precisa`) e o segmento mais antigo do `pg_wal` do primary.
Quando chega a 0 e ocorre um checkpoint, a réplica quebra.

Parta de uma f4 em `streaming` (experiência 8) e reduza a retenção:

```bash
./docker/scripts/replica-lab.sh wal 64MB 256MB     # wal_keep_size, max_wal_size (checkpoints frequentes)
```

#### 9a. Réplica fora do ar enquanto o primary escreve

```bash
./docker/scripts/replica-lab.sh stop               # mostra o LSN em que ela parou
./docker/scripts/load.sh write 0 60                # escrita sem limite por 60s (centenas de MB)
./docker/scripts/replica-lab.sh checkpoint         # é aqui que o WAL velho é removido
./docker/scripts/replica-lab.sh start
./docker/scripts/replica-lab.sh logs
```

Resultado (reproduzido neste laboratório):

```
LOG:  started streaming WAL from primary at 0/AE000000 on timeline 1
FATAL:  could not receive data from WAL stream: ERROR:  requested WAL segment 0000000100000000000000AE has already been removed
```

A f4 entra num laço reconectando e falhando. Note que **ela abre para leitura** (`ready to accept
read-only connections`) e responde consultas com dados velhos: quem só olha "o nó está de pé"
não percebe o problema. No painel ela some de `pg_stat_replication`.

#### 9b. Réplica lenta demais (banda menor que a taxa de escrita)

Mais próximo do real: a réplica está conectada, mas consome WAL mais devagar do que o primary gera.

```bash
./docker/scripts/load.sh write 5 900               # T2
./docker/scripts/replica-lab.sh throttle 8mbit     # ~1 MB/s para a f4
```

No painel: `falta_enviar` cresce, `folga` cai a cada ciclo até 0; no próximo checkpoint o
walsender não encontra o segmento e derruba a conexão com o mesmo erro.

#### Como se resolve

- **Reclonar** (o que um nó quebrado assim exige): `replica-lab.sh remove` e `add`.
- **Evitar com slot:** `./docker/scripts/replica-lab.sh add --slot` cria o slot físico `f4`. O
  primary passa a reter **todo** o WAL que a f4 não consumiu. Repita 9a/9b: a f4 sobrevive, e
  em troca o painel mostra `wal_retido` do slot e o tamanho do `pg_wal` crescendo sem limite.
  Réplica morta com slot = disco do **primary** enchendo.
- **Limitar o slot:** `./docker/scripts/replica-lab.sh wal 64MB 256MB 512MB` (terceiro valor =
  `max_slot_wal_keep_size`). Passado o limite, `wal_status` vai de `reserved` → `extended` →
  `unreserved` → `lost` (coluna `ate_perder` chega a 0) e a réplica quebra do mesmo jeito,
  mas o primary é protegido.
- **Clone com `--fetch`** (`add --fetch`): o `pg_basebackup` busca o WAL só no fim, **sem slot
  temporário**. Com retenção baixa e cópia lenta, o próprio clone falha com o mesmo erro.

**Desfazer:** `./docker/scripts/replica-lab.sh wal 1GB 1GB` e `./docker/scripts/replica-lab.sh remove`.

---

## Fencing: evitando o split-brain

**Fencing** é garantir que um nó que *parece* ter falhado não consiga mais escrever. Existe
porque o cluster **não distingue um nó morto de um nó apenas inalcançável** (partição,
travamento, VM congelada). Na dúvida, mata-se o nó antes de promover outro. **STONITH**
(*Shoot The Other Node In The Head*) é o fencing que desliga o nó.

O que esta POC implementa com `FENCING=on`:

| Mecanismo | Onde | O que faz |
|-----------|------|-----------|
| **STONITH antes de promover** | `monitor.sh` | Todo nó que não responde é parado pela API do Docker (`POST /containers/<nó>/stop`). Se o STONITH falhar, o failover é **abortado**. |
| **Resolução de split-brain** | `monitor.sh` | Com 2+ primaries, mantém o de maior timeline e desliga os outros. |
| **Fencing no boot** | `docker/node/entrypoint.sh` | Nó que era primary e encontra outro primary no cluster apaga o data dir e reclona como standby. |


---

## Limitações conscientes

Boas para discutir; nada disso é acidente:

- O **monitor é ponto único de falha**. Produção usaria consenso (Patroni + etcd, repmgr).
- O **STONITH usa o socket do Docker**, que é root no host. Só faz sentido numa POC.
- **Cold restart** com todos os nós parados após um failover pode subir mais de um primary. Com
  `FENCING=on` o monitor corrige; com `off` ele só loga `SPLIT-BRAIN`.
- Um ex-leader reclonado entra **fora da lista síncrona** (`async`) até alguém reconfigurá-la.
- **Reclone completo** em vez de `pg_rewind`: simples, caro em bases grandes.
- Dado exclusivo do perdedor de um split-brain é descartado no reclone (ver a nota do volume
  na experiência 7).
- A API não tem timeout de escrita: com follower caído a requisição fica pendurada.
- A escolha do candidato usa o maior LSN *recebido*, não necessariamente aplicado.
- O slot `f4` (experiência 9) existe só no primary em que foi criado: depois de um failover a f4
  procura um slot que não existe no novo primary.
- `postgres-follower-4` não está em `DB_NODE_URLS` (a API não a usa) nem no `cluster-status.sh`.

---

## Referência

### Portas

| Serviço             | Host  | Container |
|---------------------|-------|-----------|
| products-api        | 8080  | 8080      |
| postgres-leader     | 5432  | 5432      |
| postgres-follower-1 | 5433  | 5432      |
| postgres-follower-2 | 5434  | 5432      |
| postgres-follower-3 | 5435  | 5432      |
| postgres-follower-4 | 5436  | 5432      |

### Credenciais (POC)

- App: `app` / `app_password`, database `products`
- Replicação: `replicator` / `replicator_pwd`

### Variáveis

| Variável | Onde | Padrão | Efeito |
|----------|------|--------|--------|
| `FENCING` | host → compose | `off` | Liga STONITH + reclone do ex-leader |
| `DB_NODE_URLS` | API | 4 nós | Todos os nós; papéis são descobertos em runtime |
| `INTERVAL`, `FAIL_THRESHOLD` | monitor | `2`, `3` | Intervalo e checagens antes do failover |
| `PG_FSYNC` | host → compose | `on` | `off` desliga `fsync`/`wal_init_zero` em todos os nós (laboratório de volume) |
| `CLONE_MAX_RATE`, `CLONE_WAL_METHOD`, `CLONE_CHECKPOINT`, `REPLICATION_SLOT` | f4 | vazio, `stream`, `fast`, vazio | Opções do `pg_basebackup` da réplica nova (`replica-lab.sh add` preenche) |

### Estrutura

```
.
├── docker-compose.yml
├── Dockerfile                          # build da API (multi-stage, gradle wrapper)
├── docker/
│   ├── image/Dockerfile                # postgres:17 + curl (STONITH) + iproute2 (tc netem)
│   ├── leader/10-init-replication.sh   # role de replicação, pg_hba, sync inicial
│   ├── node/entrypoint.sh              # TODOS os nós: initdb | clone | seguir primary | fencing no boot
│   ├── monitor/monitor.sh              # detecção + eleição + STONITH + resolução de split-brain
│   ├── common/common.sh                # helpers psql (role_of, find_primary, timeline_of)
│   └── scripts/
│       ├── cluster-status.sh           # papel/timeline/ids por nó
│       ├── chaos.sh                    # latência, partição e limite de banda
│       ├── load.sh                     # volume: seed e escrita contínua (pgbench)
│       ├── replication-watch.sh        # painel de replicação/WAL (+ CSV)
│       └── replica-lab.sh              # réplica nova (f4), retenção de WAL, checkpoint
└── src/main/java/br/com/replication/poc/
    ├── controller/                     # ProductController, ClusterController (/cluster)
    ├── service/                        # regra de negócio e transações (ProductService)
    ├── repository/                     # acesso a dados
    ├── model/                          # entidades JPA
    ├── dto/                            # contratos da API
    ├── exception/                      # 404 e 503 (banco indisponível)
    └── config/                         # ClusterTopology (descobre papéis) +
                                        # ReplicationRoutingDataSource (write→primary, read→standby)
```

Fluxo da API: `controller` → `service` → `repository` → `model`. A fronteira transacional
fica no service; `@Transactional(readOnly = true)` é o que faz a leitura ir a um standby.
