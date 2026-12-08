"""Checks every event schema's example events: every valid-*.json must pass its schema, every invalid-*.json must fail.

Run from the repository root:  python scripts/check-event-examples.py
Exit code 0 when every example behaves as its name says, 1 otherwise. Used by CI (contract-lint) and by hand.

Layout (Stage 2b): one schema file per event type, and one folder of examples per schema, named after it:
  docs/api/events/readings-stored.schema.json              docs/api/events/examples/readings-stored/*.json
  docs/api/events/voltage-excursion-detected.schema.json   docs/api/events/examples/voltage-excursion-detected/*.json
A schema with no examples folder, or an empty one, is a failure: every contract must be proved by examples.

The format checker matters: without it, "format": "date-time" is only a comment, and a timestamp with no UTC offset
would pass. jsonschema checks date-time only when the rfc3339-validator package is installed, so this script refuses
to run without it.
"""

import json                                    # reads the schema and example files
import sys                                     # sys.exit: the exit code CI looks at
from importlib.util import find_spec           # asks whether a package could be imported, without importing it
from pathlib import Path

from jsonschema import Draft7Validator         # the draft-07 validator, the version the schemas declare

EVENTS = Path("docs/api/events")               # where the schema files live
EXAMPLES = EVENTS / "examples"                 # one sub-folder per schema


def check_one(schema_path: Path) -> tuple[int, int]:
    """Checks one schema's examples. Returns (examples checked, examples not as expected)."""
    name = schema_path.name.removesuffix(".schema.json")         # "readings-stored" from "readings-stored.schema.json"
    schema = json.loads(schema_path.read_text(encoding="utf-8"))
    Draft7Validator.check_schema(schema)                         # the schema itself must be a valid draft-07 schema
    validator = Draft7Validator(schema, format_checker=Draft7Validator.FORMAT_CHECKER)

    files = sorted((EXAMPLES / name).glob("*.json"))             # [] when the folder is missing or empty
    if not files:
        print(f"FAIL  {name}: no examples in {EXAMPLES / name}")
        return 0, 1
    failures = 0
    for path in files:
        # Every error the validator finds, sorted by where it is, so the first one printed is stable between runs.
        errors = sorted(validator.iter_errors(json.loads(path.read_text(encoding="utf-8"))), key=lambda e: list(e.path))
        expected_valid = path.name.startswith("valid-")          # the file's name says what it must do
        if expected_valid and not errors:
            print(f"ok    {name}/{path.name}: valid, as expected")
        elif not expected_valid and errors:
            where = "/".join(str(p) for p in errors[0].path) or "(top level)"
            print(f"ok    {name}/{path.name}: rejected, as expected, at {where}: {errors[0].message}")
        else:
            failures += 1
            print(f"FAIL  {name}/{path.name}: expected {'valid' if expected_valid else 'invalid'}, got "
                  f"{'valid' if not errors else 'invalid: ' + errors[0].message}")
    return len(files), failures


def main() -> int:
    if find_spec("rfc3339_validator") is None:
        print("rfc3339-validator is not installed: date-time formats would not be checked")
        return 1
    schemas = sorted(EVENTS.glob("*.schema.json"))
    total = failed = 0
    for schema_path in schemas:
        checked, failures = check_one(schema_path)
        total += checked
        failed += failures
    print(f"{len(schemas)} schemas, {total} examples, {failed} not as expected")
    return 1 if failed or not schemas else 0


if __name__ == "__main__":
    sys.exit(main())
