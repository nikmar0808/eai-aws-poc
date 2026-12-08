package com.utility.usage.persistence;

import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * usage-service's SQL for its own two tables. Plain SQL through JdbcClient (POC 3), so every statement is visible.
 * Every method joins the caller's transaction: it is UsageService's {@code @Transactional} that commits or rolls back.
 */
@Repository
public class UsageRepository {

    /** One row of the read endpoint. JdbcClient maps the columns usage_date ... to the components usageDate .... */
    public record DailyUsage(LocalDate usageDate, BigDecimal totalKwh, int readingsCount) {
    }

    private final JdbcClient jdbc;

    public UsageRepository(JdbcClient jdbc) {    // JdbcClient is created by Spring Boot from the DataSource
        this.jdbc = jdbc;
    }

    /**
     * Records an event ID as processed. Returns false when it already was: the event is a repeat.
     * ON CONFLICT DO NOTHING turns the duplicate key into "0 rows inserted" instead of an error, so the transaction
     * stays usable. If two copies of one event are processed at the same moment, the second insert waits for the
     * first transaction and then inserts nothing: only one copy is ever applied.
     */
    public boolean markProcessed(UUID eventId) {
        int inserted = jdbc.sql("INSERT INTO processed_event (event_id) VALUES (:id) ON CONFLICT (event_id) DO NOTHING")
                .param("id", eventId)
                .update();                       // the number of rows inserted: 1 or 0
        return inserted == 1;
    }

    /**
     * Adds an amount to a meter's day and returns the day's NEW total, in one statement.
     * The first reading of a day inserts the row; later ones update it (an "upsert"). ON CONFLICT ... DO UPDATE locks
     * the row, so two transactions adding to the same meter and day queue up behind each other, and each gets back
     * the total including everything committed before it. That is what makes the crossing check safe (lesson A5).
     * EXCLUDED is PostgreSQL's name for the row the INSERT tried to write.
     */
    public BigDecimal addToDay(String meterId, LocalDate day, BigDecimal kwh, int readings) {
        return jdbc.sql("""
                INSERT INTO meter_daily_usage (meter_id, usage_date, total_kwh, readings_count)
                VALUES (:meter, :day, :kwh, :readings)
                ON CONFLICT (meter_id, usage_date) DO UPDATE
                   SET total_kwh      = meter_daily_usage.total_kwh + EXCLUDED.total_kwh,
                       readings_count = meter_daily_usage.readings_count + EXCLUDED.readings_count,
                       updated_at     = now()
                RETURNING total_kwh
                """)
                .param("meter", meterId)
                .param("day", day)
                .param("kwh", kwh)
                .param("readings", readings)
                .query(BigDecimal.class)         // RETURNING makes the INSERT give back a row, read like a query
                .single();
    }

    /** The read endpoint: a meter's days, newest first. An unknown meter gives an empty list. */
    public List<DailyUsage> dailyFor(String meterId) {
        return jdbc.sql("""
                SELECT usage_date, total_kwh, readings_count
                  FROM meter_daily_usage
                 WHERE meter_id = :meter
                 ORDER BY usage_date DESC
                """)
                .param("meter", meterId)
                .query(DailyUsage.class)         // a record: mapped by column name, snake_case to camelCase
                .list();
    }
}
