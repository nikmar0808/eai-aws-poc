"""Retries and dead-lettering, decided by Processor, tested with stand-ins for the handler and the dead-letter topic:
no Docker, so every branch of lesson A4's decision is checked in milliseconds. The real Kafka tests then only need to
show the wiring (test_consumer_kafka.py).
"""

import pytest

from app.config import Settings
from app.consumer import DeadLetterFailed, Processor
from app.events import InvalidEvent
from app.handling import Outcome


class FakeMessage:
    """Just enough of confluent_kafka.Message."""

    def topic(self) -> str:
        return "grid-alerts"

    def partition(self) -> int:
        return 1

    def offset(self) -> int:
        return 41

    def key(self) -> bytes:
        return b"SOUTH-01"

    def value(self) -> bytes:
        return b"{}"


class Recorder:
    """Plays the handler, the dead-letter publisher, the reconnect and the pause, and records each call."""

    def __init__(self, failures: list[Exception], dead_letter_error: Exception | None = None) -> None:
        self.failures = failures              # raised one by one by the handler; then it succeeds
        self.dead_letter_error = dead_letter_error
        self.handled = 0
        self.dead_letters: list[tuple[str, int]] = []
        self.retries = 0
        self.sleeps: list[float] = []

    def handle(self, topic: str, value: bytes | None) -> Outcome:
        self.handled += 1
        if self.failures:
            raise self.failures.pop(0)
        return Outcome(True, "e-1", "VoltageExcursionDetected")

    def dead_letter(self, msg, error: BaseException, attempts: int) -> str:
        if self.dead_letter_error:
            raise self.dead_letter_error
        self.dead_letters.append((type(error).__name__, attempts))
        return "grid-alerts.DLT"

    def processor(self) -> Processor:
        settings = Settings(NOTIFICATION_DB_PASSWORD="x", NOTIFICATION_MAX_ATTEMPTS=3,
                            NOTIFICATION_RETRY_PAUSE_SECONDS=0.5)
        return Processor(settings, self.handle, self.dead_letter, self._retry, self.sleeps.append)

    def _retry(self) -> None:
        self.retries += 1


def test_a_failure_that_passes_is_retried_and_then_applied() -> None:
    r = Recorder([ConnectionError("database restarting"), ConnectionError("still restarting")])
    assert r.processor().process(FakeMessage()) == "applied"
    assert (r.handled, r.retries, r.sleeps, r.dead_letters) == (3, 2, [0.5, 0.5], [])


def test_a_failure_that_does_not_pass_is_dead_lettered_after_the_last_attempt() -> None:
    r = Recorder([ConnectionError("down")] * 5)
    assert r.processor().process(FakeMessage()) == "dead-lettered"
    assert (r.handled, r.dead_letters) == (3, [("ConnectionError", 3)])       # 3 attempts, no fourth


def test_a_permanent_failure_is_dead_lettered_at_once_without_retries() -> None:
    r = Recorder([InvalidEvent("not JSON")])
    assert r.processor().process(FakeMessage()) == "dead-lettered"
    assert (r.handled, r.retries, r.sleeps, r.dead_letters) == (1, 0, [], [("InvalidEvent", 1)])


def test_a_repeat_is_reported_as_skipped() -> None:
    r = Recorder([])
    r.handle = lambda topic, value: Outcome(False, "e-1", "VoltageExcursionDetected")   # type: ignore[method-assign]
    assert r.processor().process(FakeMessage()) == "skipped"


def test_when_the_dead_letter_copy_fails_the_error_reaches_the_loop_so_nothing_is_committed() -> None:
    # The swallowed-exception trap of lesson A4: catching this and carrying on would commit past a lost event.
    r = Recorder([InvalidEvent("bad")], dead_letter_error=DeadLetterFailed("broker gone"))
    with pytest.raises(DeadLetterFailed):
        r.processor().process(FakeMessage())
