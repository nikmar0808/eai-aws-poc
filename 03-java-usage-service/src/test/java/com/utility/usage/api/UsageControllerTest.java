package com.utility.usage.api;

import static org.mockito.Mockito.when;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.content;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import com.utility.usage.persistence.UsageRepository;
import com.utility.usage.persistence.UsageRepository.DailyUsage;
import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.List;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.webmvc.test.autoconfigure.WebMvcTest;
import org.springframework.test.context.bean.override.mockito.MockitoBean;
import org.springframework.test.web.servlet.MockMvc;

/**
 * A slice test of the read endpoint (testing track, Part 1): only the web layer starts (@WebMvcTest), the repository
 * is replaced by a Mockito stand-in (@MockitoBean), and MockMvc sends requests without a real server or database.
 * Checks the URL, the JSON field names and how totals are written. Spring Boot 4 moved @WebMvcTest to the package
 * org.springframework.boot.webmvc.test.autoconfigure.
 */
@WebMvcTest(UsageController.class)
class UsageControllerTest {

    @Autowired MockMvc mvc;
    @MockitoBean UsageRepository usage;

    @Test
    void a_meters_days_come_back_newest_first_in_snake_case() throws Exception {
        when(usage.dailyFor("MTR-0001")).thenReturn(List.of(
                new DailyUsage(LocalDate.of(2026, 11, 26), new BigDecimal("11.000000"), 1),
                new DailyUsage(LocalDate.of(2026, 11, 25), new BigDecimal("3.500000"), 2)));
        mvc.perform(get("/api/v1/usage/MTR-0001/daily"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$[0].usage_date").value("2026-11-26"))     // a date as text, not an array of numbers
                .andExpect(jsonPath("$[0].total_kwh").value(11.0))
                .andExpect(jsonPath("$[1].total_kwh").value(3.5))
                .andExpect(jsonPath("$[1].readings_count").value(2));
    }

    @Test
    void an_unknown_meter_gives_an_empty_list() throws Exception {
        when(usage.dailyFor("MTR-NONE")).thenReturn(List.of());
        mvc.perform(get("/api/v1/usage/MTR-NONE/daily"))
                .andExpect(status().isOk())
                .andExpect(content().json("[]"));
    }
}
