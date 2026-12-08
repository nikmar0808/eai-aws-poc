"""The event contracts, loaded once for the tests that check real events against them (POC 4, Stages 2 and 2b).

The schema files are the ones CI checks the example events against (scripts/check-event-examples.py), so the
service's events and the contracts can never drift apart unnoticed. Not a test file itself: pytest collects only
test_*.py.

The format checker matters: without it, "format": "date-time" is only a comment, and jsonschema checks date-time only
when the rfc3339-validator package is installed (Stage 1, lesson A3). find_spec stops the run instead of letting the
tests quietly check less.
"""

import json                                    # reads the schema files' JSON text into Python dicts
from importlib.util import find_spec           # asks "could this package be imported?" without importing it
from pathlib import Path                       # file paths that work on Windows and Linux alike
from typing import Any

from jsonschema import Draft7Validator         # the JSON Schema checker, for the draft-07 version the schemas use

# Path(__file__)       this file:            02-python-transformation-api/tests/event_schema.py
# .resolve()           made absolute
# .parents[2]          two folders up:       the repository root (parents[0] is tests/, parents[1] the service folder)
EVENTS_DIR = Path(__file__).resolve().parents[2] / "docs" / "api" / "events"

# The two contracts, by the name their files share (Stage 2b): <name>.schema.json and examples/<name>/.
READINGS_STORED = "readings-stored"
VOLTAGE_EXCURSION = "voltage-excursion-detected"

# The contract's own valid example of ReadingsStored (Stage 2 compares the built event's fields with it).
EXAMPLE_FILE = EVENTS_DIR / "examples" / READINGS_STORED / "valid-01-two-readings.json"

# This runs once, when the first test file imports this module. A RuntimeError here stops the whole test run.
if find_spec("rfc3339_validator") is None:
    raise RuntimeError("rfc3339-validator is not installed: date-time formats would not be checked")


def _validator(name: str) -> Draft7Validator:
    """A validator for one contract, with "format" keywords (date-time) checked, not treated as comments."""
    schema = json.loads((EVENTS_DIR / f"{name}.schema.json").read_text(encoding="utf-8"))
    return Draft7Validator(schema, format_checker=Draft7Validator.FORMAT_CHECKER)


# One validator per contract, built once. A dict comprehension: {name: validator} for each name.
VALIDATORS = {name: _validator(name) for name in (READINGS_STORED, VOLTAGE_EXCURSION)}


def contract_errors(event: dict[str, Any], contract: str = READINGS_STORED) -> list[str]:
    """Every way the event breaks the named contract, as readable messages; an empty list means it is valid.

    contract defaults to readings-stored, the first contract, so the Stage 2 tests read exactly as before.
    """
    # iter_errors gives one error object per problem. error.path is where it is, e.g. ["readings", 0], written here
    # as "readings/0" ("(top)" when the problem is at the top level), followed by jsonschema's own message.
    return [f"{'/'.join(str(p) for p in error.path) or '(top)'}: {error.message}"
            for error in VALIDATORS[contract].iter_errors(event)]
