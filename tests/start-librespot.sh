#!/bin/bash
#
# Regression tests for start-librespot.sh.
#
# The wrapper calls /usr/bin/librespot and /usr/bin/config-soundcard by
# absolute path, so the tests install mocks there and must run in a
# disposable container, never on a device:
#
#   tests/start-librespot.sh
#
# re-executes itself as root in debian:trixie through docker. The mock
# librespot prints the stderr lines it is given and exits with the given
# status, which is all the wrapper sees of the real one.

set -u

if [ "${1:-}" != "--in-container" ]; then
  repo="$(cd "$(dirname "$0")/.." && pwd)"
  exec docker run --rm -v "$repo:/src:ro" debian:trixie \
    bash /src/tests/start-librespot.sh --in-container
fi

WRAPPER=/src/start-librespot.sh
WORK=$(mktemp -d)
FAILURES=0

# Mocks. hostnamectl, pgrep, avahi-browse and curl are found through PATH,
# so they go in /usr/local/bin; the two called by absolute path replace
# nothing real in a bare container.
mock() {
  local path="$1"
  shift
  printf '#!/bin/bash\n%s\n' "$*" > "$path"
  chmod +x "$path"
}
mock /usr/bin/config-soundcard 'exit 0'
mock /usr/local/bin/hostnamectl 'echo TestPlayer'
mock /usr/local/bin/pgrep 'exit 0'
mock /usr/local/bin/avahi-browse 'exit 0'
# shellcheck disable=SC2016 # expanded by the mocks, not here
mock /usr/local/bin/curl 'case "$*" in
  *api.spotify.com*) [ -n "${MOCK_ME:-}" ] || exit 22; echo "$MOCK_ME" ;;
  *) [ -n "${MOCK_TOKEN:-}" ] || exit 22; echo "$MOCK_TOKEN" ;;
esac'
# shellcheck disable=SC2016
mock /usr/bin/librespot '
printf "%s\n" "$@" > "$MOCK_ARGS"
if [ -n "${MOCK_SAVE:-}" ]; then
  printf "%s\n" "$MOCK_SAVE" > "$SYSTEM_CACHE/credentials.json"
fi
[ -n "${MOCK_STDERR:-}" ] && printf "%s\n" "$MOCK_STDERR" >&2
exit "${MOCK_STATUS:-0}"'

REJECTED='[2026-09-28T12:00:00Z ERROR librespot] could not initialize spirc: Permission denied { Login failed with reason: Bad credentials }'
LOGIN5='[2026-12-16T17:26:03Z ERROR librespot] could not initialize spirc: Invalid state { Login request was denied: INVALID_CREDENTIALS }'
UNAVAILABLE='[2026-09-28T12:00:00Z ERROR librespot] could not initialize spirc: Service unavailable { transport returned no data }'

FREE_ACCOUNT='[2026-09-28T12:00:00Z ERROR librespot_core::session] librespot does not support "free" accounts.'

# Runs the wrapper against a fresh cache holding credentials.json. The
# command substitution only returns once every writer of the pipe has
# exited, the stderr filter included, so its work is done when run returns.
run() {
  CACHE=$(mktemp -d "$WORK/cache.XXXXXX")
  echo '{"username":"test"}' > "$CACHE/credentials.json"
  restart "$@"
}

restart() {
  OUTPUT=$(XDG_RUNTIME_DIR="$CACHE" SYSTEM_CACHE="$CACHE" MOCK_ARGS="$WORK/args" "$@" bash "$WRAPPER" 2>&1)
  STATUS=$?
}

check() {
  local description="$1"
  shift
  if "$@"; then
    echo "ok - $description"
  else
    echo "not ok - $description"
    FAILURES=$((FAILURES + 1))
  fi
}

kept() { [ -f "$CACHE/credentials.json" ] && [ ! -e "$CACHE/credentials.json.rejected" ]; }
set_aside() { [ ! -e "$CACHE/credentials.json" ] && [ -f "$CACHE/credentials.json.rejected" ]; }
not() { ! "$@"; }
logged() { grep -qF -- "$1" <<< "$OUTPUT"; }
passed() { grep -qxF -- "$1" "$WORK/args"; }

run env MOCK_STDERR="$REJECTED" MOCK_STATUS=1
check "rejected credentials are set aside" set_aside
check "librespot's exit status is preserved" [ "$STATUS" -eq 1 ]
check "librespot's error still reaches the journal" logged "$REJECTED"
check "setting the credentials aside is logged" logged "moved them to $CACHE/credentials.json.rejected"

run env MOCK_STDERR="${REJECTED/Bad credentials/Could not validate credentials}" MOCK_STATUS=1
check "credentials that cannot be validated are set aside" set_aside

run env MOCK_STDERR="${REJECTED/Bad credentials/Premium account required}" MOCK_STATUS=1
check "credentials of a free account are set aside" set_aside

