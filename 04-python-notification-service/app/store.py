"""notification-service's SQL, through psycopg 3 directly: plain statements, as usage-service's JdbcClient (POC 3).

Every function takes the connection it works on. The caller (handling.py) opens the transaction, so the processed
event, the notice and any failure in between are committed or rolled back together.
"""

import uuid
from dataclasses import dataclass
from datetime import datetime
from typing import Any

import psycopg
from psycopg.rows import dict_row

from app.config import Settings


def connect(settings: Settings) -> psycopg.Connection[Any]:
    """A new connection. autocommit=True: nothing is held open between statements unless a caller opens a transaction
    with conn.transaction(), which commits when its block ends and rolls back when the block raises."""
    return psycopg.connect(
        host=settings.NOTIFICATION_DB_HOST,
        port=settings.NOTIFICATION_DB_PORT,
        dbname=settings.NOTIFICATION_DB_NAME,
        user=settings.NOTIFICATION_DB_USER,
        password=settings.NOTIFICATION_DB_PASSWORD,
        autocommit=True,
        connect_timeout=5,                    # seconds: a stopped database fails fast instead of hanging the consumer
        application_name="notification-service",   # shown in pg_stat_activity
    )


@dataclass(frozen=True)
class Notice:
    """What would be sent to whom. No e-mail or SMS is sent in this POC: the row is the result."""
    kind: str                              # voltage-excursion or usage-threshold
    meter_id: str
    grid_zone: str | None                  # usage alerts carry no zone
    recipient: str
    message: str
    source_event_id: uuid.UUID             # the event this notice was made from
    caused_by_event_id: uuid.UUID | None   # for a usage alert: the ReadingsStored event behind it


def mark_processed(conn: psycopg.Connection[Any], event_id: uuid.UUID, topic: str) -> bool:
    """Records an event ID as processed. False when it already was: the event is a repeat.
    ON CONFLICT DO NOTHING makes the duplicate key "0 rows" instead of an error; two copies arriving at once queue on
    the primary key, and only the first inserts (Stage 4, lesson A5)."""
    cur = conn.execute(
        "INSERT INTO processed_event (event_id, topic) VALUES (%s, %s) ON CONFLICT (event_id) DO NOTHING",
        (event_id, topic),
    )
    return cur.rowcount == 1


def zone_contact(conn: psycopg.Connection[Any], grid_zone: str) -> str | None:
    """The address of a grid zone's duty desk, or None for a zone nobody has registered."""
    row = conn.execute("SELECT address FROM zone_contact WHERE grid_zone = %s", (grid_zone,)).fetchone()
    return None if row is None else str(row[0])


def insert_notice(conn: psycopg.Connection[Any], notice: Notice) -> None:
    conn.execute(
        "INSERT INTO notice (kind, meter_id, grid_zone, recipient, message, source_event_id, caused_by_event_id) "
        "VALUES (%s, %s, %s, %s, %s, %s, %s)",
        (notice.kind, notice.meter_id, notice.grid_zone, notice.recipient, notice.message,
         notice.source_event_id, notice.caused_by_event_id),
    )


def notices(conn: psycopg.Connection[Any], meter_id: str | None, limit: int) -> list[dict[str, Any]]:
    """The newest notices first, for one meter or for all. dict_row: each row as a dict of column name to value."""
    with conn.cursor(row_factory=dict_row) as cur:
        cur.execute(
            "SELECT kind, meter_id, grid_zone, recipient, message, source_event_id, caused_by_event_id, created_at "
            "FROM notice WHERE (%(meter)s::text IS NULL OR meter_id = %(meter)s) "
            "ORDER BY created_at DESC, id DESC LIMIT %(limit)s",
            {"meter": meter_id, "limit": limit},
        )
        return cur.fetchall()


def ping(conn: psycopg.Connection[Any]) -> datetime:
    """The database's clock: proves the connection works (the health endpoint uses it)."""
    row = conn.execute("SELECT now()").fetchone()
    assert row is not None
    return row[0]
