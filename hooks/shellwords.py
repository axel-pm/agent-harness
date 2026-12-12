"""Shell-command splitting shared by the command guards (codex-exec-guard.py, teammate-guard.py).

Not a hook itself. Each guard imports it from its own real folder, so it works whether the
guard runs from the repo or through the ~/.claude/hooks link that install.sh makes.
"""
import re
import shlex

PUNCTUATION = "();<>|&`\n"
# Words that can come before the command itself in a simple command.
WRAPPERS = {"env", "command", "builtin", "exec", "nohup", "time", "sudo", "nice", "timeout",
            "{", "!", "if", "elif", "then", "else", "while", "until", "do"}
ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
HEREDOC = re.compile(r"(?<!<)<<-?(?!<)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")


def strip_heredocs(cmd):
    """Drop here-document bodies, which are data, not commands."""
    out, lines, i = [], cmd.split("\n"), 0
    while i < len(lines):
        out.append(lines[i])
        delimiters = [m.group(2) for m in HEREDOC.finditer(lines[i])]
        i += 1
        for d in delimiters:
            while i < len(lines) and lines[i].strip() != d:
                i += 1
            i += 1
    return "\n".join(out)


def simple_commands(cmd):
    """Split a shell command into simple commands, as (words, redirects) pairs, in order.

    Splits on ; && || | & ( ) ` and newlines, so `cd x && git push` and `$(git push)` give
    a simple command each. Raises ValueError on unbalanced quotes."""
    lex = shlex.shlex(strip_heredocs(cmd.replace("\\\n", " ")), posix=True, punctuation_chars=PUNCTUATION)
    lex.whitespace = " \t\r"
    lex.whitespace_split = True
    lex.commenters = ""
    tokens = list(lex)
    commands, words, redirects, i = [], [], [], 0
    while i < len(tokens):
        t = tokens[i]
        if t and set(t) <= set(PUNCTUATION):
            if "<" in t or ">" in t:  # a redirect: its target is the next word
                if words and words[-1].isdigit():  # the fd number in 2>&1 or 0</dev/null
                    words.pop()
                redirects.append((t, tokens[i + 1] if i + 1 < len(tokens) else ""))
                i += 2
                continue
            commands.append((words, redirects))
            words, redirects = [], []
        else:
            words.append(t)
        i += 1
    commands.append((words, redirects))
    return commands


def command_start(words):
    """Index of the command word, past VAR=value assignments and wrappers such as env or timeout."""
    i = 0
    while i < len(words) and (ASSIGNMENT.match(words[i]) or words[i] in WRAPPERS):
        wrapper = words[i]
        i += 1
        while i < len(words) and (words[i].startswith("-") or ASSIGNMENT.match(words[i])):
            i += 1
        if wrapper == "timeout" and i < len(words):
            i += 1  # the duration
    return i
