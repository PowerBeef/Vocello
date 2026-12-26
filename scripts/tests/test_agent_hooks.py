"""Exercise repository safeguards through Codex and Antigravity payloads and checked-in configuration."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import fnmatch
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
HOOKS = ROOT / "scripts/hooks"
HOOKS_CONFIG = ROOT / ".agents/hooks.json"
PLUGIN = ROOT / ".agents/plugins/vocello"
EDIT_TOOLS = {"Edit": "file_path", "Write": "file_path", "MultiEdit": "file_path", "NotebookEdit": "notebook_path"}
EDIT_MATCHER = "^(Edit|Write|MultiEdit|NotebookEdit)$"


def fixture_hooks(root):
    if root == ROOT:
        return HOOKS
    hooks = root / "scripts/hooks"
    shutil.copytree(HOOKS, hooks, dirs_exist_ok=True)
    shutil.copyfile(ROOT / "scripts/privacy_scan.py", root / "scripts/privacy_scan.py")
    shutil.copyfile(ROOT / "scripts/active_workers.py", root / "scripts/active_workers.py")
    return hooks


def invoke(name, tool_input, *, tool_name="Edit", cwd=None, root=ROOT, event="PreToolUse"):
    payload = {"hook_event_name": event, "tool_name": tool_name,
               "tool_input": tool_input, "cwd": str(cwd or root)}
    hooks = fixture_hooks(root)
    interpreter = "python3" if name.endswith(".py") else "bash"
    return subprocess.run(
        [interpreter, str(hooks / name)], input=json.dumps(payload), text=True, capture_output=True,
        cwd=cwd or root, timeout=20,
        env=dict(os.environ, VOCELLO_PROJECT_ROOT=str(root), CLAUDE_PROJECT_DIR=str(root)),
    )


def edit(path, tool="Edit"):
    return {EDIT_TOOLS[tool]: path}


def importlib_module(path: Path):
    """Load a hook module by path, as the hook commands run it."""
    spec = importlib.util.spec_from_file_location(path.stem, path)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def matches(matcher: str, tool: str) -> bool:
    """Claude Code matcher semantics: `*`/empty match all, a plain name list is exact, else a regex."""
    if matcher in ("", "*"):
        return True
    if re.fullmatch(r"[A-Za-z0-9_|, -]+", matcher):
        return tool in {part.strip() for part in re.split(r"[|,]", matcher)}
    return re.search(matcher, tool) is not None


def initialize_repo(root):
    subprocess.run(["git", "init", "-q", "-b", "main", str(root)], check=True)
    for key, value in (("user.email", "fixture@example.invalid"), ("user.name", "Fixture")):
        subprocess.run(["git", "-C", str(root), "config", key, value], check=True)
    subprocess.run(["git", "-C", str(root), "commit", "-q", "--allow-empty", "-m", "init"], check=True)


def frontmatter(path: Path) -> dict[str, str]:
    """Flat `key: value` header; list values keep their raw lines. Dependency-free."""
    text = path.read_text(encoding="utf-8")
    assert text.startswith("---\n"), path
    fields: dict[str, str] = {}
    key = None
    for line in text.split("---\n", 2)[1].splitlines():
        if line.startswith("  - ") and key:
            fields[key] += line + "\n"
        elif ":" in line:
            key, value = line.split(":", 1)
            fields[key] = value.strip()
    return fields


GENERATED = ("docs/ROADMAP.md", "docs/INDEX.md", "QwenVoice.xcodeproj/project.pbxproj",
             "benchmarks/runs/engine-generation/frozen.json",
             "Sources/Resources/qwenvoice_production_model_catalog.json",
             "Sources/Resources/third_party_attributions.json",
             "Sources/SharedSupport/Services/HantHansFoldTable.swift",
             "docs/readme/architecture.svg", "benchmarks/HISTORY.md",
             "Packages/VocelloQwen3Core/CURRENT_INVENTORY.json",
             "Packages/VocelloQwen3Core/FACADE_API_BASELINE.json")
SIM_SUFFIX = "_" + "sim"
SIM = "Sim" + "ulator"
SDK = "iphone" + SIM.lower()
COMMIT = "git com" "mit"

# The guard corpus (DW-01, audit W-07 and W-10): every command a guard must refuse and every known false
# positive it must let through, run through the real hook entry points.
AGENT_REFUSED = (
    "xcodebuild -scheme QwenVoice build", "xcrun xctest -XCTest A b.xctest", "swift build",
    "swift test --package-path Packages/VocelloQwen3Core", "scripts/dev.sh build",
    "./scripts/dev.sh test --only A", "scripts/dev.sh ios", "scripts/dev.sh check",
    "scripts/macos_test.sh test", "bash scripts/ui_test.sh ios smoke", "scripts/ios_device.sh doctor",
    "./scripts/build.sh cli", "scripts/build_ui_test_bundles.sh macos", "scripts/dead_code_report.sh",
    "xcrun devicectl device process launch x", "python3 scripts/qc.py run --x",
    '"$(python3 scripts/select_python.py)" scripts/qc.py run --x', "scripts/dev.sh qc run --x", "build/vocello custom --text hi",
    "build/vocello models install pro_custom", "env QVOICE_LEAD_ONLY=1 scripts/macos_test.sh qc-takes",
    "echo ok && scripts/dev.sh build", "bash -c 'xcodebuild build'",
    "sh <<'EOF'\nscripts/dev.sh build\nEOF\n", "git pu" "sh origin main",
    # Usage text and reporting stay narrow: any other verb or action is still a lane or a build.
    "scripts/ui_test.sh macos smoke", "scripts/ios_device.sh build", "scripts/macos_test.sh models install",
    "scripts/ui_test.sh help; scripts/ui_test.sh ios smoke", "scripts/dev.sh help && scripts/dev.sh build",
    "./scripts/dead_code_report.sh --quiet", ". scripts/dead_code_report.sh help",
    "bash scripts/dev.sh check", "xcodebuild -list build", "xcodebuild -sdk -list",
    "xcodebuild -list -scheme QwenVoice", "xcodebuild -version && xcodebuild -scheme QwenVoice build",
    "xcodebuild -showsdks -destination generic/platform=iOS", "xcrun xcodebuild -scheme QwenVoice build",
    # -list can resolve the project's packages outside the native lock and the owned caches.
    "xcodebuild -list", "xcodebuild -list -project QwenVoice.xcodeproj", "xcodebuild -list -json -workspace W.xcworkspace",
    # Sourcing a lane leaves its functions callable by bare name (an agent's `build` once ran this way).
    "source scripts/ios_device.sh help; build", ". ./scripts/macos_test.sh help", "source scripts/dev.sh help",
    'source "$PWD/scripts/ui_test.sh" --help', "bash -c 'source scripts/lib/build_cache.sh; xcb_run build'",
    ". scripts/lib/dev_signing.sh", "xcb_run build -scheme QwenVoice",
    # The roadmap and checkpoint are the lead's: roadmap.py's writing verbs, shell writes, inline scripts.
    "python3 scripts/roadmap.py set RF-09 --status done", "python3 scripts/roadmap.py note DW-04 x",
    "python3 scripts/roadmap.py close X --status done", "python3 scripts/roadmap.py render",
    "sed -i '' 's/a/b/' config/roadmap.json", "echo x > docs/development-progress.md",
    "echo x >> config/roadmap.json", "printf x >config/roadmap-archive.json", "cat a | tee docs/ROADMAP.md",
    "cp /tmp/a config/roadmap.json", "mv x.json ./config/roadmap.json", "perl -pi -e 's/a/b/' config/roadmap.json",
    "python3 -c \"open('config/roadmap.json','w').write('x')\"",
    "python3 - <<'EOF'\nimport pathlib\npathlib.Path('config/roadmap.json').write_text('x')\nEOF\n",
    "bash -c \"echo x > config/roadmap.json\"", "bash -lc 'echo x >> docs/development-progress.md'",
    "bash <<'EOF'\necho x > config/roadmap.json\nEOF\n", "echo x >| config/roadmap.json",
    "dd if=/tmp/a of=config/roadmap.json", "python3 scripts/roadmap.py --root . set RF-09 --status done",
    '"$(python3 scripts/select_python.py)" -c "open(\'config/roadmap.json\',\'w\').write(\'x\')"',
    "node -e \"require('fs').writeFileSync('config/roadmap.json','x')\"",
    # The release and candidate tag scripts sign and push release tags; only the lead runs them.
    "python3 scripts/ios_candidate_tag.py", "python3 scripts/ios_candidate_tag.py --dry-run",
    "./scripts/ios_candidate_tag.py", '"$(python3 scripts/select_python.py)" scripts/ios_candidate_tag.py',
    "timeout 600 python3 scripts/ios_candidate_tag.py", "nice -n 5 python3 scripts/ios_candidate_tag.py",
    "stdbuf -oL python3 scripts/ios_candidate_tag.py", "cd scripts && python3 ios_candidate_tag.py",
    "python3 scripts//ios_candidate_tag.py", "python3 -W ignore scripts/ios_candidate_tag.py",
    "python3 -m ios_candidate_tag", "python3 scripts/ios_candidate_tag.py --help; python3 scripts/ios_candidate_tag.py",
    "python3 scripts/release_tag.py", "python3 scripts/release_tag.py --dry-run",
    "python3 scripts/release_tag.py --replace-unpublished",
    "./scripts/release_tag.py", '"$(python3 scripts/select_python.py)" scripts/release_tag.py',
    "timeout 600 python3 scripts/release_tag.py", "cd scripts && python3 release_tag.py",
    "python3 -m release_tag", "python3 scripts/release_tag.py --help; python3 scripts/release_tag.py",
    "python3 scripts/upload_promotion_manifest.py --tag v3.2.0",
    "python3 scripts/upload_promotion_manifest.py --tag v3.2.0 --dry-run",
    "./scripts/upload_promotion_manifest.py --tag v3.2.0",
    "python3 -m upload_promotion_manifest",
)
AGENT_ALLOWED = (
    "git status --short", "git diff -- scripts/ui_test.sh", "scripts/dev.sh py scripts/tests/test_a.py",
    "scripts/dev.sh py scripts/tests/test_release_tag.py",
    "scripts/dev.sh py scripts/tests/test_upload_promotion_manifest.py",
    "scripts/dev.sh lint", "scripts/dev.sh check --dry-run --json", "scripts/dev.sh status",
    "scripts/dev.sh triage build/artifacts/x --json", "scripts/dev.sh regen",
    "./scripts/regenerate_project.sh --fast", "python3 -m pytest scripts/tests/test_x.py -k foo",
    "python3 scripts/qc.py report --run R --json", "build/vocello models list",
    "xcrun xcresulttool get object --path r.xcresult", "xcrun devicectl list devices",
    "cat scripts/macos_test.sh", "grep -n xcodebuild scripts/build.sh", "swift --version",
    "cat > notes.md <<'EOF'\nscripts/dev.sh build\nEOF\n", "npm --prefix website run check",
    # Known false positives: the usage text the skills send agents to, and xcodebuild's reports.
    "scripts/ui_test.sh help", "scripts/ui_test.sh --help", "scripts/ui_test.sh -h", "scripts/macos_test.sh help",
    "python3 scripts/ios_candidate_tag.py --help", "python3 scripts/release_tag.py --help",
    "python3 scripts/upload_promotion_manifest.py --help",
    "./scripts/macos_test.sh --help", "bash scripts/ios_device.sh -h", "scripts/ios_device.sh help 2>&1 | head -40",
    "scripts/dev.sh help", "scripts/dev.sh --help", "bash scripts/dev.sh check --dry-run --json",
    "scripts/dead_code_report.sh help", "./scripts/dead_code_report.sh --help",
    "xcodebuild -version", "/usr/bin/xcodebuild -version", "xcrun xcodebuild -version",
    "xcodebuild -version -sdk iphoneos", "xcodebuild -showsdks", "xcodebuild -showsdks -json",
    # Reading the roadmap stays open, and so do roadmap.py's read-only verbs and dry runs.
    "python3 scripts/roadmap.py validate", "python3 scripts/roadmap.py status", "python3 scripts/roadmap.py render --check",
    "python3 scripts/roadmap.py set RF-09 --status done --dry-run", "cat config/roadmap.json",
    "grep -n DW config/roadmap.json", "git log -p -- config/roadmap.json", "cp config/roadmap.json /tmp/copy.json",
    "python3 -c \"import json; print(json.load(open('config/roadmap.json'))['focusLock'])\"",
    "sed -n 1,20p docs/development-progress.md", "dd if=config/roadmap.json of=/tmp/x",
    "python3 scripts/roadmap.py set --help",
    "python3 -c \"import json,sys; json.dump(json.load(open('config/roadmap.json'))['focusLock'], sys.stdout)\"",
    "python3 -c \"import sys,json; d=json.load(open('config/roadmap.json')); sys.stdout.write(str(len(d)))\"",
    "source .venv/bin/activate", ". website/scripts/env.sh", "cat scripts/lib/build_cache.sh",
)
SIMULATOR_REFUSED = (
    # A command substitution runs even inside a commit message or a search pattern.
    'git commit -m "notes $(xcrun simctl boot 1234)"', 'rg "$(xcrun simctl boot 1234)" docs',
    "git commit -m \"notes `xcrun simctl boot 1234`\"",
    f"xcodebuild test -scheme VocelloiOSUI -destination 'platform=iOS {SIM},name=iPhone 17 Pro'",
    "xcrun simctl boot 1234", "xcrun simctl create test-device com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
    f"xcodebuild -scheme VocelloiOS -sdk {SDK} build", f"xcodebuild build -destination 'platform=iOS{SIM}'",
    f"swift build --triple arm64-apple-ios26.0-{SIM.lower()}", f"open -a {SIM}", f"open -g -a '{SIM}'",
    "xcrun simctl --set /tmp/devices boot 1234", f"xcodebuild -destination platform=iOS\\ {SIM},name=iPhone\\ 17",
    f"xcodebuild -destination 'platform=visionOS {SIM}'", f"open -na {SIM}",
    f"open /Applications/Xcode.app/Contents/Developer/Applications/{SIM}.app",
    "xcrun simctl bootstatus 1234 -b", "xcrun simctl spawn booted log stream",
    # Every simctl subcommand but maintenance, and real use beside a search or a message.
    *(f"xcrun simctl {sub} booted x" for sub in ("clone", "install", "launch", "openurl", "io", "push", "privacy",
                                                 "ui", "status_bar", "addmedia", "erase", "terminate", "uninstall",
                                                 "get_app_container", "getenv")),
    "xcrun simctl delete 1234", "xcrun simctl shutdown 1234", "xcrun simctl runtime add runtime.dmg",
    "rg -n 'simctl boot' scripts && xcrun simctl boot 1234", f"{COMMIT} -m note && xcodebuild -sdk {SDK} build",
    "git log --grep=x; xcrun simctl create d t", "timeout 60 xcrun simctl boot 1234",
    "bash -lc 'xcrun simctl boot 1234'", "echo `xcrun simctl boot 1234`", "eval 'xcrun simctl boot 1234'",
    "git bisect run xcrun simctl boot 1234", f"npx mcp call build_run{SIM_SUFFIX}",
    f"bash <<'EOF'\nxcodebuild -destination 'platform=iOS {SIM}'\nEOF\n",
)
SIMULATOR_ALLOWED = (
    'git commit -m "notes $(date +%F)"', "rg -n 'xcrun\\(' docs",
    "xcodebuild -scheme VocelloiOS -sdk iphoneos build", "xcrun simctl list\nnpm install",
    "xcrun simctl list devices\necho boot done", "xcrun simctl list devices | grep Booted; echo install done",
    f"gh issue list --search 'ios-{SIM.lower()} crash'", "echo open -a Preview",
    f"cat > notes.txt <<'EOF'\nxcodebuild -destination 'platform=iOS {SIM}'\nEOF\n",
    # Known false positives: search patterns, commit messages and simulator maintenance.
    "rg 'simctl boot' scripts", "rg -n 'xcrun simctl (boot|create)' docs", f"git log --grep={SDK}",
    f"git log --oneline --grep='{SDK}' -- scripts", f'grep -n "platform=iOS {SIM}" docs/reference/x.md',
    f"git grep -n 'platform=iOS {SIM}'", f'{COMMIT} -m "docs: never pass -sdk {SDK} or run xcrun simctl boot"',
    f"{COMMIT} -q -m 'subject' -m 'body: platform=iOS {SIM}'", f"{COMMIT} -F - <<'EOF'\nxcrun simctl boot 1\nEOF\n",
    "xcrun simctl list", "xcrun simctl list devices available -j", "xcrun simctl list runtimes", "xcrun simctl help",
    "xcrun simctl runtime list", "xcrun simctl runtime delete 1A2B3C4D", "xcrun simctl delete unavailable",
    "xcrun simctl shutdown all",
)


def run_all(function, commands):
    """Each command's hook result, in order; the hooks run concurrently to keep the corpus fast."""
    with ThreadPoolExecutor(max_workers=8) as pool:
        return list(zip(commands, pool.map(function, commands)))


