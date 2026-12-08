# Backend modernisation, tests, event streaming and Kubernetes: Java, Spring Boot, Python, FastAPI, PostgreSQL, Kafka, Debezium, Kubernetes, Helm, Docker, GitHub Actions

> **Status: work in progress (POC 6, from December 2026).** This repository takes the finished [`eai-backend-poc`](https://github.com/nikmar0808/eai-backend-poc) to AWS: images in Amazon ECR, the same Helm chart on k3s on EC2 and, for a proof day, on Amazon EKS, PostgreSQL on Amazon RDS, passwords from Parameter Store, API Gateway in front, and Terraform run by HCP Terraform, with no stored AWS keys. Until POC 6 closes, the description below is still that of `eai-backend-poc` as it was copied.

> **Status of the copied backend: finished proof of concept, not production software.** The author used it to bring a long enterprise-integration background up to date with current practice. It starts from a working smart-meter ingestion backend and adds contract-first APIs, a layered test suite, API security, CI quality gates, a managed data layer, event streaming with Kafka, and deployment on Kubernetes with Helm, Strimzi and Prometheus. It was built on free-tier tools, with AI assistance, and every step was run and checked by the author. Limitations are stated openly below.

The backend receives smart-meter readings through a Java Spring Boot gateway, validates and stores them through a Python FastAPI service, and keeps them in PostgreSQL. Keycloak issues the tokens that callers present to the gateway.

Every batch that stored something is announced as an event, through a transactional outbox that Debezium publishes to Kafka. A Java service keeps daily totals per meter and announces threshold crossings as events of its own; a Python service turns voltage excursions and threshold crossings into notices.

The whole backend runs with Docker Compose, or on a Kubernetes cluster (kind) from one Helm chart: Kafka, Kafka Connect and the topics run by the Strimzi operator, Prometheus and Grafana watching consumer lag and dead letters, a triage runbook with failure drills, and CI installing the chart into a throwaway cluster on every pull request.

```mermaid
flowchart LR
    Client["Client program"]
    KC["Keycloak<br/>issues access tokens"]
    Java["java-gateway<br/>Spring Boot :8081<br/>checks the token, validates, forwards"]
    Python["python-validator<br/>FastAPI :8082<br/>validates, stores, writes events<br/>to its outbox"]
    DB[("PostgreSQL :5432")]
    Connect["Kafka Connect<br/>Debezium :8083<br/>one connector per outbox"]
    Kafka["Kafka :9092"]
    Usage["usage-service<br/>Spring Boot :8084<br/>daily totals, threshold alerts"]
    Notify["notification-service<br/>Python :8087<br/>notices"]

    Client -->|"1. asks for a token"| KC
    Client -->|"2. POST /api/v1/ingest/bulk<br/>bearer token, optional Idempotency-Key"| Java
    Java -.->|"fetches public keys"| KC
    Java -->|"POST /api/v1/transform<br/>X-EAI-TOKEN"| Python
    Python -->|"readings and events,<br/>one transaction"| DB
    DB -->|"new outbox rows"| Connect
    Connect --> Kafka
    Kafka -->|"meter-readings-stored"| Usage
    Usage -->|"totals and its own outbox"| DB
    Kafka -->|"grid-alerts, usage-alerts"| Notify
    Notify --> DB
```

The design is explained in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md): the event design in its section 6, Kubernetes in section 11.

| Service | Folder | Role |
|---|---|---|
| `java-gateway` | `01-java-ingestion-service` | Spring Boot gateway: verifies the caller's token, validates the request, forwards it, and passes an `Idempotency-Key` on |
| `python-validator` | `02-python-transformation-api` | FastAPI service: validates and stores readings, remembers idempotency keys, serves the read route, and writes `ReadingsStored` and `VoltageExcursionDetected` to its outbox in the same transaction |
| `usage-service` | `03-java-usage-service` | Spring Boot 4 consumer with Spring for Apache Kafka: daily totals per meter in its own database, applied once per event; publishes `UsageThresholdExceeded` through its own outbox |
| `notification-service` | `04-python-notification-service` | Python consumer with `confluent-kafka`: one notice per voltage or usage alert in its own database; retries, dead-letter topics and replay |
| `kafka`, `kafka-connect` | images `apache/kafka`, `quay.io/debezium/connect`; on Kubernetes Strimzi's Kafka and this repository's Connect image (`deploy/kafka-connect`) | One Kafka broker (KRaft); two Debezium connectors, one per outbox, routing each event to its topic |
| `schema-registry` | image `apicurio/apicurio-registry` | The event schemas, with a backward-compatibility rule |
| `kafka-ui` | image `ghcr.io/kafbat/kafka-ui` | Kafbat UI, a web page for browsing topics, messages and consumer groups |
| Keycloak | image `quay.io/keycloak/keycloak` | Local identity provider, with a realm imported from `keycloak/eai-realm.json` |
| PostgreSQL | image `postgres:16-alpine` | Local container: one database per service |

