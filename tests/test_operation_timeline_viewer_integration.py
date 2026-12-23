"""Offline integration between the Python timeline exporter and Swift viewer importer."""

from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_operation_timeline import _STEP_KINDS, OperationTimeline


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: test_operation_timeline_viewer_integration.py SWIFT_TEST_BINARY")

    timeline = OperationTimeline()
    timeline.record_browser_call(
        call_kind="snapshot",
        step_kind="locate",
        duration_ms=5,
        state="transport_returned",
    )
    timeline.record_computer_use_call(
        action="click",
        duration_ms=17,
        state="transport_returned",
        result_classification="no_delivery_evidence",
    )
    timeline.attach_redacted_frame(
        2,
        width=2,
        height=2,
        rgba_pixels=bytes(
            (
                31, 67, 101, 255,
                201, 202, 203, 255,
                41, 71, 103, 255,
                211, 212, 213, 255,
            )
        ),
        mask_rectangles=((1, 0, 1, 2),),
    )

    # The viewer must accept every step kind that the exporter can write.
    for step_kind in sorted(_STEP_KINDS):
        acts = step_kind in {"action", "navigate"}
        timeline.record_browser_call(
            call_kind="action" if acts else "snapshot",
            step_kind=step_kind,
            duration_ms=1,
            state="transport_returned",
            action={"action": "click", "navigate": "navigate"}.get(step_kind),
        )

    with tempfile.TemporaryDirectory(prefix="operation-timeline-viewer-integration-") as directory:
        export_path = Path(directory) / "timeline.json"
        export_path.write_text(timeline.to_json(), encoding="utf-8")
        result = subprocess.run(
            [sys.argv[1], "--import-export", str(export_path)],
            check=False,
            capture_output=True,
            text=True,
            timeout=10,
        )

    expected = (
        "OperationTimelineViewer Python export import passed: "
        f"events={2 + len(_STEP_KINDS)} frames=1 masked_pixels=2."
    )
    if result.returncode != 0 or result.stdout.strip() != expected:
        raise AssertionError(
            "The Swift viewer did not accept the local Python export fixture.\n"
            f"exit={result.returncode}\nstdout={result.stdout}\nstderr={result.stderr}"
        )
    print("Python exporter to Swift bounded reader/model integration passed.")


if __name__ == "__main__":
    main()