class EditGuardTests(unittest.TestCase):
    def test_every_edit_tool_is_refused_on_generated_files(self):
        for tool in EDIT_TOOLS:
            for path in GENERATED:
                with self.subTest(tool=tool, path=path):
                    result = invoke("generated_file_guard.sh", edit(path, tool), tool_name=tool)
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn("Regenerate", result.stderr)

    def test_the_refusal_names_the_generator(self):
        result = invoke("generated_file_guard.sh", edit("docs/ROADMAP.md"))
        self.assertIn("roadmap.py render", result.stderr)
        result = invoke("generated_file_guard.sh", edit("docs/INDEX.md"))
        self.assertIn("python3 scripts/docs_index.py render", result.stderr)

    def test_relative_absolute_and_symlink_paths_resolve_to_the_same_guard(self):
        with tempfile.TemporaryDirectory(prefix="vocello hooks ") as tmp:
            root = Path(tmp).resolve()
            initialize_repo(root)
            (root / "docs").mkdir()
            (root / "website").mkdir()
            (root / "alias").symlink_to(root / "docs", target_is_directory=True)
            for path in ("../docs/ROADMAP.md", str(root / "docs/ROADMAP.md"),
                         "../alias/ROADMAP.md", "../docs/../docs/ROADMAP.md"):
                with self.subTest(path=path):
                    result = invoke("generated_file_guard.sh", edit(path), root=root, cwd=root / "website")
                    self.assertEqual(result.returncode, 2, result.stderr)

    def test_generated_files_stay_guarded_in_registered_worktrees_at_any_path(self):
        with tempfile.TemporaryDirectory(prefix="vocello linked hooks ") as tmp:
            root = Path(tmp).resolve() / "main checkout"
            initialize_repo(root)
            worktree = root.parent / "agent workspace"
            subprocess.run(["git", "-C", str(root), "worktree", "add", "-q", "-b", "worktree-agent", str(worktree)],
                           check=True)
            for path, cwd in ((str(worktree / "docs/ROADMAP.md"), root),
                              ("docs/ROADMAP.md", worktree),
                              (str(worktree / "benchmarks/runs/x.json"), root)):
                with self.subTest(path=path, cwd=cwd):
                    result = invoke("generated_file_guard.sh", edit(path), root=root, cwd=cwd)
                    self.assertEqual(result.returncode, 2, result.stderr)

    def test_case_variants_of_a_generated_path_are_the_same_file(self):
        for path in ("docs/roadmap.md", "DOCS/ROADMAP.MD", "qwenvoice.xcodeproj/project.pbxproj"):
            with self.subTest(path=path):
                self.assertEqual(invoke("generated_file_guard.sh", edit(path)).returncode, 2)

    def test_ordinary_files_with_spaces_are_allowed(self):
        for path in ("CLAUDE.md", "docs/reference/native-engineering.md", "docs/ordinary file.md",
                     "scripts/tool.py", "benchmarks/README.md"):
            for tool in EDIT_TOOLS:
                with self.subTest(tool=tool, path=path):
                    result = invoke("generated_file_guard.sh", edit(path, tool), tool_name=tool)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout, "")

    def test_project_root_fallback_works_without_an_environment_override(self):
        with tempfile.TemporaryDirectory(prefix="vocello fallback hooks ") as tmp:
            root = Path(tmp).resolve()
            initialize_repo(root)
            (root / "website").mkdir()
            hooks = fixture_hooks(root)
            environment = dict(os.environ)
            environment.pop("VOCELLO_PROJECT_ROOT", None)
            environment.pop("CLAUDE_PROJECT_DIR", None)
            for path, expected in (("../docs/ROADMAP.md", 2), ("../docs/ordinary file.md", 0)):
                payload = {"hook_event_name": "PreToolUse", "tool_name": "Write",
                           "tool_input": edit(path, "Write"), "cwd": str(root / "website")}
                result = subprocess.run(["bash", str(hooks / "generated_file_guard.sh")],
                                        input=json.dumps(payload), text=True, capture_output=True,
                                        cwd=root / "website", env=environment, timeout=20)
                self.assertEqual(result.returncode, expected, result.stderr)

    def test_uninspectable_input_fails_closed(self):
        for tool_name, tool_input in (("Edit", {}), ("Edit", {"file_path": 5}), ("Edit", {"file_path": ""}),
                                      ("Write", {"file_path": "docs/a\nb.md"}), ("Edit", {"notebook_path": "a.ipynb"}),
                                      ("NotebookEdit", {"file_path": "docs/a.ipynb"}), ("Edit", "not an object")):
            with self.subTest(tool=tool_name, value=tool_input):
                result = invoke("generated_file_guard.sh", tool_input, tool_name=tool_name)
                self.assertEqual(result.returncode, 2, result.stderr)
        # Codex splits patches into individual edits before the single-file guard.
        patch = {"command": "*** Begin Patch\n*** Update File: docs/ordinary.md\n@@\n-a\n+b\n*** End Patch\n"}
        for tool_name, tool_input in (("UnknownTool", edit("docs/ordinary.md")), ("apply_patch", patch)):
            with self.subTest(tool=tool_name):
                result = invoke("generated_file_guard.sh", tool_input, tool_name=tool_name)
                self.assertEqual(result.returncode, 2, result.stderr)
        for payload in ("not json", "[]", '"not an object"', "null"):
            with self.subTest(payload=payload):
                result = subprocess.run(["bash", str(HOOKS / "generated_file_guard.sh")], input=payload, text=True,
                                        capture_output=True, check=False, timeout=20)
                self.assertEqual(result.returncode, 2)


def invoke_agy(mode, payload, *, cwd=None, root=ROOT):
    hooks = fixture_hooks(root)
    return subprocess.run(
        ["python3", str(hooks / "agy_hook_adapter.py"), mode],
        input=json.dumps(payload), text=True, capture_output=True,
        cwd=cwd or root, timeout=20,
        env=dict(os.environ, VOCELLO_PROJECT_ROOT=str(root)),
    )


class HooksWiringTests(unittest.TestCase):
    EXPECTED_PRETOOL = {
        "run_command": "python3 ../scripts/hooks/agy_hook_adapter.py pre-command",
        "edit_file|write_file": "python3 ../scripts/hooks/agy_hook_adapter.py pre-edit",
        "call_mcp_tool": "python3 ../scripts/hooks/agy_hook_adapter.py pre-mcp",
    }

    def setUp(self):
        self.config = json.loads(HOOKS_CONFIG.read_text(encoding="utf-8"))

    def test_the_hook_matrix_is_exact_and_commands_resolve_from_agents_dir(self):
        self.assertEqual(set(self.config), {"vocello-guards"})
        spec = self.config["vocello-guards"]
        self.assertEqual(spec.get("enabled", True), True)
        for event, expected_cmd in (
            ("SessionStart", "python3 ../scripts/hooks/agy_hook_adapter.py session-start"),
            ("PostInvocation", "python3 ../scripts/hooks/agy_hook_adapter.py post-invocation"),
            ("Stop", "python3 ../scripts/hooks/agy_hook_adapter.py stop"),
        ):
            with self.subTest(event=event):
                self.assertEqual(len(spec[event]), 1)
                entry = spec[event][0]
                self.assertEqual(entry["type"], "command")
                self.assertEqual(entry["command"], expected_cmd)
                self.assertLessEqual(entry["timeout"], 15)
                parts = entry["command"].split()
                self.assertEqual(parts[0], "python3")
                resolved = (HOOKS_CONFIG.parent / parts[1]).resolve()
                self.assertEqual(resolved, (HOOKS / "agy_hook_adapter.py").resolve())
                self.assertTrue(resolved.is_file())

        seen = {}
        for group in spec["PreToolUse"]:
            matcher = group["matcher"]
            re.compile(matcher)
            self.assertEqual(len(group["hooks"]), 1)
            hook = group["hooks"][0]
            self.assertEqual(hook["type"], "command")
            self.assertLessEqual(hook["timeout"], 15)
            seen[matcher] = hook["command"]
            parts = hook["command"].split()
            self.assertEqual(parts[0], "python3")
            resolved = (HOOKS_CONFIG.parent / parts[1]).resolve()
            self.assertEqual(resolved, (HOOKS / "agy_hook_adapter.py").resolve())
            self.assertTrue(resolved.is_file())
        self.assertEqual(seen, self.EXPECTED_PRETOOL)

    def test_python_hooks_run_under_the_host_default_interpreter(self):
        # Hook commands run bare `python3`, which on macOS is often the system 3.9: a hook that
        # needs a newer interpreter fails at import and silently registers nothing.
        interpreters = {sys.executable}
        system = shutil.which("python3", path="/usr/bin:/bin")
        if system:
            interpreters.add(system)
        cases = [("agent_guard.py", {"tool_name": "Bash", "agent_id": "a", "cwd": str(ROOT),
                                     "tool_input": {"command": "scripts/dev.sh build"}}, 2),
                 ("agent_guard.py", {"tool_name": "Bash", "agent_id": "a", "cwd": str(ROOT),
                                     "tool_input": {"command": "git status"}}, 0),
                 ("agent_guard.py", {"tool_name": "Bash", "agent_id": "a", "cwd": str(ROOT),
                                     "tool_input": {"command": "scripts/ui_test.sh help && xcodebuild -version"}}, 0)]
        with tempfile.TemporaryDirectory(prefix="vocello hooks ") as tmp:
            # Release packaging checks out a detached HEAD where `commit_lint.sh` blocks pushes;
            # exercise `git push origin main` against an isolated `main` fixture repo so this test
            # stays branch-independent on tag checkouts.
            main_repo = Path(tmp).resolve() / "repo"
            initialize_repo(main_repo)
            main_hooks = fixture_hooks(main_repo)
            for interpreter in sorted(interpreters):
                for name, payload, expected in cases:
                    with self.subTest(interpreter=interpreter, hook=name, payload=payload), \
                            tempfile.TemporaryDirectory() as workers:
                        result = subprocess.run(
                            [interpreter, str(HOOKS / name)], input=json.dumps(payload), text=True,
                            capture_output=True, timeout=20,
                            env=dict(os.environ, QVOICE_WORKER_DIRECTORY=workers))
                        self.assertEqual(result.returncode, expected, result.stderr)
                        self.assertNotIn("Traceback", result.stderr)
                for mode, agy_payload, expected_decision, hook_root, hooks_dir in (
                    ("pre-command", {"toolCall": {"name": "run_command", "args": {"CommandLine": "git status"}}, "cwd": str(ROOT)}, "allow", ROOT, HOOKS),
                    ("pre-command", {"toolCall": {"name": "run_command", "args": {"CommandLine": "git switch -c smoke"}}, "cwd": str(ROOT)}, "deny", ROOT, HOOKS),
                    ("pre-command", {"toolCall": {"name": "run_command", "args": {"CommandLine": "git push origin main"}}, "cwd": str(main_repo)}, "force_ask", main_repo, main_hooks),
                    ("pre-edit", {"toolCall": {"name": "edit_file", "args": {"Path": str(ROOT / "docs/ROADMAP.md")}}, "cwd": str(ROOT)}, "deny", ROOT, HOOKS),
                    ("pre-mcp", {"toolCall": {"name": "call_mcp_tool", "args": {"ServerName": "mobilebuildmcp", "ToolName": "boot" + SIM_SUFFIX}}, "cwd": str(ROOT)}, "deny", ROOT, HOOKS),
                ):
                    with self.subTest(interpreter=interpreter, hook="agy_hook_adapter.py", mode=mode):
                        result = subprocess.run(
                            [interpreter, str(hooks_dir / "agy_hook_adapter.py"), mode],
                            input=json.dumps(agy_payload), text=True, capture_output=True, timeout=20,
                            env=dict(os.environ, VOCELLO_PROJECT_ROOT=str(hook_root)))
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertNotIn("Traceback", result.stderr)
                        self.assertEqual(json.loads(result.stdout)["decision"], expected_decision, result.stdout)
                for mode, agy_payload in (
                    ("post-invocation", {"hookEventName": "PostInvocation", "cwd": str(ROOT)}),
                    ("stop", {"hookEventName": "Stop", "terminationReason": "NO_TOOL_CALL",
                              "fullyIdle": True, "continuationActive": True, "cwd": str(ROOT)}),
                ):
                    with self.subTest(interpreter=interpreter, hook="agy_hook_adapter.py", mode=mode):
                        result = subprocess.run(
                            [interpreter, str(HOOKS / "agy_hook_adapter.py"), mode],
                            input=json.dumps(agy_payload), text=True, capture_output=True, timeout=20)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertNotIn("Traceback", result.stderr)
                        self.assertIsInstance(json.loads(result.stdout), dict)
                for mode, command, expected in (("git-policy", "git status", ""),
                                                ("simulator-policy", "rg 'simctl boot' && xcrun simctl list", ""),
                                                ("simulator-policy", "xcrun simctl boot 1234", "`simctl boot`\n")):
                    with self.subTest(interpreter=interpreter, hook="agent_hook_input.py", mode=mode, command=command):
                        payload = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": str(ROOT)}
                        result = subprocess.run([interpreter, str(HOOKS / "agent_hook_input.py"), mode],
                                                input=json.dumps(payload), text=True, capture_output=True, timeout=20)
                        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, expected, ""))

    def test_configured_pretool_hooks_allow_ask_and_deny_from_root_and_website(self):
        for cwd in (ROOT, ROOT / "website"):
            prefix = "../" if cwd.name == "website" else ""
            cases = [
                ("pre-command", {"name": "run_command", "args": {"CommandLine": "git push --force origin main"}}, "deny"),
                ("pre-command", {"name": "run_command", "args": {"CommandLine": "git push origin subagent-1"}}, "deny"),
                ("pre-command", {"name": "run_command", "args": {"CommandLine": "gh workflow run ci.yml"}}, "force_ask"),
                ("pre-command", {"name": "run_command", "args": {"CommandLine": "git restore notes.md"}}, "ask"),
                ("pre-command", {"name": "run_command", "args": {"CommandLine": "git status --short"}}, "allow"),
                ("pre-edit", {"name": "edit_file", "args": {"Path": f"{prefix}docs/ROADMAP.md"}}, "deny"),
                ("pre-edit", {"name": "write_file", "args": {"Path": f"{prefix}docs/note.md"}}, "allow"),
                ("pre-mcp", {"name": "call_mcp_tool", "args": {"ServerName": "mobilebuildmcp", "ToolName": "build" + SIM_SUFFIX}}, "deny"),
                ("pre-mcp", {"name": "call_mcp_tool", "args": {"ServerName": "cua-driver_cua-driver", "ToolName": "list_apps"}}, "allow"),
                ("pre-mcp", {"name": "call_mcp_tool", "args": {"ServerName": "mobilebuildmcp", "ToolName": "list_schemes"}}, "allow"),
            ]
            for mode, tool_call, expected in cases:
                with self.subTest(cwd=cwd, mode=mode, tool_call=tool_call):
                    result = invoke_agy(mode, {"hookEventName": "PreToolUse", "toolCall": tool_call, "cwd": str(cwd)}, cwd=cwd)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(json.loads(result.stdout)["decision"], expected, result.stdout)
        # Verify `git push origin main` asks on `main` (root and website) and denies on detached HEAD
        # regardless of whether the outer test runner checked out a branch or a release tag commit.
        with tempfile.TemporaryDirectory(prefix="vocello push hooks ") as tmp:
            repo = Path(tmp).resolve() / "repo"
            initialize_repo(repo)
            (repo / "website").mkdir()
            push_call = {"name": "run_command", "args": {"CommandLine": "git push origin main"}}
            for cwd in (repo, repo / "website"):
                with self.subTest(branch="main", cwd=cwd.name):
                    result = invoke_agy("pre-command", {"hookEventName": "PreToolUse", "toolCall": push_call, "cwd": str(cwd)}, cwd=cwd, root=repo)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(json.loads(result.stdout)["decision"], "force_ask", result.stdout)
            subprocess.run(["git", "-C", str(repo), "checkout", "-q", "--detach", "HEAD"], check=True)
            with self.subTest(branch="detached"):
                result = invoke_agy("pre-command", {"hookEventName": "PreToolUse", "toolCall": push_call, "cwd": str(repo)}, cwd=repo, root=repo)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout)["decision"], "deny", result.stdout)

    def test_session_start_adapter_returns_inject_steps(self):
        result = invoke_agy("session-start", {"hookEventName": "SessionStart", "cwd": str(ROOT)})
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        text = data["injectSteps"][0]["systemMessage"]["systemMessage"]
        self.assertIn("AGENTS.md: Start here", text)

    def test_post_invocation_reports_swift_membership_and_roadmap_drift_only_when_stale(self):
        with tempfile.TemporaryDirectory(prefix="vocello drift ") as tmp:
            root = Path(tmp).resolve() / "repo"
            initialize_repo(root)
            (root / "Sources").mkdir()
            (root / "QwenVoice.xcodeproj").mkdir()
            (root / "QwenVoice.xcodeproj/project.pbxproj").write_text("// proj\n", encoding="utf-8")
            (root / "config").mkdir()
            (root / "docs").mkdir()
            (root / "config/roadmap.json").write_text("{}\n", encoding="utf-8")
            (root / "docs/ROADMAP.md").write_text("# Roadmap\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(root), "add", "QwenVoice.xcodeproj/project.pbxproj",
                            "config/roadmap.json", "docs/ROADMAP.md"], check=True)
            subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "seed"], check=True)

            clean = invoke_agy("post-invocation", {"hookEventName": "PostInvocation", "cwd": str(root)}, root=root)
            self.assertEqual(json.loads(clean.stdout), {})

            (root / "Sources/NewFeature.swift").write_text("struct NewFeature {}\n", encoding="utf-8")
            drifted = invoke_agy("post-invocation", {"hookEventName": "PostInvocation", "cwd": str(root)}, root=root)
            msg = json.loads(drifted.stdout)["injectSteps"][0]["systemMessage"]["systemMessage"]
            self.assertIn("regenerate_project.sh --fast", msg)

            (root / "QwenVoice.xcodeproj/project.pbxproj").write_text("// updated\n", encoding="utf-8")
            synced = invoke_agy("post-invocation", {"hookEventName": "PostInvocation", "cwd": str(root)}, root=root)
            self.assertEqual(json.loads(synced.stdout), {})

            (root / "config/roadmap.json").write_text('{"items": []}\n', encoding="utf-8")
            rm_drifted = invoke_agy("post-invocation", {"hookEventName": "PostInvocation", "cwd": str(root)}, root=root)
            msg = json.loads(rm_drifted.stdout)["injectSteps"][0]["systemMessage"]["systemMessage"]
            self.assertIn("roadmap.py render", msg)

            (root / "docs/ROADMAP.md").write_text("# Updated Roadmap\n", encoding="utf-8")
            rm_synced = invoke_agy("post-invocation", {"hookEventName": "PostInvocation", "cwd": str(root)}, root=root)
            self.assertEqual(json.loads(rm_synced.stdout), {})

            worktree = root.parent / "wt-1"
            subprocess.run(["git", "-C", str(root), "worktree", "add", "-q", "-b", "subagent-1", str(worktree)], check=True)
            (worktree / "Sources").mkdir(exist_ok=True)
            (worktree / "Sources/Worker.swift").write_text("struct Worker {}\n", encoding="utf-8")
            wt_out = invoke_agy("post-invocation", {"hookEventName": "PostInvocation", "cwd": str(worktree)},
                                cwd=worktree, root=root)
            self.assertEqual(json.loads(wt_out.stdout), {})

    def test_stop_catches_staged_whitespace_once_and_never_loops(self):
        with tempfile.TemporaryDirectory(prefix="vocello stop ") as tmp:
            root = Path(tmp).resolve() / "repo"
            initialize_repo(root)
            clean_payload = {"hookEventName": "Stop", "terminationReason": "NO_TOOL_CALL",
                             "fullyIdle": True, "continuationActive": False, "cwd": str(root)}
            self.assertEqual(json.loads(invoke_agy("stop", clean_payload, root=root).stdout), {})

            (root / "notes.md").write_text("trailing   \n", encoding="utf-8")
            subprocess.run(["git", "-C", str(root), "add", "notes.md"], check=True)
            continued = json.loads(invoke_agy("stop", clean_payload, root=root).stdout)
            self.assertEqual(continued["decision"], "continue")
            self.assertIn("git diff --cached --check", continued["reason"])

            # Never loop once continuationActive is True, or on non-normal termination.
            for skip in (
                {**clean_payload, "continuationActive": True},
                {**clean_payload, "fullyIdle": False},
                {**clean_payload, "terminationReason": "USER_CANCELED"},
            ):
                with self.subTest(payload=skip):
                    self.assertEqual(json.loads(invoke_agy("stop", skip, root=root).stdout), {})

    def test_antigravity_adapter_tracks_linked_worktree_worker_leases(self):
        adapter_mod = importlib_module(HOOKS / "agy_hook_adapter.py")
        with tempfile.TemporaryDirectory(prefix="vocello leases ") as tmp:
            root = Path(tmp).resolve() / "repo"
            workers_dir = Path(tmp).resolve() / "workers"
            workers_dir.mkdir()
            initialize_repo(root)
            worktree = root.parent / "wt-worker"
            subprocess.run(["git", "-C", str(root), "worktree", "add", "-q", "-b", "subagent-worker", str(worktree)],
                           check=True)
            identity = {"pid": 99999, "started": "Fri Nov 20 12:00:00 2026"}
            from unittest.mock import patch
            with patch.dict(os.environ, {"QVOICE_WORKER_DIRECTORY": str(workers_dir)}), \
                    patch.object(adapter_mod.active_workers, "owner", return_value=identity):
                adapter_mod.handle_pre_command(
                    {"conversationId": "conv-1", "cwd": str(worktree),
                     "toolCall": {"name": "run_command", "args": {"CommandLine": "git status"}}},
                    root,
                )
                inspect_agy = lambda pid: {**identity, "pid": pid, "parent": 1,
                                           "command": "/Applications/Antigravity.app/Contents/MacOS/Antigravity"}
                snap = adapter_mod.active_workers.snapshot(base=workers_dir, inspect=inspect_agy, session="")
                self.assertEqual(snap["activeWorkers"], 1)

                # Stop while not fullyIdle keeps the worker lease active.
                adapter_mod.handle_stop(
                    {"conversationId": "conv-1", "cwd": str(worktree), "fullyIdle": False,
                     "terminationReason": "NO_TOOL_CALL"},
                    root,
                )
                snap = adapter_mod.active_workers.snapshot(base=workers_dir, inspect=inspect_agy, session="")
                self.assertEqual(snap["activeWorkers"], 1)

                # Stop with fullyIdle=True releases the worker lease.
                adapter_mod.handle_stop(
                    {"conversationId": "conv-1", "cwd": str(worktree), "fullyIdle": True,
                     "terminationReason": "NO_TOOL_CALL"},
                    root,
                )
                snap = adapter_mod.active_workers.snapshot(base=workers_dir, inspect=inspect_agy, session="")
                self.assertEqual(snap["activeWorkers"], 0)


