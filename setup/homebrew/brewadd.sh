#!/usr/bin/env bash
# brewadd.sh — add a Homebrew formula/cask to one or more Brewfiles in
# setup/homebrew, optionally commit + push, then install it.
#
# Usage: brewadd.sh (alias: brewadd) [options] <name> [name...]
#   -f, --formula      treat as a formula (skip auto-detect)
#   -c, --cask         treat as a cask (skip auto-detect)
#   -d, --desc TEXT    comment text (default: brew's description; prompts to edit)
#   -u, --url URL      reference URL (default: brew's homepage; prompts to edit)
#   -F, --files LIST   comma-separated Brewfile names/suffixes (e.g. ai,desktop); skips picker
#   -g, --commit       commit without asking
#   -p, --push         commit and push without asking
#   -G, --no-commit    never commit (no prompt)
#   -I, --no-install   don't install afterwards
#   -y, --yes          accept defaults without prompting for comment/url
#   -n, --dry-run      show what would change; modify nothing
#   -h, --help
#
# Entry format (matches existing files):
#   brew "name"  # Description https://homepage
#
# Needs: brew, python3. Uses fzf for the multi-select picker if available
# (TAB to mark, ENTER to confirm), otherwise a numbered prompt.

set -u

command -v git >/dev/null || { echo "brewadd: git not found" >&2; exit 1; }

# Resolve the repo + Brewfile dir through symlinks (script may be symlinked onto PATH).
src="${BASH_SOURCE[0]}"
while [ -L "$src" ]; do
  dir="$(cd -P "$(dirname "$src")" && pwd)"
  src="$(readlink "$src")"
  [[ $src != /* ]] && src="$dir/$src"
done
SCRIPT_DIR="$(cd -P "$(dirname "$src")" && pwd)"
REPO="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel)" || { echo "brewadd: $SCRIPT_DIR is not inside a git repo" >&2; exit 1; }
BREWDIR="${BREWADD_DIR:-$REPO/setup/homebrew}"

kind="" desc="" url="" files_arg="" commit="" push="" install=1 yes="" dry=""
names=()

usage() { sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    -f|--formula) kind=brew ;;
    -c|--cask) kind=cask ;;
    -d|--desc) desc="$2"; shift ;;
    -u|--url) url="$2"; shift ;;
    -F|--files) files_arg="$2"; shift ;;
    -g|--commit) commit=1 ;;
    -p|--push) commit=1; push=1 ;;
    -G|--no-commit) commit=0 ;;
    -I|--no-install) install= ;;
    -y|--yes) yes=1 ;;
    -n|--dry-run) dry=1 ;;
    -h|--help) usage 0 ;;
    --) shift; names+=("$@"); break ;;
    -*) echo "brewadd: unknown option $1" >&2; usage 1 ;;
    *) names+=("$1") ;;
  esac
  shift
done
[ ${#names[@]} -eq 0 ] && usage 1

command -v brew >/dev/null || { echo "brewadd: brew not found" >&2; exit 1; }
command -v python3 >/dev/null || { echo "brewadd: python3 not found" >&2; exit 1; }

# ---- choose Brewfiles (once, applied to all names) ----
all_files=()
for f in "$BREWDIR"/Brewfile "$BREWDIR"/Brewfile.*.rb; do
  [ -f "$f" ] && all_files+=("$(basename "$f")")
done
# Drop dated per-host snapshots (Brewfile.<host>.<YYYY-MM-DD>) — they never end in .rb.

selected=()
if [ -n "$files_arg" ]; then
  IFS=',' read -r -a want <<< "$files_arg"
  for w in "${want[@]}"; do
    hit=""
    for f in "${all_files[@]}"; do
      if [ "$f" = "$w" ] || [ "$f" = "Brewfile.$w.rb" ] || [ "$f" = "Brewfile.$w" ]; then hit="$f"; fi
    done
    [ -z "$hit" ] && { echo "brewadd: no Brewfile matches '$w'" >&2; exit 1; }
    selected+=("$hit")
  done
elif command -v fzf >/dev/null; then
  while IFS= read -r l; do [ -n "$l" ] && selected+=("$l"); done < <(
    printf '%s\n' "${all_files[@]}" |
      fzf -m --prompt="Brewfiles (TAB=mark, ENTER=ok)> " \
          --header="Add ${names[*]} to which Brewfile(s)?" \
          --preview="head -12 '$BREWDIR'/{}" --preview-window=right:50%:wrap)
else
  echo "brewadd: fzf not found (brew install fzf for a multi-select picker); using numbered menu." >&2
  i=1; for f in "${all_files[@]}"; do printf '%2d) %s\n' "$i" "$f"; i=$((i+1)); done
  read -r -p "Numbers (space-separated): " nums
  for n in $nums; do selected+=("${all_files[$((n-1))]}"); done
fi
[ ${#selected[@]} -eq 0 ] && { echo "No Brewfile selected; nothing to do."; exit 0; }

# ---- helpers ----
# Look up brew metadata → "kind<TAB>token<TAB>desc<TAB>homepage"; empty on failure.
lookup() {
  local name="$1" flag="$2" out
  out="$(brew info --json=v2 ${flag:+--$flag} "$name" 2>/dev/null)" || {
    # user/repo/name from an untapped repo: tap it, then retry
    [[ $name == */*/* ]] || return 1
    [ -n "$dry" ] && return 1
    brew tap "${name%/*}" >&2 || return 1
    out="$(brew info --json=v2 ${flag:+--$flag} "$name" 2>/dev/null)" || return 1
  }
  python3 -c '
import json, sys
d = json.load(sys.stdin)
if d.get("formulae"):
    f = d["formulae"][0]; k, t = "brew", f["full_name"]
    desc, home = f.get("desc") or "", f.get("homepage") or ""
elif d.get("casks"):
    c = d["casks"][0]; k, t = "cask", c["token"]
    # third-party tap casks need the full user/repo/token form
    if c.get("tap") not in (None, "homebrew/cask") and c.get("full_token"):
        t = c["full_token"]
    desc, home = c.get("desc") or "", c.get("homepage") or ""
else:
    sys.exit(1)
print("\t".join([k, t, desc.replace("\t", " "), home]))
' <<< "$out"
}

# Insert (or report) an entry in a Brewfile. $1=file $2=kind $3=token $4=line
add_line() {
  local path="$BREWDIR/$1" kind="$2" token="$3" line="$4"
  if grep -Eq "^[[:space:]]*$kind[[:space:]]+\"$token\"" "$path"; then
    echo "  = $1: already has $kind \"$token\""; return 1
  fi
  if [ -n "$dry" ]; then echo "  + (dry-run) $1: $line"; return 0; fi
  python3 - "$path" "$kind" "$line" <<'PY'
import re, sys
path, kind, line = sys.argv[1:4]
with open(path) as fh:
    lines = fh.read().split("\n")
# insert after the last live entry of the same kind, else at end of file
idx = None
for i, l in enumerate(lines):
    if re.match(r'^%s\s+"' % kind, l):
        idx = i
if idx is None:
    while lines and lines[-1] == "":
        lines.pop()
    lines += ["", line, ""]
else:
    lines.insert(idx + 1, line)
with open(path, "w") as fh:
    fh.write("\n".join(lines))
PY
  echo "  + $1: $line"
}

has_tap() { grep -Eq "^[[:space:]]*tap[[:space:]]+\"$2\"" "$BREWDIR/$1"; }

changed=()
to_install=()

for name in "${names[@]}"; do
  echo "== $name"
  info=""
  if [ -n "$kind" ]; then
    flag=formula; [ "$kind" = cask ] && flag=cask
    info="$(lookup "$name" "$flag")"
  else
    info="$(lookup "$name" "")"
  fi
  if [ -z "$info" ]; then
    echo "  ! brew can't find '$name' (try 'brew tap' first, or pass -f/-c)" >&2
    read -r -p "  Add anyway as a formula with no description? [y/N] " a
    [[ $a =~ ^[Yy] ]] || continue
    k="${kind:-brew}"; token="$name"; d=""; home=""
  else
    IFS=$'\t' read -r k token d home <<< "$info"
  fi

  cdesc="${desc:-$d}"; curl="${url:-$home}"
  if [ -z "$yes" ]; then
    read -r -e -p "  Comment [$cdesc]: " in; [ -n "$in" ] && cdesc="$in"
    read -r -e -p "  URL     [$curl]: " in; [ -n "$in" ] && curl="$in"
  fi
  comment="$cdesc"
  [ -n "$curl" ] && comment="${comment:+$comment }$curl"
  line="$k \"$token\""
  [ -n "$comment" ] && line="$line  # $comment"

  # third-party formula/cask (user/repo/name) → also ensure a tap line
  tapline=""
  if [[ $token == */*/* ]]; then
    tap="${token%/*}"
    tapline="tap \"$tap\", trusted: true  # for ${token##*/}"
  fi

  for f in "${selected[@]}"; do
    if [ -n "$tapline" ] && ! has_tap "$f" "$tap"; then
      add_line "$f" tap "$tap" "$tapline" >/dev/null && echo "  + $f: $tapline"
    fi
    if add_line "$f" "$k" "$token" "$line"; then
      case " ${changed[*]:-} " in *" $f "*) ;; *) changed+=("$f") ;; esac
    fi
  done
  to_install+=("$k:$token")
