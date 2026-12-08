package com.utility.usage.events;

/**
 * Topic names, as in the AsyncAPI documents and kafka/create-topics.sh. They are contracts, so they are constants in
 * code, not settings: a different value would be a different contract.
 */
public final class Topics {

    /** Read: python-validator's ReadingsStored events, key = meter ID. */
    public static final String READINGS_STORED = "meter-readings-stored";

    /** Written, through the outbox: this service's UsageThresholdExceeded events, key = meter ID. */
    public static final String USAGE_ALERTS = "usage-alerts";

    private Topics() {                          // constants only: no instances
    }
}
