#!/usr/bin/env bash
# Starts Stalwart in the background on fresh random ports, runs Flutter
# integration tests, then stops it.
set -Eeuo pipefail
[ "$(id -u)" != "0" ] || { echo "ERROR: Do not run as root. See DEVELOPMENT.md."; exit 1; }
trap 'echo "Warning: A command failed ($0:$LINENO)"; exit 3' ERR

export STALWART_USER_B="${STALWART_USER_B:-alice@example.com}"
export STALWART_PASS_B="${STALWART_PASS_B:-secret}"
export STALWART_USER_C="${STALWART_USER_C:-bob@example.com}"
export STALWART_PASS_C="${STALWART_PASS_C:-secret}"
export STALWART_RANDOM_PORTS=1
STALWART_TMPDIR="$(mktemp -d /tmp/stalwart-dev-XXXXXX)"
export STALWART_TMPDIR

# Kill any stalwart left over from a previous run.
pkill -x stalwart 2>/dev/null && sleep 0.5 || true

tmp=$(mktemp)
trap 'kill "${STALWART_PID:-}" 2>/dev/null || true; wait "${STALWART_PID:-}" 2>/dev/null || true; rm -f "$tmp"' EXIT
# shellcheck source=stalwart-dev/wait_ready.sh
. "$(dirname "$0")/wait_ready.sh"
start_stalwart_and_wait

echo "Stalwart ready — IMAP=:${STALWART_IMAP_PORT:-?}  SMTP=:${STALWART_SMTP_PORT:-?}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Export vars so flutter test can read them.
export STALWART_IMAP_HOST="127.0.0.1"
export STALWART_SMTP_HOST="127.0.0.1"

START=$(date +%s)
run_tests() {
  # If unit tests already produced a coverage baseline, merge integration coverage
  # into it so the final gate reflects both suites.
  # Concurrency defaults to `flutter test`'s CPU-count value; backend tests
  # shard across the aliceN/bobN pool created by stalwart-dev/provision.sh so they no
  # longer race on shared mailboxes.
  local target="${1:-test/backend/}"
  if [ -f coverage/lcov.info ]; then
    cp coverage/lcov.info coverage/lcov.base.info
    flutter test --coverage --merge-coverage --reporter compact "$target" >"$tmp" 2>&1
    rm -f coverage/lcov.base.info
  else
    flutter test --reporter compact "$target" >"$tmp" 2>&1
  fi
}
if run_tests "${@:-}"; then
  grep -E "^All [0-9]+ tests passed" "$tmp" || tail -1 "$tmp"
else
  cat "$tmp"
  exit 1
fi
END=$(date +%s)
echo "test-backend: $((END - START))s"
