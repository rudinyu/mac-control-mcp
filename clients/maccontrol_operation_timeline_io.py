"""Explicit local file export for privacy-safe operation timelines.

The core OperationTimeline remains in-memory only. These helpers write only when a
caller supplies a destination and use its sanitized, size-bounded JSON or HTML output.
"""

from __future__ import annotations

import errno
import os
import secrets
import stat
from pathlib import Path

from clients.maccontrol_operation_timeline import MAX_HTML_BYTES, MAX_JSON_BYTES, OperationTimeline


class OperationTimelineExportError(RuntimeError):
    """An export failed and cleanup or publication needs caller attention."""


class OperationTimelineImportError(RuntimeError):
    """A timeline file could not be safely opened or read."""


def export_operation_timeline_json(
    timeline: OperationTimeline,
    target: str | os.PathLike[str],
) -> Path:
    """Write sanitized timeline JSON to a new local file with mode 0600.

    The destination is required and is never overwritten. A private sibling
    partial file is written first; the completed file is published with an
    exclusive hard link, so readers never observe a partially written target.
    """

    if type(timeline) is not OperationTimeline:
        raise TypeError("timeline must be an OperationTimeline")
    absolute_target, target_name = _resolve_target(target)
    encoded = timeline.to_json().encode("utf-8")
    if len(encoded) > MAX_JSON_BYTES:
        raise ValueError("operation timeline export exceeds the JSON byte limit")

    return _publish_payload(encoded, absolute_target, target_name, "JSON")


def import_operation_timeline_json(
    source: str | os.PathLike[str],
) -> OperationTimeline:
    """Read and validate one local JSON file for offline timeline review.

    The caller must provide the source path. Symlinks and non-regular files are
    rejected, and at most ``MAX_JSON_BYTES + 1`` bytes are read. Import only
    constructs the in-memory timeline; it does not create a transport, dispatch
    actions, or write or delete any file.
    """

    absolute_source = _resolve_source(source)
    nofollow = getattr(os, "O_NOFOLLOW", None)
    if nofollow is None:
        raise OperationTimelineImportError("this platform cannot safely reject timeline-file symlinks")

    flags = os.O_RDONLY | nofollow | os.O_NONBLOCK | getattr(os, "O_CLOEXEC", 0)
    try:
        descriptor = os.open(absolute_source, flags)
    except OSError as error:
        if error.errno == errno.ELOOP:
            raise OperationTimelineImportError("timeline import refuses a symlink") from None
        raise OperationTimelineImportError("could not safely open the timeline JSON file") from None

    try:
        try:
            metadata = os.fstat(descriptor)
        except OSError:
            raise OperationTimelineImportError("could not inspect the timeline JSON file") from None
        if not stat.S_ISREG(metadata.st_mode):
            raise OperationTimelineImportError("timeline import requires a regular file")
        if metadata.st_size > MAX_JSON_BYTES:
            raise ValueError("operation timeline JSON exceeds the byte limit")

        payload = _read_bounded(descriptor)
        if len(payload) > MAX_JSON_BYTES:
            raise ValueError("operation timeline JSON exceeds the byte limit")
        try:
            return OperationTimeline.from_json(payload)
        except (TypeError, ValueError):
            # Do not expose source text or parser details through file-import errors.
            raise ValueError("operation timeline JSON file is invalid") from None
    finally:
        os.close(descriptor)


def export_operation_timeline_html(
    timeline: OperationTimeline,
    target: str | os.PathLike[str],
) -> Path:
    """Write allowlisted, escaped static HTML to a new local file.

    The caller must explicitly provide the destination. This does not open a
    browser or save automatically.
    """

    if type(timeline) is not OperationTimeline:
        raise TypeError("timeline must be an OperationTimeline")
    absolute_target, target_name = _resolve_target(target)
    encoded = timeline.to_html().encode("utf-8")
    if len(encoded) > MAX_HTML_BYTES:
        raise ValueError("operation timeline export exceeds the HTML byte limit")

    return _publish_payload(encoded, absolute_target, target_name, "HTML")


