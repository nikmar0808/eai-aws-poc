# ADR-015: Events leave each service through a transactional outbox, published by Debezium and routed by event kind

- Status: Accepted. On Kubernetes, the same connectors run as Strimzi resources
  ([ADR-020](ADR-020-kafka-on-strimzi.md)); the decision itself is unchanged.
- Date: 1 December 2026

## Context

`python-validator` stores meter readings in PostgreSQL and answers the gateway. Other parties need to know what was
stored: a service that keeps daily totals, and one that warns a grid zone's duty desk when a voltage is out of range.
They must not be called one by one from the request, and they must not read `python-validator`'s tables.

The service could publish to Kafka after its database commit. That is a **dual write**: the commit and the send are two
separate actions, and no transaction covers both. A crash between them loses the event, or, if the send comes first,
announces readings that were never stored. The same problem appears again in every service that changes its own data
and tells others about it.

## Decision

1. **The event is written in the business transaction.** `python-validator` inserts its events into a table `outbox`
   in the same transaction as the readings and the idempotency key. Either all of them are committed, or none is.
2. **One row per event.** The row's `id` is the event's `event_id`; `aggregatetype` names the topic; `aggregateid` is
   the Kafka key; `type` is the event type; `payload` (JSONB) is the event itself. Rows are only inserted, never
   changed. `scripts/outbox-clean-up.sql` removes old rows.
3. **Only stored readings produce events.** A batch that stored at least one reading writes `ReadingsStored`. A batch in
   which a stored reading's voltage is outside 207 to 253 V also writes `VoltageExcursionDetected`. A repeated request
   stores nothing and writes nothing.
4. **Debezium publishes the rows.** A Debezium PostgreSQL connector in Kafka Connect reads the outbox through logical
   decoding (`wal_level=logical`, the `pgoutput` plug-in, a publication on `outbox` only, inserts only, the replication
   slot `debezium_outbox`). Debezium's outbox event router sends each row to the topic named in `aggregatetype`, with
   `aggregateid` as the key and the event ID and type as headers.
5. **One topic per event type, with a key chosen per event.** `meter-readings-stored` is keyed by meter, so one meter's
   events stay in order; `grid-alerts` is keyed by grid zone, the unit a duty desk works in. Three partitions and seven
   days' retention each. The topics are created by a one-shot job, and the broker does not create topics on its own,
   so a wrongly routed event fails loudly instead of creating a stray topic.
6. **Every publishing service owns its outbox and its relay.** `usage-service` has its own `outbox` table in its own
   database and its own connector and slot (`debezium_usage_outbox`), run by the same Kafka Connect worker
   ([ADR-017](ADR-017-usage-service-consumer-and-producer.md)). A service never writes another service's outbox.

## Alternatives considered

- **Send to Kafka from the code, after the commit.** The dual write described above.
- **A polling publisher.** A scheduled job reads unsent rows, sends them and marks them sent. No change to the
  database's settings and no Kafka Connect, but it adds polling load, an update per event, and its own ordering and
  crash-recovery logic. A reasonable choice where logical decoding is not available.
- **Kafka transactions.** They make several Kafka writes atomic, but cannot include a PostgreSQL commit.
- **One topic for every event, told apart by a header.** Every party would read and discard events it does not want,
  and retention, partitions and access could not differ per event type.

## Consequences

- Delivery is **at least once**: after a restart, Debezium can publish a row again. Every consumer skips an `event_id`
  it has already processed.
- Two events from one transaction are both published once it commits, but on different topics with different keys. A
  consumer must not expect to read them together or in a given order.
- Events arrive about a second after the commit (Debezium polls every 500 ms by default). Screens that must show a
  result at once read the source service, not a downstream copy.
- A replication slot keeps the database's write-ahead log until the connector has read it. A connector stopped for a
  long time fills the disk, so slot lag must be monitored, and a retired connector's slot dropped.
- When PostgreSQL restarts, Debezium retries without limit, ten seconds apart, and resumes from the slot. Its state
  stays `RUNNING` while it retries, so its log, not only its status, shows the outage.
- Production alternatives: the same design on Kafka Connect run by Strimzi on Kubernetes, Amazon MSK Connect or
  Confluent Cloud's managed connectors; a cloud provider's change data capture service; or an outbox library inside the
  application (for example Eventuate Tram, which can poll the table or read the log).