One-shot jobs create the databases, users and topics, apply migrations, register the schemas and register the connectors, then exit.

## How this repository relates to the others

| Repository | What it demonstrates |
|---|---|
| [`enterprise-integration-azure`](https://github.com/nikmar0808/enterprise-integration-azure) | Multi-environment CI and release management: one immutable image promoted through Development, UAT and Production on virtual machines |
| [`eai-azure-poc`](https://github.com/nikmar0808/eai-azure-poc) | The same application on Azure Container Apps, with a Node and a React frontend, a gated delivery pipeline, and the vulnerability and secret remediation exercise |
| [`eai-backend-poc`](https://github.com/nikmar0808/eai-backend-poc) | The backend's testing, contract-first APIs, API security, CI quality gates, data layer, event streaming, and its deployment on Kubernetes (kind) |
| `eai-aws-poc` (this one) | The same backend deployed on AWS (work in progress) |
| [`db-lab`](https://github.com/nikmar0808/db-lab) | PostgreSQL and MongoDB from Java and Python, on made-up utility data: the learning behind this repository's data layer |

This repository was created from `eai-backend-poc` (commit `d7ef76c`) with a fresh history, as `eai-backend-poc` was once created from `eai-azure-poc`; [`docs/ORIGIN.md`](docs/ORIGIN.md) records exactly what was carried across and what changed.

## Local quickstart

Requires Docker with Compose, and about 4 GB of memory for Docker. No cloud account is needed. These commands are for Windows PowerShell, from the repository root.

```powershell
Copy-Item .env.sample .env
# Edit .env: replace the seven <replace-...> values with long random letters and digits.

# Put the values in this window's environment, and name the three Compose files once.
Get-Content .env | ForEach-Object { if ($_ -match '^[A-Z_]+=') { $k, $v = $_ -split '=', 2; Set-Item "env:$k" $v } }
$env:COMPOSE_FILE = 'docker-compose.dev.yml;docker-compose.security.yml;docker-compose.events.yml'

docker compose up -d --build --wait --wait-timeout 600
docker compose ps -a
```

The first build takes several minutes. Twenty services are listed: the nine one-shot jobs show `Exited (0)`, which is correct, and the other eleven show `Up`, most of them `(healthy)`.

```powershell
# Get a token, and send two readings through the gateway: 12 kWh in one day, and one voltage below 207 V.
$token = .\scripts\get-token.ps1
$body = '{"meter_id":"MTR-000123","grid_zone":"SOUTH-01","readings":[{"timestamp":"2026-01-01T00:00:00Z","kwh_value":12.0,"voltage":230.0},{"timestamp":"2026-01-01T00:15:00Z","kwh_value":0.5,"voltage":199.5}]}'
Invoke-RestMethod -Method Post -Uri http://127.0.0.1:8081/api/v1/ingest/bulk -ContentType application/json -Body $body -Headers @{ Authorization = "Bearer $token"; 'Idempotency-Key' = 'readme-1' } | ConvertTo-Json

# Read it back from the Python service, which uses the shared token.
Invoke-RestMethod -Uri http://127.0.0.1:8082/api/v1/meters/MTR-000123/readings -Headers @{ 'X-EAI-TOKEN' = $env:API_SECURITY_TOKEN } | ConvertTo-Json

# A second or two later: the day's total in usage-service, and two notices in notification-service
# (one for the grid zone's duty desk, one for customer care: the day crossed the 10 kWh threshold).
Invoke-RestMethod -Uri http://127.0.0.1:8084/api/v1/usage/MTR-000123/daily | ConvertTo-Json
Invoke-RestMethod -Uri 'http://127.0.0.1:8087/api/v1/notices?meter_id=MTR-000123' | ConvertTo-Json

# Remove the stack and its data.
docker compose down -v
```

| What | Where |
|---|---|
| Gateway health | http://127.0.0.1:8081/health |
| Python service health | http://127.0.0.1:8082/health |
| usage-service health | http://127.0.0.1:8084/actuator/health |
| notification-service health | http://127.0.0.1:8087/health |
| Kafbat UI: topics, messages, consumer groups and their lag | http://127.0.0.1:8090 |
| Kafka Connect: the connectors' state | http://127.0.0.1:8083/connectors?expand=status |
| Apicurio Registry's page: the event schemas | http://127.0.0.1:8086 |

`.env` is ignored by Git.

## Running on Kubernetes (kind)

The same backend also runs on a local Kubernetes cluster, installed from one Helm chart (`deploy/helm/eai`). The design is in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md), section 11.

Requires Docker Desktop with about 8 GB of memory for its Linux virtual machine (`memory=8GB` in `%USERPROFILE%\.wslconfig`), and kind, kubectl and Helm (`winget install Kubernetes.kind Kubernetes.kubectl Helm.Helm`). Stop the Compose stack first: the two use the same ports, and both together do not fit in 16 GB. `.env` is the same file the Compose stack uses.

```powershell
powershell -ExecutionPolicy Bypass -File scripts\kind-up.ps1          # the cluster (1 control plane, 2 workers) and a registry on 127.0.0.1:5001
powershell -ExecutionPolicy Bypass -File scripts\k8s-strimzi.ps1      # the Strimzi operator, which runs Kafka
powershell -ExecutionPolicy Bypass -File scripts\k8s-monitoring.ps1   # optional: Prometheus and Grafana
powershell -ExecutionPolicy Bypass -File scripts\k8s-images.ps1       # builds the five images, tagged with the commit, and pushes them
powershell -ExecutionPolicy Bypass -File scripts\k8s-helm.ps1         # the Secret from .env, then helm install (or upgrade) of the release eai
powershell -ExecutionPolicy Bypass -File scripts\k8s-forward.ps1      # port-forwards on 127.0.0.1, the same ports as Compose
powershell -ExecutionPolicy Bypass -File scripts\k8s-drill.ps1 -Check # "OK  everything in namespace eai is healthy"
```

The first run takes a while: it builds the five images and downloads Kafka's, Keycloak's and the monitoring stack's. Then the requests of the Compose quickstart above work unchanged, and so do the end-to-end tests except the resilience ones, which stop Compose services: `python -m pytest e2e -m "not resilience"`. With the monitoring stack, Prometheus is on http://127.0.0.1:9090 (its Alerts page shows `ConsumerLagHigh` and `DeadLettersArrived`) and Grafana on http://127.0.0.1:3000.

`scripts\k8s-drill.ps1` breaks one thing on purpose and repairs it; [`docs/runbooks/k8s-triage.md`](docs/runbooks/k8s-triage.md) is the triage routine for each failure.

Stopping and starting the cluster keeps its data:

```powershell
powershell -ExecutionPolicy Bypass -File scripts\k8s-forward.ps1 -Stop
docker stop eai-worker eai-worker2 eai-control-plane eai-registry
# later: docker start eai-registry eai-control-plane eai-worker eai-worker2, then k8s-drill.ps1 -Check until it says OK
```

`scripts\kind-down.ps1` deletes the cluster (`-All` also the registry and its images).

## Database changes

Each service owns its own database and its own tables. Alembic owns `python-validator`'s tables ([ADR-006](docs/adr/ADR-006-alembic-owns-the-schema.md)) and `notification-service`'s; Flyway owns `usage-service`'s. One-shot Compose jobs apply the migrations before each service starts. A reading is stored once per meter per moment, and a repeat is ignored and counted; a client that retries sends an
`Idempotency-Key` and gets the first answer ([`docs/api/README.md`](docs/api/README.md)).

## Events

| Event | Topic and key | Published by | Read by |
|---|---|---|---|
| `ReadingsStored` | `meter-readings-stored`, by meter | `python-validator` | `usage-service` |
| `VoltageExcursionDetected` | `grid-alerts`, by grid zone | `python-validator` | `notification-service` |
| `UsageThresholdExceeded` | `usage-alerts`, by meter | `usage-service` | `notification-service` |

- **Transactional outbox and change data capture.** Each publishing service writes its events into an `outbox` table in the same transaction as its own data, and a Debezium connector publishes the new rows to Kafka ([ADR-015](docs/adr/ADR-015-transactional-outbox-and-debezium.md)).
- **Contracts.** AsyncAPI documents and JSON Schemas in [`docs/api/`](docs/api/README.md), registered in Apicurio Registry with a backward-compatibility rule and checked in CI ([ADR-016](docs/adr/ADR-016-event-contracts.md)).
- **Idempotent consumers.** Delivery is at least once; each consumer records every event it applies, in the same transaction, and skips repeats. `usage-service` is also a producer, through its own outbox ([ADR-017](docs/adr/ADR-017-usage-service-consumer-and-producer.md)).
- **Failure of one party.** A consumer retries, then moves an event it cannot process to a dead-letter topic; the cause is fixed and the event replayed, while the other parties carry on ([ADR-018](docs/adr/ADR-018-notification-service-and-failure-of-one-party.md)).
- **Watching the flow.** [`scripts/kafka_lag.py`](scripts/kafka_lag.py) reports the connectors' state, the lag of every consumer group and the dead-letter counts. Run it with the end-to-end tests' Python environment: `pip install -r e2e/requirements.txt`, then `python scripts/kafka_lag.py`.

## Delivery pipeline

Three workflows in [`.github/workflows/`](.github/workflows/). Nothing is deployed to a cloud from this repository.

```mermaid
flowchart LR
    S["secret scan<br/>dependency scan"] --> BT["build and test, four services<br/>Java: tests, JaCoCo gate<br/>Python: ruff, mypy, tests, coverage gate<br/>consumers: real Kafka and PostgreSQL"]
    BT --> IS["image scan x5<br/>four services and Kafka Connect<br/>pull requests only, nothing pushed"]
    BT --> E2E["e2e: the whole stack<br/>cross-service and event-chain tests<br/>Schemathesis on both REST contracts<br/>event pipeline report"]
    BT --> KK["k8s-kind: a throwaway kind cluster<br/>the chart installed from nothing<br/>health check, e2e, unchanged upgrade"]
    CC["chart check<br/>helm lint and render<br/>alert rules unit-tested"] --> KK
    CL["contract lint<br/>Spectral, AsyncAPI, example events"]
    CB["contract breaking change<br/>oasdiff, Apicurio Registry, pull requests"]
```

| Workflow | Runs | What it does |
|---|---|---|
| `ci.yml` | every pull request; pushes to `develop` and `feature/**` | the gates in the diagram except the breaking-change check; every job is a required check on `develop` and `main`, sixteen in all, set by [`scripts/set-required-checks.ps1`](scripts/set-required-checks.ps1) |
| `contract-check.yml` | every pull request, and when its labels change | compares the REST contracts and the event schemas with the target branch's versions; a breaking change needs the label `breaking-change-approved` ([`docs/api/README.md`](docs/api/README.md)) |
| `nightly-scan.yml` | every night at 02:13 IST, and by hand | Trivy over the dependency files and all five images, rebuilt from `main` ([ADR-012](docs/adr/ADR-012-base-image-policy.md)) |

- Secret scanning combines TruffleHog (verified and unknown findings) and Gitleaks over the full history, with a project-specific rule held in a repository secret.
- Trivy scans the dependency files and each image. The build fails on CRITICAL and HIGH findings that have a fix. Findings without a fix are ignored as not actionable, and an accepted fixable finding is recorded in [`.trivyignore`](.trivyignore) with an expiry date. The Kafka Connect image, built on Strimzi's Kafka image, has an ignore file of its own for findings in Kafka's own libraries, so that they cannot hide the same findings in a service image ([ADR-020](docs/adr/ADR-020-kafka-on-strimzi.md)).
- The `e2e` job starts all twenty services, runs 53 end-to-end tests (five of them follow a batch from the gateway through both connectors to the notices), and fails if the event flow has not drained within 120 seconds afterwards. The pipeline report appears on the run's summary page.
- The `chart-check` job lints and renders the Helm chart and unit-tests its Prometheus alert rules with `promtool`. The `k8s-kind` job builds a kind cluster on the runner, installs the chart into it from nothing, gates on the same health check the laptop uses, runs the end-to-end suite against it and checks that an upgrade with nothing changed replaces no pod. It takes about 7 minutes ([ADR-019](docs/adr/ADR-019-kubernetes-packaging-and-portability.md)).
- Every change reaches `develop` through a pull request, and `develop` reaches `main` with a merge commit.
- Dependabot proposes dependency, base-image and action updates every week as pull requests into `develop`, which pass the same gates.

The scan gates were first built and proved in `eai-azure-poc`, where the findings were triaged and fixed rather than only listed (see that repository's README, section "Vulnerability and secret remediation").

## Known limitations

| Limitation | Note |
|---|---|
| The gateway and the Python service share one static token | Production adds mutual TLS or workload identity between services |
| The read route is on the Python service, not the gateway | A client that reads needs the shared token. Production puts the route behind the gateway, with a scope of its own |
| PostgreSQL runs as a local container with a named volume, holding every service's database | A production system uses a managed database per service, with backups |
| One Kafka broker, one copy of each partition, no authentication or encryption | Production runs three or more brokers with replication, TLS and access rules, or a managed Kafka service |
| Event schemas are checked in CI and in tests, not as each event is published | A schema-aware serializer (usually with Avro or Protobuf) checks every event at run time |
| Consumer lag is reported at the end of each CI run; only the Kubernetes cluster watches it all the time, and its alerts are shown, not sent | Production routes alerts through Alertmanager to an on-call channel |
| The Kubernetes cluster is kind on one laptop: three nodes that are containers on one machine, one Kafka broker, Prometheus data kept for two days in its pod | Production runs a managed cluster (EKS, AKS, GKE) over several machines and zones, with durable monitoring storage |
| On Kubernetes, passwords are in a Secret made from `.env`, which is encoded, not encrypted | Production copies them from a vault (External Secrets Operator), with access rules and etcd encryption |
| The cluster is reached only by port-forwards from the laptop | Production puts a Gateway API implementation or a cloud load balancer in front, with TLS |
| On a 16 GB laptop the cluster (about 5.5 GB) does not fit beside an editor with its extensions | It is started only for the work that needs it; CI runs it on every pull request |
| One finding in Kafka 4.3.2's own libraries (Guava), inside Strimzi's image, is accepted until 31 March 2027 | It clears with a newer Kafka and Strimzi release |
| Notices are recorded, not sent | A notification platform would deliver them |
| kWh and voltage are stored as floating-point numbers, and the migration takes a short outage | An exact `numeric` type would need its own migration and API review; expand and contract avoids the outage on a large table (ADR-006) |
| Idempotency keys and processed-event IDs are kept for ever | Production deletes them on a schedule, after the longest time a repeat may arrive |
| The gateway is on Spring Boot 3.5, past its free support | Library fixes are applied by hand as version overrides until an upgrade to Spring Boot 4, which `usage-service` already uses. Two findings in its Spring Framework 6.2, fixed only in Framework 7, are accepted until 31 March 2027 |
| The Python service carries optional Azure Monitor tracing (inactive unless `APPLICATIONINSIGHTS_CONNECTION_STRING` is set), which brings a large dependency set | To be redone vendor-neutral, with free tooling |

## What was done

- [x] Repository created, with a recorded baseline of behaviour
- [x] Contract-first OpenAPI, linting, breaking-change check
- [x] Code maturity: types, interfaces, response models
- [x] Java tests (JUnit 5, Mockito, MockMvc, WireMock, JaCoCo)
- [x] Python tests (pytest, rolling-back database fixture, Schemathesis)
- [x] Cross-service integration tests in CI
- [x] OAuth2/JWT resource server with Keycloak
- [x] Error model, versioning policy, downstream error mapping
- [x] CI gates: coverage, lint, contract, breaking change, end-to-end
- [x] Data layer: Alembic, exact moments, readings stored once, idempotency keys, typed models
- [x] Architecture document and retrospective
- [x] Kafka in Compose, topics created as code, Kafbat UI
- [x] Event contracts: AsyncAPI, JSON Schema, Apicurio Registry, CI checks
- [x] Transactional outbox with two event types, published by Debezium and routed by event kind
- [x] A consumer that is also a producer (Spring for Apache Kafka, own outbox, second connector), tested with real Kafka
- [x] A second consumer in Python (`confluent-kafka`), dead-letter topics, replay, the failure of one party
- [x] End-to-end tests through the whole event chain in CI, consumer lag
- [x] Kubernetes on kind: Deployments, a StatefulSet, Jobs, probes, requests and limits, from the Compose stack
- [x] Kafka, Kafka Connect, topics and connectors on the Strimzi operator
- [x] One Helm chart with a values file per cluster; install, upgrade, rollback
- [x] Prometheus, Grafana, Kafka Exporter: a lag dashboard and two alerts with runbook links
- [x] Failure drills and a triage runbook
- [x] The chart checked and installed into a throwaway kind cluster in CI; every CI job a required check

## Documentation

- [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md): the design, including the event flow and Kubernetes
- [`docs/runbooks/k8s-triage.md`](docs/runbooks/k8s-triage.md): triage of the backend on Kubernetes, by symptom and by alert
- [`docs/api/README.md`](docs/api/README.md): the API and event contracts and their rules
- [`docs/adr/`](docs/adr/README.md): architecture decision records
- [`docs/RETROSPECTIVE.md`](docs/RETROSPECTIVE.md): what went well and what did not
- [`docs/ORIGIN.md`](docs/ORIGIN.md): where this repository came from
