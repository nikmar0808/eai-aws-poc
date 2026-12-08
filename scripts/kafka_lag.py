"""Watches the event pipeline (POC 4, Stage 6): connectors, consumer lag, dead letters.

    python scripts/kafka_lag.py                       one report, then exit 0
    python scripts/kafka_lag.py --wait-zero 120       poll until every connector runs and every ACTIVE group has lag 0;
                                                      exit 0 when it does, 1 if 120 seconds pass first
    python scripts/kafka_lag.py --summary FILE        also append the report as Markdown tables to FILE (CI passes
                                                      $GITHUB_STEP_SUMMARY, so the tables appear on the run's page)
    --bootstrap HOST:PORT   Kafka (default 127.0.0.1:9092, the HOST door)
    --connect URL           Kafka Connect's REST API (default http://127.0.0.1:8083); "" to skip the connectors

Needs confluent-kafka, which e2e/requirements.txt installs: run it with the end-to-end tests' Python. The tests import
this file too (e2e/support.py), so the report and the tests compute lag the same way.

What the three parts mean:
  CONNECTORS     each Debezium connector and its task: RUNNING, or PAUSED / FAILED / UNASSIGNED. A failed connector
                 stops nothing visibly: the services keep answering, and events simply stop arriving downstream.
  CONSUMER LAG   for each group and partition: the partition's last offset minus the group's committed offset, the
                 number of events written but not yet processed by that group. Only groups with members (state
                 STABLE, or rebalancing) are expected to reach 0; a group without members, such as
                 notification-service-replay, is reported but not waited for: its "lag" is work nobody is doing yet.
  DEAD LETTERS   how many messages each <topic>.DLT holds: last offset minus first offset still kept (retention may
                 have removed older ones). Never waited for: a dead letter needs a person, not time.
"""

import argparse                                       # the command-line options above
import json                                           # Kafka Connect's answers
import sys                                            # sys.exit (the exit code)
import time                                           # time.monotonic and time.sleep for --wait-zero
import urllib.request                                 # the standard library's HTTP client, for Kafka Connect
from dataclasses import dataclass, field              # small classes with generated __init__ (like a Java record)

# confluent-kafka's AdminClient: the administrative API of Kafka (groups, offsets, topics), the same calls Kafka's own
# shell tools and every lag exporter make. Imported here, not at use, so a missing library fails at once.
from confluent_kafka import ConsumerGroupTopicPartitions, TopicPartition
from confluent_kafka.admin import AdminClient, OffsetSpec

TIMEOUT = 10                                          # seconds for one request to Kafka or Kafka Connect
ACTIVE_STATES = {"STABLE", "PREPARING_REBALANCE", "COMPLETING_REBALANCE"}   # a group with members


@dataclass
class GroupLag:
    """One consumer group: its state and, per (topic, partition), its lag."""
    group: str
    state: str
    lag: dict[tuple[str, int], int] = field(default_factory=dict)
    uncommitted: set[tuple[str, int]] = field(default_factory=set)     # partitions the group has never committed in

    @property
    def active(self) -> bool:
        return self.state in ACTIVE_STATES

    @property
    def total(self) -> int:
        """The group's whole backlog: every event written to its partitions and not yet processed by it."""
        return sum(self.lag.values())


@dataclass
class Snapshot:
    """Everything one report shows, taken at one moment."""
    connectors: dict[str, tuple[str, list[str]]]      # name -> (connector state, [task states])
    groups: list[GroupLag]
    dead_letters: dict[str, int]                      # <topic>.DLT -> messages held

    def connectors_running(self) -> bool:
        return all(c == "RUNNING" and tasks and all(t == "RUNNING" for t in tasks)
                   for c, tasks in self.connectors.values())

    def caught_up(self) -> bool:
        """True when every connector runs and every group with members has processed everything."""
        return self.connectors_running() and all(g.total == 0 for g in self.groups if g.active)


def admin(bootstrap: str) -> AdminClient:
    return AdminClient({"bootstrap.servers": bootstrap})


