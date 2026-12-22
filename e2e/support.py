import os
import base64
import json
import subprocess
import sys
import time
import uuid
from collections.abc import Callable
from pathlib import Path
from typing import TypeVar

import httpx

# Path(__file__) is this file; resolve() makes it absolute; parents[1] is the folder ABOVE e2e/, the repository root.
ROOT = Path(__file__).resolve().parents[1]
REQUEST_DIR = ROOT / "docs" / "comprehension" / "requests"   # the nine request files of Stage 0B
# From Stage 5 the stack is the base file plus the security overlay (Keycloak, and the gateway's token settings).
# POC 4, Stage 6: plus the events file (Kafka, Kafka Connect, usage-service, notification-service ...), so that
# compose("stop", ...) in the resilience tests addresses the same twenty services CI starts.
COMPOSE_FILES = [ROOT / "docker-compose.dev.yml", ROOT / "docker-compose.security.yml", ROOT / "docker-compose.events.yml"]

# POC 4, Stage 6: scripts/kafka_lag.py is the pipeline report run by hand and by CI. The tests import it, so that
# the report and the tests compute lag in exactly one way. sys.path is the list of folders Python imports from.
sys.path.insert(0, str(ROOT / "scripts"))
import kafka_lag  # noqa: E402  (an import after code: it needs the line above first)


# Overridable from the shell, so that the same suite can aim at a stack on other ports (the compose file has
# commented-out variables for host ports that collide). The defaults are the compose file's published ports.
# 127.0.0.1, not "localhost". On Windows with Docker Desktop, a Python HTTP client given "localhost" tries the IPv6
# address ::1 first and loses time on every new connection before it reaches 127.0.0.1. Measured on 16 October 2026:
# the 25 non-resilience tests took 622 s through localhost and 0.65 s through 127.0.0.1. Same symptom as the database
# stall of Stage 3 (finding D32). curl hides it because it tries both addresses at once.
GATEWAY_URL = os.environ.get("GATEWAY_URL", "http://127.0.0.1:8081")
VALIDATOR_URL = os.environ.get("VALIDATOR_URL", "http://127.0.0.1:8082")
POSTGRES_PORT = os.environ.get("POSTGRES_HOST_PORT", "5432")
# POC 6 (AWS), Stage 5: the database's address. Default 127.0.0.1, as before (see database_url); on AWS the suite runs
# inside the cluster and reaches RDS by its own address (deploy/aws/e2e-job.sh).
POSTGRES_HOST = os.environ.get("POSTGRES_HOST", "127.0.0.1")
# POC 4, Stage 6: the event side of the stack, at docker-compose.events.yml's published ports.
USAGE_URL = os.environ.get("USAGE_URL", "http://127.0.0.1:8084")                 # usage-service's read endpoint
NOTIFICATION_URL = os.environ.get("NOTIFICATION_URL", "http://127.0.0.1:8087")   # notification-service's
CONNECT_URL = os.environ.get("CONNECT_URL", "http://127.0.0.1:8083")             # Kafka Connect's REST API
KAFKA_BOOTSTRAP = os.environ.get("KAFKA_BOOTSTRAP", "127.0.0.1:9092")            # Kafka's HOST door

# Where the test process CALLS Keycloak: 127.0.0.1, for the reason measured in Stage 4, 4.5.2 (a Python client given
# "localhost" on Windows loses time on ::1 for every new connection).
KEYCLOAK_URL = os.environ.get("KEYCLOAK_URL", "http://127.0.0.1:8180")
TOKEN_URL = f"{KEYCLOAK_URL}/realms/eai/protocol/openid-connect/token"
DISCOVERY_URL = f"{KEYCLOAK_URL}/realms/eai/.well-known/openid-configuration"   # answers 200 once the realm is live

# What every token SAYS its issuer is, whichever address it was fetched through: the name Keycloak was told to
# publish (KC_HOSTNAME in docker-compose.security.yml) plus the realm path. A name to compare, not an address to call
# (A4). The gateway demands exactly this text (SECURITY_JWT_ISSUER).
# POC 6 (AWS), Stage 5: on AWS Keycloak publishes the public address as its name, so the issuer differs there; the
# default is the laptop's and CI's.
ISSUER = os.environ.get("TOKEN_ISSUER", "http://localhost:8180/realms/eai")

JSON_HEADERS = {"Content-Type": "application/json"}

# One id per test run (A5). The contract allows a meter id of 5 to 20 characters; "MTR-E2E-" plus 8 hex digits is 16,
# and the tests add at most a 2-character suffix ("-A"), which makes 18. Everything the suite writes starts with
# METER_PREFIX, so one DELETE ... LIKE removes it all.
RUN_ID = uuid.uuid4().hex[:8]
METER_PREFIX = f"MTR-E2E-{RUN_ID}"
METER_ID = METER_PREFIX


def database_url(database: str = "smart_meter_warehouse") -> str:
    # POC 4, Stage 6: any database of the server; usage-service's "usage" and notification-service's "notification"
    # too. smart_meter_admin is the server's superuser (POSTGRES_USER), the one role that may connect to every
    # database although each service's database has CONNECT revoked from everyone else.
    # The suite connects from the HOST to the published port of postgres-db (5432), as the credentials of the compose
    # file. The password comes from the shell (loaded from .env), never from a literal in the repository.
    # The host is 127.0.0.1 and not "localhost": on Windows with Docker Desktop a PostgreSQL connection through
    # "localhost" can stall for minutes before the first query (Stage 3, section 3.3); the numeric address cannot.
    return (
        f"postgresql://smart_meter_admin:{os.environ['POSTGRES_PASSWORD']}"
        f"@{POSTGRES_HOST}:{POSTGRES_PORT}/{database}"
    )


