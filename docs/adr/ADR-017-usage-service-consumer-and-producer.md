# ADR-017: usage-service keeps daily totals idempotently and publishes its own event through its own outbox

- Status: Accepted
- Date: 1 December 2026

## Context

A utility wants each meter's consumption per day, and wants to act when a meter's day goes past a threshold. Both
follow from `ReadingsStored` ([ADR-015](ADR-015-transactional-outbox-and-debezium.md)). This is the common shape of a
**consumer that becomes a producer**: it reacts to an event, changes its own data, and announces a new fact that further
parties act on. In an asset-management system the same shape is Inventory deducting stock after an asset replacement
and, below the safety level, raising a reorder requisition.

Kafka delivers each event at least once, so the same event can arrive twice. The new fact must still be announced
exactly once, and only when the rule really fires.

## Decision

1. **A service of its own**, `usage-service` (Java 21, Spring Boot 4, Spring for Apache Kafka), in the consumer group
   `usage-service` on `meter-readings-stored`.
2. **Its own database**, `usage`, owned by its own user `usage_app`, with tables created by Flyway. No other service
   connects to it, and it reads no other service's tables.
3. **One local transaction per event,** then the offset:
   1. insert the `event_id` into `processed_event` with `ON CONFLICT DO NOTHING`; if nothing was inserted, the event was
      already applied, so the transaction ends with no change;
   2. add each reading to its meter's row in `meter_daily_usage` with an upsert that returns the new total; the row
      stays locked until the commit, so two events for the same meter and day cannot both see the old total;
   3. if the total **crossed** the threshold (below before, at or above after), insert `UsageThresholdExceeded` into its
      own `outbox`, with `caused_by_event_id` naming the `ReadingsStored` event;
   4. commit; only then is the Kafka offset committed (automatic commits are off).
4. **Its own relay.** A second Debezium connector with its own slot, `debezium_usage_outbox`, on the `usage` database
   publishes the outbox to `usage-alerts`, keyed by meter.
5. **The day is the utility's local day** (`Asia/Kolkata`), not the UTC day, and totals are exact decimals
   (`numeric(18,6)`). The threshold is a setting (`USAGE_THRESHOLD_KWH`, 10 kWh in Compose).
6. **Failures:** one try and two retries, one second apart, then the event goes to `meter-readings-stored.DLT`. Events
   that can never succeed (not JSON, the wrong shape, a value the database refuses) go there at once.
7. **An internal read endpoint,** `GET /api/v1/usage/{meterId}/daily`, without a token, published only on
   `127.0.0.1`. It exists for the end-to-end tests and for inspection, like `python-validator` behind the gateway.

## Alternatives considered

- **Send `UsageThresholdExceeded` from the code with `KafkaTemplate`.** The dual write of ADR-015 again, one level
  down: a crash between the commit and the send loses the alert, or sends it for a total that was rolled back.
- **Kafka transactions (exactly-once read, process, write).** They make consuming and producing atomic when the state
  lives in Kafka. Here the state is in PostgreSQL, so they would not cover it.
- **Kafka Streams, with the totals in a state store.** A good fit for pure stream processing, but the totals are also
  read through an endpoint and kept as business data, which a database does more simply.
- **Write the totals into `python-validator`'s database.** Faster to build, and it breaks the rule that every set of
  tables has one owner.

## Consequences

- A repeated event changes nothing and produces no second alert, because the whole transaction, outbox row included,
  happens once per `event_id`.
- An alert fires once per meter and day. Later readings above the line are not crossings.
- A crash between the database commit and the offset commit makes Kafka deliver the event again; step 1 skips it.
- `processed_event` grows with every event. A production service deletes rows older than the longest possible
  redelivery (for example, the topic's retention), on a schedule.
- One PostgreSQL server holds three services' databases here, to save memory. Production gives each service its own
  server or managed instance, which the separate databases and users already allow.
