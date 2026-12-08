# ADR-016: Event contracts in AsyncAPI and JSON Schema, registered with a backward rule, checked in CI and tests

- Status: Accepted
- Date: 1 December 2026

## Context

The REST APIs are contract-first ([ADR-004](ADR-004-contract-first-openapi.md)). Events need the same, for a stronger
reason: a REST client finds out about a breaking change at once, from an error; a consumer finds out when an event it
cannot read arrives, possibly days later, and possibly from a topic that still holds a week of older events. The
events are read by two languages, Java in `usage-service` and Python in `notification-service`.

## Decision

1. **One AsyncAPI 3.0 document per service, describing its own side.** `events.asyncapi.yaml` (what `python-validator`
   publishes), `usage-events.asyncapi.yaml` (what `usage-service` reads and publishes) and
   `notification-events.asyncapi.yaml` (what `notification-service` reads, and its dead-letter topics). Each names the
   topics, keys, headers and partitions.
2. **One JSON Schema (draft-07) per event type**, in `docs/api/events/`: `readings-stored`, `voltage-excursion-detected`
   and `usage-threshold-exceeded`. Every AsyncAPI document refers to the same schema files, so two documents can never
   disagree about a payload. Unknown fields are refused, and every event carries an `event_id`; a derived event also
   carries `caused_by_event_id`, the event that caused it.
3. **Example events beside each schema**, valid and invalid, named for what they show. A check fails if a valid
   example is refused or an invalid one accepted.
4. **Apicurio Registry holds the schemas** as `default/<topic>-value`, with a validity rule and the compatibility rule
   **BACKWARD**: a new version must be able to read every event written with the previous one. Adding an optional
   field passes; adding a required one is refused.
5. **CI enforces it.** `contract-lint` validates the three AsyncAPI documents and runs the examples check;
   `contract-breaking-change` offers each changed schema to a throwaway registry as the next version after the target
   branch's, and fails if the registry refuses it. The label `breaking-change-approved` skips the check, as for REST.
6. **The services' tests check real events against the schemas**: the events `python-validator` and `usage-service`
   build, and the events the consumers accept and refuse.
7. **No check against the registry at run time.** The Kafka Connect converters move JSON unchanged, and no producer
   or consumer asks the registry for a schema.

## Alternatives considered

- **Avro with a schema registry and a schema-aware converter.** The usual choice for high volumes: compact binary
  messages, each carrying a schema ID, checked as it is written. It adds a converter to the Kafka Connect image and
  makes the registry a dependency of every publish. JSON keeps events readable with any tool, which suits a system
  this size.
- **Protobuf.** Similar trade-offs to Avro, common where teams already use gRPC.
- **Checking each event at run time** (a converter, or the producer validating before it writes the outbox row). A
  producer that refuses to store readings because of an event bug is rarely the right trade-off, and the events are
  built by small functions that the tests check against the schemas on every run.
- **CloudEvents envelopes.** A standard set of event attributes (`id`, `source`, `type`, `time`). Worth adopting when
  events cross organisations; here the outbox headers carry the same information.

## Consequences

- An event that slipped past the tests would reach its topic: the router moves bytes and does not read contracts. A
  hand-written outbox row that matched no schema was published exactly as written.
- BACKWARD protects consumers that upgrade first. A change that needs producers to upgrade first (FORWARD) or both
  orders (FULL) needs the rule changed, which is a decision of its own.
- Breaking a contract is still possible, deliberately: a new event type or a new topic, published beside the old one
  until every consumer has moved.
- Production alternatives: Confluent Schema Registry, AWS Glue Schema Registry or Azure Event Hubs' schema registry,
  with Avro or Protobuf and schema-aware serializers; an event catalogue generated from the AsyncAPI documents.
