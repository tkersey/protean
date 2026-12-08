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
        return path == "runtime/native/tasks/turn_verdict.zig" || path == "runtime/native/host.zig"
    }
    function writer(body) {
        return body ~ /^[A-Za-z_][A-Za-z0-9_.]*\.cut = / ||
            body ~ /blocker = \.publication_refused/ || body ~ /cut_cancel_refused = /
    }
    function depth(text, from,   count, i, c) {
        count = 0
        for (i = from; i <= length(text); i++) {
            c = substr(text, i, 1)
            if (c == "(") count++
            else if (c == ")") count--
        }
        return count
    }
    function finish(k) {
        if (sign == "-") removed["C" SUBSEP path SUBSEP calls[k]]++
        else call[owner[k]] = "C" SUBSEP path SUBSEP calls[k]
    }
    function flush(   k) {
        for (k = 1; k <= open; k++) finish(k)
        open = 0
        sign = ""
    }
    function extend(kind, body, index_,   k, kept, at) {
        if (kind != sign) flush()
        sign = kind
        kept = 0
        for (k = 1; k <= open; k++) {
            calls[k] = calls[k] " " body
            opened[k] += depth(body, 1)
            if (opened[k] <= 0) finish(k)
            else {
                kept++
                calls[kept] = calls[k]
                opened[kept] = opened[k]
                owner[kept] = owner[k]
            }
        }
        open = kept
        at = index(body, "meta.eql(")
        if (at == 0) return
        open++
        calls[open] = body
        opened[open] = depth(body, at + 8)
        owner[open] = index_
        if (opened[open] <= 0) {
            finish(open)
            open--
        }
    }
    /^diff --git / { flush(); header = 1; next }
    header && /^\+\+\+ / { path = substr($0, 7); next }
    header && /^--- / { next }
    /^@@ / {
        flush()
        header = 0
        split($3, range, ",")
        line = substr(range[1], 2) + 0
        next
    }
    /^-/ {
        body = trim(substr($0, 2))
        removed["L" SUBSEP path SUBSEP body]++
        extend("-", body, 0)
        next
    }
    /^\+/ {
        added++
        text[added] = substr($0, 2)
        where[added] = path ":" line
        file[added] = path
        line++
        extend("+", trim(text[added]), added)
    }
    END {
        flush()
        for (i = 1; i <= added; i++) {
            body = trim(text[i])
            rule = ""
            key = "L" SUBSEP file[i] SUBSEP body
            if (body ~ /^\/\// && body !~ /^\/\/ *(zig fmt:|tiger:)/) rule = "comment"
            else if (body ~ /meta\.eql/) {
                rule = "std.meta.eql"
                key = call[i]
            } else if (body ~ /error\.PublicationRefused/ && product(file[i]) && !raiser(file[i]))
                rule = "PublicationRefused raiser"
            else if (writer(body) && product(file[i]) && file[i] !~ /(turn_verdict|validation)\.zig$/)
                rule = "refusal writer"
            if (rule == "") continue
            if (removed[key] > 0) { removed[key]--; continue }
            printf "%s: added %s: %s\n", where[i], rule, body
            found++
        }
        if (found) {
            printf "%d added lines break the added-lines rules.\n", found
            exit 1
        }
    }
'
