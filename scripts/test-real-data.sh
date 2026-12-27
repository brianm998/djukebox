#!/bin/bash
# SPDX-License-Identifier: MIT
#
# The slow, real-data suite: real audio files, the real server and the real
# client together. Not part of any test-step suite and not in the landing tier;
# it runs on a schedule against develop. Needs macOS (say, afconvert, afinfo and
# an audio stack for AVAudioEngine).
#
# What it does:
#   1. makes three short and two long spoken m4a files and a truncated
#      (corrupt) one in a temporary directory, with JSON sidecars written the
#      way mp3.pl does
#   2. builds and starts the real server on a localhost port the system picks,
#      with its database, music and history paths inside that directory
#   3. runs RealData/ (swift-testing) against it, for at most
#      RD_TEST_TIMEOUT seconds (default 900), building included
# Prints `test <name> ... ok|FAILED` lines, and `measure ...` lines for how long
# a queue move took (nothing asserts on them), and exits non-zero on any failure.
# The server is stopped and the directory removed on exit, even on failure.

set -u
cd "$(dirname "$0")/.." || exit 2
REPO=$(pwd)

TMP_ROOT=$(cd "${TMPDIR:-/tmp}" && pwd -P)
WORK=$(mktemp -d "$TMP_ROOT/djukebox-real-data.XXXXXX") || exit 2
SERVER_PID=""
TEST_PID=""
TEST_LIMIT=${RD_TEST_TIMEOUT:-900}
failed=0

# kill_tree <pid>: the process and everything it started, children first
# (swift test runs the tests in a child of its own)
kill_tree() {
    local child
    for child in $(pgrep -P "$1"); do
        kill_tree "$child"
    done
    kill -9 "$1" 2>/dev/null
}

cleanup() {
    if [ -n "$TEST_PID" ] && kill -0 "$TEST_PID" 2>/dev/null; then
        kill_tree "$TEST_PID"
    fi
    if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill "$SERVER_PID" 2>/dev/null
        for _ in $(seq 1 50); do
            kill -0 "$SERVER_PID" 2>/dev/null || break
            sleep 0.1
        done
        kill -9 "$SERVER_PID" 2>/dev/null
    fi
    # only ever remove what this run created under the temp root
    case "$WORK" in
        "$TMP_ROOT"/djukebox-real-data.*) rm -rf "$WORK" ;;
    esac
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() {
    echo "test $1 ... FAILED"
    echo "$2" >&2
    exit 1
}

for tool in say afconvert afinfo curl pgrep swift; do
    command -v "$tool" >/dev/null 2>&1 || fail "setup" "missing tool: $tool"
done

MUSIC="$WORK/music"
HISTORY="$WORK/history"
mkdir -p "$MUSIC" "$HISTORY" || fail "setup" "cannot create $WORK"

HASH_A=$(printf 'a%.0s' $(seq 1 40))
HASH_B=$(printf 'b%.0s' $(seq 1 40))
HASH_C=$(printf 'c%.0s' $(seq 1 40))
HASH_BAD=$(printf 'd%.0s' $(seq 1 40))
HASH_LONG_A=$(printf 'e%.0s' $(seq 1 40))
HASH_LONG_B=$(printf 'f%.0s' $(seq 1 40))

# make_fixture <name> <hash> <text> [min-seconds]: speech -> aiff -> AAC m4a, plus its sidecar
make_fixture() {
    local name=$1 hash=$2 text=$3 min=${4:-4}
    say -o "$WORK/$name.aiff" "$text" || fail "fixture-$name" "say failed"
    afconvert -f m4af -d aac "$WORK/$name.aiff" "$MUSIC/$name.m4a" \
        || fail "fixture-$name" "afconvert failed"
    local secs
    secs=$(afinfo "$MUSIC/$name.m4a" | awk '/estimated duration/ {print $3}')
    [ -n "$secs" ] || fail "fixture-$name" "afinfo gave no duration"
    awk -v s="$secs" -v m="$min" 'BEGIN { exit !(s >= m) }' \
        || fail "fixture-$name" "fixture is only $secs s long"
    printf -v "DUR_$name" '%s' "$secs"
    local clock
    clock=$(awk -v s="$secs" 'BEGIN { s = int(s); printf "%d:%02d:%02d", s/3600, (s%3600)/60, s%60 }')
    printf '{"Artist":"RealData","Band":"RealData","Title":"%s","Filename":"%s.m4a","SHA1":"%s","Duration":"%s"}\n' \
        "$name" "$name" "$hash" "$clock" > "$MUSIC/$name.json"
}

