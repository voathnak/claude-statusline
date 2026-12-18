#!/usr/bin/env bash
# version: 1.9.0
# Claude Code status line (responsive: segments flow into as few rows as the
# terminal width allows; fixed two rows when the width is unknown).
# Line 1: v<ver> · <model> · ⚙ <effort> · 5h: <left>% (⏳ <countdown>) · wk: <left>%
# Line 2: <N>% ctx · ↑ <in> · 💾 <cache write> · ↓ <out> · ⚡ <cache read> · 👤 <account email> · 📁 <cwd>
# (No $ cost: cost.total_cost_usd is an API-list-price estimate, not the actual
#  bill on a team/subscription plan, so it is intentionally omitted.)
# Path goes last because it varies in length and can grow; version goes first so
# it is always visible. Bump the "# version:" line above — it is the single
# source of truth, read both here and by install.sh.
#
# Line 2 token totals are CUMULATIVE for the session, summed from the transcript
# JSONL (the payload's context_window.* are current-context only since CC 2.1.132).
# ↑ = input_tokens ; 💾 = cache_creation_input_tokens (written to cache) ;
# ↓ = output_tokens ; ⚡ = cache_read_input_tokens (served from cache).
# The transcript writes one line PER ASSISTANT CONTENT BLOCK, each repeating the
# same message.id and usage — so totals are deduplicated by message.id (last
# line wins) or a single API call would be counted once per block.
# Claude Code pipes session JSON to this script on stdin.
#
# Side effect: each render also publishes the authoritative context data to
# $STATUSLINE_CTX_DIR (default ~/.claude/statusline-ctx)/<session_id>.json —
# {"v":1,"ts":...,"used_percentage":N,"context_window_size":N,
#  "transcript_path":"...","transcript_size":N} — so tools that only get hook
# payloads (which carry no context_window.*), like claude-context-keeper, can
# show the exact same percentage. Atomic tmp+rename; files older than 7 days
# are pruned on write; any failure is swallowed (the footer must never break).
#
# Parsing is done by an inline Python block (works on both Python 3 and 2).
# If no Python interpreter is found, falls back to a sed path-only line.

input=$(cat)

# Single source of truth: the "# version:" line at the top of this file.
SL_VERSION=$(sed -n 's/^# version: *//p' "$0" | head -1)
export SL_VERSION

PY=$(command -v python3 || command -v python || command -v python2)

if [ -n "$PY" ]; then
  printf '%s' "$input" | "$PY" -c '
import json, sys, os, time

try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)

home = os.environ.get("HOME", "")
ws = d.get("workspace") or {}
path = ws.get("current_dir") or d.get("cwd") or ""
if home and path.startswith(home):
    path = "~" + path[len(home):]

parts = []

ver = os.environ.get("SL_VERSION")
if ver:
    parts.append("v" + ver)

model = (d.get("model") or {}).get("display_name")
if model:
    parts.append(model)

effort = (d.get("effort") or {}).get("level")
if effort:
    parts.append("⚙ " + effort)

# Active account (👤) — rendered at the END of line 2, after the token totals.
# cswap (claude-swap) users switch accounts often and forget which one is live;
# the stdin payload carries no account info, but the email of the active
# account lives in ~/.claude.json (oauthAccount.emailAddress), which cswap
# swaps together with the OAuth tokens. Missing/corrupt file -> segment
# omitted. Disable with STATUSLINE_SHOW_ACCOUNT=0. (macOS: a cswap switch
# shows up once the ~30s Keychain credential cache expires.)
# NB: this whole Python program is a single-quoted shell string — no
# apostrophes anywhere in it, comments included.
account = None
if os.environ.get("STATUSLINE_SHOW_ACCOUNT", "1") != "0":
    try:
        cfg_dir = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~")
        cf = open(os.path.join(cfg_dir, ".claude.json"))
        try:
            email = (json.load(cf).get("oauthAccount") or {}).get("emailAddress")
        finally:
            cf.close()
        if email:
            account = "👤 " + email
    except Exception:
        pass

rl = d.get("rate_limits") or {}

