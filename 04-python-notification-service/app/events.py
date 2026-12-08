"""Reading the two kinds of event notification-service consumes. The only module that knows their JSON shape.

A tolerant reader, as usage-service's ReadingsStored record: it checks the fields this service needs and ignores
any others, so a field a producer adds later (a BACKWARD-compatible change the registry allows) is no error here.
The contracts are docs/api/events/voltage-excursion-detected.schema.json and usage-threshold-exceeded.schema.json;
tests/test_events.py reads their example files.
"""

import json
import uuid
from dataclasses import dataclass
from datetime import date, datetime
from decimal import Decimal
from typing import Any

# The topics, as in kafka/create-topics.sh and the AsyncAPI documents. Contracts, so constants, not settings.
GRID_ALERTS = "grid-alerts"
USAGE_ALERTS = "usage-alerts"
TOPICS = (GRID_ALERTS, USAGE_ALERTS)


class PermanentError(Exception):
    """The event can never be processed as it is: retrying cannot help, so it goes to the dead-letter topic at once."""


class InvalidEvent(PermanentError):
    """The bytes are not an event of the expected kind (not JSON, a required field missing or of the wrong type)."""


@dataclass(frozen=True)
class Excursion:
    timestamp: datetime          # the reading's moment, UTC
    voltage: Decimal             # Decimal: the value exactly as written in the event


@dataclass(frozen=True)
class VoltageExcursionDetected:
    event_id: uuid.UUID
    grid_zone: str               # also the Kafka key of grid-alerts
    meter_id: str
    min_voltage: Decimal         # the band the producer compared with; carried in the event (Stage 2b)
    max_voltage: Decimal
    readings: tuple[Excursion, ...]


@dataclass(frozen=True)
class UsageThresholdExceeded:
    event_id: uuid.UUID
    meter_id: str                # also the Kafka key of usage-alerts
    usage_date: date             # the India day whose total crossed the threshold
    threshold_kwh: Decimal
    total_kwh: Decimal
    caused_by_event_id: uuid.UUID   # the ReadingsStored event that crossed it (Stage 4, lesson A6)


Event = VoltageExcursionDetected | UsageThresholdExceeded


def _object(raw: bytes | None) -> dict[str, Any]:
    """The event's JSON object. parse_float=Decimal keeps 199.5 as exactly 199.5, as BigDecimal does in Java."""
    if raw is None:
        raise InvalidEvent("the message has no value")
    try:
        value = json.loads(raw, parse_float=Decimal)
    except (UnicodeDecodeError, json.JSONDecodeError) as e:
        raise InvalidEvent(f"not JSON: {e}") from e
    if not isinstance(value, dict):
        raise InvalidEvent("not a JSON object")
    return value


def _field(obj: dict[str, Any], name: str) -> Any:
    if obj.get(name) is None:
        raise InvalidEvent(f"field {name} is missing")
    return obj[name]


def _text(obj: dict[str, Any], name: str) -> str:
    value = _field(obj, name)
    if not isinstance(value, str) or not value.strip():
        raise InvalidEvent(f"field {name} must be a non-empty string")
    return value


def _number(obj: dict[str, Any], name: str) -> Decimal:
    value = _field(obj, name)
    # bool is a subclass of int in Python: true would otherwise pass as 1.
    if isinstance(value, bool) or not isinstance(value, (int, Decimal)):
        raise InvalidEvent(f"field {name} must be a number")
    return Decimal(value)


def _uuid(obj: dict[str, Any], name: str) -> uuid.UUID:
    try:
        return uuid.UUID(_text(obj, name))
    except ValueError as e:
        raise InvalidEvent(f"field {name} is not a UUID") from e


def _moment(obj: dict[str, Any], name: str) -> datetime:
    text = _text(obj, name)
    try:
        moment = datetime.fromisoformat(text)          # Python 3.11 and later accept the trailing Z
    except ValueError as e:
        raise InvalidEvent(f"field {name} is not a date-time") from e
    if moment.tzinfo is None:
        raise InvalidEvent(f"field {name} has no offset")   # the contract's rule: every moment carries one
    return moment


def read_voltage_excursion(raw: bytes | None) -> VoltageExcursionDetected:
    obj = _object(raw)
    band = _field(obj, "band")
    readings = _field(obj, "readings")
    if not isinstance(band, dict):
        raise InvalidEvent("field band must be an object")
    if not isinstance(readings, list) or not readings:
        raise InvalidEvent("field readings must be a non-empty list")
    if not all(isinstance(r, dict) for r in readings):
        raise InvalidEvent("every entry of readings must be an object")
    return VoltageExcursionDetected(
        event_id=_uuid(obj, "event_id"),
        grid_zone=_text(obj, "grid_zone"),
        meter_id=_text(obj, "meter_id"),
        min_voltage=_number(band, "min_voltage"),
        max_voltage=_number(band, "max_voltage"),
        readings=tuple(Excursion(_moment(r, "timestamp"), _number(r, "voltage")) for r in readings),
    )


def read_usage_threshold_exceeded(raw: bytes | None) -> UsageThresholdExceeded:
    obj = _object(raw)
    try:
        usage_date = date.fromisoformat(_text(obj, "usage_date"))
    except ValueError as e:
        raise InvalidEvent("field usage_date is not a date") from e
    return UsageThresholdExceeded(
        event_id=_uuid(obj, "event_id"),
        meter_id=_text(obj, "meter_id"),
        usage_date=usage_date,
        threshold_kwh=_number(obj, "threshold_kwh"),
        total_kwh=_number(obj, "total_kwh"),
        caused_by_event_id=_uuid(obj, "caused_by_event_id"),
    )


def read(topic: str, raw: bytes | None) -> Event:
    """The event on a message, read by the rules of its topic. A topic this service does not know is an error too."""
    if topic == GRID_ALERTS:
        return read_voltage_excursion(raw)
    if topic == USAGE_ALERTS:
        return read_usage_threshold_exceeded(raw)
    raise InvalidEvent(f"no reader for topic {topic}")
