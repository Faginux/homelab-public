#!/bin/bash
# =============================================================================
# PAPERLESS DRIVE SYNC: copy new files from Google Drive to Paperless consume
# Host: the-grid. Timer: paperless-drive-sync.timer (daily at 19:20).
#
# The script reads one Google Drive directory (locked with root_folder_id in
# rclone.conf) without changing or deleting any file on Google Drive. It lists
# files with their Drive ID and MD5 hash, compares each pair against a local
# ledger (seen.tsv), copies only unseen files into a local staging directory,
# and moves each file flat into the Paperless consume directory with mv.
#
# Both staging and consume sit on the root ext4 filesystem, so mv executes an
# atomic rename and Paperless inotify never reads a partial file. The script
# flattens subdirectories because PAPERLESS_CONSUMER_RECURSIVE is disabled.
#
# Use --seed one time on an existing archive directory to record current files
# in seen.tsv without copying them to Paperless.
#
# Telegram alerts (shared "Ops" bot, uniform format of
# CENSIMENTO-BOT-TELEGRAM.md) are sent in Italian:
#  - red alert when the state changes from ok to bad, plus one reminder per day
#  - recovery alert when the state changes from bad to ok
# No message when the job stays ok.
#
# Options:
#  --dry-run          show actions and the message. No copy, no Telegram, no state.
#  --seed             record current Drive files in seen.tsv without copying them.
#  --test             add the line "PROVA" to the Telegram message.
#  --state-dir DIR    use a different state directory (for tests).
#  --config FILE      use a different rclone configuration file (for tests).
#  --consume-dir DIR  use a different Paperless consume directory (for tests).
#  --remote NAME      use a different rclone remote name (for tests).
# =============================================================================

set -euo pipefail

REMOTE_NAME="${REMOTE_NAME:-gdrive-paperless}"
RCLONE_CONFIG="${RCLONE_CONFIG:-/srv/docker/_secrets/paperless-drive-sync/rclone.conf}"
CONSUME_DIR="${CONSUME_DIR:-/srv/docker/paperless/consume}"
TELEGRAM_DIR="${TELEGRAM_DIR:-/srv/docker/_secrets/telegram}"
STATE_DIR="${STATE_DIRECTORY:-/var/lib/paperless-drive-sync}"
HEADER_SERVICE="🐧 the-grid · 📂 Paperless Drive"
# 23 hours so a daily timer at 19:20 sends one reminder each day while broken.
REMINDER_SECONDS="${REMINDER_SECONDS:-82800}"
DRY_RUN="${DRY_RUN:-0}"
SEED=0
TEST=0

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --seed) SEED=1 ;;
        --test) TEST=1 ;;
        --state-dir) STATE_DIR="$2"; shift ;;
        --config) RCLONE_CONFIG="$2"; shift ;;
        --consume-dir) CONSUME_DIR="$2"; shift ;;
        --remote) REMOTE_NAME="$2"; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

STAGING_DIR="${STATE_DIR}/staging"
CACHE_DIR="${STATE_DIR}/cache"
STATE_FILE="${STATE_DIR}/state"
SEEN_FILE="${STATE_DIR}/seen.tsv"

# Remove credentials, URL query parameters and tokens from an error text.
# Reads stdin and prints at most 220 characters from the first non-empty line.
sanitize_error() {
    python3 -I -c '
import re, sys

lines = [line.strip() for line in sys.stdin.read().splitlines() if line.strip()]
text = lines[0] if lines else "errore sconosciuto"
text = re.sub(r"//[^/@\s]+@", "//", text)
text = re.sub(r"\?[^\s\"'\'']*", "", text)
text = re.sub(r"(?i)(access_token|refresh_token|client_secret|authorization)\s*[:=]\s*(\"[^\"]*\"|'\''[^'\'']*'\''|\S+)", r"\1=[REDACTED]", text)
text = re.sub(r"(?i)\bBearer\s+\S+", "Bearer [REDACTED]", text)
print(text[:220])
'
}

