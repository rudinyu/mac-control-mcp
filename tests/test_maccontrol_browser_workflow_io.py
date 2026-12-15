"""Offline tests for explicit local BrowserWorkflow JSON persistence."""

from __future__ import annotations

import json
import stat
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from clients.maccontrol_browser_workflow import (
    BrowserWorkflow,
    BrowserWorkflowRunner,
    WorkflowDefinitionError,
    WorkflowStep,
)
from clients.maccontrol_browser_workflow_io import (
    BrowserWorkflowFileError,
    MAX_BROWSER_WORKFLOW_JSON_BYTES,
    export_browser_workflow_json,
    import_browser_workflow_json,
)


def _sensitive_workflow(tab_id: int = 17) -> BrowserWorkflow:
    return BrowserWorkflow(
        name="saved_form",
        browser="chrome",
        tab_id=tab_id,
        steps=(
            WorkflowStep.locate("find_form", role="textbox", label="PRIVATE_LOCATOR_LABEL"),
            WorkflowStep.act(
                "fill_form", role="textbox", label="PRIVATE_ACTION_LABEL",
                action="fill_text", text="PRIVATE_ACTION_TEXT",
            ),
            WorkflowStep.wait_for_text("wait_saved", expected_text="PRIVATE_EXPECTED_TEXT"),
            WorkflowStep.navigate_to("go_to_page", "https://private.example.test/path?token=secret"),
        ),
    )


class BrowserWorkflowIOTests(unittest.TestCase):
    def test_export_requires_explicit_target_and_default_refuses_sensitive_text_without_file(self):
        workflow = _sensitive_workflow()
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "workflow.json"
            with self.assertRaises(TypeError):
                export_browser_workflow_json(workflow)  # type: ignore[call-arg]
            with self.assertRaises(WorkflowDefinitionError):
                export_browser_workflow_json(workflow, target)
            with self.assertRaises(WorkflowDefinitionError):
                export_browser_workflow_json(workflow, target, include_sensitive_text=1)  # type: ignore[arg-type]
            self.assertFalse(target.exists())
            self.assertEqual(list(Path(directory).iterdir()), [])

    def test_opt_in_export_is_private_atomic_regular_file_and_round_trips_with_new_tab(self):
        workflow = _sensitive_workflow(tab_id=17)
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "workflow.json"
            written = export_browser_workflow_json(
                workflow, target, include_sensitive_text=True
            )

            self.assertEqual(written, target.absolute())
            metadata = target.lstat()
            self.assertTrue(stat.S_ISREG(metadata.st_mode))
            self.assertEqual(stat.S_IMODE(metadata.st_mode), 0o600)
            self.assertEqual(list(Path(directory).glob("*.partial")), [])

            payload = json.loads(target.read_text(encoding="utf-8"))
            self.assertNotIn("tab_id", payload)
            with patch.object(
                BrowserWorkflowRunner,
                "__init__",
                side_effect=AssertionError("workflow import must not create a runner"),
            ):
                restored = import_browser_workflow_json(target, tab_id=42)
            self.assertEqual(restored.name, workflow.name)
            self.assertEqual(restored.browser, workflow.browser)
            self.assertEqual(restored.steps, workflow.steps)
            self.assertEqual(restored.tab_id, 42)

    def test_default_export_allows_a_workflow_without_sensitive_text(self):
        workflow = BrowserWorkflow(
            "observe_change", "firefox", 9,
            (WorkflowStep.wait_for_snapshot_change("wait_change"),),
        )
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "observation.json"
            export_browser_workflow_json(workflow, target)
            restored = import_browser_workflow_json(target, tab_id=10)
            self.assertEqual(restored.name, workflow.name)
            self.assertEqual(restored.steps, workflow.steps)
            self.assertEqual(restored.tab_id, 10)

    def test_export_never_overwrites_existing_file_or_symlink(self):
        workflow = _sensitive_workflow()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            existing = root / "existing.json"
            existing.write_text("keep existing bytes", encoding="utf-8")
            with self.assertRaises(FileExistsError):
                export_browser_workflow_json(
                    workflow, existing, include_sensitive_text=True
                )
            self.assertEqual(existing.read_text(encoding="utf-8"), "keep existing bytes")

            referent = root / "referent.json"
            referent.write_text("keep symlink referent", encoding="utf-8")
            symlink = root / "symlink.json"
            symlink.symlink_to(referent)
            with self.assertRaises(FileExistsError):
                export_browser_workflow_json(
                    workflow, symlink, include_sensitive_text=True
                )
            self.assertTrue(symlink.is_symlink())
            self.assertEqual(referent.read_text(encoding="utf-8"), "keep symlink referent")
            self.assertEqual(list(root.glob("*.partial")), [])

    def test_import_rejects_symlink_non_regular_oversized_and_malformed_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            valid_json = _sensitive_workflow().to_json(include_sensitive_text=True)
            referent = root / "referent.json"
            referent.write_text(valid_json, encoding="utf-8")
            symlink = root / "workflow-link.json"
            symlink.symlink_to(referent)
            with self.assertRaises(BrowserWorkflowFileError):
                import_browser_workflow_json(symlink, tab_id=1)

            with self.assertRaises(BrowserWorkflowFileError):
                import_browser_workflow_json(root, tab_id=1)

            oversized = root / "oversized.json"
            oversized.write_bytes(b"{" + b" " * MAX_BROWSER_WORKFLOW_JSON_BYTES)
            with self.assertRaises(ValueError):
                import_browser_workflow_json(oversized, tab_id=1)

            malformed = root / "malformed.json"
            malformed.write_text("{not-json", encoding="utf-8")
            with self.assertRaises(WorkflowDefinitionError):
                import_browser_workflow_json(malformed, tab_id=1)

            invalid_utf8 = root / "invalid-utf8.json"
            invalid_utf8.write_bytes(b"\xff\xfe")
            with self.assertRaises(WorkflowDefinitionError):
                import_browser_workflow_json(invalid_utf8, tab_id=1)

    def test_export_rejects_a_serialized_workflow_over_the_byte_limit_before_creating_files(self):
        steps = tuple(
            WorkflowStep.act(
                f"step_{index}", role="textbox", label="L" * 512,
                action="fill_text", text="T" * 2_000, timeout_ms=1_000,
            )
            for index in range(32)
        )
        workflow = BrowserWorkflow("large_workflow", "firefox", 5, steps)
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "too-large.json"
            with self.assertRaises(WorkflowDefinitionError):
                export_browser_workflow_json(workflow, target, include_sensitive_text=True)
            self.assertFalse(target.exists())
            self.assertEqual(list(Path(directory).iterdir()), [])


if __name__ == "__main__":
    unittest.main()
