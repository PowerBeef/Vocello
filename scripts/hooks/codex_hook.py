"""Local Codex lifecycle adapter. Reuse Vocello policy without saving tool payloads."""
from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
import sys

import agy_hook_adapter as guards
import active_workers

ROOT = Path(__file__).resolve().parents[2]
LIFECYCLE = {"SessionStart", "SubagentStart", "SubagentStop", "SessionEnd"}


def context(event: str, message: str) -> dict:
    return {"hookSpecificOutput": {"hookEventName": event, "additionalContext": message}}


def deny(reason: str) -> dict:
    return {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                   "permissionDecisionReason": reason}}


def decision(result: dict) -> dict:
    action, reason = result["decision"], result.get("reason", "")
    if action == "deny":
        return deny(reason)
    if action in ("force_ask", "ask"):
        # Codex PreToolUse does not implement ask. Never emit an approval or
        # rewrite a command. Sandbox permissions and conversational authority apply.
        reason = "Check explicit authorization before proceeding. " + reason
        return {"systemMessage": reason, **context("PreToolUse", reason)}
    return context("PreToolUse", reason) if reason else {}


def patch_paths(command: str) -> list[str]:
    lines = command.strip().splitlines()
    if not lines or lines[0] != "*** Begin Patch" or lines[-1] != "*** End Patch":
        raise ValueError("unreadable patch")
    paths = []
    for line in lines[1:-1]:
        if not line.startswith("*** "):
            continue
        if line == "*** End of File":
            continue
        header = re.fullmatch(r"\*\*\* (?:Add File|Update File|Delete File|Move to): (.+)", line)
        if not header or not header[1].strip():
            raise ValueError("invalid patch header")
        paths.append(header[1].strip())
    if not paths:
        raise ValueError("empty patch")
    return paths


def pre_tool(payload: dict) -> dict:
    tool, args = payload["tool_name"], payload["tool_input"]
    cwd = Path(payload["cwd"])
    if not cwd.is_absolute() or not isinstance(args, dict):
        raise ValueError("invalid tool input")
    call = {"cwd": str(cwd), "toolCall": {"name": tool, "args": {}}}
    if tool in ("Bash", "apply_patch"):
        command = args.get("command")
        if not isinstance(command, str) or not command.strip():
            raise ValueError("missing command")
        if tool == "Bash":
            call["toolCall"]["args"] = {"CommandLine": command}
            return decision(guards.handle_pre_command(call, ROOT))
        for path in patch_paths(command):
            call["toolCall"]["args"] = {"Path": path}
            result = guards.handle_pre_edit(call, ROOT)
            if result["decision"] != "allow":
                return decision(result)
        return {}
    server, separator, name = tool.removeprefix("mcp__").rpartition("__")
    if not separator or not server or not name or not tool.startswith("mcp__"):
        raise ValueError("unknown tool")
    # Desktop also exposes app tools as mcp__codex_apps__<provider>_<action>.
    if server == "codex_apps":
        for provider in ("github", "hugging_face", "vercel"):
            if name.startswith(provider + "_"):
                server, name = provider, name[len(provider) + 1:]
                break
    server = server.removeprefix("codex_apps__")
    server = {"hugging_face": "huggingface", "cua_repl": "cua-driver"}.get(server, server)
    if server == "axiom" and name in {"axiom_xcprof_record", "axiom_xclog_launch"}:
        return deny("Use repository lanes to launch or record. Inspect retained evidence with Axiom.")
    call["toolCall"]["args"] = {"ServerName": server, "ToolName": name, "Arguments": args}
    return decision(guards.handle_pre_mcp(call, ROOT))


def handle(payload: dict) -> dict:
    event = payload["hook_event_name"]
    if event == "PreToolUse":
        return pre_tool(payload)
    if event == "PostToolUse" and payload.get("tool_name") == "apply_patch":
        result = guards.handle_post_invocation({"cwd": payload["cwd"]}, ROOT)
        return context(event, result["injectSteps"][0]["systemMessage"]["systemMessage"]) if result else {}
    if event == "Stop":
        if payload.get("stop_hook_active"):
            return {}
        result = guards.handle_stop({"cwd": payload["cwd"], "terminationReason": "NO_TOOL_CALL",
                                     "fullyIdle": True}, ROOT)
        return {"decision": "block", "reason": result["reason"]} if result else {}
    if event not in LIFECYCLE:
        return {}
    notice = ""
    try:
        active_workers.lifecycle(payload)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
        notice = "Worker tracking unavailable. Verify host and worker ownership before measured lanes."
        if event in ("SessionStart", "SubagentStart"):
            try:
                active_workers.invalidate(payload)
            except (OSError, ValueError):
                pass
    if event == "SessionStart":
        banner = guards.handle_session_start({"cwd": payload["cwd"]}, ROOT)
        return context(event, (notice + "\n" + banner["injectSteps"][0]["systemMessage"]["systemMessage"]).strip())
    if event == "SubagentStart":
        return context(event, "Shared checkout. Read only. No edits, builds, device, model or measured lanes. " + notice)
    return {"systemMessage": notice} if notice and event == "SubagentStop" else {}


if __name__ == "__main__":
    try:
        print(json.dumps(handle(json.load(sys.stdin))))
    except (OSError, ValueError, KeyError, TypeError, AttributeError, RuntimeError, subprocess.SubprocessError):
        print("Vocello hook could not inspect this event. Check the payload and repository guards.", file=sys.stderr)
        raise SystemExit(2)
