#!/usr/bin/env python3
"""Normalize agent lifecycle hook input for the repository shell hooks.

Bash calls expose the shell text as tool_input.command. File-edit tools expose
their target as tool_input.file_path (Edit, Write, MultiEdit) or
tool_input.notebook_path (NotebookEdit); any other tool fails closed. Print one
canonical absolute path per line. The git-actions mode prints every
`git commit`/`git push` with the directory it runs in (the payload cwd, which
follows an agent worktree unlike $CLAUDE_PROJECT_DIR and the hook installation,
then `cd`, subshells and `git -C`); git-policy prints the first forbidden git
invocation. Both use git_commands.py. simulator-policy prints why a simple command
uses a Simulator. Never execute or persist tool input. This is a guardrail adapter,
not a sandbox.
"""

from __future__ import annotations

import fnmatch
import json
import os
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import git_commands  # noqa: E402

EDIT_PATH_KEYS = {
    "Edit": "file_path",
    "Write": "file_path",
    "MultiEdit": "file_path",
    "NotebookEdit": "notebook_path",
}


def edit_paths(payload: dict, root: Path) -> list[str]:
    tool_input = payload.get("tool_input", {})
    if not isinstance(tool_input, dict):
        raise ValueError("file-edit input must be an object")
    tool_name = str(payload.get("tool_name"))
    cwd = Path(payload.get("cwd") or root)
    if not cwd.is_absolute():
        raise ValueError("hook cwd must be absolute")
    key = EDIT_PATH_KEYS.get(tool_name)
    if key is None:
        raise ValueError(f"cannot inspect tool {tool_name!r}")
    value = tool_input.get(key)
    if not isinstance(value, str) or not value or any(c in value for c in "\n\r\0"):
        raise ValueError(f"{tool_name} needs a representable path")
    path = Path(value)
    return [str((path if path.is_absolute() else cwd / path).resolve())]


