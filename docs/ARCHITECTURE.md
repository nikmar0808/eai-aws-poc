# Architecture

How this backend is built, and why. The diagrams follow the C4 model: each one zooms in one level from the one before.
Decisions are recorded in [`adr/`](adr/README.md), and the APIs' and events' exact rules in [`api/README.md`](api/README.md).
This document does not repeat them.

## 1. What the system does

A utility's systems send batches of smart-meter readings. The backend checks each batch, stores each reading once, and
answers with a summary. It also serves the latest readings of a meter.

Every batch that stored something is then announced as an event. Two further services react to those events on their
own, without the request waiting for them:
- `usage-service` keeps each meter's consumption per day and, when a meter's day first reaches a threshold, announces
  that as an event of its own;
- `notification-service` turns voltage excursions and threshold crossings into notices for a grid zone's duty desk or
  for customer care.

It is a proof of concept. It runs locally in two ways: with Docker Compose, the quick way while writing code, and on a
Kubernetes cluster (kind) on the same machine, packaged as one Helm chart, which is how it is deployed (section 11).
Nothing is deployed to a cloud from this repository. Section 12 says what a production system would change.

## 2. The system and its surroundings (C4 level 1: context)

```mermaid
flowchart TB
  Client["Client program<br/>[a utility's meter-data system]<br/>sends batches of readings"]
  Reader["Reading client<br/>[another program]<br/>asks for a meter's latest readings"]
  System["Smart-meter ingestion backend<br/>[the system described here]<br/>validates, stores, announces, reacts"]
  IdP["Identity provider<br/>[Keycloak]<br/>issues access tokens"]
  People["Duty desks and customer care<br/>[people]<br/>would receive the notices"]

  Client -->|"sends readings, with a token"| System
  Reader -->|"asks for readings, with the shared token"| System
  Client -->|"asks for a token"| IdP
  System -.->|"fetches public keys, to check tokens"| IdP
  System -.->|"notices: recorded, not sent"| People
```

Callers are programs, not people, so there is no login page and no user interface. The notices are stored with their
recipient and text; no e-mail or message is actually sent.

## 3. The parts that run (C4 level 2: containers)

In C4, a *container* is anything that runs separately and holds code or data. Here each one happens to be a Docker
container too. The system is two halves: the **request path**, which answers the client, and the **event flow**, which
runs after the answer.

```mermaid
flowchart TB
  Client["Client program"]
  KC["Keycloak 26<br/>identity provider"]
  subgraph Request["Request path"]
    Gateway["java-gateway<br/>[Java 21, Spring Boot 3.5]<br/>public API: checks the token,<br/>validates, forwards"]
    Validator["python-validator<br/>[Python 3.14, FastAPI]<br/>validates, stores,<br/>writes events to its outbox"]
  end
  DB[("PostgreSQL 16<br/>one server, three databases:<br/>smart_meter_warehouse, usage, notification")]
  subgraph Events["Event flow"]
    Connect["kafka-connect<br/>[Debezium 3.7]<br/>two connectors, one per outbox"]
    Kafka["kafka<br/>[Apache Kafka 4.4, KRaft]<br/>topics and consumer groups"]
    Registry["schema-registry<br/>[Apicurio Registry 3.3]<br/>event schemas, BACKWARD rule"]
    Usage["usage-service<br/>[Java 21, Spring Boot 4]<br/>daily totals; publishes threshold alerts"]
    Notify["notification-service<br/>[Python 3.14, confluent-kafka]<br/>one notice per alert"]
  end

  Client -->|"HTTP, JSON, bearer token"| Gateway
  Client -->|"client-credentials grant"| KC
  Gateway -.->|"fetches public keys, on first use"| KC
  Gateway -->|"HTTP, JSON, X-EAI-TOKEN"| Validator
  Validator -->|"readings, idempotency key and<br/>outbox rows, in one transaction"| DB
  DB -->|"logical decoding:<br/>new outbox rows, two slots"| Connect
  Connect -->|"each row to its topic"| Kafka
  Kafka -->|"meter-readings-stored"| Usage
  Kafka -->|"grid-alerts, usage-alerts"| Notify
  Usage -->|"totals and its own outbox rows,<br/>in one transaction"| DB
  Notify -->|"notices"| DB
```

The registry holds the event schemas for people and for CI; no service calls it while running
([ADR-016](adr/ADR-016-event-contracts.md)). Kafbat UI, a web page for browsing topics and consumer groups, and the
registry's own page run beside them for inspection.

