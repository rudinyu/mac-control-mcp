"""Explicit, local JSON file persistence for caller-owned browser workflows.

Import validates a definition and binds it to a caller-supplied current tab. It
never creates a runner or transport and never executes the saved steps.
"""

from __future__ import annotations

import errno
import os
import secrets
import stat
from pathlib import Path

from clients.maccontrol_browser_workflow import BrowserWorkflow, WorkflowDefinitionError


MAX_BROWSER_WORKFLOW_JSON_BYTES = 65_536


class BrowserWorkflowFileError(RuntimeError):
    """A local workflow file could not be safely read or published."""


def export_browser_workflow_json(
    workflow: BrowserWorkflow,
    target: str | os.PathLike[str],
    *,
    include_sensitive_text: bool = False,
) -> Path:
    """Write a validated workflow to a new 0600 file at the caller's target.

    Sensitive locator, action, expected text, and URL fields remain subject to
    ``BrowserWorkflow.to_json``'s explicit opt-in. The destination is never
    overwritten, and the completed file is published atomically.
    """

    if not isinstance(workflow, BrowserWorkflow):
        raise TypeError("workflow must be a BrowserWorkflow")

    # Serialize before touching the filesystem so a privacy refusal creates no
    # partial file and does not inspect or modify the requested destination.
    encoded = workflow.to_json(include_sensitive_text=include_sensitive_text).encode("utf-8")
    if len(encoded) > MAX_BROWSER_WORKFLOW_JSON_BYTES:
        raise ValueError("browser workflow JSON exceeds the byte limit")

    absolute_target = _resolve_file_path(target, "target")
    return _publish_new_file(encoded, absolute_target)


