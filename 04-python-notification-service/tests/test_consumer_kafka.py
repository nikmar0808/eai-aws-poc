"""The whole consumer against a real Kafka and a real PostgreSQL: events put on the topics as Debezium would put them,
the consumer loop running on its own thread, exactly as in the service. The tests wait with eventually(), never with
fixed sleeps. Each test uses a consumer group of its own, so a test never depends on where another one stopped.
"""

import threading
import uuid
from collections.abc import Iterator

import pytest
from confluent_kafka import Consumer, ConsumerGroupTopicPartitions, TopicPartition
from confluent_kafka.admin import AdminClient

from app import consumer as consumer_module
from app.config import load
from app.consumer import NoticeConsumer
from app.replay import replay
from tests.support import eventually, new_zone, raw, read_all, send, usage_event, voltage_event

pytestmark = [pytest.mark.db, pytest.mark.kafka]


@pytest.fixture()
def running(postgres, kafka, monkeypatch) -> Iterator[NoticeConsumer]:
    """A NoticeConsumer with a new group, running on a thread; stopped and joined after the test."""
    monkeypatch.setenv("NOTIFICATION_GROUP_ID", f"notification-test-{uuid.uuid4().hex[:8]}")
    monkeypatch.setenv("NOTIFICATION_RETRY_PAUSE_SECONDS", "0.2")
    c = NoticeConsumer(load())
    t = threading.Thread(target=c.run, daemon=True)
    t.start()
    try:
        yield c
    finally:
        c.stop_event.set()
        t.join(timeout=20)


def _notice_count(conn, event_id: str) -> int:
    return conn.execute("SELECT count(*) FROM notice WHERE source_event_id = %s", (uuid.UUID(event_id),)).fetchone()[0]


def _dead_letters(kafka: str, topic: str, event_id: str) -> list[dict]:
    return [m for m in read_all(kafka, topic) if event_id in m["value"]]


def test_events_on_both_topics_become_notices(running, kafka, conn) -> None:
    v, u = voltage_event("SOUTH-01"), usage_event()
    send(kafka, "grid-alerts", v["grid_zone"], raw(v))
    send(kafka, "usage-alerts", u["meter_id"], raw(u))
    eventually(lambda: _notice_count(conn, v["event_id"]) == 1 and _notice_count(conn, u["event_id"]) == 1)


def test_the_same_event_delivered_twice_makes_one_notice(running, kafka, conn) -> None:
    e = voltage_event("EAST-03")
    send(kafka, "grid-alerts", e["grid_zone"], raw(e))
    send(kafka, "grid-alerts", e["grid_zone"], raw(e))                     # the redelivery: same event_id
    # A marker event with the same key, so the same partition, read after both (Stage 4's marker event).
    marker = voltage_event("EAST-03")
    send(kafka, "grid-alerts", marker["grid_zone"], raw(marker))
    eventually(lambda: _notice_count(conn, marker["event_id"]) == 1)
    assert _notice_count(conn, e["event_id"]) == 1


def test_a_poison_message_goes_to_the_dead_letter_topic_and_the_next_event_is_still_handled(running, kafka, conn) -> None:
    marker = uuid.uuid4().hex                                               # findable in the dead-letter topic
    send(kafka, "grid-alerts", "SOUTH-01", f"not json {marker}".encode())
    after = voltage_event("SOUTH-01")                                       # same key: same partition, behind it
    send(kafka, "grid-alerts", after["grid_zone"], raw(after))
    eventually(lambda: _notice_count(conn, after["event_id"]) == 1)        # the partition was not blocked
    [dead] = eventually(lambda: _dead_letters(kafka, "grid-alerts.DLT", marker))
    h = dead["headers"]
    assert dead["key"] == "SOUTH-01"
    assert h[consumer_module.H_TOPIC] == "grid-alerts"
    assert h[consumer_module.H_FQCN] == "app.events.InvalidEvent"
    assert h[consumer_module.H_ATTEMPTS] == "1"                             # permanent: no retries
    assert h[consumer_module.H_GROUP] == running.settings.NOTIFICATION_GROUP_ID
    assert dead["partition"] == int(h[consumer_module.H_PARTITION])        # the same partition as the original


def test_offsets_are_committed_after_the_work(running, kafka, conn) -> None:
    e = usage_event()
    send(kafka, "usage-alerts", e["meter_id"], raw(e))
    eventually(lambda: _notice_count(conn, e["event_id"]) == 1)
    running.stop_event.set()
    eventually(lambda: running.state == "stopped")
    # The group's committed offset in each partition equals the partition's end: everything read is marked done.
    admin = AdminClient({"bootstrap.servers": kafka})
    future = admin.list_consumer_group_offsets(
        [ConsumerGroupTopicPartitions(running.settings.NOTIFICATION_GROUP_ID,
                                      [TopicPartition("usage-alerts", p) for p in range(3)])])
    committed = {tp.partition: tp.offset for tp in list(future.values())[0].result().topic_partitions}
    probe = Consumer({"bootstrap.servers": kafka, "group.id": "probe"})
    ends = {p: probe.get_watermark_offsets(TopicPartition("usage-alerts", p), timeout=10)[1] for p in range(3)}
    probe.close()
    assert {p: o for p, o in committed.items() if ends[p] > 0} == {p: e for p, e in ends.items() if e > 0}


def test_one_party_fails_for_good_then_the_fix_and_the_replay(running, kafka, conn, settings, monkeypatch) -> None:
    zone = new_zone()
    e = voltage_event(zone)
    send(kafka, "grid-alerts", zone, raw(e))
    [dead] = eventually(lambda: _dead_letters(kafka, "grid-alerts.DLT", e["event_id"]))
    assert dead["headers"][consumer_module.H_FQCN] == "app.handling.UnknownRecipient"
    assert _notice_count(conn, e["event_id"]) == 0
    # The replay before the fix: the event still fails, is not committed, and is reported.
    monkeypatch.setenv("NOTIFICATION_GROUP_ID", running.settings.NOTIFICATION_GROUP_ID)
    first = replay(load(), "grid-alerts.DLT", idle_seconds=3)
    assert first["failed"] >= 1 and _notice_count(conn, e["event_id"]) == 0
    # The fix: register the zone. Then the replay applies it, and a second replay finds nothing new to do.
    conn.execute("INSERT INTO zone_contact (grid_zone, address) VALUES (%s, %s)", (zone, "duty@utility.example"))
    second = replay(load(), "grid-alerts.DLT", idle_seconds=3)
    assert second["failed"] == 0 and _notice_count(conn, e["event_id"]) == 1
    third = replay(load(), "grid-alerts.DLT", idle_seconds=3)
    assert third == {"applied": 0, "skipped": 0, "other-group": 0, "unreadable": 0, "failed": 0}