| Container | Responsible for | Deliberately not responsible for |
|---|---|---|
| `java-gateway` | Who may call; the shape of a request; turning failures behind it into 502 and 504 | Data: it has no database, and it publishes nothing |
| `python-validator` | The same validation rules again; storing; the idempotency rule; writing its events to its outbox in the same transaction | Sending to Kafka, or knowing who reads its events |
| `db-migrate` | Bringing `python-validator`'s database to the latest migration | Running after it has finished: `restart: "no"` |
| PostgreSQL | Keeping the data; one reading per meter per moment; the write-ahead log the connectors read | |
| Keycloak | Issuing signed tokens | Being available for the gateway to start: the gateway fetches keys only when the first token arrives |
| `kafka-connect` | Two Debezium connectors: each reads one outbox and publishes every new row to the topic the row names | Reading or changing event contents |
| `kafka` | Keeping each topic's events, in order per key, for 7 days (dead letters 14); each consumer group's position | Knowing who consumes, or what an event means |
| `usage-service` | Daily totals per meter, applied once per event; announcing a threshold crossing through its own outbox | Sending anything to Kafka itself; reading other services' tables |
| `notification-service` | One notice per voltage alert or usage alert; dead-lettering what it cannot process | Sending e-mail or messages |
| `schema-registry` | Holding each event schema and refusing a change that breaks consumers | Checking events at run time |

**Why two services validate the same rules.** The gateway is the public door, but the Python service can be reached
directly. A test sends thirteen request files to both, and fails if they disagree.

**Start-up order.** PostgreSQL becomes healthy; one-shot jobs create each service's database and user, apply its
migrations, grant the connectors' user its rights, create the topics, register the schemas and register both
connectors; each long-running service starts only after the jobs it depends on have finished with 0. A failed job stops
the services behind it, so nothing runs against missing tables or topics. The whole stack is twenty services, nine of
them one-shot jobs.

## 4. Inside each service (C4 level 3: components)

The layers are small, so a table is clearer than a diagram.

| Service | Layer | Holds | Depends on |
|---|---|---|---|
| Gateway | `api` | `IngestionController`, `HealthController`, `ApiExceptionHandler` | `service` |
| Gateway | `api.dto` | Request and response records, with validation annotations | |
| Gateway | `service` | `IngestionService` | The `TransformationGateway` interface, not `RestClient`, so a test can stand in for it |
| Gateway | `client` | `TransformationClient`, the HTTP call to Python | Spring `RestClient` |
| Gateway | `configuration` | Security filter chain, JWT validators, JSON strictness, HTTP client settings | Spring Security, Keycloak's keys |
| Python | `app/api` | Routes, the token check, error handlers | `app/services`, `app/schemas` |
| Python | `app/schemas` | Pydantic models for requests and answers | |
| Python | `app/services` | `store_readings`: the idempotency steps, the insert and the outbox rows; `events`: builds both events | `app/database` |
| Python | `app/database` | Engine, sessions, typed table classes | SQLAlchemy, psycopg |
| Python | `migrations/` | Alembic's numbered changes | The table classes, compared by `alembic check` |
| usage-service | `messaging` | `ReadingsStoredListener`: one event in, one call to the service | Spring for Apache Kafka |
| usage-service | `service` | `UsageService`: the `@Transactional` steps of one event; `DailyTotals` | `persistence` |
| usage-service | `persistence` | `UsageRepository` (processed events, upsert of totals), `OutboxRepository` | Spring `JdbcClient` |
| usage-service | `events`, `configuration`, `api` | Event classes and JSON checks; settings and error handling; the read endpoint | |
| notification-service | `app/consumer.py` | The poll loop, retries, dead-lettering, offset commits | `confluent-kafka` |
| notification-service | `app/handling.py`, `app/events.py`, `app/store.py` | What each event means as a notice; reading events; the database | psycopg |
| notification-service | `app/replay.py`, `app/main.py` | Replay of dead letters; the read endpoint and health | FastAPI |

C4's fourth level, the code itself, is not drawn: at this size, the code is the better guide.

## 5. Sending readings, step by step

```mermaid
sequenceDiagram
  autonumber
  participant C as Client
  participant G as java-gateway
  participant P as python-validator
  participant D as PostgreSQL

  C->>G: POST /api/v1/ingest/bulk (bearer token, Idempotency-Key)
  G->>G: Check signature, expiry, issuer, audience, scope
  G->>G: Validate the body and the key's form
  G->>P: POST /api/v1/transform (X-EAI-TOKEN, same key)
  P->>P: Check the token, validate the body
  P->>D: BEGIN, then INSERT the key ON CONFLICT DO NOTHING
  alt This request is the first with the key
    P->>D: INSERT the readings ON CONFLICT DO NOTHING
    P->>D: INSERT the outbox rows for what was really stored
    P->>D: Save the answer beside the key, then COMMIT
    P-->>G: 200, with the new answer
  else The key is already stored, with the same request
    D-->>P: The stored answer
    P-->>G: 200, with the first answer. Nothing is stored or announced
  else The key is stored, with a different request
    P-->>G: 409
  end
  G-->>C: The same answer, or a problem-details error
```

