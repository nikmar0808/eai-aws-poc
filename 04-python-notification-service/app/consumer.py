"""The Kafka side of notification-service: poll, process with retries, dead-letter, commit (lessons A3 and A4).

Spring's listener container does all of this for usage-service. Here it is written out, so each step can be seen:

    poll one message
      try up to NOTIFICATION_MAX_ATTEMPTS times:  handling.handle(...)   (one database transaction)
        a PermanentError      -> no more tries: dead-letter it at once
        any other exception   -> pause, reconnect, try again; after the last try, dead-letter it
      dead-letter = publish it to <topic>.DLT and WAIT for the broker to confirm
    commit this message's offset, synchronously
    next message

The offset is committed only after the database committed or the dead-letter copy was confirmed, never before:
a crash anywhere in between makes Kafka deliver the message again (a repeat, never a loss), and processed_event
makes the repeat harmless. If the dead-letter copy cannot be written, the consumer STOPS without committing: carrying on
would commit past an event that exists nowhere else (lesson A4, "the swallowed exception").
"""

import logging
import threading
import time
import traceback
from collections.abc import Callable
from typing import Any, Protocol

import psycopg
from confluent_kafka import Consumer, KafkaError, KafkaException, Producer

from app import events, handling, store
from app.config import Settings
from app.events import PermanentError

log = logging.getLogger("notification.consumer")

DLT_SUFFIX = ".DLT"      # Spring's DeadLetterPublishingRecoverer uses the same: one dead-letter topic per source topic

# The headers Spring's DeadLetterPublishingRecoverer writes, with the same names, so a person or a tool reading any
# .DLT topic of this system finds the same information whichever language put the message there. Spring writes the
# partition and offset as binary numbers; this service writes them as text (lesson A4 shows both).
H_TOPIC = "kafka_dlt-original-topic"
H_PARTITION = "kafka_dlt-original-partition"
H_OFFSET = "kafka_dlt-original-offset"
H_GROUP = "kafka_dlt-original-consumer-group"
H_FQCN = "kafka_dlt-exception-fqcn"
H_MESSAGE = "kafka_dlt-exception-message"
H_STACKTRACE = "kafka_dlt-exception-stacktrace"
H_ATTEMPTS = "notification_dlt-attempts"       # this service's own: how many tries were made


class Message(Protocol):
    """The part of confluent_kafka.Message this module uses. A Protocol, so a test can pass a simple fake."""
    def topic(self) -> str | None: ...
    def partition(self) -> int | None: ...
    def offset(self) -> int | None: ...
    def key(self) -> bytes | None: ...
    def value(self) -> bytes | None: ...


class DeadLetterFailed(Exception):
    """The dead-letter copy was not confirmed by the broker. The consumer must stop without committing."""


class Database:
    """One connection, opened when first needed and thrown away after a failure, so the next try starts clean."""

    def __init__(self, settings: Settings) -> None:
        self._settings = settings
        self._conn: psycopg.Connection[Any] | None = None

    def get(self) -> psycopg.Connection[Any]:
        if self._conn is None or self._conn.closed:
            self._conn = store.connect(self._settings)
        return self._conn

    def reset(self) -> None:
        if self._conn is not None:
            try:
                self._conn.close()
            except Exception:                    # closing a broken connection may fail too; it is discarded anyway
                pass
        self._conn = None


class DeadLetters:
    """Publishes a failed message to <topic>.DLT, to the same partition, with the same key and value."""

    def __init__(self, producer: Any, group_id: str) -> None:
        self._producer = producer
        self._group_id = group_id

    def publish(self, msg: Message, error: BaseException, attempts: int) -> str:
        topic = f"{msg.topic()}{DLT_SUFFIX}"
        headers = [
            (H_TOPIC, str(msg.topic())), (H_PARTITION, str(msg.partition())), (H_OFFSET, str(msg.offset())),
            (H_GROUP, self._group_id), (H_FQCN, f"{type(error).__module__}.{type(error).__qualname__}"),
            (H_MESSAGE, str(error)[:1000]),
            (H_STACKTRACE, "".join(traceback.format_exception(error))[-4000:]),
            (H_ATTEMPTS, str(attempts)),
        ]
        results: list[KafkaError | None] = []
        # The same partition number as the original: the .DLT topics have the same partition count, and a replay can
        # then keep one key's events in order. (librdkafka's own partitioner would choose differently from Java's.)
        self._producer.produce(topic, value=msg.value(), key=msg.key(), partition=msg.partition(), headers=headers,
                               on_delivery=lambda err, _m: results.append(err))
        self._producer.flush(10)                 # wait up to 10 s for the broker's answer
        if not results or results[0] is not None:
            raise DeadLetterFailed(f"dead-letter copy to {topic} not confirmed: {results[0] if results else 'timeout'}")
        return topic


