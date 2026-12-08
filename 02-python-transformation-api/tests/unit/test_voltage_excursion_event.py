"""
What this file protects. VoltageExcursionDetected is the second contract python-validator publishes (Stage 2b), read by
grid operations (notification-service, Stage 5). The decision "is this an excursion?" is a business rule with edges
that are easy to get wrong: exactly 207 V or 253 V is inside the band; a reading with no voltage is not an excursion;
only the readings outside the band go into the event; and a batch with none produces no event at all. Building the
event is a pure function, so all of this is checked without a database.

New ideas used here.
- `@pytest.mark.parametrize` runs one test once per value in its list: here once per voltage at and around the band's
  limits. Each run is reported separately, with the value in square brackets in its name.
- `is None` compares with the one None object; it is how Python checks "no value", never `== None`.
"""
import uuid
from datetime import datetime, timedelta, timezone   # timedelta builds a fixed offset such as +05:30
from types import SimpleNamespace                    # a plain object with named attributes: a stand-in database row

import pytest

from app.services.events import MAX_VOLTAGE, MIN_VOLTAGE, outside_band, voltage_excursion_event
from tests.event_schema import VOLTAGE_EXCURSION, contract_errors

INDIA = timezone(timedelta(hours=5, minutes=30))     # the database session's time zone in this project
EVENT_ID = uuid.UUID("0B7C2E8A-3D41-4F6E-9A12-5C6D7E8F9A0B")
STORED_AT = datetime(2026, 11, 25, 10, 0, 12, 345678, tzinfo=INDIA)


def row(minute: int, voltage: float | None) -> SimpleNamespace:
    """One stand-in RETURNING row at 05:30 India time plus `minute` minutes, with this voltage."""
    return SimpleNamespace(timestamp=datetime(2026, 11, 25, 5, 30, tzinfo=INDIA) + timedelta(minutes=minute),
                           kwh_value=1.0, voltage=voltage)


@pytest.mark.parametrize(
    ("voltage", "excursion"),
    [(206.9, True), (207.0, False), (230.0, False), (253.0, False), (253.1, True), (None, False)],
)
def test_the_band_and_its_edges(voltage, excursion):
    assert outside_band(voltage) is excursion        # `is`: True and False are single objects too


def test_only_the_readings_outside_the_band_are_in_the_event():
    stored = [row(30, 258.4), row(0, 230.0), row(15, None), row(45, 199.5)]   # returned out of time order

    event = voltage_excursion_event(EVENT_ID, STORED_AT, "MTR-0001", "SOUTH-01", stored)

    assert event == {
        "event_id": "0b7c2e8a-3d41-4f6e-9a12-5c6d7e8f9a0b",              # lower case, as the schema's pattern asks
        "occurred_at": "2026-11-25T04:30:12.345678Z",                     # 10:00:12.345678 India time, in UTC
        "grid_zone": "SOUTH-01",
        "meter_id": "MTR-0001",
        "band": {"min_voltage": MIN_VOLTAGE, "max_voltage": MAX_VOLTAGE},
        "readings": [                                                     # time order; 230 V and no-voltage left out
            {"timestamp": "2026-11-25T00:30:00Z", "voltage": 258.4},      # 06:00 India time
            {"timestamp": "2026-11-25T00:45:00Z", "voltage": 199.5},      # 06:15 India time
        ],
    }
    assert contract_errors(event, VOLTAGE_EXCURSION) == []               # and its contract accepts it


def test_a_batch_without_an_excursion_has_no_event():
    stored = [row(0, 230.0), row(15, None), row(30, 207.0), row(45, 253.0)]

    assert voltage_excursion_event(EVENT_ID, STORED_AT, "MTR-0001", "SOUTH-01", stored) is None


def test_a_broken_excursion_event_is_caught_by_its_contract():
    """The check itself is proved with an event that must fail: a reading without its voltage."""
    event = voltage_excursion_event(EVENT_ID, STORED_AT, "MTR-0001", "SOUTH-01", [row(0, 199.5)])
    del event["readings"][0]["voltage"]

    assert contract_errors(event, VOLTAGE_EXCURSION) == ["readings/0: 'voltage' is a required property"]