**Why the key and the events are written in the readings' transaction.** Written separately, a crash between two
writes would leave a key for work never done, work with no key, or an event for readings that were never stored. In one
transaction, all of them happen or none does ([ADR-015](adr/ADR-015-transactional-outbox-and-debezium.md)).

**Two requests with one key at the same moment.** The second `INSERT` of the key waits on the primary key's index until
the first transaction ends. The database does the queueing, and no lock of the application's own is needed.

**Without a key,** the unique rule still protects the data: a repeated reading is skipped and counted in
`duplicates_ignored`, and a batch of repeats announces nothing.

**When something behind the gateway fails:**

| What happened | The client gets |
|---|---|
| Python rejects, fails, or cannot be reached | 502 |
| No answer in time (connect 5 s, read 30 s) | 504 |
| Python answers 409 (a key was reused) | 409: the client's own mistake, so it is passed on |

The gateway makes one call and never retries. Retrying is the client's decision, and the key makes it safe. Nothing in
the event flow can change the client's answer: it is given before any event is published.

## 6. The event flow

### Events and topics

| Event | Published by | When | Topic | Key | Read by (consumer group) |
|---|---|---|---|---|---|
| `ReadingsStored` | `python-validator` | every batch that stored at least one reading | `meter-readings-stored` | meter | `usage-service` |
| `VoltageExcursionDetected` | `python-validator` | a stored reading's voltage is outside 207 to 253 V | `grid-alerts` | grid zone | `notification-service` |
| `UsageThresholdExceeded` | `usage-service` | a meter's total for the day first reaches the threshold | `usage-alerts` | meter | `notification-service` |

Every topic has three partitions and keeps events for seven days. Each has a dead-letter topic, `<topic>.DLT`, which
keeps them for fourteen. The broker never creates a topic on its own: a one-shot job creates these six.

### Two shapes

The flow is built from the two shapes at the core of most event-driven systems.

```text
 1. ONE PRODUCER, SEVERAL EVENTS, SEVERAL PARTIES

    python-validator ── one transaction ── ReadingsStored ─────────── meter-readings-stored ──► usage-service
                                        └─ VoltageExcursionDetected ─ grid-alerts ────────────► notification-service

 2. A CONSUMER THAT BECOMES A PRODUCER

    meter-readings-stored ──► usage-service ── one transaction: total += kWh;
                                               crossed the threshold? its own outbox row
                                                         │ its own connector and slot
                                                         ▼
                                                   usage-alerts ──► notification-service
```

A new interested party is a new consumer group; no producer changes. Fan-out happens in Kafka, never in a producer's
code or in the database.

### The same design in a business process

The flow mirrors a familiar process from work and asset management: an emergency asset replacement.

| Emergency asset replacement | This system | Shape |
|---|---|---|
| The asset-management system completes the work order and writes *AssetReplaced* in the same transaction | `python-validator` stores readings and writes its events in the same transaction | the outbox |
| It publishes several kinds of event (work order completed, asset replaced, asset retired) | `ReadingsStored` and `VoltageExcursionDetected`, to different topics with different keys | 1 |
| Inventory and Finance each react, independently, in their own databases | `usage-service` and `notification-service`, each in its own database and consumer group | 1 |
| Inventory deducts stock and, below the safety level, raises a reorder requisition in the same unit of work | `usage-service` adds to the daily total and, on crossing the threshold, writes `UsageThresholdExceeded` to its own outbox in the same transaction | 2 |
| Purchasing acts on the requisition | `notification-service` acts on `UsageThresholdExceeded` | 2 |
| Finance rejects an event (an unknown cost centre) after Inventory has already deducted | `notification-service` refuses an event for good (a grid zone with no duty desk) after `usage-service` has counted it: retries, dead-letter topic, fix, replay; nothing rolled back across parties | both |

### One batch through the whole chain