def valid_body(meter_id: str = METER_ID) -> dict:
    """Two readings: 10 and 20 kWh, so the summary is 30 in total and 15 on average. Only the first has a voltage."""
    return {
        "meter_id": meter_id,
        "grid_zone": "ZONE-A",
        "readings": [
            {"timestamp": "2026-10-09T00:00:00Z", "kwh_value": 10.0, "voltage": 230.0},
            {"timestamp": "2026-10-09T00:30:00Z", "kwh_value": 20.0},
        ],
    }


def wait_for_health(url: str, expected_status: int = 200, timeout: float = 120.0) -> httpx.Response:
    """Poll a health URL until it answers the expected status; fail with the last observation if it never does (A6)."""
    # time.monotonic() only moves forward, unlike the wall clock, which can jump (daylight saving, clock correction).
    deadline = time.monotonic() + timeout
    last = "no response"
    while time.monotonic() < deadline:
        try:
            response = httpx.get(url, timeout=3.0)
            if response.status_code == expected_status:
                return response
            last = f"HTTP {response.status_code}: {response.text[:200]}"
        except httpx.HTTPError as error:       # connection refused, timeout, reset: the service is not there (yet)
            last = repr(error)
        time.sleep(2)                           # a poll interval, not a guess at start-up time
    raise AssertionError(f"{url} did not answer HTTP {expected_status} within {timeout:.0f}s. Last: {last}")


def compose(*args: str) -> None:
    """Run `docker compose -f <base> -f <overlay> <args>` from the repository root."""
    files = [part for path in COMPOSE_FILES for part in ("-f", str(path))]     # ["-f", "a.yml", "-f", "b.yml"]
    result = subprocess.run(
        ["docker", "compose", *files, *args],
        cwd=ROOT, capture_output=True, text=True,     # capture stdout and stderr as text, so a failure can print them
    )
    if result.returncode != 0:
        raise AssertionError(f"docker compose {' '.join(args)} failed:\n{result.stdout}\n{result.stderr}")


def fetch_token(client_id: str) -> tuple[str, float]:
    """Ask Keycloak for an access token with the client-credentials grant. Returns (token text, seconds it lives)."""
    response = httpx.post(
        TOKEN_URL,
        # data= sends a form (application/x-www-form-urlencoded), which is what a token endpoint expects.
        data={
            "grant_type": "client_credentials",
            "client_id": client_id,
            "client_secret": os.environ["KEYCLOAK_CLIENT_SECRET"],     # the shared dev secret of .env (5.2)
        },
        timeout=10.0,
    )
    response.raise_for_status()           # a wrong secret is a 401 here, with a clear message, not a mystery later
    body = response.json()
    return body["access_token"], float(body["expires_in"])


def token_claims(token: str) -> dict:
    """The payload of a JWT as a dictionary. It only DECODES; it does not verify anything (the test needs to read it)."""
    payload = token.split(".")[1]                         # header.payload.signature
    payload += "=" * (-len(payload) % 4)                  # base64url text is stored without '=' padding; restore it
    return json.loads(base64.urlsafe_b64decode(payload))


class ClientCredentials(httpx.Auth):
    """Adds `Authorization: Bearer <token>` to every request, fetching and renewing the token as needed."""

    def __init__(self, client_id: str) -> None:
        self.client_id = client_id
        self._token = ""
        self._renew_at = 0.0

    def auth_flow(self, request: httpx.Request):
        # Renew 30 seconds early so that a request never leaves with a token that expires in transit.
        if time.monotonic() >= self._renew_at:
            token, lifetime = fetch_token(self.client_id)
            self._token = token
            self._renew_at = time.monotonic() + lifetime - 30
        request.headers["Authorization"] = f"Bearer {self._token}"
        yield request          # httpx sends the request when the generator yields it


# ---------------------------------------------------------------------------------------------------------------------
# POC 4, Stage 6: waiting for the event chain, and reading its state.

T = TypeVar("T")                                    # "whatever type the check returns": eventually() returns the same


def eventually(check: Callable[[], T], timeout: float = 60.0, interval: float = 0.25, what: str = "") -> T:
    """Call check() until it returns something truthy, and return that; fail with its last answer after timeout.

    The Python form of Awaitility (Stage 4) and of Stage 5's eventually(): the test waits exactly as long as the chain
    takes, never a fixed sleep. check() may also raise AssertionError (or an HTTP error) while the condition does not
    hold yet; that counts as "not yet", and the last such message is reported if time runs out.
    """
    deadline = time.monotonic() + timeout
    last: object = "never called"
    while time.monotonic() < deadline:
        try:
            result = check()
            if result:
                return result
            last = result                            # falsy: an empty list, None, 0, False
        except (AssertionError, httpx.HTTPError) as error:
            last = repr(error)
        time.sleep(interval)
    raise AssertionError(f"{what or 'condition'} not reached within {timeout:.0f}s. Last: {last!r}"[:2000])


def connectors_running() -> dict[str, tuple[str, list[str]]]:
    """Every Debezium connector and task RUNNING: returns their states; raises AssertionError otherwise."""
    states = kafka_lag.connector_states(CONNECT_URL)
    assert states, "Kafka Connect lists no connector"
    for name, (connector, tasks) in states.items():
        assert connector == "RUNNING" and tasks and all(t == "RUNNING" for t in tasks), f"{name}: {connector} {tasks}"
    return states


def group_lag(group: str) -> kafka_lag.GroupLag:
    """One consumer group's lag per partition, as scripts/kafka_lag.py reports it."""
    return kafka_lag.group_lag(kafka_lag.admin(KAFKA_BOOTSTRAP), group)


# How long each hop took in this run: (what, seconds). The tests add to it; conftest.py prints it at the end.
TIMINGS: list[tuple[str, float]] = []
