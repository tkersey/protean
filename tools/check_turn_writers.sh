#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_root"
observed=$(rg -l 'putTurnRecord\(' runtime -g '*.zig' | LC_ALL=C sort | while IFS= read -r path; do
    awk -v path="$path" '
        match($0, /^[[:space:]]*(pub )?fn [A-Za-z_][A-Za-z0-9_]*\(/) {
            name = substr($0, RSTART, RLENGTH)
            sub(/^[[:space:]]*(pub )?fn /, "", name)
            sub(/\($/, "", name)
        }
        /putTurnRecord\(/ { print path ":" name }
    ' "$path"
done)
expected='runtime/native/store.zig:putTurnRecord
runtime/native/tasks/controller_state.zig:putResidual
runtime/native/tasks/controller_state.zig:putRootOperation
runtime/native/tasks/workspace_publication.zig:putWorkspaceWork'
observed=$(printf '%s\n' "$observed" | LC_ALL=C sort)
[ "$observed" = "$expected" ] || {
    printf '%s\n' 'turn rows must be written only by their writers; found:' "$observed" >&2
    exit 1
}
