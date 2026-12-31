#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_root"
source=runtime/native/driver.zig
observed=$(awk '
    /^test "/ { exit }
    /^};/ { container = "" }
    /^(pub )?const [A-Z][A-Za-z0-9_]* = (opaque|struct)/ {
        container = $0
        sub(/^(pub )?const /, "", container)
        sub(/ =.*/, "", container)
    }
    /^(pub )?fn / { container = "" }
    match($0, /^ *(pub )?fn [A-Za-z_][A-Za-z0-9_]*\(/) {
        name = substr($0, RSTART, RLENGTH)
        sub(/^ *(pub )?fn /, "", name)
        sub(/\($/, "", name)
        next
    }
    container != "Driver" && container != "Root" { next }
    /kosmos\.recordingHost\(.*\)\.[a-z]|host\(\)\.[a-z]|(^|[^A-Za-z_])host\.[a-z][A-Za-z]*\(|\.host\.[a-z][A-Za-z]*\(|Certification\.[a-z][A-Za-z]*\(|kosmos\.(Diagnostics|Host|Checks)\.[a-z][A-Za-z]*\(|(^|[^A-Za-z_.])(formOf|retireResident|projectResident|prepareOn)\(/ {
        print container "." name
    }
' "$source" | LC_ALL=C sort -u)
called=$(grep -o 'call([a-z][A-Za-z]*Call,' "$source" | sed 's/^call(/Driver./; s/,$//' | LC_ALL=C sort -u)
raw=$(printf '%s\n' "$observed" | grep -vxF "$called" || true)
expected='Driver.adoptCall
Driver.arm
Driver.certified
Driver.description
Driver.drop
Driver.injected
Driver.observeStatistics
Driver.outerRevision
Driver.pairOf
Driver.readExecutingPair
Driver.realization
Driver.restoreCapsule
Driver.retiring
Driver.rewritten
Driver.runtimeBinding
Driver.startPrepared
Driver.statistics
Driver.take
Driver.tearDown
Root.realize'
[ "$raw" = "$expected" ] || {
    printf '%s\n' 'Kosmos calls in driver.zig must run through call or be listed with a reason; found:' "$raw" >&2
    exit 1
}
