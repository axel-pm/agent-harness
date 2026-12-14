# agent-harness

The global layer of the harness I run around Claude Code: the instructions, hooks, skills and subagent that every session on my machine loads. `~/.claude` and `~/.codex/AGENTS.md` link to this repository, so what's here is what runs.

The build note explains why each part exists: [Building a harness so a team of one can trust its coding agents](https://www.axelsooriah.com/builds/agent-harness).

## What's in it

| Path | What it does |
|---|---|
| `CLAUDE.md` | Global instructions: find the decisions a request never made before presenting a plan; use the `mattpocock-skills` plugin; keep worktrees inside the project; when to run an agent team; plan around end-to-end slices and parallel work; when and how Codex reviews work; keep client names out of this public repository; close finished agents and panes. |
| `AGENTS.md` | Global instructions for Codex, linked to `~/.codex/AGENTS.md`. Says how to use the `mattpocock-skills` plugin. |
| `hooks/plan-mode-unknowns-nudge.sh` | `PreToolUse` hook on `ExitPlanMode`. Reminds the agent of the discovery pass as it presents a plan. It never blocks. |
| `hooks/codex-exec-guard.py` | `PreToolUse` and `PreSkillShellCommand` hook on Bash. Refuses `codex exec review`, and any `codex exec` without `-m`, `model_reasoning_effort`, `-s read-only` or `< /dev/null`, in every session. |
| `hooks/teammate-guard.py` | `PreToolUse` and `PreSkillShellCommand` hook on Bash. It refuses `git push`, a merge or pull into `main`, a Vercel deploy and `supabase db push` in teammate and subagent sessions: a payload with `agent_type` or `agent_id`, or a Claude Code process started with `--agent-id`, `--team-name` or `--parent-session-id`, as a teammate in its own pane is. The lead is never refused, in a worktree or not. If `ps` fails, it refuses every session, as it can't tell them apart. |
| `hooks/teammate-cleanup.py` | `TeammateIdle`, `PostToolUse` on `SendMessage` and `Stop` hook. When teammates have newly gone idle and are still running, it blocks the lead's turn from ending once, names them, and asks the lead whether they're finished. |
| `hooks/shellwords.py` | Not a hook. The shell-command splitter both guards share, so they read quoting, `cd ... &&` chains and here-documents the same way. |
| `hooks/session-log-start.sh` | `SessionStart` hook. Tells the session where the log is and how many auto-drafted entries are waiting for review. |
| `hooks/session-log-end.sh`, `hooks/session-log-summarize.py` | `SessionEnd` hook. Passes the new part of the transcript, without tool output, to a headless `claude -p` run with no tools. If something worth keeping happened, it appends a dated draft to the log. |
| `agents/detrope.md` | A subagent that strips the tells of AI writing from prose. A packaged version is [deslopify](https://github.com/axel-pm/deslopify). |
| `skills/find-your-unknowns` | The discovery pass: six prompt patterns for finding the decisions a plan leaves open. |
| `skills/deploy` | `/deploy`, which only you can start: build, run a security audit (secrets in git and in what ships, dependency advisories, the project's tests, a review of the code being promoted, and the project's own `audit:security` script if it has one), run the end-to-end tests if the project has them, ask you once, then fast-forward `dev` into `main` and deploy on Vercel. A failure or a no stops it, and so does an audit blocker unless you pass `skip-audit`. If the project defines `audit:security`, it also runs that against production after the deploy. |
| `skills/video-to-skill` | Watches a tutorial and writes a skill from it. Also packaged as [watch & learn](https://github.com/axel-pm/watch-n-learn). |
| `skills/video-essence` | Watches a reference video and turns its style into a spec for something else. |
| `scripts/no-client-names.sh` | This repository is public. The guard fails if a client's name is in its files or history, and blocks a push that would publish one. The names live outside every repository, in `~/.claude/private/client-names.txt`. |
| `settings.example.json` | The hook wiring, and the permission rules that make auto mode block a production deploy (`vercel deploy --prod`, `vercel --prod` or `git push origin main`) or a database migration (`supabase db push`) that the agent starts on its own, and let it remove a project's worktrees without asking. |

## Enforced or only asked

The permission rules are enforced: in auto mode, Claude Code blocks a production push or deploy, or a database migration, that the agent starts on its own. Its built-in rules do part of that, and the example settings add explicit soft-deny entries for `vercel deploy --prod`, its shorthand `vercel --prod`, `git push origin main` and `supabase db push`. A command the user explicitly asked for, such as a push from a typed `/deploy`, goes through without a prompt. `/deploy` starts only when you type it, because its frontmatter sets `disable-model-invocation`.

Two hooks refuse commands outright, whatever the agent intends, and fail closed (`onFailure: "block"`). `codex-exec-guard.py` refuses `codex exec review`, and any `codex exec` missing the model, effort, read-only sandbox or closed stdin, in every session (it sees only the command Claude runs, not a call inside a script). `teammate-guard.py` refuses `git push`, a merge or pull into `main`, Vercel deploys and `supabase db push` in teammate and subagent sessions. Other deploy tools are covered only by the rule in `CLAUDE.md`.

The rest of this repository is a request the agent can skip. `/deploy` asks you once before shipping, but that question is a request in the skill, not enforcement. The plan hook reminds and never blocks, `/deploy` runs its checks only when invoked, and `CLAUDE.md` is an instruction.

The checks that decide whether work ships, such as CI, validators and tool allowlists for headless agents, live in each project's own repository.

## Install

```sh
git clone https://github.com/axel-pm/agent-harness ~/Projects/agent-harness
~/Projects/agent-harness/install.sh
```

To push changes, link the client-name guard as the pre-push hook: `ln -s ../../scripts/no-client-names.sh .git/hooks/pre-push`.

`install.sh` symlinks each file into `~/.claude`, and `AGENTS.md` into `~/.codex`, and moves anything it replaces to `~/.claude/backups/`. It doesn't touch `settings.json`: merge what you want from `settings.example.json` by hand.

`CLAUDE.md` and `AGENTS.md` both point at [Matt Pocock's skills](https://github.com/mattpocock/skills), which `install.sh` doesn't install. They're plugins:

```sh
claude plugin install mattpocock-skills@claude-plugins-official
codex plugin marketplace add mattpocock/skills
codex plugin add mattpocock-skills@mattpocock
```

The session-log hooks do nothing until you configure them. Copy `hooks/session-log.example.env` to `~/.claude/session-log/config.env` and set `SESSION_LOG_FILE`. The config can also limit the hooks to one folder and swap in your own summariser prompt and start note. Keep those files out of this repository.

## Tests

`tests/run.sh` checks the hooks' output, what the summariser lets through to the model, and the installer, and it validates each skill's frontmatter. CI runs it with shellcheck on every push.

Nothing here measures whether the discovery pass changes plans, or whether the log saves repeated corrections.

## Adding and pruning rules

Rules are cheap to add and rarely removed, and every line in `CLAUDE.md` costs context in every session and every teammate. So a new rule cites at least two incidents in its commit message, and says when it applies and why. Once a month, run `/doctor prompt-audit` and prune what no longer earns its place. Each section of `CLAUDE.md` carries a review date in an HTML comment, which Claude Code strips before loading; update it when you review the section.

## License

MIT
