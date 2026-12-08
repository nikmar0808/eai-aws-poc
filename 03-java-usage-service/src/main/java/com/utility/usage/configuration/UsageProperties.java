package com.utility.usage.configuration;

import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Positive;
import java.math.BigDecimal;
import java.time.ZoneId;
import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.validation.annotation.Validated;

/**
 * The business settings under {@code usage.*} in application.properties, bound once at start-up.
 *
 * <p>A record: Spring Boot fills its components from the properties ({@code usage.daily-threshold-kwh} becomes
 * {@code dailyThresholdKwh}). {@code @Validated} checks the constraints at start-up, so a missing or zero threshold
 * stops the service with a clear message instead of producing wrong alerts later.
 *
 * @param dailyThresholdKwh the day's threshold per meter, in kWh; an alert is raised when a total first reaches it
 * @param zone              the zone whose calendar decides a reading's day (Asia/Kolkata)
 */
@Validated
@ConfigurationProperties(prefix = "usage")
public record UsageProperties(@NotNull @Positive BigDecimal dailyThresholdKwh, @NotNull ZoneId zone) {
}
