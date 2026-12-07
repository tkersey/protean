#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

if [[ $# != 2 ]]; then
    printf 'Usage: bash tools/check_added_lines.sh BASE HEAD\n' >&2
    exit 64
fi
base=$(git rev-parse --verify "$1^{commit}")
head=$(git rev-parse --verify "$2^{commit}")

git diff -U0 --no-color --no-ext-diff --no-renames "$base" "$head" -- '*.zig' | awk '
    function trim(text) {
        sub(/^[ \t]+/, "", text)
        sub(/[ \t]+$/, "", text)
        return text
    }
    function product(path) {
        return path ~ /^(runtime|src)\//
    }
    function raiser(path) {
        return path == "runtime/native/tasks/cut_refusals.zig" || path == "runtime/native/host.zig"
    }
    /^\+\+\+ / { path = substr($0, 7); next }
    /^--- / { next }
    /^@@ / {
        split($3, range, ",")
        line = substr(range[1], 2) + 0
        next
    }
    /^-/ { removed[trim(substr($0, 2))]++; next }
    /^\+/ {
        added++
        text[added] = substr($0, 2)
        where[added] = path ":" line
        file[added] = path
        line++
    }
    END {
        for (i = 1; i <= added; i++) {
            body = trim(text[i])
            rule = ""
            if (body ~ /^\/\// && body !~ /^\/\/ *(zig fmt:|tiger:)/) rule = "comment"
            else if (body ~ /meta\.eql/) rule = "std.meta.eql"
            else if (body ~ /error\.PublicationRefused/ && product(file[i]) && !raiser(file[i]))
                rule = "PublicationRefused raiser"
            if (rule == "") continue
            if (removed[body] > 0) { removed[body]--; continue }
            printf "%s: added %s: %s\n", where[i], rule, body
            found++
        }
        if (found) {
            printf "%d added lines break the added-lines rules.\n", found
            exit 1
        }
    }
'