class AgentGuardTests(unittest.TestCase):
    """Only subagent hook input carries agent_id; the lead's calls pass through untouched."""

    def guard(self, tool_input, *, tool_name="Bash", agent=True, cwd=ROOT, root=ROOT):
        payload = {"hook_event_name": "PreToolUse", "tool_name": tool_name, "tool_input": tool_input,
                   "cwd": str(cwd), **({"agent_id": "agent-1", "agent_type": "general-purpose"} if agent else {})}
        hooks = fixture_hooks(root)
        return subprocess.run(["python3", str(hooks / "agent_guard.py")], input=json.dumps(payload), text=True,
                              capture_output=True, timeout=20, cwd=cwd,
                              env=dict(os.environ, CLAUDE_PROJECT_DIR=str(root)))

    def test_agents_cannot_run_native_device_model_or_measured_work(self):
        agent = run_all(lambda command: self.guard({"command": command}), AGENT_REFUSED)
        lead = dict(run_all(lambda command: self.guard({"command": command}, agent=False), AGENT_REFUSED))
        for command, result in agent:
            with self.subTest(command=command):
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("agent guard: BLOCKED", result.stderr)
                self.assertEqual(lead[command].returncode, 0)

    def test_agents_keep_research_checks_usage_text_and_xcodebuild_reports(self):
        for command, result in run_all(lambda command: self.guard({"command": command}), AGENT_ALLOWED):
            with self.subTest(command=command):
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_agents_commit_only_in_their_own_worktree(self):
        with tempfile.TemporaryDirectory(prefix="vocello agent commits ") as tmp:
            root = Path(tmp).resolve() / "main checkout"
            initialize_repo(root)
            worktree = root / ".claude/worktrees/agent-1"
            subprocess.run(["git", "-C", str(root), "worktree", "add", "-q", "-b", "worktree-agent-1", str(worktree)],
                           check=True)
            commit = "git com" "mit -m x"
            blocked = self.guard({"command": commit}, cwd=root, root=root)
            self.assertEqual(blocked.returncode, 2, blocked.stderr)
            self.assertIn("own worktree", blocked.stderr)
            self.assertEqual(self.guard({"command": f"git -C '{root}' com" "mit -m x"}, cwd=worktree, root=root).returncode, 2)
            self.assertEqual(self.guard({"command": commit}, cwd=worktree, root=root).returncode, 0)
            self.assertEqual(self.guard({"command": commit}, cwd=root, root=root, agent=False).returncode, 0)

    def test_agents_never_edit_the_roadmap_or_checkpoint(self):
        with tempfile.TemporaryDirectory(prefix="vocello agent edits ") as tmp:
            root = Path(tmp).resolve() / "main checkout"
            initialize_repo(root)
            worktree = root / ".claude/worktrees/agent-1"
            subprocess.run(["git", "-C", str(root), "worktree", "add", "-q", "-b", "worktree-agent-1", str(worktree)],
                           check=True)
            for tool in EDIT_TOOLS:
                for path, cwd in (("config/roadmap.json", root), ("docs/development-progress.md", root),
                                  ("config/roadmap.json", worktree), (str(worktree / "docs/development-progress.md"), root)):
                    with self.subTest(tool=tool, path=path, cwd=cwd.name):
                        result = self.guard(edit(path, tool), tool_name=tool, cwd=cwd, root=root)
                        self.assertEqual(result.returncode, 2, result.stderr)
                        # Without agent_id only the main checkout is the lead's; a worktree is a side session's.
                        self.assertEqual(self.guard(edit(path, tool), tool_name=tool, cwd=cwd, root=root,
                                                    agent=False).returncode, 2 if cwd == worktree else 0)
                with self.subTest(tool=tool, path="ordinary"):
                    self.assertEqual(self.guard(edit("Sources/A.swift", tool), tool_name=tool, cwd=worktree,
                                                root=root).returncode, 0)

    def test_side_sessions_in_a_linked_worktree_follow_the_agent_rules(self):
        """A desktop app side session carries no agent_id; its worktree makes it a worker, never the lead."""
        with tempfile.TemporaryDirectory(prefix="vocello side session ") as tmp:
            root = Path(tmp).resolve() / "main checkout"
            initialize_repo(root)
            side = root / ".claude/worktrees/side-1"
            subprocess.run(["git", "-C", str(root), "worktree", "add", "-q", "-b", "claude/side-1", str(side)],
                           check=True)
            (side / "Sources").mkdir()
            for command in ("scripts/dev.sh build", "scripts/ui_test.sh ios smoke", "git push origin main",
                            "python3 scripts/roadmap.py note RF-1 x", f"git -C '{root}' com" "mit -m x"):
                with self.subTest(command=command):
                    result = self.guard({"command": command}, agent=False, cwd=side, root=root)
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn("agent guard: BLOCKED", result.stderr)
                    lead = self.guard({"command": command}, agent=False, cwd=root, root=root)
                    self.assertEqual(lead.returncode, 0, lead.stderr)
            for command in ("git com" "mit -m x", "scripts/dev.sh py scripts/tests/test_x.py", "git status"):
                with self.subTest(allowed=command):
                    self.assertEqual(self.guard({"command": command}, agent=False, cwd=side, root=root).returncode, 0)
            roadmap = self.guard(edit("config/roadmap.json"), tool_name="Edit", agent=False, cwd=side, root=root)
            self.assertEqual(roadmap.returncode, 2, roadmap.stderr)
            self.assertEqual(self.guard(edit("Sources/A.swift"), tool_name="Edit", agent=False, cwd=side,
                                        root=root).returncode, 0)


class AgentPolicyTests(unittest.TestCase):
    """`agent_policy.py` decides; the Claude adapter only reports the decision."""

    def setUp(self):
        self.policy = importlib_module(HOOKS / "agent_policy.py")

    def cmd(self, command: str) -> str:
        return self.policy.command_policy_decision(command)[0]

    def mcp(self, server: str, tool: str, arguments: dict | None = None, *, worker: bool = False) -> str:
        return self.policy.connector_policy(f"mcp__{server}__{tool}", arguments or {}, worker)[0]

    def test_pushes_ask_and_releases_and_credentials_are_denied(self):
        self.assertEqual(self.cmd("git push"), "ask")
        self.assertEqual(self.cmd("git push origin main"), "ask")
        for denied in ("scripts/release.sh", "./scripts/release.sh --tag v3.1.0", "bash scripts/release.sh",
                       "sudo scripts/release.sh", "git push origin main && scripts/release.sh",
                       "gh release create v3.1.0", "gh release upload v3.1.0 a.dmg", "hf auth token"):
            with self.subTest(denied=denied):
                self.assertEqual(self.cmd(denied), "deny")
        self.assertEqual(self.cmd("sudo echo hi"), "ask")
        self.assertEqual(self.cmd("python3 scripts/ios_candidate_tag.py"), "ask")
        self.assertEqual(self.cmd("python3 scripts/release_tag.py"), "ask")
        self.assertEqual(self.cmd("python3 scripts/release_tag.py --replace-unpublished"), "ask")
        self.assertEqual(self.cmd("python3 scripts/upload_promotion_manifest.py --tag v3.2.0"), "ask")
        for allowed in ("python3 scripts/ios_candidate_tag.py --dry-run", "python3 scripts/ios_candidate_tag.py --help",
                        "python3 scripts/release_tag.py --dry-run",
                        "python3 scripts/release_tag.py --dry-run --replace-unpublished",
                        "python3 scripts/release_tag.py --help",
                        "python3 scripts/upload_promotion_manifest.py --tag v3.2.0 --dry-run",
                        "python3 scripts/upload_promotion_manifest.py --help",
                        "scripts/dev.sh check", "git status --short", "git stash list"):
            with self.subTest(allowed=allowed):
                self.assertEqual(self.cmd(allowed), "allow")

    def test_authorization_bound_commands_ask(self):
        for command in (
            "scripts/macos_test.sh models install", "scripts/macos_test.sh --lead-only models install",
            "scripts/macos_test.sh models ensure",
            "scripts/ui_test.sh macos model-download", "scripts/clean_build_caches.sh --cache macos",
            "scripts/install_pinned_tools.sh", "git restore notes.md", "git checkout -- notes.md",
            "brew install ripgrep", "npm --prefix website install", "swift package update",
        ):
            with self.subTest(ask=command):
                self.assertEqual(self.cmd(command), "ask")
        for command in (
            "npm --prefix website ci", "npx playwright install chromium", "scripts/ui_test.sh macos smoke",
            "scripts/ios_device.sh --lead-only bench --no-publish",
            "python3 scripts/publish_benchmark_history.py",
            "python3 scripts/benchmark_history.py record a.json",
            "python3 scripts/ios_candidate_tag.py",
            "gh workflow run ci.yml", "gh pr create --title x", "gh issue create --title x",
            "gh api -X POST repos/o/r/issues", "gh api --method DELETE repos/o/r/issues/1",
            "git branch -D worktree-old", "git worktree remove --force /tmp/w", "git reset --hard HEAD",
            "git clean -fd", "git config --global user.name x",
            "vercel deploy", "asc apps list", "defaults write com.qwenvoice.app foo bar",
            "xcode-select -s /Applications/Xcode.app",
        ):
            with self.subTest(ask=command):
                self.assertEqual(self.cmd(command), "ask")
        for command in ("git restore --staged notes.md", "scripts/ui_test.sh help", "scripts/ui_test.sh macos --help",
                        "scripts/ios_device.sh connection", "npm --prefix website run ci", "scripts/macos_test.sh help"):
            with self.subTest(allowed=command):
                self.assertEqual(self.cmd(command), "allow")
        # Precedence: the strictest command in the line decides.
        self.assertEqual(self.cmd("git restore a && git push origin main"), "ask")
        self.assertEqual(self.cmd("git push origin main && scripts/release.sh"), "deny")

    def test_the_failure_issue_script_asks_including_normalized_spellings(self):
        arguments = "--label nightly --title 'Nightly lane failing' --heading 'Nightly run failed'"
        for command in (
            f"python3 scripts/ci/failure_issue.py {arguments}",
            f"python3 scripts/ci/./failure_issue.py {arguments}",
            f'"$(python3 scripts/select_python.py)" scripts/ci/failure_issue.py {arguments}',
            f"./scripts/ci/failure_issue.py {arguments}",
            f"RESULTS='{{}}' RUN_URL=x python3 scripts/ci/failure_issue.py {arguments}",
        ):
            with self.subTest(command=command):
                self.assertEqual(self.cmd(command), "ask")
        for command in ("python3 scripts/ci/classify_changes.py --base origin/main",
                        "python3 scripts/ci/summarize_test_failures.py build/x",
                        "cat scripts/ci/failure_issue.py"):
            with self.subTest(allowed=command):
                self.assertEqual(self.cmd(command), "allow")

    def test_hugging_face_reads_allow_writes_ask_and_token_denies(self):
        for command in ("hf version", "hf auth whoami", "hf models info Qwen/Qwen3-ForcedAligner-0.6B",
                        "hf models card nvidia/parakeet-tdt-0.6b-v3", "hf datasets info owner/corpus",
                        "hf papers read 2609.16989", "hf cache ls", "hf cache verify owner/model"):
            with self.subTest(read=command):
                self.assertEqual(self.cmd(command), "allow")
        self.assertEqual(self.cmd("hf download owner/model"), "ask")
        self.assertEqual(self.cmd("huggingface-cli download owner/model"), "ask")
        for command in ("hf upload owner/model .", "hf repos create owner/model",
                        "hf cp ./a hf://owner/model/a", "hf sync ./a hf://buckets/o/b",
                        "hf jobs run python:3.12 python -c 1", "hf endpoints deploy x",
                        "hf spaces restart owner/space", "hf collections create Vocello",
                        "hf discussions comment owner/model 1", "hf auth login",
                        "hf cache rm model/owner/model", "hf skills add owner/skill", "hf update",
                        "huggingface-cli upload owner/model ."):
            with self.subTest(write=command):
                self.assertEqual(self.cmd(command), "ask")
        self.assertEqual(self.cmd("hf auth token"), "deny")
        for tool in ("hf_fs", "hub_repo_search", "hub_repo_details", "hf_whoami", "hf_job_get", "hf_sandbox_status"):
            self.assertEqual(self.mcp("huggingface", tool), "allow")
        for tool in ("dynamic_space", "gr1_z_image_turbo_generate", "hf_repo_write_files", "hf_job_run",
                     "hf_sandbox_exec", "hf_sandbox_fs_write", "hf_space_invoke"):
            self.assertEqual(self.mcp("huggingface", tool), "ask")

    def test_connectors_keep_builds_devices_and_remote_writes_out_of_reach(self):
        for tool in (f"boot{SIM_SUFFIX}", f"build{SIM_SUFFIX}", f"build_run{SIM_SUFFIX}",
                     f"test{SIM_SUFFIX}", f"list{SIM_SUFFIX}s", f"record{SIM_SUFFIX}_video",
                     f"get{SIM_SUFFIX}_app_path", f"install_app{SIM_SUFFIX}",
                     f"launch_app{SIM_SUFFIX}", f"open{SIM_SUFFIX}", f"stop_app{SIM_SUFFIX}",
                     "screenshot", "snapshot_ui", "clean", "tap", "build_macos", "test_device"):
            with self.subTest(denied_mobilebuild=tool):
                self.assertEqual(self.mcp("mobilebuildmcp", tool), "deny")
        self.assertEqual(self.mcp("mobilebuildmcp", "session_set_defaults", {"persist": True}), "deny")
        self.assertEqual(self.mcp("mobilebuildmcp", "session_set_defaults", {"persist": False}), "allow")
        for tool in ("list_schemes", "discover_projs", "show_build_settings",
                     "get_coverage_report", "session_show_defaults"):
            with self.subTest(allowed_mobilebuild=tool):
                self.assertEqual(self.mcp("mobilebuildmcp", tool), "allow")
        for tool in ("list_apps", "click", "get_desktop_state", "browser_navigate"):
            with self.subTest(allowed_lead_cua=tool):
                self.assertEqual(self.mcp("computer-use", tool), "allow")
        self.assertEqual(self.mcp("computer-use", "app_click", {"app": "com.apple.TextEdit"}), "allow")
        for app in ({"app": "com.qwenvoice.app"}, {"apps": ["iPhone Mirroring"]}, {"actions": [{"app": "Vocello"}]}):
            with self.subTest(denied_app=app):
                self.assertEqual(self.mcp("computer-use", "app_batch", app), "deny")
        self.assertEqual(self.mcp("computer-use", "list_apps", worker=True), "deny")
        self.assertEqual(self.mcp("axiom", "axiom_xcui_tap"), "deny")
        for agent in (f"{SIM.lower()}-tester", "test-runner", "test-debugger"):
            self.assertEqual(self.mcp("axiom", "axiom_get_agent", {"name": agent}), "deny")
        self.assertEqual(self.mcp("axiom", "axiom_xcsym_crash"), "allow")
        for tool in ("axiom_xcprof_record", "axiom_xclog_launch"):
            self.assertEqual(self.mcp("plugin_axiom_axiom", tool), "deny")
        for tool in ("BuildProject", "RunAllTests", "RunSomeTests", "RunProject", "RunCodeSnippet", "RenderPreview",
                     "DeviceInteractionStartSession", "InvokeDebuggerCommand", "UpdateTargetBuildSetting", "XcodeRM"):
            with self.subTest(denied_xcode=tool):
                self.assertEqual(self.mcp("xcode", tool), "deny")
        for tool in ("DocumentationSearch", "GetBuildLog", "XcodeListSchemes", "XcodeOpenWorkspace"):
            with self.subTest(allowed_xcode=tool):
                self.assertEqual(self.mcp("xcode", tool), "allow")
        self.assertEqual(self.mcp(f"Claude_Code_iOS_{SIM}", "control"), "deny")
        self.assertEqual(self.mcp("sosumi", "searchAppleDocumentation"), "allow")
        for tool in ("analyzeMemgraph", "findCycles", "analyzeTimeProfile", "inspectTrace",
                     "summarizeTrace", "swiftGetSymbolDefinition", "swiftSearchPattern", "logShow"):
            with self.subTest(allowed_memorydetective=tool):
                self.assertEqual(self.mcp("memorydetective", tool), "allow")
        for tool in ("bootAndLaunchForLeakInvestigation", "detectLeaksInXCUITest", "detectLeaksInXCTest",
                     "verifyFix", "recordTimeProfile", "captureMemgraph", "captureScenarioState",
                     "recordViaInstrumentsApp", "cleanupTraces"):
            with self.subTest(denied_memorydetective=tool):
                self.assertEqual(self.mcp("memorydetective", tool), "deny")
        for tool in ("list_deployments", "get_runtime_logs", "get_runtime_errors",
                     "search_vercel_documentation", "web_fetch_vercel_url", "open_deployments"):
            with self.subTest(allowed_vercel_mcp=tool):
                self.assertEqual(self.mcp("vercel", tool), "allow")
        for tool in ("create_deployment", "request_promote", "request_rollback", "buy_domain",
                     "update_project", "delete_sandbox", "run_session_command", "get_or_create_drive"):
            with self.subTest(ask_vercel=tool):
                self.assertEqual(self.mcp("vercel", tool), "ask")
        for tool in ("list_runtimes", "list_sessions", "get_subscription"):
            with self.subTest(allowed_colab=tool):
                self.assertEqual(self.mcp("colab", tool), "allow")
        for tool in ("create_runtime", "create_session", "execute_code", "delete_runtime"):
            with self.subTest(ask_colab=tool):
                self.assertEqual(self.mcp("colab", tool), "ask")
        uuid = "0f1e2d3c-4b5a-4697-8877-665544332211"
        for server, tool, lead, worker in (
            (uuid, "create_deployment", "ask", "deny"), (uuid, "get_or_create_drive", "ask", "deny"),
            (uuid, "list_deployments", "allow", "allow"), (uuid, "query-docs", "allow", "allow"),
            (uuid, "create_draft", "ask", "deny"), ("colab", "execute_code", "ask", "deny"),
            ("huggingface", "hf_jobs", "ask", "deny"), ("huggingface", "hf_fs", "allow", "allow"),
        ):
            with self.subTest(connector=tool):
                self.assertEqual(self.mcp(server, tool), lead)
                self.assertEqual(self.mcp(server, tool, worker=True), worker)


