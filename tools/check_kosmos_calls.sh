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
    /host\(\)\.[a-z]|(^|[^A-Za-z_])host\.[a-z][A-Za-z]*\(|\.host\.[a-z][A-Za-z]*\(|Certification\.[a-z][A-Za-z]*\(|kosmos\.(Diagnostics|Host|Checks)\.[a-z][A-Za-z]*\(|(^|[^A-Za-z_.])(formOf|retireResident|projectResident|prepareOn)\(/ {
        print container "." name
    }
' "$source" | LC_ALL=C sort -u)
called=$(grep -o 'call([a-z][A-Za-z]*Call,' "$source" | sed 's/^call(/Driver./; s/,$//' | LC_ALL=C sort -u)
raw=$(printf '%s\n' "$observed" | grep -vxF "$called" || true)
# Kosmos calls outside `call`, each with the reason it cannot fail transiently while an attempt is armed:
# adoptCall: runs inside moveCall, or from adoptSlot, which defers its failure to the next call's refusal.
# arm, pairOf: run before Certification.arm sets `armed`; the attempt is none there.
# drop, readExecutingPair: build the refusal outcome; a transient pair read retains the drop.
# take: settle's read of an armed record on that path; when it runs out of memory, settle drops the capture and the refusal turns transient.
# certified: runs after publishCall returned, once handed() left the attempt handed or none.
# realization, description, outerRevision, rewritten: allocation-free resident reads under a lease.
# startPrepared: construction; a driver has no attempt before it exists.
# tearDown: runs inside end, after mark set the attempt to none.
# injected: the refusal seam inside the call functions.
# observeStatistics, retiring, runtimeBinding, statistics: reached only from Witness, the test observation surface.
# Root.realize: artifactIdentity reads a runtime artifact, not the resident, and allocates nothing.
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
