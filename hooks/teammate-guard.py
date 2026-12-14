#!/usr/bin/env python3
"""Teammates and subagents never push, merge to main or deploy: the hook behind that rule
(CLAUDE.md, "Use agent teams where they fit"). Only the lead does those, when the user
asks.

A PreToolUse hook for Bash, and a PreSkillShellCommand hook for commands a skill injects.
In a teammate or subagent session it refuses, with exit 2 and a one-line reason on stderr:
  - any `git push`
  - `git merge` or `git pull` on main or master, including right after
    `git checkout main` / `git switch main` in the same command, and any merge or pull
    that names its repository with --git-dir, --work-tree, GIT_DIR or GIT_WORK_TREE
  - a Vercel deploy: `vercel`, `vercel deploy`, `redeploy`, `promote` or `rollback`
  - `supabase db push`
It reads `git -C <dir>` and other git options before the subcommand, follows `cd ... &&`
chains, and sees through npx, bunx and `pnpm|yarn|npm dlx|exec`.

A session counts as a teammate or subagent when:
  - the payload has agent_type or agent_id: a subagent, or a teammate running inside the
    lead's process (both seen live on 14 Dec 2026);
  - its Claude Code process was started with --agent-id, --team-name or --parent-session-id,
    as Claude Code starts a teammate in its own pane; the hook reads its ancestor processes'
    command lines up to the nearest Claude Code one;
  - or CLAUDE_CODE_USER_DELEGATED_SESSION is set.
Every other session is the lead, which the user talks to, and is never refused: which folder a
command runs in says nothing about who runs it. Until 14 Dec 2026 any command inside a
.worktrees/ folder was refused, which stopped the lead pushing a branch the user asked for.
"""
import json
import os
import re
import subprocess
import sys

MAIN_BRANCHES = {"main", "master"}
# git options before the subcommand that take the next word as their value.
GIT_VALUE = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env", "--super-prefix",
             "--attr-source"}
# vercel options that take the next word as their value (global and deploy options).
VERCEL_VALUE = {"--cwd", "-A", "--local-config", "-Q", "--global-config", "-S", "--scope", "-t", "--token",
                "--team", "-T", "-e", "--env", "-b", "--build-env", "-m", "--meta", "--target", "--regions",
                "--archive"}
VERCEL_DEPLOYS = {"deploy", "redeploy", "promote", "rollback"}
SUPABASE_VALUE = {"--workdir", "--profile", "-o", "--output", "--dns-resolver", "--network-id"}
RISKY = re.compile(r"\bgit\b.*\b(push|merge|pull)\b|\bvercel\b|\bsupabase\b.*\bdb\b.*\bpush\b", re.S)
UNKNOWN = object()  # a branch this command switched to that can't be read from the text
DETACHED = object()  # HEAD detached by this command: a merge there isn't a merge on main
REPO_SELECTORS = ("--git-dir", "--work-tree")
REPO_SELECTOR_VARS = ("GIT_DIR=", "GIT_WORK_TREE=")
# The flags Claude Code starts a teammate's own process with, when the teammate gets its own pane.
TEAMMATE_FLAGS = ("--agent-id", "--team-name", "--parent-session-id")


def ancestors():
    """The command lines of this hook's ancestor processes, nearest first, or None if ps can't
    give them."""
    try:
        r = subprocess.run(["ps", "-A", "-ww", "-o", "pid=,ppid=,command="], capture_output=True, text=True,
                           errors="replace", timeout=5)  # a process line that isn't UTF-8 can't crash the hook
    except (OSError, subprocess.SubprocessError):
        return None
    if r.returncode != 0:
        return None
    out = r.stdout
    procs = {}
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
            procs[int(parts[0])] = (int(parts[1]), parts[2] if len(parts) > 2 else "")
    chain, pid = [], os.getppid()
    while pid >= 1 and pid in procs and len(chain) < 64:  # pid 1 too: Claude Code as a container's first process
        pid, cmd = procs[pid][0], procs[pid][1]
        chain.append(cmd)
    return chain or None


