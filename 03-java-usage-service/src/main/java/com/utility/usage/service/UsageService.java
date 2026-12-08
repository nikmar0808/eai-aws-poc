package com.utility.usage.service;

import com.utility.usage.configuration.UsageProperties;
import com.utility.usage.events.EventJson;
import com.utility.usage.events.ReadingsStored;
import com.utility.usage.events.Topics;
import com.utility.usage.persistence.OutboxRepository;
import com.utility.usage.persistence.UsageRepository;
import java.math.BigDecimal;
import java.time.Instant;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * The consumer's unit of work, the asset replacement's Inventory step in this domain (lesson A2):
 * one ReadingsStored event, one local transaction, four steps.
 *
 * <ol>
 *   <li>Skip the event if its ID was processed before (idempotent consumer).</li>
 *   <li>Add its readings to the meter's daily totals.</li>
 *   <li>For each day whose total crossed the threshold, write a UsageThresholdExceeded event to the outbox.</li>
 *   <li>Commit. The ID, the totals and the outbox rows are saved together, or none of them is.</li>
 * </ol>
 *
 * <p>{@code @Transactional} is the EJB container-managed transaction of 2013: Spring opens a transaction before the
 * method and commits when it returns normally, or rolls back when it throws. The listener commits the Kafka offset
 * only after this method has returned, so the database commit always comes first (lesson A3).
 */
@Service
public class UsageService {

    private static final Logger log = LoggerFactory.getLogger(UsageService.class);

    /** What happened to one event: applied or skipped, and the days for which an alert was written. */
    public record Outcome(boolean applied, List<LocalDate> alertDays) {
    }

    private final UsageRepository usage;
    private final OutboxRepository outbox;
    private final EventJson json;
    private final UsageProperties settings;

    public UsageService(UsageRepository usage, OutboxRepository outbox, EventJson json, UsageProperties settings) {
        this.usage = usage;
        this.outbox = outbox;
        this.json = json;
        this.settings = settings;
    }

    @Transactional
    public Outcome apply(ReadingsStored event) {
        UUID eventId = UUID.fromString(event.eventId());
        // Step 1. A repeat: the first copy's transaction already did everything, outbox row included. Nothing to do.
        if (!usage.markProcessed(eventId)) {
            log.info("skipped repeated event {} for meter {}", eventId, event.meterId());
            return new Outcome(false, List.of());
        }
        BigDecimal threshold = settings.dailyThresholdKwh();
        List<LocalDate> alertDays = new ArrayList<>();
        // Step 2. One upsert per local day the readings fall on (usually one; two around midnight).
        Map<LocalDate, DailyTotals.DayAmount> days = DailyTotals.byLocalDay(event.readings(), settings.zone());
        for (Map.Entry<LocalDate, DailyTotals.DayAmount> day : days.entrySet()) {
            BigDecimal added = day.getValue().kwh();
            BigDecimal after = usage.addToDay(event.meterId(), day.getKey(), added, day.getValue().readings());
            BigDecimal before = after.subtract(added);       // the total just before this event's amount was added
            // Step 3. The rule fires on the crossing only: below before, at or above after.
            if (DailyTotals.crossed(before, after, threshold)) {
                UUID alertId = UUID.randomUUID();             // a new event, so a new ID
                String payload = json.usageThresholdExceeded(alertId, Instant.now(), event.meterId(), day.getKey(),
                        threshold, after, event.eventId());   // caused_by_event_id: the event that crossed it
                outbox.write(alertId, Topics.USAGE_ALERTS, event.meterId(), EventJson.USAGE_THRESHOLD_EXCEEDED, payload);
                alertDays.add(day.getKey());
                log.info("meter {} crossed {} kWh on {} (total {}): alert {} caused by {}", event.meterId(),
                        threshold, day.getKey(), EventJson.plain(after), alertId, eventId);
            }
        }
        log.info("applied event {} for meter {}: {} day(s), {} alert(s)", eventId, event.meterId(), days.size(),
                alertDays.size());
        return new Outcome(true, List.copyOf(alertDays));
    }   // Step 4: Spring commits here. Any exception above rolls back all of it, processed_event row included.
}
