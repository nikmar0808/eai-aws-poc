"""End-to-end tests through the whole event chain (POC 4, Stage 6).

What these tests prove, and nothing below them can: a batch sent to the gateway, the one public door, comes out as
the right business result in services that never see the request. Each hop has its own tests already (the outbox in
python-validator's, the consumers in usage-service's and notification-service's, the connectors by hand in Stages 3
and 4). What no lower test covers is the WIRING between them: topic names, keys, the connectors' routing, the two
contracts read by two languages, the settings in docker-compose.events.yml.

    gateway -> python-validator -> outbox -> connector 1 -> meter-readings-stored -> usage-service -> daily total
                                                         -> grid-alerts -> notification-service -> notice
                                     usage-service -> its outbox -> connector 2 -> usage-alerts -> notice

How the tests are built:
  - Each test uses its own meter (the run's METER_PREFIX plus a suffix), so it finds its own results among
    everything else on the topics, and conftest.py removes them at the end.
  - Every wait is eventually(...): the test continues as soon as the result is there (support.py).
  - The results are read from the services' own read endpoints (usage-service 8084, notification-service 8087), as a
    person or another system would. The databases are read only to follow an event's ID back across services.
  - Each test records how long its hop took (support.TIMINGS); conftest.py prints the times at the end.
  - A test can only prove that something DID happen. "Nothing more happened" is proved with a later event behind it
    on the same key (test E23): Kafka keeps one key's events in order, so once the later one has arrived, anything
    the first one caused would have arrived before it.

E20 to E24 continue the numbering of the existing suite (E01 to E16 in POC 2).
"""

import time

import httpx
import pytest

import psycopg
from support import (
    METER_PREFIX, NOTIFICATION_URL, TIMINGS, USAGE_URL, compose, database_url, eventually, group_lag,
    wait_for_health,
)
from kafka_lag import GroupLag          # importable because support.py has put scripts/ on the import path

# The voltage band of python-validator's rule (Stage 2b): 230 V +- 10%. A reading outside it makes an excursion event.
LOW_VOLTAGE = 199.5
NORMAL_VOLTAGE = 230.0
# usage-service's threshold in docker-compose.events.yml (USAGE_THRESHOLD_KWH): a day at or above it makes an alert.
THRESHOLD_KWH = 10.0
DAY = "2026-10-09"            # every reading below is on this India-time day (00:00 UTC is 05:30 in India)


def batch(meter: str, zone: str, *readings: tuple[str, float, float | None]) -> dict:
    """A request body: (time of day in UTC, kWh, voltage or None) for each reading."""
    return {
        "meter_id": meter,
        "grid_zone": zone,
        "readings": [
            {"timestamp": f"{DAY}T{at}:00Z", "kwh_value": kwh, **({} if volts is None else {"voltage": volts})}
            for at, kwh, volts in readings
        ],
    }


def send(gateway: httpx.Client, body: dict) -> dict:
    """POST a batch through the gateway; return the metadata part of its answer (intervals_saved, ...)."""
    response = gateway.post("/api/v1/ingest/bulk", json=body)
    assert response.status_code == 200, response.text
    return response.json()["metadata"]


def daily(meter: str) -> list[dict]:
    """usage-service's read endpoint: the meter's days, newest first; [] for a meter it has never seen."""
    response = httpx.get(f"{USAGE_URL}/api/v1/usage/{meter}/daily", timeout=5.0)
    response.raise_for_status()
    return response.json()


def notices(meter: str) -> list[dict]:
    """notification-service's read endpoint: the meter's notices, newest first."""
    response = httpx.get(f"{NOTIFICATION_URL}/api/v1/notices", params={"meter_id": meter}, timeout=5.0)
    response.raise_for_status()
    return response.json()


def day_total(meter: str) -> tuple[float, int] | None:
    """(total kWh, readings) of DAY for the meter, or None while usage-service has nothing for it."""
    for day in daily(meter):
        if day["usage_date"] == DAY:
            return float(day["total_kwh"]), day["readings_count"]
    return None


def of_kind(meter: str, kind: str) -> list[dict]:
    return [n for n in notices(meter) if n["kind"] == kind]


