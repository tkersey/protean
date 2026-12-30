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

checker=$(dirname -- "${BASH_SOURCE[0]}")/native/check_refusal.zig

git diff --diff-algorithm=minimal --default-prefix --no-relative --inter-hunk-context=0 -U2147483647 \
    --text --no-textconv --no-color --no-ext-diff --no-renames "$base" "$head" -- ':(top)*.zig' |
    zig run "$checker" -- --lex | awk '
    function trim(text) {
        sub(/^[ \t]+/, "", text)
        sub(/[ \t]+$/, "", text)
        return text
    }
    function product(path) {
        return path ~ /^(runtime|src)\//
    }
    function append(kind, row) {
        if (code[row] ~ /^[ \t]*$/) return
        previous[kind,row] = last[kind]
        following[kind,last[kind]] = row
        last[kind] = row
    }
    function candidate(rhs, target, result) {
        if (target == "" && rhs !~ /publication_refused|\\/) return 0
        gsub(/\t/, " ", target)
        gsub(/\t/, " ", rhs)
        result["target"] = target
        result["value"] = substr(rhs, 2)
        return 1
    }
    function groupedTarget(kind, i, end,   j, c, depth, suffix, target, left) {
        for (; i; i = previous[kind,i]) {
            for (j = end - 1; j; j--) {
                c = substr(code[i], j, 1)
                if (c == ")") depth++
                if (c != "(" || --depth) continue
                left = trim(substr(code[i], 1, j - 1))
                if (left == "") left = trim(code[previous[kind,i]])
                if (target != "") return left ~ /(^|[^A-Za-z0-9_])(if|while|for)$|:$/ ? target : ""
                target = substr(text[i], j, end - j) suffix
                if (left ~ /\)$/) continue
                if (left ~ /(^|[^A-Za-z0-9_])(else|defer|errdefer|comptime|nosuspend)$/) return target
                return left ~ /[]A-Za-z0-9_?*:]$/ ? "" : target
            }
            if (target == "") suffix = "\r" substr(text[i], 1, end - 1) suffix
            end = length(code[previous[kind,i]]) + 1
        }
        return ""
    }
    function extent(kind, row, start, mode, result,
                    i, j, c, depth, key, rhs, capture, prior, target, grouped) {
        for (i = row; i; i = following[kind,i]) {
            if (start > length(code[i])) {
                start -= length(code[i]) + 1
            } else {
                for (j = start; j <= length(code[i]); j++) {
                    c = substr(code[i], j, 1)
                    if (mode == "equals") {
                        if (c ~ /[ \t]/) continue
                        if (c == ")") {
                            grouped = 1
                            continue
                        }
                        if (c != "=" || substr(code[i], j + 1, 1) ~ /[=>]/) return ""
                        if (grouped) {
                            target = groupedTarget(kind, i, j)
                            if (target == "") return ""
                            key = target SUBSEP key
                        }
                        mode = "value"
                        start = j
                    }
                    if (c ~ /[({[]/) depth++
                    else if (c ~ /[])}]/) depth--
                    if (mode == "field" && !depth) {
                        target = "@field" rhs substr(text[i], start, j - start + 1)
                        rhs = ""
                        mode = "equals"
                        continue
                    }
                    if (mode == "value" && !depth && c == "|") capture = prior == ")"
                    if (c !~ /[ \t]/) prior = c
                    if (depth < 0 || (!depth && (mode == "call" || c == ";" || (!capture && c == ",")))) {
                        if (mode == "value" && !candidate(rhs substr(text[i], start, j - start), target, result))
                            return ""
                        return key (i == row ? text[i] : substr(text[i], 1, j))
                    }
                }
                if (mode == "value" || mode == "field") rhs = rhs substr(text[i], start) "\r"
                start = 1
            }
            key = key text[i] " "
        }
        if (mode == "field" || mode == "equals") return ""
        return mode == "value" && !candidate(rhs, target, result) ? "" : key
    }
    function record(kind, row, rule, key, expression, target) {
        key = rule SUBSEP key
        if (kind == "-") {
            removed[key]++
            if (side[row] != "-") before[row,key]++
        } else if (before[row,key] > 0) {
            before[row,key]--
            removed[key]--
        } else {
            added[row,++count[row]] = key
            check[row,count[row]] = target "\t" expression
        }
    }
    function calls(kind, row, body,   offset, start, key) {
        while (match(body, /(^|[^A-Za-z0-9_])meta[ \t]*\.[ \t]*eql([ \t]*\(|[^A-Za-z0-9_]|$)/) &&
               offset + RSTART <= length(code[row])) {
            start = RSTART + RLENGTH - 1
            key = substr(body, start, 1) == "(" ? extent(kind, row, offset + start, "call") : text[row]
            record(kind, row, "std.meta.eql", key)
            offset += start
            body = substr(body, start + 1)
        }
    }
    function writers(kind, row, body,   rest, at, left, receiver, i, start, op, blocker, key, result) {
        rest = body
        while (match(rest, /@field[ \t]*\(|(cut|cut_cancel_refused|blocker)[ \t]*(\)|=([^=>]|$))/)) {
            at = length(body) - length(rest) + RSTART
            if (at > length(code[row])) break
            start = at + match(substr(body, at), /[()=]/) - 1
            op = substr(body, start, 1)
            rest = substr(body, start + 1)
            left = substr(body, 1, at - 1)
            if (op != "(" && left ~ /[A-Za-z0-9_]$/) continue
            if (op != "=") {
                key = extent(kind, row, start, op == "(" ? "field" : "equals", result)
                if (key != "")
                    record(kind, row, "refusal writer", key, result["value"], result["target"])
                continue
            }
            receiver = ""
            i = row
            while (left ~ /^[ \t]*\.?[ \t]*$/ && (i = previous[kind,i])) {
                left = code[i] " " left
                receiver = text[i] " " receiver
            }
            if (left !~ /[]A-Za-z0-9_)?*][ \t]*\.[ \t]*$/) {
                if (substr(body, at) ~ /^cut[ \t]*=/) continue
                receiver = ""
            }
            blocker = substr(body, at, 7) == "blocker"
            key = extent(kind, row, start, blocker ? "value" : "writer", result)
            if (key != "")
                record(kind, row, "refusal writer", receiver key, blocker ? result["value"] : "")
        }
    }
    function classify(kind, row,   body, i, n) {
        if (comment[row] != "") record(kind, row, comment[row], original[row])
        body = code[row]
        if (body !~ /meta|error|cut|blocker|@field/) return
        i = row
        for (n = 1; n < 4 && (i = following[kind,i]); n++) body = body " " code[i]
        calls(kind, row, body)
        if (!product(path)) return
        if (path != "runtime/native/tasks/turn_verdict.zig" && path != "runtime/native/host.zig" &&
            match(body, /(^|[^A-Za-z0-9_])error[ \t]*\.[ \t]*PublicationRefused([^A-Za-z0-9_]|$)/) &&
            RSTART <= length(code[row]))
            record(kind, row, "PublicationRefused raiser", text[row])
        if (path !~ /(turn_verdict|validation)\.zig$/) writers(kind, row, body)
    }
    function flush(   i, k, key, rule) {
        for (i = 1; i <= rows; i++) {
            if (side[i] != "+") classify("-", i)
            if (side[i] != "-") classify("+", i)
        }
        for (i = 1; i <= rows; i++) {
            if (!(i in count)) continue
            serial++
            for (k = 1; k <= count[i]; k++) {
                key = added[i,k]
                if (removed[key] > 0) {
                    removed[key]--
                    continue
                }
                rule = substr(key, 1, index(key, SUBSEP) - 1)
                if (rule == "comment") {
                    printf "review\t%s:%d: review comment: %s\n", path, number[i], original[i]
                    continue
                }
                printf "%d\t%s\t%s:%d: added %s: %s\n",
                    serial, check[i,k], path, number[i], rule, original[i]
            }
        }
        delete check
        rows = 0
        delete original
        delete text
        delete code
        delete comment
        delete side
        delete number
        delete previous
        delete following
        delete last
        delete removed
        delete before
        delete count
        delete added
    }
    /^=/ { scan = substr($0, 2); scanned_row = NR + 1; next }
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
    /^[-+ ]/ || /^$/ {
        row = ++rows
        side[row] = substr($0, 1, 1)
        sub(/\r$/, "", $0)
        original[row] = text[row] = trim(substr($0, 2))
        code[row] = scanned_row == NR ? scan : text[row]
        at = index(code[row], "//")
        if (at) {
            body = substr(code[row], at + 2)
            if (body !~ /^ *(zig fmt: (on|off)|tiger: event-loop -- [^[:space:]].*)$/) {
                directive = body ~ /^[ \t]*(zig fmt:|tiger: event-loop)/
                comment[row] = directive ? "malformed directive" : "comment"
            }
            text[row] = trim(substr(original[row], 1, at - 1))
            code[row] = substr(code[row], 1, length(text[row]))
        }
        if (side[row] != "+") append("-", row)
        if (side[row] != "-") {
            number[row] = line++
            append("+", row)
        }
    }
    END { flush() }
' | zig run "$checker"
