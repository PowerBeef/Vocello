"""Shared v2 response checks. Also embedded verbatim in the standalone workflow."""

import hashlib
from pathlib import Path
from typing import Any

AXES = ("blind", "diction", "delivery", "clone", "pairwise")
VERDICTS_SCHEMA = "vocello.qc.multimodal.verdicts/2"


class MultimodalError(ValueError):
    """Invalid multimodal evidence."""


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def media_hashes(root: Path, directory: Path, packet: dict[str, Any]) -> dict[str, str]:
    paths = set()
    for group in ("blindTasks", "auditTasks", "pairwiseTasks"):
        for task in packet[group]:
            paths.add(task["audioPath"])
            for role in ("clonePairAudioPath", "longformConsistencyAudioPath"):
                if task.get(role):
                    paths.add(task[role])
            paths.update(z["audioPath"] for z in task.get("localZooms", []))
    result = {}
    for name in sorted(paths):
        path = root / name
        if (path.parent != directory / "audio" or path.resolve().parent != directory.resolve() / "audio"
                or path.suffix != ".wav" or path.is_symlink()):
            raise MultimodalError("audio outside staged packet")
        result[name] = digest(path)
    return result


def validate_fields(value: Any, schema: dict[str, Any]) -> None:
    kind = schema["type"]
    expected = {"object": dict, "array": list, "integer": int, "string": str, "boolean": bool}
    if type(value) is not expected[kind] or ("enum" in schema and value not in schema["enum"]):
        raise MultimodalError("invalid verdict type or enum")
    if kind == "object":
        if not set(schema["required"]) <= set(value) <= set(schema["properties"]):
            raise MultimodalError("missing or unexpected verdict field")
        for key, item in value.items():
            validate_fields(item, schema["properties"][key])
    elif kind == "array":
        for item in value:
            validate_fields(item, schema["items"])
    elif kind == "integer" and not schema["minimum"] <= value <= schema["maximum"]:
        raise MultimodalError("rating outside rubric bounds")


def response_header(packet: dict[str, Any], packet_sha: str) -> dict[str, Any]:
    return {
        "schema": VERDICTS_SCHEMA, "session": packet["session"], "kind": packet["kind"],
        "model": packet["targetModel"], "identity": "inherited-unverified",
        "rubricSHA256": packet["rubricSHA256"], "packetSHA256": packet_sha,
    }


def validate_responses(packet: dict[str, Any], packet_sha: str, rubric: dict[str, Any],
                       state: dict[str, Any], *, partial: bool = False) -> dict[str, set[str]]:
    header = response_header(packet, packet_sha)
    if (not isinstance(state, dict) or set(state) != set(header).union(AXES)
            or any(state.get(k) != v for k, v in header.items())):
        raise MultimodalError("verdict provenance does not match session")
    planned: dict[str, dict[str, str]] = {axis: {} for axis in AXES}
    ids: set[str] = set()
    for group, prefix in (("blindTasks", "blind"), ("auditTasks", "audit"), ("pairwiseTasks", "pair")):
        for task in packet[group]:
            token = task["orderToken" if prefix == "pair" else "opaqueToken"]
            task_id = task["taskId"]
            if not isinstance(token, str) or not token or task_id != f"{prefix}-{token}" or task_id in ids:
                raise MultimodalError("invalid or duplicate planned task")
            ids.add(task_id)
            axes = task["axes"] if prefix == "audit" else ["blind" if prefix == "blind" else "pairwise"]
            if not isinstance(axes, list) or not axes or (prefix == "audit" and not set(axes) <= set(AXES[1:4])):
                raise MultimodalError("invalid task axes")
            for axis in axes:
                if token in planned[axis]:
                    raise MultimodalError("duplicate axis")
                planned[axis][token] = task_id
    if not ids:
        raise MultimodalError("empty review packet")
    for axis, tasks in planned.items():
        seen: set[str] = set()
        if not isinstance(state[axis], list):
            raise MultimodalError("expected verdict array")
        for row in state[axis]:
            validate_fields(row, rubric["schemas"][axis])
            token = row["orderToken" if axis == "pairwise" else "opaqueToken"]
            if token in seen or tasks.get(token) != row["taskId"]:
                raise MultimodalError("duplicate or unplanned verdict")
            seen.add(token)
        if not partial and seen != set(tasks):
            raise MultimodalError(f"incomplete {axis} verdicts")
    return {axis: set(tasks) for axis, tasks in planned.items()}