def outbox_row(database: str, event_id: str) -> tuple[str, str, str] | None:
    """(aggregatetype, aggregateid, type) of one outbox row, found by its id, which is also the event's event_id."""
    with psycopg.connect(database_url(database), autocommit=True) as connection:
        return connection.execute(
            "SELECT aggregatetype, aggregateid, type FROM outbox WHERE id = %s", (event_id,)
        ).fetchone()


# E20
def test_readings_through_the_gateway_reach_the_daily_total(gateway):
    meter = f"{METER_PREFIX}-C1"
    started = time.monotonic()

    assert send(gateway, batch(meter, "SOUTH-01", ("00:00", 3.0, NORMAL_VOLTAGE), ("00:15", 4.0, None)))["intervals_saved"] == 2

    # gateway -> python-validator -> outbox -> connector 1 -> meter-readings-stored -> usage-service
    assert eventually(lambda: day_total(meter), what=f"{meter}'s daily total") == (7.0, 2)
    TIMINGS.append(("gateway -> daily total in usage-service (one connector, one consumer)", time.monotonic() - started))


# E21
def test_a_voltage_excursion_reaches_the_zone_duty_desk(gateway):
    """Shape 1: one batch, two events, two parties. Both must act on it."""
    meter = f"{METER_PREFIX}-C2"
    started = time.monotonic()

    send(gateway, batch(meter, "SOUTH-01", ("00:00", 1.0, LOW_VOLTAGE), ("00:15", 1.0, NORMAL_VOLTAGE)))

    # Party 1, notification-service, through grid-alerts (key: the grid zone)
    found = eventually(lambda: of_kind(meter, "voltage-excursion"), what=f"a voltage notice for {meter}")
    TIMINGS.append(("gateway -> voltage notice in notification-service", time.monotonic() - started))
    assert len(found) == 1
    notice = found[0]
    assert notice["grid_zone"] == "SOUTH-01"
    assert notice["recipient"] == "grid-duty-south@utility.example"     # seeded by notification-service's migration
    # Followed back: the notice names the event it came from, and that event is python-validator's outbox row.
    assert outbox_row("smart_meter_warehouse", notice["source_event_id"]) == (
        "grid-alerts", "SOUTH-01", "VoltageExcursionDetected")

    # Party 2, usage-service, through meter-readings-stored (key: the meter), from the same transaction
    assert eventually(lambda: day_total(meter), what=f"{meter}'s daily total") == (2.0, 2)


# E22
def test_a_threshold_crossing_reaches_customer_care_through_usage_service(gateway):
    """Shape 2: usage-service consumes an event and produces a new one. Three services and two connectors."""
    meter = f"{METER_PREFIX}-C3"
    started = time.monotonic()

    send(gateway, batch(meter, "EAST-03", ("00:00", 12.0, NORMAL_VOLTAGE)))      # 12 kWh: crosses 10 in one batch

    found = eventually(lambda: of_kind(meter, "usage-threshold"), what=f"a usage notice for {meter}")
    TIMINGS.append(("gateway -> usage notice (two connectors, two consumers)", time.monotonic() - started))
    assert len(found) == 1
    notice = found[0]
    assert notice["recipient"] == "customer-care@utility.example"
    assert f"{12.0} kWh" in notice["message"]

    # The chain, followed back by IDs across three databases:
    # notice.source_event_id   = usage-service's outbox row (UsageThresholdExceeded, topic usage-alerts)
    assert outbox_row("usage", notice["source_event_id"]) == ("usage-alerts", meter, "UsageThresholdExceeded")
    # notice.caused_by_event_id = python-validator's outbox row (ReadingsStored, topic meter-readings-stored)
    assert notice["caused_by_event_id"], "a usage notice must name the event that caused it"
    assert outbox_row("smart_meter_warehouse", notice["caused_by_event_id"]) == (
        "meter-readings-stored", meter, "ReadingsStored")
    assert day_total(meter) == (12.0, 1)