def _resolve_target(target: str | os.PathLike[str]) -> tuple[Path, str]:
    try:
        raw_target = os.fspath(target)
    except TypeError as error:
        raise TypeError("target must be a filesystem path") from error
    if type(raw_target) is not str:
        raise TypeError("target must be a text filesystem path")
    if not raw_target or "\x00" in raw_target:
        raise ValueError("target must be a non-empty filesystem path")

    absolute_target = Path(os.path.abspath(raw_target))
    target_name = absolute_target.name
    if not target_name or target_name in {".", ".."}:
        raise ValueError("target must name a file")
    return absolute_target, target_name


def _resolve_source(source: str | os.PathLike[str]) -> Path:
    try:
        raw_source = os.fspath(source)
    except TypeError as error:
        raise TypeError("source must be a filesystem path") from error
    if type(raw_source) is not str:
        raise TypeError("source must be a text filesystem path")
    if not raw_source or "\x00" in raw_source:
        raise ValueError("source must be a non-empty filesystem path")

    absolute_source = Path(os.path.abspath(raw_source))
    if not absolute_source.name or absolute_source.name in {".", ".."}:
        raise ValueError("source must name a file")
    return absolute_source


def _read_bounded(descriptor: int) -> bytes:
    chunks: list[bytes] = []
    total = 0
    while total <= MAX_JSON_BYTES:
        try:
            chunk = os.read(descriptor, min(16_384, MAX_JSON_BYTES + 1 - total))
        except OSError:
            raise OperationTimelineImportError("could not read the timeline JSON file") from None
        if not chunk:
            break
        chunks.append(chunk)
        total += len(chunk)
    return b"".join(chunks)


def _publish_payload(
    encoded: bytes,
    absolute_target: Path,
    target_name: str,
    format_name: str,
) -> Path:
    byte_limit = MAX_JSON_BYTES if format_name == "JSON" else MAX_HTML_BYTES
    if len(encoded) > byte_limit:
        raise ValueError(f"operation timeline export exceeds the {format_name} byte limit")

    directory_flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_CLOEXEC", 0)
    try:
        directory_fd = os.open(absolute_target.parent, directory_flags)
    except OSError as error:
        raise OperationTimelineExportError("could not open the operation timeline export directory") from error

    partial_fd = -1
    partial_name: str | None = None
    partial_identity: tuple[int, int] | None = None
    published = False
    try:
        try:
            os.stat(target_name, dir_fd=directory_fd, follow_symlinks=False)
        except FileNotFoundError:
            pass
        else:
            raise FileExistsError("refusing to overwrite an existing operation timeline export target")

        open_flags = (
            os.O_WRONLY
            | os.O_CREAT
            | os.O_EXCL
            | getattr(os, "O_NOFOLLOW", 0)
            | getattr(os, "O_CLOEXEC", 0)
        )
        for _ in range(8):
            candidate = f".maccontrol-operation-timeline-{secrets.token_hex(16)}.partial"
            try:
                partial_fd = os.open(candidate, open_flags, 0o600, dir_fd=directory_fd)
            except FileExistsError:
                continue
            partial_name = candidate
            break
        if partial_fd < 0 or partial_name is None:
            raise OperationTimelineExportError("could not allocate a unique partial export file")

        opened = os.fstat(partial_fd)
        partial_identity = (opened.st_dev, opened.st_ino)
        if not stat.S_ISREG(opened.st_mode):
            raise OperationTimelineExportError("partial export file is not a regular file")
        os.fchmod(partial_fd, 0o600)
        _write_all(partial_fd, encoded)
        os.fsync(partial_fd)
        os.close(partial_fd)
        partial_fd = -1
        _verify_partial_for_publish(directory_fd, partial_name, partial_identity, absolute_target)

        try:
            os.link(
                partial_name,
                target_name,
                src_dir_fd=directory_fd,
                dst_dir_fd=directory_fd,
                follow_symlinks=False,
            )
        except FileExistsError as error:
            _cleanup_partial_or_raise(directory_fd, partial_name, partial_identity, absolute_target)
            raise FileExistsError(
                "refusing to overwrite an existing operation timeline export target"
            ) from error
        except OSError as error:
            _cleanup_partial_or_raise(directory_fd, partial_name, partial_identity, absolute_target)
            raise OperationTimelineExportError(
                f"could not publish the operation timeline {format_name} without replacing an existing target"
            ) from error
        published = True
        _verify_published_target(
            directory_fd, target_name, partial_identity, partial_name, absolute_target
        )

        try:
            os.unlink(partial_name, dir_fd=directory_fd)
        except OSError as error:
            raise OperationTimelineExportError(
                f"timeline {format_name} was created at {absolute_target}, but its complete temporary link "
                f"could not be removed at {absolute_target.parent / partial_name}"
            ) from error
        return absolute_target
    except BaseException:
        if partial_fd >= 0:
            try:
                os.close(partial_fd)
            except OSError:
                pass
            partial_fd = -1
        if not published and partial_name is not None:
            _cleanup_partial_or_raise(directory_fd, partial_name, partial_identity, absolute_target)
        raise
    finally:
        try:
            os.close(directory_fd)
        except OSError:
            pass