# The GitHub connector's tools (True: writes).
GITHUB_CONNECTOR_TOOLS = {
    **dict.fromkeys(("add_comment_to_pending_review", "add_issue_comment", "add_reply_to_pull_request_comment",
                     "create_branch", "create_or_update_file", "create_pull_request", "create_repository",
                     "delete_file", "fork_repository", "issue_write", "merge_pull_request",
                     "pull_request_review_write", "push_files", "request_copilot_review", "sub_issue_write",
                     "update_issue_comment", "update_pull_request", "update_pull_request_branch"), True),
    **dict.fromkeys(("get_commit", "get_file_contents", "get_label", "get_latest_release", "get_me",
                     "get_release_by_tag", "get_tag", "get_team_members", "get_teams", "issue_read",
                     "list_branches", "list_commits", "list_issue_fields", "list_issue_types", "list_issues",
                     "list_pull_requests", "list_releases", "list_repository_collaborators", "list_tags",
                     "pull_request_read", "run_secret_scanning", "search_code", "search_commits", "search_issues",
                     "search_pull_requests", "search_repositories", "search_users"), False),
}
GITHUB_SERVERS = ("mcp__0f1e2d3c-4b5a-4697-8877-665544332211__", "mcp__github__")


class ConnectorWriteGuardTests(unittest.TestCase):
    """BKL-62: a GitHub connector write triggers force_ask or deny whatever the connector's server name."""

    def setUp(self):
        self.policy = importlib_module(HOOKS / "agent_policy.py")
        self.guard_mod = importlib_module(HOOKS / "connector_write_guard.py")

    def test_connector_writes_classified_under_any_server_name_and_reads_pass(self):
        for server in GITHUB_SERVERS:
            for tool, write in GITHUB_CONNECTOR_TOOLS.items():
                name = server + tool
                with self.subTest(tool=name):
                    self.assertEqual(self.guard_mod.github_write(name), tool if write else "")

    def test_other_servers_and_non_mcp_names_pass(self):
        for name in ("mcp__1a2b3c4d-0000-4000-8000-000000000001__create_draft", "mcp__drive__create_file",
                     "mcp__ccd_sidebar__create_group", "mcp__computer-use__request_access",
                     "mcp__plugin_huggingface-skills_huggingface-skills__hf_fs", "push_files", "mcp__push_files"):
            with self.subTest(tool=name):
                self.assertEqual(self.guard_mod.github_write(name), "")

    def test_github_writes_ask_the_lead_and_are_refused_to_agents(self):
        for server in GITHUB_SERVERS:
            for tool, write in GITHUB_CONNECTOR_TOOLS.items():
                with self.subTest(server=server, tool=tool):
                    self.assertEqual(self.policy.connector_policy(server + tool, {}, False)[0], "ask" if write else "allow")
                    self.assertEqual(self.policy.connector_policy(server + tool, {}, True)[0], "deny" if write else "allow")
            for tool in ("update_ref", "rerun_workflow_job", "update_issue_status"):
                self.assertEqual(self.policy.connector_policy(server + tool, {}, False)[0], "ask")


