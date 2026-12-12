"""Shell-command splitting shared by the command guards (codex-exec-guard.py, teammate-guard.py).

Not a hook itself. Each guard imports it from its own real folder, so it works whether the
guard runs from the repo or through the ~/.claude/hooks link that install.sh makes.

A small tokenizer for the POSIX shell subset agents write. It keeps quoting in mind: an
operator counts only when unquoted, `#` starts a comment only at the start of a word, and a
here-document body is skipped only after a real, unquoted `<<`. A command inside `$(...)` or
backquotes still counts when it sits in double quotes or in a here-document body that expands.
shlex can't do this: in POSIX mode it returns `';'` and `;` as the same token.
"""
import re

# Longest first, so "&&" wins over "&" and "<<-" over "<<".
OPERATORS = sorted(["&&", "||", ";;", "|&", ";", "&", "|", "(", ")", "`", "\n",
                    "<<<", "<<-", "<<", "<&", "<>", "<", ">>", ">&", ">|", ">", "&>>", "&>"],
                   key=len, reverse=True)
# Words that can come before the command itself in a simple command.
WRAPPERS = {"env", "command", "builtin", "exec", "nohup", "time", "sudo", "nice", "timeout",
            "{", "!", "if", "elif", "then", "else", "while", "until", "do"}
ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")


def _operator_at(cmd, i):
    if cmd[i] not in "&|;()<>`\n":
        return None
    return next((op for op in OPERATORS if cmd.startswith(op, i)), None)


def _paren_end(cmd, i):
    """cmd[i] is "(": the index just past its matching ")"."""
    depth, k, n = 1, i + 1, len(cmd)
    while k < n:
        c = cmd[k]
        if c == "\\":
            k += 2
            continue
        if c in "'\"":  # quoted text inside: skip it, so a quoted ")" doesn't count
            j = k + 1
            while j < n and cmd[j] != c:
                j += 2 if c == '"' and cmd[j] == "\\" else 1
            if j >= n:
                raise ValueError("No closing quotation")
            k = j + 1
            continue
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return k + 1
        k += 1
    raise ValueError("No closing parenthesis")


def _substitution_end(cmd, i):
    """cmd[i:] starts with "$(" or a backquote: the index just past its end."""
    n = len(cmd)
    if cmd[i] == "`":
        k = i + 1
        while k < n:
            if cmd[k] == "\\":
                k += 2
            elif cmd[k] == "`":
                return k + 1
            else:
                k += 1
        raise ValueError("No closing backquote")
    return _paren_end(cmd, i + 1)


def _substitution(cmd, i, subs):
    """Record the command inside the substitution at i, and return the index past it.
    $((...)) is arithmetic, not a command, so nothing is recorded for it."""
    end = _substitution_end(cmd, i)
    if not cmd.startswith("$((", i):
        subs.append(cmd[i + 1:end - 1] if cmd[i] == "`" else cmd[i + 2:end - 1])
    return end


def _word(cmd, i):
    """Read one word from i, removing quotes and escapes. Returns (text, end, substitutions):
    the commands inside any $(...) or backquotes in double quotes, which still run."""
    out, subs, n = [], [], len(cmd)
    while i < n:
        c = cmd[i]
        if c in " \t\r" or _operator_at(cmd, i):
            break
        if c == "$" and cmd.startswith("$'", i):  # ANSI-C quoting: backslash escapes a quote
            k = i + 2
            while k < n and cmd[k] != "'":
                k += 2 if cmd[k] == "\\" else 1
            if k >= n:
                raise ValueError("No closing quotation")
            out.append(cmd[i + 2:k])
            i = k + 1
        elif c == "\\":
            if cmd.startswith("\\\n", i):
                i += 2  # line continuation
            elif i + 1 < n:
                out.append(cmd[i + 1])
                i += 2
            else:
                out.append(c)
                i += 1
        elif c == "'":
            j = cmd.find("'", i + 1)
            if j < 0:
                raise ValueError("No closing quotation")
            out.append(cmd[i + 1:j])
            i = j + 1
        elif c == '"':
            i += 1
            while True:
                if i >= n:
                    raise ValueError("No closing quotation")
                c = cmd[i]
                if c == '"':
                    i += 1
                    break
                if c == "\\" and i + 1 < n and cmd[i + 1] in '$`"\\\n':
                    if cmd[i + 1] != "\n":
                        out.append(cmd[i + 1])
                    i += 2
                    continue
                if c == "`" or cmd.startswith("$(", i):
                    end = _substitution(cmd, i, subs)
                    out.append(cmd[i:end])
                    i = end
                    continue
                out.append(c)
                i += 1
        else:
            out.append(c)
            i += 1
    return "".join(out), i, subs


