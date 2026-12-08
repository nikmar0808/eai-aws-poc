"""Contract tests of the reader, without Docker (lesson A9).

As a consumer, notification-service must read every valid example event its producers publish in docs/api: if a
producer's contract changes in a way this reader cannot follow, this fails here, before any Kafka is involved. And the
test events the other tests build must themselves satisfy those contracts, or the tests would prove nothing.
"""

import json
from pathlib import Path
from uuid import UUID

import pytest
from jsonschema import Draft7Validator

from app import events
from app.events import InvalidEvent
from tests.support import raw, usage_event, voltage_event

EVENTS = Path(__file__).resolve().parents[2] / "docs" / "api" / "events"      # the repository's shared contracts


def _examples(kind: str) -> list[Path]:
    found = sorted((EVENTS / "examples" / kind).glob("valid-*.json"))
    assert found, f"no examples for {kind}"
    return found


@pytest.mark.parametrize("path", _examples("voltage-excursion-detected"), ids=lambda p: p.name)
def test_every_valid_voltage_example_of_the_producer_can_be_read(path: Path) -> None:
    e = events.read(events.GRID_ALERTS, path.read_bytes())
    assert isinstance(e, events.VoltageExcursionDetected)
    assert e.readings and all(r.timestamp.tzinfo is not None for r in e.readings)


@pytest.mark.parametrize("path", _examples("usage-threshold-exceeded"), ids=lambda p: p.name)
def test_every_valid_usage_example_of_the_producer_can_be_read(path: Path) -> None:
    e = events.read(events.USAGE_ALERTS, path.read_bytes())
    assert isinstance(e, events.UsageThresholdExceeded)
    assert e.total_kwh >= e.threshold_kwh


@pytest.mark.parametrize("schema, build", [
    ("voltage-excursion-detected.schema.json", voltage_event),
    ("usage-threshold-exceeded.schema.json", usage_event),
], ids=["voltage", "usage"])
def test_the_events_the_tests_build_satisfy_the_contracts(schema: str, build) -> None:
    validator = Draft7Validator(json.loads((EVENTS / schema).read_text("utf-8")),
                                format_checker=Draft7Validator.FORMAT_CHECKER)
    assert [e.message for e in validator.iter_errors(build())] == []


def test_numbers_are_read_exactly() -> None:
    e = events.read_voltage_excursion(raw(voltage_event(voltages=(199.5, 258.4))))
    assert [str(r.voltage) for r in e.readings] == ["199.5", "258.4"]          # Decimal, not 199.49999...


def test_a_field_a_producer_adds_later_is_ignored() -> None:
    event = usage_event()
    event["new_field"] = 42
    assert events.read(events.USAGE_ALERTS, raw(event)).event_id == UUID(event["event_id"])   # the tolerant reader


def _broken(change) -> bytes:
    event = voltage_event()
    change(event)
    return raw(event)


@pytest.mark.parametrize("value", [
    None,
    b"not json",
    b"[1, 2]",
    _broken(lambda e: e.pop("event_id")),
    _broken(lambda e: e.update(event_id="not-a-uuid")),
    _broken(lambda e: e.update(readings=[])),
    _broken(lambda e: e.update(readings=["text"])),
    _broken(lambda e: e["readings"][0].update(timestamp="2026-11-25T00:00:00")),   # no offset
    _broken(lambda e: e["readings"][0].update(voltage="199.5")),                  # a number as text
    _broken(lambda e: e["band"].update(min_voltage=True)),                         # true is not a number here
    _broken(lambda e: e.update(band="207-253")),
], ids=["no value", "not json", "not an object", "no event_id", "bad uuid", "no readings", "reading not an object",
        "no offset", "voltage as text", "band as bool", "band as text"])
def test_unusable_voltage_events_are_refused(value: bytes | None) -> None:
    with pytest.raises(InvalidEvent):
        events.read(events.GRID_ALERTS, value)


def test_unusable_usage_events_are_refused() -> None:
    event = usage_event()
    event["usage_date"] = "25/11/2026"
    with pytest.raises(InvalidEvent):
        events.read(events.USAGE_ALERTS, raw(event))


def test_a_topic_without_a_reader_is_refused() -> None:
    with pytest.raises(InvalidEvent):
        events.read("meter-readings-stored", raw(usage_event()))
