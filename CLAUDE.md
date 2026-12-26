@AGENTS.md

# Claude Code in this checkout

- Load `vocello-parity` before any parity, replay or kernel work. The other `vocello-*` skills cover
  audio QC, debugging, benchmarks, macOS UI, iOS validation, device diagnostics and releases.
- `.claude/settings.json` sends every hook to `scripts/hooks/claude_hook.py`. A refusal states the
  rule it applies. Follow it instead of looking for another route. An approval prompt does not
  replace the maintainer's request.
- Builds, tests and device work go through repository scripts, never the Xcode, MobileBuildMCP or
  Simulator tools. Use Axiom, Sosumi and Apple documentation for reference.
- The lead works on `main` in the main checkout. Subagents and desktop side sessions work in linked
  worktrees on `worktree-*` or `claude/*` branches. The hooks hold them to the agent rules.
- Before a measured lane, stop every subagent and run `python3 scripts/active_workers.py status`.
- Run long lanes with `run_in_background` and wait for the notification.
- After substantive Swift changes run the `vocello-swift-review` agent, then record its trailer.
  Use `vocello-xcresult-triage` for a finished native run.
