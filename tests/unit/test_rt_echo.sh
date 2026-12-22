#!/bin/sh
# The echo test: 1 GB with random split sizes under valgrind without errors
# (docs/design/verification.md).
# Builds tests/unit/test_rt_echo.pas with the unit-test flags, runs the echo
# server under valgrind memcheck and the client natively, and checks: client
# verified every byte, server exited 0, valgrind reported 0 errors.
# Usage: tests/unit/test_rt_echo.sh [bytes] [seed]     (default 1073741824 1)
# Env: OUT_DIR build directory (default build/unit);
#      VALGRIND valgrind command (default: build/tools/bin/valgrind, from
#      tools/get-tools.sh);
#      NO_VALGRIND=1 runs the server natively (quick check, no valgrind);
#      USE_DOCKER=auto|1|0 (default auto): when host valgrind memcheck
#      cannot start (e.g. missing ld.so debuginfo), build and run inside
#      DOCKER_IMAGE (default bearings-memcheck:debian, based on debian:latest).
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT_DIR:-$ROOT/build/unit}
BYTES=${1:-1073741824}
SEED=${2:-1}
VG=${VALGRIND:-$ROOT/build/tools/bin/valgrind}
USE_DOCKER=${USE_DOCKER:-auto}
DOCKER_IMAGE=${DOCKER_IMAGE:-bearings-memcheck:debian}

if [ "${NO_VALGRIND:-0}" != 1 ] && [ "${IN_DOCKER:-0}" != 1 ] && [ "$USE_DOCKER" != 0 ]; then
  NEED_DOCKER=0
  if [ "$USE_DOCKER" = 1 ]; then
    NEED_DOCKER=1
  else
    TRUE_BIN=/bin/true
    [ -x /usr/bin/true ] && TRUE_BIN=/usr/bin/true
    if ! "$VG" --tool=memcheck -q "$TRUE_BIN" >/dev/null 2>&1; then
      if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        NEED_DOCKER=1
      fi
    fi
  fi
  if [ "$NEED_DOCKER" = 1 ]; then
    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
      echo "test_rt_echo: USE_DOCKER=1 requested, but docker is unavailable"
      exit 1
    fi
    mkdir -p "$OUT/docker"
    if ! docker image inspect "$DOCKER_IMAGE" >/dev/null 2>&1; then
      echo "test_rt_echo: building $DOCKER_IMAGE (see $OUT/test_rt_echo.docker.build.log)"
      if ! docker build -t "$DOCKER_IMAGE" - > "$OUT/test_rt_echo.docker.build.log" 2>&1 <<'EOF'
FROM debian:latest
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update -qq && \
    apt-get install -y -qq --no-install-recommends \
      fp-compiler fp-units-rtl fp-units-fcl fp-units-base \
      libc6-dev valgrind libc6-dbg && \
    rm -rf /var/lib/apt/lists/*
EOF
      then
        echo "test_rt_echo: docker build FAILED (see $OUT/test_rt_echo.docker.build.log)"
        tail -20 "$OUT/test_rt_echo.docker.build.log"
        exit 1
      fi
    fi
    echo "test_rt_echo: running under valgrind in docker ($DOCKER_IMAGE)"
    exec docker run --rm \
      --user "$(id -u):$(id -g)" \
      -e HOME=/tmp \
      -e IN_DOCKER=1 \
      -e OUT_DIR=/out \
      -e VALGRIND=/usr/bin/valgrind \
      -v "$ROOT:/src:ro" \
      -v "$OUT/docker:/out" \
      -w /src \
      "$DOCKER_IMAGE" \
      sh /src/tests/unit/test_rt_echo.sh "$BYTES" "$SEED"
  fi
fi

# own unit directory: this build uses -dWD_DEBUG, the unit tests do not
UO="$OUT/test_rt_echo.units"
mkdir -p "$OUT" "$UO"
FU="-Fu$ROOT/src/rt -Fu$ROOT/src/http -Fu$ROOT/src/http1"
# shellcheck disable=SC2086
if ! fpc -Mobjfpc -Sh -O2 -gl -Cr -Co -Ct -Sa -dWD_DEBUG $FU -FU"$UO" -FE"$OUT" \
    "$ROOT/tests/unit/test_rt_echo.pas" > "$OUT/test_rt_echo.build.log" 2>&1; then
  echo "test_rt_echo: BUILD FAILED (see $OUT/test_rt_echo.build.log)"
  exit 1
fi
PORTF="$OUT/test_rt_echo.port"
VGLOG="$OUT/test_rt_echo.valgrind.log"
rm -f "$PORTF" "$VGLOG"
if [ "${NO_VALGRIND:-0}" = 1 ]; then
  "$OUT/test_rt_echo" --server > "$PORTF" &
else
  $VG --tool=memcheck --error-exitcode=99 --leak-check=full --errors-for-leak-kinds=definite \
    --log-file="$VGLOG" \
    "$OUT/test_rt_echo" --server > "$PORTF" &
fi
SPID=$!
I=0
while ! grep -q '^port ' "$PORTF" 2>/dev/null; do
  if ! kill -0 "$SPID" 2>/dev/null; then
    if wait "$SPID"; then SR=0; else SR=$?; fi
    if [ "${NO_VALGRIND:-0}" != 1 ] && [ -s "$VGLOG" ]; then
      cat "$VGLOG"
      echo "test_rt_echo: server exited before listening (exit $SR, see $VGLOG)"
    else
      echo "test_rt_echo: server exited before listening (exit $SR)"
    fi
    exit 1
  fi
  I=$((I + 1))
  if [ "$I" -gt 300 ]; then
    kill "$SPID" 2>/dev/null || true
    wait "$SPID" 2>/dev/null || true
    if [ "${NO_VALGRIND:-0}" != 1 ] && [ -s "$VGLOG" ]; then
      cat "$VGLOG"
      echo "test_rt_echo: server did not start (see $VGLOG)"
    else
      echo "test_rt_echo: server did not start"
    fi
    exit 1
  fi
  sleep 0.1
done
PORT=$(awk '/^port /{print $2}' "$PORTF")
if "$OUT/test_rt_echo" --client "$PORT" "$BYTES" "$SEED"; then CR=0; else CR=$?; fi
if wait $SPID; then SR=0; else SR=$?; fi
echo "test_rt_echo: bytes=$BYTES client exit $CR, server exit $SR"
if [ "${NO_VALGRIND:-0}" != 1 ]; then
  grep -E 'ERROR SUMMARY|definitely lost|indirectly lost|Invalid|uninitialised' "$VGLOG" | head -20
fi
if [ "$CR" -eq 0 ] && [ "$SR" -eq 0 ]; then
  echo "test_rt_echo: passed"
  exit 0
fi
echo "test_rt_echo: FAILED"
exit 1
