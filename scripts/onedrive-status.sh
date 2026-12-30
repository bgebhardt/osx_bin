#!/bin/bash
#
# onedrive-status.sh — snapshot of OneDrive sync health on macOS.
#
# Compares the macOS File Provider daemon's view of each OneDrive account
# (download progress, error counts, indexer backlog) against OneDrive's own
# sync engine state (SyncDiagnostics.log values). The mismatch we care about:
# OneDrive reports "Backed up and synced" while the FP daemon still has an
# unfinished byte transfer — that's the stuck-hydration pattern.
#
# Usage:
#   onedrive-status.sh              # human-readable snapshot
#   onedrive-status.sh --append LOG # append a one-line summary to LOG (for trending)
#
# Exits 0 on healthy state, 2 if a stuck-download or FP/engine mismatch is detected.

set -u

LOG_DIR="$HOME/Library/Logs/OneDrive"
DUMP=$(mktemp -t onedrive-fpdump)
trap 'rm -f "$DUMP"' EXIT

if ! command -v fileproviderctl >/dev/null 2>&1; then
    echo "fileproviderctl not found (requires macOS Big Sur+)" >&2
    exit 1
fi

# -l 50 keeps the dump small; per-domain summary fields are at the top of each
# section so we don't need the full per-item listing (which can exceed 200 MB).
fileproviderctl dump com.microsoft.OneDrive.FileProvider -l 50 >"$DUMP" 2>&1

# --- Decode obfuscated domain labels: P{6}l -> Personal, M{7}t -> Microsoft.
# fileproviderctl prints names as first-char + length-of-middle + last-char.
decode_label() {
    case "$1" in
        "P{6}l") echo "Personal" ;;
        "M{7}t") echo "Microsoft" ;;
        *)       echo "$1" ;;
    esac
}

# --- Parse FP dump per-domain into vars we can correlate later.
#
# Output one tab-separated line per OneDrive domain:
#   label  alive  disconnected  fraction  done_bytes  total_bytes  err_gen  pending_idx  batch_idx
# Empty fields render as "-".
parse_fp_dump() {
    # Use gawk if present (preferred — supports match() capture groups);
    # otherwise fall back to grep+sed extraction inside awk via gsub.
    awk '
    # Returns the numeric value following `prefix` on the matched line, or
    # "" if not found. Avoids gawk-only 3-arg match() so this works on macOS.
    function num_after(line, prefix,    s) {
        if (match(line, prefix "[0-9.]+") == 0) return ""
        return substr(line, RSTART + length(prefix), RLENGTH - length(prefix))
    }
    function emit() {
        if (label == "") return
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n",
               label,
               (alive ? "yes" : "no"),
               (disconnected ? "yes" : "no"),
               (frac == "" ? "-" : frac),
               (done == "" ? "-" : done),
               (total == "" ? "-" : total),
               (err == "" ? "-" : err),
               (pending == "" ? "0" : pending),
               (indexed == "" ? "-" : indexed),
               (fetches == "" ? 0 : fetches)
    }
    /^domain:/ {
        emit()
        label = ""; alive = 0; disconnected = 0
        frac = ""; done = ""; total = ""
        err = ""; pending = ""; indexed = ""; fetches = 0
        # Domain header looks like "domain: D{11}l (P{6}l)" — capture the (...) label.
        if (match($0, /\([^)]+\)/) > 0) {
            label = substr($0, RSTART + 1, RLENGTH - 2)
        }
    }
    label != "" {
        if ($0 ~ /temporarily disconnected/) disconnected = 1
        # "alive" can appear with or without "via ExtensionKit" — match either.
        if ($0 ~ /alive[^a-z]/ && $0 ~ /alive/) alive = 1
        # Active hydration requests (the actual file-download in-flights).
        if ($0 ~ /fetchContentsForItemWithID/) fetches++
        v = num_after($0, "Fraction completed: ");           if (v != "") frac = v
        v = num_after($0, "error generation: ");             if (v != "") err = v
        v = num_after($0, "pending-indexable-count: ");      if (v != "") pending = v
        # batch-indexed line includes parenthetical text before the colon.
        if (match($0, /batch-indexed[^:]*: [0-9]+/) > 0) {
            t = substr($0, RSTART, RLENGTH)
            sub(/^.*: /, "", t)
            indexed = t
        }
        # "Completed: N of M" — capture both numbers.
        if (match($0, /Completed: [0-9]+ of [0-9]+/) > 0) {
            t = substr($0, RSTART, RLENGTH)
            sub(/^Completed: /, "", t)
            split(t, a, " of ")
            done = a[1]; total = a[2]
        }
    }
    END { emit() }
    ' "$DUMP"
}

# --- Read sync engine state for an account.
# OneDrive writes a flat key=value diagnostics file per account. We pluck the
# fields that matter for "is the engine claiming idle vs. mid-sync?" decisions.
engine_field() {
    local account="$1" key="$2"
    local file="$LOG_DIR/$account/SyncDiagnostics.log"
    [ -f "$file" ] || { echo "-"; return; }
    # OneDrive's diagnostics file mixes two separators: most fields use
    # "key = value" but a few (like SyncProgressState) use "key: value".
    awk -v k="$key" '
        $1 == k && $2 == "=" { for (i=3;i<=NF;i++) printf "%s%s", $i, (i<NF?" ":""); exit }
        $1 == k":"           { for (i=2;i<=NF;i++) printf "%s%s", $i, (i<NF?" ":""); exit }
    ' "$file"
}

