#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
unset GIT_LITERAL_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_GLOB_PATHSPECS GIT_ICASE_PATHSPECS
unset GIT_DIFF_OPTS

if [[ $# != 2 ]]; then
    printf 'Usage: bash tools/check_added_lines.sh BASE HEAD\n' >&2
    exit 64
fi
base=$(git rev-parse --verify "$1^{tree}")
head=$(git rev-parse --verify "$2^{commit}")

git diff --diff-algorithm=minimal --default-prefix --no-relative --inter-hunk-context=0 -U2147483647 \
    --text --no-textconv --no-color --no-ext-diff --no-renames "$base" "$head" -- ':(top)*.zig' | awk '
    function trim(text) {
        sub(/^[ \t]+/, "", text)
        sub(/[ \t]+$/, "", text)
        return text
    }
    function product(path) {
        return path ~ /^(runtime|src)\//
    }
    function comment(text,   i, c, quote) {
        if (!index(text, "//")) return 0
        for (i = 1; i <= length(text); i++) {
            c = substr(text, i, 1)
            if (quote != "") {
                if (c == "\\") i++
                else if (c == quote) quote = ""
            } else if (c == "\"" || c == "\047") quote = c
            else if (substr(text, i, 2) == "\\\\") return 0
            else if (substr(text, i, 2) == "//")
                return substr(text, i) !~ /^\/\/ *(zig fmt: (on|off)|tiger: event-loop)$/
        }
        return 0
    }
    function raiser(path) {
        return path == "runtime/native/tasks/turn_verdict.zig" || path == "runtime/native/host.zig"
    }
    function writer(body) {
        if (substr(body, 1, 2) == "\\\\") return 0
        gsub(/"([^"\\]|\\.)*"|\047([^\047\\]|\\.)*\047/, "_", body)
        return body ~ /[]A-Za-z0-9_)?*]\.cut[ \t]*=([^=>]|$)/ ||
            body ~ /blocker = \.publication_refused/ || body ~ /cut_cancel_refused = /
    }
    function extent(body, depth,   i, c, quote, continuing) {
        continuing = depth > 0
        for (i = 1; i <= length(body); i++) {
            c = substr(body, i, 1)
            if (quote != "") {
                if (c == "\\") i++
                else if (c == quote) quote = ""
            } else if (c == "\"" || c == "\047") quote = c
            else if (substr(body, i, 2) == "\\\\" || substr(body, i, 2) == "//") break
            else if (c == "(" && (depth || (i > 8 && substr(body, i - 8, 8) == "meta.eql")))
                depth++
            else if (c == ")" && depth && --depth == 0 && continuing) return i
        }
        return -depth
    }
    function finish(kind, row, body,   key) {
        key = "C" SUBSEP path SUBSEP body
        if (kind == "+") call[row] = key
        else if (row) before[row] = key
        else removed[key]++
    }
    function flush(   kind, k) {
        for (kind in open) {
            for (k = 1; k <= open[kind]; k++) finish(kind, owner[kind,k], calls[kind,k])
            open[kind] = 0
        }
    }
    function extend(kind, body, row,   k, kept, end) {
        kept = 0
        for (k = 1; k <= open[kind]; k++) {
            end = extent(body, opened[kind,k])
            if (end > 0)
                finish(kind, owner[kind,k], calls[kind,k] " " substr(body, 1, end))
            else {
                kept++
                calls[kind,kept] = calls[kind,k] " " body
                opened[kind,kept] = -end
                owner[kind,kept] = owner[kind,k]
            }
        }
        open[kind] = kept
        if (!index(body, "meta.eql(")) return
        end = extent(body, 0)
        if (end == 0) finish(kind, row, body)
        else {
            k = ++open[kind]
            calls[kind,k] = body
            opened[kind,k] = -end
            owner[kind,k] = row
        }
    }
    /^diff --git / { flush(); header = 1; next }
    header && /^\+\+\+ / {
        path = substr($0, 5)
        sub(/\t$/, "", path)
        if (path ~ /^"b\//) path = substr(path, 2, length(path) - 2)
        path = substr(path, 3)
        next
    }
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
    /^\+/ || /^ / || /^$/ {
        current = line++
        shared = substr($0, 1, 1) != "+"
        if (shared && !open["-"] && !open["+"] && !index($0, "meta.eql(")) next
        body = trim(substr($0, 2))
        row = 0
        if (!shared || index(body, "meta.eql(")) {
            row = ++added
            text[row] = body
            where[row] = path ":" current
            file[row] = path
        }
        if (shared) extend("-", body, row)
        extend("+", body, row)
    }
    END {
        flush()
        for (i in before) if (before[i] != call[i]) removed[before[i]]++
        for (i = 1; i <= added; i++) {
            if (i in before && before[i] == call[i]) continue
            body = text[i]
            rule = ""
            key = "L" SUBSEP file[i] SUBSEP body
            if (!(i in before) && comment(body)) rule = "comment"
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