# What librespot prints when the cached credentials are those of a free
# account: the login itself succeeds, so this is not a "Login failed" line.
run env MOCK_STDERR="$FREE_ACCOUNT" MOCK_STATUS=1
check "cached credentials of a free account are set aside" set_aside
check "the free account error still reaches the journal" logged "$FREE_ACCOUNT"

run env MOCK_STDERR="$UNAVAILABLE" MOCK_STATUS=1
check "a network failure keeps the credentials" kept

run env MOCK_STDERR="${REJECTED/Bad credentials/Try another access point}" MOCK_STATUS=1
check "running out of access points keeps the credentials" kept

run env MOCK_STATUS=1
check "a bare nonzero exit keeps the credentials" kept

run env MOCK_STATUS=0
check "a clean exit keeps the credentials" kept
check "the cache is passed to librespot" passed "--system-cache"

run env MOCK_TOKEN=token MOCK_STDERR="$REJECTED" MOCK_STATUS=1
check "a rejected audiocontrol token keeps the cached credentials" kept
check "the audiocontrol token is passed to librespot" passed "--access-token"

restart env MOCK_TOKEN=token
check "a rejected token is skipped on restart" not passed "--access-token"
check "the fallback still uses the cache" passed "--system-cache"
restart env MOCK_TOKEN=renewed
check "a renewed token is tried" passed renewed

AUTHENTICATED="[INFO  librespot_core::session] Authenticated as 'test' !"
CONNECTING='[INFO  librespot_core::session] Connecting to AP "ap-gew4.spotify.com:4070"'
run env MOCK_TOKEN=valid MOCK_STDERR="$AUTHENTICATED
$CONNECTING
$REJECTED" MOCK_STATUS=1
check "a later session error is still logged" logged "$REJECTED"
restart env MOCK_TOKEN=valid
check "a later session cannot blacklist the original token" passed valid

run env MOCK_TOKEN=secret-token MOCK_SAVE=from-ap MOCK_STDERR="$CONNECTING
$CONNECTING
$AUTHENTICATED
$LOGIN5" MOCK_STATUS=1
check "the token stays out of the journal" not logged secret-token
check "a token login failure does not quarantine the cache" kept
# The AP can save reusable credentials before Login5 rejects the session.
# Only move them if a separate login from the cache fails too.
restart env MOCK_TOKEN=secret-token MOCK_STDERR="$LOGIN5" MOCK_STATUS=1
check "Login5 rejection also suppresses the token" not passed "--access-token"
check "Login5 rejection on cached login moves the file" set_aside
restart env MOCK_TOKEN=secret-token
check "discovery starts without the rejected token" not passed "--access-token"
check "discovery starts without the rejected cache" set_aside
check "the rejected file is the one saved by the AP login" [ "$(cat "$CACHE/credentials.json.rejected")" = from-ap ]
check "the fallback starts successfully" [ "$STATUS" -eq 0 ]

runtime=$(mktemp -d "$WORK/runtime.XXXXXX")
OUTPUT=$(XDG_RUNTIME_DIR="$runtime" SYSTEM_CACHE='' MOCK_ARGS="$WORK/args" MOCK_TOKEN=private-token MOCK_STDERR="$REJECTED" MOCK_STATUS=1 bash "$WRAPPER" 2>&1)
check "the runtime marker is private" [ "$(stat -c %a "$runtime/librespot-rejected-token")" = 600 ]
check "the runtime marker holds only a digest" grep -qxE '[a-f0-9]{64}' "$runtime/librespot-rejected-token"
OUTPUT=$(XDG_RUNTIME_DIR="$runtime" SYSTEM_CACHE='' MOCK_ARGS="$WORK/args" MOCK_TOKEN=private-token bash "$WRAPPER" 2>&1)
check "token recovery works with persistence disabled" not passed "--access-token"
check "the fallback respects disabled persistence" not passed "--system-cache"

run env MOCK_TOKEN=retry MOCK_STDERR="$UNAVAILABLE" MOCK_STATUS=1
restart env MOCK_TOKEN=retry
check "a transient failure allows the same token again" passed retry
run env MOCK_STDERR="${LOGIN5/INVALID_CREDENTIALS/TRY_AGAIN_LATER}" MOCK_STATUS=1
check "other Login5 failures keep the credentials" kept

FREE='{"id":"x","product":"free","type":"user"}'
PREMIUM='{"id":"x","product":"premium","type":"user"}'

# librespot refuses a free account and exits 1, which systemd restarts every
# ten seconds for ever, so a token of a free account must never reach it.
run env MOCK_TOKEN=token MOCK_ME="$FREE" MOCK_STATUS=0
check "the token of a free account is not passed to librespot" not passed "--access-token"
check "a free account is logged" logged "not a premium account"
check "the cache is still passed without the token" passed "--system-cache"

