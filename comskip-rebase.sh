#!/bin/bash
# comskip-rebase: run Comskip on a continuous timeline when a recording was
# restarted.
#
# UHF Server 2.2.x restarts ffmpeg when a stream stalls, and every new
# attempt's timestamps start again at ~1.4s. (2.3.0 offsets each attempt so they
# stay continuous; there this script is harmless but no longer essential.) Comskip treats each backwards jump
# as a rewind and only really analyses the last attempt, so index.cut comes out
# with breaks out of order and To < From. This affects both single-file
# recordings (index.ts) and segmented ones (index.m3u8).
#
# UHF Server runs `comskip --zpcut <recording>` (COMSKIP_PATH points here).
# When the recording's playlist has more than one ffmpeg attempt
# (#EXT-X-DISCONTINUITY runs), this script:
#   1. builds an ffconcat list with one entry per run (byte ranges of index.ts
#      via the subfile protocol, or the segment files) with the run's EXTINF
#      total as its duration,
#   2. drops the bogus reconnect segments (EXTINF > COMSKIP_REBASE_MAX_SEGMENT)
#      and adds their time to the previous run, so the rebased timeline matches
#      the playlist timeline the apps play,
#   3. remuxes that (stream copy, a few seconds) to a temporary <stem>.ts
#      inside the recording folder, and
#   4. runs the real Comskip on it with --output=<recording folder>, so
#      <stem>.cut lands exactly where UHF Server reads it.
# Anything else, or any failure along the way, runs Comskip on the original
# file as before.
#
# Limitation: a reconnect segment before the first real one can't be kept on
# the timeline (Comskip measures from the first frame), so that recording's
# cut times come out early by its length. This is logged when it happens.
#
# Environment:
#   COMSKIP_REBASE=false            pass everything straight to Comskip
#   COMSKIP_REAL=comskip            the Comskip to run (PATH lookup by default)
#   COMSKIP_REBASE_FFMPEG=ffmpeg    the ffmpeg used for the remux
#   COMSKIP_REBASE_MAX_SEGMENT=30   longest believable segment, in seconds

set -u

REAL_COMSKIP="${COMSKIP_REAL:-comskip}"
FFMPEG="${COMSKIP_REBASE_FFMPEG:-ffmpeg}"
MAX_SEGMENT="${COMSKIP_REBASE_MAX_SEGMENT:-30}"

# Comskip's own output goes back to UHF Server, which only logs it on failure.
# Also copy our notes to the container log (PID 1's stdout) when possible.
log() {
    printf 'comskip-rebase: %s\n' "$*" >&2
    { printf 'comskip-rebase: %s\n' "$*" >/proc/1/fd/1; } 2>/dev/null || true
}

passthrough() { exec "${REAL_COMSKIP}" "$@"; }

case "${COMSKIP_REBASE:-true}" in
    false|0|no|off) passthrough "$@" ;;
esac

[ "$#" -ge 1 ] || passthrough "$@"
input="${!#}"
[ -f "${input}" ] || passthrough "$@"
for arg in "$@"; do
    case "${arg}" in
        # Someone else chose where the output goes; don't second-guess it.
        --output=*|--output-filename=*) passthrough "$@" ;;
    esac
done

dir="$(cd "$(dirname -- "${input}")" && pwd -P)" || passthrough "$@"
base="$(basename -- "${input}")"
stem="${base%.*}"
case "${base}" in
    *.m3u8) playlist="${dir}/${base}" ;;
    *)      playlist="${dir}/${stem}.m3u8" ;;
esac
[ -f "${playlist}" ] || passthrough "$@"

# Playlist -> one line per concat entry:  E <start> <end> <duration> <uri>
# (start/end are byte offsets, -1 for a whole file), then a summary line:
#   R <runs> <dropped segments> <dropped seconds> <total seconds>
# A run is a stretch between discontinuities, i.e. one ffmpeg attempt.
plan="$(awk -v max="${MAX_SEGMENT}" '
    function flush() { if (n) printf "E\t%.0f\t%.0f\t%.6f\t%s\n", S, E, D, U; n = 0 }
    BEGIN { newrun = 1; runs = 0; drops = 0; dropsec = 0; total = 0; havedur = 0 }
    { sub(/\r$/, "") }
    /^#EXT-X-DISCONTINUITY/ { newrun = 1; next }
    /^#EXTINF:/ { d = substr($0, 9); sub(/,.*/, "", d); dur = d + 0; havedur = 1; next }
    /^#EXT-X-BYTERANGE:/ {
        v = substr($0, 18); np = split(v, p, "@")
        len = p[1] + 0; off = (np > 1) ? p[2] + 0 : -1; br = 1; next
    }
    /^#/ || /^[ \t]*$/ { next }
    {
        uri = $0
        if (!havedur) { bad = 1; exit }
        if (br) {
            if (off < 0) off = (uri in last) ? last[uri] : 0
            s = off; e = off + len; last[uri] = e
        } else { s = -1; e = -1 }
        havedur = 0; br = 0
        total += dur
        if (dur > max) {
            # Reconnect garbage: keep its time on the timeline, drop its bytes.
            drops++; dropsec += dur
            if (n) D += dur; else lead += dur
            newrun = 1
            next
        }
        if (newrun) { runs++ }
        if (n && !newrun && s >= 0 && uri == U && s == E) { E = e; D += dur }
        else { flush(); n = 1; S = s; E = e; D = dur; U = uri }
        newrun = 0
    }
    END {
        if (bad) exit 2
        flush()
        printf "R\t%d\t%d\t%.3f\t%.3f\t%.3f\n", runs, drops, dropsec, total, lead
    }
