#!/bin/bash
# Smoke-test a UHF Server image: start it, check the API and password,
# then exercise ffmpeg (x264, x265) and Comskip inside the container.
#
# Usage: scripts/smoke-test.sh <image> [host-port]
set -euo pipefail

IMAGE="${1:?usage: $0 <image> [host-port]}"
PORT="${2:-18080}"
NAME="uhf-smoke-$$"
TMP="$(mktemp -d)"

cleanup() {
    docker rm -f "${NAME}" >/dev/null 2>&1 || true
    rm -rf "${TMP}" 2>/dev/null || true
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; docker logs "${NAME}" 2>&1 | tail -30 >&2 || true; exit 1; }

echo "== Starting ${IMAGE}"
docker run -d --init --name "${NAME}" \
    -p "127.0.0.1:${PORT}:8000" \
    -e UHF_PASSWORD=smoke-test \
    -e UHF_SINGLE_FILE_RECORDINGS=true \
    -v "${TMP}/recordings:/recordings" \
    -v "${TMP}/data:/var/lib/uhf-server" \
    "${IMAGE}" >/dev/null

echo "== Architecture: $(docker exec "${NAME}" uname -m)"

STATS=""
for _ in $(seq 1 60); do
    STATS="$(curl -fsS -m 5 "http://127.0.0.1:${PORT}/server/stats" 2>/dev/null)" && break
    [ "$(docker inspect -f '{{.State.Running}}' "${NAME}")" = "true" ] || fail "container exited"
    sleep 2
done
[ -n "${STATS}" ] || fail "server did not answer /server/stats within 120s"

python3 - "${STATS}" <<'EOF' || fail "stats check"
import json, sys
d = json.loads(sys.argv[1])
print(f"== UHF Server {d['version']}: ffmpeg={d['ffmpeg_available']} comskip={d['comskip_available']}")
assert d["ffmpeg_available"] and d["comskip_available"], "ffmpeg or comskip unavailable"
EOF

CODE="$(curl -s -m 5 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
    -d '{"password":"wrong","device_id":"smoke-test"}' "http://127.0.0.1:${PORT}/auth/password-login")"
[ "${CODE}" = "401" ] || fail "wrong password returned HTTP ${CODE}, expected 401"
echo "== Password enforced (wrong password -> 401)"

# Capture the log first: with pipefail, `docker logs | grep -q` fails when grep
# exits early and docker logs gets SIGPIPE.
docker logs "${NAME}" >"${TMP}/startup.log" 2>&1
grep -q -- 'Single-File Recordings: true' "${TMP}/startup.log" || fail "single-file option not applied"

echo "== ffmpeg: $(docker exec "${NAME}" ffmpeg -version | head -1)"
docker exec "${NAME}" ffmpeg -v error -f lavfi -i testsrc2=size=1280x720:rate=30 -f lavfi -i sine=frequency=440 \
    -t 20 -c:v libx264 -preset veryfast -c:a aac -f mpegts /tmp/smoke-x264.ts || fail "x264 encode"
docker exec "${NAME}" ffmpeg -v error -f lavfi -i testsrc2=size=640x360:rate=30 \
    -t 3 -c:v libx265 -preset ultrafast -f mpegts /tmp/smoke-x265.ts || fail "x265 encode"
echo "== x264 and x265 encodes OK"

# Comskip exits 0 when it finds commercials and 1 when it finds none; anything else is an error.
set +e
docker exec "${NAME}" sh -c 'cd /tmp && comskip --quiet /tmp/smoke-x264.ts >/tmp/comskip.log 2>&1'
RC=$?
set -e
[ "${RC}" -le 1 ] || { docker exec "${NAME}" tail -20 /tmp/comskip.log >&2; fail "comskip exited ${RC}"; }
echo "== Comskip OK (exit ${RC})"

# comskip-rebase: two ffmpeg "attempts" whose timestamps both restart at zero,
# merged the way --single-file-recordings does. Plain Comskip sees only the last
# 10s; through the wrapper it must see all 20s and write index.cut beside them.
docker exec "${NAME}" sh -c 'test -x "${COMSKIP_PATH}"' || fail "COMSKIP_PATH is not an executable wrapper"
docker exec "${NAME}" bash -c '
    set -e; d=/tmp/rebase; mkdir -p "$d"; cd "$d"; off=0
    printf "#EXTM3U\n#EXT-X-VERSION:6\n#EXT-X-TARGETDURATION:4\n#EXT-X-PLAYLIST-TYPE:VOD\n" > index.m3u8
    for i in 1 2; do
        ffmpeg -v error -nostdin -i /tmp/smoke-x264.ts -t 10 -c copy -f hls -hls_time 4 -hls_list_size 0 \
            -hls_flags single_file -hls_segment_filename a$i.ts -y a$i.m3u8
        echo "#EXT-X-DISCONTINUITY" >> index.m3u8
        awk -v base=$off "/^#EXTINF/ {print} /^#EXT-X-BYTERANGE:/ {split(substr(\$0, 18), p, \"@\"); printf \"#EXT-X-BYTERANGE:%d@%d\nindex.ts\n\", p[1], p[2] + base}" a$i.m3u8 >> index.m3u8
        cat a$i.ts >> index.ts; off=$(stat -c %s index.ts)
    done
    echo "#EXT-X-ENDLIST" >> index.m3u8
    "$COMSKIP_PATH" --zpcut "$d/index.ts" >rebase.log 2>&1 || [ $? -le 1 ]' ||
    { docker exec "${NAME}" tail -20 /tmp/rebase/rebase.log >&2; fail "comskip-rebase run"; }
FRAMES="$(docker exec "${NAME}" sh -c 'head -1 /tmp/rebase/index.txt' | grep -o '[0-9]* FRAMES' | grep -o '[0-9]*')" ||
    fail "comskip-rebase wrote no index.txt"
docker exec "${NAME}" test -f /tmp/rebase/index.cut || fail "comskip-rebase wrote no index.cut"
docker exec "${NAME}" sh -c 'ls -a /tmp/rebase | grep -q comskip-rebase' && fail "comskip-rebase left its temp folder"
[ "${FRAMES}" -ge 550 ] || fail "comskip-rebase: Comskip saw ${FRAMES} frames, expected ~600 (20s at 30fps)"
echo "== comskip-rebase OK (Comskip saw ${FRAMES} frames across 2 attempts)"

echo "PASS: ${IMAGE}"