```mermaid
sequenceDiagram
  autonumber
  participant P as python-validator
  participant D1 as database smart_meter_warehouse
  participant K as Kafka
  participant U as usage-service
  participant D2 as database usage
  participant N as notification-service

  P->>D1: readings + ReadingsStored + VoltageExcursionDetected, one COMMIT
  D1-->>K: connector 1 publishes both rows (meter-readings-stored, grid-alerts)
  K-->>N: VoltageExcursionDetected
  N->>N: processed? no. Notice for the zone's duty desk. COMMIT, then commit the offset
  K-->>U: ReadingsStored
  U->>D2: processed? no. total += kWh. Crossed? outbox row. COMMIT
  U->>K: commit the offset
  D2-->>K: connector 2 publishes UsageThresholdExceeded (usage-alerts)
  K-->>N: UsageThresholdExceeded
  N->>N: Notice for customer care, naming the event that caused it
```

### What is guaranteed

- **Each hop is at least once, each consumer idempotent, so each business effect happens once.** A consumer records
  every `event_id` it applies, in the same transaction as the effect, and skips one it has seen.
- **Order per key, not across topics.** One meter's readings are applied in order; the two events of one batch are on
  different topics and may be read in either order.
- **Any result can be followed back.** A notice names the event it came from; a usage notice also names, through
  `caused_by_event_id`, the `ReadingsStored` event behind it, and that event's ID is its outbox row's ID.
- **One party's failure stays its own** ([ADR-018](adr/ADR-018-notification-service-and-failure-of-one-party.md)).

## 7. The data

Each service owns one database on the shared server, with a user of its own. No service reads another's tables.

```mermaid
erDiagram
  SMART_METER_INTERVALS {
    int id PK
    varchar meter_id UK "with timestamp"
    varchar grid_zone
    timestamptz timestamp UK "with meter_id"
    float kwh_value
    float voltage "optional"
    timestamptz created_at
  }
  IDEMPOTENCY_KEY {
    varchar key PK
    varchar request_hash
    jsonb response
    timestamptz created_at "indexed, for clean-up"
  }
  OUTBOX {
    uuid id PK "the event_id"
    varchar aggregatetype "the topic"
    varchar aggregateid "the Kafka key"
    varchar type "the event type"
    jsonb payload "the event"
    timestamptz created_at
  }
```

*`smart_meter_warehouse`, owned by `python-validator`; tables changed only by Alembic
([ADR-006](adr/ADR-006-alembic-owns-the-schema.md)).*

```mermaid
erDiagram
  METER_DAILY_USAGE {
    varchar meter_id PK
    date usage_date PK "India-time day"
    numeric total_kwh
    int readings_count
    timestamptz updated_at
  }
  PROCESSED_EVENT {
    uuid event_id PK
    timestamptz processed_at
  }
  OUTBOX {
    uuid id PK
    varchar aggregatetype "usage-alerts"
    varchar aggregateid "the meter"
    varchar type "UsageThresholdExceeded"
    jsonb payload
    timestamptz created_at
  }
```

*`usage`, owned by `usage-service`; tables changed only by Flyway.*

```mermaid
erDiagram
  NOTICE {
    bigint id PK
    varchar kind "voltage-excursion or usage-threshold"
    varchar meter_id
    varchar grid_zone
    text recipient
    text message
    uuid source_event_id UK
    uuid caused_by_event_id
    timestamptz created_at
  }
  ZONE_CONTACT {
    varchar grid_zone PK
    text address
  }
  PROCESSED_EVENT {
    uuid event_id PK
    varchar topic
    timestamptz processed_at
  }
```

*`notification`, owned by `notification-service`; tables changed only by Alembic.*

- **Exact moments.** `timestamptz` holds one point in time, whatever the session's time zone is. The API answers in UTC.
- **One reading per meter per moment.** The unique rule's index on `(meter_id, timestamp)` also serves the read route,
  which reads it backwards from a meter's latest entry. On 200,000 rows, that read 20 rows for 20 results, where the old
  index read 1,000 rows and sorted them.
- **Exact totals.** Daily totals are `numeric`, because they are what a bill would be based on.
- **Outboxes are append-only.** Rows are inserted, never changed; a clean-up script deletes old ones.
- **No foreign keys between the tables of one database,** because none records the same thing as another: a key
  records a request, an outbox row an announcement.

## 8. Security

| Hop | Mechanism | Checked by |
|---|---|---|
| Client to Keycloak | Client-credentials grant, with a client secret | Keycloak |
| Client to gateway | Bearer JWT, signed RS256, living 300 s | The gateway: signature, expiry, issuer, audience, then the scope `ingest.write` |
| Gateway to Python | The shared token `X-EAI-TOKEN`, compared in constant time | The Python service |
| Each service to PostgreSQL | Its own user and password, from the environment; `CONNECT` on its own database only | PostgreSQL |
| Debezium to PostgreSQL | A user of its own with replication rights and `SELECT` on the two outbox tables only | PostgreSQL |
| Services and Kafka Connect to Kafka | None: a local broker without authentication | Nobody (section 12) |

