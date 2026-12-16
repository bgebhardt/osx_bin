#!/bin/bash
# Installs a context-usage status line and a /compact nudge hook for Claude Code.
# Safe to re-run. Backs up ~/.claude/settings.json before changing it.
# Undo: restore the backup it prints, or delete the "statusLine" key and the
# context-nudge entry under hooks.UserPromptSubmit in ~/.claude/settings.json.
set -euo pipefail

CLAUDE_DIR="$HOME/.claude"
SCRIPTS="$CLAUDE_DIR/scripts"
SETTINGS="$CLAUDE_DIR/settings.json"
mkdir -p "$SCRIPTS"

# ---------- shared helper: how full is the context? ----------
cat > "$SCRIPTS/context-usage.py" <<'PY'
#!/usr/bin/env python3
"""Print 'used_tokens window_tokens' for a Claude Code transcript (JSONL)."""
import json, os, sys
WINDOW = int(os.environ.get("CLAUDE_CONTEXT_WINDOW", "200000"))
path = sys.argv[1] if len(sys.argv) > 1 else ""
used = 0
try:
    with open(path, "rb") as f:
        f.seek(0, 2)
        f.seek(max(0, f.tell() - 2_000_000))   # only the recent tail
        lines = f.read().decode("utf-8", "ignore").splitlines()
    for line in reversed(lines):
        try:
            m = json.loads(line).get("message") or {}
        except Exception:
            continue
        u = m.get("usage") if isinstance(m, dict) else None
        if u:
            used = (u.get("input_tokens", 0) + u.get("cache_read_input_tokens", 0)
                    + u.get("cache_creation_input_tokens", 0))
            break
except Exception:
    pass
print(used, WINDOW)
PY

# ---------- status line ----------
cat > "$SCRIPTS/context-statusline.sh" <<'SH'
#!/bin/bash
input=$(cat)
get() { printf '%s' "$input" | /usr/bin/python3 -c "import json,sys;d=json.load(sys.stdin);print($1)" 2>/dev/null; }
model=$(get "d.get('model',{}).get('display_name','Claude')")
transcript=$(get "d.get('transcript_path','')")
dir=$(get "__import__('os').path.basename(d.get('workspace',{}).get('current_dir',''))")
read used window < <(/usr/bin/python3 "$HOME/.claude/scripts/context-usage.py" "$transcript")
pct=$(( used * 100 / (window > 0 ? window : 1) ))
k=$(( used / 1000 ))
if   [ "$pct" -ge 70 ]; then c=$'\e[31m'; tip=" → /clear or /compact now"
elif [ "$pct" -ge 50 ]; then c=$'\e[33m'; tip=" → time to /compact"
else                         c=$'\e[32m'; tip=""; fi
printf '%s · %s · %sctx %s%% (%sk)%s\e[0m' "$model" "$dir" "$c" "$pct" "$k" "$tip"
SH

# ---------- nudge hook (runs when you send a prompt) ----------
cat > "$SCRIPTS/context-nudge.sh" <<'SH'
#!/bin/bash
THRESHOLD=${CLAUDE_NUDGE_PCT:-50}
input=$(cat)
transcript=$(printf '%s' "$input" | /usr/bin/python3 -c "import json,sys;print(json.load(sys.stdin).get('transcript_path',''))" 2>/dev/null)
read used window < <(/usr/bin/python3 "$HOME/.claude/scripts/context-usage.py" "$transcript")
pct=$(( used * 100 / (window > 0 ? window : 1) ))
if [ "$pct" -ge "$THRESHOLD" ]; then
  # systemMessage shows in the Claude Code terminal; additionalContext reaches Claude,
  # so apps like T3 Code that hide hook messages still get the nudge in the reply.
  msg="Context is ${pct}% full ($(( used / 1000 ))k tokens). Finished this task? Start a new thread (/clear). Still going? /compact."
  printf '{"systemMessage": "%s", "hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": "Before your answer, add one short line telling the user: %s"}}\n' "$msg" "$msg"
fi
exit 0
SH

chmod +x "$SCRIPTS"/context-statusline.sh "$SCRIPTS"/context-nudge.sh "$SCRIPTS"/context-usage.py

# ---------- merge into settings.json ----------
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
BACKUP="$SETTINGS.bak.$(date +%Y%m%d-%H%M%S)"
cp "$SETTINGS" "$BACKUP"

/usr/bin/python3 - "$SETTINGS" <<'PY'
import json, sys
p = sys.argv[1]
s = json.load(open(p))
old = s.get("statusLine")
if old and "context-statusline" not in json.dumps(old):
    print("Note: replacing your existing statusLine (it's in the backup):", json.dumps(old))
s["statusLine"] = {"type": "command", "command": "~/.claude/scripts/context-statusline.sh"}
hooks = s.setdefault("hooks", {})
ups = hooks.setdefault("UserPromptSubmit", [])
if "context-nudge" not in json.dumps(ups):
    ups.append({"hooks": [{"type": "command", "command": "~/.claude/scripts/context-nudge.sh"}]})
json.dump(s, open(p, "w"), indent=2)
PY

echo "Installed. Backup of your old settings: $BACKUP"
echo "Restart Claude Code to see the status line."