done

# ---- commit / push ----
if [ -z "$dry" ] && [ ${#changed[@]} -gt 0 ]; then
  if [ -z "$commit" ]; then
    read -r -p "Commit changes to git? [y/N] " a
    [[ $a =~ ^[Yy] ]] && commit=1 || commit=0
  fi
  if [ "$commit" = 1 ]; then
    paths=(); for f in "${changed[@]}"; do paths+=("$BREWDIR/$f"); done
    tokens=(); for t in "${to_install[@]}"; do tokens+=("${t#*:}"); done
    git -C "$REPO" add -- "${paths[@]}"
    git -C "$REPO" commit -m "Add ${tokens[*]} to ${changed[*]}" -- "${paths[@]}" || echo "brewadd: commit failed" >&2
    if [ -z "$push" ]; then
      read -r -p "Push? [y/N] " a; [[ $a =~ ^[Yy] ]] && push=1
    fi
    [ -n "$push" ] && { git -C "$REPO" push || echo "brewadd: push failed" >&2; }
  fi
fi

# ---- install ----
if [ -n "$install" ] && [ -z "$dry" ]; then
  for t in "${to_install[@]}"; do
    k="${t%%:*}"; token="${t#*:}"
    if [ "$k" = cask ]; then
      if brew list --cask "$token" >/dev/null 2>&1; then echo "$token already installed"; else brew install --cask "$token"; fi
    else
      if brew list --formula "$token" >/dev/null 2>&1; then echo "$token already installed"; else brew install "$token"; fi
    fi
  done
fi