- **Secrets** come from `.env`, which Git ignores. Two scanners check the whole history on every pull request.
- **Errors reveal nothing.** Every REST error is an RFC 9457 problem-details body with a fixed sentence: no exception
  text, no SQL and no input values ([ADR-011](adr/ADR-011-problem-details.md)). Logs carry statuses and field names, not
  values.
- **Closed by default.** Any gateway path without a rule of its own needs a valid token. `/health` is open, because
  Docker's health check carries no token.
- **Internal ports stay on the machine.** Kafka, Kafka Connect, the registry, Kafbat UI and the two consumers' read
  endpoints are published on `127.0.0.1` only. Their read endpoints have no token, like the Python service behind the
  gateway.

The issuer in a token is a name to compare, not an address to call. It stays `http://localhost:8180/realms/eai`, whichever
address the token was fetched through. The gateway fetches keys from `keycloak:8080` inside Compose.

## 9. Operating the event flow

A web health check shows whether a process answers. In an event-driven system every service can answer while nothing
flows, so three more signals are watched.

| Signal | The question | Read from | Wrong when |
|---|---|---|---|
| Connectors | Is every relay running? | Kafka Connect's REST API | a connector or its task is not `RUNNING` |
| Consumer lag | Is every consumer keeping up? | Kafka's admin API: each group's committed offsets against each partition's last offset | lag grows, or does not drain |
| Dead letters | Is anything waiting for a person? | the size of each `<topic>.DLT` | any new message |

`scripts/kafka_lag.py` reports all three. With `--wait-zero` it waits until every connector runs and every consumer
group with members is at lag 0, and fails otherwise; CI's `e2e` job ends with it and shows the report as tables on the
run's summary page. It counts every partition of a group's topics, including partitions the group has never committed
in, which Kafka's own `kafka-consumer-groups.sh` does not. Dead letters are counted, never waited for.

**Measured delay.** From the gateway's answer to the effect downstream: about one second locally for the longest path
(two connectors and two consumers), and 0.82 seconds on GitHub's machine. Most of it is Debezium polling the database's
log every 500 ms. A consumer restarted by `docker compose start` processed its waiting event about 15 seconds later,
almost all of it the restart itself.

**When PostgreSQL restarts,** both connectors log the lost connection, retry every ten seconds without limit, and resume
from their replication slots, so no outbox row is missed; their status stays `RUNNING` throughout. A consumer that was
applying an event at that moment retries it once and succeeds.

**When a consumer fails on an event,** it retries or dead-letters it as ADR-018 describes. Its dead letters
are replayed, once the cause is fixed, with:

```powershell
docker compose run --rm --no-deps notification-service python -m app.replay grid-alerts.DLT
```

## 10. How a change reaches `main`

```mermaid
flowchart LR
  Branch["feature/EPA-n-..."] -->|"pull request,<br/>squash merge"| Develop["develop"]
  Develop -->|"pull request,<br/>merge commit"| Main["main"]
  Main --> Nightly["nightly scan"]
  Dependabot["Dependabot, weekly"] -->|"pull request"| Develop
```

Both merges need the same sixteen required checks. The list is kept as code in `scripts/set-required-checks.ps1`,
which makes both branches' rulesets match it:

| Check | Fails when |
|---|---|
| `secret-scan` | TruffleHog or Gitleaks finds a secret anywhere in the history |
| `dependency-scan` | A CRITICAL or HIGH vulnerability with a fix is in a dependency file |
| `contract-lint` | Spectral reports an error or a warning in a REST contract; an AsyncAPI document is invalid; an example event does not behave as its name says |
| `contract-breaking-change` | oasdiff finds a REST change that would break a client, or the registry refuses an event schema change, without the approval label |
| `java-build-test` | A gateway test fails, or line coverage falls below 99% |
| `python-build-test` | ruff or mypy reports anything, a test fails, or coverage falls below 92% |
| `usage-build-test` | A `usage-service` test fails (with real Kafka and PostgreSQL in throwaway containers), or coverage falls below 90% |
| `notification-build-test` | ruff or mypy reports anything, a test fails (with real Kafka and PostgreSQL), or coverage falls below 90% |
| `image-scan` (five images) | A CRITICAL or HIGH vulnerability with a fix is in a built image: the four services and the Kafka Connect image, which has an ignore file of its own ([ADR-020](adr/ADR-020-kafka-on-strimzi.md)) |
| `e2e` | The whole Compose stack fails to start, an end-to-end test fails, Schemathesis reports a case that breaks a contract, or the event flow has not drained within 120 seconds |
| `chart-check` | The Helm chart does not lint or render, an alert rule is invalid or fails its unit tests, or a file copied into the chart differs from its original |
| `k8s-kind` | The chart does not install into an empty kind cluster, the health check finds anything unhealthy, an end-to-end test fails, the event flow does not drain, or an upgrade with nothing changed replaces a service pod |

