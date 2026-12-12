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
import json
import sys
import time
from pathlib import Path

TEAMS = Path.home() / ".claude" / "teams"
STATE = Path.home() / ".claude" / "hooks" / "state" / "teammate-idle"
# What Stop last blocked on, one file per lead session. The "+" keeps this folder apart from
# the per-team folders beside it: safe() never produces a "+", so no team name can collide.
BLOCKED = STATE / "+last-blocked"


def payload():
    try:
        return json.load(sys.stdin)
    except Exception:
        return {}


def safe(name):
    return "".join(c for c in str(name) if c.isalnum() or c in "-_.@")[:120]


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
        with open(STATE / "unrecognised-payloads.log", "a") as f:
            f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {sorted(p.keys())}\n")
        return
    d = STATE / safe(team)
    d.mkdir(parents=True, exist_ok=True)
    (d / safe(mate)).write_text(str(time.time()))


def on_sent(p):
    ti = p.get("tool_input") or {}
    to, msg = ti.get("to"), ti.get("message")
    if not to or (isinstance(msg, dict) and msg.get("type") == "shutdown_request"):
        return
    name = safe(str(to).split(" [")[0])
    for team in lead_teams(p.get("session_id")):
        tname = safe(team.get("name", ""))
        f = STATE / tname / name
        if tname and f.is_file():
            f.unlink()


def last_blocked(session_id):
    try:
        return set(json.loads((BLOCKED / f"{safe(session_id)}.json").read_text()))
    except Exception:
        return set()


def remember_blocked(session_id, keys):
    f = BLOCKED / f"{safe(session_id)}.json"
    if keys:
        BLOCKED.mkdir(parents=True, exist_ok=True)
        f.write_text(json.dumps(sorted(keys)))
    elif f.exists():
        f.unlink()


def on_stop(p):
    if p.get("stop_hook_active"):
        return
    session_id = p.get("session_id")
    teams = lead_teams(session_id)
    if not teams:
        return
    idle = {}  # "team/name" -> name, so two teams can't share a key
    for team in teams:
        tname = safe(team.get("name", ""))
        if not tname:  # without a name its folder would be STATE itself
            continue
        tdir = STATE / tname
        members = {m.get("name"): m for m in team.get("members", []) if m.get("name") != "team-lead"}
        if tdir.is_dir():  # forget marks of teammates that already left
            for f in tdir.iterdir():
                if f.is_file() and f.name not in {safe(n) for n in members}:
                    f.unlink()
        for name, m in members.items():
            f = tdir / safe(name)
            if f.exists() and f.stat().st_mtime * 1000 >= m.get("joinedAt", 0):
                idle[f"{tname}/{safe(name)}"] = name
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
