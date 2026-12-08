package com.utility.usage;

import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.context.properties.ConfigurationPropertiesScan;

/**
 * usage-service's starting point (POC 4, Stage 4).
 *
 * <p>{@code @SpringBootApplication} switches on component scanning of this package and below (the listener, the
 * service, the repositories, the controller) and Spring Boot's auto-configuration (the connection pool, Flyway,
 * the Kafka listener container, Tomcat). {@code @ConfigurationPropertiesScan} finds {@code UsageProperties}.
 */
@SpringBootApplication
@ConfigurationPropertiesScan
public class UsageServiceApplication {

    public static void main(String[] args) {
        SpringApplication.run(UsageServiceApplication.class, args);   // start Spring; returns once Tomcat listens
    }
}
