# usage-service image (POC 4, Stage 4). The same two-stage pattern as the gateway's Dockerfile: Maven builds the jar
# in a first image, and only the jar is copied into a small Java runtime image, run as a user without root rights.

# --- Stage 1: build. The same Maven image as the gateway; Maven downloads the libraries pom.xml names. ---
FROM maven:3.9.6-eclipse-temurin-21-alpine AS compiler
WORKDIR /build
# pom.xml alone first: its dependencies are downloaded into a layer of their own, which Docker reuses on the next
# build as long as pom.xml is unchanged, so a code change does not download everything again.
COPY pom.xml .
RUN mvn dependency:go-offline -B
COPY src ./src
# The tests need Docker (Testcontainers) and run in CI's usage-build-test job instead: skipped here.
RUN mvn clean package -DskipTests -B

# --- Stage 2: run. A Java runtime only (no compiler, no Maven): smaller, and less to scan. ---
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app
# Alpine's security fixes on top of the base image (ADR-012), as in the gateway.
RUN apk upgrade --no-cache
RUN addgroup -S appgroup && adduser -S appuser -G appgroup    # a system user and group, no password, no shell login
COPY --from=compiler /build/target/usage-service.jar usage-service.jar
RUN chown -R appuser:appgroup /app
USER appuser
EXPOSE 8084
ENTRYPOINT ["java", "-jar", "usage-service.jar"]