def _write_all(descriptor: int, payload: bytes) -> None:
    remaining = memoryview(payload)
    while remaining:
        written = os.write(descriptor, remaining)
        if written <= 0:
            raise OSError(errno.EIO, "operation timeline export write made no progress")
        remaining = remaining[written:]


def _cleanup_partial_or_raise(
    directory_fd: int,
    partial_name: str,
    expected_identity: tuple[int, int] | None,
    target: Path,
) -> None:
    partial_path = target.parent / partial_name
    try:
        current = os.stat(partial_name, dir_fd=directory_fd, follow_symlinks=False)
    except FileNotFoundError:
        return
    except OSError as error:
        raise OperationTimelineExportError(
            f"could not verify cleanup of incomplete timeline export at {partial_path}"
        ) from error

    if (
        expected_identity is None
        or not stat.S_ISREG(current.st_mode)
        or (current.st_dev, current.st_ino) != expected_identity
    ):
        raise OperationTimelineExportError(
            f"refusing unsafe cleanup; inspect the incomplete timeline export at {partial_path}"
        )
    try:
        os.unlink(partial_name, dir_fd=directory_fd)
    except OSError as error:
        raise OperationTimelineExportError(
            f"could not safely remove the incomplete timeline export at {partial_path}"
        ) from error


def _verify_partial_for_publish(
    directory_fd: int,
    partial_name: str,
    expected_identity: tuple[int, int] | None,
    target: Path,
) -> None:
    partial_path = target.parent / partial_name
    try:
        current = os.stat(partial_name, dir_fd=directory_fd, follow_symlinks=False)
    except OSError as error:
        raise OperationTimelineExportError(
            f"could not verify the completed partial export at {partial_path} before publishing"
        ) from error
    if (
        expected_identity is None
        or not stat.S_ISREG(current.st_mode)
        or (current.st_dev, current.st_ino) != expected_identity
        or stat.S_IMODE(current.st_mode) != 0o600
    ):
        raise OperationTimelineExportError(
            f"refusing to publish a changed partial export at {partial_path}"
        )


def _verify_published_target(
    directory_fd: int,
    target_name: str,
    expected_identity: tuple[int, int] | None,
    partial_name: str,
    target: Path,
) -> None:
    partial_path = target.parent / partial_name
    try:
        current = os.stat(target_name, dir_fd=directory_fd, follow_symlinks=False)
    except OSError as error:
        raise OperationTimelineExportError(
            f"refusing to report export success; could not verify target {target} after publication "
            f"(partial path: {partial_path})"
        ) from error
    if (
        expected_identity is None
        or not stat.S_ISREG(current.st_mode)
        or (current.st_dev, current.st_ino) != expected_identity
        or stat.S_IMODE(current.st_mode) != 0o600
    ):
        raise OperationTimelineExportError(
            f"refusing to report export success; target {target} does not match the completed regular "
            f"0600 file (inspect target and partial path {partial_path})"
        )