class PolicyGuardTests(unittest.TestCase):
    def guard(self, command: str):
        return invoke("policy_guard.sh", {"command": command}, tool_name="Bash")

    def test_linked_worktree_cache_paths_resolve_against_the_actual_checkout(self):
        with tempfile.TemporaryDirectory(prefix="vocello cache hooks ") as tmp:
            root = Path(tmp).resolve() / "main checkout"
            initialize_repo(root)
            agent = root.parent / "agent workspace"
            subprocess.run(["git", "-C", str(root), "worktree", "add", "-q", "-b", "worktree-cache", str(agent)], check=True)
            for command in ("rm -rf build/cache", "rm -rf build", f'rm -rf "{agent}/build/cache"'):
                with self.subTest(command=command):
                    result = invoke("policy_guard.sh", {"command": command}, tool_name="Bash", root=root, cwd=agent)
                    self.assertEqual(result.returncode, 2, result.stderr)
            result = invoke("policy_guard.sh", {"command": f'rm -rf "{agent}/build/cache"'},
                            tool_name="Bash", root=root, cwd=root)
            self.assertEqual(result.returncode, 2, result.stderr)
            result = invoke("policy_guard.sh", {"command": "rm -rf build/scratch/probe"},
                            tool_name="Bash", root=root, cwd=agent)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_branch_creation_is_refused_in_every_checkout(self):
        # Agent worktrees and their branches come from Claude Code itself, never a shell command.
        with tempfile.TemporaryDirectory(prefix="vocello branch hooks ") as tmp:
            root = Path(tmp).resolve() / "main checkout"
            initialize_repo(root)
            agent = root.parent / "detached agent"
            subprocess.run(["git", "-C", str(root), "worktree", "add", "-q", "--detach", str(agent), "HEAD"], check=True)
            for command in ("git switch -c codex/scoped", "git switch -c worktree-x", "git switch -c worktree-x HEAD",
                            "git switch -c topic", "git switch -C worktree-x", "git checkout -b worktree-x",
                            "git worktree add ../another", "git branch worktree-x"):
                for cwd in (agent, root):
                    with self.subTest(command=command, cwd=cwd.name):
                        result = invoke("policy_guard.sh", {"command": command}, tool_name="Bash", root=root, cwd=cwd)
                        self.assertEqual(result.returncode, 2, result.stderr)

    def test_ordinary_commands_are_allowed_quickly(self):
        for command in (
            "git status --short --branch",
            "scripts/dev.sh check",
            "xcodebuild -project QwenVoice.xcodeproj -scheme QwenVoice -destination 'platform=macOS,arch=arm64' build",
            "git push",
            "git branch --show-current",
            "git branch -a",
            "rm -rf build/scratch/transient/probe",
            "cat QwenVoice.xcodeproj/project.pbxproj | head",
            "xcrun devicectl list devices",
        ):
            with self.subTest(command=command):
                result = self.guard(command)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_unsupported_destinations_are_blocked_in_every_spelling(self):
        for command, result in run_all(self.guard, SIMULATOR_REFUSED):
            with self.subTest(command=command):
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("Physical iPhone only", result.stderr)

    def test_searches_messages_prose_and_maintenance_are_not_destinations(self):
        # Each simple command is judged on its own words: a pattern never reaches across a line or a
        # separator, and a search pattern, a commit message or a heredoc body is text, not use.
        for command, result in run_all(self.guard, SIMULATOR_ALLOWED):
            with self.subTest(command=command):
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_whole_cache_deletion_is_blocked_in_every_spelling(self):
        for command in ("rm -r -f build", "rm --recursive --force build", 'rm -rf "build"', "rm -rf build/*",
                        "rm -rf ./build/.", 'rm -rf "$PWD/build"', "rm -fr tmp build/cache", "sudo rm -rf build",
                        "find build -delete", "find ./build/cache -type f -delete",
                        "ls && rm -rf build/cache/xcode"):
            with self.subTest(command=command):
                result = self.guard(command)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("clean_build_caches.sh", result.stderr)
        for command in ("rm -rf tmp && ls build", "rm build/notes.txt", "rm -rf build/artifacts/old-run",
                        "find build -name '*.log'", "rm -rf rebuild"):
            with self.subTest(command=command):
                self.assertEqual(self.guard(command).returncode, 0)

    def test_build_output_paths_are_resolved_not_matched_as_text(self):
        root = str(ROOT)
        for command in (f'rm -rf "{root}/build"', 'rm -rf "$VOCELLO_PROJECT_ROOT/build"',
                        'rm -rf "$CLAUDE_PROJECT_DIR/build"', 'rm -rf "${CLAUDE_PROJECT_DIR}/build/cache"',
                        "rm -rf ../Vocello/build"
                        if ROOT.name == "Vocello" else "rm -rf ./build", "cd build && rm -rf cache",
                        "cd build && rm -rf ./cache/xcode", "rm -rf build/c*", "rm -rf build/{cache,artifacts}",
                        "rm -rf build//cache", "rm -rf build/artifacts/../cache", "bash -c 'rm -rf build'",
                        "find build -exec rm -rf {} +", "find build/cache -type f -exec rm {} \\;",
                        "mv build /tmp/gone", "/bin/rm -rf build"):
            with self.subTest(command=command):
                result = self.guard(command)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("clean_build_caches.sh", result.stderr)
        heredoc_note = "bash scripts/x.sh <<'EOF'\nnote: never rm -rf build\nEOF\n"
        message = "git com" "mit -m 'note\n\nfind build -delete\n'"
        for command in ("cd website && rm -rf build", "git log --grep='rm -rf build/cache'",
                        "rm -rf build/cache-old-notes.txt", "find build -name '*.log' -newer x -delete",
                        "find build -type d -empty -delete", 'rm -rf "$TMPDIR/build"', heredoc_note, message,
                        "python3 - <<'EOF'\nimport shutil  # rm -rf build\nEOF\n"):
            with self.subTest(command=command):
                self.assertEqual(self.guard(command).returncode, 0)

    def test_whole_cache_deletion_is_blocked_but_scratch_is_not(self):
        for command in ("rm -rf build/cache", "rm -rf build/cache/xcode/macos", "rm -rf build", "rm -Rf ./build/"):
            with self.subTest(command=command):
                result = self.guard(command)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("clean_build_caches.sh", result.stderr)
        self.assertEqual(self.guard("rm -rf build/scratch/derived-data/foundation").returncode, 0)

    def test_force_push_and_branching_are_blocked(self):
        for command in (
            "git push --force origin main",
            "git push -f",
            "git push origin +main",
            "git checkout -b experiment",
            "git switch -c topic",
            "git switch --create topic",
            "git worktree add ../wt",
            "git worktree add wt/x -b worktree-x",
            "git branch feature/x",
            "git checkout -B experiment",
            "git switch -C topic",
            "git switch --force-create topic",
            "git update-ref refs/heads/main HEAD",
        ):
            with self.subTest(command=command):
                result = self.guard(command)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("only published branch", result.stderr)

    def test_only_main_is_pushed(self):
        for command in ("git push origin worktree-agent-1", "git push origin HEAD", "git push origin HEAD:main",
                        "git push --all", "git push --mirror", "git push --tags", "git push origin --delete main",
                        "git push origin :main", "git push -u origin topic", "git push origin main topic",
                        "git push origin v3.0.0", "git -C wt/a push origin worktree-a",
                        "git status && git push origin topic",
                        # BKL-63: main goes only to origin, never another remote, a URL or a path.
                        "git push upstream main", "git push https://example.invalid/r.git main",
                        "git push git@example.invalid:o/r.git main", "git push ../other main",
                        "git push --repo=https://example.invalid/r.git main", "git push --repo upstream main",
                        "git push upstream", '"$G" push origin topic', "G=git; $G push upstream main"):
            with self.subTest(command=command):
                result = self.guard(command)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("only main is ever pushed", result.stderr)
        for command in ("git push", "git push origin", "git push origin main", "git push -q origin main",
                        "git push origin main:main", "git push --repo=origin main", "git -C . push origin main"):
            with self.subTest(command=command):
                self.assertEqual(self.guard(command).returncode, 0)

    def test_git_spellings_do_not_bypass_the_main_only_rules(self):
        push = "pu" "sh"
        for command in (
            f"git -C . {push} --force origin main", f"git -c x=y {push} -f origin main",
            f"git {push} origin main -vf", f"git {push} -qf origin main",
            f"git --git-dir .git {push} origin topic", f"git -c alias.p={push} p origin topic",
            f"git -c remote.origin.{push}=refs/heads/topic:refs/heads/topic {push}",
            f"bash -c 'git {push} origin topic'", f"echo `git {push} origin topic`",
            f"echo $(git {push} origin topic)", f"(cd .. && git {push} origin topic)",
            "git -C . checkout -b topic", "git -c a=b switch -c topic",
            "git -C . update-ref refs/heads/main HEAD", "git branch -f main abc1234",
            "git branch -m topic main", "git checkout --orphan x", "git switch --orphan x",
            "git worktree move wt/a ../a",
            "git worktree remove wt/x --force", "git branch -d worktree-x --force",
            # abbreviated long options, flag clusters and --track
            f"git {push} --mirr origin", f"git {push} --al origin", f"git {push} --ta origin",
            f"git {push} --set-up origin main", "git checkout -qb x", "git checkout --track origin/topic",
            "git switch --cre x", "git branch --sort=refname x",
            # a command after a heredoc opener, wrappers, shells and substitutions
            f"cat <<EOF && git {push} origin topic\nbody\nEOF", f"timeout 60 git {push} origin topic",
            f"if true; then git {push} origin topic; fi", f"{{ git {push} origin topic; }}",
            f"bash -lc 'git {push} origin topic'", f"sh <<EOF\ngit {push} origin topic\nEOF",
            f"git status \"$(git {push} origin topic)\"", f"git \\\n {push} origin topic",
            # configuration that changes what git runs or publishes, and other ref writers
            f"git config remote.origin.mirror true && git {push}", "git config alias.x status",
            "git -calias.x=status x", "git --config-env alias.x=VAR x",
            f"GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.x GIT_CONFIG_VALUE_0={push} git x origin topic",
            "git send-pack https://example.invalid/r.git topic", "git fetch . main:x", "git tag v9",
            # BKL-63: a variable holding git, a computed subcommand, and config that makes a pull rebase
            f"G=git; $G {push} --force origin main", f"export GIT=/usr/bin/git; $GIT {push} origin topic",
            f"$GIT {push} -f origin main", f"${{GIT:-git}} {push} origin topic", f"$X {push} origin topic",
            f"git `echo {push}` origin topic", "git config pull.rebase true", "git -c pull.rebase=true pull",
            "git config branch.main.rebase true",
            # BKL-63 review: retargeting a remote, push config, upstreams on another remote, git
            # environment after a wrapper word, dashed git binaries and a clustered pull -r
            "git remote set-url origin https://example.invalid/r.git",
            "git remote set-url --push origin https://example.invalid/r.git",
            "git remote add fork https://example.invalid/r.git", "git remote rename origin old",
            "git remote rm origin", "git config remote.pushDefault fork",
            "git config branch.main.pushRemote fork", "git config branch.main.remote fork",
            "git branch -u fork/main", "git branch --set-upstream-to=fork/main",
            f"timeout 60 env GIT_DIR=/other/.git git {push} origin main",
            f"GIT_DIR=/other/.git git {push} origin main", f"git --git-dir=/other/.git {push} origin main",
            "env -i GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.url "
            f"GIT_CONFIG_VALUE_0=https://example.invalid git {push} origin main",
            f'"$(git --exec-path)/git-{push}" --force origin main', "/opt/homebrew/bin/git-filter-repo --force",
            "git-rebase -i HEAD~3", "git pull -qr", "git pull -vr",
            # the re-review: a git variable exported after a plain assignment, env -S, and section
            # renames that drop origin
            f"GIT_DIR=/tmp/o/.git; export GIT_DIR; git {push} origin main",
            f"declare -x GIT_DIR=/tmp/o/.git; git {push} origin main",
            f"set -a; GIT_DIR=/tmp/o/.git; git {push} origin main",
            f'env -S "git {push} --force origin main"', f"env --split-string='git {push} --force origin main'",
            f"xargs git-{push} --force origin main",
            "git config --rename-section remote.origin remote.old", "git config --remove-section remote.origin",
            # the second re-review: a dashed binary after a wrapper and its arguments, and env -S
            # after an option that takes a value
            "timeout 60 git-filter-repo --force", "nice -n 5 git-filter-repo --force",
            f"env -i git-{push} --force origin main", f"sudo -u me git-{push} --force origin main",
            f"xargs -n1 git-{push} --force origin main", "timeout 60 /opt/homebrew/bin/git-filter-repo --force",
            f"env -u HOME -S 'git {push} --force origin main'", f"env -C /tmp -S 'git {push} --force origin main'",
            f"local -x GIT_DIR=/tmp/o/.git; git {push} origin main",
            # the third re-review: arch and stdbuf are wrappers, and env's short clusters
            f"arch -arm64 env GIT_DIR=/o/.git git {push} origin main",
            f"stdbuf -oL env GIT_DIR=/o/.git git {push} origin main", "arch -arm64 git-filter-repo --force",
            f"env -iu HOME -S 'git {push} --force origin main'", f"env -uUSER -S 'git {push} --force origin main'",
        ):
            with self.subTest(command=command):
                result = self.guard(command)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("only published branch", result.stderr)
        for command in (f"git {push} origin main 2>&1 | tail -5", f"git {push} origin main >/dev/null",
                        f"git {push} 2>&1", "git branch --list 'worktree-*'", "git branch -D worktree-x",
                        "git worktree remove --force wt/x", "git branch --contains abc1234",
                        f"git {push} origin main && git status", "git -C website status",
                        "git fetch origin", "git fetch origin main:refs/remotes/origin/main", "git tag -l",
                        "git config --get alias.x", "git branch --sort=refname", f"grep -rn {push} scripts",
                        "git remote -v", "git remote get-url origin", "git remote show origin",
                        "git branch -u origin/main", "git config --get remote.origin.url", "git pull --ff-only",
                        "timeout 60 git status", f'grep -rn "git-{push}" .github', "grep -rn git-rebase docs",
                        "rg git-filter-branch", "which git-filter-repo", f"man git-{push}",
                        "env FOO=1 scripts/dev.sh status", "git config --list",
                        f"grep -rn 'GIT_DIR=' scripts/hooks; git {push} origin main",
                        f"rg 'GIT_CONFIG_COUNT=' scripts && git {push} origin main",
                        "ls /opt/homebrew/bin/git-filter-repo", "xargs grep -n foo", "nice -n 5 scripts/dev.sh check",
                        "git ls-files | xargs -r grep -n git-rebase", "xargs -0 grep -l git-stash",
                        f"xargs -r grep -n git-{push}", "arch -arm64 scripts/dev.sh build",
                        f"git commit -F - <<'EOF'\nmention git {push} origin topic\nEOF"):
            with self.subTest(command=command):
                self.assertEqual(self.guard(command).returncode, 0, self.guard(command).stderr)

    def test_lead_integration_commands_are_allowed(self):
        commit = "git com" "mit"
        for command, result in run_all(self.guard, (
                "git merge --ff-only worktree-agent-1", "git merge --ff-only origin/main", "git cherry-pick abc1234",
                "git cherry-pick -n abc1234", "git cherry-pick --abort", "git branch -d worktree-agent-1",
                "git branch -D worktree-agent-1", "git worktree remove .claude/worktrees/agent-1",
                "git worktree list --porcelain", "git worktree prune", "git push origin main",
                f"{commit} -F - <<'EOF'\nsubject\n\nnever git {'com' 'mit'} --amend or git rebase -i\nEOF\n",
                f"{commit} -C abc1234 --trailer 'Reviewed-by: vocello-swift-review'",
                f'{commit} -m "fix: --amend is refused"', f"{commit} -qm --fixup",
                # Unstaging and resetting to HEAD move no branch; `git reset --hard` still asks (a rule).
                "git reset", "git reset -q", "git reset HEAD", "git reset --hard", "git reset --hard HEAD",
                "git reset -- scripts/x.py", "git reset HEAD -- scripts/x.py", "git reset scripts/hooks/git_commands.py",
                "git reset -p", "git reset --merge", "git reset abc1234 -- scripts/x.py",
                "git rebase --abort", "git rebase --quit", "git rebase --help", "git pull --ff-only",
                "git pull --no-rebase", "git pull --rebase=false", "git log --grep=rebase", 'rg -n "git rebase" docs',
                # BKL-63: single-quoted backticks and $() are literal text in POSIX shells, not command substitutions.
                f"{commit} -m 'fix: block `git rebase` in hook'",
                f"{commit} -m 'docs: never run `$(git push --force)` in scripts'",
                "git config --get pull.rebase", "$EDITOR notes.md", "$PYTHON -m pytest -q", "echo $G push")):
            with self.subTest(command=command):
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_local_history_rewrites_are_refused(self):
        # BKL-63 (audit G-3): amend, rebase, a reset onto another commit and filter-branch passed every hook.
        commit = "com" "mit"
        refused = (
            f"git {commit} --amend --no-edit", f"git {commit} --amend -m x", f"git {commit} -q --am --no-edit",
            f"git -C . {commit} --amend", f"git {commit} --fixup HEAD~2", f"git {commit} --fixup=amend:HEAD~1",
            f"git {commit} --squash=abc1234 -m x", f"bash -lc 'git {commit} --amend --no-edit'",
            "git rebase -i HEAD~3", "git rebase main", "git rebase --autosquash -i origin/main", "git rebase --continue",
            "git -c rebase.autoSquash=true rebase -i HEAD~2", "git pull --rebase", "git pull -r origin main",
            "git pull --rebase=merges", "git reset --soft HEAD~1", "git reset --mixed HEAD~1", "git reset HEAD~1",
            "git reset HEAD^", "git reset abc1234", "git reset --hard origin/main", "git reset --hard HEAD~2",
            "git reset --keep HEAD^", "git reset -q HEAD~1 --", "git filter-branch --tree-filter x HEAD",
            "git filter-repo --path x", f"G=git; $G {commit} --amend", "git status && git reset --soft HEAD~1",
            # Double-quoted backticks and $() DO execute in POSIX shells and remain blocked.
            f'{commit} -m "notes `git rebase -i HEAD~2`"',
            f'{commit} -m "notes $(git rebase -i HEAD~2)"',
        )
        for command, result in run_all(self.guard, refused):
            with self.subTest(command=command):
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("preserve prior commits", result.stderr)
                self.assertIn("git cherry-pick or git merge --ff-only", result.stderr)

    def test_shell_writes_to_pbxproj_are_blocked(self):
        for command in (
            "sed -i '' 's/a/b/' QwenVoice.xcodeproj/project.pbxproj",
            "echo x >> QwenVoice.xcodeproj/project.pbxproj",
            "cat patch | tee QwenVoice.xcodeproj/project.pbxproj",
        ):
            with self.subTest(command=command):
                result = self.guard(command)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("regenerate_project.sh", result.stderr)

    def test_copies_onto_pbxproj_are_blocked_but_copies_from_it_are_not(self):
        for command in ("cp /tmp/edited.pbxproj QwenVoice.xcodeproj/project.pbxproj",
                        "mv x QwenVoice.xcodeproj/project.pbxproj && echo done"):
            with self.subTest(command=command):
                self.assertEqual(self.guard(command).returncode, 2)
        self.assertEqual(self.guard("cp QwenVoice.xcodeproj/project.pbxproj /tmp/backup").returncode, 0)
        target = "QwenVoice.xcodeproj/project.pbxproj"
        for command in (f"cp /tmp/x {target}\nls", f"mv /tmp/x {target} 2>/dev/null", f"cp /tmp/x {target} # restore",
                        f"(cp /tmp/x {target})", f"/bin/cp /tmp/x {target}", "cp /tmp/project.pbxproj QwenVoice.xcodeproj/",
                        f"rsync /tmp/x {target}", f"dd if=/tmp/x of={target}",
                        "cd QwenVoice.xcodeproj && cp /tmp/x project.pbxproj"):
            with self.subTest(command=command):
                self.assertEqual(self.guard(command).returncode, 2)
        commit = "git com" "mit"
        for command in (f"pip install x\nwc -l {target}", f"cp a b\ngit diff --stat -- {target}",
                        f"mv a b\ngrep -c PBX {target}", f'{commit} -m "docs: cp over project.pbxproj"'):
            with self.subTest(command=command):
                self.assertEqual(self.guard(command).returncode, 0)

    def test_a_heredoc_fed_to_a_shell_is_commands(self):
        for body in ("rm -rf build/cache", f"xcodebuild -destination 'platform=iOS {SIM}'",
                     "echo x >> QwenVoice.xcodeproj/project.pbxproj"):
            with self.subTest(body=body):
                self.assertEqual(self.guard(f"bash <<'EOF'\n{body}\nEOF\n").returncode, 2)
                self.assertEqual(self.guard(f"cat > notes.txt <<'EOF'\n{body}\nEOF\n").returncode, 0)

    def test_git_lookups_and_mid_word_hashes_do_not_hide_a_command(self):
        push = "pu" "sh"
        for command in (f"$(which git) {push} --force origin main", f'"$(command -v git)" {push} -f origin main',
                        f"`which git` {push} --force origin main",
                        f"echo issue#12 && git {push} --force origin main",
                        f"git log --grep=fix#3; git {push} origin topic"):
            with self.subTest(command=command):
                self.assertEqual(self.guard(command).returncode, 2)
        self.assertEqual(self.guard("echo issue#12 && git status").returncode, 0)

    def test_heredoc_bodies_are_data_not_commands(self):
        # A commit message or generated file may mention guarded patterns.
        heredoc = ("git com" "mit -F - <<'EOF'\nExplain rm -rf build/cache and git push --force\n"
                   f"and platform=iOS {SIM} in prose.\nEOF\n")
        self.assertEqual(self.guard(heredoc).returncode, 0)
        # But a real command after the heredoc is still inspected.
        self.assertEqual(self.guard(heredoc + "git push --force").returncode, 2)

    def test_unparsable_payload_is_allowed(self):
        result = subprocess.run([str(HOOKS / "policy_guard.sh")], input="not json", text=True,
                                capture_output=True, check=False, timeout=20)
        self.assertEqual(result.returncode, 0)

    STAGING_RULE = "never stash or broadly stage"

    def test_broad_staging_is_refused_wherever_the_flag_or_the_pathspec_stands(self):
        # B7: the permission rules deny literal prefixes (`git add -A*`, `git add .`), which
        # `git add -- .`, `git add :/` and `git add -v -A` do not match.
        refused = (
            "git add -A", "git add --all", "git add .", "git add -u", "git add --update",
            "git add -- .", "git add ./", "git add :/", "git add -v -A", "git add -vA", "git add -f -u scripts",
            "git add scripts/x.py -A", "git add scripts/x.py .", "git add --al", "git add --upd",
            "git add --no-ignore-removal", "git add ':(top)'", "git add ':!docs'", "git add ':(exclude)docs' .",
            "git add '*'", "git add ./*", "git add ..", 'git add "$PWD"', 'git add "$(pwd)"',
            'git add "$CLAUDE_PROJECT_DIR"', f'git add "{ROOT}"', "git stage -A", "git -C . add -A",
            "git -c color.ui=never add .", "bash -c 'git add -A'", "git status && git add .",
            "cd scripts && git add ..", "cd scripts && git add .", "sh <<'EOF'\ngit add -A\nEOF\n",
            # BKL-63: another directory, a variable holding git, and paths a substitution computes.
            "git -C scripts add .", 'git -C "$PWD" add -A', "G=git; $G add -A", "${GIT:-git} add .",
            '"$GIT" add --all', "$X add -u", "git add $(git ls-files -m)", 'git add "$(git diff --name-only)"',
            "git add `git ls-files`", "git add scripts/x.py $(cat list)",
        )
        for command, result in run_all(self.guard, refused):
            with self.subTest(command=command):
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(self.STAGING_RULE, result.stderr)
                self.assertIn("git add <path>", result.stderr)

    def test_stash_is_refused_in_every_spelling_but_its_reads(self):
        refused = ("git stash", "git -C . stash", "git stash -u", "git stash --include-untracked",
                   "git stash push -u -m tag", "git stash save wip", "git stash pop", "git stash apply abc1234",
                   "git stash drop stash@{0}", "git stash clear", "git stash create", "git stash store abc1234",
                   "git stash branch topic", "git -c color.ui=never stash", "bash -lc 'git stash'",
                   "git status; git stash pop", "git stash -- scripts/x.py", "git stash push",
                   "$GIT stash", "G=/usr/bin/git; $G stash push -u", "export GIT=git; $GIT -C . stash")
        for command, result in run_all(self.guard, refused):
            with self.subTest(command=command):
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(self.STAGING_RULE, result.stderr)
        allowed = ("git stash list", "git stash list --format=%H", "git stash show", "git stash show -p stash@{0}",
                   "git -C . stash list", "git log --grep=stash", 'rg -n "git stash pop" docs')
        for command, result in run_all(self.guard, allowed):
            with self.subTest(command=command):
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_commit_all_is_refused_alone_or_in_a_cluster(self):
        commit = "com" "mit"
        refused = (f"git {commit} -a", f"git {commit} -a -m x", f"git {commit} -m x -a", f"git {commit} -am x",
                   f"git {commit} -qam x", f"git {commit} -vam x", f"git {commit} --all -m x",
                   f"git {commit} -m x --all", f"git -C . {commit} -a -m x", f"git -c x=y {commit} -a -m x",
                   f'git {commit} -m "subject\n\nbody" -a', f"git add scripts/x.py && git {commit} -am x")
        for command, result in run_all(self.guard, refused):
            with self.subTest(command=command):
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(self.STAGING_RULE, result.stderr)

    def test_named_paths_and_plain_commits_are_still_allowed(self):
        commit = "com" "mit"
        allowed = (
            "git add path/to/file", "git add -- a b", f'git {commit} -m "x"',
            "git add scripts/hooks/git_commands.py scripts/tests/test_agent_hooks.py", "git add scripts",
            "git add ./scripts/x.py", "git add :/scripts/x.py", "git add -N new.py", "git add -f out/evidence.json",
            "git add -p scripts/x.py", "git add -n scripts/x.py", "git add --chmod=+x scripts/x.sh",
            "git add --chmod +x scripts/x.sh", "git add -- -A", "git add scripts/*.py", 'git add "$file"',
            "git add scripts/x.py && git status", f"git add a.py b.py && git {commit} -q -F - <<'EOF'\nmsg\nEOF",
            # An option's value is not a flag, and a message is text.
            f'git {commit} -m "fix: handle -a flag"', f"git {commit} -qm -a", f"git {commit} -Spatrice -m x",
            f"git {commit} -uno -m x", f"git {commit} --signoff -m x", f"git {commit} --allow-empty -m x",
            f"git {commit} --author 'A <a@example.invalid>' -m x", f"git {commit} -m x -- notes.md",
            f"git {commit} -F - <<'EOF'\nnever git add -A, git {commit} -a or git stash pop\nEOF\n",
            "cat > notes.md <<'EOF'\ngit add -A\ngit stash\nEOF\n", "git diff --stat", "git add --help",
        )
        for command, result in run_all(self.guard, allowed):
            with self.subTest(command=command):
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_a_command_a_parser_cannot_read_is_refused_not_allowed(self):
        # B7: the three policy checks used to ignore a parser exception and let the command through.
        defect = "\n\ndef {name}(*_args, **_kwargs):\n    raise RuntimeError('parser defect')\n"
        for name, check in (("join_quoted_newlines", "Simulator"),
                            ("_without_redirections", "build-output and project-file"),
                            ("git_invocations", "git")):
            with self.subTest(parser=name), tempfile.TemporaryDirectory(prefix="vocello parser hooks ") as tmp:
                root = Path(tmp).resolve()
                hooks = fixture_hooks(root)
                payload = json.dumps({"hook_event_name": "PreToolUse", "tool_name": "Bash", "cwd": str(root),
                                      "tool_input": {"command": "ls -la scripts"}})

                def guard():
                    return subprocess.run(["bash", str(hooks / "policy_guard.sh")], input=payload, text=True,
                                          capture_output=True, cwd=root, timeout=20,
                                          env=dict(os.environ, VOCELLO_PROJECT_ROOT=str(root)))

                self.assertEqual(guard().returncode, 0)          # the copied hooks read the command
                with (hooks / "git_commands.py").open("a", encoding="utf-8") as module:
                    module.write(defect.format(name=name))
                result = guard()
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(f"BLOCKED — the {check} check could not parse this command", result.stderr)
                self.assertIn("parser defect", result.stderr)
                self.assertNotIn("ignored", result.stderr)



class CommitLintFixture(unittest.TestCase):
    def repo(self, root: Path, *, branch: str = "main") -> None:
        subprocess.run(["git", "init", "-q", "-b", branch, str(root)], check=True)
        subprocess.run(["git", "-C", str(root), "config", "user.email", "fixture@example.invalid"], check=True)
        subprocess.run(["git", "-C", str(root), "config", "user.name", "Fixture"], check=True)

    def lint(self, root: Path, command: str = "git com" "mit -m x"):
        return invoke("commit_lint.sh", {"command": command}, tool_name="Bash", root=root)