' "${playlist}")" || { log "could not parse ${playlist}; running Comskip on the original"; passthrough "$@"; }

summary="$(printf '%s\n' "${plan}" | awk -F'\t' '$1 == "R"')"
IFS=$'\t' read -r _ runs drops dropsec total lead <<<"${summary}"
# One ffmpeg attempt and nothing to drop: the timeline is already continuous.
if [ -z "${runs:-}" ] || { [ "${runs}" -le 1 ] && [ "${drops}" -eq 0 ]; }; then
    passthrough "$@"
fi
if [ "${runs}" -lt 1 ]; then
    log "${playlist} has no usable segments; running Comskip on the original"
    passthrough "$@"
fi

# Leftovers from a run that was SIGKILLed. UHF Server runs one Comskip per
# recording at a time, so nothing else can be using them.
rm -rf -- "${dir}"/.comskip-rebase.* 2>/dev/null

# The remux is about as big as the recording; make sure it fits.
need_kb="$(du -sk -- "${dir}" 2>/dev/null | awk '{print $1}')"
free_kb="$(df -Pk -- "${dir}" 2>/dev/null | awk 'NR == 2 {print $4}')"
if [ -n "${need_kb}" ] && [ -n "${free_kb}" ] && [ "${free_kb}" -lt $((need_kb + 1048576)) ]; then
    log "not enough free space to rebase ${dir} (need ~${need_kb} KiB, have ${free_kb} KiB); running Comskip on the original"
    passthrough "$@"
fi

tmp="$(mktemp -d "${dir}/.comskip-rebase.XXXXXX")" || passthrough "$@"
child=""
cleanup() { rm -rf -- "${tmp}"; }
on_signal() {
    local sig="$1"
    [ -n "${child}" ] && kill -"${sig}" "${child}" 2>/dev/null && wait "${child}" 2>/dev/null
    cleanup
    trap - "${sig}"
    kill -"${sig}" "$$"
}
trap 'on_signal TERM' TERM
trap 'on_signal INT' INT
trap 'on_signal HUP' HUP

# Run a command as a child so a SIGTERM from UHF Server (stop_comskip) can be
# forwarded to it; returns the command's exit status.
run() { "$@" & child=$!; wait "${child}"; local rc=$?; child=""; return "${rc}"; }

quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# Abandon the rebase: clean up and run Comskip on the original as before.
give_up() {
    log "$1; running Comskip on the original"
    shift
    exec 3>&-
    cleanup
    trap - TERM INT HUP
    passthrough "$@"
}

# ffmpeg happily remuxes a byte range that runs past the end of the file, so
# check the playlist against the disk ourselves.
list="${tmp}/list.ffconcat"
exec 3>"${list}"
echo "ffconcat version 1.0" >&3
while IFS=$'\t' read -r kind start end dur uri; do
    [ "${kind}" = "E" ] || continue
    case "${uri}" in /*) path="${uri}" ;; *) path="${dir}/${uri}" ;; esac
    [ -f "${path}" ] || give_up "${playlist} lists a missing file (${uri})" "$@"
    if [ "${start}" -ge 0 ]; then
        size="$(stat -c %s -- "${path}")"
        [ "${size}" -ge "${end}" ] ||
            give_up "${playlist} reaches byte ${end} of ${uri}, which has ${size}" "$@"
        echo "file $(quote "subfile,,start,${start},end,${end},,:${path}")" >&3
    else
        echo "file $(quote "${path}")" >&3
    fi
    echo "duration ${dur}" >&3
done <<<"${plan}"
exec 3>&-

rebased="${tmp}/${stem}.ts"
case "${lead}" in
    0|0.0*) ;;
    *) log "${dir}: the recording starts with ${lead}s of reconnect garbage; cut times will be that much early" ;;
esac
log "${dir}: ${runs} ffmpeg attempts, ${drops} reconnect segment(s) (${dropsec}s) dropped; rebasing ${total}s before Comskip"
started=$SECONDS
if ! run "${FFMPEG}" -hide_banner -nostdin -loglevel error \
        -f concat -safe 0 -protocol_whitelist file,subfile -i "${list}" \
        -map 0 -dn -ignore_unknown -c copy -f mpegts -y "${rebased}" ||
   [ ! -s "${rebased}" ]; then
    give_up "rebase failed for ${dir}" "$@"
fi
log "rebased in $((SECONDS - started))s; running Comskip"

# Same arguments, but on the rebased file, with output in the recording folder
# under the original name (the rebased file has the same stem).
args=("${@:1:$#-1}" "--output=${dir}" "${rebased}")
run "${REAL_COMSKIP}" "${args[@]}"
rc=$?
cleanup
exit "${rc}"