run env MOCK_TOKEN=token MOCK_ME="${FREE/free/open}" MOCK_STATUS=0
check "the token of an open account is not passed to librespot" not passed "--access-token"

run env MOCK_TOKEN=token MOCK_ME="$PREMIUM" MOCK_STATUS=0
check "the token of a premium account is passed to librespot" passed "--access-token"

run env MOCK_TOKEN=token MOCK_STATUS=0
check "a token whose account cannot be looked up is still passed" passed "--access-token"

run env MOCK_TOKEN=token MOCK_ME='{"error":"unexpected"}' MOCK_STATUS=0
check "a reply without a product is not taken for a free account" passed "--access-token"

run env MOCK_TOKEN=token MOCK_ME="$FREE" MOCK_STATUS=1 MOCK_STDERR="$REJECTED"
check "cached credentials are still watched when the token is dropped" set_aside

CACHE="$WORK/cache.missing"
mkdir -p "$CACHE"
OUTPUT=$(SYSTEM_CACHE="$CACHE" MOCK_ARGS="$WORK/args" MOCK_STDERR="$REJECTED" MOCK_STATUS=1 bash "$WRAPPER" 2>&1)
STATUS=$?
check "a missing credentials file does not break the filter" [ "$STATUS" -eq 1 ]
check "a missing credentials file is not reported as set aside" not logged "moved them"

CACHE="$WORK/cache.rotate"
mkdir -p "$CACHE"
echo old > "$CACHE/credentials.json.rejected"
echo new > "$CACHE/credentials.json"
OUTPUT=$(SYSTEM_CACHE="$CACHE" MOCK_ARGS="$WORK/args" MOCK_STDERR="$REJECTED" MOCK_STATUS=1 bash "$WRAPPER" 2>&1)
check "a newer rejection replaces an older one" [ "$(cat "$CACHE/credentials.json.rejected")" = new ]

OUTPUT=$(SYSTEM_CACHE='' MOCK_ARGS="$WORK/args" MOCK_STDERR="$REJECTED" MOCK_STATUS=1 bash "$WRAPPER" 2>&1)
STATUS=$?
check "without persistence librespot still starts" [ "$STATUS" -eq 1 ]
check "without persistence no cache is passed" not passed "--system-cache"

OUTPUT=$(CACHED_CREDENTIALS="$WORK/elsewhere" SYSTEM_CACHE='' MOCK_ARGS="$WORK/args" MOCK_STDERR="$REJECTED" MOCK_STATUS=1 bash "$WRAPPER" 2>&1)
check "the environment cannot point the filter at another file" not logged "moved them"

# Credentials written by an older librespot are world readable; librespot
# only sets 0600 on a file it creates.
CACHE="$WORK/old-file"
mkdir -p "$CACHE"
echo '{"username":"test"}' > "$CACHE/credentials.json"
chmod 644 "$CACHE/credentials.json"
OUTPUT=$(SYSTEM_CACHE="$CACHE" MOCK_ARGS="$WORK/args" MOCK_STATUS=0 bash "$WRAPPER" 2>&1)
check "an older world-readable credentials file is set to 0600" [ "$(stat -c %a "$CACHE/credentials.json")" = 600 ]

# A device upgraded from 0.7.1.1 or earlier still has /var/lib/librespot
# 0775 and owned by the retired librespot system user. Credentials do not
# belong in a directory another user controls.
CACHE="$WORK/foreign"
mkdir -p "$CACHE"
chown nobody "$CACHE"
chmod 775 "$CACHE"
OUTPUT=$(SYSTEM_CACHE="$CACHE" MOCK_ARGS="$WORK/args" MOCK_STATUS=0 bash "$WRAPPER" 2>&1)
STATUS=$?
check "a directory owned by another user is not passed" not passed "--system-cache"
check "a directory owned by another user is logged" logged "belongs to nobody"
check "librespot still starts without persistence" [ "$STATUS" -eq 0 ]

CACHE="$WORK/missing/librespot"
OUTPUT=$(SYSTEM_CACHE="$CACHE" MOCK_ARGS="$WORK/args" MOCK_STATUS=0 bash "$WRAPPER" 2>&1)
check "a directory that does not exist yet is left to librespot" passed "--system-cache"

# rodio keeps its stream running when idle, which holds the sound card open.
run env -u BACKEND MOCK_STATUS=0
check "the alsa backend is the default" [ "$(grep -xA1 -- --backend "$WORK/args" | tail -1)" = alsa ]
run env BACKEND=rodio MOCK_STATUS=0
check "the backend can be overridden" [ "$(grep -xA1 -- --backend "$WORK/args" | tail -1)" = rodio ]

rm -rf "$WORK"
if [ "$FAILURES" -ne 0 ]; then
  echo "$FAILURES failure(s)"
  exit 1
fi
echo "all passed"
