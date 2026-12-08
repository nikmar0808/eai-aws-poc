"""The unit of work against a real PostgreSQL, with the real migration, called directly (no Kafka timing involved).
The failure points of lesson A9: the notice itself, a repeat, an unknown recipient that must leave nothing behind, and
the fix that lets the same event succeed later.
"""

import uuid

import pytest

from app import handling
from app.handling import UnknownRecipient
from tests.support import new_zone, raw, usage_event, voltage_event

pytestmark = pytest.mark.db


def _notices(conn, event_id: str) -> list[tuple]:
    return conn.execute("SELECT kind, meter_id, grid_zone, recipient, message, caused_by_event_id FROM notice "
                        "WHERE source_event_id = %s", (uuid.UUID(event_id),)).fetchall()


def _processed(conn, event_id: str) -> int:
    return conn.execute("SELECT count(*) FROM processed_event WHERE event_id = %s", (uuid.UUID(event_id),)).fetchone()[0]


def test_the_migration_created_the_tables_and_the_known_zones(conn) -> None:
    tables = [r[0] for r in conn.execute("SELECT tablename FROM pg_tables WHERE schemaname = 'public' ORDER BY 1")]
    assert {"alembic_version", "notice", "processed_event", "zone_contact"} <= set(tables)
    zones = [r[0] for r in conn.execute("SELECT grid_zone FROM zone_contact WHERE grid_zone IN "
                                        "('SOUTH-01', 'NORTH-02', 'EAST-03') ORDER BY 1")]
    assert zones == ["EAST-03", "NORTH-02", "SOUTH-01"]


def test_a_voltage_excursion_becomes_one_notice_to_the_zones_duty_desk(conn, settings) -> None:
    event = voltage_event("NORTH-02", voltages=(199.5, 258.4))
    outcome = handling.handle(conn, settings, "grid-alerts", raw(event))
    assert outcome.applied
    [(kind, meter, zone, recipient, message, caused_by)] = _notices(conn, event["event_id"])
    assert (kind, meter, zone, recipient, caused_by) == (
        "voltage-excursion", event["meter_id"], "NORTH-02", "grid-duty-north@utility.example", None)
    assert "2 reading(s), lowest 199.5 V, highest 258.4 V" in message


def test_a_usage_alert_becomes_one_notice_naming_its_cause(conn, settings) -> None:
    event = usage_event(total_kwh=10.4)
    assert handling.handle(conn, settings, "usage-alerts", raw(event)).applied
    [(kind, _meter, zone, recipient, message, caused_by)] = _notices(conn, event["event_id"])
    assert (kind, zone, recipient) == ("usage-threshold", None, settings.NOTIFICATION_USAGE_RECIPIENT)
    assert caused_by == uuid.UUID(event["caused_by_event_id"])
    assert "used 10.4 kWh on 2026-11-25" in message


def test_the_same_event_twice_is_applied_once(conn, settings) -> None:
    value = raw(usage_event())
    first = handling.handle(conn, settings, "usage-alerts", value)
    second = handling.handle(conn, settings, "usage-alerts", value)          # a redelivery
    assert (first.applied, second.applied) == (True, False)
    assert len(_notices(conn, first.event_id)) == 1 and _processed(conn, first.event_id) == 1


def test_an_unknown_zone_fails_for_good_and_leaves_nothing_behind(conn, settings) -> None:
    zone = new_zone()
    event = voltage_event(zone)
    with pytest.raises(UnknownRecipient):
        handling.handle(conn, settings, "grid-alerts", raw(event))
    # The rollback took back the processed-event row too: otherwise the fixed event would be skipped as a repeat.
    assert _processed(conn, event["event_id"]) == 0 and _notices(conn, event["event_id"]) == []


def test_once_the_zone_is_registered_the_same_event_succeeds(conn, settings) -> None:
    zone = new_zone()
    value = raw(voltage_event(zone))
    with pytest.raises(UnknownRecipient):
        handling.handle(conn, settings, "grid-alerts", value)
    conn.execute("INSERT INTO zone_contact (grid_zone, address) VALUES (%s, %s)", (zone, "duty@utility.example"))
    assert handling.handle(conn, settings, "grid-alerts", value).applied     # the fix, then the replay of lesson A6
