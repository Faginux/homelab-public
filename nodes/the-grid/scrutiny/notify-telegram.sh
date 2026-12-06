#!/bin/sh
# =============================================================================
#  Scrutiny -> Telegram (shared bot "Ops"), uniform header of
#  CENSIMENTO-BOT-TELEGRAM.md: <status> <host> · <service>.
#
#  Scrutiny runs this script for each notification (notify URL
#  script:///opt/scrutiny/notify/notify-telegram.sh). Scrutiny gives the data in
#  SCRUTINY_* environment variables (docs/TROUBLESHOOTING_NOTIFICATIONS.md of
#  v0.10.0). The message text is in Italian: it is for Faginux.
#
#  The token and the chat_id never go into the arguments of curl (other
#  processes can read the arguments). curl reads them with --config from stdin.
#  Same method as nodes/the-grid/backup-freshness/check-backup-freshness.sh.
# =============================================================================

set -u

SECRETS_DIR="/run/secrets/telegram"

if [ ! -r "$SECRETS_DIR/bot_token" ] || [ ! -r "$SECRETS_DIR/chat_id" ]; then
    echo "notify-telegram: cannot read bot_token or chat_id in $SECRETS_DIR" >&2
    exit 1
fi

# Status: SMART failure of the maker = blocking. Scrutiny thresholds, collector
# errors and missed uploads = not blocking, but read them. v0.9 used the names
# SmartFail and ScrutinyFail: both forms are here.
case "${SCRUTINY_FAILURE_TYPE:-}" in
    SmartFailure|SmartFail)       status="🔴"; reason="Errore SMART del produttore" ;;
    ScrutinyFailure|ScrutinyFail) status="⚠️"; reason="Soglia Scrutiny superata (tassi di guasto Backblaze)" ;;
    CollectorError)               status="⚠️"; reason="Il collector non riesce a leggere il disco" ;;
    MissedUpload)                 status="⚠️"; reason="Il collector non ha inviato dati in tempo" ;;
    EmailTest)                    status="ℹ️"; reason="Notifica di prova" ;;
    *)                            status="⚠️"; reason="Evento ${SCRUTINY_FAILURE_TYPE:-sconosciuto}" ;;
esac

# Host: the host ID that each collector sends (COLLECTOR_HOST_ID / host.id).
case "${SCRUTINY_HOST_ID:-}" in
    the-grid)        host="🐧 the-grid" ;;
    scope)       host="🍓 scope" ;;
    ARCADE) host="🖥️ ARCADE" ;;
    "")         host="❔ host sconosciuto" ;;
    *)          host="❔ ${SCRUTINY_HOST_ID}" ;;
esac

text="${status} ${host} · 💽 Scrutiny
${reason}"

# A missed upload or a collector error can come with no device: then no disk line.
disk="${SCRUTINY_FRIENDLY_NAME:-}"
[ -n "$disk" ] || disk="${SCRUTINY_DEVICE_NAME:-}"
if [ -n "$disk" ]; then
    text="${text}
Disco: ${disk} (${SCRUTINY_DEVICE_TYPE:-n/d}), seriale ${SCRUTINY_DEVICE_SERIAL:-n/d}"
fi
if [ -n "${SCRUTINY_SUBJECT:-}" ]; then
    text="${text}
${SCRUTINY_SUBJECT}"
fi

if printf 'url = "https://api.telegram.org/bot%s/sendMessage"\ndata-urlencode = "chat_id=%s"\n' \
    "$(tr -d '[:space:]' < "$SECRETS_DIR/bot_token")" "$(tr -d '[:space:]' < "$SECRETS_DIR/chat_id")" \
    | curl -fsS --max-time 30 --config - --data-urlencode "text=$text" > /dev/null; then
    exit 0
fi

echo "notify-telegram: the Telegram request failed" >&2
exit 1
