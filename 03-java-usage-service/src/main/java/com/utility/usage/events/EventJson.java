package com.utility.usage.events;

import java.math.BigDecimal;
import java.time.Instant;
import java.time.LocalDate;
import java.time.temporal.ChronoUnit;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.springframework.stereotype.Component;
import tools.jackson.databind.json.JsonMapper;

/**
 * Turns event JSON into Java and back. The only class that knows the events' JSON shape.
 *
 * <p>{@code JsonMapper} is Jackson 3's JSON reader and writer; Spring Boot creates one and injects it here.
 * Jackson 3's exceptions are unchecked ({@code tools.jackson.core.JacksonException} extends RuntimeException), so a
 * malformed event surfaces as an ordinary exception in the listener.
 */
@Component
public class EventJson {

    /** The value of the outbox's type column, and so of the Kafka header type. */
    public static final String USAGE_THRESHOLD_EXCEEDED = "UsageThresholdExceeded";

    private final JsonMapper mapper;

    public EventJson(JsonMapper mapper) {        // constructor injection: Spring passes its JsonMapper
        this.mapper = mapper;
    }

    /** Reads one ReadingsStored value and checks the fields this consumer cannot work without. */
    public ReadingsStored readReadingsStored(String json) {
        ReadingsStored event = mapper.readValue(json, ReadingsStored.class);   // throws on malformed JSON
        if (event.eventId() == null || event.meterId() == null || event.readings() == null || event.readings().isEmpty()) {
            throw new IllegalArgumentException("not a usable ReadingsStored event: " + json);
        }
        UUID.fromString(event.eventId());        // throws if event_id is not a UUID, before anything is written
        return event;
    }

    /**
     * Builds a UsageThresholdExceeded event (docs/api/events/usage-threshold-exceeded.schema.json) as its JSON text.
     * A LinkedHashMap keeps the fields in the contract's order, which makes the outbox rows easy to read (PostgreSQL's
     * jsonb then stores them in its own order anyway).
     */
    public String usageThresholdExceeded(UUID eventId, Instant occurredAt, String meterId, LocalDate usageDate,
                                         BigDecimal thresholdKwh, BigDecimal totalKwh, String causedByEventId) {
        Map<String, Object> event = new LinkedHashMap<>();
        event.put("event_id", eventId.toString());                                 // also the outbox row's id
        event.put("occurred_at", occurredAt.truncatedTo(ChronoUnit.MICROS).toString());  // UTC, ends in Z
        event.put("meter_id", meterId);                                            // also the Kafka key
        event.put("usage_date", usageDate.toString());                             // the India day, yyyy-MM-dd
        event.put("threshold_kwh", plain(thresholdKwh));
        event.put("total_kwh", plain(totalKwh));                                   // the total that reached it
        event.put("caused_by_event_id", causedByEventId);                          // the ReadingsStored that did it
        return mapper.writeValueAsString(event);
    }

    /** Lists the property names of a JSON object, in order: used by the tests to compare an event with its schema. */
    public List<String> propertyNames(String json) {
        @SuppressWarnings("unchecked")            // readValue(..., Map.class) gives a raw Map
        Map<String, Object> map = mapper.readValue(json, Map.class);
        return List.copyOf(map.keySet());
    }

    /**
     * A total as people write it: 10.4, 5.5, 10.0. The database keeps six decimal places (10.400000); trailing
     * zeros are dropped, but at least one decimal is kept, so a number never prints as 1E+1.
     */
    public static BigDecimal plain(BigDecimal value) {
        BigDecimal stripped = value.stripTrailingZeros();                          // 10.400000 -> 10.4, 10.000 -> 1E+1
        return stripped.scale() < 1 ? stripped.setScale(1) : stripped;             // 1E+1 -> 10.0
    }
}
