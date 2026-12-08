-- usage-service's transactional outbox (POC 4, Stage 4): the same shape as python-validator's (its migration 0004),
-- because the same Debezium outbox router reads it. Debezium's default column names, so the connector maps nothing.
CREATE TABLE outbox (
    id             uuid         PRIMARY KEY,                -- the event's event_id; the router copies it to header id
    aggregatetype  varchar(255) NOT NULL,                   -- the topic's name: usage-alerts
    aggregateid    varchar(255) NOT NULL,                   -- the Kafka key: the meter ID
    type           varchar(255) NOT NULL,                   -- UsageThresholdExceeded; the router copies it to header type
    payload        jsonb        NOT NULL,                   -- the event itself; becomes the message's value
    created_at     timestamptz  NOT NULL DEFAULT now()
);
-- For a clean-up that deletes old rows by age, as python-validator's does.
CREATE INDEX outbox_created_ix ON outbox (created_at);
