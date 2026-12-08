"""The throwaway infrastructure of notification-service's tests: a real PostgreSQL 16 and a real Kafka 4.4.0, started in
Docker once per test run, the images the stack itself runs (Stage 4, lesson A8: pin them).

PostgreSQL comes from testcontainers-python's PostgresContainer. Kafka does not: testcontainers 4.15's KafkaContainer
is written for Confluent's images and exits at once with apache/kafka (the pre-check found it). So the test starts the
Apache image itself, as a plain container, with the same KRaft settings as docker-compose.events.yml and one door
published on a free port of this machine. Only tests marked db or kafka start the containers they need.
"""

import os
import socket
import time
from collections.abc import Iterator
from pathlib import Path

import pytest

# Before any test imports the application: the endpoint tests run the web part without the consumer thread, and a
# password must exist (config.py has no default for it). setdefault leaves a value already set in the shell alone.
os.environ["NOTIFICATION_CONSUMER_ENABLED"] = "false"
os.environ.setdefault("NOTIFICATION_DB_PASSWORD", "test-only")

SERVICE = Path(__file__).resolve().parents[1]            # 04-python-notification-service
KAFKA_IMAGE = "apache/kafka:4.4.0"
POSTGRES_IMAGE = "postgres:16-alpine"
TOPICS = ("grid-alerts", "usage-alerts", "grid-alerts.DLT", "usage-alerts.DLT")


def _free_port() -> int:
    """A port nobody listens on right now: the operating system picks one for a socket that is closed at once."""
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


@pytest.fixture(scope="session")
def postgres() -> Iterator[None]:
    """PostgreSQL 16 with the service's tables built by its real migrations; the NOTIFICATION_DB_* settings point at it."""
    from alembic import command
    from alembic.config import Config
    from testcontainers.community.postgres import PostgresContainer

    with PostgresContainer(POSTGRES_IMAGE, username="notification_app", password="test-only",
                           dbname="notification_test") as pg:
        host = pg.get_container_host_ip()
        os.environ["NOTIFICATION_DB_HOST"] = "127.0.0.1" if host == "localhost" else host   # Windows: localhost is slow
        os.environ["NOTIFICATION_DB_PORT"] = str(pg.get_exposed_port(5432))
        os.environ["NOTIFICATION_DB_NAME"] = "notification_test"
        os.environ["NOTIFICATION_DB_USER"] = "notification_app"
        os.environ["NOTIFICATION_DB_PASSWORD"] = "test-only"
        command.upgrade(Config(str(SERVICE / "alembic.ini")), "head")     # also proves that the migration works
        yield


@pytest.fixture(scope="session")
def kafka() -> Iterator[str]:
    """Kafka 4.4.0, one broker in KRaft mode, its topics created as kafka/create-topics.sh does. Yields its address."""
    from confluent_kafka.admin import AdminClient, NewTopic
    from testcontainers.core.container import DockerContainer

    port = _free_port()
    container = (
        DockerContainer(KAFKA_IMAGE)
        .with_bind_ports(9092, port)                     # the broker's door 9092 on this machine's free port
        .with_env("KAFKA_NODE_ID", "1")
        .with_env("KAFKA_PROCESS_ROLES", "broker,controller")
        .with_env("KAFKA_CONTROLLER_QUORUM_VOTERS", "1@localhost:9093")
        .with_env("KAFKA_CONTROLLER_LISTENER_NAMES", "CONTROLLER")
        .with_env("KAFKA_LISTENERS", "PLAINTEXT://:9092,CONTROLLER://:9093")
        # What the broker tells clients to connect to: this machine's port, so the tests outside Docker can reach it.
        .with_env("KAFKA_ADVERTISED_LISTENERS", f"PLAINTEXT://127.0.0.1:{port}")
        .with_env("KAFKA_LISTENER_SECURITY_PROTOCOL_MAP", "CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT")
        .with_env("KAFKA_AUTO_CREATE_TOPICS_ENABLE", "false")
        .with_env("KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR", "1")
        .with_env("KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR", "1")
        .with_env("KAFKA_TRANSACTION_STATE_LOG_MIN_ISR", "1")
        .with_env("KAFKA_SHARE_COORDINATOR_STATE_TOPIC_REPLICATION_FACTOR", "1")
        .with_env("KAFKA_SHARE_COORDINATOR_STATE_TOPIC_MIN_ISR", "1")
        .with_env("KAFKA_GROUP_INITIAL_REBALANCE_DELAY_MS", "0")
    )
    container.start()
    bootstrap = f"127.0.0.1:{port}"
    try:
        admin = AdminClient({"bootstrap.servers": bootstrap})
        # Ready when the broker answers a metadata request. Polling, not a log line: it works whatever the image logs.
        deadline = time.monotonic() + 120
        while True:
            try:
                admin.list_topics(timeout=2)
                break
            except Exception:
                if time.monotonic() > deadline:
                    raise
                time.sleep(1)
        for future in admin.create_topics([NewTopic(t, num_partitions=3, replication_factor=1) for t in TOPICS]).values():
            future.result(30)
        os.environ["KAFKA_BOOTSTRAP_SERVERS"] = bootstrap
        yield bootstrap
    finally:
        container.stop()


@pytest.fixture()
def settings(postgres: None):
    """The service's settings, read after the fixtures have pointed the environment at the throwaway containers."""
    from app.config import load

    return load()


@pytest.fixture()
def conn(settings):
    """One database connection for a test, closed after it."""
    from app import store

    c = store.connect(settings)
    try:
        yield c
    finally:
        c.close()
