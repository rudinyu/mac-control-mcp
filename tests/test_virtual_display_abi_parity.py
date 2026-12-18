#!/usr/bin/env python3
"""Compare the compiled Swift diagnostic inventory with the Objective-C guard tables."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path
from typing import Any


EXPECTED_CLASS_COUNTS = {
    "CGVirtualDisplayDescriptor": 9,
    "CGVirtualDisplay": 3,
    "CGVirtualDisplaySettings": 3,
    "CGVirtualDisplayMode": 1,
}
EXPECTED_FIELDS = {
    "class_name",
    "selector_name",
    "argument_count",
    "return_encoding",
    "argument_encodings",
    "implicit_argument_encodings",
}


def read_dump(command: list[str]) -> list[dict[str, Any]]:
    result = subprocess.run(command, capture_output=True, text=True, check=True)
    decoded = json.loads(result.stdout)
    if not isinstance(decoded, list):
        raise ValueError("signature inventory root must be an array")

    records: list[dict[str, Any]] = []
    seen: set[tuple[str, str]] = set()
    for record in decoded:
        if not isinstance(record, dict) or set(record) != EXPECTED_FIELDS:
            raise ValueError("signature inventory record has an unexpected shape")
        class_name = record["class_name"]
        selector_name = record["selector_name"]
        argument_count = record["argument_count"]
        return_encoding = record["return_encoding"]
        argument_encodings = record["argument_encodings"]
        implicit_argument_encodings = record["implicit_argument_encodings"]
        if (not isinstance(class_name, str) or not isinstance(selector_name, str)
                or type(argument_count) is not int or not isinstance(return_encoding, str)
                or not isinstance(argument_encodings, list)
                or not all(isinstance(item, str) for item in argument_encodings)
                or implicit_argument_encodings != ["@", ":"]):
            raise ValueError("signature inventory contains invalid field types")
        key = (class_name, selector_name)
        if key in seen:
            raise ValueError("signature inventory contains a duplicate class/selector pair")
        seen.add(key)
        if argument_count != len(argument_encodings):
            raise ValueError("signature inventory argument count does not match its argument list")
        records.append(record)
    return sorted(records, key=lambda item: (item["class_name"], item["selector_name"]))


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: test_virtual_display_abi_parity.py OBJC_DUMP SWIFT_DUMP", file=sys.stderr)
        return 2

    objc_records = read_dump([str(Path(sys.argv[1])), "--dump-signature-table"])
    swift_records = read_dump([str(Path(sys.argv[2]))])
    if len(objc_records) != 16 or len(swift_records) != 16:
        raise ValueError("expected exactly 16 guarded virtual-display method signatures")

    expected_counts = EXPECTED_CLASS_COUNTS
    for name, records in (("Objective-C", objc_records), ("Swift", swift_records)):
        counts: dict[str, int] = {}
        for record in records:
            counts[record["class_name"]] = counts.get(record["class_name"], 0) + 1
        if counts != expected_counts:
            raise ValueError(f"{name} inventory has an unexpected class grouping")

    if objc_records != swift_records:
        print("Swift and Objective-C virtual-display ABI tables differ", file=sys.stderr)
        print("Objective-C:", json.dumps(objc_records, sort_keys=True), file=sys.stderr)
        print("Swift:", json.dumps(swift_records, sort_keys=True), file=sys.stderr)
        return 1

    print("virtual-display ABI parity: 16 signatures matched for the host architecture")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, subprocess.CalledProcessError, json.JSONDecodeError, ValueError) as error:
        print(f"virtual-display ABI parity failed: {error}", file=sys.stderr)
        raise SystemExit(1)
