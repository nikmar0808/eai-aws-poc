"""The events python-validator publishes, built from the readings really stored.

Two event types, each a contract of its own in docs/api/events/ (Stage 1 and Stage 2b):
  ReadingsStored            every batch that stored at least one reading      topic meter-readings-stored, key = meter
  VoltageExcursionDetected  only when a stored reading is outside the band    topic grid-alerts, key = grid zone

This module only builds the dictionaries; ingestion.py writes them to the outbox table, in the readings' transaction.
Building is kept apart from writing so that a test can check each shape without a database.
"""

import uuid                                    # the type of the event's ID (uuid.UUID)
from collections.abc import Sequence           # a type hint: "an ordered collection", here the rows RETURNING gave back
from datetime import datetime, timezone        # timezone.utc is the UTC time zone object
from typing import Any                         # a type hint meaning "any type": the rows are SQLAlchemy Row objects

# Each event type's outbox values: (aggregatetype, type).
# aggregatetype holds the TOPIC the event belongs on. Debezium's own convention is one topic per aggregate (a
# "meter-events" topic, say); this project's convention is one topic per event type, named in the AsyncAPI document,
# so the column carries that channel's name and the connector routes by it (Stage 3). type becomes a Kafka header.
READINGS_STORED = ("meter-readings-stored", "ReadingsStored")
VOLTAGE_EXCURSION = ("grid-alerts", "VoltageExcursionDetected")

# The safe voltage band: 230 V nominal, plus or minus 10 %. A reading exactly on a limit is inside the band.
# The REST contract accepts 100 to 300 V (a reading outside that is refused as bad data); inside that range, a reading
# outside this band is accepted and stored, and is exactly what grid operations want to hear about.
MIN_VOLTAGE = 207.0
MAX_VOLTAGE = 253.0


def utc_text(moment: datetime) -> str:
    """An exact moment as RFC 3339 text in UTC, ending in Z: 2026-11-25T00:00:00Z.

    The database returns timestamptz values in its session time zone (Asia/Kolkata here), for example
    05:30:00+05:30. astimezone(timezone.utc) turns that into the same moment written in UTC.
    """
    # Three steps in one line:
    #   astimezone(timezone.utc)  the same moment, written in UTC:        2026-11-25 00:00:00+00:00
    #   isoformat()               as RFC 3339 text:                       2026-11-25T00:00:00+00:00
    #                             (microseconds are added only when there are any: ...00:00.123456+00:00)
    #   replace("+00:00", "Z")    the shorter way of writing UTC:          2026-11-25T00:00:00Z
    return moment.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")


def readings_stored_event(
    event_id: uuid.UUID, occurred_at: datetime, meter_id: str, grid_zone: str, stored: Sequence[Any]
) -> dict[str, Any]:
    """The event for one batch. `stored` holds the rows the INSERT really added (its RETURNING rows).

    Each row has .timestamp, .kwh_value and .voltage. The readings are sorted by time, so the same batch always gives
    the same event whatever order the database returned the rows in. voltage is always present, None when there was
    none, because the schema requires the field (it may be null).

    A pure function: the ID and the time are passed in, never made here, so the same input always gives the same
    output and a test can write the expected event out in full.
    """
    # sorted(...) returns a new list ordered by each row's timestamp. "lambda row: row.timestamp" is a small unnamed
    # function: given a row, return its timestamp. SQL does not promise RETURNING's row order, hence the sort.
    readings = sorted(stored, key=lambda row: row.timestamp)
    return {                                             # a Python dict: becomes the JSON object of the contract
        "event_id": str(event_id),                       # str() of a UUID is lower-case, as the schema's pattern asks
        "occurred_at": utc_text(occurred_at),            # when the readings were stored, in UTC
        "meter_id": meter_id,
        "grid_zone": grid_zone,
        # A list comprehension: one small dict per stored row, in the sorted order.
        "readings": [
            {"timestamp": utc_text(row.timestamp), "kwh_value": row.kwh_value, "voltage": row.voltage}   # None -> null
            for row in readings
        ],
    }


def outside_band(voltage: float | None) -> bool:
    """True when a voltage was measured and lies outside the safe band. No voltage is not an excursion."""
    return voltage is not None and (voltage < MIN_VOLTAGE or voltage > MAX_VOLTAGE)


def voltage_excursion_event(
    event_id: uuid.UUID, occurred_at: datetime, meter_id: str, grid_zone: str, stored: Sequence[Any]
) -> dict[str, Any] | None:
    """The VoltageExcursionDetected event for one batch, or None when no stored reading is outside the band.

    Built from the same RETURNING rows as ReadingsStored, so a repeated reading (already stored, so not returned) can
    never raise an excursion a second time. Only the readings outside the band are listed, with only the fields grid
    operations need; the band's limits are included so a consumer needs no settings of its own to read the event.
    Pure, like readings_stored_event.
    """
    # A generator expression filtered by outside_band, sorted by time: the excursions only.
    excursions = sorted((row for row in stored if outside_band(row.voltage)), key=lambda row: row.timestamp)
    if not excursions:                                   # nothing outside the band: no event at all
        return None
    return {
        "event_id": str(event_id),
        "occurred_at": utc_text(occurred_at),
        "grid_zone": grid_zone,                          # the event's key: grid operations work per zone
        "meter_id": meter_id,                            # which meter saw it
        "band": {"min_voltage": MIN_VOLTAGE, "max_voltage": MAX_VOLTAGE},
        "readings": [{"timestamp": utc_text(row.timestamp), "voltage": row.voltage} for row in excursions],
    }
