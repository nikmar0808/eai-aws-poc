# ADR-018: notification-service is a further party in Python; a party that fails retries, dead-letters and replays on its own

- Status: Accepted
- Date: 1 December 2026

## Context

Voltage excursions and threshold crossings must reach people: a grid zone's duty desk, and customer care. Several
parties now react to the same events independently. Sooner or later one of them fails on an event that the others have
already processed: in an asset replacement, Finance rejects the event (an unknown cost centre) after Inventory has
already deducted the stock. Nothing can be rolled back across services, and one bad event must not stop a consumer
for ever.

## Decision

1. **A fourth service, in Python**, `notification-service` (Python 3.14, the `confluent-kafka` client, FastAPI for a
   read endpoint, Alembic for its tables). It reads `grid-alerts` and `usage-alerts` as the consumer group
   `notification-service`. Neither producer knows it exists: a new party is a new consumer group.
2. **Its own database**, `notification`, owned by `notification_app`, with `notice` (what would be sent to whom),
   `zone_contact` (the duty desk of each grid zone) and `processed_event`. One notice per event: `processed_event`
   skips a repeat, and `notice.source_event_id` is unique as a second line of defence. Nothing is actually sent.
3. **Offsets are committed by the code,** after the database commit, never on a timer.
4. **Failures are sorted into two kinds.** A permanent failure (an event that breaks its contract, or a grid zone with
   no duty desk) goes to the topic's dead-letter topic, `<topic>.DLT`, at once. Any other failure is tried up to three
   times, one second apart, then dead-lettered. The copy keeps the original key and partition and gains headers saying
   where it came from, which group failed and why. The offset is committed only after the broker has confirmed the
   copy; if it cannot be confirmed, the consumer stops without committing, and `/health` answers 503.
5. **Replay is a command, under a group of its own:** `python -m app.replay <topic>.DLT`, reading as
   `notification-service-replay`. It replays only this service's own dead letters, and `processed_event` makes a
   message that was already applied harmless.
6. **No rollback across parties.** While `notification-service` fails and replays, `usage-service` has counted the
   readings and is not touched. If the business must undo something another party already did, that is a new event, a
   **compensating event** (for example "readings voided"), never a distributed transaction.
7. `usage-service` uses the same rules, written with Spring for Apache Kafka's `DefaultErrorHandler` and
   `DeadLetterPublishingRecoverer` ([ADR-017](ADR-017-usage-service-consumer-and-producer.md)).

## Alternatives considered

- **Retry for ever.** A single poison event blocks its partition, and every later event in it waits.
- **Automatic offset commits.** An event can be committed before it is processed, and lost if the process stops.
- **Retry topics** (non-blocking retries: a failed event moves to a delayed topic and the partition carries on). Useful
  when one key's events may be handled out of order, which a running total and a notice list do not allow here.
- **A second Java service.** It would repeat what `usage-service` shows. Python shows the same rules with another
  client library, one to one.
- **A distributed transaction (two-phase commit) across the parties.** Not offered by Kafka, and it would couple every
  party's availability to every other's.

## Consequences

- A dead letter needs a person: someone reads it, fixes the cause, and replays. The dead-letter counts are reported at
  the end of every end-to-end run in CI, and in production would raise an alert on the first new message.
- Every replayed or repeated event is safe only because both consumers are idempotent.
- A message that is not even JSON cannot be replayed and stays in the dead-letter topic until its retention ends
  (14 days).
- Production alternatives: a notification platform behind this service (an e-mail or SMS provider, a push service);
  dead-letter dashboards with a runbook and an approval step for replay; a workflow engine for business processes that
  need compensations in several steps (the saga pattern, for example with Temporal or Camunda).
