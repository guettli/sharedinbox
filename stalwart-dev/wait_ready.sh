# shellcheck shell=bash
# Sourced by the stalwart-dev test scripts: starts ./start in the background
# and waits until Stalwart answers on JMAP (up to 60 s — the first start
# builds the provisioned image, see Dockerfile).
#
# Needs STALWART_TMPDIR. Sets LOGFILE, STALWART_PID and, from the ports.env
# that ./start writes, STALWART_URL and the STALWART_*_PORT variables. Exits
# the calling script, printing the log, when Stalwart does not come up.
start_stalwart_and_wait() {
    mkdir -p "$STALWART_TMPDIR"
    LOGFILE="${STALWART_TMPDIR}/stalwart.log"
    rm -f "$LOGFILE"

    "$(dirname "${BASH_SOURCE[0]}")/start" >"$LOGFILE" 2>&1 &
    STALWART_PID=$!

    for _i in $(seq 1 120); do
        # shellcheck source=/dev/null
        [ -f "${STALWART_TMPDIR}/ports.env" ] && . "${STALWART_TMPDIR}/ports.env"
        grep -E "already in use" "$LOGFILE" >/dev/null 2>&1 && {
            cat "$LOGFILE"; echo "Stalwart port already in use"; exit 1
        }
        kill -0 "$STALWART_PID" 2>/dev/null || {
            cat "$LOGFILE"; echo "Stalwart process died unexpectedly"; exit 1
        }
        if [ -n "${STALWART_URL:-}" ] && \
           curl -s --max-time 1 -o /dev/null "${STALWART_URL}/.well-known/jmap" 2>/dev/null; then
            break
        fi
        sleep 0.5
    done

    [ -n "${STALWART_URL:-}" ] || { cat "$LOGFILE"; echo "Stalwart did not publish its chosen ports"; exit 1; }
    curl -s --max-time 1 -o /dev/null "${STALWART_URL}/.well-known/jmap" || {
        cat "$LOGFILE"; echo "Stalwart did not become ready"; exit 1
    }
}
