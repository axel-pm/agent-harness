#!/usr/bin/env python3
"""Close finished teammates and their panes: the harness side of the rule in
~/.claude/CLAUDE.md ("Close finished agents and panes").

One script, three hook events (mode is the first argument):
  idle  TeammateIdle             -> mark the teammate as idle
  sent  PostToolUse SendMessage  -> a plain message gives it new work: clear the mark
  stop  Stop                     -> if the lead ends its turn while teammates are idle
                                    and still alive, block once and say which ones

The Stop hook blocks at most once per turn (it does nothing when stop_hook_active is
true), and only in the session that leads the team. It also remembers, per lead session,
which idle teammates it last blocked on, and blocks again only when a teammate it hasn't
named goes idle. So a teammate the lead keeps on purpose costs one block, not one per turn.
Every other path exits 0 silently.
"""
import hashlib
import json
import os
import sys
import tempfile
import time
from pathlib import Path

TEAMS = Path.home() / ".claude" / "teams"
STATE = Path.home() / ".claude" / "hooks" / "state" / "teammate-idle"
# What Stop last blocked on, one file per lead session. enc() only makes 32 hex digits, so
# neither this folder nor the log of payloads it can't read can share a name with a team folder.
BLOCKED = STATE / "+last-blocked"
UNRECOGNISED_LOG = STATE / "unrecognised-payloads.log"


def payload():
    try:
        return json.load(sys.stdin)
    except Exception:
        return {}


def enc(name):
    """One path component for a team, teammate or session name: the first 32 hex digits of
    its SHA-256. Always 32 bytes, so a long name fits a file system's limit; lowercase, so
    "Builder" and "builder" stay apart on a case-insensitive volume; and never ".", ".."
    or a "/". A missing or empty name is refused."""
    if name is None or str(name) == "":
        raise ValueError(f"unusable name: {name!r}")
    return hashlib.sha256(str(name).encode("utf-8")).hexdigest()[:32]


def in_state(path):
    """path, after checking that it resolves inside STATE."""
    root = os.path.realpath(STATE)
    if not os.path.realpath(path).startswith(root + os.sep):
        raise ValueError(f"outside the state folder: {path}")
    return path


def lead_teams(session_id):
    """Team configs led by this session."""
    out = []
    if not session_id or not TEAMS.is_dir():
        return out
    for cfg in TEAMS.glob("*/config.json"):
        try:
            d = json.loads(cfg.read_text())
        except Exception:
            continue
        if d.get("leadSessionId") == session_id:
            out.append(d)
    return out


def on_idle(p):
    team = p.get("team_name") or p.get("teamName")
    mate = p.get("teammate_name") or p.get("teammateName") or p.get("agent_name")
    if not team or not mate:  # field names not as expected: log the keys so the hook can be fixed
        STATE.mkdir(parents=True, exist_ok=True)
        with open(UNRECOGNISED_LOG, "a") as f:
            f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {sorted(p.keys())}\n")
        return
    f = in_state(STATE / enc(team) / enc(mate))
    f.parent.mkdir(parents=True, exist_ok=True)
    f.write_text(str(time.time()))


def on_sent(p):
    ti = p.get("tool_input") or {}
    to, msg = ti.get("to"), ti.get("message")
    if not to or (isinstance(msg, dict) and msg.get("type") == "shutdown_request"):
        return
    session_id = p.get("session_id")
    for team in lead_teams(session_id):
        try:
            key = f"{enc(team.get('name', ''))}/{enc(str(to).split(' [')[0])}"
        except ValueError:
            continue
        f = in_state(STATE / key)
        if f.is_file():
            f.unlink()
        # New work starts a new idle episode, so Stop may name this teammate again.
        before = last_blocked(session_id)
        if key in before:
            remember_blocked(session_id, before - {key})


def last_blocked(session_id):
    try:
        keys = json.loads((BLOCKED / f"{enc(session_id)}.json").read_text())
        return {k for k in keys if isinstance(k, str)}
    except Exception:
        return set()


def remember_blocked(session_id, keys):
    f = in_state(BLOCKED / f"{enc(session_id)}.json")
    if not keys:
        if f.exists():
            f.unlink()
        return
    BLOCKED.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=BLOCKED, prefix=".tmp-")  # write, then swap in whole
    try:
        with os.fdopen(fd, "w") as out:
            out.write(json.dumps(sorted(keys)))
        os.replace(tmp, f)
    except BaseException:
        os.unlink(tmp)
        raise


def on_stop(p):
    if p.get("stop_hook_active"):
        return
    session_id = p.get("session_id")
    teams = lead_teams(session_id)
    if not teams:
        return
    idle = {}  # "team/name" (both encoded) -> name, so two teams can't share a key
    for team in teams:
        try:
            tname = enc(team.get("name", ""))
        except ValueError:
            continue  # a team name that can't be a folder here: leave this team alone
        members = {}
        for m in team.get("members", []):
            try:
                if m.get("name") != "team-lead":
                    members[enc(m.get("name"))] = m
            except ValueError:
                continue
        tdir = in_state(STATE / tname)
        if tdir.is_dir():  # forget marks of teammates that already left
            for f in tdir.iterdir():
                if f.is_file() and f.name not in members:
                    in_state(f).unlink()
        for key, m in members.items():
            f = tdir / key
            if f.is_file() and f.stat().st_mtime * 1000 >= m.get("joinedAt", 0):
                idle[f"{tname}/{key}"] = m.get("name")
    before = last_blocked(session_id)
    if not set(idle) - before:
        # Nothing new since the last block. Keep only the names still idle, so a teammate
        # that took new work and goes idle again counts as new. Empty idle set: forget it all.
        remember_blocked(session_id, before & set(idle))
        return
    remember_blocked(session_id, set(idle))
    names = ", ".join(sorted(idle.values()))
    reason = (
        f"Teammates still running after going idle: {names}. If a teammate's task is complete, "
        "send it a shutdown_request with SendMessage. Then run "
        "`cmux tree --workspace \"$CMUX_WORKSPACE_ID\"` (cmux binary: $CMUX_BUNDLED_CLI_PATH) and close "
        "only panes those teammates left behind, with `cmux close-surface --surface <ref>`. "
        "If one is still waiting on its own work, or you still need it, leave it running and end "
        "your turn: this hook won't block again while these same teammates stay idle. "
        "Rule: ~/.claude/CLAUDE.md, \"Close finished agents and panes\"."
    )
    print(json.dumps({"decision": "block", "reason": reason}))


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    p = payload()
    try:
        {"idle": on_idle, "sent": on_sent, "stop": on_stop}.get(mode, lambda _p: None)(p)
    except Exception:
        pass  # never break a session over a reminder
    sys.exit(0)


if __name__ == "__main__":
    main()