class Processor:
    """Retries and dead-lettering for one message. Kept apart from the Kafka consumer so tests can drive it directly."""

    def __init__(self, settings: Settings, handle: Callable[[str, bytes | None], handling.Outcome],
                 dead_letter: Callable[[Message, BaseException, int], str], on_retry: Callable[[], None],
                 sleep: Callable[[float], None] = time.sleep) -> None:
        self._settings = settings
        self._handle = handle
        self._dead_letter = dead_letter
        self._on_retry = on_retry
        self._sleep = sleep

    def process(self, msg: Message) -> str:
        """Returns what happened: applied, skipped (a repeat) or dead-lettered. Raises DeadLetterFailed."""
        where = f"{msg.topic()}[{msg.partition()}]@{msg.offset()}"
        attempts = 0
        while True:
            attempts += 1
            try:
                outcome = self._handle(str(msg.topic()), msg.value())
            except PermanentError as e:
                log.warning("permanent failure on %s: %s; to the dead-letter topic", where, e)
                topic = self._dead_letter(msg, e, attempts)
                log.warning("%s dead-lettered to %s after %d attempt(s)", where, topic, attempts)
                return "dead-lettered"
            except Exception as e:                   # anything else may pass: retry, up to the limit
                if attempts >= self._settings.NOTIFICATION_MAX_ATTEMPTS:
                    log.error("%s failed %d times (%s); to the dead-letter topic", where, attempts, e)
                    topic = self._dead_letter(msg, e, attempts)
                    log.warning("%s dead-lettered to %s after %d attempt(s)", where, topic, attempts)
                    return "dead-lettered"
                log.warning("attempt %d on %s failed (%s: %s); retrying in %s s", attempts, where,
                            type(e).__name__, e, self._settings.NOTIFICATION_RETRY_PAUSE_SECONDS)
                self._on_retry()                     # for example: throw away a broken database connection
                self._sleep(self._settings.NOTIFICATION_RETRY_PAUSE_SECONDS)
                continue
            if outcome.applied:
                log.info("applied %s %s from %s", outcome.kind, outcome.event_id, where)
                return "applied"
            log.info("skipped repeated event %s from %s", outcome.event_id, where)
            return "skipped"


class NoticeConsumer:
    """The consumer loop, run on a thread of its own by main.py. state: starting, running, stopped or failed."""

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self.state = "starting"
        self.last_error: str | None = None
        self.stop_event = threading.Event()

    def _config(self) -> dict[str, Any]:
        return {
            "bootstrap.servers": self.settings.KAFKA_BOOTSTRAP_SERVERS,
            "group.id": self.settings.NOTIFICATION_GROUP_ID,
            "client.id": "notification-service",
            "enable.auto.commit": False,        # offsets are committed by this code, after the work, never on a timer
            "auto.offset.reset": "earliest",    # a new group starts at the oldest event kept (Stage 4, lesson A11)
        }

    def run(self) -> None:
        db = Database(self.settings)
        consumer = Consumer(self._config())
        producer = Producer({"bootstrap.servers": self.settings.KAFKA_BOOTSTRAP_SERVERS,
                             "client.id": "notification-service-dlt",
                             "enable.idempotence": True})   # no duplicate dead-letter copies from the producer's retries
        dead_letters = DeadLetters(producer, self.settings.NOTIFICATION_GROUP_ID)
        processor = Processor(self.settings, lambda t, v: handling.handle(db.get(), self.settings, t, v),
                              dead_letters.publish, db.reset)
        consumer.subscribe(list(events.TOPICS),
                           on_assign=lambda _c, parts: log.info("partitions assigned: %s",
                                                                [f"{p.topic}[{p.partition}]" for p in parts]))
        self.state = "running"
        log.info("consuming %s as group %s", list(events.TOPICS), self.settings.NOTIFICATION_GROUP_ID)
        try:
            while not self.stop_event.is_set():
                msg = consumer.poll(1.0)             # wait up to 1 s for a message
                if msg is None:
                    continue
                err = msg.error()
                if err is not None:
                    if err.fatal():
                        raise KafkaException(err)
                    log.warning("Kafka reports: %s", err)   # informational (a rebalance, a broker reconnect)
                    continue
                processor.process(msg)               # raises DeadLetterFailed: then nothing below runs
                consumer.commit(message=msg, asynchronous=False)   # commits offset + 1: "done up to here"
            self.state = "stopped"
        except Exception as e:                       # DeadLetterFailed, a fatal Kafka error: stop, commit nothing
            self.state = "failed"
            self.last_error = f"{type(e).__name__}: {e}"
            log.error("consumer stopped without committing: %s", self.last_error)
        finally:
            consumer.close()                         # leaves the group at once, so a rebalance need not wait
            db.reset()
            log.info("consumer closed (%s)", self.state)
