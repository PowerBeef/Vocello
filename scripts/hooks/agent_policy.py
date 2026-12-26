"""Client-neutral agent policy: which commands and connector tools ask, and which are refused.

`claude_hook.py` turns these decisions into Claude Code hook answers. A decision is
`("allow" | "ask" | "deny", reason)`. Hooks run the host's bare `python3`, often the macOS system
Python 3.9: keep this module importable there. Never execute or persist the input it judges.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agent_hook_input as adapter  # noqa: E402
import connector_write_guard  # noqa: E402
import git_commands  # noqa: E402

MOBILEBUILD_DENY_TOOLS = frozenset({
    "screenshot", "snapshot_ui", "clean", "tap", "swipe", "long_press", "touch",
    "type_text", "button", "gesture", "key_press", "key_sequence",
    "build_macos", "build_run_macos", "test_macos", "launch_mac_app", "stop_mac_app",
    "build_device", "test_device", "install_app_device", "launch_app_device", "stop_app_device",
    "attach_lldb", "detach_lldb", "manage-workflows",
})
SIM_TOOL_PATTERN = re.compile(
    r"(?:^|__)(?:.*_sims?(?:_[^_].*)?|.*_sim" + r"ulator.*|sim" + r"ulator_.*|simctl.*)(?:$|__)"
)
AXIOM_DENY_AGENTS = frozenset({
    "sim" + "ulator-tester",
    "test-runner",
    "test-debugger",
})
MEMORYDETECTIVE_DENY_TOOLS = frozenset({
    "bootandlaunchforleakinvestigation",
    "detectleaksinxctest",
    "detectleaksinxcuitest",
    "verifyfix",
    "recordtimeprofile",
    "capturememgraph",
    "capturescenariostate",
    "recordviainstrumentsapp",
    "cleanuptraces",
})
DECISION_RANK = {"allow": 0, "ask": 1, "deny": 2}
HF_ASK_SUBCOMMANDS = frozenset({"download"})
HF_WRITE_SUBCOMMANDS = frozenset({
    "upload", "repos", "cp", "sync", "buckets", "jobs", "sandbox",
    "endpoints", "webhooks", "discussions", "collections", "spaces",
    "extensions", "skills", "update",
})
HF_AUTH_ASK = frozenset({"login", "logout", "switch"})
HF_CACHE_ASK = frozenset({"prune", "rm"})
GH_RELEASE_DENY = frozenset({"create", "edit", "delete", "upload"})
GH_PR_ASK = frozenset({"create", "merge"})
HELP = frozenset({"--help", "-h"})
DEVICE_READS = frozenset({"help", "connection"})
GH_API_WRITE_METHODS = frozenset({"POST", "PATCH", "PUT", "DELETE"})
PYTHONS = re.compile(r"^python(3(\.\d+)?)?$")


def _norm_rel(word: str) -> str:
    cleaned = word.strip("'\"")
    if not cleaned:
        return ""
    norm = os.path.normpath(cleaned)
    if norm.startswith("./"):
        norm = norm[2:]
    return norm


def _matches_repo_script(word: str, target_rel: str) -> bool:
    norm = _norm_rel(word)
    return norm == target_rel or norm.endswith("/" + target_rel)


def _git_subcommand_and_args(args: list[str]) -> tuple[str, list[str]]:
    index = 0
    while index < len(args) and args[index].startswith("-"):
        index += 2 if args[index] in git_commands.GLOBAL_VALUE_OPTIONS else 1
    if index >= len(args):
        return "", []
    return args[index], args[index + 1:]


def _merge_decision(current: tuple[str, str], candidate: tuple[str, str]) -> tuple[str, str]:
    if DECISION_RANK[candidate[0]] > DECISION_RANK[current[0]]:
        return candidate
    return current


def command_policy_decision(command: str, depth: int = 0) -> tuple[str, str]:
    """Return ('deny'|'ask'|'allow', reason) for authorization-bound shell commands."""
    if depth > 3 or not command.strip():
        return "allow", ""
    stripped, bodies = adapter.shell_fed_bodies(command)
    best: tuple[str, str] = ("allow", "")
    for body in bodies:
        decision = command_policy_decision(body, depth + 1)
        if decision[0] == "deny":
            return decision
        best = _merge_decision(best, decision)

    for words in adapter._simple_commands(stripped):
        while words and (
            words[0].rsplit("/", 1)[-1] in adapter.WRAPPERS | git_commands.TRANSPARENT_PREFIXES
            or git_commands.ASSIGNMENT.match(words[0])
        ):
            if words[0].rsplit("/", 1)[-1] == "sudo":
                best = _merge_decision(
                    best,
                    ("ask", "Privileged command (`sudo`) requires explicit maintainer confirmation."),
                )
            words = words[1:]
        if not words:
            continue
        raw_head = words[0]
        name = raw_head.rsplit("/", 1)[-1]
        args = git_commands._without_redirections(words[1:])
        operands = [w for w in args if not w.startswith("-")]

        if name in git_commands.SHELLS:
            script_idx = adapter._shell_script_index(args)
            if script_idx >= 0:
                decision = command_policy_decision(args[script_idx], depth + 1)
                if decision[0] == "deny":
                    return decision
                best = _merge_decision(best, decision)
                continue
            if not operands:
                continue
            raw_head = operands[0]
            words = args[args.index(operands[0]):]
            name, args = raw_head.rsplit("/", 1)[-1], words[1:]
            operands = [w for w in args if not w.startswith("-")]
        elif operands and (
            PYTHONS.match(name)
            or (raw_head.lstrip('"').startswith(("$(", "`")) and "python" in raw_head)
        ):
            if "-m" in args:
                m_idx = args.index("-m")
                if m_idx + 1 < len(args) and args[m_idx + 1] == "pip" and "install" in args[m_idx + 2:]:
                    best = _merge_decision(
                        best,
                        ("ask", "Package installation (`python -m pip install`) requires explicit authorization (AGENTS.md: Specific authorization)."),
                    )
                    continue
            raw_head = operands[0]
            words = args[args.index(operands[0]):]
            name, args = raw_head.rsplit("/", 1)[-1], words[1:]
            operands = [w for w in args if not w.startswith("-")]

        # Maintainer-run only.
        if _matches_repo_script(raw_head, "scripts/release.sh"):
            return "deny", "`scripts/release.sh` is maintainer-run only (AGENTS.md: Hard boundaries)."
        if name == "gh" and len(operands) >= 2 and operands[0] == "release" and operands[1] in GH_RELEASE_DENY:
            return "deny", f"`gh release {operands[1]}` is maintainer-run only (AGENTS.md: Hard boundaries)."
        if name == "hf" and operands[:2] == ["auth", "token"]:
            return "deny", "`hf auth token` prints stored credentials and is denied (AGENTS.md: Privacy)."

        # Ask rules for external writes, destructive git, installs, and downloads.
        best = _merge_decision(best, _check_ask_command(raw_head, name, args, operands))

    return best


def _check_ask_command(raw_head: str, name: str, args: list[str], operands: list[str]) -> tuple[str, str]:
    if name == "git":
        sub, sub_args = _git_subcommand_and_args(args)
        if sub == "push":
            return "ask", "Pushing requires an explicit maintainer request (AGENTS.md: Main is the only published branch)."
        if sub == "reset" and "--hard" in sub_args:
            return "ask", "`git reset --hard` discards local work; confirm before running."
        if sub == "restore" and not (
            {"--staged", "-S"} & set(sub_args) and not {"--worktree", "-W"} & set(sub_args)
        ):  # Unstaging alone leaves the working copy as it was.
            return "ask", "`git restore` discards uncommitted changes; confirm before running."
        if sub == "checkout" and "--" in sub_args:
            return "ask", "`git checkout --` discards uncommitted changes; confirm before running."
        if sub == "clean":
            return "ask", "`git clean` deletes untracked files; confirm before running."
        if sub == "branch" and "-D" in sub_args:
            return "ask", "`git branch -D` force-deletes a branch; confirm before running."
        if sub == "worktree" and sub_args[:1] == ["remove"] and ("--force" in sub_args or "-f" in sub_args):
            return "ask", "`git worktree remove --force` may discard unintegrated work; confirm before running."
        if sub == "config" and "--global" in sub_args:
            return "ask", "`git config --global` modifies host settings (AGENTS.md: Specific authorization)."
        return "allow", ""

    if _matches_repo_script(raw_head, "scripts/ios_candidate_tag.py"):
        if "--dry-run" in args or "--help" in args or "-h" in args:
            return "allow", ""
        return (
            "ask",
            "`scripts/ios_candidate_tag.py` signs and pushes a TestFlight candidate tag; confirm before running (AGENTS.md: Main is the only published branch).",
        )
    if _matches_repo_script(raw_head, "scripts/release_tag.py"):
        if "--dry-run" in args or "--help" in args or "-h" in args:
            return "allow", ""
        return (
            "ask",
            "`scripts/release_tag.py` signs and pushes a release tag; confirm before running (AGENTS.md: Main is the only published branch).",
        )
    if _matches_repo_script(raw_head, "scripts/upload_promotion_manifest.py"):
        if "--dry-run" in args or "--help" in args or "-h" in args:
            return "allow", ""
        return (
            "ask",
            "`scripts/upload_promotion_manifest.py` uploads a validated quality-promotion.json to a draft GitHub Release; confirm before running.",
        )
    if _matches_repo_script(raw_head, "scripts/macos_test.sh") and operands[:2] in (["models", "install"], ["models", "ensure"]):
        return "ask", "Model download/install requires explicit maintainer authorization (AGENTS.md: Specific authorization)."
    if _matches_repo_script(raw_head, "scripts/ui_test.sh") and "model-download" in operands:
        return "ask", "Model-download UI lane requires explicit maintainer authorization (AGENTS.md: Specific authorization)."
    if _matches_repo_script(raw_head, "scripts/ui_test.sh") and operands[:1] != ["help"] and not HELP & set(args):
        return "ask", "UI lanes take over the Mac or the iPhone; confirm the announced window before running."
    if (_matches_repo_script(raw_head, "scripts/ios_device.sh") and operands
            and operands[0] not in DEVICE_READS and not HELP & set(args)):
        return "ask", "Device lanes drive the paired iPhone; confirm the device window before running."
    if _matches_repo_script(raw_head, "scripts/clean_build_caches.sh"):
        return "ask", "`scripts/clean_build_caches.sh` removes build caches; confirm before running."
    if _matches_repo_script(raw_head, "scripts/install_pinned_tools.sh"):
        return "ask", "`scripts/install_pinned_tools.sh` downloads and installs host tools; confirm before running."
    if _matches_repo_script(raw_head, "scripts/publish_benchmark_history.py"):
        return "ask", "Publishing benchmark history requires explicit authorization (AGENTS.md: Specific authorization)."
    if _matches_repo_script(raw_head, "scripts/benchmark_history.py") and "record" in operands:
        return "ask", "Recording benchmark history requires explicit authorization (AGENTS.md: Specific authorization)."
    if _matches_repo_script(raw_head, "scripts/ci/failure_issue.py"):
        return "ask", "`scripts/ci/failure_issue.py` files or comments on GitHub issues; confirm before running."

    if name == "gh" and operands:
        if operands[:2] == ["workflow", "run"]:
            return "ask", "`gh workflow run` dispatches CI externally; confirm before running."
        if operands[0] == "pr" and len(operands) >= 2 and operands[1] in GH_PR_ASK:
            return "ask", f"`gh pr {operands[1]}` writes to GitHub; confirm before running."
        if operands[:2] == ["issue", "create"]:
            return "ask", "`gh issue create` writes to GitHub; confirm before running."
        if operands[0] == "api":
            for index, token in enumerate(args):
                if token in ("-X", "--method") and index + 1 < len(args):
                    if args[index + 1].upper() in GH_API_WRITE_METHODS:
                        return "ask", f"`gh api {token} {args[index + 1]}` writes to GitHub; confirm before running."
                elif token.startswith("--method="):
                    if token.split("=", 1)[1].upper() in GH_API_WRITE_METHODS:
                        return "ask", f"`gh api {token}` writes to GitHub; confirm before running."
                elif token.startswith("-X") and len(token) > 2:
                    if token[2:].upper() in GH_API_WRITE_METHODS:
                        return "ask", f"`gh api {token}` writes to GitHub; confirm before running."
        return "allow", ""

    if name == "brew" and operands[:1] in (["install"], ["upgrade"]):
        return "ask", f"`brew {operands[0]}` modifies host packages; confirm before running."
    if name in ("pip", "pip3") and operands[:1] == ["install"]:
        return "ask", f"`{name} install` modifies Python packages; confirm before running."
    if name == "npm" and ("install" in operands or ("ci" in operands and "run" not in operands)):
        return "ask", "`npm install` and `npm ci` replace dependencies and local browsers; confirm before running."
    if name == "npx" and "install" in operands:
        return "ask", "`npx ... install` downloads tools; confirm before running."
    if name == "swift" and operands[:2] == ["package", "update"]:
        return "ask", "`swift package update` repins Swift packages (AGENTS.md: Specific authorization)."

    if name == "hf" and operands:
        if operands[0] in HF_ASK_SUBCOMMANDS:
            return "ask", f"`hf {operands[0]}` downloads via Hugging Face; confirm before running."
        if operands[0] in HF_WRITE_SUBCOMMANDS:
            return "ask", f"`hf {operands[0]}` writes or runs jobs via Hugging Face; confirm before running."
        if operands[0] == "auth" and len(operands) >= 2 and operands[1] in HF_AUTH_ASK:
            return "ask", f"`hf auth {operands[1]}` modifies Hugging Face credentials; confirm before running."
        if operands[0] == "cache" and len(operands) >= 2 and operands[1] in HF_CACHE_ASK:
            return "ask", f"`hf cache {operands[1]}` modifies the Hugging Face cache; confirm before running."
        return "allow", ""
    if name == "huggingface-cli" and operands[:1] == ["download"]:
        return "ask", "`huggingface-cli download` transfers Hugging Face artifacts; confirm before running."
    if name == "huggingface-cli" and operands[:1] == ["upload"]:
        return "ask", "`huggingface-cli upload` uploads Hugging Face artifacts; confirm before running."

    if name == "defaults" and operands[:1] == ["write"]:
        return "ask", "`defaults write` modifies macOS user defaults (AGENTS.md: Specific authorization)."
    if name == "xcode-select" and any(flag in ("-s", "--switch") for flag in args):
        return "ask", "`xcode-select` changes host Xcode selection (AGENTS.md: Specific authorization)."
    if name == "vercel" and not (set(args) <= {"--help", "-h", "--version", "-v"}):
        return "ask", "`vercel` CLI actions require explicit maintainer confirmation (AGENTS.md: Specific authorization)."
    if name == "asc" and not (set(args) <= {"--help", "-h", "version", "--version"}):
        return "ask", "`asc` CLI actions require explicit maintainer confirmation (AGENTS.md: Specific authorization)."
    return "allow", ""


# --- Connector tools -------------------------------------------------------------------------------

# claude.ai connectors arrive under a per-install UUID, so the server name says nothing about them.
UUID_SERVER = re.compile(r"^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$")
READ_TOOL = re.compile(
    r"^(aggregate|count|filter|find|get|guide|list|query|read|resolve|search|wait)([_-]|$)|_read$")
READ_EXACT = frozenset({"artifact_query", "git_namespaces", "open_deployments", "run_secret_scanning",
                        "web_fetch_vercel_url"})
# Named like reads, yet they create or share something.
WRITE_EXACT = frozenset({"get_or_create_drive", "get_access_to_vercel_url"})
HF_READ = re.compile(r"^(hf_fs|hf_whoami|hfnlweb|hub_repo_\w+|hf_doc\w*|paper_search|"
                     r"hf_\w+_(get|info|search|status))$")
# Xcode MCP: documentation, project facts and retained reports. Repository scripts own every build,
# test, run and device session, and `project.yml` owns the project file.
XCODE_READ = re.compile(r"^(documentationsearch|get\w+|localizationplanner|localizationstatus|"
                        r"stringcatalog\w+|xcodelist\w+|xcodeopenworkspace|xcodecloseworkspace)$")
AXIOM_CAPTURE = frozenset({"axiom_xcprof_record", "axiom_xclog_launch"})
UI_FORBIDDEN_APP = re.compile(r"vocello|qwenvoice|iphone mirroring|screencontinuity", re.IGNORECASE)


def connector_name(tool_name: str) -> tuple[str, str]:
    """`mcp__plugin_axiom_axiom__axiom_get_agent` -> (`axiom`, `axiom_get_agent`), lower case."""
    server, separator, tool = tool_name[len("mcp__"):].rpartition("__")
    if not tool_name.startswith("mcp__") or not separator or not server or not tool:
        raise ValueError("unreadable connector tool name")
    server = server.lower()
    if server.startswith("plugin_"):
        server = server.rsplit("_", 1)[-1]
    return server, tool.lower()


def _named_apps(arguments: dict) -> list[str]:
    names: list[str] = []
    for key, value in arguments.items():
        if key in ("app", "apps", "bundle_id", "bundleId"):
            names += [item for item in (value if isinstance(value, list) else [value]) if isinstance(item, str)]
        elif isinstance(value, list):
            for item in value:
                if isinstance(item, dict):
                    names += _named_apps(item)
        elif isinstance(value, dict):
            names += _named_apps(value)
    return names


def connector_policy(tool_name: str, arguments: dict, worker: bool) -> tuple[str, str]:
    """Decide one MCP tool call. `worker` is a subagent or a session in a linked worktree."""
    server, tool = connector_name(tool_name)
    label = f"`{server}:{tool}`"

    def write(why: str) -> tuple[str, str]:
        if worker:
            return "deny", f"{label} {why}; agents never write outside their worktree (AGENTS.md)."
        return "ask", f"{label} {why}. Approve only an explicitly requested action (AGENTS.md: Specific authorization)."

    if server in ("computer-use", "cua-driver", "cua-driver_cua-driver"):
        if worker:
            return "deny", "Agents never drive the host screen (AGENTS.md)."
        if any(UI_FORBIDDEN_APP.search(name) for name in _named_apps(arguments)):
            return "deny", "Vocello UI checks run through `scripts/ui_test.sh`, and iPhone Mirroring is never operated (AGENTS.md)."
        return "allow", ""
    if SIM_TOOL_PATTERN.search(f"mcp__{server}__{tool}"):
        return "deny", "Physical iPhone only (AGENTS.md): use the repository device scripts."
    if server in ("mobilebuildmcp", "xcodebuildmcp"):
        if tool in MOBILEBUILD_DENY_TOOLS:
            return "deny", f"{label}: repository scripts own builds, tests and UI automation (AGENTS.md)."
        if tool == "session_set_defaults" and str(arguments.get("persist", "")).strip().lower() == "true":
            return "deny", "`persist: true` writes the tracked .mobilebuildmcp/config.yaml and may leak a device ID."
        return "allow", ""
    if server == "xcode":
        if not XCODE_READ.match(tool):
            return "deny", f"{label}: repository scripts own builds, tests, runs and devices; project.yml owns the project (AGENTS.md)."
        return "allow", ""
    if server == "axiom":
        requested = str(arguments.get("name") or arguments.get("agent") or "").strip().lower()
        if "xcui" in tool or (tool == "axiom_get_agent" and requested in AXIOM_DENY_AGENTS):
            return "deny", "Out-of-lane UI and test runners are refused; use `scripts/ui_test.sh` (AGENTS.md)."
        if tool in AXIOM_CAPTURE:
            return "deny", "Repository lanes launch and record; inspect retained evidence with Axiom."
        return "allow", ""
    if server == "memorydetective":
        if tool in MEMORYDETECTIVE_DENY_TOOLS:
            return "deny", f"{label}: repository lanes record; MemoryDetective reads retained traces (AGENTS.md)."
        return "allow", ""
    if "huggingface" in server:
        return ("allow", "") if HF_READ.match(tool) else write("changes Hugging Face resources or runs remote compute")
    if connector_write_guard.github_write(f"mcp__{server}__{tool}"):
        return write("writes to GitHub")
    if UUID_SERVER.match(server) or server in ("github", "vercel", "colab"):
        if tool in WRITE_EXACT or not (tool in READ_EXACT or READ_TOOL.search(tool)):
            return write("changes a connected account or runs remote work")
    return "allow", ""


# --- Repository state ------------------------------------------------------------------------------

def _git(root: Path, *arguments: str) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", str(root), *arguments], capture_output=True, text=True,
                          timeout=5, check=False)


def drift_notices(root: Path) -> list[str]:
    """Generated files that lag behind the change in the working tree."""
    status = _git(root, "status", "--porcelain=v1", "--untracked-files=all")
    changed = {line[3:].split(" -> ")[-1].strip().strip('"'): line[:2] for line in status.stdout.splitlines()}
    notices = []
    membership = any(path.endswith(".swift") and path.startswith(("Sources/", "Tests/")) and set("ADR?") & set(code)
                     for path, code in changed.items())
    if membership and "QwenVoice.xcodeproj/project.pbxproj" not in changed:
        notices.append("Swift files were added, moved or deleted. Run `./scripts/regenerate_project.sh --fast` "
                       "before building or committing.")
    if {"config/roadmap.json", "config/roadmap-archive.json"} & set(changed) and "docs/ROADMAP.md" not in changed:
        check = subprocess.run(["python3", str(root / "scripts/roadmap.py"), "--root", str(root), "render", "--check"],
                               capture_output=True, text=True, timeout=5, check=False)
        if check.returncode:
            notices.append("The roadmap JSON changed without docs/ROADMAP.md. Run `python3 scripts/roadmap.py render`.")
    return notices


def staged_whitespace(root: Path) -> bool:
    return _git(root, "diff", "--cached", "--check").returncode == 2
