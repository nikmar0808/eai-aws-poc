# The Kafka Connect image for the cluster: Strimzi's own Kafka image (which the operator knows how to start and
# configure), plus Debezium's PostgreSQL connector, copied from Debezium's Connect image of the same version POC 4
# used in Compose. Built and pushed to the local registry by scripts/k8s-images.ps1 as
# localhost:5001/eai-kafka-connect:<tag>; the Helm chart (deploy/helm/eai/templates/kafka/connect.yaml) names that image.
#
# POC 5, Stage 8: CI now scans this image like the four service images (image-scan, nightly scan). Every finding of the
# first scan came from Strimzi's base image, none from the Debezium folder added here. Two steps below remove what can
# be removed without waiting for a new Strimzi release; what remains is accepted, with a reason and an expiry date, in
# this folder's .trivyignore.

# Stage 1 of the build: Debezium's image, used only as a source of files (nothing from it runs).
FROM quay.io/debezium/connect:3.7.1.Final AS debezium

# Stage 2: Strimzi's Kafka image. The tag pairs the Strimzi release with the Kafka version: it must match the
# operator's release and kafka.version in the Helm chart's values.yaml.
FROM quay.io/strimzi/kafka:1.3.1-kafka-4.3.2

# The base image runs as user 1001; installing packages and deleting folders needs root, for these steps only.
USER root

# Operating-system packages: take the fixed versions Red Hat has published since Strimzi built its image (curl, expat,
# sqlite and others, in the first scan). microdnf is the small package manager of Red Hat's minimal images, as apt-get
# is of Debian's; the four service images do the same with apt-get upgrade (ADR-012). clean all drops the download
# cache, so it does not stay in the image.
RUN microdnf -y upgrade --nodocs && microdnf clean all

# Two components of Strimzi's image that a Kafka Connect pod never runs: Cruise Control (Kafka's partition-rebalancing
# service, which runs in a pod of its own when a Kafka resource asks for it) and Kafka Exporter (the lag exporter,
# which also runs in a pod of its own, from Strimzi's unchanged image). They carried 12 of the first scan's findings.
# Deleted in this layer, they are gone from the image's file system, which is what Trivy scans.
RUN rm -rf /opt/cruise-control /opt/kafka-exporter

# Back to the base image's own user: the container must not run as root.
USER 1001

# Strimzi's image loads every plugin folder under /opt/kafka/plugins. The connector folder holds Debezium's own
# jars and the PostgreSQL driver; Kafka's libraries come from the Strimzi image.
COPY --from=debezium /kafka/connect/debezium-connector-postgres /opt/kafka/plugins/debezium-connector-postgres