def import_browser_workflow_json(
    source: str | os.PathLike[str],
    *,
    tab_id: int,
) -> BrowserWorkflow:
    """Read and validate a local definition, rebinding it to ``tab_id``.

    Only a regular, non-symlink file within the JSON byte limit is accepted.
    This function calls ``BrowserWorkflow.from_json`` and does not create a
    runner, transport, browser session, or execute the workflow.
    """

    absolute_source = _resolve_file_path(source, "source")
    nofollow = getattr(os, "O_NOFOLLOW", None)
    if nofollow is None:
        raise BrowserWorkflowFileError("this platform cannot safely reject workflow-file symlinks")

    flags = os.O_RDONLY | nofollow | getattr(os, "O_CLOEXEC", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        descriptor = os.open(absolute_source, flags)
    except OSError as error:
        if error.errno == errno.ELOOP:
            raise BrowserWorkflowFileError("workflow import refuses a symlink") from None
        raise BrowserWorkflowFileError("could not safely open the workflow JSON file") from error

    try:
        metadata = os.fstat(descriptor)
        if not stat.S_ISREG(metadata.st_mode):
            raise BrowserWorkflowFileError("workflow import requires a regular file")
        if metadata.st_size > MAX_BROWSER_WORKFLOW_JSON_BYTES:
            raise ValueError("browser workflow JSON exceeds the byte limit")

        payload = _read_bounded(descriptor)
        if len(payload) > MAX_BROWSER_WORKFLOW_JSON_BYTES:
            raise ValueError("browser workflow JSON exceeds the byte limit")
        try:
            raw = payload.decode("utf-8", errors="strict")
        except UnicodeDecodeError:
            raise WorkflowDefinitionError("workflow JSON must be valid UTF-8") from None
        return BrowserWorkflow.from_json(raw, tab_id=tab_id)
    finally:
        os.close(descriptor)


def _resolve_file_path(value: str | os.PathLike[str], argument: str) -> Path:
    try:
        raw_path = os.fspath(value)
    except TypeError as error:
        raise TypeError(f"{argument} must be a filesystem path") from error
    if type(raw_path) is not str:
        raise TypeError(f"{argument} must be a text filesystem path")
    if not raw_path or "\x00" in raw_path:
        raise ValueError(f"{argument} must be a non-empty filesystem path")

    path = Path(os.path.abspath(raw_path))
    if not path.name or path.name in {".", ".."}:
        raise ValueError(f"{argument} must name a file")
    return path


def _read_bounded(descriptor: int) -> bytes:
    chunks: list[bytes] = []
    total = 0
    while total <= MAX_BROWSER_WORKFLOW_JSON_BYTES:
        try:
            chunk = os.read(descriptor, min(16_384, MAX_BROWSER_WORKFLOW_JSON_BYTES + 1 - total))
        except OSError as error:
            raise BrowserWorkflowFileError("could not read the workflow JSON file") from error
        if not chunk:
            break
        chunks.append(chunk)
        total += len(chunk)
    return b"".join(chunks)


def _publish_new_file(encoded: bytes, target: Path) -> Path:
    directory_flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_CLOEXEC", 0)
    try:
        directory_fd = os.open(target.parent, directory_flags)
    except OSError as error:
        raise BrowserWorkflowFileError("could not open the workflow export directory") from error

    partial_fd = -1
    partial_name: str | None = None
    partial_identity: tuple[int, int] | None = None
    published = False
    try:
        try:
            os.stat(target.name, dir_fd=directory_fd, follow_symlinks=False)
        except FileNotFoundError:
            pass
        else:
            raise FileExistsError("refusing to overwrite an existing workflow export target")

        flags = (
            os.O_WRONLY
            | os.O_CREAT
            | os.O_EXCL
            | getattr(os, "O_NOFOLLOW", 0)
            | getattr(os, "O_CLOEXEC", 0)
        )
        for _ in range(8):
            candidate = f".maccontrol-browser-workflow-{secrets.token_hex(16)}.partial"
            try:
                partial_fd = os.open(candidate, flags, 0o600, dir_fd=directory_fd)
            except FileExistsError:
                continue
            partial_name = candidate
            break
        if partial_fd < 0 or partial_name is None:
            raise BrowserWorkflowFileError("could not allocate a unique workflow export file")

        opened = os.fstat(partial_fd)
        partial_identity = (opened.st_dev, opened.st_ino)
        if not stat.S_ISREG(opened.st_mode):
            raise BrowserWorkflowFileError("workflow export partial is not a regular file")
        os.fchmod(partial_fd, 0o600)
        _write_all(partial_fd, encoded)
        os.fsync(partial_fd)
        os.close(partial_fd)
        partial_fd = -1
        _verify_partial(directory_fd, partial_name, partial_identity)

        try:
            os.link(
                partial_name,
                target.name,
                src_dir_fd=directory_fd,
                dst_dir_fd=directory_fd,
                follow_symlinks=False,
            )
        except FileExistsError as error:
            _cleanup_partial(directory_fd, partial_name, partial_identity)
            raise FileExistsError("refusing to overwrite an existing workflow export target") from error
        except OSError as error:
            _cleanup_partial(directory_fd, partial_name, partial_identity)
            raise BrowserWorkflowFileError("could not atomically publish the workflow JSON file") from error

        _verify_published_target(directory_fd, target.name, partial_identity)
        published = True
        try:
            os.unlink(partial_name, dir_fd=directory_fd)
        except OSError as error:
            raise BrowserWorkflowFileError(
                "workflow JSON was published, but its temporary link could not be removed"
            ) from error
        return target
    except BaseException:
        if partial_fd >= 0:
            try:
                os.close(partial_fd)
            except OSError:
                pass
        if not published and partial_name is not None:
            _cleanup_partial(directory_fd, partial_name, partial_identity)
        raise
    finally:
        os.close(directory_fd)


def _write_all(descriptor: int, payload: bytes) -> None:
    remaining = memoryview(payload)
    while remaining:
        written = os.write(descriptor, remaining)
        if written <= 0:
            raise OSError(errno.EIO, "workflow export write made no progress")
        remaining = remaining[written:]


def _verify_partial(
    directory_fd: int,
    partial_name: str,
    expected_identity: tuple[int, int],
) -> None:
    try:
        current = os.stat(partial_name, dir_fd=directory_fd, follow_symlinks=False)
    except OSError as error:
        raise BrowserWorkflowFileError("could not verify the workflow export before publication") from error
    if (
        not stat.S_ISREG(current.st_mode)
        or (current.st_dev, current.st_ino) != expected_identity
        or stat.S_IMODE(current.st_mode) != 0o600
    ):
        raise BrowserWorkflowFileError("refusing to publish a changed workflow export partial")


def _verify_published_target(
    directory_fd: int,
    target_name: str,
    expected_identity: tuple[int, int],
) -> None:
    try:
        current = os.stat(target_name, dir_fd=directory_fd, follow_symlinks=False)
    except OSError as error:
        raise BrowserWorkflowFileError("could not verify the workflow export after publication") from error
    if (
        not stat.S_ISREG(current.st_mode)
        or (current.st_dev, current.st_ino) != expected_identity
        or stat.S_IMODE(current.st_mode) != 0o600
    ):
        raise BrowserWorkflowFileError("refusing to report a changed workflow export as successful")


def _cleanup_partial(
    directory_fd: int,
    partial_name: str,
    expected_identity: tuple[int, int] | None,
) -> None:
    try:
        current = os.stat(partial_name, dir_fd=directory_fd, follow_symlinks=False)
    except FileNotFoundError:
        return
    except OSError as error:
        raise BrowserWorkflowFileError("could not verify cleanup of the workflow export partial") from error
    if (
        expected_identity is None
        or not stat.S_ISREG(current.st_mode)
        or (current.st_dev, current.st_ino) != expected_identity
    ):
        raise BrowserWorkflowFileError("refusing unsafe cleanup of a changed workflow export partial")
    try:
        os.unlink(partial_name, dir_fd=directory_fd)
    except OSError as error:
        raise BrowserWorkflowFileError("could not safely remove the workflow export partial") from error


__all__ = [
    "BrowserWorkflowFileError",
    "MAX_BROWSER_WORKFLOW_JSON_BYTES",
    "export_browser_workflow_json",
    "import_browser_workflow_json",
]
