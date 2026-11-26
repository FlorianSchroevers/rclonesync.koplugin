#!/bin/sh
# Runs one rclone job for the rclone sync KOReader plugin.
# main.lua passes everything in environment variables:
#   RS_RCLONE   rclone binary            RS_CONFIG  rclone.conf
#   RS_STATE    state folder (log, result, lock)
#   RS_MODE     "copy" or "sync"         RS_SOURCE  remote:path      RS_DEST  local folder
#   RS_FILTERS  rclone filter file (optional)
#   RS_FLAGS    extra rclone flags, split on spaces (optional)
#   RS_DRYRUN   "1" for a preview with --dry-run
#   RS_CA       CA bundle for TLS (optional)
# When done, writes "<exit code> <copied> <deleted>" to $RS_STATE/result.
set -f # no globbing when RS_FLAGS is split

LOCK=$RS_STATE/running
if [ -f "$LOCK" ] && kill -0 "$(cat "$LOCK")" 2>/dev/null; then exit 0; fi
echo $$ > "$LOCK"
rm -f "$RS_STATE/result"

case $RS_MODE in sync|copy) ;; *) RS_MODE=copy ;; esac
if [ -n "$RS_CA" ] && [ -f "$RS_CA" ]; then export SSL_CERT_FILE="$RS_CA"; fi

set --
if [ -n "$RS_FILTERS" ]; then set -- "$@" --filter-from "$RS_FILTERS"; fi
if [ "$RS_DRYRUN" = 1 ]; then
    set -- "$@" --dry-run
    LOG=$RS_STATE/preview.log
else
    LOG=$RS_STATE/last.log
fi

rm -f "$LOG.tmp"
# shellcheck disable=SC2086 # RS_FLAGS is split on purpose
"$RS_RCLONE" --config "$RS_CONFIG" "$RS_MODE" "$RS_SOURCE" "$RS_DEST" "$@" \
    --modify-window 2s --contimeout 15s --timeout 60s --retries 2 --low-level-retries 3 \
    --log-level INFO --log-file "$LOG.tmp" $RS_FLAGS
RC=$?
if [ ! -f "$LOG.tmp" ]; then echo "rclone could not be started (exit $RC): $RS_RCLONE" > "$LOG.tmp"; fi
mv -f "$LOG.tmp" "$LOG"

if [ "$RS_DRYRUN" = 1 ]; then
    COPIED=$(grep -c "Skipped copy as --dry-run" "$LOG")
    DELETED=$(grep -c "Skipped delete as --dry-run" "$LOG")
else
    COPIED=$(grep -c ": Copied (" "$LOG")
    DELETED=$(grep -c ": Deleted$" "$LOG")
fi
echo "$RC $COPIED $DELETED" > "$RS_STATE/result"
rm -f "$LOCK"
