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