TEXT="This is a short test recording for the real data suite. It is spoken by the computer so that it has a known length, and it goes on long enough to be played."
make_fixture A "$HASH_A" "$TEXT One."
make_fixture B "$HASH_B" "$TEXT Two."
make_fixture C "$HASH_C" "$TEXT Three."
# long enough to be moved between players in the middle of the song
make_fixture L1 "$HASH_LONG_A" "$TEXT Four. $TEXT $TEXT $TEXT" 30
make_fixture L2 "$HASH_LONG_B" "$TEXT Five. $TEXT $TEXT $TEXT" 30

# a truncated copy: the container is cut off before its index, so it cannot be opened
head -c 2000 "$MUSIC/A.m4a" > "$MUSIC/BAD.m4a"
printf '{"Artist":"RealData","Band":"RealData","Title":"BAD","Filename":"BAD.m4a","SHA1":"%s","Duration":"0:00:05"}\n' \
    "$HASH_BAD" > "$MUSIC/BAD.json"

echo "building the server..." >&2
swift build --package-path djukebox_server --product Run >&2 || fail "build-server" "swift build failed"
BIN_DIR=$(swift build --package-path djukebox_server --show-bin-path) || fail "build-server" "no bin path"

DJUKEBOX_DB_PATH="$WORK/db.sqlite" \
DJUKEBOX_MUSIC_DIR="$MUSIC" \
DJUKEBOX_HISTORY_DIR="$HISTORY" \
    "$BIN_DIR/Run" serve --hostname 127.0.0.1 --port 0 > "$WORK/server.log" 2>&1 &
SERVER_PID=$!

# port 0: the system picks a free one, and Vapor logs which
up=0
PORT=""
for _ in $(seq 1 300); do
    kill -0 "$SERVER_PID" 2>/dev/null || break
    PORT=$(sed -nE 's#.*Server started on http://127\.0\.0\.1:([0-9]+).*#\1#p' "$WORK/server.log" | head -n 1)
    if [ -n "$PORT" ] && curl -s -f -o /dev/null --max-time 2 "http://127.0.0.1:$PORT/version"; then
        up=1
        break
    fi
    sleep 0.5
done
if [ "$up" != 1 ]; then
    tail -n 30 "$WORK/server.log" >&2
    fail "start-server" "the server did not come up"
fi
echo "test start-server ... ok"

export RD_URL="http://127.0.0.1:$PORT"
export RD_HASH_A="$HASH_A" RD_HASH_B="$HASH_B" RD_HASH_C="$HASH_C" RD_HASH_BAD="$HASH_BAD"
export RD_DUR_A="$DUR_A" RD_DUR_B="$DUR_B" RD_DUR_C="$DUR_C"
export RD_HASH_LONG_A="$HASH_LONG_A" RD_HASH_LONG_B="$HASH_LONG_B"
# where the client tests keep their library and state; removed with the rest
export RD_CLIENT_DIR="$WORK/client"

swift test --package-path RealData > "$WORK/swift-test.log" 2>&1 &
TEST_PID=$!
deadline=$((SECONDS + TEST_LIMIT))
timed_out=0
while kill -0 "$TEST_PID" 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
        timed_out=1
        kill_tree "$TEST_PID"
        break
    fi
    sleep 1
done
wait "$TEST_PID"
status=$?
TEST_PID=""
if [ "$timed_out" = 1 ]; then
    echo "test real-data-timeout ... FAILED"
    echo "swift test did not finish within $TEST_LIMIT s" >&2
fi

# swift-testing prints "✔ Test name() passed after ..." / "✘ Test name() failed after ..."
seen=$(sed -nE 's/^[^T]*Test "?([A-Za-z0-9_]+)(\(\))?"? (passed|failed) after .*/\1 \3/p' "$WORK/swift-test.log")
while read -r name result; do
    [ -n "$name" ] || continue
    if [ "$result" = passed ]; then
        echo "test $name ... ok"
    else
        echo "test $name ... FAILED"
        failed=1
    fi
done <<< "$seen"
grep '^measure ' "$WORK/swift-test.log"

if [ "$status" -ne 0 ]; then
    failed=1
    [ -n "$seen" ] || [ "$timed_out" = 1 ] || echo "test real-data-build ... FAILED"
    grep -E "error|Issue|failed" "$WORK/swift-test.log" | head -40 >&2
    echo "--- server log tail ---" >&2
    tail -n 30 "$WORK/server.log" >&2
fi
exit "$failed"
