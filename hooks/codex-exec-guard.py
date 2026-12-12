#!/usr/bin/env python3
"""Refuse a `codex exec` call that skips a part of the review form in CLAUDE.md
("Codex reviews what merges, and anything high-stakes"):

  codex exec -m <model> -c 'model_reasoning_effort="<effort>"' -s read-only ... "<prompt>" < /dev/null

A PreToolUse hook for Bash, and a PreSkillShellCommand hook for commands a skill injects.
Both events put the shell command in tool_input.command. When the command runs
`codex exec` (or its alias `codex e`) anywhere, after `cd ... &&` for example, each such
call must name a model with -m, set model_reasoning_effort with -c, run with
-s read-only, and read stdin from /dev/null. `codex exec review` is refused outright: with
--base or --commit it takes no prompt, so it can't be told what not to read.

Refusing means exit 2 with a one-line reason on stderr. Everything else exits 0 silently.
"""
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
from shellwords import command_start, simple_commands  # noqa: E402  (shared with teammate-guard.py)

FORM = "codex exec -m <model> -c 'model_reasoning_effort=\"medium\"' -s read-only -o <file> \"<prompt>\" < /dev/null"

# Options of `codex` and `codex exec` that take a value as the next word (from `codex exec --help`).
TAKES_VALUE = {
    "-c", "--config", "--enable", "--disable", "--remote", "--remote-auth-token-env",
    "-i", "--image", "-m", "--model", "--local-provider", "-p", "--profile", "-s", "--sandbox",
    "-C", "--cd", "--add-dir", "--thread-source", "--cyber-access-program", "--output-schema",
    "--color", "-o", "--output-last-message",
}
# Flags that take the sandbox away even when -s read-only is given.
SANDBOX_OVERRIDES = {"--dangerously-bypass-approvals-and-sandbox", "--approve-for-me"}
MENTIONS_CODEX_EXEC = re.compile(r"(^|[\s;&|(`/])codex\s+(exec|e)(\s|$)")


def codex_exec_args(words):
    """The words after `codex` when this simple command runs `codex exec`, else None."""
    i = command_start(words)
    if i >= len(words) or os.path.basename(words[i]) != "codex":
        return None
    args = words[i + 1:]
    j = 0
    while j < len(args) and args[j].startswith("-"):  # options before the subcommand
        j += 2 if args[j] in TAKES_VALUE else 1
    if j < len(args) and args[j] in ("exec", "e"):
        return args[:j] + args[j + 1:]
    return None


def option_values(args, short, long):
    values, i = [], 0
    while i < len(args):
        a = args[i]
        if a == "--":
            break
        if a in (short, long) and i + 1 < len(args):
            values.append(args[i + 1])
            i += 2
            continue
        if a.startswith(long + "="):
            values.append(a[len(long) + 1:])
        elif a.startswith(short) and not a.startswith("--") and len(a) > len(short):
            values.append(a[len(short):])
        i += 1
    return values


def first_positional(args):
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--":
            return args[i + 1] if i + 1 < len(args) else None
        if not a.startswith("-") or a == "-":
            return a
        i += 2 if a in TAKES_VALUE else 1
    return None


def problems(args, redirects):
    if first_positional(args) == "review":
        return ["`codex exec review` takes no prompt with --base or --commit, so it can't be told what "
                "not to read; use `codex exec` with a prompt that names the diff"]
    missing = []
    if not option_values(args, "-m", "--model"):
        missing.append("-m <model>")
    if not any(v.strip().startswith("model_reasoning_effort=") for v in option_values(args, "-c", "--config")):
        missing.append("-c 'model_reasoning_effort=\"...\"'")
    if "read-only" not in option_values(args, "-s", "--sandbox") or SANDBOX_OVERRIDES & set(args):
        missing.append("-s read-only (with no flag that bypasses the sandbox)")
    if not any(op == "<" and target == "/dev/null" for op, target in redirects):
        missing.append("< /dev/null")
    if missing:
        return [f"missing {', '.join(missing)}. Use: {FORM}"]
    return []


def check(cmd):
    try:
        commands = simple_commands(cmd)
    except ValueError:  # unbalanced quotes: refuse only if it looks like a codex exec call
        if MENTIONS_CODEX_EXEC.search(cmd):
            return ["can't parse this command, so can't check the codex exec form; run codex exec as a plain command"]
        return []
    found = []
    for words, redirects in commands:
        args = codex_exec_args(words)
        if args is not None:
            found += problems(args, redirects)
    return found


def main():
    try:
        p = json.load(sys.stdin)
        cmd = (p.get("tool_input") or {}).get("command")
    except Exception:
        sys.exit(0)  # not a payload this hook understands, so not a codex call to check
    if not isinstance(cmd, str) or "codex" not in cmd:
        sys.exit(0)
    try:
        found = check(cmd)
    except Exception as e:  # a bug here: fail closed for codex exec calls only
        found = [f"the guard itself failed ({type(e).__name__})"] if MENTIONS_CODEX_EXEC.search(cmd) else []
    if found:
        print(f"codex-exec-guard: refused: {found[0]} "
              "(rule: CLAUDE.md, \"Codex reviews what merges, and anything high-stakes\")", file=sys.stderr)
        sys.exit(2)
    sys.exit(0)


if __name__ == "__main__":
    main()