def is_claude(words):
    """Whether a command line is Claude Code's own process: `claude` (or a script of that name
    run by an interpreter), a versioned binary under .../claude/versions/, or the npm package's
    entry point (.../@anthropic-ai/claude-code/cli.js). The two paths are looked for in every word, as a folder
    name with a space or a node option can push them further along."""
    return any(os.path.basename(w) == "claude" for w in words[:2]) or \
        any("/claude/versions/" in w or w.endswith(("/@anthropic-ai/claude-code/cli.js", "/@anthropic-ai/claude-code/cli.mjs")) for w in words)


def teammate_flag(chain):
    """The teammate flag on the nearest Claude Code process among the ancestors, else None.
    The walk stops there, so a tmux server or terminal further up never counts. ps joins a
    process's arguments with spaces, so a lead started with a prompt that holds one of these
    flags as a word counts as a teammate: a false refusal, which the user can get past with `!`
    (Codex's review, 14 Dec 2026; left as is). Two more false refusals are left as known limits:
    a hook run through a runner started with one of these flags, and a lead run as
    `node --some-option .../bin/claude` under a process started with a teammate's command."""
    for cmd in chain:
        words = cmd.split()
        flag = next((f for w in words for f in TEAMMATE_FLAGS if w == f or w.startswith(f + "=")), None)
        if flag or is_claude(words):
            return flag
    return None


def delegated(p, env, chain=None):
    """Why this session is a teammate or subagent, or "" for the lead."""
    if p.get("agent_type") or p.get("agent_id"):
        return "agent_type or agent_id in the hook payload"
    if env.get("CLAUDE_CODE_USER_DELEGATED_SESSION"):
        return "CLAUDE_CODE_USER_DELEGATED_SESSION is set"
    chain = ancestors() if chain is None else chain
    if chain is None:  # fail closed: the lead is refused too, rarely, and can run the command with `!`
        return "the hook couldn't read its process tree with ps, so it can't tell the lead from a teammate"
    flag = teammate_flag(chain)
    if flag:
        return f"its Claude Code process was started with {flag}"
    return ""


def resolve(base, path):
    path = os.path.expanduser(path)
    if os.path.isabs(path):
        return os.path.normpath(path)
    return os.path.normpath(os.path.join(base, path)) if base else None


