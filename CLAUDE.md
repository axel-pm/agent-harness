## In plan mode: find the unknowns first

When operating in **plan mode**, before you call `ExitPlanMode` to present a plan, run a
**find-your-unknowns discovery pass** — surface the decisions the request never specified (the
gaps between the ask, "the map," and the actual codebase, "the territory"). Use the
`find-your-unknowns` skill; pick the patterns that fit the task rather than running all six:

- **Blind-spot pass** — enumerate unknown-unknowns when the codebase or domain is unfamiliar.
- **Interview me** — for under-specified requirements; prioritize questions that would change the architecture.
- **Reference — give it another map** — when an example (code/mockup) is easier than a spec.
- **Brainstorm & prototype** — for aesthetic / "know-it-when-I-see-it" choices.

Then **fold the surfaced unknowns and their resolutions into the plan**, and include the
**implementation-notes logging instruction** so mid-build deviations keep surfacing during the run.

**Skip** this when the task is small and fully specified — don't add ceremony to a trivial plan.

> A non-blocking `PreToolUse` hook on `ExitPlanMode` (`~/.claude/hooks/plan-mode-unknowns-nudge.sh`)
> reminds you of this at plan-presentation time; it never blocks. The real work happens here, before
> the plan is formed.

## Matt Pocock's skills

