# Architecture decision records

| ADR | Title | Status |
|---|---|---|
| [001](ADR-001-fresh-history-copies.md) | POC repositories are fresh-history copies | Accepted |
| [002](ADR-002-branching-model.md) | Branching model and merge methods | Accepted |
| [003](ADR-003-repository-visibility.md) | Repository visibility | Accepted |
| [004](ADR-004-contract-first-openapi.md) | contract-first APIs | Accepted |
| [005](ADR-005-gateway-oauth2-resource-server.md) | Gateway is an OAuth2 resource server, authenticated by Keycloak-issued JWTs | Accepted |
| [006](ADR-006-alembic-owns-the-schema.md) | Alembic owns the schema; the service no longer creates tables at start-up | Accepted |
| [010](ADR-010-poc2-separate-repository.md) | POC 2 is carried out in a separate repository | Accepted |
| [011](ADR-011-problem-details.md) | One error format, RFC 9457 problem details, in both services | Accepted |
| [012](ADR-012-base-image-policy.md) | Base images by version tag, updated at build time, scanned every night, proposed by Dependabot | Accepted |
| [015](ADR-015-transactional-outbox-and-debezium.md) | Events leave each service through a transactional outbox, published by Debezium and routed by event kind | Accepted |
| [016](ADR-016-event-contracts.md) | Event contracts in AsyncAPI and JSON Schema, registered with a backward rule, checked in CI and tests | Accepted |
| [017](ADR-017-usage-service-consumer-and-producer.md) | usage-service keeps daily totals idempotently and publishes its own event through its own outbox | Accepted |
| [018](ADR-018-notification-service-and-failure-of-one-party.md) | notification-service is a further party in Python; a party that fails retries, dead-letters and replays on its own | Accepted |
| [019](ADR-019-kubernetes-packaging-and-portability.md) | The backend is deployed to Kubernetes as one Helm chart, with one values file per cluster, and proved on kind locally and in CI | Accepted |
| [020](ADR-020-kafka-on-strimzi.md) | On Kubernetes, Kafka, Kafka Connect, the topics and the connectors are run by the Strimzi operator, with a Connect image built like the service images | Accepted |
| [021](ADR-021-configuration-secrets-and-entry.md) | On Kubernetes, settings come from one ConfigMap, passwords from one Secret made from .env outside the chart, and the laptop reaches the services by port-forward | Accepted |
| [022](ADR-022-poc6-separate-repository.md) | POC 6 (the backend on AWS) is carried out in a separate repository, created from eai-backend-poc | Accepted |
| [023](ADR-023-aws-access-terraform-and-publishing.md) | AWS is reached without stored keys; Terraform runs in HCP Terraform; CI publishes images and the chart to ECR | Accepted |
| [024](ADR-024-secrets-on-aws.md) | On AWS, the passwords live in Parameter Store, made by Terraform without entering its state, and reach the cluster through the External Secrets Operator with the machine's role | Accepted |
| [025](ADR-025-front-door-on-aws.md) | On AWS, the public reaches the backend only through API Gateway, which reaches the machine through a VPC Link and AWS Cloud Map; Keycloak publishes that address as its token issuer | Accepted |
| [026](ADR-026-deploy-job-on-aws.md) | On AWS, a build is deployed by a CI job after a person approves it, through one Systems Manager document that upgrades, judges health and rolls back by itself | Accepted |

Numbers 007, 013 and 014 are in [`db-lab`](https://github.com/nikmar0808/db-lab/tree/main/docs/adr) (where audit data lives; the lab's repository and branching; local MongoDB and Atlas). Numbers 008 and 009 belong to
`eai-azure-poc` (edge layer, Azure delivery pipeline) and are not copied here.
