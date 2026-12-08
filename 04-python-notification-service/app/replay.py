"""Replays notification-service's dead-lettered events, once the cause has been fixed (lesson A6).

    python -m app.replay grid-alerts.DLT        (in Compose: docker compose run --rm notification-service ...)

Reads the .DLT topic as its own consumer group, notification-service-replay, so each dead-lettered message is replayed
once; a second run finds nothing new. Each message is handled exactly as the live consumer handles it: the same
transaction, the same processed_event check. It is handled HERE, by this service, not published back to the original
topic: re-publishing would deliver it again to every other party of that topic too (lesson A6 compares the two).

A message dead-lettered by another group (its original-consumer-group header) is left alone. A message that can
never be read (InvalidEvent: not JSON, a field missing) is reported and passed over: no fix of this service can make
it readable, and it stays in the .DLT topic for its 14 days for a person to inspect. A message that fails again for
any other reason stops the run without being committed, and is reported: its cause is not fixed yet.
"""

import argparse
import logging
import sys
from typing import Any

from confluent_kafka import Consumer

from app import handling
from app.config import Settings, load
from app.consumer import DLT_SUFFIX, H_GROUP, H_TOPIC, Database
from app.events import InvalidEvent, PermanentError

log = logging.getLogger("notification.replay")


def _header(msg: Any, name: str) -> str | None:
    for key, value in msg.headers() or []:
        if key == name and value is not None:
            return value.decode("utf-8") if isinstance(value, bytes) else str(value)
    return None


def replay(settings: Settings, dlt_topic: str, idle_seconds: float = 10.0) -> dict[str, int]:
    """Replays every not-yet-replayed message of dlt_topic. Returns counts per outcome."""
    if not dlt_topic.endswith(DLT_SUFFIX):
        raise ValueError(f"{dlt_topic} is not a dead-letter topic (no {DLT_SUFFIX} suffix)")
    counts = {"applied": 0, "skipped": 0, "other-group": 0, "unreadable": 0, "failed": 0}
    db = Database(settings)
    consumer = Consumer({
        "bootstrap.servers": settings.KAFKA_BOOTSTRAP_SERVERS,
        "group.id": f"{settings.NOTIFICATION_GROUP_ID}-replay",   # its own bookmark in the .DLT topic
        "client.id": "notification-service-replay",
        "enable.auto.commit": False,
        "auto.offset.reset": "earliest",
    })
    consumer.subscribe([dlt_topic])
    idle = 0.0
    try:
        while idle < idle_seconds:                         # stop after idle_seconds without a new message
            msg = consumer.poll(1.0)
            if msg is None:
                idle += 1.0
                continue
            idle = 0.0
            if msg.error() is not None:
                log.warning("Kafka reports: %s", msg.error())
                continue
            where = f"{msg.topic()}[{msg.partition()}]@{msg.offset()}"
            if _header(msg, H_GROUP) not in (None, settings.NOTIFICATION_GROUP_ID):
                counts["other-group"] += 1                 # another party's dead letter: not ours to replay
                consumer.commit(message=msg, asynchronous=False)
                continue
            original = _header(msg, H_TOPIC) or dlt_topic.removesuffix(DLT_SUFFIX)
            try:
                outcome = handling.handle(db.get(), settings, original, msg.value())
            except InvalidEvent as e:
                counts["unreadable"] += 1                  # can never succeed: passed over, left in the .DLT topic
                log.error("%s can never be read (%s); passed over, still in %s for inspection", where, e, dlt_topic)
                consumer.commit(message=msg, asynchronous=False)
                continue
            except PermanentError as e:
                counts["failed"] += 1
                log.error("%s still fails (%s); not committed, run again once the cause is fixed", where, e)
                break                                       # keep order: later messages wait behind this one
            counts["applied" if outcome.applied else "skipped"] += 1
            log.info("%s replayed: %s %s", where, "applied" if outcome.applied else "skipped (already done)",
                     outcome.event_id)
            consumer.commit(message=msg, asynchronous=False)
    finally:
        consumer.close()
        db.reset()
    return counts


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    parser = argparse.ArgumentParser(description="Replay notification-service's dead-lettered events.")
    parser.add_argument("dlt_topic", help="for example grid-alerts.DLT")
    parser.add_argument("--idle-seconds", type=float, default=10.0, help="stop after this long with no new message")
    args = parser.parse_args()
    counts = replay(load(), args.dlt_topic, args.idle_seconds)
    print("replay of", args.dlt_topic, counts)
    return 1 if counts["failed"] else 0


if __name__ == "__main__":
    sys.exit(main())
