"""The consumer's unit of work: one event, one local transaction (lesson A2). The same four steps as usage-service's
UsageService.apply, in a second language:

    1. read the event                         a malformed one raises InvalidEvent: a permanent failure
    2. skip it if its ID was processed before (idempotent consumer)
    3. work out the notice                    a grid zone nobody has registered raises UnknownRecipient: permanent
    4. insert the notice                      and commit, together with the processed-event row

If step 3 or 4 fails, the transaction rolls back, processed-event row included, so a fixed copy can still be applied
later: that is what makes the replay of lesson A6 work.
"""

from dataclasses import dataclass
from typing import Any

import psycopg

from app import events, store
from app.config import Settings
from app.events import PermanentError, UsageThresholdExceeded, VoltageExcursionDetected


class UnknownRecipient(PermanentError):
    """No contact is registered for the event's grid zone. Retrying cannot help; registering the zone and replaying
    the event does. The asset replacement's "unknown cost centre" in Finance (lesson A5)."""


@dataclass(frozen=True)
class Outcome:
    applied: bool          # False: a repeat, skipped
    event_id: str
    kind: str


def _voltage_notice(conn: psycopg.Connection[Any], e: VoltageExcursionDetected) -> store.Notice:
    recipient = store.zone_contact(conn, e.grid_zone)
    if recipient is None:
        raise UnknownRecipient(f"no contact registered for grid zone {e.grid_zone}")
    lowest = min(r.voltage for r in e.readings)
    highest = max(r.voltage for r in e.readings)
    first = min(r.timestamp for r in e.readings)
    message = (f"Voltage outside {e.min_voltage}-{e.max_voltage} V at meter {e.meter_id} in zone {e.grid_zone}: "
               f"{len(e.readings)} reading(s), lowest {lowest} V, highest {highest} V, first at {first.isoformat()}.")
    return store.Notice("voltage-excursion", e.meter_id, e.grid_zone, recipient, message, e.event_id, None)


def _usage_notice(settings: Settings, e: UsageThresholdExceeded) -> store.Notice:
    message = (f"Meter {e.meter_id} used {e.total_kwh} kWh on {e.usage_date.isoformat()}, "
               f"at or above the day's threshold of {e.threshold_kwh} kWh.")
    return store.Notice("usage-threshold", e.meter_id, None, settings.NOTIFICATION_USAGE_RECIPIENT, message,
                        e.event_id, e.caused_by_event_id)


def handle(conn: psycopg.Connection[Any], settings: Settings, topic: str, raw: bytes | None) -> Outcome:
    """Applies one message's event. Raises PermanentError for an event that can never succeed as it is, and lets
    any other exception (a lost database connection, say) through for the caller to retry."""
    event = events.read(topic, raw)                                    # step 1, outside the transaction
    kind = type(event).__name__
    with conn.transaction():                                           # BEGIN; COMMIT at the end, ROLLBACK on raise
        if not store.mark_processed(conn, event.event_id, topic):     # step 2
            return Outcome(False, str(event.event_id), kind)          # leaving the block commits nothing new
        if isinstance(event, VoltageExcursionDetected):               # step 3
            notice = _voltage_notice(conn, event)
        else:
            notice = _usage_notice(settings, event)
        store.insert_notice(conn, notice)                              # step 4
    return Outcome(True, str(event.event_id), kind)