class CommitLintTests(CommitLintFixture):
    def test_non_commit_commands_are_allowed_without_touching_git(self):
        with tempfile.TemporaryDirectory() as temp:
            result = self.lint(Path(temp), "git status")
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_commit_off_main_is_blocked(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.repo(root, branch="topic")
            result = self.lint(root)
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn("main", result.stderr)

    def test_global_git_options_before_the_commit_do_not_bypass_the_lint(self):
        commit = "com" "mit"
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.repo(root, branch="topic")
            for command in (f"git -c core.hooksPath=/dev/null {commit} -q -F -",
                            f"git -C . {commit} -m x", f"git --no-pager {commit} -m x",
                            f"cd . && git {commit} -m x"):
                with self.subTest(command=command):
                    self.assertEqual(self.lint(root, command).returncode, 2)
            for command in ("git -c color.ui=never status", f"git log --grep={commit}",
                            f"git {commit}-tree HEAD^{{tree}}"):
                with self.subTest(command=command):
                    self.assertEqual(self.lint(root, command).returncode, 0)

    def test_staged_private_path_or_trailing_whitespace_is_blocked_and_clean_staging_passes(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.repo(root)
            (root / "notes.md").write_text("logs live in " + "/Users/" + "someone/Library\n")
            subprocess.run(["git", "-C", str(root), "add", "notes.md"], check=True)
            self.assertEqual(self.lint(root).returncode, 2)
            (root / "notes.md").write_text("logs live in /Users/example/Library \n")
            subprocess.run(["git", "-C", str(root), "add", "notes.md"], check=True)
            self.assertEqual(self.lint(root).returncode, 2)
            (root / "notes.md").write_text("logs live in /Users/example/Library\n")
            subprocess.run(["git", "-C", str(root), "add", "notes.md"], check=True)
            result = self.lint(root)
            self.assertEqual(result.returncode, 0, result.stderr)


class CommitContentLintTests(CommitLintFixture):
    """A commit that records more than the index holds when the hook runs is checked on the working tree."""

    PRIVATE = "logs live in " + "/Users/" + "someone/Library\n"

    def committed(self, root: Path) -> None:
        self.repo(root)
        (root / "notes.md").write_text("ok\n")
        subprocess.run(["git", "-C", str(root), "add", "notes.md"], check=True)
        subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "init"], check=True)

    def test_the_staged_blob_is_scanned_not_the_working_copy(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.committed(root)
            (root / "notes.md").write_text(self.PRIVATE)
            subprocess.run(["git", "-C", str(root), "add", "notes.md"], check=True)
            (root / "notes.md").write_text("cleaned in the working copy only\n")
            result = self.lint(root)
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn("staged content", result.stderr)
            # The reverse: a private working copy that is not staged does not block a plain commit.
            subprocess.run(["git", "-C", str(root), "reset", "-q", "--hard"], check=True)
            (root / "other.md").write_text("ok\n")
            subprocess.run(["git", "-C", str(root), "add", "other.md"], check=True)
            (root / "notes.md").write_text(self.PRIVATE)
            self.assertEqual(self.lint(root).returncode, 0)

    def test_commits_that_take_working_tree_content_are_scanned_there(self):
        commit = "com" "mit"
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.committed(root)
            (root / "notes.md").write_text(self.PRIVATE)
            for command in (f"git {commit} --all -m x", f"git {commit} -am x", f"git {commit} -qa -m x",
                            f"git {commit} -m x notes.md", f"git {commit} -m x -- notes.md",
                            f"git {commit} --only notes.md -m x", f"git add notes.md && git {commit} -m x",
                            f"git add -A; git {commit} -q -F -"):
                with self.subTest(command=command):
                    result = self.lint(root, command)
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn("working-tree file", result.stderr)
            # An untracked file a chained add would take in is scanned too.
            subprocess.run(["git", "-C", str(root), "checkout", "-q", "--", "notes.md"], check=True)
            (root / "new.md").write_text(self.PRIVATE)
            self.assertEqual(self.lint(root, f"git add new.md && git {commit} -m x").returncode, 2)
            (root / "new.md").write_text("ok \n")
            subprocess.run(["git", "-C", str(root), "add", "-N", "new.md"], check=True)
            result = self.lint(root, f"git {commit} -am x")
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn("whitespace", result.stderr)
            (root / "new.md").write_text("ok\n")
            self.assertEqual(self.lint(root, f"git add new.md && git {commit} -m x").returncode, 0)
            self.assertEqual(self.lint(root, f"git {commit} -m 'a message' --author 'A <a@example.invalid>'").returncode, 0)

    def test_a_message_that_spans_lines_does_not_hide_what_follows_it(self):
        commit = "com" "mit"
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.committed(root)
            (root / "notes.md").write_text(self.PRIVATE)
            heredoc = "$(cat <<'EOF'\nsubject\n\nbody\nEOF\n)"
            for command in (f'git {commit} -m "subject\n\nbody" -a', f'git {commit} -m "subject\n\nbody" notes.md',
                            f'git {commit} -m "{heredoc}" notes.md', f'git {commit} -m "{heredoc}" --all',
                            f"git {commit} -vam x", f"git -c x=y {commit} -a -m x"):
                with self.subTest(command=command):
                    self.assertEqual(self.lint(root, command).returncode, 2)
            # Attached option values are not flags, and a redirection is not a pathspec.
            for command in (f"git {commit} -Spatrice -m x", f"git {commit} -uno -m x",
                            f'git {commit} -m "fix: handle -a flag"', f"git {commit} -m x >| /dev/null",
                            f"git {commit} --amend --no-edit", f"git {commit} -qm -a"):
                with self.subTest(command=command):
                    self.assertEqual(self.lint(root, command).returncode, 0)

    def test_the_scan_follows_what_the_commit_takes_and_nothing_else(self):
        commit = "com" "mit"
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.committed(root)
            (root / ".gitignore").write_text("out/\n*.log\n")
            (root / "a.py").write_text("ok\n")
            # Unrelated work in the tree never blocks a commit of named paths.
            (root / "scratch.txt").write_text(self.PRIVATE)
            (root / "notes.md").write_text("unrelated trailing space \n")
            result = self.lint(root, f"git add a.py .gitignore && git {commit} -q -F - <<'EOF'\nmsg\nEOF")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(self.lint(root, f"git {commit} -m x a.py").returncode, 0)
            # But a directory, `-u` and `-A` take what they reach.
            self.assertEqual(self.lint(root, f"git add . && git {commit} -m x").returncode, 2)
            self.assertEqual(self.lint(root, f"git add -u && git {commit} -m x").returncode, 2)  # the whitespace
            self.assertEqual(self.lint(root, f"git add -A && git {commit} -m x").returncode, 2)
            # A force-added ignored file is scanned although git does not list it.
            (root / "out").mkdir()
            (root / "out/evidence.json").write_text(self.PRIVATE)
            (root / "run.log").write_text(self.PRIVATE)
            for command in (f"git add -f out/evidence.json && git {commit} -m x",
                            f"git add --force run.log && git {commit} -m x"):
                with self.subTest(command=command):
                    self.assertEqual(self.lint(root, command).returncode, 2)


class ReviewTrailerLintTests(unittest.TestCase):
    """A commit of behaviour-bearing Swift without the review trailer is warned about, never blocked."""

    repo = CommitLintTests.repo
    lint = CommitLintTests.lint
    TRAILER = "Reviewed-by: vocello-swift-review"
    COMMIT = "git com" "mit"
    ENGINE = "Sources/QwenVoiceCore/Engine.swift"

    def committed(self, root: Path) -> None:
        self.repo(root)
        for relative in (self.ENGINE, "Sources/Views/Screen.swift"):
            (root / relative).parent.mkdir(parents=True, exist_ok=True)
            (root / relative).write_text("struct A {}\n")
        subprocess.run(["git", "-C", str(root), "add", "."], check=True)
        subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "init"], check=True)

    def stage(self, root: Path, relative: str) -> None:
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(path.read_text() + "// changed\n" if path.exists() else "struct B {}\n")
        subprocess.run(["git", "-C", str(root), "add", relative], check=True)

    def advice(self, root: Path, command: str) -> str:
        """The additionalContext the hook returns, or '' when it says nothing; it never blocks."""
        result = self.lint(root, command)
        self.assertEqual(result.returncode, 0, result.stderr)
        if not result.stdout.strip():
            return ""
        output = json.loads(result.stdout)["hookSpecificOutput"]
        self.assertEqual(output["hookEventName"], "PreToolUse")
        self.assertNotIn("permissionDecision", output)
        return output["additionalContext"]

    def test_behaviour_bearing_swift_without_the_trailer_is_warned_about_not_blocked(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.committed(root)
            for relative in (self.ENGINE, "Sources/iOS/Views/Studio.swift", "Sources/Services/Store.swift",
                             "Sources/ViewModels/Model.swift", "Packages/VocelloQwen3Core/Sources/Core/Run.swift"):
                with self.subTest(source=relative):
                    subprocess.run(["git", "-C", str(root), "reset", "-q"], check=True)
                    self.stage(root, relative)
                    advice = self.advice(root, f"{self.COMMIT} -m 'fix: x'")
                    self.assertIn(relative, advice)
                    self.assertIn(f"`{self.TRAILER}`", advice)
                    self.assertIn("vocello-swift-review agent", advice)
            # The trailer the hook asks for is the one the reviewer and the workflow tell the lead to record.
            for document in (".agents/plugins/vocello/agents/vocello-swift-review.md", "docs/reference/development-workflow.md"):
                with self.subTest(document=document):
                    self.assertIn(f"`{self.TRAILER}`", (ROOT / document).read_text(encoding="utf-8"))

    def test_other_files_get_no_warning(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.committed(root)
            for relative in ("Sources/Views/Screen.swift", "Tests/VocelloCoreTests/EngineTests.swift",
                             "Sources/QwenVoiceCore/README.md", "Packages/VocelloQwen3Core/Tests/T/Run.swift",
                             "scripts/x.py"):
                with self.subTest(path=relative):
                    subprocess.run(["git", "-C", str(root), "reset", "-q"], check=True)
                    self.stage(root, relative)
                    self.assertEqual(self.advice(root, f"{self.COMMIT} -m x"), "")

    def test_the_trailer_is_read_wherever_the_message_comes_from(self):
        commit = self.COMMIT
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.committed(root)
            self.stage(root, self.ENGINE)
            (root / "reviewed.txt").write_text(f"fix: x\n\n{self.TRAILER}\n")
            (root / "plain.txt").write_text("fix: x\n")
            reviewed = {
                f'{commit} -m "fix: x" -m "{self.TRAILER}"',
                f"{commit} -m 'fix: x' --trailer '{self.TRAILER}'",
                f'{commit} -m "$(cat <<\'EOF\'\nfix: x\n\n{self.TRAILER}\nEOF\n)"',
                f"{commit} -q -F - <<'EOF'\nfix: x\n\n{self.TRAILER}\nEOF",
                f"{commit} -F reviewed.txt", f"{commit} --file=reviewed.txt",
                f"{commit} -m 'fix: x' --trailer 'reviewed-by=vocello-swift-review'",
            }
            unreviewed = {
                f"{commit} -m 'fix: x' -m 'Reviewed-by: someone-else'",
                f'{commit} -m "$(cat <<\'EOF\'\nfix: x\n\nbody\nEOF\n)"',
                f"{commit} -q -F - <<'EOF'\nfix: x\nEOF", f"{commit} -F plain.txt", f"{commit} -qam 'fix: x'",
            }
            for command in sorted(reviewed | unreviewed):
                with self.subTest(command=command):
                    self.assertEqual(bool(self.advice(root, command)), command in unreviewed)
            # A reused message, or HEAD's for an amend that keeps it, is read from the commit.
            subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", f"fix: y\n\n{self.TRAILER}"], check=True)
            self.stage(root, self.ENGINE)
            self.assertEqual(self.advice(root, f"{commit} --amend --no-edit"), "")
            self.assertEqual(self.advice(root, f"{commit} -C HEAD"), "")
            self.assertTrue(self.advice(root, f"{commit} --amend -m 'fix: y'"))
            self.assertTrue(self.advice(root, f"{commit} -C HEAD~1"))

    def test_an_unreadable_message_or_a_parser_failure_says_nothing(self):
        commit = self.COMMIT
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.committed(root)
            self.stage(root, self.ENGINE)
            for command in (commit, f'{commit} -m "$MESSAGE"', f'{commit} -m "$(git log -1 --format=%B)"',
                            f"{commit} -F missing.txt", f"printf x | {commit} -F -", f"{commit} --fixup HEAD"):
                with self.subTest(command=command):
                    self.assertEqual(self.advice(root, command), "")
            hooks = fixture_hooks(root)
            with (hooks / "git_commands.py").open("a", encoding="utf-8") as module:
                module.write("\n\ndef _long(*_args):\n    raise RuntimeError('parser defect')\n")
            payload = {"hook_event_name": "PreToolUse", "tool_name": "Bash", "cwd": str(root),
                       "tool_input": {"command": f"{commit} --message x"}}
            result = subprocess.run(["bash", str(hooks / "commit_lint.sh")], input=json.dumps(payload), text=True,
                                    capture_output=True, cwd=root, timeout=20)
            self.assertEqual((result.returncode, result.stdout), (0, ""), result.stderr)
            # The direct run has no message to read.
            result = subprocess.run(["bash", str(hooks / "commit_lint.sh"), "--staged"], text=True,
                                    capture_output=True, cwd=root, timeout=20)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("advisory", result.stdout + result.stderr)


class FreezeSubjectLintTests(unittest.TestCase):
    """While the roadmap records a freeze, a subject that names no item of the focus plan is warned
    about before the commit exists (B11); `roadmap.py validate` rejects it afterwards."""

    repo = CommitLintTests.repo
    lint = CommitLintTests.lint
    advice = ReviewTrailerLintTests.advice
    COMMIT = "git com" "mit"

    def committed(self, root: Path, *, freeze: bool = True) -> None:
        self.repo(root)
        (root / "config").mkdir()
        lock = {"plan": "release-first", "freeze": {"commit": "a" * 40}} if freeze else {"plan": "release-first"}
        (root / "config/roadmap.json").write_text(json.dumps({"focusLock": lock, "items": [
            {"id": "RF-61", "plan": "release-first"}, {"id": "BKL-12", "plan": "backlog"}]}))
        (root / "config/roadmap-archive.json").write_text(json.dumps({"items": [
            {"id": "ASR-04", "plan": "release-first", "legacyIds": ["F-05"]}, {"id": "DW-01", "plan": "tooling"}]}))
        (root / "named.txt").write_text("fix: the gate finds its Python (RF-61)\n\nbody\n")
        (root / "plain.txt").write_text("fix: the gate finds its Python\n\nThe body mentions RF-61.\n")
        subprocess.run(["git", "-C", str(root), "add", "config", "named.txt", "plain.txt"], check=True)
        subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "init"], check=True)
        (root / "notes.md").write_text("ok\n")
        subprocess.run(["git", "-C", str(root), "add", "notes.md"], check=True)

    def test_a_subject_that_names_an_item_of_the_focus_plan_gets_no_warning(self):
        commit = self.COMMIT
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.committed(root)
            for command in (f"{commit} -m 'fix: x (RF-61)'", f"{commit} -m 'fix: RF-61 x'",
                            f"{commit} -m 'docs: x (ASR-04)'", f"{commit} -m 'docs: x (F-05)'",
                            f"{commit} -m 'fix: x (BKL-12, RF-61)'", f"{commit} -qm 'fix: x (RF-61)' -m body",
                            f"{commit} -q -F - <<'EOF'\nfix: x (RF-61)\n\nbody\nEOF",
                            f'{commit} -m "$(cat <<\'EOF\'\nfix: x (RF-61)\n\nbody\nEOF\n)"',
                            f"{commit} -F named.txt", f"{commit} --amend -m 'fix: x (RF-61)'"):
                with self.subTest(command=command):
                    self.assertEqual(self.advice(root, command), "")

    def test_a_subject_without_one_is_warned_about_not_blocked(self):
        commit = self.COMMIT
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.committed(root)
            for command in (f"{commit} -m 'fix: x'", f"{commit} -m 'fix: x' -m 'The body mentions RF-61.'",
                            f'{commit} -m "fix: x\n\nThe body mentions RF-61."', f"{commit} -m 'fix: RF-611 x'",
                            f"{commit} -q -F - <<'EOF'\nfix: x\n\nThe body mentions RF-61.\nEOF",
                            f'{commit} -m "$(cat <<\'EOF\'\nfix: x\n\nThe body mentions RF-61.\nEOF\n)"',
                            f"{commit} -F plain.txt", f"{commit} --amend -m 'fix: x'"):
                with self.subTest(command=command):
                    advice = self.advice(root, command)
                    self.assertIn("names no item of the focus plan (release-first)", advice)
                    self.assertIn("roadmap.py validate", advice)
                    self.assertIn("Nothing is blocked", advice)
            # An item of another plan does not satisfy the rule, and the warning says which one it read.
            for subject, named in (("fix: x (BKL-12)", "BKL-12"), ("fix: x (DW-01)", "DW-01")):
                with self.subTest(subject=subject):
                    advice = self.advice(root, f"{commit} -m '{subject}'")
                    self.assertIn(f"`{subject}`", advice)
                    self.assertIn(f"It names {named}, which is not of that plan.", advice)

    def test_an_unreadable_subject_or_a_checkout_without_a_freeze_says_nothing(self):
        commit = self.COMMIT
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.committed(root)
            for command in (commit, f'{commit} -m "$MESSAGE"', f'{commit} -m "$(git log -1 --format=%s)"',
                            f"{commit} --amend --no-edit", f"{commit} -C HEAD", f"{commit} --fixup HEAD",
                            f"{commit} -F missing.txt", f"printf x | {commit} -F -", "git status"):
                with self.subTest(command=command):
                    self.assertEqual(self.advice(root, command), "")
            result = subprocess.run(["bash", str(fixture_hooks(root) / "commit_lint.sh"), "--staged"], text=True,
                                    capture_output=True, cwd=root, timeout=20)
            self.assertEqual((result.returncode, result.stdout), (0, ""), result.stderr)
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.committed(root, freeze=False)
            self.assertEqual(self.advice(root, f"{commit} -m 'fix: x'"), "")
            (root / "config/roadmap.json").write_text("not JSON")
            self.assertEqual(self.advice(root, f"{commit} -m 'fix: x'"), "")

    def test_both_advisories_arrive_as_one_hook_answer(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            self.committed(root)
            engine = root / ReviewTrailerLintTests.ENGINE
            engine.parent.mkdir(parents=True)
            engine.write_text("struct A {}\n")
            subprocess.run(["git", "-C", str(root), "add", ReviewTrailerLintTests.ENGINE], check=True)
            advice = self.advice(root, f"{self.COMMIT} -m 'fix: x'")
            self.assertIn(f"`{ReviewTrailerLintTests.TRAILER}`", advice)
            self.assertIn("names no item of the focus plan", advice)
            self.assertEqual(len(advice.splitlines()), 2)


class WorktreeCommitLintTests(unittest.TestCase):
    """Commits and pushes are judged in the checkout they act on, not the hook's."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve() / "repo"
        subprocess.run(["git", "init", "-q", "-b", "main", str(self.root)], check=True)
        for key, value in (("user.email", "fixture@example.invalid"), ("user.name", "Fixture")):
            subprocess.run(["git", "-C", str(self.root), "config", key, value], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-q", "--allow-empty", "-m", "init"], check=True)

    def worktree(self, relative: str, branch: str) -> Path:
        path = self.root / relative
        subprocess.run(["git", "-C", str(self.root), "worktree", "add", "-q", "-b", branch, str(path)],
                       check=True)
        return path

    def stage(self, checkout: Path, text: str = "ok\n") -> None:
        (checkout / "notes.md").write_text(text)
        subprocess.run(["git", "-C", str(checkout), "add", "notes.md"], check=True)

    def lint(self, command: str, cwd: Path):
        return invoke("commit_lint.sh", {"command": command}, tool_name="Bash", root=self.root, cwd=cwd)

    commit = "git com" "mit -m x"

    def test_agent_worktree_on_its_branch_may_commit(self):
        agent = self.worktree("wt/agent-1", "subagent-agent-1")
        self.stage(agent)
        result = self.lint(self.commit, agent)
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.lint("git -C wt/agent-1 com" "mit -m x", self.root)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_swarm_worktree_on_its_branch_may_commit_but_never_push(self):
        side = self.worktree("wt/swarm-1", "swarm-worker-1")
        self.stage(side)
        result = self.lint(self.commit, side)
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.lint("git push origin swarm-worker-1", side)
        self.assertEqual(result.returncode, 2, result.stderr)

    def test_a_desktop_side_session_may_commit_on_its_claude_branch(self):
        side = self.worktree(".claude/worktrees/side-1", "claude/side-1")
        self.stage(side)
        result = self.lint(self.commit, side)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_retired_legacy_branches_cannot_commit_in_a_linked_worktree(self):
        for branch in ("codex/legacy", "feature/legacy"):
            with self.subTest(branch=branch):
                legacy = self.worktree(f"wt/{branch.replace('/', '-')}", branch)
                self.stage(legacy)
                result = self.lint(self.commit, legacy)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("worktree-* or claude/* branch", result.stderr)

    def test_wrong_branch_and_unrelated_repository_worktrees_are_blocked(self):
        checkout = self.worktree("wt/wrong-branch", "topic")
        result = self.lint(self.commit, checkout)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("worktree-* or claude/* branch", result.stderr)
        unrelated = self.root.parent / "unrelated repository"
        initialize_repo(unrelated)
        foreign = unrelated.parent / "foreign agent"
        subprocess.run(["git", "-C", str(unrelated), "worktree", "add", "-q", "-b", "worktree-foreign", str(foreign)], check=True)
        result = self.lint(self.commit, foreign)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("another repository", result.stderr)
        subprocess.run(["git", "-C", str(self.root), "switch", "-q", "-c", "worktree-wrong-main"], check=True)
        result = self.lint(self.commit, self.root)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("directly on main", result.stderr)

    def test_the_worktree_index_is_scanned_not_the_main_checkout(self):
        agent = self.worktree(".claude/worktrees/agent-4", "worktree-agent-4")
        self.stage(agent, "logs live in " + "/Users/" + "someone/Library\n")
        result = self.lint(self.commit, agent)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("private path", result.stderr)

    def test_quoted_paths_with_spaces_chains_and_unresolvable_targets_are_judged(self):
        spaced = self.root.parent / "agent work"
        subprocess.run(["git", "-C", str(self.root), "worktree", "add", "-q", "-b", "worktree-spaced", str(spaced)],
                       check=True)
        commit = "com" "mit"
        result = self.lint(f'git -C "{spaced}" {commit} -m x', self.root)
        self.assertEqual(result.returncode, 0, result.stderr)
        # Every commit in a chain is judged in its own checkout: the second one
        # scans the main index, which holds a private path.
        agent = self.worktree(".claude/worktrees/agent-6", "worktree-agent-6")
        self.stage(self.root, "logs live in " + "/Users/" + "someone/Library\n")
        result = self.lint(f"git -C .claude/worktrees/agent-6 {commit} --dry-run -m z; git {commit} -m x",
                           self.root)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("private path", result.stderr)
        subprocess.run(["git", "-C", str(self.root), "reset", "-q"], check=True)
        result = self.lint(f"git {commit} -m x && git -C .claude/worktrees/agent-6 pu" "sh", self.root)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("only main is pushed", result.stderr)
        for command in (f'cd "$SOMEWHERE" && git {commit} -m x', f"GIT_DIR=/tmp/x git {commit} -m x",
                        f"git --work-tree=. {commit} -m x", f"pushd /tmp && git {commit} -m x"):
            with self.subTest(command=command):
                result = self.lint(command, agent)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("cannot tell which checkout", result.stderr)
        result = self.lint(f"git checkout worktree-agent-6 && git {commit} -m x", self.root)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("may change the branch", result.stderr)
        result = self.lint(f"git checkout -- notes.md && git {commit} -m x", self.root)
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.lint("git pu" "sh origin main 2>&1 | tail -5", self.root)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_pushes_leave_only_the_main_checkout_on_main(self):
        agent = self.worktree(".claude/worktrees/agent-5", "worktree-agent-5")
        for command in ("git push", "git push origin main"):
            with self.subTest(command=command):
                result = self.lint(command, agent)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("only main is pushed", result.stderr)
                self.assertEqual(self.lint(command, self.root).returncode, 0)


class DevStatusTests(unittest.TestCase):
    def test_dev_status_reports_branch_lanes_and_primary_plan(self):
        result = subprocess.run(["scripts/dev.sh", "status"], cwd=str(ROOT), text=True,
                                capture_output=True, check=False, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        for key in ("branch:", "dirty:", "lanes:", "primaryPlan:"):
            self.assertIn(key, result.stdout)




class SessionStartTests(unittest.TestCase):
    def test_startup_uses_only_bounded_local_context_from_root_or_website(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            hooks = fixture_hooks(root)
            (root / "docs").mkdir()
            (root / "website").mkdir()
            (root / "docs/development-progress.md").write_text("## Resume now\n### Current\nCheckpoint\n")
            subprocess.run(["git", "init", "-q", "-b", "main", str(root)], check=True)
            dev = root / "scripts/dev.sh"
            dev.write_text('#!/bin/sh\n[ "$1" = status ] || exit 1\necho local-status\n')
            dev.chmod(0o755)
            fake_bin = root / "bin"
            fake_bin.mkdir()
            for name in ("xcrun", "curl", "xcodebuild", "python3"):
                tool = fake_bin / name
                tool.write_text('#!/bin/sh\ntouch "' + str(root / "unexpected-operation") + '"\nexit 1\n')
                tool.chmod(0o755)
            # The hook runs under the macOS system bash 3.2 as well as a newer bash on PATH.
            shells = [[], ["/bin/bash"]] if Path("/bin/bash").exists() else [[]]
            for cwd in (root, root / "website"):
                for shell in shells:
                    with self.subTest(cwd=cwd.name, shell=shell):
                        result = subprocess.run([*shell, str(hooks / "session_start.sh")], cwd=cwd,
                                                env=dict(os.environ, PATH=f"{fake_bin}:{os.environ['PATH']}"),
                                                capture_output=True, text=True, timeout=15)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertIn("AGENTS.md: Start here", result.stdout)
                        self.assertIn("local-status", result.stdout)
                        self.assertIn("Checkpoint", result.stdout)
                        self.assertIn("cache health: ", result.stdout)
                        self.assertFalse((root / "unexpected-operation").exists())

    def session(self, root: Path, progress: str, *, available_kb: int = 400 * 1024 * 1024,
                df_seconds: int = 0, df_deadline: str | None = "12") -> str:
        """The hook's output in a fixture checkout whose volume reports `available_kb` free.

        The stand-in df is a script written here, and its first run has outlasted the hook's
        two-second bound about one time in five on a quiet Mac (BKL-71). These tests pin what
        the hook reports, so they raise the bound; `df_deadline=None` leaves the hook's own."""
        hooks = fixture_hooks(root)
        (root / "docs").mkdir(exist_ok=True)
        (root / "docs/development-progress.md").write_text(progress, encoding="utf-8")
        if not (root / ".git").exists():
            subprocess.run(["git", "init", "-q", "-b", "main", str(root)], check=True)
        fake_bin = root / "bin"
        fake_bin.mkdir(exist_ok=True)
        df = fake_bin / "df"
        # One process, as the real df is: the hook's alarm ends the probe by ending that
        # process, and a child left holding the pipe would keep the hook reading past it.
        df.write_text("#!/usr/bin/perl\n"
                      f"sleep {df_seconds};\n"
                      'print "Filesystem 1024-blocks Used Available Capacity Mounted on\\n";\n'
                      f'print "map volume 900000000 1 {available_kb} 99% /Volumes/Fixture Disk\\n";\n')
        df.chmod(0o755)
        shell = "/bin/bash" if Path("/bin/bash").exists() else "bash"   # macOS: the system bash 3.2
        environment = dict(os.environ, PATH=f"{fake_bin}:{os.environ['PATH']}")
        environment.pop("QVOICE_SESSION_START_DF_DEADLINE", None)
        if df_deadline is not None:
            environment["QVOICE_SESSION_START_DF_DEADLINE"] = df_deadline
        result = subprocess.run([shell, str(hooks / "session_start.sh")],
                                cwd=root, env=environment,
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_the_first_checkpoint_prints_whole_and_stops_at_the_next(self):
        progress = ("# Checkpoint\n\n## Resume now\n\n### Newest\n\nIntro.\n\n- **One:** first\n  continued\n"
                    "- **Two:** `scripts/ui_test.sh ios smoke`\n\n### Older\n\nOLDER-MARKER\n")
        with tempfile.TemporaryDirectory() as temp:
            output = self.session(Path(temp), progress)
        checkpoint = output.split("-- docs/development-progress.md: Resume now --\n", 1)[1]
        self.assertEqual(checkpoint, "### Newest\n\nIntro.\n\n- **One:** first\n  continued\n"
                                     "- **Two:** `scripts/ui_test.sh ios smoke`\n")

    def test_long_checkpoint_preserves_the_next_steps_within_the_same_budget(self):
        progress = "## Resume now\n### Newest\n" + ("- Completed task\n" * 500)
        progress += "- **Next (release):**\n  1. Check evidence\n### Older\n- **Next:** obsolete\n"
        with tempfile.TemporaryDirectory() as temp:
            output = self.session(Path(temp), progress)
        checkpoint = output.split("-- docs/development-progress.md: Resume now --\n", 1)[1]
        self.assertLessEqual(len(checkpoint.encode()), 4096)
        self.assertTrue(checkpoint.endswith("- **Next (release):**\n  1. Check evidence\n"))

    def test_a_long_checkpoint_is_cut_at_a_bullet_near_four_kilobytes_with_a_pointer(self):
        bullets = "".join(f"- **Item {n}:** {'word ' * 14}\n  {'more ' * 16}\n  last line of item {n}\n"
                          for n in range(60))
        progress = f"## Resume now\n\n### Newest\n\nIntro.\n\n{bullets}\n### Older\n\nOLDER-MARKER\n"
        with tempfile.TemporaryDirectory() as temp:
            output = self.session(Path(temp), progress)
        checkpoint = output.split("-- docs/development-progress.md: Resume now --\n", 1)[1]
        *kept, pointer = checkpoint.splitlines()
        self.assertLessEqual(len(checkpoint.encode()), 4096)
        self.assertGreater(len(checkpoint.encode()), 3000)
        self.assertIn("docs/development-progress.md", pointer)
        self.assertNotIn("OLDER-MARKER", output)
        source = progress.splitlines()[2:]
        self.assertEqual(kept, source[:len(kept)])
        self.assertTrue(source[len(kept)].startswith("- **Item"), source[len(kept)])

    def test_cache_health_reports_dangling_public_links_and_low_free_space(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "config").mkdir()
            (root / "config/build-output-policy.json").write_text(json.dumps({
                "developerStorage": {"minimumFreeGiB": 27},
                "entries": [{"path": "build/not-a-link"}],
                "publicLinks": [{"path": "build/fixture-cli", "targetSuffix": "x"},
                                {"path": "build/Fixture.app", "alternateTargetEntries": ["y"]}],
                "migrations": [{"path": "build/never-read"}]}, indent=2))
            (root / "build").mkdir()
            (root / "build/fixture-cli").symlink_to("cache/xcode/gone/vocello")
            (root / "build/never-read").symlink_to("cache/gone")
            (root / "build/cache").mkdir()
            (root / "build/Fixture.app").symlink_to("cache")
            output = self.session(root, "## Resume now\n### Current\nCheckpoint\n", available_kb=10 * 1024 * 1024)
            health = [line for line in output.splitlines() if line.startswith("cache health: ")]
            self.assertEqual(len(health), 1, output)
            self.assertIn("WARN build/fixture-cli dangles", health[0])
            self.assertIn("10 GiB free on the repository volume, below the 27 GiB floor", health[0])
            self.assertNotIn("Fixture.app", health[0])
            self.assertNotIn("never-read", health[0])
            (root / "build/fixture-cli").unlink()
            output = self.session(root, "## Resume now\n### Current\nCheckpoint\n")
            self.assertIn("cache health: ok (400 GiB free; no public build link dangles)", output)

    def test_the_free_space_probe_keeps_its_two_second_bound(self):
        # BKL-71: the tests raise the bound; the hook's own stays two seconds, and a value that
        # is not a whole number of seconds from 1 to 99 changes nothing.
        progress = "## Resume now\n### Current\nCheckpoint\n"
        for deadline in (None, "", "0", "soon", "-5", "100"):
            with self.subTest(deadline=deadline), tempfile.TemporaryDirectory() as temp:
                started = time.monotonic()
                output = self.session(Path(temp), progress, df_seconds=6, df_deadline=deadline)
                self.assertIn("cache health: WARN free space unknown", output)
                self.assertLess(time.monotonic() - started, 5.5, "the probe outlived its bound")
        with tempfile.TemporaryDirectory() as temp:
            # A slow answer inside a raised bound is read.
            output = self.session(Path(temp), progress, df_seconds=3, df_deadline="12")
            self.assertIn("cache health: ok (400 GiB free", output)

    def test_a_dangling_optional_link_is_an_unbuilt_trial_not_a_lost_arena(self):
        # B12: build/vocello-enhanced-security dangled as a leftover of the Enhanced Security trial
        # while the main arenas were intact, and every session was told its next build would be cold.
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "config").mkdir()
            for compact in (False, True):
                (root / "config/build-output-policy.json").write_text(json.dumps({
                    "entries": [{"path": "build/not-a-link"}],
                    "publicLinks": [{"path": "build/fixture-cli", "alternateTargetEntries": ["y"]},
                                    {"path": "build/fixture-trial", "targetSuffix": "x", "optional": True},
                                    {"path": "build/Fixture.app", "optional": False}],
                    "migrations": [{"path": "build/never-read", "optional": True}]},
                    indent=None if compact else 2).replace('"publicLinks"', '\n"publicLinks"'))
                (root / "build").mkdir(exist_ok=True)
                for name in ("fixture-cli", "fixture-trial", "Fixture.app"):
                    link = root / "build" / name
                    if link.is_symlink():
                        link.unlink()
                (root / "build/fixture-trial").symlink_to("cache/xcode/trial-gone/vocello")
                with self.subTest(compact=compact, dangling="optional only"):
                    health = [line for line in self.session(root, "## Resume now\n### Current\nCheckpoint\n").splitlines()
                              if line.startswith("cache health: ")]
                    self.assertEqual(health, ["cache health: ok (400 GiB free; no required public build link dangles; "
                                              "the optional trial link build/fixture-trial is unbuilt)"])
                (root / "build/Fixture.app").symlink_to("cache/xcode/gone/Fixture.app")
                with self.subTest(compact=compact, dangling="optional and required"):
                    health = [line for line in self.session(root, "## Resume now\n### Current\nCheckpoint\n").splitlines()
                              if line.startswith("cache health: ")]
                    self.assertEqual(health, ["cache health: WARN build/Fixture.app dangles (a lost Xcode build "
                                              "arena: the next native build is cold, never a measurement)"])

    def test_the_policy_marks_only_the_trial_link_optional(self):
        policy = json.loads((ROOT / "config/build-output-policy.json").read_text(encoding="utf-8"))
        self.assertEqual([link["path"] for link in policy["publicLinks"] if link.get("optional")],
                         ["build/vocello-enhanced-security"])


class ClaudeHooksTests(unittest.TestCase):
    """The commands `.claude/settings.json` registers, run the way Claude Code runs them."""

    SETTINGS = ROOT / ".claude/settings.json"

    def run_hook(self, event, tool="", args=None, *, root=ROOT, cwd=None, interpreter="", **extra):
        groups = json.loads(self.SETTINGS.read_text(encoding="utf-8"))["hooks"].get(event, [])
        handlers = [hook for group in groups if matches(group.get("matcher", ""), tool or "startup") for hook in group["hooks"]]
        self.assertEqual(len(handlers), 1, f"{event} {tool}")
        fixture_hooks(root)
        payload = {"hook_event_name": event, "session_id": "fixture", "cwd": str(cwd or root),
                   "tool_name": tool, "tool_input": args or {}, **extra}
        with tempfile.TemporaryDirectory() as workers:
            command = handlers[0]["command"]
            if interpreter:
                command = command.replace("python3", interpreter, 1)
            environment = {key: value for key, value in os.environ.items() if key != "CLAUDE_ENV_FILE"}
            result = subprocess.run(["sh", "-c", command], input=json.dumps(payload), text=True, capture_output=True,
                                    cwd=cwd or root, timeout=handlers[0]["timeout"],
                                    env={**environment, "CLAUDE_PROJECT_DIR": str(root), "QVOICE_WORKER_DIRECTORY": workers})
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        return json.loads(result.stdout)

    def decide(self, tool, args, **options):
        answer = self.run_hook("PreToolUse", tool, args, **options)
        return answer.get("hookSpecificOutput", {}).get("permissionDecision", "allow")

    def test_every_event_reaches_the_one_adapter(self):
        settings = json.loads(self.SETTINGS.read_text(encoding="utf-8"))
        self.assertEqual(set(settings["hooks"]), {"SessionStart", "SessionEnd", "SubagentStart", "SubagentStop",
                                                  "PreToolUse", "PostToolUse", "Stop"})
        for event, groups in settings["hooks"].items():
            for hook in (hook for group in groups for hook in group["hooks"]):
                self.assertEqual(hook["command"], 'python3 "$CLAUDE_PROJECT_DIR/scripts/hooks/claude_hook.py"', event)
        matcher = settings["hooks"]["PreToolUse"][0]["matcher"]
        for tool in (*EDIT_TOOLS, "Bash", "mcp__xcode__BuildProject", "mcp__terminal__run_in_terminal"):
            self.assertTrue(matches(matcher, tool), tool)
        self.assertFalse(matches(matcher, "Read"))
        # Permission grants are the maintainer's to add; the project file only restricts.
        self.assertEqual(set(settings["permissions"]), {"ask", "deny"})

    def test_commands_edits_and_connectors_allow_ask_or_deny(self):
        with tempfile.TemporaryDirectory(prefix="vocello claude hooks ") as tmp:
            repo = Path(tmp).resolve() / "repo"
            initialize_repo(repo)
            side = repo / ".claude/worktrees/side-1"
            subprocess.run(["git", "-C", str(repo), "worktree", "add", "-q", "-b", "claude/side-1", str(side)], check=True)
            push = {"command": "git push origin main"}
            for tool, args, options, expected in (
                ("Bash", {"command": "git status --short"}, {}, "allow"),
                ("Bash", push, {}, "ask"),
                ("Bash", {"command": "git push --force origin main"}, {}, "deny"),
                ("Bash", {"command": "git switch -c fixture"}, {}, "deny"),
                ("Bash", push, {"cwd": side}, "deny"),
                ("Bash", {"command": "scripts/dev.sh build"}, {"agent_id": "a"}, "deny"),
                ("Bash", {"command": "scripts/dev.sh build"}, {}, "allow"),
                ("Bash", {"command": 7}, {}, "ask"),
                ("mcp__terminal__run_in_terminal", push, {}, "ask"),
                ("mcp__terminal__run_in_terminal", {**push, "cwd": str(side)}, {}, "deny"),
                ("Edit", {"file_path": "docs/ROADMAP.md"}, {}, "deny"),
                ("Edit", {"file_path": "../docs/ROADMAP.md"}, {"cwd": repo / ".git"}, "deny"),
                ("Write", {"file_path": "docs/note.md"}, {}, "allow"),
                ("NotebookEdit", {"notebook_path": "docs/note.ipynb"}, {}, "allow"),
                ("Edit", {"file_path": "config/roadmap.json"}, {}, "allow"),
                ("Edit", {"file_path": "config/roadmap.json"}, {"agent_id": "a"}, "deny"),
                ("mcp__xcode__BuildProject", {}, {}, "deny"),
                ("mcp__github__create_pull_request", {}, {}, "ask"),
                ("mcp__github__create_pull_request", {}, {"agent_id": "a"}, "deny"),
            ):
                with self.subTest(tool=tool, args=args, options=options):
                    self.assertEqual(self.decide(tool, args, root=repo, **options), expected)

    def test_the_adapter_runs_under_the_system_interpreter(self):
        # Hook commands run bare `python3`, often the macOS system 3.9.
        system = shutil.which("python3", path="/usr/bin:/bin")
        if not system:
            self.skipTest("no system python3")
        self.assertEqual(self.decide("Bash", {"command": "git status"}, interpreter=system), "allow")
        self.assertEqual(self.decide("Bash", {"command": "git switch -c x"}, interpreter=system), "deny")

    def test_an_unreadable_call_asks_instead_of_locking_the_session(self):
        result = subprocess.run(["python3", str(HOOKS / "claude_hook.py")], input="not JSON", text=True,
                                capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"], "ask")

    def test_edits_report_generated_files_that_lag_without_echoing_input(self):
        with tempfile.TemporaryDirectory(prefix="vocello drift ") as tmp:
            repo = Path(tmp).resolve() / "repo"
            initialize_repo(repo)
            (repo / "Sources").mkdir()
            (repo / "Sources/Private.swift").write_text("private text")
            swift = {"file_path": str(repo / "Sources/Private.swift"), "new_string": "private text"}
            answer = self.run_hook("PostToolUse", "Write", swift, root=repo)
            self.assertIn("regenerate_project.sh", answer["hookSpecificOutput"]["additionalContext"])
            self.assertNotIn("private", json.dumps(answer).lower())
            self.assertEqual(self.run_hook("PostToolUse", "Write", {"file_path": "notes.md"}, root=repo), {})
            (repo / "QwenVoice.xcodeproj").mkdir()
            (repo / "QwenVoice.xcodeproj/project.pbxproj").write_text("// updated")
            self.assertEqual(self.run_hook("PostToolUse", "Write", swift, root=repo), {})

    def test_stop_reports_staged_whitespace_once(self):
        with tempfile.TemporaryDirectory(prefix="vocello stop ") as tmp:
            repo = Path(tmp).resolve() / "repo"
            initialize_repo(repo)
            (repo / "notes.md").write_text("trailing  \n")
            self.assertEqual(self.run_hook("Stop", root=repo), {})
            subprocess.run(["git", "-C", str(repo), "add", "notes.md"], check=True)
            self.assertEqual(self.run_hook("Stop", root=repo)["decision"], "block")
            self.assertEqual(self.run_hook("Stop", root=repo, stop_hook_active=True), {})

    def test_sessions_and_agents_are_tracked_and_told_their_rules(self):
        import io
        from unittest.mock import patch
        with patch.object(sys, "path", sys.path.copy()):
            hook = importlib_module(HOOKS / "claude_hook.py")
        with tempfile.TemporaryDirectory(prefix="vocello leases ") as tmp:
            workers, export = Path(tmp) / "workers", Path(tmp) / "env"
            environment = {"QVOICE_WORKER_DIRECTORY": str(workers), "CLAUDE_ENV_FILE": str(export)}
            identity = {"pid": 99999, "started": "Fri Nov 20 12:00:00 2026"}
            inspect = lambda pid: {**identity, "parent": 1, "command": "/opt/bin/claude"}

            def send(event, **extra):
                payload = {"hook_event_name": event, "session_id": "fixture", "cwd": str(ROOT), **extra}
                with patch.dict(os.environ, environment), patch.object(sys, "stdin", io.StringIO(json.dumps(payload))), \
                        patch.object(sys, "stdout", io.StringIO()) as output, \
                        patch.object(hook.active_workers, "owner", return_value=identity):
                    hook.main()
                    return json.loads(output.getvalue()), hook.active_workers.snapshot(
                        base=workers, inspect=inspect, session=hook.active_workers.key("fixture"))

            answer, seen = send("SessionStart", source="startup")
            self.assertIn("AGENTS.md: Start here", answer["hookSpecificOutput"]["additionalContext"])
            self.assertTrue(seen["trackingAvailable"])
            self.assertEqual(export.read_text(),
                             f"export QVOICE_WORKER_SESSION={hook.active_workers.key('fixture')}\n")
            answer, seen = send("SubagentStart", agent_id="a")
            self.assertIn("never push", answer["hookSpecificOutput"]["additionalContext"])
            self.assertEqual(seen["activeWorkers"], 1)
            self.assertEqual(send("SubagentStop", agent_id="a")[1]["activeWorkers"], 0)
            self.assertFalse(send("SessionEnd")[1]["trackingAvailable"])


class ClaudeHarnessTests(unittest.TestCase):
    AGENTS = {"vocello-swift-review": {"Read", "Grep", "Glob"},
              "vocello-xcresult-triage": {"Bash", "Read", "Grep", "Glob"}}

    def test_claude_reads_the_shared_instructions(self):
        # Once a CLAUDE.md exists, Claude Code loads AGENTS.md only through the import.
        for name in ("CLAUDE.md", "website/CLAUDE.md"):
            self.assertEqual((ROOT / name).read_text(encoding="utf-8").splitlines()[0], "@AGENTS.md")

    def test_skills_reviewers_and_rules_are_discoverable(self):
        skills = {path.parent.name: frontmatter(path) for path in (ROOT / ".claude/skills").glob("*/SKILL.md")}
        self.assertEqual(set(skills), ProjectSkillTests.SKILLS | {"vocello-parity"})
        for name, metadata in skills.items():
            self.assertEqual((metadata["name"], bool(metadata["description"])), (name, True))
        agents = {path.stem: frontmatter(path) for path in (ROOT / ".claude/agents").glob("*.md")}
        self.assertEqual({name: {tool.strip() for tool in meta["tools"].split(",")} for name, meta in agents.items()},
                         self.AGENTS)
        tracked = subprocess.run(["git", "ls-files"], cwd=ROOT, capture_output=True, text=True,
                                 check=True).stdout.splitlines()
        for rule, reference in RuleTests.RULES.items():
            path = ROOT / ".claude/rules" / rule
            patterns = re.findall(r'^  - "(.+)"$', path.read_text(encoding="utf-8").split("---\n", 2)[1], re.M)
            self.assertTrue(patterns)
            self.assertIn(reference, path.read_text(encoding="utf-8"))
            for pattern in patterns:
                if not pattern.startswith((".claude", "CLAUDE")):
                    self.assertTrue(any(fnmatch.fnmatch(name, pattern) for name in tracked), pattern)

    def test_personal_claude_files_stay_untracked(self):
        for name in (".claude/settings.local.json", ".claude/worktrees/agent-1/x"):
            self.assertEqual(subprocess.run(["git", "check-ignore", "-q", name], cwd=ROOT).returncode, 0, name)


class CodexHooksTests(unittest.TestCase):
    def run_hook(self, tool, args, event="PreToolUse"):
        config = json.loads((ROOT / ".codex/hooks.json").read_text())["hooks"]
        [handler] = [hook for group in config[event] if re.search(group.get("matcher", ""), tool)
                     for hook in group["hooks"]]
        with tempfile.TemporaryDirectory() as temp:
            payload = {"hook_event_name": event, "session_id": "fixture", "agent_id": "worker",
                       "cwd": str(ROOT / "docs"), "tool_name": tool, "tool_input": args}
            result = subprocess.run(["sh", "-c", handler["command"]], cwd=ROOT / "docs",
                                    input=json.dumps(payload), text=True, capture_output=True,
                                    timeout=handler["timeout"], env=dict(os.environ, QVOICE_WORKER_DIRECTORY=temp))
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)

    def test_codex_hook_routes_commands_and_connectors_without_approving(self):
        self.assertEqual(self.run_hook("Bash", {"command": "git status --short"}), {})
        for tool, args in (("Bash", {"command": "git switch -c fixture"}),
                           ("mcp__mobilebuildmcp__list_sims", {}),
                           ("mcp__mobilebuildmcp__session_set_defaults", {"persist": True}),
                           ("mcp__axiom__axiom_xcprof_record", {}),
                           ("mcp__memorydetective__recordTimeProfile", {})):
            result = self.run_hook(tool, args)
            self.assertEqual(result["hookSpecificOutput"]["permissionDecision"], "deny")
        self.assertEqual(self.run_hook("mcp__axiom__axiom_xcprof_analyze", {}), {})
        self.assertEqual(self.run_hook("mcp__mobilebuildmcp__get_coverage_report", {}), {})
        for tool in ("github__create_issue", "github_create_issue", "github_add_comment_to_issue",
                     "github_update_ref", "github_rerun_workflow_job", "vercel_create_deployment",
                     "hugging_face_dynamic_space", "hugging_face_hf_job_run", "hugging_face_hf_repo_write_files"):
            message = self.run_hook("mcp__codex_apps__" + tool, {})
            self.assertIn("authorization", message["systemMessage"])
            self.assertNotIn("permissionDecision", message["hookSpecificOutput"])
        for tool in ("github_get_issue", "vercel_list_deployments", "hugging_face_hf_models_search",
                     "hugging_face_hf_repo_info", "hugging_face_hf_job_get"):
            self.assertEqual(self.run_hook("mcp__codex_apps__" + tool, {}), {})

    def test_post_patch_reports_membership_drift_without_echoing_input(self):
        self.assertNotIn("decision", self.run_hook("apply_patch", {}, "PostToolUse"))
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            initialize_repo(root)
            (root / "Sources").mkdir()
            (root / "Sources/Private.swift").write_text("private text")
            result = invoke("codex_hook.py", {"command": "private text"}, tool_name="apply_patch",
                            root=root, event="PostToolUse")
            output = json.loads(result.stdout)
            self.assertEqual(set(output), {"hookSpecificOutput"})
            self.assertEqual(output["hookSpecificOutput"]["hookEventName"], "PostToolUse")
            self.assertIn("regenerate_project.sh", output["hookSpecificOutput"]["additionalContext"])
            self.assertNotIn("private", result.stdout.lower())

    def test_codex_patch_checks_every_destination_relative_to_cwd(self):
        patch = "*** Begin Patch\n*** Add File: ordinary file.md\n+text\n"
        self.assertEqual(self.run_hook("apply_patch", {"command": patch + "*** End Patch"}), {})
        for header in ("*** Update File: ROADMAP.md", "*** Delete File: INDEX.md",
                       "*** Update File: notes.md\n*** Move to: ../benchmarks/HISTORY.md"):
            result = self.run_hook("apply_patch", {"command": patch + header + "\n*** End Patch"})
            self.assertEqual(result["hookSpecificOutput"]["permissionDecision"], "deny")
        self.assertEqual(invoke("codex_hook.py", {"command": "bad patch"}, tool_name="apply_patch").returncode, 2)

    def test_codex_stop_only_blocks_staged_whitespace_once(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            initialize_repo(root)
            script = fixture_hooks(root) / "codex_hook.py"
            payload: dict[str, object] = {"hook_event_name": "Stop", "cwd": str(root)}

            def stop():
                result = subprocess.run(["python3", str(script)], input=json.dumps(payload), text=True,
                                        capture_output=True, cwd=root, check=True)
                return json.loads(result.stdout)

            (root / "ordinary.md").write_text("trailing whitespace  \n")
            self.assertEqual(stop(), {})
            subprocess.run(["git", "add", "ordinary.md"], cwd=root, check=True)
            self.assertEqual(stop()["decision"], "block")
            payload["stop_hook_active"] = True
            self.assertEqual(stop(), {})

    def test_codex_session_and_worker_context(self):
        for event, phrase in (("SessionStart", "AGENTS.md"), ("SubagentStart", "Read only")):
            context = self.run_hook("", {}, event)["hookSpecificOutput"]
            self.assertEqual(context["hookEventName"], event)
            self.assertIn(phrase, context["additionalContext"])
        for event in ("SubagentStop", "SessionEnd"):
            self.assertEqual(self.run_hook("", {}, event), {})


class ProjectSkillTests(unittest.TestCase):
    SKILLS = {"vocello-ios-validation", "vocello-macos-ui", "vocello-device-diagnostics",
              "vocello-benchmark", "vocello-debug", "vocello-release-readiness",
              "vocello-audio-qc"}

    def test_codex_discovers_shared_skills_and_native_workflow(self):
        skills = ROOT / ".agents/skills"
        self.assertEqual({path.name for path in skills.iterdir() if path.is_dir()}, self.SKILLS | {"vocello-workflows"})
        workflow = frontmatter(skills / "vocello-workflows/SKILL.md")
        self.assertEqual(workflow["name"], "vocello-workflows")
        self.assertTrue(workflow["description"])
        for name in self.SKILLS:
            self.assertTrue((skills / name / "SKILL.md").samefile(PLUGIN / "skills" / name / "SKILL.md"))

    def test_skill_references_and_qc_examples(self):
        # Parse examples without executing anything supplied by the skill.
        import shlex
        from unittest.mock import patch

        with patch.object(sys, "path", sys.path.copy()):
            parser = importlib_module(ROOT / "scripts/qc.py").build_parser()
        for path in sorted((ROOT / ".agents/skills").glob("*/SKILL.md")):
            body = path.read_text()
            for ref in re.findall(r"(?<![\w/])(?:docs|scripts|config|benchmarks|\.agents)/[\w./-]+\.(?:py|sh|md|json)\b", body):
                self.assertTrue((ROOT / ref).is_file(), f"{path.parent.name}: {ref}")
            examples = re.findall(r"`scripts/dev\.sh qc ([^`]+)`", body)
            for example in examples:
                with self.subTest(skill=path.parent.name, example=example):
                    args = parser.parse_args(shlex.split(example))
                    if args.command == "gate":
                        self.assertTrue(args.run and args.lane and not args.legacy_exit)
                    if getattr(args, "action", None) == "score-bridge":
                        self.assertTrue(args.cache_only)
            if path.parent.name == "vocello-audio-qc":
                self.assertIn("report --run RUN --inputs", examples)
                self.assertIn("gate --lane LANE --run RUN --json", examples)

    def test_audio_skill_coverage_tracks_active_calibration(self):
        from qc import detectors, fit, store

        layout = store.Layout(ROOT)
        config = detectors.load_config(layout)
        thresholds = fit.latest_thresholds(layout)
        assert thresholds is not None
        body = (PLUGIN / "skills/vocello-audio-qc/SKILL.md").read_text()
        self.assertIn(thresholds.name, body)
        self.assertEqual(store.read_json(thresholds)["scoringSHA256"], detectors.scoring_identity(layout)["sha256"])
        levels = fit.levels_for(layout, thresholds)
        self.assertTrue(levels)
        self.assertFalse(any("fail" in table.values() for table in levels.values()))
        languages = set().union(*(table.keys() for table in levels.values()))
        self.assertTrue(languages.isdisjoint({"japanese", "russian"}))
        for detector in ("identity.drift", "prosody.pitch"):
            self.assertFalse(set(levels[detector].values()) - {"report-only"})
        for lane in set(config["lanes"]) - {"controls"}:
            required = detectors.gated_detectors(config, lane)
            counts = {lang: sum(levels[key].get(lang) in {"warn", "fail"} for key in required)
                      for lang in languages}
            full = sorted(lang for lang, count in counts.items() if count == len(required))
            self.assertIn(f"| {lane} | {max(counts.values())}/{len(required)} | {', '.join(full) or 'none'} |", body)

    def test_advisory_status_agrees_across_workflows(self):
        rubric = json.loads((ROOT / "config/qc/multimodal-rubric-v2.json").read_text())
        self.assertTrue(rubric["neverGates"])
        self.assertEqual(rubric["status"], "report-only-advisory")
        for name in ("vocello-workflows", "vocello-audio-qc"):
            body = (ROOT / ".agents/skills" / name / "SKILL.md").read_text()
            self.assertIn("uncalibrated", body)
            self.assertNotIn("the calibrated judge", body)

    def test_skills_use_antigravity_plugin_discovery_and_supported_metadata(self):
        skills = sorted((PLUGIN / "skills").glob("*/SKILL.md"))
        self.assertEqual({p.parent.name for p in skills}, self.SKILLS)
        for path in skills:
            with self.subTest(skill=path.parent.name):
                metadata = frontmatter(path)
                self.assertEqual(set(metadata), {"name", "description"})
                self.assertEqual(metadata["name"], path.parent.name)
                self.assertTrue(metadata["description"])
                body = path.read_text(encoding="utf-8")
                self.assertNotIn("$ARGUMENTS", body)
                self.assertIn("scripts/", body)
                self.assertEqual([p.name for p in path.parent.iterdir()], ["SKILL.md"])


class SubagentTests(unittest.TestCase):
    WRITE_TOOLS = {"edit_file", "write_file", "invoke_subagent", "swarm", "Edit", "Write"}

    def test_project_subagents_are_read_only_antigravity_definitions(self):
        agents = sorted((PLUGIN / "agents").glob("*.md"))
        self.assertEqual({p.stem for p in agents}, {"vocello-swift-review", "vocello-xcresult-triage"})
        for path in agents:
            with self.subTest(agent=path.stem):
                metadata = frontmatter(path)
                self.assertEqual(metadata["name"], path.stem)
                self.assertTrue(metadata["description"])
                self.assertEqual(metadata["subagent"], "true")
                self.assertEqual(metadata["mainAgent"], "false")
                tools = {tool.strip() for tool in metadata["tools"].strip("[]").split(",") if tool.strip()}
                self.assertFalse(tools & self.WRITE_TOOLS)
                self.assertIn("read_file", tools)
                if path.stem == "vocello-swift-review":
                    self.assertNotIn("run_command", tools)


class RuleTests(unittest.TestCase):
    RULES = {"native.md": "docs/reference/native-engineering.md",
             "tooling.md": "docs/reference/tooling-and-evidence.md"}

    def test_domain_guidance_is_glob_scoped_and_under_size_budget(self):
        manifest = json.loads((PLUGIN / "plugin.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["name"], "vocello")
        instructions = (ROOT / "AGENTS.md").read_text(encoding="utf-8")
        self.assertTrue(instructions.startswith("# AGENTS.md\n"))
        self.assertLess(len(instructions.encode("utf-8")), 24000)
        tracked = set(subprocess.run(["git", "ls-files"], cwd=ROOT, capture_output=True, text=True,
                                     check=True).stdout.splitlines())
        for rule, relative in self.RULES.items():
            with self.subTest(rule=rule):
                self.assertIn(relative, instructions)
                rule_path = PLUGIN / "rules" / rule
                self.assertTrue(rule_path.is_file())
                meta = frontmatter(rule_path)
                self.assertEqual(meta["trigger"], "glob")
                patterns = [p.strip() for p in meta["globs"].strip('"').split(",") if p.strip()]
                self.assertTrue(patterns)
                for pattern in patterns:
                    rel_pattern = pattern.removeprefix("**/")
                    with self.subTest(pattern=pattern):
                        self.assertTrue(any(fnmatch.fnmatch(name, rel_pattern) for name in tracked)
                                        or rel_pattern in ("AGENTS.md", ".agents/**"), pattern)
                self.assertIn(relative, rule_path.read_text(encoding="utf-8"))
        self.assertEqual({p.name for p in (PLUGIN / "rules").iterdir()}, set(self.RULES))
        website = (ROOT / "website/AGENTS.md").read_text(encoding="utf-8")
        self.assertIn("../AGENTS.md", website)
        self.assertLess(len(website.encode("utf-8")), 24000)

    def test_codex_can_load_the_full_website_instruction_chain(self):
        # Codex shares project_doc_max_bytes across the root and nested AGENTS.md files.
        chain = (ROOT / "AGENTS.md", ROOT / "website/AGENTS.md")
        self.assertLessEqual(
            sum(path.stat().st_size for path in chain), 32 * 1024,
            "Move implementation details into the linked guides so website instructions fit in Codex.",
        )

    @unittest.skipIf(sys.version_info < (3, 11), "tomllib requires Python 3.11")
    def test_codex_project_scope_and_review_profiles(self):
        import tomllib

        config = tomllib.loads((ROOT / ".codex/config.toml").read_text())
        self.assertEqual(config, {"agents": {"max_concurrent_threads_per_session": 3}})
        for path in (ROOT / ".codex/agents").glob("*.toml"):
            profile = tomllib.loads(path.read_text())
            self.assertEqual(profile["name"], path.stem)
            self.assertTrue(profile["description"] and profile["developer_instructions"])
            self.assertTrue((PLUGIN / "agents" / (path.stem + ".md")).is_file())


if __name__ == "__main__":
    unittest.main()