fh = rl.get("five_hour") or {}
if "used_percentage" in fh:
    seg = "5h: %d%%" % (100 - fh["used_percentage"])
    ra = fh.get("resets_at")
    # Guard the type: a non-numeric resets_at (e.g. an ISO string in a future
    # Claude Code version) must degrade to "no countdown", not kill the footer.
    if isinstance(ra, (int, float)):
        secs = int(ra - time.time())
        if secs > 0:
            seg += " (⏳ %dh%dm)" % (secs // 3600, (secs % 3600) // 60)
    parts.append(seg)

sd = rl.get("seven_day") or {}
if "used_percentage" in sd:
    parts.append("wk: %d%%" % (100 - sd["used_percentage"]))

# ---- Line 2: cost + context + cumulative session tokens --------------------
def human(n):
    if n >= 1000000:
        return "%.1fM" % (n / 1000000.0)
    if n >= 1000:
        return "%.1fk" % (n / 1000.0)
    return str(int(n))

line2 = []

cw = d.get("context_window") or {}
ctx = cw.get("used_percentage")
if ctx is not None:
    line2.append("%d%% ctx" % ctx)

tp = d.get("transcript_path")

# Publish the authoritative context data as a per-session sidecar (see header).
try:
    sid = d.get("session_id") or ""
    win = cw.get("context_window_size")
    if ctx is not None and win and sid and all(c.isalnum() or c in "-_" for c in sid):
        sc_dir = os.environ.get("STATUSLINE_CTX_DIR") or os.path.join(
            os.path.expanduser("~"), ".claude", "statusline-ctx")
        try:
            os.makedirs(sc_dir)
        except Exception:
            pass
        try:
            tsize = os.stat(tp).st_size if tp else 0
        except Exception:
            tsize = 0
        rec = {"v": 1, "ts": int(time.time()), "used_percentage": ctx,
               "context_window_size": win,
               "transcript_path": tp or "", "transcript_size": tsize}
        tmp = os.path.join(sc_dir, "%s.json.tmp.%d" % (sid, os.getpid()))
        sf = open(tmp, "w")
        try:
            sf.write(json.dumps(rec))
        finally:
            sf.close()
        os.rename(tmp, os.path.join(sc_dir, sid + ".json"))
        now = time.time()
        for fn in os.listdir(sc_dir):
            try:
                fp = os.path.join(sc_dir, fn)
                if now - os.stat(fp).st_mtime > 7 * 86400:
                    os.unlink(fp)
            except Exception:
                pass
except Exception:
    pass

# Sum cumulative tokens from the session transcript, one entry per message.id
# (multi-block replies repeat the same usage on every line; last line wins).
if tp and os.path.exists(tp):
    per = {}
    try:
        f = open(tp)
        try:
            for line in f:
                if "\"usage\"" not in line:
                    continue
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                m = o.get("message") or {}
                u = m.get("usage")
                if not u:
                    continue
                per[m.get("id") or o.get("uuid")] = (
                    u.get("input_tokens", 0),
                    u.get("cache_creation_input_tokens", 0),
                    u.get("output_tokens", 0),
                    u.get("cache_read_input_tokens", 0))
        finally:
            f.close()
    except Exception:
        per = {}
    tin, cin, tout, cout = (sum(t) for t in zip(*per.values())) if per else (0, 0, 0, 0)
    if tin or cin or tout or cout:
        line2.append("↑ " + human(tin))
        line2.append("💾 " + human(cin))
        line2.append("↓ " + human(tout))
        line2.append("⚡ " + human(cout))

if account:
    line2.append(account)

# Path is always the very last segment: it varies in length and can grow.
line2.append("📁 " + path)

# ---- Responsive layout ------------------------------------------------------
# Pack all segments (line 1 then line 2, same order) greedily into as few rows
# as the terminal width allows. Width unknown -> the classic fixed 2-row layout.
# The script gets stdin/stdout as pipes, so the width comes from $COLUMNS or the
# controlling terminal. STATUSLINE_WIDTH overrides; STATUSLINE_WIDTH=0 = 2 rows.
def term_width():
    for k in ("STATUSLINE_WIDTH", "COLUMNS"):
        try:
            w = int(os.environ[k])
        except (KeyError, ValueError):
            continue
        if w > 0 or k == "STATUSLINE_WIDTH":
            return w
    # Our own /dev/tty is often missing (Claude Code may detach children), so
    # also walk up the process tree to the first ancestor with a terminal.
    ttys = ["/dev/tty"]
    try:
        import subprocess
        pid = os.getppid()
        for _ in range(6):
            o = subprocess.check_output(["ps", "-o", "ppid=,tty=", "-p", str(pid)]).decode().split()
            if len(o) < 2:
                break
            if o[1] not in ("??", "-", "?"):
                ttys.append("/dev/" + o[1])
                break
            pid = int(o[0])
    except Exception:
        pass
    for t in ttys:
        try:
            fd = os.open(t, os.O_RDONLY | os.O_NOCTTY)
            try:
                return os.get_terminal_size(fd).columns
            finally:
                os.close(fd)
        except Exception:
            continue
    return 0

def cells(s):
    import unicodedata
    n = 0
    for c in s:
        if unicodedata.combining(c) or c == "\ufe0f":
            continue
        n += 2 if unicodedata.east_asian_width(c) in "WF" else 1
    return n

def pack(segs, width):
    rows, cur = [], ""
    for seg in segs:
        cand = cur + " · " + seg if cur else seg
        if cur and cells(cand) > width:
            rows.append(cur)
            cur = seg
        else:
            cur = cand
    if cur:
        rows.append(cur)
    return rows

# Small margin: Claude Code pads the footer and truncates overlong rows.
width = term_width() - 4
if sys.version_info[0] >= 3 and width > 20:
    out = "\n".join(pack(parts + line2, width))
else:
    out = " · ".join(parts)
    if line2:
        out += "\n" + " · ".join(line2)
sys.stdout.write(out)
'
else
  # No Python available: best-effort version + path-only line.
  dir=$(printf '%s' "$input" | sed -n 's/.*"current_dir":"\([^"]*\)".*/\1/p')
  printf 'v%s · 📁 %s' "$SL_VERSION" "${dir/#$HOME/~}"
fi
