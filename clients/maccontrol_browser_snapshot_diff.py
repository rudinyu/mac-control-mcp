"""Strict local diffing for complete MacControl browser control snapshots.

The helper has no browser or transport dependency. It compares a bounded
allowlist of control metadata and never returns refs or page metadata.
"""

from __future__ import annotations

import re
from collections import Counter
from collections.abc import Mapping
from typing import Any


class BrowserSnapshotDiffError(ValueError):
    """A snapshot is incomplete, malformed, or incompatible with its peer."""


_BROWSERS = frozenset({"chrome", "firefox", "safari"})
_SNAPSHOT_FIELDS = frozenset({
    "browser", "source", "connected", "busy", "owner_active", "user_action_required",
    "tab_id", "url", "title", "items", "truncated", "message",
})
_ITEM_FIELDS = frozenset({"role", "text", "tag", "type", "disabled", "checked", "file_selected", "ref"})
_SAFE_ITEM_FIELDS = ("role", "text", "tag", "type", "disabled", "checked", "file_selected")
_MAX_ITEMS = 100
_MAX_ROLE_OR_TEXT_CHARS = 240
_MAX_URL_CHARS = 4_096
_MAX_TITLE_CHARS = 1_024
_MAX_MESSAGE_CHARS = 2_048
_REF_PATTERN = re.compile(r"mc-[A-Za-z0-9_-]{8,80}")
_TAG_PATTERN = re.compile(r"[a-z][a-z0-9-]{0,63}")
_TYPE_PATTERN = re.compile(r"[a-z][a-z0-9_-]{0,63}")


def diff_browser_snapshots(
    before: Mapping[str, Any],
    after: Mapping[str, Any],
) -> dict[str, list[dict[str, Any]]]:
    """Return only added and removed controls from two compatible snapshots.

    Both values must be complete mac_browser_snapshot structuredContent
    objects from the same connected browser tab and the same URL value as
    returned by MacControl. MacControl redacts query strings and fragments,
    so this compares only the available redacted URL, not the full URL. Ref
    values are validated as snapshot data but excluded from comparison and
    output.
    """

    before_snapshot = _validated_snapshot(before)
    after_snapshot = _validated_snapshot(after)
    for field in ("browser", "tab_id", "url"):
        if before_snapshot[field] != after_snapshot[field]:
            raise BrowserSnapshotDiffError("snapshots are not from the same browser tab and URL")

    before_items = before_snapshot["items"]
    after_items = after_snapshot["items"]
    before_keys = [_semantic_key(item) for item in before_items]
    after_keys = [_semantic_key(item) for item in after_items]
    before_counts = Counter(before_keys)
    after_counts = Counter(after_keys)
    added = _items_with_excess(after_items, after_keys, after_counts, before_counts)
    removed = _items_with_excess(before_items, before_keys, before_counts, after_counts)
    return {"added": added, "removed": removed}


def _validated_snapshot(value: Mapping[str, Any]) -> dict[str, Any]:
    if not isinstance(value, Mapping) or set(value) != _SNAPSHOT_FIELDS:
        raise BrowserSnapshotDiffError("snapshot shape is invalid")
    browser = value["browser"]
    if type(browser) is not str or browser not in _BROWSERS:
        raise BrowserSnapshotDiffError("snapshot browser is invalid")
    source = value["source"]
    if type(source) is not str or source != f"{browser}-web-extension":
        raise BrowserSnapshotDiffError("snapshot source is invalid")
    if (type(value["connected"]) is not bool or value["connected"] is not True or
            type(value["busy"]) is not bool or value["busy"] is not False or
            type(value["owner_active"]) is not bool or value["owner_active"] is not False or
            type(value["user_action_required"]) is not bool or value["user_action_required"] is not False):
        raise BrowserSnapshotDiffError("snapshot is unavailable")
    tab_id = value["tab_id"]
    if type(tab_id) is not int or tab_id < 0:
        raise BrowserSnapshotDiffError("snapshot tab identity is invalid")
    url = value["url"]
    if type(url) is not str or not url or len(url) > _MAX_URL_CHARS:
        raise BrowserSnapshotDiffError("snapshot URL identity is invalid")
    if type(value["title"]) is not str or len(value["title"]) > _MAX_TITLE_CHARS:
        raise BrowserSnapshotDiffError("snapshot title is invalid")
    if type(value["message"]) is not str or len(value["message"]) > _MAX_MESSAGE_CHARS:
        raise BrowserSnapshotDiffError("snapshot message is invalid")
    if type(value["truncated"]) is not bool or value["truncated"] is not False:
        raise BrowserSnapshotDiffError("snapshot control list is incomplete")
    items = value["items"]
    if type(items) is not list or len(items) > _MAX_ITEMS:
        raise BrowserSnapshotDiffError("snapshot control list is invalid")
    validated_items = [_validated_item(item) for item in items]
    return {"browser": browser, "tab_id": tab_id, "url": url, "items": validated_items}


def _validated_item(value: Any) -> dict[str, Any]:
    if not isinstance(value, Mapping) or not {"role", "text", "tag", "ref"} <= set(value):
        raise BrowserSnapshotDiffError("snapshot control item is invalid")
    if set(value) - _ITEM_FIELDS:
        raise BrowserSnapshotDiffError("snapshot control item has unsupported fields")
    role = value["role"]
    text = value["text"]
    tag = value["tag"]
    ref = value["ref"]
    if (type(role) is not str or not role or len(role) > _MAX_ROLE_OR_TEXT_CHARS or
            type(text) is not str or len(text) > _MAX_ROLE_OR_TEXT_CHARS or
            type(tag) is not str or _TAG_PATTERN.fullmatch(tag) is None or
            type(ref) is not str or _REF_PATTERN.fullmatch(ref) is None):
        raise BrowserSnapshotDiffError("snapshot control item fields are invalid")
    if "type" in value and (
        type(value["type"]) is not str or _TYPE_PATTERN.fullmatch(value["type"]) is None or tag != "input"
    ):
        raise BrowserSnapshotDiffError("snapshot control type is invalid")
    if "disabled" in value and (
        type(value["disabled"]) is not bool or tag not in {"input", "button"}
    ):
        raise BrowserSnapshotDiffError("snapshot disabled state is invalid")
    if "checked" in value and (
        type(value["checked"]) is not bool or tag != "input" or value.get("type") not in {"checkbox", "radio"}
    ):
        raise BrowserSnapshotDiffError("snapshot checked state is invalid")
    if "file_selected" in value and (
        type(value["file_selected"]) is not bool or tag != "input" or value.get("type") != "file"
    ):
        raise BrowserSnapshotDiffError("snapshot file selection state is invalid")
    return {field: value[field] for field in (*_SAFE_ITEM_FIELDS, "ref") if field in value}


def _semantic_key(item: Mapping[str, Any]) -> tuple[Any, ...]:
    return tuple(item.get(field) for field in _SAFE_ITEM_FIELDS)


def _items_with_excess(
    items: list[dict[str, Any]],
    keys: list[tuple[Any, ...]],
    own_counts: Counter[tuple[Any, ...]],
    peer_counts: Counter[tuple[Any, ...]],
) -> list[dict[str, Any]]:
    remaining = {key: max(0, count - peer_counts[key]) for key, count in own_counts.items()}
    result: list[dict[str, Any]] = []
    for item, key in zip(items, keys):
        if remaining.get(key, 0) <= 0:
            continue
        result.append({field: item[field] for field in _SAFE_ITEM_FIELDS if field in item})
        remaining[key] -= 1
    return result


__all__ = ["BrowserSnapshotDiffError", "diff_browser_snapshots"]
