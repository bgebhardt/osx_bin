#!/usr/bin/env bash
# brewremove.sh — the inverse of brewadd: remove a Homebrew formula/cask from
# the Brewfiles in setup/homebrew (delete the line or comment it out),
# optionally commit + push, then uninstall it. Main use: retiring deprecated packages.
#
# Usage: brewremove.sh (alias: brewremove) [options] <name> [name...]
#   -d, --delete       delete the matching line(s) from the Brewfile(s)
#   -k, --comment      comment the line(s) out ("# brew ...") so they can be re-enabled
#                      (neither flag: asks, default = comment out)
#   -f, --formula      only match formulae
#   -c, --cask         only match casks
#   -F, --files LIST   comma-separated Brewfile names/suffixes (e.g. ai,desktop);
#                      default: every Brewfile that has the entry
#   -g, --commit       commit without asking
#   -p, --push         commit and push without asking
#   -G, --no-commit    never commit (no prompt)
#   -U, --no-uninstall don't brew uninstall afterwards
#   -y, --yes          don't ask which mode (uses comment out unless -d)
#   -n, --dry-run      show what would change; modify nothing
#   -h, --help
#
# <name> may be the short name (foo) or the full tap form (user/repo/foo).
# If the last entry from a third-party tap goes, its `tap` line is removed too.
# Only live lines are matched; already-commented entries are left alone.
#
# Needs: brew, python3.

set -u

command -v git >/dev/null || { echo "brewremove: git not found" >&2; exit 1; }

