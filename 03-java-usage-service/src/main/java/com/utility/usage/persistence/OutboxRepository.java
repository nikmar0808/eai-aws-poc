package com.utility.usage.persistence;

import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * Writes usage-service's outbox rows. The second Debezium connector reads them from the WAL and publishes each one to
 * the topic named in aggregatetype. Joins the caller's transaction: the row exists exactly when the totals that caused
 * it were committed.
 */
@Repository
public class OutboxRepository {

    private final JdbcClient jdbc;

    public OutboxRepository(JdbcClient jdbc) {
        this.jdbc = jdbc;
    }

    /**
     * One event. CAST(... AS jsonb) turns the JSON text into PostgreSQL's parsed JSON type; an invalid JSON text
     * fails here, inside the transaction, not later in Debezium.
     */
    public void write(UUID id, String topic, String key, String type, String payloadJson) {
        jdbc.sql("""
                INSERT INTO outbox (id, aggregatetype, aggregateid, type, payload)
                VALUES (:id, :topic, :key, :type, CAST(:payload AS jsonb))
                """)
                .param("id", id)                 // = the event's event_id
                .param("topic", topic)           // aggregatetype: the router uses it as the topic
                .param("key", key)               // aggregateid: the router uses it as the Kafka key
                .param("type", type)             // the router copies it into the header type
                .param("payload", payloadJson)
                .update();
    }
}
