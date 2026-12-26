"""pdo_context — how full a Claude Code session is, compared with the size at which it gets summarized.

A session's own transcript has both numbers: each reply has its token counts, and each summary leaves a record with the size it had before.
Only numbers, the model's name, and the kind of record are read here; no text of a message is kept, returned, or printed.

  level(path)   {"tokens", "limit", "percent", "warn", "model", "source"}, or None when the transcript has no reply yet

The limit is the size at which this session was last summarized by itself. When its last few differ a lot, the smallest counts. A session that was never
summarized takes the last size seen on this machine for its model, then DEFAULT_LIMIT. So 100 percent means "is summarized now": it isn't the percentage
of Claude Code's status line, whose 100 is the model's usable window (a summary comes at about 92 there).
"""
import json
import os

import pdo_config

DEFAULT_LIMIT = 368_000   # 92% of a usable window of 400,000
WARN = 80                 # percent
LAST, SPREAD = 4, 0.15    # so many summaries count; more than this apart, and the smallest does
CHUNK, REPLY_MAX, FIRST_MAX = 1 << 20, 32 << 20, 96 << 20


def _lines_back(path, most, whole=False):
    """The lines of a file from its end, newest first, at most <most> bytes. The first one is what follows the last line end: empty, or a line that is
    still being written. <whole>: the part starts at a line, so its first line counts too."""
    with open(path, "rb") as f:
        at = f.seek(0, os.SEEK_END)
        stop, rest = max(0, at - most), b""
        while at > stop:
            n = min(CHUNK, at - stop)
            at -= n
            f.seek(at)
            lines = (f.read(n) + rest).split(b"\n")
            rest = lines[0]
            yield from reversed(lines[1:])
        if (at == 0 or whole) and rest:
            yield rest


def _record(raw):
    try:
        d = json.loads(raw)
    except ValueError:
        return {}
    return d if isinstance(d, dict) else {}


def _boundary(raw):
    """The numbers of a summary's record, or None. The words alone can also be in a message, so the record's kind decides."""
    if b'"compact_boundary"' not in raw:
        return None
    d = _record(raw)
    if d.get("type") != "system" or d.get("subtype") != "compact_boundary" or d.get("isSidechain"):
        return None
    m = d.get("compactMetadata")
    return m if isinstance(m, dict) else {}


def _number(v):
    return v if isinstance(v, int) and not isinstance(v, bool) and v > 0 else None


def now(path):
    """(tokens, model) of the session as it is: its last reply, or what a summary left when that came later."""
    for raw in _lines_back(path, REPLY_MAX):
        m = _boundary(raw)
        if m is not None:
            return _number(m.get("postTokens")), None
        if b'"usage"' not in raw or b'"assistant"' not in raw:
            continue
        d = _record(raw)
        msg = d.get("message")
        if d.get("type") != "assistant" or d.get("isSidechain") or not isinstance(msg, dict) or not isinstance(msg.get("usage"), dict):
            continue
        u = msg["usage"]
        n = sum(_number(u.get(k)) or 0 for k in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"))
        if n:  # a made-up reply of the program itself (an error) has none
            return n, msg.get("model") if isinstance(msg.get("model"), str) else None
    return None, None


def _store():
    return os.path.join(pdo_config.global_state_dir(), "context.json")


def _load():
    try:
        with open(_store(), encoding="utf-8") as f:
            st = json.load(f)
    except (OSError, ValueError):
        st = {}
    st = st if isinstance(st, dict) else {}
    for k in ("sessions", "models"):
        if not isinstance(st.get(k), dict):
            st[k] = {}
    return st


def sizes(path, seen=None):
    """({"at", "sizes"}): the sizes before the last few automatic summaries, oldest first. <seen> is the last answer: only what came after it is read."""
    end = os.path.getsize(path)
    at = seen.get("at") if isinstance(seen, dict) else None
    old = [n for n in seen.get("sizes") or [] if _number(n)] if at is not None else []
    if not isinstance(at, int) or not 0 <= at <= end:
        at, old = None, []
    found, first = [], True
    for raw in _lines_back(path, FIRST_MAX) if at is None else _lines_back(path, end - at, whole=True):
        if first:  # a line that is still being written is read next time
            end, first = end - len(raw), False
            continue
        m = _boundary(raw)
        if m is not None and m.get("trigger") == "auto" and _number(m.get("preTokens")):
            found.append(m["preTokens"])
            if len(found) == LAST:
                break
    return {"at": end, "sizes": (old + found[::-1])[-LAST:]}


def pick(known):
    """The size that counts, of the last few: the newest, or the smallest when they differ a lot."""
    if not known:
        return None
    return min(known) if min(known) < (1 - SPREAD) * max(known) else known[-1]


def level(path, st=None, model=None):
    tokens, said = now(path)
    if not tokens:
        return None
    st = _load() if st is None else st
    sid = os.path.basename(path)[:-len(".jsonl")]
    rec = st["sessions"][sid] = sizes(path, st["sessions"].get(sid))
    model = said or model
    limit, source = pick(rec["sizes"]), "session"
    if limit and model:
        st["models"][model] = limit
    if not limit:
        limit, source = _number(st["models"].get(model)), "model"
    if not limit:
        limit, source = DEFAULT_LIMIT, "default"
    percent = round(100 * tokens / limit)
    return {"tokens": tokens, "limit": limit, "percent": percent, "warn": percent >= WARN, "model": model, "source": source}


def levels(paths):
    """{key: level} for {key: transcript path}; what was learned is kept for the next time. An unreadable transcript is left out."""
    st, out = _load(), {}
    for k, p in paths.items():
        try:
            v = level(p, st) if p else None
        except OSError:
            v = None
        if v:
            out[k] = v
    st["sessions"] = {s: r for s, r in st["sessions"].items() if any(os.path.basename(p or "") == s + ".jsonl" for p in paths.values())}
    try:
        os.makedirs(os.path.dirname(_store()), exist_ok=True)
        pdo_config.write_atomic(_store(), st)
    except OSError:
        pass
    return out
