"""notification-service's tables: processed events, zone contacts, notices (POC 4, Stage 5).

Revision ID: 0001
Revises:
"""

from alembic import op

revision = "0001"
down_revision = None
branch_labels = None
depends_on = None


def upgrade() -> None:
    # The idempotent consumer's memory, as in usage-service: one row per event ID applied, written in the same
    # transaction as the notice. topic: which topic it came from, for a person reading the table.
    op.execute("""
        CREATE TABLE processed_event (
            event_id      uuid        PRIMARY KEY,
            topic         varchar(100) NOT NULL,
            processed_at  timestamptz NOT NULL DEFAULT now()
        )""")
    # Who is told about a voltage excursion in each grid zone: the zone's duty desk. Reference data owned by this
    # service. A zone that is not here cannot be notified: such an event fails for good until the zone is added
    # (lesson A5, the asset replacement's "unknown cost centre").
    op.execute("""
        CREATE TABLE zone_contact (
            grid_zone  varchar(50) PRIMARY KEY,              -- the same limit as the event contract's grid_zone
            address    text        NOT NULL
        )""")
    # The zones the POC's readings have used so far (Stages 1 to 4). .example is a domain reserved for examples.
    op.execute("""
        INSERT INTO zone_contact (grid_zone, address) VALUES
            ('SOUTH-01', 'grid-duty-south@utility.example'),
            ('NORTH-02', 'grid-duty-north@utility.example'),
            ('EAST-03',  'grid-duty-east@utility.example')""")
    # What would be sent to whom. One notice per event: source_event_id is UNIQUE, a second line of defence behind
    # processed_event. caused_by_event_id: for a usage alert, the ReadingsStored event behind it (Stage 4, lesson A6).
    op.execute("""
        CREATE TABLE notice (
            id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            kind                varchar(40)  NOT NULL CHECK (kind IN ('voltage-excursion', 'usage-threshold')),
            meter_id            varchar(20)  NOT NULL,
            grid_zone           varchar(50),
            recipient           text         NOT NULL,
            message             text         NOT NULL,
            source_event_id     uuid         NOT NULL UNIQUE,
            caused_by_event_id  uuid,
            created_at          timestamptz  NOT NULL DEFAULT now()
        )""")
    op.execute("CREATE INDEX notice_meter_ix ON notice (meter_id, created_at)")


def downgrade() -> None:
    op.execute("DROP TABLE notice")
    op.execute("DROP TABLE zone_contact")
    op.execute("DROP TABLE processed_event")
