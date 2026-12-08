"""Test helpers: events in exactly the producers' format, and waiting without fixed sleeps.

Every builder makes a new event_id unless one is given, as the producers do, and every test uses meters and zones of
its own (new_meter, new_zone), so tests that share one database and one Kafka never see each other's rows.
"""

import json
import time
import uuid
from collections.abc import Callable
from typing import Any, TypeVar

from confluent_kafka import Consumer, Producer

T = TypeVar("T")


def new_meter(prefix: str = "MTR-N-") -> str:
    """A meter ID nobody else uses in this run: MTR-N- and 8 hex digits, 14 characters (the contract allows 20)."""
    return prefix + uuid.uuid4().hex[:8].upper()


def new_zone(prefix: str = "ZONE-") -> str:
    """A grid zone nobody has registered: no zone_contact row exists for it."""
    return prefix + uuid.uuid4().hex[:8].upper()


def voltage_event(grid_zone: str = "SOUTH-01", meter_id: str | None = None, event_id: str | None = None,
                  voltages: tuple[float, ...] = (199.5,)) -> dict[str, Any]:
    """A VoltageExcursionDetected event, as python-validator writes it (Stage 2b)."""
    return {
        "event_id": event_id or str(uuid.uuid4()),
        "occurred_at": "2026-11-25T04:30:12.345678Z",
        "grid_zone": grid_zone,
        "meter_id": meter_id or new_meter(),
        "band": {"min_voltage": 207.0, "max_voltage": 253.0},
        "readings": [{"timestamp": f"2026-11-25T00:{15 * i:02d}:00Z", "voltage": v} for i, v in enumerate(voltages)],
    }


def usage_event(meter_id: str | None = None, event_id: str | None = None, total_kwh: float = 10.4) -> dict[str, Any]:
    """A UsageThresholdExceeded event, as usage-service writes it (Stage 4)."""
    return {
        "event_id": event_id or str(uuid.uuid4()),
        "occurred_at": "2026-11-25T09:12:00.123456Z",
        "meter_id": meter_id or new_meter(),
        "usage_date": "2026-11-25",
        "threshold_kwh": 10.0,
        "total_kwh": total_kwh,
        "caused_by_event_id": str(uuid.uuid4()),
    }


def raw(event: dict[str, Any]) -> bytes:
    """The event as a Kafka value: JSON text in UTF-8, as Debezium's outbox router publishes it."""
    return json.dumps(event).encode("utf-8")


def eventually(check: Callable[[], T], timeout: float = 30.0, every: float = 0.1) -> T:
    """Calls check until it returns something truthy, or fails after timeout seconds. Python's Awaitility (Stage 4,
    lesson A10): no fixed sleeps, and a passing test finishes as soon as the condition holds."""
    deadline = time.monotonic() + timeout
    last: T | None = None
    while time.monotonic() < deadline:
        last = check()
        if last:
            return last
        time.sleep(every)
    raise AssertionError(f"condition not met within {timeout} s (last value: {last!r})")


def send(bootstrap: str, topic: str, key: str, value: bytes) -> None:
    """Puts one message on a topic and waits for the broker's confirmation, the way Debezium would have."""
    p = Producer({"bootstrap.servers": bootstrap})
    errors: list[Any] = []
    p.produce(topic, key=key, value=value, on_delivery=lambda err, _m: errors.append(err))
    p.flush(10)
    assert errors == [None], f"not delivered: {errors}"


def read_all(bootstrap: str, topic: str, idle: float = 3.0) -> list[dict[str, Any]]:
    """Every message on a topic, read from the beginning by a new group: key, value, partition and headers as text."""
    c = Consumer({"bootstrap.servers": bootstrap, "group.id": f"reader-{uuid.uuid4()}",
                  "auto.offset.reset": "earliest", "enable.auto.commit": False})
    c.subscribe([topic])
    out: list[dict[str, Any]] = []
    quiet_since = time.monotonic()
    try:
        while time.monotonic() - quiet_since < idle:
            m = c.poll(0.5)
            if m is None or m.error() is not None:
                continue
            quiet_since = time.monotonic()
            out.append({
                "key": (m.key() or b"").decode(),
                "value": (m.value() or b"").decode(),
                "partition": m.partition(),
                "headers": {k: (v or b"").decode() for k, v in (m.headers() or [])},
            })
    finally:
        c.close()
    return out
