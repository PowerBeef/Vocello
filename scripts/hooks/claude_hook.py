#!/usr/bin/env python3
"""Claude Code hook adapter: one entry point for every event in `.claude/settings.json`.

It hands the call to the repository guards and `agent_policy`, then answers in Claude Code's hook
format. Hooks run the host's bare `python3`, often the macOS system Python 3.9: keep this file
importable there. Never execute, echo or persist tool input.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys

HOOKS = Path(__file__).resolve().parent
ROOT = Path(os.environ.get("VOCELLO_PROJECT_ROOT") or HOOKS.parents[1]).resolve()
sys.path[:0] = [str(HOOKS), str(HOOKS.parent)]
import active_workers  # noqa: E402
import agent_guard  # noqa: E402
import agent_hook_input as adapter  # noqa: E402
import agent_policy as policy  # noqa: E402

AGENT_RULES = ("Vocello agent rules: commit only on your own worktree's branch (worktree-* or claude/*), never in "
               "the main checkout; never push; run no native builds, devices, models or measured lanes (the lead "
               "owns them); never edit config/roadmap.json or docs/development-progress.md.")
SIDE_SESSION = "This session works in a linked worktree, so it is a side session, not the lead. "
ERRORS = (OSError, ValueError, KeyError, TypeError, AttributeError, RuntimeError, subprocess.SubprocessError)


def context(event: str, message: str) -> dict:
    return {"hookSpecificOutput": {"hookEventName": event, "additionalContext": message}} if message else {}


def verdict(action: str, reason: str) -> dict:
    return {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": action,
                                   "permissionDecisionReason": reason}}


def is_worker(payload: dict) -> bool:
    """A subagent, or a session (such as a desktop side session) started in a linked worktree."""
    cwd = Path(payload.get("cwd") or ROOT)
    return bool(payload.get("agent_id")) or (cwd.is_absolute() and adapter.linked_worktree(cwd))


def run_guard(script: str, payload: dict) -> subprocess.CompletedProcess:
    cwd = payload["cwd"]
    return subprocess.run(["bash", str(HOOKS / script)], input=json.dumps(payload), text=True, capture_output=True,
                          cwd=cwd if Path(cwd).is_dir() else str(ROOT), timeout=12, check=False,
                          env=dict(os.environ, VOCELLO_PROJECT_ROOT=str(ROOT)))


def refusal(result: subprocess.CompletedProcess) -> str:
    return "" if not result.returncode else (result.stderr or result.stdout or "a repository guard refused this").strip()


def pre_command(payload: dict, command: str, worker: bool) -> dict:
    payload = {**payload, "tool_name": "Bash", "tool_input": {"command": command}}
    cwd, advice = Path(payload["cwd"]), ""
    for script in ("policy_guard.sh", "commit_lint.sh"):
        result = run_guard(script, payload)
        reason = refusal(result)
        if reason:
            return verdict("deny", reason)
        if result.stdout.strip():
            advice = json.loads(result.stdout).get("hookSpecificOutput", {}).get("additionalContext", "")
    if worker:
        reason = (agent_guard.git_violation(command, cwd) or agent_guard.command_violation(command, 0, str(cwd))
                  or agent_guard.roadmap_write_violation(command))
        if reason:
            return verdict("deny", f"{reason} ({agent_guard.RULE}). Report back to the lead.")
    action, reason = policy.command_policy_decision(command, 0, str(cwd))
    if action != "allow":
        return verdict(action, "\n".join(filter(None, (reason, advice))))
    return context("PreToolUse", advice)


def pre_edit(payload: dict) -> dict:
    reason = refusal(run_guard("generated_file_guard.sh", payload))
    if not reason and is_worker(payload):
        reason = agent_guard.edit_violation(payload, ROOT)
    return verdict("deny", reason) if reason else {}


def pre_tool(payload: dict) -> dict:
    tool, arguments = payload["tool_name"], payload["tool_input"]
    if not isinstance(arguments, dict) or not Path(payload["cwd"]).is_absolute():
        raise ValueError("unreadable tool input")
    if tool in adapter.EDIT_PATH_KEYS:
        return pre_edit(payload)
    if tool == "Monitor" and "command" not in arguments:
        return {}                              # it watches a socket and runs no shell
    if tool in ("Bash", "Monitor", "mcp__terminal__run_in_terminal"):
        command = arguments["command"]
        worker = is_worker(payload)            # judged before the call names another directory
        if not isinstance(command, str):
            raise ValueError("unreadable command")
        # A new terminal tab names its own directory; the guards must judge the command there.
        directory = arguments.get("cwd") if tool == "mcp__terminal__run_in_terminal" else None
        if isinstance(directory, str) and Path(directory).is_absolute():
            payload = {**payload, "cwd": directory}
        return pre_command(payload, command, worker or is_worker(payload))
    if tool.startswith("mcp__"):
        action, reason = policy.connector_policy(tool, arguments, is_worker(payload))
        return verdict(action, reason) if action != "allow" else {}
    return {}


def lifecycle(payload: dict) -> str:
    """Record the session or worker; returns a notice when ownership can no longer be proved."""
    try:
        active_workers.lifecycle(payload)
        return ""
    except ERRORS:
        if payload["hook_event_name"] in ("SessionStart", "SubagentStart"):
            try:
                active_workers.invalidate(payload)
            except ERRORS:
                pass  # The notice and the missing receipt already require lead-only lanes.
        return "Worker tracking is unavailable. Confirm that no other agent is active before a measured lane."


def session_start(payload: dict) -> dict:
    notice = lifecycle(payload)
    banner = subprocess.run(["bash", str(HOOKS / "session_start.sh")], capture_output=True, text=True, cwd=str(ROOT),
                            timeout=12, check=False).stdout.strip()
    role = SIDE_SESSION + AGENT_RULES if is_worker(payload) else ""
    return context("SessionStart", "\n\n".join(filter(None, (role, notice, banner))))


def handle(payload: dict) -> dict:
    event = payload["hook_event_name"]
    if event == "PreToolUse":
        return pre_tool(payload)
    if event == "PostToolUse":
        path = str(payload["tool_input"].get("file_path", ""))
        relevant = path.endswith((".swift", "config/roadmap.json", "config/roadmap-archive.json"))
        return context(event, "\n".join(policy.drift_notices(ROOT))) if relevant and not is_worker(payload) else {}
    if event == "Stop":
        if payload.get("stop_hook_active") or is_worker(payload) or not policy.staged_whitespace(ROOT):
            return {}
        return {"decision": "block", "reason": "Staged changes contain whitespace errors or conflict markers "
                                               "(`git diff --cached --check`). Fix or unstage them before finishing."}
    if event == "SessionStart":
        return session_start(payload)
    if event in ("SubagentStart", "SubagentStop", "SessionEnd"):
        notice = lifecycle(payload)
        if event == "SubagentStart":
            return context(event, " ".join(filter(None, (AGENT_RULES, notice))))
    return {}


def main() -> int:
    payload: dict = {}
    try:
        payload = json.load(sys.stdin)
        answer = handle(payload)
    except ERRORS as error:
        # Ask rather than refuse: a defect here must not lock the lead out of repairing it.
        if not isinstance(payload, dict) or payload.get("hook_event_name") in (None, "PreToolUse"):
            answer = verdict("ask", f"The repository hook could not inspect this call ({type(error).__name__}).")
        else:
            answer = {"systemMessage": f"The repository hook failed ({type(error).__name__}); see scripts/dev.sh doctor."}
    print(json.dumps(answer))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
