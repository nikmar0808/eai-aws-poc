package com.utility.usage;

import java.util.StringJoiner;
import java.util.UUID;

/**
 * Builds ReadingsStored JSON for the tests, in exactly the producer's format (the contract's field names, UTC times
 * ending in Z). Each call makes a new event_id unless one is given, as python-validator does.
 */
public final class TestEvents {

    private TestEvents() {
    }

    /** A meter ID nobody else uses in this test run, so tests sharing one database never see each other's rows. */
    public static String newMeter(String prefix) {
        return prefix + UUID.randomUUID().toString().substring(0, 8).toUpperCase();   // e.g. MTR-T-1A2B3C4D (14 chars)
    }

    /**
     * One event with a given event_id; readings as pairs of (UTC timestamp, kWh), e.g. "2026-11-25T00:00:00Z", "1.5".
     * A name of its own, not an overload of readingsStored: with two String... versions, a call such as
     * readingsStored(meter, "2026-11-25T00:00:00Z", "1.5") would fit both, and Java refuses it as ambiguous.
     */
    public static String readingsStoredWithId(String eventId, String meterId, String... timestampAndKwh) {
        StringJoiner readings = new StringJoiner(",");
        for (int i = 0; i < timestampAndKwh.length; i += 2) {
            readings.add("{\"timestamp\":\"" + timestampAndKwh[i] + "\",\"kwh_value\":" + timestampAndKwh[i + 1]
                    + ",\"voltage\":230.0}");
        }
        return "{\"event_id\":\"" + eventId + "\",\"occurred_at\":\"2026-11-25T04:30:12.345678Z\",\"meter_id\":\""
                + meterId + "\",\"grid_zone\":\"SOUTH-01\",\"readings\":[" + readings + "]}";
    }

    /** The same, with a new event ID. */
    public static String readingsStored(String meterId, String... timestampAndKwh) {
        return readingsStoredWithId(UUID.randomUUID().toString(), meterId, timestampAndKwh);
    }
}