# Resolve the repo + Brewfile dir through symlinks (script may be symlinked onto PATH).
src="${BASH_SOURCE[0]}"
while [ -L "$src" ]; do
  dir="$(cd -P "$(dirname "$src")" && pwd)"
  src="$(readlink "$src")"
  [[ $src != /* ]] && src="$dir/$src"
done
SCRIPT_DIR="$(cd -P "$(dirname "$src")" && pwd)"
REPO="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel)" || { echo "brewremove: $SCRIPT_DIR is not inside a git repo" >&2; exit 1; }
BREWDIR="${BREWADD_DIR:-$REPO/setup/homebrew}"

mode="" kind="" files_arg="" commit="" push="" uninstall=1 yes="" dry=""
names=()

usage() { sed -n '2,27p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    -d|--delete) mode=delete ;;
    -k|--comment) mode=comment ;;
    -f|--formula) kind=brew ;;
    -c|--cask) kind=cask ;;
    -F|--files) files_arg="$2"; shift ;;
    -g|--commit) commit=1 ;;
    -p|--push) commit=1; push=1 ;;
    -G|--no-commit) commit=0 ;;
    -U|--no-uninstall) uninstall= ;;
    -y|--yes) yes=1 ;;
    -n|--dry-run) dry=1 ;;
    -h|--help) usage 0 ;;
    --) shift; names+=("$@"); break ;;
    -*) echo "brewremove: unknown option $1" >&2; usage 1 ;;
    *) names+=("$1") ;;
  esac
  shift
done
[ ${#names[@]} -eq 0 ] && usage 1

command -v python3 >/dev/null || { echo "brewremove: python3 not found" >&2; exit 1; }
[ -z "$dry" ] && [ -n "$uninstall" ] && { command -v brew >/dev/null || { echo "brewremove: brew not found" >&2; exit 1; }; }

# ---- candidate Brewfiles ----
all_files=()
for f in "$BREWDIR"/Brewfile "$BREWDIR"/Brewfile.*.rb; do
  [ -f "$f" ] && all_files+=("$(basename "$f")")
done

candidates=()
if [ -n "$files_arg" ]; then
  IFS=',' read -r -a want <<< "$files_arg"
  for w in "${want[@]}"; do
    hit=""
    for f in "${all_files[@]}"; do
      if [ "$f" = "$w" ] || [ "$f" = "Brewfile.$w.rb" ] || [ "$f" = "Brewfile.$w" ]; then hit="$f"; fi
    done
    [ -z "$hit" ] && { echo "brewremove: no Brewfile matches '$w'" >&2; exit 1; }
    candidates+=("$hit")
  done
else
  candidates=("${all_files[@]}")
fi

# ---- file editor ----
# edit_file FILE MODE DRY KIND NAME... — prints "  - file: line" for each change.
# Exit 0 if something matched, 1 if not.
edit_file() {
  python3 -I - "$@" <<'PY'
import re, sys
path, mode, dry, kind = sys.argv[1:5]
names = sys.argv[5:]
with open(path) as fh:
    lines = fh.read().split("\n")
fname = path.rsplit("/", 1)[-1]
kinds = [kind] if kind else ["brew", "cask"]

def entry_re(k, n):
    # exact token, or short name matching the tail of a user/repo/name token
    esc = re.escape(n)
    tail = esc if "/" in n else r'(?:[^"/]+/[^"/]+/)?' + esc
    return re.compile(r'^\s*%s\s+"%s"' % (k, tail))

pats = [entry_re(k, n) for k in kinds for n in names]
removed_tokens = []
out, hit = [], False
for l in lines:
    if any(p.match(l) for p in pats):
        hit = True
        m = re.match(r'^\s*(?:brew|cask)\s+"([^"]+)"', l)
        removed_tokens.append(m.group(1))
        print("  - %s: %s" % (fname, l.strip()))
        if mode == "comment":
            out.append("# " + l)
        continue
    out.append(l)

# drop (or comment) a tap line whose last live entry just went away
def tap_of(tok):
    return tok.rsplit("/", 1)[0] if tok.count("/") == 2 else None
for tap in {tap_of(t) for t in removed_tokens} - {None}:
    still_used = any(re.match(r'^\s*(?:brew|cask)\s+"%s/' % re.escape(tap), l) for l in out)
    if still_used:
        continue
    new = []
    for l in out:
        if re.match(r'^\s*tap\s+"%s"' % re.escape(tap), l):
            print("  - %s: %s" % (fname, l.strip()))
            if mode == "comment":
                new.append("# " + l)
            continue
        new.append(l)
    out = new

if not hit:
    sys.exit(1)
if not dry:
    with open(path, "w") as fh:
        fh.write("\n".join(out))
PY
}

# ---- find matches first, so we can confirm before touching anything ----
matched=()
for f in "${candidates[@]}"; do
  if edit_file "$BREWDIR/$f" comment 1 "$kind" "${names[@]}" >/dev/null; then matched+=("$f"); fi
done

if [ ${#matched[@]} -eq 0 ]; then
  echo "brewremove: no live entry for ${names[*]} in ${candidates[*]}" >&2
  # still allow uninstalling something that was never in a Brewfile
  [ -z "$uninstall" ] || [ -n "$dry" ] && exit 1
fi

if [ ${#matched[@]} -gt 0 ]; then
  if [ -z "$mode" ] && [ -n "$yes" ]; then mode=comment; fi
  if [ -z "$mode" ]; then
    read -r -p "Remove line [d]elete or [c]omment out? [d/C] " a
    [[ $a =~ ^[Dd] ]] && mode=delete || mode=comment
  fi
  echo "Mode: $mode"
  for f in "${matched[@]}"; do
    edit_file "$BREWDIR/$f" "$mode" "$dry" "$kind" "${names[@]}"
  done
  [ -n "$dry" ] && echo "(dry-run) nothing modified"
fi

# ---- commit / push ----
if [ -z "$dry" ] && [ ${#matched[@]} -gt 0 ]; then
  if [ -z "$commit" ]; then
    read -r -p "Commit changes to git? [y/N] " a
    [[ $a =~ ^[Yy] ]] && commit=1 || commit=0
  fi
  if [ "$commit" = 1 ]; then
    paths=(); for f in "${matched[@]}"; do paths+=("$BREWDIR/$f"); done
    verb=Remove; [ "$mode" = comment ] && verb="Comment out"
    git -C "$REPO" add -- "${paths[@]}"
    git -C "$REPO" commit -m "$verb ${names[*]} in ${matched[*]}" -- "${paths[@]}" || echo "brewremove: commit failed" >&2
    if [ -z "$push" ]; then
      read -r -p "Push? [y/N] " a; [[ $a =~ ^[Yy] ]] && push=1
    fi
    [ -n "$push" ] && { git -C "$REPO" push || echo "brewremove: push failed" >&2; }
  fi
fi

# ---- uninstall ----
if [ -n "$uninstall" ] && [ -z "$dry" ]; then
  for name in "${names[@]}"; do
    flags=()
    if [ "$kind" = cask ]; then flags=(--cask)
    elif [ "$kind" = brew ]; then flags=(--formula)
    elif brew list --cask "$name" >/dev/null 2>&1; then flags=(--cask)
    elif brew list --formula "$name" >/dev/null 2>&1; then flags=(--formula)
    fi
    if [ ${#flags[@]} -eq 0 ] || ! brew list "${flags[@]}" "$name" >/dev/null 2>&1; then
      echo "$name not installed"; continue
    fi
    brew uninstall "${flags[@]}" "$name" || echo "brewremove: uninstall of $name failed" >&2
  done
fi