# E23
def test_a_repeated_batch_changes_nothing_downstream(gateway):
    meter = f"{METER_PREFIX}-C4"
    first = batch(meter, "SOUTH-01", ("00:00", 12.0, LOW_VOLTAGE))     # crosses the threshold AND is an excursion
    send(gateway, first)
    eventually(lambda: len(notices(meter)) == 2, what=f"two notices for {meter}")    # one of each kind
    assert day_total(meter) == (12.0, 1)

    # The same batch again: python-validator stores nothing (a repeat), so it must publish nothing.
    repeat = send(gateway, first)
    assert (repeat["intervals_saved"], repeat["duplicates_ignored"]) == (0, 1)

    # The barrier: a later, new reading for the same meter in the same zone, also outside the band. Its ReadingsStored
    # event has the same key (the meter) as anything the repeat could have caused on meter-readings-stored, and its
    # excursion the same key (the zone) on grid-alerts. Kafka keeps one key's events in order, so once the barrier's
    # results are visible, anything the repeat caused would already be visible too.
    send(gateway, batch(meter, "SOUTH-01", ("00:15", 1.0, LOW_VOLTAGE)))
    eventually(lambda: len(of_kind(meter, "voltage-excursion")) == 2, what="the barrier's voltage notice")
    # Its daily total too: 13.0 from 2 readings. 25.0 from 3 would mean the repeat had been counted.
    eventually(lambda: day_total(meter) == (13.0, 2), what=f"{meter} at 13.0 kWh from 2 readings")

    # Exactly one usage notice: the barrier took the day from 12 to 13, already above the line, which is not a
    # crossing (Stage 4: old total below, new total at or above).
    assert len(of_kind(meter, "usage-threshold")) == 1


@pytest.fixture()
def notification_service_back():
    """Whatever the test did, notification-service is started again and healthy before the next test."""
    yield
    compose("start", "notification-service")              # starting a running container is harmless
    wait_for_health(f"{NOTIFICATION_URL}/health", 200, timeout=120)


# E24: stops a container, so it belongs with the slow tests (pytest -m "not resilience" leaves it out).
@pytest.mark.resilience
def test_a_stopped_consumer_builds_lag_and_catches_up(gateway, notification_service_back):
    meter = f"{METER_PREFIX}-C5"
    group = "notification-service"
    # Start from a quiet group, so the lag counted below is this test's event alone.
    eventually(lambda: group_lag(group).total == 0, what=f"{group} at lag 0 before the test")

    compose("stop", "notification-service")
    send(gateway, batch(meter, "EAST-03", ("00:00", 12.0, NORMAL_VOLTAGE)))

    # usage-service is not affected: it counts, and its alert is published to usage-alerts ...
    assert eventually(lambda: day_total(meter), what=f"{meter}'s daily total") == (12.0, 1)
    # ... where it waits: one event written to usage-alerts and not yet read by the stopped group.
    def lag_of_one() -> GroupLag:
        lag = group_lag(group)
        # An assertion, not a bare True/False: if time runs out, eventually() reports this message, with the numbers.
        assert lag.total == 1, f"total {lag.total}, state {lag.state}, per partition {lag.lag}"
        return lag

    lag = eventually(lag_of_one, what=f"lag 1 for {group}")
    waiting = {key: n for key, n in lag.lag.items() if n}
    assert [topic for topic, _ in waiting] == ["usage-alerts"], waiting

    # About 15 s in the pre-check, almost all of it before the service's own start: "docker compose start" first runs
    # again the one-shot jobs it depends on (kafka-topics, notification-db-setup, notification-db-migrate) and waits
    # for each to finish. Harmless, because every one of them was written to be safe to run again. Once running, the
    # consumer rejoined its group and got its six partitions within 0.1 s: it had left the group cleanly when stopped.
    started = time.monotonic()
    compose("start", "notification-service")
    found = eventually(lambda: of_kind(meter, "usage-threshold"), timeout=120, what=f"a usage notice for {meter}")
    TIMINGS.append(("notification-service started -> waiting event processed", time.monotonic() - started))
    assert len(found) == 1
    assert eventually(lambda: group_lag(group).total == 0, what=f"{group} back at lag 0")