On 1 December 2026 the suites held 119 gateway tests, 150 `python-validator` tests, 25 `usage-service` tests, 41
`notification-service` tests and 53 end-to-end tests. Five of the end-to-end tests follow a batch from the gateway
through both connectors to the notices, and one stops a consumer to watch its lag build up and drain. The nightly scan
rebuilds and scans all five images from `main`.

## 11. Running on Kubernetes

The same images also run on a Kubernetes cluster, packaged as one Helm chart. Compose remains the quick way to run the
stack while writing code; the chart is how it is deployed. Locally the cluster is **kind** (Kubernetes in Docker): each
of its machines, called nodes, is a container on the same Docker engine. CI builds the same cluster on every pull
request. The decisions are [ADR-019](adr/ADR-019-kubernetes-packaging-and-portability.md) (packaging and
portability), [ADR-020](adr/ADR-020-kafka-on-strimzi.md) (Kafka on Strimzi) and
[ADR-021](adr/ADR-021-configuration-secrets-and-entry.md) (configuration, secrets and entry).

```mermaid
flowchart TB
  Laptop["Laptop: scripts, tests, browser<br/>127.0.0.1, the same ports as Compose"]
  Registry[("Registry container<br/>localhost:5001<br/>the five images, tagged by commit")]
  subgraph Cluster["kind cluster: 1 control plane + 2 worker nodes, Kubernetes 1.36"]
    subgraph NsStrimzi["namespace strimzi"]
      Strimzi["Strimzi operator<br/>runs Kafka from resources"]
    end
    subgraph NsEai["namespace eai: Helm release eai"]
      Rest["java-gateway, python-validator<br/>Deployments"]
      Data["PostgreSQL StatefulSet, Keycloak<br/>schema registry"]
      Kafka["Kafka (one node pool), six KafkaTopics<br/>Kafka Connect, two KafkaConnectors"]
      Consumers["usage-service, notification-service<br/>Deployments"]
      Jobs["Hook Jobs: databases, migrations, schemas<br/>CronJob: outbox clean-up"]
    end
    subgraph NsMon["namespace monitoring"]
      Prom["Prometheus, Grafana,<br/>Prometheus Operator"]
    end
  end
  Laptop -->|"kubectl port-forward"| NsEai
  Laptop -->|"kubectl port-forward"| Prom
  Registry -->|"images pulled by the nodes"| NsEai
  Strimzi -->|"creates and looks after"| Kafka
  Prom -->|"scrapes metrics, evaluates two alerts"| NsEai
```

### What each Compose service became

| Under Compose | On Kubernetes |
|---|---|
| `java-gateway`, `python-validator`, `usage-service`, `notification-service`, Keycloak, the registry | A Deployment and a Service each, with startup, readiness and liveness probes, memory requests and limits, and a CPU request. `python-validator` runs two copies, spread over the two workers |
| PostgreSQL with a named volume | A StatefulSet with its own 2 GiB disk, claimed from the cluster's StorageClass, and a headless Service |
| `kafka` | Strimzi's `Kafka` and `KafkaNodePool` resources: one pod that is both controller and broker, with its own disk |
| The topic script | Six `KafkaTopic` resources |
| `kafka-connect` and the connector script | `KafkaConnect` with this repository's Connect image, and two `KafkaConnector` resources |
| The nine one-shot jobs | Helm hook Jobs, run after an install and before every upgrade, in a set order; services that need their work wait in an init container |
| The outbox clean-up, run by hand | A CronJob, every night at 03:13 |
| `.env` | The Secret `eai-secrets`, made from the same file before each deploy |
| Kafbat UI and the registry's web page | Not deployed (memory); the lag report and the REST APIs answer the same questions |

The Kubernetes Services carry the Compose service names, so every connection setting has the same value in both.

### The chart

`deploy/helm/eai` holds every resource of the application as a template, with its defaults in `values.yaml` and what
is particular to kind in `values-kind.yaml` (the registry, the StorageClass, monitoring on). A deploy passes one more
value, the image tag: the commit's short SHA. Each install or upgrade is a numbered revision that `helm rollback` can
return to.