# Parse rclone lsf CSV (id,hash,path) on stdin and print unseen rows as NUL-delimited
# triplets (id\0hash\0path\0). Checks the pair (id, hash) against SEEN_FILE ($1).
filter_unseen_csv() {
    python3 -I -c '
import csv, os, sys

seen_path = sys.argv[1]
seen = set()
if os.path.isfile(seen_path):
    with open(seen_path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            parts = line.rstrip("\r\n").split("\t")
            if len(parts) >= 2:
                seen.add((parts[0], parts[1]))

reader = csv.reader(sys.stdin)
out = sys.stdout.buffer
for row in reader:
    if len(row) < 3:
        continue
    file_id = row[0].strip()
    file_hash = row[1].strip()
    rel_path = row[2]
    if not file_id or not rel_path:
        continue
    if (file_id, file_hash) in seen:
        continue
    seen.add((file_id, file_hash))
    out.write(file_id.encode("utf-8") + b"\0" + file_hash.encode("utf-8") + b"\0" + rel_path.encode("utf-8") + b"\0")
' "$1"
}

# Move one local file into CONSUME_DIR without overwriting an existing file.
move_to_consume() {
    local src="$1"
    local base stem ext target ts seq
    base=$(basename -- "$src")
    target="${CONSUME_DIR}/${base}"
    if [ -e "$target" ]; then
        ts=$(date '+%Y%m%d%H%M%S')
        if [[ "$base" == ?*.* ]]; then
            stem="${base%.*}"
            ext=".${base##*.}"
        else
            stem="$base"
            ext=""
        fi
        seq=1
        while [ -e "${CONSUME_DIR}/${stem}_${ts}_${seq}${ext}" ]; do
            seq=$((seq + 1))
        done
        target="${CONSUME_DIR}/${stem}_${ts}_${seq}${ext}"
    fi
    mv -- "$src" "$target"
}

# Move any leftover files in STAGING_DIR into CONSUME_DIR.
flush_staging() {
    local file
    [ -d "$STAGING_DIR" ] || return 0
    while IFS= read -r -d '' file; do
        move_to_consume "$file"
        copied_count=$((copied_count + 1))
    done < <(find "$STAGING_DIR" -type f -print0)
    find "$STAGING_DIR" -mindepth 1 -type d -empty -delete
}

# Check local prerequisites before calling rclone.
# Prints one Italian problem line, or nothing when all checks pass.
check_prereqs() {
    if ! command -v rclone > /dev/null 2>&1; then
        echo "rclone non è installato su the-grid"
        return 0
    fi
    if [ ! -r "$RCLONE_CONFIG" ]; then
        echo "file di configurazione rclone non leggibile ($RCLONE_CONFIG)"
        return 0
    fi
    if [ "$SEED" -eq 0 ] && { [ ! -d "$CONSUME_DIR" ] || [ ! -w "$CONSUME_DIR" ]; }; then
        echo "cartella consume di Paperless non accessibile ($CONSUME_DIR)"
        return 0
    fi
}

# Send a message through the shared Telegram bot. Returns 0 on success.
# Passes the bot token and chat ID through curl --config on stdin, never argv.
send_telegram() {
    if [ ! -r "$TELEGRAM_DIR/bot_token" ] || [ ! -r "$TELEGRAM_DIR/chat_id" ]; then
        echo "WARN: cannot read the Telegram files in $TELEGRAM_DIR, no message sent"
        return 1
    fi
    if printf 'url = "https://api.telegram.org/bot%s/sendMessage"\ndata-urlencode = "chat_id=%s"\n' \
        "$(tr -d '[:space:]' < "$TELEGRAM_DIR/bot_token")" \
        "$(tr -d '[:space:]' < "$TELEGRAM_DIR/chat_id")" \
        | curl -fsS --max-time 30 --config - --data-urlencode "text=$1" > /dev/null; then
        return 0
    fi
    echo "WARN: Telegram send failed"
    return 1
}

# $1 = status emoji, $2 = Italian message body.
build_message() {
    printf '%s %s\n' "$1" "$HEADER_SERVICE"
    if [ "$TEST" -eq 1 ]; then
        printf '🧪 PROVA: messaggio di test\n'
    fi
    printf '\n%s\n\n' "$2"
    printf '🕒 %s\n🔍 Dettagli: journalctl -u paperless-drive-sync -n 30' "$(date '+%Y-%m-%d %H:%M:%S')"
}

start_ts=$(date +%s)
copied_count=0
pending_count=0
seeded_count=0
problems=$(check_prereqs)

if [ -z "$problems" ]; then
    rclone_args=(
        --config "$RCLONE_CONFIG"
        --drive-skip-gdocs
        --drive-skip-shortcuts
        --contimeout 15s
        --timeout 2m
    )
    # Filters apply to the listing only. "rclone copyto" refuses a single-file copy
    # when a filter is active ("can't limit to single files when using filters").
    # The listing has already removed these files, so copyto does not need them.
    lsf_filter_args=(
        --exclude '*.tmp'
        --exclude '*.part'
        --exclude '*.crdownload'
        --exclude '.DS_Store'
        --exclude 'Thumbs.db'
        --exclude 'desktop.ini'
    )

    if [ "$DRY_RUN" -eq 1 ]; then
        active_cache=$(mktemp -d)
    else
        mkdir -p "$STAGING_DIR" "$CACHE_DIR"
        active_cache="$CACHE_DIR"
    fi

    lsf_err_file=$(mktemp)
    if lsf_csv=$(rclone lsf "${rclone_args[@]}" "${lsf_filter_args[@]}" --cache-dir "$active_cache" --log-level ERROR \
        -R --files-only --csv --format ihp "${REMOTE_NAME}:" 2>"$lsf_err_file"); then
        lsf_rc=0
    else
        lsf_rc=$?
    fi
    lsf_err=$(cat "$lsf_err_file")
    rm -f -- "$lsf_err_file"

    if [ "$lsf_rc" -ne 0 ]; then
        problems="rclone lsf fallito: $(printf '%s\n' "$lsf_err" | sanitize_error)"
    elif [ "$SEED" -eq 1 ]; then
        while IFS= read -r -d '' file_id && IFS= read -r -d '' file_hash && IFS= read -r -d '' rel_path; do
            seeded_count=$((seeded_count + 1))
            if [ "$DRY_RUN" -eq 1 ]; then
                echo "DRY_RUN seed: $rel_path"
            else
                printf '%s\t%s\t%s\n' "$file_id" "$file_hash" "$rel_path" >> "$SEEN_FILE"
            fi
        done < <(printf '%s\n' "$lsf_csv" | filter_unseen_csv "$SEEN_FILE")
        if [ "$DRY_RUN" -eq 0 ] && [ ! -f "$SEEN_FILE" ]; then
            touch "$SEEN_FILE"
        fi
    else
        if [ "$DRY_RUN" -eq 0 ]; then
            # Recover any files left in staging by an earlier interrupted run.
            flush_staging
        fi
        while IFS= read -r -d '' file_id && IFS= read -r -d '' file_hash && IFS= read -r -d '' rel_path; do
            pending_count=$((pending_count + 1))
            if [ "$DRY_RUN" -eq 1 ]; then
                echo "DRY_RUN copy: $rel_path"
                continue
            fi
            base=$(basename -- "$rel_path")
            staged="${STAGING_DIR}/${base}"
            if copy_err=$(rclone copyto "${rclone_args[@]}" --cache-dir "$active_cache" --log-level ERROR \
                "${REMOTE_NAME}:${rel_path}" "$staged" 2>&1); then
                move_to_consume "$staged"
                printf '%s\t%s\t%s\n' "$file_id" "$file_hash" "$rel_path" >> "$SEEN_FILE"
                copied_count=$((copied_count + 1))
            else
                rm -f -- "$staged"
                if [ -z "$problems" ]; then
                    problems="rclone copyto fallito per ${base}: $(printf '%s\n' "$copy_err" | sanitize_error)"
                fi
            fi
        done < <(printf '%s\n' "$lsf_csv" | filter_unseen_csv "$SEEN_FILE")
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        rm -rf -- "$active_cache"
    fi
fi

if [ "$SEED" -eq 1 ]; then
    total_seen=0
    if [ -r "$SEEN_FILE" ]; then
        total_seen=$(wc -l < "$SEEN_FILE")
    fi
    if [ -n "$problems" ]; then
        echo "paperless-drive-sync: seed failed: $problems" >&2
        exit 1
    fi
    echo "paperless-drive-sync: seeded=${seeded_count} total_seen=${total_seen} elapsed=$(( $(date +%s) - start_ts ))s"
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "dry run: no state written"
    fi
    exit 0
fi

previous="ok"
last_mtime=0
if [ -r "$STATE_FILE" ]; then
    previous=$(head -n 1 "$STATE_FILE")
    last_mtime=$(stat -c '%Y' "$STATE_FILE")
fi

now_ts=$(date +%s)
message=""
write_state=0

if [ -n "$problems" ]; then
    new_state="bad"
    if [ "$previous" = "ok" ]; then
        kind="Primo avviso"
        message=$(build_message "🔴" "❌ ${problems}"$'\n'"📌 ${kind}")
        write_state=1
    elif [ $(( now_ts - last_mtime )) -ge "$REMINDER_SECONDS" ]; then
        kind="Promemoria giornaliero: il problema persiste"
        message=$(build_message "🔴" "❌ ${problems}"$'\n'"📌 ${kind}")
        write_state=1
    fi
else
    new_state="ok"
    if [ "$previous" != "ok" ]; then
        message=$(build_message "🔁" "✅ La sincronizzazione Google Drive → Paperless è tornata regolare")
        write_state=1
    elif [ ! -f "$STATE_FILE" ]; then
        write_state=1
    fi
fi

echo "paperless-drive-sync: state=${new_state} previous=${previous} copied=${copied_count} pending=${pending_count} elapsed=$(( $(date +%s) - start_ts ))s"
if [ -n "$problems" ]; then
    echo "$problems"
fi

if [ "$DRY_RUN" -eq 1 ]; then
    if [ -n "$message" ]; then
        printf -- '--- message (dry run, not sent) ---\n%s\n--- end of message ---\n' "$message"
    fi
    echo "dry run: no state written"
    exit 0
fi

if [ -n "$message" ] && ! send_telegram "$message"; then
    echo "WARN: Telegram send failed, state not updated"
    exit 1
fi

if [ "$write_state" -eq 1 ]; then
    mkdir -p "$STATE_DIR"
    printf '%s\n' "$new_state" > "$STATE_FILE"
fi
