# ADR-020: On Kubernetes, Kafka, Kafka Connect, the topics and the connectors are run by the Strimzi operator, with a Connect image built like the service images

- Status: Accepted
- Date: 7 December 2026

## Context

Under Compose, Kafka is one container from `apache/kafka`, the topics are created by a shell script in a one-shot job,
Kafka Connect is Debezium's own image, and a Python script registers both outbox connectors through Connect's REST API
([ADR-015](ADR-015-transactional-outbox-and-debezium.md)).

On Kubernetes a broker needs a stable name and its own disk, configuration changes need brokers restarted one at a
time, and topics and connectors should be described like every other resource instead of created by scripts. Amazon
MSK, the managed alternative on AWS, is not available on the Free plan the next deployment must fit.

## Decision

1. **The Strimzi operator runs Kafka.** Strimzi 1.3.1, pinned, is installed by `scripts/k8s-strimzi.ps1` as its own
   Helm release in the namespace `strimzi`, watching the namespace `eai`. Only its `v1` resource versions are used.
2. **One Kafka cluster, `eai`, in the application's chart.** One `KafkaNodePool` with one pod that is both controller
   and broker (KRaft, no ZooKeeper), Kafka 4.3.2, a 2 GiB persistent disk, replication factor 1, topics never
   created automatically. These resources keep exactly the labels they were created with, because Strimzi copies
   labels onto its pods and a changed label would restart the broker.
3. **Topics are `KafkaTopic` resources**: the same six as under Compose (three topics and their `.DLT` topics, three
   partitions each, 7 and 14 days' retention).
4. **Kafka Connect is a `KafkaConnect` resource, and each connector a `KafkaConnector` resource**, with the same
   settings as the Compose connectors. Connect reads the connectors' database password from the Secret through
   Strimzi's built-in `strimzienv` provider.
5. **The Connect image is built from a Dockerfile in the repository**, `deploy/kafka-connect`, and built, tagged,
   pushed and scanned like the four service images. It is Strimzi's Kafka image (`quay.io/strimzi/kafka`, tagged with
   the Strimzi release and the Kafka version) plus Debezium's PostgreSQL connector folder, copied from Debezium's
   image of the version Compose runs. The image upgrades its operating-system packages, removes two components a
   Connect pod never runs (Cruise Control and Kafka Exporter), and runs as Strimzi's non-root user.
6. **The Connect image's scan findings are triaged apart from the services'.** Its own ignore file,
   `deploy/kafka-connect/.trivyignore`, holds only findings in Kafka's own libraries as Strimzi ships them, each with
   an expiry date; the services' images keep the repository's `.trivyignore`, so an ID accepted for Kafka still fails
   a service image whose own libraries a pull request can update.
7. **The laptop reaches the broker through a second listener** that advertises `127.0.0.1:9092`, and a port-forward
   to the broker pod. Tools and tests on the laptop therefore use the same address as under Compose.
8. **Strimzi, the Kafka version and the Connect image's base tag move together**, as one planned upgrade. Dependabot
   is told never to propose the Strimzi image, and only patch versions of Debezium's.

## Alternatives considered

- **Kafka as a hand-written StatefulSet, or a general-purpose Kafka chart.** Possible, but every task an operator
  does (ordered restarts, topic management, certificates, connector life cycle) would be scripts of the project's own.
- **Strimzi's `build:` section**, where the operator builds the Connect image inside the cluster from a list of
  plug-ins. Common where a platform team has set up a registry for it; here it would add a second image path and a
  registry the cluster pushes to, unlike every other image.
- **Downloading Debezium from Maven Central in the Dockerfile.** Works, but copying from Debezium's image needs no
  download or checksum, and the version is written once, in the image tag.
- **Separate controller and broker pools, or three brokers.** The right shape for availability; on a laptop it
  triples the memory for no new lesson, and the node pool's `replicas` value changes it.
- **A NodePort listener with kind's port mappings.** Needs the cluster rebuilt with fixed ports; the second listener
  and a port-forward need nothing.
- **Amazon MSK or Confluent Cloud.** The usual production choice where available and paid for.
- **Replacing single vulnerable jars in Kafka's class path.** Kafka would then run on library versions it was never
  tested with.

## Consequences

- One broker means no copy of any partition: when its pod is replaced, events are kept (the disk stays), but nothing
  can be read or written for the minute it takes. Consumers and Connect reconnect by themselves; Connect's own health
  check may restart it once.
- One finding in Kafka 4.3.2's own libraries (Guava) is accepted until 31 March 2027; moving from Kafka 4.3.1 to 4.3.2
  cleared sixteen others. Clearing it is a Kafka and Strimzi upgrade: operator, resource definitions, `kafka.version`
  and the Dockerfile's tag, proved by CI's kind job.
- Strimzi is cluster-wide software: on a shared cluster it belongs to the platform team, and this chart depends on
  its resource kinds being installed first.
- Kafbat UI and the registry's web page are not deployed on the cluster, to save memory. The lag report, the console
  consumer and the REST APIs answer the same questions.
- Production alternatives: Strimzi with three or more brokers, replication factor 3, TLS listeners and access rules
  per user (`KafkaUser`); Red Hat's supported build of Strimzi; Amazon MSK with MSK Connect; Confluent Cloud.
