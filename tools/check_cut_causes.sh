#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_root"
pattern='(^|[^.A-Za-z_]|Driver\.)cutOf\(|origin = \.\{ \.cut = |\.refuse\('
observed=$(rg -l "$pattern" runtime -g '*.zig' | LC_ALL=C sort | while IFS= read -r path; do
    awk -v path="$path" '
        match($0, /^[[:space:]]*(pub )?fn [A-Za-z_][A-Za-z0-9_]*\(/) {
            name = substr($0, RSTART, RLENGTH)
            sub(/^[[:space:]]*(pub )?fn /, "", name)
            sub(/\($/, "", name)
        }
        /fn (cutOf|refuse)\(/ { next }
        /(^|[^.A-Za-z_]|Driver\.)cutOf\(|origin = \.\{ \.cut = |\.refuse\(/ { print path ":" name }
    ' "$path"
done | LC_ALL=C sort -u)
expected='runtime/native/tasks/certified_publication.zig:decide
runtime/native/tasks/certified_publication.zig:decideRoot
runtime/native/tasks/certified_publication.zig:measured
runtime/native/tasks/certified_publication.zig:refusal'
[ "$observed" = "$expected" ] || {
    printf '%s\n' 'cut refusals must come only from the publication decision; found:' "$observed" >&2
    exit 1
}
