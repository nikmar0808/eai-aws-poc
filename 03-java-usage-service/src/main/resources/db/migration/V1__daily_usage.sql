-- usage-service's own tables (POC 4, Stage 4). Flyway runs this once, at the service's first start, as usage_app,
-- the owner of the database usage. Flyway records it in flyway_schema_history (like Alembic's alembic_version).

-- One row per meter per day: the running total. "Day" is the utility's local day in India, not the UTC day:
-- the service works out each reading's India date before it adds anything here.
CREATE TABLE meter_daily_usage (
    meter_id        varchar(20)   NOT NULL,                 -- the same limit as the event contract's meter_id
    usage_date      date          NOT NULL,                 -- the India-time day
    total_kwh       numeric(18,6) NOT NULL CHECK (total_kwh >= 0),   -- exact decimals: totals are money later
    readings_count  integer       NOT NULL CHECK (readings_count >= 0),
    updated_at      timestamptz   NOT NULL DEFAULT now(),
    PRIMARY KEY (meter_id, usage_date)                      -- also the conflict target of the service's upsert
);

-- The idempotent consumer's memory: every event ID applied. The primary key makes a second insert of the same ID
-- do nothing, which is how a repeated event is recognised, inside the same transaction as the totals.
CREATE TABLE processed_event (
    event_id      uuid        PRIMARY KEY,                  -- the event_id of a ReadingsStored event
    processed_at  timestamptz NOT NULL DEFAULT now()
);