def _skip_heredoc_bodies(cmd, i, heredocs):
    """Skip the bodies of the here-documents opened on the line that just ended. Returns the
    index past them, and the commands inside $(...) or backquotes in bodies that expand."""
    subs = []
    for delimiter, strip_tabs, expands in heredocs:
        lines = []
        while i < len(cmd):
            j = cmd.find("\n", i)
            line, i = (cmd[i:], len(cmd)) if j < 0 else (cmd[i:j], j + 1)
            if (line.lstrip("\t") if strip_tabs else line) == delimiter:
                break
            lines.append(line)
        body, k = "\n".join(lines), 0
        while expands and k < len(body):
            if body[k] == "\\":
                k += 2
            elif body[k] == "`" or body.startswith("$(", k):
                k = _substitution(body, k, subs)
            else:
                k += 1
    return i, subs


def tokenize(cmd):
    """(kind, text, start, end) tokens. kind is "word", "op", or "sub": a command inside a
    substitution in quoted text or a here-document. Raises ValueError on an open quote."""
    tokens, heredocs, want_delimiter, i = [], [], None, 0
    arithmetic_until = 0  # inside $((...)) or ((...)), "<<" is a shift, not a here-document
    while i < len(cmd):
        c = cmd[i]
        if c in " \t\r":
            i += 1
        elif cmd.startswith("\\\n", i):
            i += 2
        elif c == "#":  # a comment runs to the end of the line
            j = cmd.find("\n", i)
            i = len(cmd) if j < 0 else j
        elif _operator_at(cmd, i):
            op = _operator_at(cmd, i)
            if cmd.startswith("((", i) and i >= arithmetic_until:
                try:
                    arithmetic_until = _paren_end(cmd, i)
                except ValueError:
                    pass
            want_delimiter = op if op in ("<<", "<<-") and i >= arithmetic_until else None
            tokens.append(("op", op, i, i + len(op)))
            i += len(op)
            if op == "\n" and heredocs:
                i, subs = _skip_heredoc_bodies(cmd, i, heredocs)
                tokens.extend(("sub", s, i, i) for s in subs)
                heredocs = []
        else:
            start = i
            word, i, subs = _word(cmd, i)
            if want_delimiter:  # a quoted delimiter means the body doesn't expand
                expands = not any(q in cmd[start:i] for q in "'\"\\")
                heredocs.append((word, want_delimiter == "<<-", expands))
                want_delimiter = None
            tokens.append(("word", word, start, i))
            tokens.extend(("sub", s, start, i) for s in subs)
    return tokens


def simple_commands(cmd):
    """Split a shell command into simple commands, as (words, redirects) pairs, in order.

    Splits on unquoted ; && || | & ( ) ` and newlines, so `cd x && git push` and `$(git push)`
    give a simple command each. Commands substituted inside double quotes or an expanding
    here-document come last. Redirects are (operator, target) pairs. Raises ValueError on
    unbalanced quotes."""
    tokens = tokenize(cmd)
    commands, nested, words, redirects, last_word, k = [], [], [], [], None, 0
    while k < len(tokens):
        kind, text, start, _ = tokens[k]
        if kind == "sub":
            nested.append(text)
            k += 1
            continue
        if kind == "op" and ("<" in text or ">" in text):
            # A number written right against the operator is its fd, as in 2>&1: not a word.
            if last_word is not None and last_word == k - 1 and tokens[k - 1][3] == start \
                    and tokens[k - 1][1].isdigit() and words:
                words.pop()
            has_target = k + 1 < len(tokens) and tokens[k + 1][0] == "word"
            redirects.append((text, tokens[k + 1][1] if has_target else ""))
            k += 2 if has_target else 1
            continue
        if kind == "op":
            commands.append((words, redirects))
            words, redirects = [], []
        else:
            words.append(text)
            last_word = k
        k += 1
    commands.append((words, redirects))
    for text in nested:  # commands substituted inside quotes or here-documents run too
        commands.extend(simple_commands(text))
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