def end_offsets(client: AdminClient, partitions: list[TopicPartition], spec: OffsetSpec) -> dict[tuple[str, int], int]:
    """The latest (or earliest) offset of each partition. latest = the offset the NEXT event will get."""
    if not partitions:
        return {}
    futures = client.list_offsets({tp: spec for tp in partitions}, request_timeout=TIMEOUT)   # one future each
    return {(tp.topic, tp.partition): f.result().offset for tp, f in futures.items()}


def group_lag(client: AdminClient, group: str, state: str = "") -> GroupLag:
    """Lag of one group on every partition of every topic it has committed in, or is assigned now."""
    # The committed offsets: one call per group (the API takes a list, but brokers answer one group per request).
    committed_future = client.list_consumer_group_offsets([ConsumerGroupTopicPartitions(group)],
                                                          request_timeout=TIMEOUT)[group]
    committed = {(tp.topic, tp.partition): tp.offset for tp in committed_future.result().topic_partitions or []}
    # The partitions assigned right now to the group's members: a partition that never had an event has no commit,
    # but is still the group's.
    description = client.describe_consumer_groups([group], request_timeout=TIMEOUT)[group].result()
    state = state or description.state.name
    for member in description.members:
        for tp in member.assignment.topic_partitions:
            committed.setdefault((tp.topic, tp.partition), -1001)   # -1001: librdkafka's "no offset" value
    # Every OTHER partition of the group's topics too. A group with no members (stopped) has no assignment, and Kafka
    # returns committed offsets only for partitions it has committed in. An event written to a partition the group
    # has never committed in would then be invisible: the first CI run of this file missed exactly that (a stopped
    # consumer, its waiting event in such a partition, reported lag 0). Kafka's own kafka-consumer-groups.sh has the
    # same blind spot. The group's topics are taken from its commits and assignments; the broker does not keep a
    # stopped group's subscription.
    metadata = client.list_topics(timeout=TIMEOUT).topics
    for topic in {t for t, _ in committed}:
        for partition in metadata[topic].partitions if topic in metadata else []:
            committed.setdefault((topic, partition), -1001)
    partitions = [TopicPartition(t, p) for t, p in committed]
    latest = end_offsets(client, partitions, OffsetSpec.latest())
    earliest = end_offsets(client, partitions, OffsetSpec.earliest())
    result = GroupLag(group, state)
    for key in sorted(committed):
        offset = committed[key]
        if offset >= 0:
            # A committed offset is "the next one to read" (Stage 5, lesson A3), so lag = latest - committed.
            result.lag[key] = latest[key] - offset
        else:
            # Never committed here. Both consumers start from the oldest event kept (auto.offset.reset=earliest), so
            # their backlog is everything still in the partition. kafka-consumer-groups.sh shows "-" for this case,
            # which hides a real backlog; marked with * in this report instead.
            result.lag[key] = latest[key] - earliest[key]
            result.uncommitted.add(key)
    return result


def connector_states(connect_url: str) -> dict[str, tuple[str, list[str]]]:
    """Every connector's state and its tasks' states, in one call (?expand=status)."""
    if not connect_url:
        return {}
    with urllib.request.urlopen(f"{connect_url.rstrip('/')}/connectors?expand=status", timeout=TIMEOUT) as r:
        answer = json.loads(r.read().decode())
    return {name: (item["status"]["connector"]["state"], [t["state"] for t in item["status"]["tasks"]])
            for name, item in sorted(answer.items())}


def dead_letter_counts(client: AdminClient) -> dict[str, int]:
    """Messages held by each <topic>.DLT: latest minus earliest offset, summed over its partitions."""
    topics = client.list_topics(timeout=TIMEOUT).topics            # metadata: every topic and its partitions
    dlts = sorted(name for name in topics if name.endswith(".DLT"))
    partitions = [TopicPartition(t, p) for t in dlts for p in topics[t].partitions]
    latest = end_offsets(client, partitions, OffsetSpec.latest())
    earliest = end_offsets(client, partitions, OffsetSpec.earliest())
    return {t: sum(latest[(t, p)] - earliest[(t, p)] for p in topics[t].partitions) for t in dlts}