- **Only what changed restarts.** Each pod template carries checksums of the configuration and the Secret it reads,
  so an upgrade replaces exactly the pods whose image, settings or passwords changed.
- **Kafka is never deleted by Helm.** Kafka, its node pool and its topics are marked `keep`.
- **The operators are separate.** Strimzi and the monitoring stack are installed once per cluster, as releases of
  their own, at pinned versions.

### Configuration, secrets and entry

Settings come from the ConfigMap `eai-config`, passwords from `eai-secrets` (never part of the chart), the Keycloak
realm and the hook Jobs' SQL from ConfigMaps of their own. Inside the cluster every Service is reachable only from
other pods. The laptop reaches them through `scripts/k8s-forward.ps1`, which opens port-forwards on `127.0.0.1` with
the same ports as the Compose stack, plus Prometheus (9090) and Grafana (3000). Kafka has a second listener that
advertises `127.0.0.1:9092`, so tools on the laptop reach the broker as they do under Compose.

### Watching it

The kube-prometheus-stack chart runs Prometheus, Grafana, the Prometheus Operator and kube-state-metrics, trimmed for
a laptop: no Alertmanager, no node exporter, none of the chart's standard alerts. The application's chart adds:

| Added by the chart | What it does |
|---|---|
| Kafka Exporter (switched on in the `Kafka` resource) | Publishes every consumer group's lag and every partition's offset as metrics, so lag and dead letters (section 9) are watched all the time, not only at the end of a CI run |
| A PodMonitor | Tells Prometheus to scrape the broker, Kafka Connect (each connector's state) and the exporter. Pods' memory, restarts and readiness come from the stack's kube-state-metrics and the nodes; the services' own application metrics are not scraped |
| A Grafana dashboard | Lag per consumer group, dead letters per topic, connector state |
| Alert `ConsumerLagHigh` | A consumer group more than 10 events behind for more than a minute |
| Alert `DeadLettersArrived` | Any `.DLT` topic received a message in the last 10 minutes |

Both alerts carry a `runbook_url`, pointing at their section of [`runbooks/k8s-triage.md`](runbooks/k8s-triage.md).
The alert rules are unit-tested with `promtool` in CI. Firing alerts show on Prometheus' Alerts page; nothing is sent.

### When it breaks

[`runbooks/k8s-triage.md`](runbooks/k8s-triage.md) is the triage routine (get, describe, logs, events, then the
graphs), arranged by symptom. Every entry was produced on purpose with `scripts/k8s-drill.ps1`, which breaks one thing
at a time and repairs it: a request no node can hold, an image tag that does not exist, a missing Secret key, a crash
on start, a dependency gone so that readiness fails, a failed Helm upgrade rolled back, a container over its memory
limit, a poison event, and the broker's pod deleted. `-Blind` breaks one of them at random. `-Check` reports whether
every workload, Job, Kafka resource and connector is healthy and every replica count matches the chart; CI uses the
same check as its deploy gate.

### In CI

Two jobs prove the chart on every pull request, and both are required (section 10):
- `chart-check` (seconds, no cluster): lint, render with the monitoring kinds, `promtool check` and `promtool test` on
  the alert rules, and a check that the chart's copies of ten repository files equal their originals;
- `k8s-kind` (about 7 minutes): a kind cluster on GitHub's standard runner (4 vCPUs, 16 GB), Strimzi, the five images
  built and pushed to a registry on the runner (nothing is published), the chart installed into the empty cluster,
  the health check, 48 end-to-end tests through port-forwards, the event pipeline drained to lag 0, and an upgrade
  with nothing changed that must replace no service pod. It used about 5 GB of the runner's memory.

### On a 16 GB laptop

| Part | About |
|---|---|
| Windows by itself | 5.7 GB |
| The cluster's three nodes and the registry, everything running | 5.1 to 5.7 GiB |
| Linux's file cache inside Docker Desktop's virtual machine, on top | 1 to 2 GB |
| VS Code with its language extensions | 1.5 to 2 GB |

So the cluster does not fit beside an editor with its extensions. It runs only for the work that needs it, with Docker
Desktop's virtual machine limited to 8 GB in `.wslconfig`, and is stopped afterwards (the README says how). The
Compose stack and the cluster are never run together.

## 12. What production would change

| Area | Here | Production alternative |
|---|---|---|
| Running the containers | Docker Compose, or a three-node kind cluster, on one machine | A managed Kubernetes cluster (Amazon EKS, Azure AKS, Google GKE) over several machines and zones, or Azure Container Apps or Amazon ECS; several copies of each service, with disruption budgets |
| Kafka | One broker, one copy of each partition, no authentication | Three or more brokers, replication factor 3, TLS and SASL or mutual TLS, access rules per topic and group; or a managed service (Amazon MSK, Confluent Cloud, Azure Event Hubs' Kafka endpoint) |
| Kafka Connect | One worker; connectors registered by a one-shot job (Compose) or as `KafkaConnector` resources (Kubernetes) | Several Connect workers on Strimzi, Amazon MSK Connect or managed connectors |
| Consumer lag | A report at the end of each CI run; on Kubernetes, Kafka Exporter, Prometheus, a Grafana dashboard and two alerts, seen on Prometheus' page | Alertmanager routing alerts to the on-call channel; alerts on lag trends and on an expected group with no members; lag also measured in time |
| Tracing an event | `caused_by_event_id`, followed through the databases | Correlation and causation IDs in message headers, with OpenTelemetry tracing across producers, relays and consumers |
| Event schemas | JSON, checked in CI and tests | Often Avro or Protobuf with schema-aware serializers, checked as each event is written |
| PostgreSQL | One container and a volume, three services' databases on it | A managed service per service (Azure Database for PostgreSQL, Amazon RDS), with backups and failover; replication-slot lag monitored |
| Identity provider | Keycloak in development mode | Microsoft Entra ID, Auth0, Amazon Cognito, or a managed Keycloak |
| Between services | A shared static token; internal endpoints without one | Mutual TLS through a service mesh, or workload identity |
| Public entry | The gateway's port | An API gateway or edge service with TLS and rate limits, in front of the gateway |
| Migrations | Compose jobs, under each service's own database account | A pipeline step before deployment, under an owner account; the service may only read and write data |
| Exact quantities | `Float` for readings, `numeric` for totals | `numeric(12,3)` for every energy value that is billed |
| Clean-up | Idempotency keys and processed-event IDs kept for ever; outbox rows deleted by a script run by hand | Scheduled deletes or partitions, with an alert if the job stops |
| Notices | Recorded, not sent | A notification platform (an e-mail or SMS provider, a push service), with delivery receipts |
| Observability | Logs in the console or `kubectl logs`; Prometheus kept for two days, in the pod; optional Azure tracing, off by default | OpenTelemetry to a shared backend, logs shipped to a store (Loki, OpenSearch, CloudWatch), Prometheus with durable storage and the standard Kubernetes alerts |
| Secrets | `.env`; on Kubernetes, a Secret made from it by a script | Azure Key Vault, AWS Secrets Manager or HashiCorp Vault, copied into the cluster by External Secrets Operator; access rules and etcd encryption |
| Deploying | `helm upgrade` from the laptop; CI installs into a throwaway cluster | GitOps (Argo CD, Flux) applying the chart from Git; images built once, signed and promoted between environments |

## 13. Decisions

| ADR | Decision |
|---|---|
| [004](adr/ADR-004-contract-first-openapi.md) | The contracts are written first, and the code conforms to them |
| [005](adr/ADR-005-gateway-oauth2-resource-server.md) | The gateway is an OAuth2 resource server |
| [006](adr/ADR-006-alembic-owns-the-schema.md) | Alembic owns the schema, and migrations run as a separate job |
| [011](adr/ADR-011-problem-details.md) | One error format in both REST services |
| [012](adr/ADR-012-base-image-policy.md) | Base images by version tag, scanned every night |
| [015](adr/ADR-015-transactional-outbox-and-debezium.md) | Events leave each service through a transactional outbox, published by Debezium and routed by event kind |
| [016](adr/ADR-016-event-contracts.md) | Event contracts in AsyncAPI and JSON Schema, registered with a backward rule, checked in CI and tests |
| [017](adr/ADR-017-usage-service-consumer-and-producer.md) | `usage-service` keeps daily totals idempotently and publishes through its own outbox |
| [018](adr/ADR-018-notification-service-and-failure-of-one-party.md) | `notification-service` is a further party; a failing party retries, dead-letters and replays on its own |
| [019](adr/ADR-019-kubernetes-packaging-and-portability.md) | One Helm chart with a values file per cluster, proved on kind locally and in CI |
| [020](adr/ADR-020-kafka-on-strimzi.md) | On Kubernetes, Strimzi runs Kafka, Connect, the topics and the connectors; the Connect image is built and scanned like the services' |
| [021](adr/ADR-021-configuration-secrets-and-entry.md) | On Kubernetes, one ConfigMap, one Secret made from `.env` outside the chart, and port-forwards from the laptop |

The full list, including the repository's history, is in [`adr/README.md`](adr/README.md).
