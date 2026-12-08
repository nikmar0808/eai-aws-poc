"""The read endpoint and /health, in memory through FastAPI's TestClient, against the throwaway PostgreSQL. The consumer
thread is switched off (conftest.py), so only the web part runs.
"""

from collections.abc import Iterator

import pytest
from fastapi.testclient import TestClient

from app import handling
from tests.support import new_meter, raw, usage_event

pytestmark = pytest.mark.db


@pytest.fixture()
def client(postgres) -> Iterator[TestClient]:
    from app.main import app            # imported here: after the fixtures have set the database settings

    with TestClient(app) as c:          # "with" runs the lifespan function: start-up, then shutdown at the end
        yield c


def test_a_meters_notices_come_back_newest_first(client, conn, settings) -> None:
    meter = new_meter()
    for total in (10.4, 12.0):
        handling.handle(conn, settings, "usage-alerts", raw(usage_event(meter, total_kwh=total)))
    r = client.get("/api/v1/notices", params={"meter_id": meter})
    assert r.status_code == 200
    body = r.json()
    assert [n["kind"] for n in body] == ["usage-threshold", "usage-threshold"]
    assert "12.0 kWh" in body[0]["message"] and "10.4 kWh" in body[1]["message"]      # newest first
    assert set(body[0]) == {"kind", "meter_id", "grid_zone", "recipient", "message", "source_event_id",
                            "caused_by_event_id", "created_at"}


def test_an_unknown_meter_gives_an_empty_list(client) -> None:
    assert client.get("/api/v1/notices", params={"meter_id": "MTR-NONE"}).json() == []


def test_the_limit_is_checked(client) -> None:
    assert client.get("/api/v1/notices", params={"limit": 0}).status_code == 422
    assert client.get("/api/v1/notices", params={"limit": 501}).status_code == 422


def test_health_reports_the_database_and_the_consumer(client) -> None:
    r = client.get("/health")
    assert r.status_code == 200
    assert r.json() == {"consumer": "disabled", "database": "UP", "status": "UP"}