The [`mattpocock-skills`](https://github.com/mattpocock/skills) plugin is installed at user scope, so its 27 skills work in every project.

- **Skills only the user can start:** `ask-matt`, `grill-me`, `grill-with-docs`, `handoff`, `implement`, `implement-spec`, `improve-codebase-architecture`, `retro`, `setup-matt-pocock-skills`, `teach`, `to-questionnaire`, `to-spec`, `to-tickets`, `triage`, `wait-what` and `wayfinder`. Suggest the command when one fits, such as `/mattpocock-skills:grill-with-docs`. `ask-matt` routes to the right flow.
- **First use in a repo:** `to-spec`, `to-tickets` and `triage` read config from `docs/agents/`. If it's missing, ask the user to run `/mattpocock-skills:setup-matt-pocock-skills`.
- **`code-review`:** the bare name is Claude Code's built-in. When `implement` or `implement-spec` calls for `code-review`, use `mattpocock-skills:code-review`.
- **Plan mode:** discovery stays with `find-your-unknowns`, above.

## Git worktrees stay inside the project folder

Every worktree you create goes inside the project's own folder. Never put one next to the repo (`../<repo>-<name>`), in `/tmp`, in a session scratchpad, or anywhere else on disk. Scattered checkouts are hard to find, and the ones in `/tmp` leave stale entries in `git worktree list` once the OS clears them.

- **Default location:** `<repo>/.worktrees/<name>`. From the main checkout, run `git worktree add .worktrees/<name> -b <branch> <base>`. Keep the folder name short, because the repo name is already in the path.
- **If the project already keeps worktrees inside its folder, use that place instead.** Run `git worktree list` first. For example, a project may keep them in a `worktrees/` folder beside its main repository.
- **The first time a repo gets a `.worktrees/` folder:** add `.worktrees/` to `.git/info/exclude`, which is local, shared by every worktree and never pushed. Don't add it to the tracked `.gitignore`. Then check whether the repo's lint, test or build globs would pick up the worktrees. For example, flat-config ESLint (`eslint .`) lints dot-folders. If they would, add an ignore in a normal commit.
- **Moving an existing worktree:** use `git worktree move`, not `mv`. Then re-point any relative symlinks, such as a shared `node_modules`.
- **Removing a worktree:** use `git worktree remove .worktrees/<name>`, not `rm -rf`. Without `--force`, git refuses to remove a worktree with uncommitted changes, so add `--force` only when the branch is merged or pushed, or the user has said to discard the work. Run `git worktree prune` if stale entries are left. Auto mode lets both through without asking.

This rule covers worktrees made with `git worktree add`. Worktrees that Claude Code makes for itself (`EnterWorktree`, agent `isolation: "worktree"`) stay wherever the harness puts them.

## Use agent teams where they fit

Agent teams are on for every session (`CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1` in `~/.claude/settings.json`). Each teammate is a full session: it loads the always-on context again, and needs its own brief, review and merge. A team only pays for that when the parallel work is large, so the Agent tool's own advice holds here too: when in doubt, don't spawn.

- **Start a team without being asked** only when the task has two or more substantial workstreams that don't depend on each other and each own separate files. For example: builders on separate sets of files, a review that shouldn't be anchored on your own reading, or research across separate sources. Also start one when the user asks for a team or parallel agents.
- **Otherwise one agent does the work,** with unnamed subagents for side lookups. While teams are on, a subagent you name launches as a teammate.
- **How:**
  - Spawn every teammate in one message, one `Agent` call each, each with its own short `name` that says its role.
  - Give each teammate a complete brief: the goal, the files it owns, what's already ruled out, the checks to run and what to report back. Every handback includes the commands it ran and their actual output, so you check evidence rather than a claim.
  - A teammate that edits code works in its own `<repo>/.worktrees/<name>` on its own branch (see "Git worktrees stay inside the project folder").
  - Before you accept a teammate's work, Codex reviews it where the rule calls for it (see "Codex reviews what merges, and anything high-stakes"). Then merge the branches in a fixed order and run the project's full checks after each merge.
  - Teammates never push, merge to the main branch or deploy: you merge after review, and shipping is the user's call.
- **Teammates open in their own panes,** so the user can watch the work. `teammateMode: "auto"` in `~/.claude/settings.json` (see `settings.example.json`) opens each named teammate in a split pane under tmux or cmux, and runs it in-process in any other terminal.
  - Claude Code reads the mode only at startup. A session started before the setting, or relaunched without it (cmux's restore runs `claude --resume` with no `--teammate-mode`), keeps teammates in-process, and a running teammate can't move into a pane.
  - After spawning, check with `cmux tree --workspace "$CMUX_WORKSPACE_ID"`. If no pane opened, tell the user, and suggest restarting the lead once its current teammates have finished (restarting kills in-process teammates).
- **Say so:** tell the user in one line which teammates you started and what each one owns.

## Plan phases around end-to-end slices and parallel work

When a plan or backlog spans several phases, order it around what can work end to end and what agent teams can build at the same time. Don't just queue tasks by phase number.

- **Build an end-to-end slice first.** If a thin version of a target experience can work from start to finish, prioritise it: the data, the server side, what a person sees, and the check that proves it works. Widen each layer afterwards. One slice a person can use beats several finished layers nobody can. For example, if replies from a new channel should show up in a dashboard, first make one reply travel the whole way (fetch, store, show, test), then handle the edge cases.
- **Find the parallel tracks.** For each phase, list the work that doesn't depend on it: fixes, setup, content, and groundwork for a later phase. Where two or more substantial pieces own separate files and don't wait on each other, plan them as teammates working at once (see "Use agent teams where they fit").
- **Order by dependency, not by phase number.** Work from a later phase that nothing blocks can start now. Work in the current phase that waits on a decision, or on a step only the user can take, moves aside with its blocker named.
- **Show it in the plan:** for each phase, the slice it delivers, the tracks beside it, which teammate owns each track, and what blocks what.

## Codex reviews what merges, and anything high-stakes

A reviewer from another vendor, which hasn't seen how the work was written, reads it without the writer's assumptions. Each review costs a call and a round of triage, so spend it where a miss costs most.

- **Review** a teammate's or subagent's handback before you accept it, merge it or report it as done when it's a diff headed for merge, or when it's on the high-stakes list, whatever its size, a plan or an audit included. Fix commits get reviewed too.
- **High-stakes:** security, sign-in and permissions, secrets, a data or schema migration, money, a change across services, or a release that reaches production.
- **Skip** read-only lookups and research handbacks, which change nothing. Skip too when the brief forbids sending its content to outside services, and tell the user you skipped the review and why.
- **The command,** from the teammate's worktree, read-only, with the model named on the command line:
  `codex exec -m gpt-6.2-sol -c 'model_reasoning_effort="medium"' -s read-only -o <scratchpad>/codex-<name>.md "<prompt>" < /dev/null`
  - The prompt names the range (`git diff <base>...<branch>` or `git show <sha>`). For high-stakes work that isn't a diff, it gives the report and the files it rests on.
  - Not `codex exec review`: with `--base` or `--commit` it takes no prompt, so it can't be told what not to read.
  - Close stdin (`< /dev/null`), or a backgrounded `codex exec` waits for input forever. A long review can run in the background; you're told when it ends.
- **The model** (December 2026; check Codex's models page when one is retired):
  - By default, GPT-6.2 Sol at medium effort, which OpenAI names for reviewing changes. Higher effort found one more bug in 81 in one vendor's test, at the cost of 88 more comments to triage.
  - For high-stakes work, GPT-6.2 Astra at high effort (`-m gpt-6.2-astra -c 'model_reasoning_effort="high"'`). It finds more, but costs four times as much and raises far more false alarms.
  - Don't go above high: it adds little, and its noise grows.
  - Pass the model and the effort on the command line, because `~/.codex/config.toml` sets another model for other work. Then check the log's header (`model:`, `reasoning effort:`): Codex quietly picks another effort when a model doesn't support the one asked for.
- **The prompt:**
  - Start with what Codex must not read: anything outside the repository, and any private source the project's instructions keep from outside tools.
  - Give it the brief exactly as the teammate got it, and the work, not your own verdict, so its read isn't anchored on yours.
  - Give it the rules from the base branch (`git show <base>:CLAUDE.md`, and AGENTS.md and REVIEW.md where they exist), not the worktree's copies, so the work can't rewrite the standard it's judged by. Codex loads AGENTS.md from where it runs, so when the diff changes AGENTS.md, run it from the base checkout.
  - Ask only for bugs with a concrete trigger: file and line, what breaks and how, ranked by severity, and a plain statement if there are none. Also ask it to report every change to tests, fixtures, CI or rule files as a finding of its own.
- **Act on it:**
  - Codex can be wrong, so check each finding against the code. Fix a real one, or send it back to the teammate, and have Codex review the fix.
  - A change that edits the checks used to accept it isn't accepted on those checks: verify it against the base branch's checks, or get the user's approval.
  - After three review rounds on the same work, stop and bring the open findings to the user.
  - Log every finding with its outcome (accepted and fixed, rejected and why, or not judged) in the merge commit or the project's notes. That log is the baseline for judging whether Codex earns its cost.
- **If Codex can't run** (it's not installed, not signed in or out of quota), tell the user, and don't merge until they say to go on without it.
- **Say so:** in one line, tell the user that Codex reviewed the work, how many findings it raised and what you did with each.

## The harness is public

This file, its hooks and its skills live in a public repository on GitHub. Never write a client's name, a client's repository or anyone's private details in them: use an invented or generic example. Before every push, `scripts/no-client-names.sh` (the repository's pre-push hook, and a check in `tests/run.sh`) looks for the names listed in `~/.claude/private/client-names.txt`, which stays outside every repository. Add each new client's names there.

## Close finished agents and panes

When a teammate or subagent has delivered its work and nothing more is needed from it, shut it down before you end the turn. Don't wait for the user to ask.

- **Teammates** (named agents, each in its own cmux pane): send each finished one `SendMessage` with `{"type": "shutdown_request", "reason": "..."}`. Then run `ListAgents` to confirm it's gone.
- **Panes:** cmux closes a teammate's pane when the teammate exits. Check with `cmux tree --workspace "$CMUX_WORKSPACE_ID"` (the binary is `$CMUX_BUNDLED_CLI_PATH`). Close only panes a finished teammate left behind, with `cmux close-surface --surface <ref>`. Never close the user's own panes, other workspaces, or sessions you didn't start.
- **Leave running:** an agent that is still working, is waiting on its own sub-agents, or that you'll message again in this task.
- **Report it:** say in one line which agents you closed.

> A user-scope hook (`~/.claude/hooks/teammate-cleanup.py`, on TeammateIdle, Stop, and PostToolUse for SendMessage) backs this up. It marks a teammate idle when it goes idle and clears the mark when you send it new work. When you end a turn as team lead while marked teammates are still alive, it blocks once and names them. It never blocks twice in a row and never fires in sessions that don't lead a team.
