import os

import httpx
import psycopg
import pytest

from support import (
    DISCOVERY_URL, GATEWAY_URL, METER_PREFIX, NOTIFICATION_URL, TIMINGS, USAGE_URL, VALIDATOR_URL, ClientCredentials,
    connectors_running, database_url, eventually, wait_for_health,
)


REQUIRED_ENVIRONMENT = ("API_SECURITY_TOKEN", "POSTGRES_PASSWORD", "KEYCLOAK_CLIENT_SECRET")


# A HOOK: pytest calls a function with exactly this name once, before collecting any test. It is how a conftest asks
# pytest to stop early with a clear message.
def pytest_sessionstart(session: pytest.Session) -> None:
    missing = [name for name in REQUIRED_ENVIRONMENT if not os.environ.get(name)]
    if missing:
        pytest.exit(
            f"Not set in this shell: {', '.join(missing)}. Load .env first (the loader of Stage 0B, section 0B.2).",
            returncode=3,
        )


# scope="session": built once for the whole run. autouse=True: applies to every test without being named.
@pytest.fixture(scope="session", autouse=True)
def stack() -> None:
    """Fail early, and clearly, if the stack is not up (layer 2 of A6)."""
    wait_for_health(f"{GATEWAY_URL}/health")
    wait_for_health(f"{VALIDATOR_URL}/health")
    # Keycloak is not a dependency of the gateway's start-up (5.11), so `up --wait` guarantees it is HEALTHY but this
    # line makes the suite say so in its own words when it is not. Its realm answers only after the import has finished.
    wait_for_health(DISCOVERY_URL)
    # POC 4, Stage 6: the event side. Both consumers healthy, and both Debezium connectors running: a connector that
    # failed would make every chain test time out with a message about notices, not about the real cause.
    wait_for_health(f"{USAGE_URL}/actuator/health")
    wait_for_health(f"{NOTIFICATION_URL}/health")
    eventually(connectors_running, timeout=120, what="both Debezium connectors RUNNING")


@pytest.fixture(scope="session", autouse=True)
def remove_test_rows(stack):       # naming `stack` makes pytest build it first
    yield                          # everything before yield is set-up (nothing); the tests run here; after it, tear-down
    # A new connection: the resilience tests stop PostgreSQL, which kills any connection opened earlier (A5).
    # autocommit=True makes the DELETE take effect at once, without an explicit commit.
    with psycopg.connect(database_url(), autocommit=True) as connection:
        connection.execute("DELETE FROM smart_meter_intervals WHERE meter_id LIKE %s", (METER_PREFIX + "%",))
    # POC 4, Stage 6: the rows the event chain made for this run's meters, in the two consumers' own databases.
    # processed_event rows stay: they hold only event IDs, and deleting one would let a redelivered event apply twice.
    # The outbox rows stay too, as they always have: scripts/outbox-clean-up.sql removes old ones.
    with psycopg.connect(database_url("usage"), autocommit=True) as connection:
        connection.execute("DELETE FROM meter_daily_usage WHERE meter_id LIKE %s", (METER_PREFIX + "%",))
    with psycopg.connect(database_url("notification"), autocommit=True) as connection:
        connection.execute("DELETE FROM notice WHERE meter_id LIKE %s", (METER_PREFIX + "%",))


@pytest.fixture(scope="session")
def gateway():
    # The default caller of the suite: client "ingest-client", which holds the scope ingest.write. auth= makes every
    # request carry a bearer token that is renewed automatically (support.ClientCredentials).
    with httpx.Client(base_url=GATEWAY_URL, timeout=15.0, auth=ClientCredentials("ingest-client")) as client:
        yield client


@pytest.fixture(scope="session")
def anonymous_gateway():
    # The same address with no credentials at all, for the tests that prove the door is shut (E10, E11, E15).
    with httpx.Client(base_url=GATEWAY_URL, timeout=15.0) as client:
        yield client


@pytest.fixture(scope="session")
def validator():
    with httpx.Client(base_url=VALIDATOR_URL, timeout=15.0) as client:
        yield client


@pytest.fixture(scope="session")
def auth() -> dict[str, str]:
    # The header the Python service requires. The token is read from the environment and never written down.
    return {"X-EAI-TOKEN": os.environ["API_SECURITY_TOKEN"]}


@pytest.fixture()    # the default scope is "function": a fresh connection for every test that asks for `db`
def db():
    with psycopg.connect(database_url(), autocommit=True) as connection:
        yield connection


# A HOOK, like pytest_sessionstart above: pytest calls it once at the end, to add a section to its final report.
# POC 4, Stage 6: how long each hop of the event chain took in this run (support.TIMINGS, filled by the chain tests).
def pytest_terminal_summary(terminalreporter) -> None:
    if TIMINGS:
        terminalreporter.section("event chain timings")
        for what, seconds in TIMINGS:
            terminalreporter.write_line(f"{seconds:6.2f} s  {what}")
