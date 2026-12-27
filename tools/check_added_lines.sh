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
    function lex(body, row,   source, token) {
        while (match(body, /"([^"\\]|\\.)*"|\047([^\047\\]|\\.)*\047|\/\/|\\\\/)) {
            source = source substr(body, 1, RSTART - 1)
            token = substr(body, RSTART, RLENGTH)
            body = substr(body, RSTART + RLENGTH)
            if (token == "//") {
                comment[row] = body !~ /^ *(zig fmt: (on|off)|tiger: event-loop)$/
                return source
            }
            if (token == "\\\\") return source "_"
            gsub(/./, "_", token)
            source = source token
        }
        return source body
    }
    function append(kind, row) {
        if (code[row] ~ /^[ \t]*$/) return
        previous[kind,row] = last[kind]
        following[kind,last[kind]] = row
        last[kind] = row
    }
    function refusalValue(rhs,   token, n, i, t, depth, result, arm, label, targets, value,
                          pending, alternative) {
        if (!index(rhs, "publication_refused")) return 0
        rhs = substr(rhs, 2)
        gsub(/@as[ \t]*\([ \t]*[?A-Za-z0-9_. \t]+,/, "(", rhs)
        gsub(/\|[ \t]*[*]?[A-Za-z0-9_]+[ \t]*\|/, " ", rhs)
        gsub(/=>|[^A-Za-z0-9_@ \t]/, " & ", rhs)
        n = split(trim(rhs), token, /[ \t]+/)
        depth = 0
        value = result[depth] = 1
        for (i = 1; i <= n; i++) {
            t = token[i]
            if (t == "if") {
                alternative[depth, ++pending[depth]] = result[depth] = value
                value = 0
            } else if (t == "else" && pending[depth]) {
                value = result[depth] = alternative[depth, pending[depth]--]
            } else if (t == "break" && token[i + 1] == ":") {
                i += 2
                value = result[depth] = (token[i] in targets)
            } else if (value && token[i + 1] == ":" && token[i + 2] == "{") {
                targets[t] = 1
                label[depth + 1] = t
                i++
                value = 0
            } else if (t ~ /[({[]/) {
                depth++
                pending[depth] = 0
                arm[depth] = value && t == "{"
                value = result[depth] = value && t == "("
            } else if (t ~ /[])}]/) {
                if (depth in label) {
                    delete targets[label[depth]]
                    delete label[depth]
                }
                depth--
                value = t == ")" && result[depth]
            } else if (t == "=>" || t == "," || t == ";") {
                pending[depth] = 0
                value = result[depth] = t == "=>" && arm[depth]
            } else if (t ~ /^(else|orelse|catch)$/) {
                value = result[depth]
            } else if (value && t == "." && token[i + 1] == "publication_refused") {
                return 1
            } else value = value && (t == "." || token[i + 1] == ".")
        }
        return 0
    }
    function extent(kind, row, start, call, blocker,   i, j, c, depth, key, rhs) {
        for (i = row; i; i = following[kind,i]) {
            if (start > length(code[i])) {
                start -= length(code[i]) + 1
            } else {
                for (j = start; j <= length(code[i]); j++) {
                    c = substr(code[i], j, 1)
                    if (c ~ /[({[]/) depth++
                    else if (c ~ /[])}]/) depth--
                    if (!depth && (call || c ~ /[,;]/)) {
                        if (blocker && !refusalValue(rhs substr(code[i], start, j - start + 1)))
                            return ""
                        return key (i == row ? text[i] : substr(text[i], 1, j))
                    }
                }
                if (blocker) rhs = rhs substr(code[i], start) " "
                start = 1
            }
            key = key text[i] " "
        }
        return blocker && !refusalValue(rhs) ? "" : key
    }
    function record(kind, row, rule, key) {
        key = rule SUBSEP key
        if (kind == "-") {
            removed[key]++
            if (side[row] != "-") before[row,key]++
        } else if (before[row,key] > 0) {
            before[row,key]--
            removed[key]--
        } else added[row,++count[row]] = key
    }
    function calls(kind, row, body,   offset, start, key) {
        while (match(body, /(^|[^A-Za-z0-9_])meta[ \t]*\.[ \t]*eql([ \t]*\(|[^A-Za-z0-9_]|$)/) &&
               offset + RSTART <= length(code[row])) {
            start = RSTART + RLENGTH - 1
            key = substr(body, start, 1) == "(" ? extent(kind, row, offset + start, 1) : text[row]
            record(kind, row, "std.meta.eql", key)
            offset += start
            body = substr(body, start + 1)
        }
    }
    function writers(kind, row, body,   rest, at, left, receiver, i, start, blocker, key) {
        rest = body
        while (match(rest, /(cut|cut_cancel_refused|blocker)[ \t]*=([^=>]|$)/)) {
            at = length(body) - length(rest) + RSTART
            if (at > length(code[row])) break
            start = at + index(substr(body, at), "=") - 1
            rest = substr(body, start + 1)
            left = substr(body, 1, at - 1)
            blocker = substr(body, at, 7) == "blocker"
            if (left ~ /[A-Za-z0-9_]$/) continue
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
            key = extent(kind, row, start, 0, blocker)
            if (key != "") record(kind, row, "refusal writer", receiver key)
        }
    }
    function classify(kind, row,   body, i, n) {
        if (comment[row]) record(kind, row, "comment", text[row])
        body = code[row]
        if (body !~ /meta|error|cut|blocker/) return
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
            rule = ""
            for (k = 1; k <= count[i]; k++) {
                key = added[i,k]
                if (removed[key] > 0) removed[key]--
                else if (rule == "") rule = substr(key, 1, index(key, SUBSEP) - 1)
            }
            if (rule == "") continue
            printf "%s:%d: added %s: %s\n", path, number[i], rule, text[i]
            found++
        }
        rows = 0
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
        text[row] = trim(substr($0, 2))
        code[row] = lex(text[row], row)
        if (side[row] != "+") append("-", row)
        if (side[row] != "-") {
            number[row] = line++
            append("+", row)
        }
    }
    END {
        flush()
        if (found) {
            printf "%d added lines break the added-lines rules.\n", found
            exit 1
        }
    }
'
