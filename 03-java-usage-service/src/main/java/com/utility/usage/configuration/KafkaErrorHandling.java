package com.utility.usage.configuration;

import java.time.DateTimeException;
import org.apache.kafka.common.TopicPartition;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.dao.DataIntegrityViolationException;
import org.springframework.kafka.core.KafkaTemplate;
import org.springframework.kafka.listener.DeadLetterPublishingRecoverer;
import org.springframework.kafka.listener.DefaultErrorHandler;
import org.springframework.util.backoff.FixedBackOff;
import tools.jackson.core.JacksonException;

/**
 * What usage-service's listener does with an event that fails (POC 4, Stage 5, lesson A4).
 *
 * <p>Until Stage 5 Spring's default applied: the event was tried 10 times with no pause, then logged and SKIPPED, its
 * offset committed. The event was gone. This replaces that with the pattern notification-service writes by hand:
 * <ul>
 *   <li>a failure that may pass (the database restarting) is tried 3 times in all, 1 second apart;</li>
 *   <li>a failure that can never pass (malformed JSON, a bad UUID or time, a reading the table refuses) is not retried;
 *   </li>
 *   <li>after the last try the event is published, unchanged, to {@code <topic>.DLT} (same partition), with headers
 *       saying where it came from and why it failed; only then is its offset committed.</li>
 * </ul>
 * Spring Boot finds this bean and gives it to the listener container of every {@code @KafkaListener}.
 */
@Configuration
public class KafkaErrorHandling {

    @Bean
    public DefaultErrorHandler kafkaErrorHandler(KafkaTemplate<?, ?> template) {
        // The template Spring Boot creates from spring.kafka.producer.* (String keys and values by default): the raw
        // text of the failed event is copied as it is. The destination is chosen here, not left to Spring's default:
        // Spring for Apache Kafka 4 names the dead-letter topic "<topic>-dlt" (the pre-check saw it look for
        // meter-readings-stored-dlt), while this project's topics end in ".DLT" (kafka/create-topics.sh, since Stage 0,
        // and notification-service). The same partition as the original, as notification-service does.
        DeadLetterPublishingRecoverer recoverer = new DeadLetterPublishingRecoverer(template,
                (record, exception) -> new TopicPartition(record.topic() + ".DLT", record.partition()));
        // FixedBackOff(interval in ms, number of RETRIES): 1 try + 2 retries, 1 second apart.
        DefaultErrorHandler handler = new DefaultErrorHandler(recoverer, new FixedBackOff(1000L, 2L));
        // Permanent failures: straight to the dead-letter topic. The handler looks through the listener's wrapping
        // exception for these causes. (Spring already treats its own conversion errors this way.)
        handler.addNotRetryableExceptions(
                IllegalArgumentException.class,            // EventJson's checks, UUID.fromString
                JacksonException.class,                    // not JSON, or JSON of the wrong shape
                DateTimeException.class,                   // a timestamp that is not a date-time
                DataIntegrityViolationException.class);    // a row the database refuses (CHECK total_kwh >= 0)
        return handler;
    }
}