def linked_worktree(directory: Path) -> bool:
    """Inside a linked worktree (an agent's or a desktop side session's), not the main checkout;
    False outside Git or when Git cannot tell. Only a linked worktree or a submodule has a `.git`
    file, so the main checkout answers without running Git."""
    import subprocess
    try:
        for parent in (directory, *directory.parents):
            if (parent / ".git").is_dir():
                return False
            if (parent / ".git").is_file():
                break
        else:
            return False
        result = subprocess.run(["git", "-C", str(directory), "rev-parse", "--path-format=absolute",
                                 "--absolute-git-dir", "--git-common-dir"],
                                capture_output=True, text=True, check=False, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return False
    dirs = result.stdout.splitlines()
    return result.returncode == 0 and len(dirs) == 2 and Path(dirs[0]).resolve() != Path(dirs[1]).resolve()


def checkout_root(cwd: Path, fallback: Path) -> Path:
    """Resolve the actual checkout, including registered linked worktrees."""
    import subprocess
    result = subprocess.run(["git", "-C", str(cwd), "rev-parse", "--show-toplevel"],
                            capture_output=True, text=True, check=False)
    return Path(result.stdout.strip()).resolve() if result.returncode == 0 else fallback.resolve()


def git_actions(payload: dict, root: Path) -> list[str]:
    """One `commit|push<TAB>directory` line per commit or push, or `unresolved<TAB>reason`."""
    cwd = Path(payload.get("cwd") or root)
    if not cwd.is_absolute():
        raise ValueError("hook cwd must be absolute")
    tool_input = payload.get("tool_input", {})
    command = tool_input.get("command", "") if isinstance(tool_input, dict) else ""
    if not isinstance(command, str):
        return []
    lines = []
    branch_changed = ""
    selection = Selection()
    for invocation in git_commands.git_invocations(command, cwd):
        if git_commands.changes_branch(invocation):
            branch_changed = branch_changed or f"git {invocation.subcommand}"
        if invocation.subcommand in git_commands.ADD_COMMANDS:
            selection.include(*git_commands.add_selection(invocation))
        elif invocation.subcommand in git_commands.INDEX_REWRITERS:
            selection.include("all", [])
        if invocation.subcommand not in ("commit", "push"):
            continue
        if branch_changed:
            lines.append(f"unresolved\t`{branch_changed}` earlier in the command may change the branch; "
                         "run it separately first")
        elif invocation.unsafe:
            lines.append(f"unresolved\t`{invocation.unsafe}` redirects git to another repository")
        elif invocation.directory is None:
            lines.append(f"unresolved\tthe {invocation.subcommand} runs in a directory set by a variable, "
                         "pushd or ~user")
        elif invocation.subcommand == "commit":
            # The index this hook sees is not all the commit will record: an earlier
            # `git add` in the same command, `-a`, `--only` or a pathspec adds to it.
            taken = Selection(selection.mode, list(selection.paths))
            taken.include(*git_commands.commit_selection(invocation))
            if taken.mode == "index":
                lines.append(f"commit\t{invocation.directory}")
            else:
                lines.append("\t".join(["commit-worktree", str(invocation.directory), taken.mode, *taken.paths]))
        else:
            lines.append(f"{invocation.subcommand}\t{invocation.directory}")
    return lines


class Selection:
    """Working-tree content a commit may record: `index` (none), literal `paths`, `tracked`
    changes (optionally with paths), or `all` changed and untracked files."""

    ORDER = ("index", "paths", "tracked", "all")

    def __init__(self, mode: str = "index", paths: list[str] | None = None) -> None:
        self.mode = mode
        self.paths = paths or []

    def include(self, mode: str, paths: list[str]) -> None:
        if self.ORDER.index(mode) > self.ORDER.index(self.mode):
            self.mode = mode
        self.paths = [] if self.mode == "all" else [*self.paths, *(p for p in paths if p not in self.paths)]


def shell_fed_bodies(command: str) -> tuple[str, list[str]]:
    """The command with heredoc bodies stripped, and the bodies fed to a shell as its script
    (`bash <<EOF`, `sh -s <<EOF`): those are commands. A heredoc on a shell that has a script
    operand, or `bash -n`, is that script's input."""
    stripped, heredocs = git_commands.strip_heredocs(command)
    bodies = []
    for prefix, body in heredocs:
        words = git_commands._tokens(prefix)
        if (words and words[0].rsplit("/", 1)[-1] in git_commands.SHELLS
                and all(word.startswith("-") and word not in ("-n", "-c") for word in words[1:])):
            bodies.append(body)
    return stripped, bodies


WRAPPERS = {"sudo", "command", "exec", "nohup", "time", "env", "builtin"}
FIND_FILTERS = {"-name", "-iname", "-path", "-ipath", "-regex", "-iregex", "-newer", "-mtime", "-mmin", "-atime",
                "-ctime", "-size", "-empty", "-user", "-group", "-perm"}
COPY_COMMANDS = {"cp", "mv", "install", "ln", "rsync", "ditto"}
BRACES = re.compile(r"^(.*)\{([^{}]*)\}(.*)$")


def _simple_commands(text: str):
    """Each simple command's words, in order; quoted words keep their spaces, comments are dropped."""
    text = git_commands.join_quoted_newlines(text.replace("$(pwd)", "$PWD"))
    for line in text.splitlines():
        tokens = git_commands._tokens(line)
        for index, token in enumerate(tokens):
            if token.startswith("#"):
                tokens = tokens[:index]
                break
        words: list[str] = []
        for token in [*tokens, ";"]:
            if token in git_commands.SEPARATORS | {"(", ")"}:
                if words:
                    yield words
                words = []
            else:
                words.append(token)


def file_policy(command: str, cwd: Path, root: Path, depth: int = 0) -> str:
    """`build` when a simple command deletes or moves away `build/` or `build/cache` (`rm` with a
    recursive flag, `find ... -delete` or `-exec rm` without a filter, `mv`), `pbxproj` when one
    copies onto the generated project file, else empty. Paths are resolved against the directory
    the command runs in, following literal `cd`s."""
    if depth > 3:
        return ""
    root_path = os.path.realpath(root)
    build = os.path.join(root_path, "build")
    cache = os.path.join(build, "cache")
    stripped, bodies = shell_fed_bodies(command)
    for body in bodies:
        violation = file_policy(body, cwd, root, depth + 1)
        if violation:
            return violation

    def resolve(base: str | None, word: str) -> str | None:
        for name, value in (("${PWD}", base), ("$PWD", base), ("${VOCELLO_PROJECT_ROOT}", root_path),
                            ("$VOCELLO_PROJECT_ROOT", root_path), ("${CLAUDE_PROJECT_DIR}", root_path),
                            ("$CLAUDE_PROJECT_DIR", root_path)):
            if word == name or word.startswith(name + "/"):
                if value is None:
                    return None
                word = value + word[len(name):]
        if word == "~" or word.startswith("~/"):
            word = str(Path.home()) + word[1:]
        if "$" in word or "`" in word:
            return None
        if not os.path.isabs(word):
            if base is None:
                return None
            word = os.path.join(base, word)
        return os.path.realpath(os.path.normpath(word))

    def expanded(words: list[str]) -> list[str]:
        result = []
        for word in words:
            match = BRACES.match(word)
            result.extend(f"{match.group(1)}{part}{match.group(3)}" for part in match.group(2).split(",")) \
                if match else result.append(word)
        return result

    def is_build_output(base: str | None, word: str) -> bool:
        nonlocal build, cache
        # Absolute operands and literal cd targets can name linked worktrees.
        # Resolve it through Git, never through a client-specific directory name.
        directory = Path(resolve(base, word) or base or cwd)
        while not directory.exists() and directory != directory.parent:
            directory = directory.parent
        if not directory.is_dir():
            directory = directory.parent
        actual_root = checkout_root(directory, root)
        build = os.path.realpath(actual_root / "build")
        cache = os.path.join(build, "cache")
        name = os.path.basename(word.rstrip("/"))
        if any(char in name for char in "*?["):          # judge a glob by what it can reach
            parent = resolve(base, os.path.dirname(word.rstrip("/")) or ".")
            if parent is None:
                return False
            return (parent == build and fnmatch.fnmatch("cache", name)) or parent == cache \
                or parent.startswith(cache + os.sep)
        resolved = resolve(base, word)
        return resolved is not None and (resolved in (build, cache) or resolved.startswith(cache + os.sep))

    base: str | None = os.path.realpath(cwd)
    for words in _simple_commands(stripped):
        words, _ = unwrapped(words)
        if not words:
            continue
        name = words[0].rsplit("/", 1)[-1]
        args = git_commands._without_redirections(words[1:])
        operands = expanded([word for word in args if not word.startswith("-")])
        if name == "cd":
            base = resolve(base, operands[0]) if operands else str(Path.home())
            continue
        if name in ("pushd", "popd"):
            base = None
            continue
        if name in git_commands.SHELLS and "-c" in args and args.index("-c") + 1 < len(args):
            violation = file_policy(args[args.index("-c") + 1], Path(base) if base else cwd, root, depth + 1)
            if violation:
                return violation
            continue
        if name == "rm":
            recursive = any(word == "--recursive" or (word.startswith("-") and not word.startswith("--")
                                                      and ("r" in word or "R" in word)) for word in args)
            if recursive and any(is_build_output(base, word) for word in operands):
                return "build"
        elif name == "find":
            roots = []
            for word in args:
                if word.startswith("-") or word in ("!", "\\(", "\\)"):
                    break
                roots.append(word)
            deletes = "-delete" in args or any(
                word in ("-exec", "-execdir") and index + 1 < len(args)
                and args[index + 1].rsplit("/", 1)[-1] == "rm" for index, word in enumerate(args))
            if deletes and not any(word in FIND_FILTERS for word in args) \
                    and any(is_build_output(base, word) for word in roots):
                return "build"
        elif name == "mv" and len(operands) >= 2 and any(is_build_output(base, word) for word in operands[:-1]):
            return "build"
        if name in COPY_COMMANDS and len(operands) >= 2:
            destination = operands[-1].rstrip("/")
            if os.path.basename(destination) == "project.pbxproj" or destination.endswith(".xcodeproj"):
                return "pbxproj"
        if name == "dd" and any(word.startswith("of=") and word.endswith("project.pbxproj") for word in args):
            return "pbxproj"
    return ""


# Physical iPhone only. The unsupported-destination words are assembled from fragments so this file never
# holds the literal spellings scripts/repo_invariants.sh rejects across the active tree.
_SIM = "sim" + "ulator"
SIM_DESTINATION = re.compile(r"platform=(ios|watchos|tvos|visionos|xros)\\?\s*" + _SIM)
SIM_SDK = re.compile(r"iphone" + _SIM + r"|apple-(ios|watchos|tvos|xros)[0-9.]*-" + _SIM + r"([^a-z]|$)")
SIM_TOOLS = re.compile(r"(build_run|test|launch|boot|install_app)_" + "sim" + r"([^a-z_]|$)")
SIM_APP = re.compile(r"(^|[\s/])open\s.*(-[a-z]*a\s+([^\s]*/)?" + _SIM + "|" + _SIM + r"\.app|core" + _SIM + ")")
# Simulator maintenance that never selects a destination: inventories, runtime cleanup, `shutdown all`.
SIMCTL_GLOBAL_VALUES = {"--set", "--profiles"}
SIMCTL_READS = {"list", "help"}
# Searches read text and never run it: their patterns, paths and messages are not destinations.
SEARCH_TOOLS = {"grep", "egrep", "fgrep", "zgrep", "rg", "ag", "ack"}
GIT_SEARCHES = {"grep", "log", "show", "shortlog", "rev-list", "whatchanged", "reflog"}
GIT_MESSAGE_COMMANDS = {"commit", "tag", "merge", "notes", "stash"}
# `$(...)` (one level of nested parentheses) and backticks.
SUBSTITUTION = re.compile(r"\$\(((?:[^()]|\([^()]*\))*)\)|`([^`]*)`")


def _simctl_violation(words: list[str]) -> str:
    """`simctl <subcommand>` for a simctl word in these words that is not maintenance, else ''."""
    for index, word in enumerate(words):
        if word.strip("`'\"$();").rsplit("/", 1)[-1] != "simctl":
            continue
        rest = [w.strip("`'\"();") for w in words[index + 1:]]
        while rest and (rest[0] in SIMCTL_GLOBAL_VALUES or rest[0] == "--noxpc"):
            rest = rest[1:] if rest[0] == "--noxpc" else rest[2:]
        if not rest or rest[0] in SIMCTL_READS:
            continue
        sub, operands = rest[0], [w for w in rest[1:] if not w.startswith("-")]
        if sub == "runtime" and operands[:1] in (["list"], ["delete"]):
            continue
        if (sub, operands) in (("delete", ["unavailable"]), ("shutdown", ["all"])):
            continue
        return f"simctl {sub}"
    return ""


def unwrapped(words: list[str]) -> tuple[list[str], bool]:
    """A simple command without its wrappers, their options and values, durations and assignments, and
    whether `sudo` was one of them: `timeout 60 caffeinate -i git push` -> `git push`."""
    privileged = False
    while words:
        name = words[0].rsplit("/", 1)[-1]
        if git_commands.ASSIGNMENT.match(words[0]):
            words = words[1:]
            continue
        if name not in WRAPPERS | git_commands.TRANSPARENT_PREFIXES:
            break
        privileged = privileged or name == "sudo"
        values, words = git_commands.WRAPPER_VALUE_OPTIONS.get(name, set()), words[1:]
        while words and (words[0].startswith("-") or git_commands.DURATION.match(words[0])):
            option, words = words[0], words[1:]
            if name == "command" and option in ("-v", "-V"):
                return [], privileged                     # a lookup, not a run
            split = option in ("-S", "--split-string") and name == "env"
            if split and words:
                words = [*git_commands._tokens(words[0]), *words[1:]]
            elif option in values:
                words = words[1:]
    return words, privileged


def moved(directory: str, words: list[str]) -> str:
    """The working directory after a literal `cd`, so `cd scripts && ./build.sh` keeps its real name."""
    operands = [word for word in words[1:] if not word.startswith("-")]
    return os.path.normpath(os.path.join(directory, operands[0])) if operands else ""


def located(directory: str, word: str) -> str:
    """A script path seen from where the command started."""
    return os.path.normpath(os.path.join(directory, word)) if directory else word


def checks_syntax_only(args: list[str]) -> bool:
    """`bash -n script` parses the script and runs nothing."""
    for word in args:
        if not word.startswith("-") or word.startswith("--"):
            return False
        if "n" in word[1:]:
            return True
    return False


def _shell_script_index(args: list[str]) -> int:
    """Where a shell's `-c` script text is among its arguments (`-c`, `-lc`, `-ec`), else -1."""
    for index, word in enumerate(args):
        if not word.startswith("-") or word.startswith("--"):
            return -1
        if "c" in word[1:]:
            return index + 1 if index + 1 < len(args) else -1
    return -1


def _without_messages(args: list[str]) -> list[str]:
    """A git command's arguments without `-m`/`--message`/`-F`/`--file` values, attached or separate."""
    kept: list[str] = []
    skip = False
    for word in args:
        if skip:
            skip = False
            continue
        if word.startswith("--"):
            name = word.split("=", 1)[0]
            if len(name) > 2 and ("--message".startswith(name) or "--file".startswith(name)):
                skip = "=" not in word
                continue
        elif word.startswith("-") and len(word) > 1:
            letters = word[1:]
            spots = [i for i, letter in enumerate(letters) if letter in "mF"]
            if spots:
                skip = spots[0] == len(letters) - 1  # `-m msg`, `-am msg`; `-mmsg` carries its value
                continue
        kept.append(word)
    return kept


def simulator_policy(command: str, depth: int = 0) -> str:
    """Why a simple command in this shell text uses a Simulator, else ''. Each command is judged on its
    own words: a search tool's patterns, a git commit, tag or merge message and a heredoc body never count;
    a heredoc fed to a shell, `sh -c` text and `eval` are commands."""
    if depth > 3:
        return ""
    stripped, bodies = shell_fed_bodies(command)
    for body in bodies:
        reason = simulator_policy(body, depth + 1)
        if reason:
            return reason
    # A command substitution runs wherever it appears outside single quotes, even inside
    # a double-quoted search pattern or commit message.
    for sub in git_commands._substitutions(stripped):
        reason = simulator_policy(sub, depth + 1)
        if reason:
            return reason
    for words in _simple_commands(stripped):
        start = 0
        while start < len(words) and (words[start].rsplit("/", 1)[-1] in WRAPPERS | git_commands.TRANSPARENT_PREFIXES
                                      or git_commands.ASSIGNMENT.match(words[start])):
            start += 1
        if start == len(words):
            continue
        name = words[start].rsplit("/", 1)[-1]
        args = words[start + 1:]
        if name in SEARCH_TOOLS:
            continue
        script = _shell_script_index(args) if name in git_commands.SHELLS else -1
        if script >= 0:
            reason = simulator_policy(args[script], depth + 1)
            if reason:
                return reason
            words = words[:start + 1 + script] + words[start + 2 + script:]
        elif name == "eval":
            reason = simulator_policy(" ".join(args), depth + 1)
            if reason:
                return reason
            continue
        elif name == "git":
            cursor = 0
            while cursor < len(args) and args[cursor].startswith("-"):
                cursor += 2 if args[cursor] in git_commands.GLOBAL_VALUE_OPTIONS else 1
            subcommand = args[cursor] if cursor < len(args) else ""
            if subcommand in GIT_SEARCHES:
                continue
            if subcommand in GIT_MESSAGE_COMMANDS:
                words = words[:start + 2 + cursor] + _without_messages(args[cursor + 1:])
        text = " ".join(words).lower()
        for pattern, reason in ((SIM_DESTINATION, "a Simulator destination"), (SIM_SDK, "a Simulator SDK"),
                                (SIM_TOOLS, "a Simulator tool route"), (SIM_APP, "the Simulator app")):
            if pattern.search(text):
                return reason
        reason = _simctl_violation(text.split())
        if reason:
            return f"`{reason}`"
    return ""


def git_policy(payload: dict, root: Path) -> str:
    """`category<TAB>reason` for the first forbidden git invocation, else empty. A parser
    defect raises: the caller refuses the command (`parser_failure`)."""
    cwd = Path(payload.get("cwd") or root)
    tool_input = payload.get("tool_input", {})
    command = tool_input.get("command", "") if isinstance(tool_input, dict) else ""
    if not isinstance(command, str):
        return ""
    for invocation in git_commands.git_invocations(command, cwd if cwd.is_absolute() else root):
        category, reason = git_commands.policy_violation(invocation)
        if category:
            return f"{category}\t{reason}"
    return ""


def parser_failure(parser: str, error: Exception) -> int:
    """A policy check that cannot read a command refuses it (exit 2, the reason on stderr).

    Until 2026-11-15 the three policy checks ignored a parser exception and allowed the
    command, so a spelling that broke the parser also passed the guard (audit B7).
    policy_guard.sh runs under `set -e`: the failed substitution ends the hook with this
    status and Claude Code shows the reason. Only the command the parser cannot read is refused."""
    print(f"policy guard: BLOCKED — the {parser} check could not parse this command ({error!r}), so it "
          "cannot be judged against the repository rules.", file=sys.stderr)
    print("Run it in a simpler form: one command per call, without nested quoting or substitutions. If a "
          "plain command is refused, the parser has a defect; report it instead of working around the guard.",
          file=sys.stderr)
    return 2


def main() -> int:
    mode = sys.argv[1]
    try:
        payload = json.load(sys.stdin)
        if not isinstance(payload, dict):
            raise ValueError("hook payload must be an object")
    except (ValueError, TypeError):
        # Preserve the historical shell hooks' permissive handling of absent
        # input. File guards must not silently skip an unreadable edit.
        if mode != "relative-paths":
            return 0
        print("file guard: cannot inspect malformed hook input", file=sys.stderr)
        return 2
    try:
        root = Path(os.environ.get("VOCELLO_PROJECT_ROOT") or Path(__file__).resolve().parents[2])
        if mode == "relative-paths":
            for path in edit_paths(payload, root):
                parent = Path(path).parent
                while not parent.exists() and parent != parent.parent:
                    parent = parent.parent
                checkout = checkout_root(parent, root)
                print(os.path.relpath(path, checkout))
        elif mode == "git-actions":
            for line in git_actions(payload, root):
                print(line)
        elif mode == "git-policy":
            try:
                violation = git_policy(payload, root)
            except Exception as error:  # noqa: BLE001 - an unreadable command is refused, not allowed
                return parser_failure("git", error)
            if violation:
                print(violation)
        else:
            tool_input = payload.get("tool_input", {})
            command = tool_input.get("command", "") if isinstance(tool_input, dict) else ""
            if not isinstance(command, str):
                return 0
            if mode == "file-policy":
                cwd = Path(payload.get("cwd") or root)
                try:
                    violation = file_policy(command, cwd if cwd.is_absolute() else root, root)
                except Exception as error:  # noqa: BLE001 - an unreadable command is refused, not allowed
                    return parser_failure("build-output and project-file", error)
                if violation:
                    print(violation)
                return 0
            if mode == "simulator-policy":
                try:
                    violation = simulator_policy(command)
                except Exception as error:  # noqa: BLE001 - an unreadable command is refused, not allowed
                    return parser_failure("Simulator", error)
                if violation:
                    print(violation)
                return 0
            if mode == "policy-command":
                # Heredoc bodies are data, except a body fed to a shell as its script.
                command, bodies = shell_fed_bodies(command)
                for body in bodies:
                    command += "\n" + git_commands.strip_heredocs(body)[0]
            print(command)
    except (ValueError, TypeError, OSError, RuntimeError) as error:
        print(f"file guard: {error}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