def git_out(where, *args):
    """The output of `git -C where <args>`, or None if it fails."""
    if not where or not os.path.isdir(where):
        return None
    try:
        r = subprocess.run(["git", "-C", where, *args], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout if r.returncode == 0 else None


def current_branch(gdir):
    return (git_out(gdir, "symbolic-ref", "--quiet", "--short", "HEAD") or "").strip() or None


def positionals(args, takes_value):
    out, i = [], 0
    while i < len(args):
        a = args[i]
        if a == "--":
            return out + args[i + 1:]
        if a.startswith("-") and a != "-":
            i += 2 if a in takes_value else 1
            continue
        out.append(a)
        i += 1
    return out


def switched_to(sub, args, where):
    """Where `git checkout` or `git switch` leaves HEAD: a branch name, DETACHED, UNKNOWN when
    the text can't say, or None when it stays where it was (a checkout of files)."""
    if sub == "checkout" and "--" in args:
        return None  # restores files, stays on the branch; "-- --detach" names a file
    if "--detach" in args or "-d" in args:
        return DETACHED
    creates = {"checkout": ("-b", "-B", "--orphan"),
               "switch": ("-c", "-C", "--create", "--force-create", "--orphan")}[sub]
    for i, a in enumerate(args):
        if a in creates and i + 1 < len(args):
            return args[i + 1]
        if a in ("-t", "--track") and i + 1 < len(args) and not args[i + 1].startswith("-"):
            return args[i + 1].split("/", 1)[-1]
    pos = positionals(args, {"--conflict", "--pathspec-from-file"})
    if not pos or (sub == "checkout" and len(pos) > 1):
        return None  # `git checkout <branch> <path>...` restores files from it, and stays put
    if pos[0] == "-":
        return UNKNOWN
    # A branch if one exists by that name, or git can make one from a remote branch of that
    # name. main and master count anyway, so a teammate can't slip a merge past by them.
    if pos[0] in MAIN_BRANCHES or git_out(where, "rev-parse", "--verify", "--quiet", f"refs/heads/{pos[0]}") \
            or git_out(where, "for-each-ref", "--count=1", "--format=x", f"refs/remotes/*/{pos[0]}"):
        return pos[0]
    if sub == "checkout" and git_out(where, "rev-parse", "--verify", "--quiet", f"{pos[0]}^{{commit}}"):
        return DETACHED  # a tag or commit
    return None  # files, or a switch that fails: HEAD stays


def unwrap(words, i):
    """The program and its arguments, seeing through npx, bunx and pnpm/yarn/npm dlx|exec."""
    prog, args = os.path.basename(words[i]), words[i + 1:]
    if prog in ("pnpm", "yarn", "npm") and args and args[0] in ("dlx", "exec", "x"):
        prog, args = "npx", args[1:]
    if prog in ("npx", "bunx"):
        j = 0
        while j < len(args) and args[j].startswith("-"):
            j += 2 if args[j] in ("-p", "--package") else 1
        if j >= len(args):
            return prog, []
        name = os.path.basename(args[j])
        prog, args = (name.rsplit("@", 1)[0] if "@" in name[1:] else name), args[j + 1:]
    return prog, args


def check(cmd, cwd, why):
    """The first command a teammate or subagent may not run, as (what, why the session counts
    as one), else None. `why` is delegated()'s reason; the lead never gets here."""
    from shellwords import command_start, simple_commands  # here, so most lead commands never need it

    branches = {}  # repo folder -> branch this command switched it to
    for words, _ in simple_commands(cmd):
        i = command_start(words)
        if i >= len(words):
            continue
        prog, args = unwrap(words, i)
        found, where = None, cwd  # what this command does that a teammate may not, and where it runs
        if prog in ("cd", "pushd"):
            target = next((a for a in args if not a.startswith("-")), "~")
            cwd = resolve(cwd, target) if target != "-" else None
        elif prog == "git":
            j = 0
            other_repo = any(w.startswith(REPO_SELECTOR_VARS) for w in words[:i])
            while j < len(args) and args[j].startswith("-"):
                if args[j] == "-C" and j + 1 < len(args):
                    where = resolve(where, args[j + 1])
                other_repo = other_repo or args[j].split("=", 1)[0] in REPO_SELECTORS
                j += 2 if args[j] in GIT_VALUE else 1
            sub, rest = (args[j], args[j + 1:]) if j < len(args) else (None, [])
            if sub == "push":
                found = "git push"
            if sub in ("checkout", "switch"):
                b = switched_to(sub, rest, where)
                if b is not None:
                    branches[where] = b
            if sub in ("merge", "pull"):
                if other_repo:  # can't tell which repository's branch it changes: fail closed
                    found = f"git {sub} with --git-dir, --work-tree, GIT_DIR or GIT_WORK_TREE, " \
                            "which this hook can't trace to a branch"
                else:
                    b = branches[where] if where in branches else current_branch(where)
                    if b in MAIN_BRANCHES:
                        found = f"git {sub} on {b}"
                    elif b is UNKNOWN:  # after `git checkout -`: it may be main
                        found = f"git {sub} after a branch switch this hook can't read"
        elif prog == "vercel":
            if not any(a in ("-h", "--help", "-v", "--version") for a in args):
                pos = positionals(args, VERCEL_VALUE)
                if not pos or pos[0] in VERCEL_DEPLOYS or pos[0].startswith((".", "/", "~")):
                    found = "a Vercel deploy"
        elif prog == "supabase":
            if positionals(args, SUPABASE_VALUE)[:2] == ["db", "push"]:
                found = "supabase db push"
        if found:
            return found, why
    return None


def main():
    try:
        p = json.load(sys.stdin)
        cmd = (p.get("tool_input") or {}).get("command")
    except Exception:
        sys.exit(0)
    if not isinstance(cmd, str):
        sys.exit(0)
    if not RISKY.search(cmd):  # no push, merge, pull or deploy in the text: nothing to refuse
        sys.exit(0)
    why = delegated(p, os.environ)  # after the text check, so most commands never run ps
    if not why:  # the lead: never refused
        sys.exit(0)
    sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
    try:
        refused = check(cmd, p.get("cwd"), why)
    except Exception as e:  # unparseable, or a bug here: a teammate is refused
        refused = (f"a command this hook can't check ({type(e).__name__})", why)
    if refused:
        found, reason = refused
        print(f"teammate-guard: refused {found}: teammates and subagents never push, merge to main or "
              f"deploy; hand the work back to the lead instead ({reason}).", file=sys.stderr)
        sys.exit(2)
    sys.exit(0)


if __name__ == "__main__":
    main()