# --- Map FP label -> OneDrive account dir name.
account_for_label() {
    case "$1" in
        Personal)  echo "Personal" ;;
        Microsoft) echo "Business1" ;;
        *)         echo "" ;;
    esac
}

# --- Find the OneDrive main process for an account by inspecting open log files.
pid_for_account() {
    local account="$1"
    for pid in $(pgrep -xf "/Applications/OneDrive.app/Contents/MacOS/OneDrive"); do
        if lsof -p "$pid" 2>/dev/null | grep -q "Logs/OneDrive/$account/"; then
            echo "$pid"
            return
        fi
    done
}

# --- Render the report.
verdict_exit=0

printf '== OneDrive sync health: %s ==\n\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"

while IFS=$'\t' read -r raw_label alive disconnected frac done total err pending indexed fetches; do
    label=$(decode_label "$raw_label")
    account=$(account_for_label "$label")

    printf '%s (%s)\n' "$label" "$raw_label"

    # FP daemon side
    if [ "$alive" = "yes" ]; then
        printf '  FP daemon:           alive\n'
    elif [ "$disconnected" = "yes" ]; then
        printf '  FP daemon:           DISCONNECTED ("OneDrive is not running")\n'
    else
        printf '  FP daemon:           idle (no active observer)\n'
    fi

    if [ "$frac" != "-" ]; then
        # Render bytes as MB to avoid a wall of digits.
        done_mb=$(awk "BEGIN{printf \"%.1f\", $done/1048576}")
        total_mb=$(awk "BEGIN{printf \"%.1f\", $total/1048576}")
        pct=$(awk "BEGIN{printf \"%.2f\", $frac*100}")
        remaining_mb=$(awk "BEGIN{printf \"%.1f\", ($total-$done)/1048576}")
        printf '  FP download:         %s%% (%s of %s MB, %s MB remaining)\n' \
               "$pct" "$done_mb" "$total_mb" "$remaining_mb"
    else
        printf '  FP download:         (no active transfer)\n'
    fi

    printf '  FP active hydrations:%s in-flight\n' " $fetches"
    printf '  FP error generation: %s\n' "$err"
    printf '  FP indexer pending:  %s\n' "$pending"
    printf '  FP indexer indexed:  %s (this session)\n' "$indexed"

    # Sync engine side
    if [ -n "$account" ]; then
        pid=$(pid_for_account "$account")
        if [ -n "$pid" ]; then
            elapsed=$(ps -o etime= -p "$pid" | tr -d ' ')
            printf '  Engine process:      PID %s (up %s)\n' "$pid" "$elapsed"
        else
            printf '  Engine process:      NOT RUNNING\n'
        fi

        engine_pending=$(engine_field "$account" "driveChangesToSend")
        engine_state=$(engine_field "$account" "SyncProgressState")
        engine_files=$(engine_field "$account" "files")
        engine_folders=$(engine_field "$account" "folders")
        engine_dl_errs=$(engine_field "$account" "numDownloadErrorsReported")
        engine_ul_errs=$(engine_field "$account" "numUploadErrorsReported")

        printf '  Engine SyncProgress: %s\n' "$engine_state"
        printf '  Engine pending:      driveChangesToSend=%s\n' "$engine_pending"
        printf '  Engine catalog:      %s files / %s folders\n' "$engine_files" "$engine_folders"
        if [ "$engine_dl_errs" != "-" ] && [ "$engine_dl_errs" != "0" ]; then
            printf '  Engine DL errors:    %s\n' "$engine_dl_errs"
        fi
        if [ "$engine_ul_errs" != "-" ] && [ "$engine_ul_errs" != "0" ]; then
            printf '  Engine UL errors:    %s\n' "$engine_ul_errs"
        fi
    fi

    # Mismatch detection.
    # The dangerous pattern: FP shows an *incomplete* byte transfer while the
    # engine reports nothing queued. That orphan-hydration state is what makes
    # the menu bar say "Backed up and synced" while Finder still shows
    # downloading. A frac of 1.0 just means the aggregate is current; benign.
    if [ "$frac" != "-" ] && [ "$account" != "" ]; then
        eng_pending_num=$(engine_field "$account" "driveChangesToSend")
        # Compare frac<1.0 in awk (bash can't do float comparison directly).
        is_incomplete=$(awk "BEGIN{print ($frac<0.9999)?1:0}")
        if [ "$is_incomplete" = "1" ] && [ "$eng_pending_num" = "0" ]; then
            printf '  ⚠️ MISMATCH: FP download incomplete but engine reports 0 pending.\n'
            printf '     Likely orphan hydration — engine may say "synced" while Finder shows downloading.\n'
            verdict_exit=2
        fi
    fi
    if [ "$disconnected" = "yes" ] && [ -n "$account" ] && [ -n "$(pid_for_account "$account")" ]; then
        printf '  ⚠️ MISMATCH: FP says disconnected but the engine process is running.\n'
        verdict_exit=2
    fi

    printf '\n'
done < <(parse_fp_dump)

# --- Optional one-line append for trending.
# Emits TSV: timestamp + per-domain key fields. Pipe several days of these
# into a spreadsheet to watch error_gen and download fraction over time.
if [ "${1:-}" = "--append" ] && [ -n "${2:-}" ]; then
    log="$2"
    ts=$(date '+%Y-%m-%dT%H:%M:%S%z')
    while IFS=$'\t' read -r raw_label alive disconnected frac done total err pending indexed fetches; do
        label=$(decode_label "$raw_label")
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
               "$ts" "$label" "$alive" "$frac" "$err" "$pending" "$indexed" "$fetches" >>"$log"
    done < <(parse_fp_dump)
fi

exit "$verdict_exit"