def snapshot(bootstrap: str, connect_url: str) -> Snapshot:
    client = admin(bootstrap)
    listing = client.list_consumer_groups(request_timeout=TIMEOUT).result().valid    # every group the broker knows
    groups = [group_lag(client, g.group_id, g.state.name) for g in sorted(listing, key=lambda g: g.group_id)]
    return Snapshot(connector_states(connect_url), groups, dead_letter_counts(client))


def text(s: Snapshot) -> str:
    """The report, for a terminal or a CI log."""
    lines = ["CONNECTORS"] + [f"  {n:<28} {c:<10} tasks {','.join(t) or '-'}" for n, (c, t) in s.connectors.items()]
    lines.append("CONSUMER LAG (last offset - committed offset)")
    for g in s.groups:
        lines.append(f"  {g.group:<28} {g.state:<10} total {g.total}{'' if g.active else '  (no members: not waited for)'}")
        for topic in sorted({t for t, _ in g.lag}):
            parts = ", ".join(f"p{p} {v}{'*' if (t, p) in g.uncommitted else ''}"
                              for (t, p), v in g.lag.items() if t == topic)
            lines.append(f"      {topic:<26} {parts}")
    if any(g.uncommitted for g in s.groups):
        lines.append("  * nothing committed in that partition yet: lag counted from the oldest event kept")
    lines.append("DEAD LETTERS")
    lines += [f"  {t:<28} {n}" for t, n in s.dead_letters.items()]
    return "\n".join(lines)


def markdown(s: Snapshot) -> str:
    """The same report as Markdown tables, which GitHub renders on the run's summary page."""
    out = ["### Event pipeline after the end-to-end tests", "", "| Connector | State | Tasks |", "|---|---|---|"]
    out += [f"| {n} | {c} | {', '.join(t)} |" for n, (c, t) in s.connectors.items()]
    out += ["", "| Consumer group | State | Topic | Lag per partition | Total |", "|---|---|---|---|---|"]
    for g in s.groups:
        for topic in sorted({t for t, _ in g.lag}):
            parts = ", ".join(f"p{p}: {v}{'*' if (t, p) in g.uncommitted else ''}"
                              for (t, p), v in g.lag.items() if t == topic)
            total = sum(v for (t, _), v in g.lag.items() if t == topic)
            out.append(f"| {g.group} | {g.state} | {topic} | {parts} | {total} |")
    out += ["", "| Dead-letter topic | Messages |", "|---|---|"] + [f"| {t} | {n} |" for t, n in s.dead_letters.items()]
    return "\n".join(out) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--bootstrap", default="127.0.0.1:9092")
    parser.add_argument("--connect", default="http://127.0.0.1:8083")
    parser.add_argument("--wait-zero", type=float, default=0, metavar="SECONDS")
    parser.add_argument("--summary", default="", metavar="FILE")
    args = parser.parse_args()

    started = time.monotonic()
    s = snapshot(args.bootstrap, args.connect)
    while args.wait_zero and not s.caught_up() and time.monotonic() - started < args.wait_zero:
        time.sleep(2)                                              # a poll interval, not a guess at how long it takes
        s = snapshot(args.bootstrap, args.connect)

    print(text(s))
    if args.summary:
        with open(args.summary, "a", encoding="utf-8") as f:       # "a": append, as GitHub expects for the summary
            f.write(markdown(s))
    if args.wait_zero:
        waited = time.monotonic() - started
        if s.caught_up():
            print(f"caught up: every connector RUNNING, every active group at lag 0 ({waited:.0f} s)")
            return 0
        print(f"NOT caught up after {waited:.0f} s: see the connectors and the active groups above")
        return 1
    return 0


if __name__ == "__main__":                                         # runs only when started as a script
    sys.exit(main())
