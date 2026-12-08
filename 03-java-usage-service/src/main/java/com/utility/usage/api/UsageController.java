package com.utility.usage.api;

import com.fasterxml.jackson.annotation.JsonProperty;
import com.utility.usage.events.EventJson;
import com.utility.usage.persistence.UsageRepository;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.List;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

/**
 * The internal read endpoint: GET /api/v1/usage/{meterId}/daily lists a meter's daily totals, newest day first.
 * Internal, like python-validator behind the gateway: published on 127.0.0.1 only, no token (lesson A9).
 * Read-only: the totals change only through events.
 */
@RestController
@RequestMapping("/api/v1/usage")
public class UsageController {

    /** One day, in the same snake_case style as the rest of this project's JSON. */
    public record DayView(@JsonProperty("usage_date") LocalDate usageDate,       // written as 2026-11-25
                          @JsonProperty("total_kwh") BigDecimal totalKwh,
                          @JsonProperty("readings_count") int readingsCount) {
    }

    private final UsageRepository usage;

    public UsageController(UsageRepository usage) {
        this.usage = usage;
    }

    @GetMapping("/{meterId}/daily")
    public List<DayView> daily(@PathVariable String meterId) {      // {meterId} in the path becomes this argument
        return usage.dailyFor(meterId).stream()
                .map(d -> new DayView(d.usageDate(), EventJson.plain(d.totalKwh()), d.readingsCount()))
                .toList();                                           // an unknown meter: [] with 200
    }
}
