#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

check=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/check_added_lines.sh
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cd -- "$scratch"
git init --quiet --initial-branch=main
git config user.email check@example.invalid
git config user.name check
mkdir -p runtime/native/tasks test
printf '// kept when moved\nconst a = 1;\nconst a2 = 1;\n' > runtime/native/old.zig
git add -A
git commit --quiet -m base
printf 'const a = 1;\nconst a2 = 1;\n// kept when moved\n' > runtime/native/old.zig
cat > runtime/native/new.zig <<'ZIG'
// zig fmt: off
const b = 2;
// explains b
fn f(x: u8) void {
    while (true) { // tiger: event-loop -- stop on the matching input
        if (std.meta.eql(x, 1)) return error.PublicationRefused;
    }
}
ZIG
printf 'fn g() !void {\n    return error.PublicationRefused;\n}\n' > runtime/native/tasks/turn_verdict.zig
printf 'test { try expectError(error.PublicationRefused, g()); }\n' > test/t.zig
git add -A
git commit --quiet -m head

status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/new.zig:3: review comment: // explains b
runtime/native/new.zig:6: added std.meta.eql: if (std.meta.eql(x, 1)) return error.PublicationRefused;
1 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh missed or misreported a break (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi

status=0
(cd test && bash "$check" HEAD~1 HEAD) > report 2>&1 || status=$?
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh missed a sibling from a subdirectory (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi

sed -i.bak 's/if (std.meta.eql(x, 1)) //' runtime/native/new.zig
sed -i.bak '/explains b/d' runtime/native/new.zig
rm runtime/native/new.zig.bak
git commit --quiet -am raiser
git config diff.noprefix true
status=0
bash "$check" HEAD~2 HEAD > report 2>&1 || status=$?
expected='runtime/native/new.zig:5: added PublicationRefused raiser: return error.PublicationRefused;
1 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh missed a stray PublicationRefused raiser (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi

sed -i.bak '/PublicationRefused/d' runtime/native/new.zig
rm runtime/native/new.zig.bak
git commit --quiet -am clean
bash "$check" HEAD~3 HEAD

call='const h = std.meta.eql(\n'
printf "$call    x, y);\n" > runtime/native/gone.zig
printf "$call    x, y);\nconst m = std.meta.eql(1, 1);\nconst c1 = 1;\nconst c2 = 2;\n" > runtime/native/calls.zig
git add -A
git commit --quiet -m calls
git rm --quiet runtime/native/gone.zig
printf "const c1 = 1;\nconst c2 = 2;\nconst m = std.meta.eql(1, 1);\n$call    y, x);\n" > runtime/native/calls.zig
printf "$call    x, y);\n" > runtime/native/other.zig
git add -A
git commit --quiet -m moved
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/calls.zig:4: added std.meta.eql: const h = std.meta.eql(
runtime/native/other.zig:1: added std.meta.eql: const h = std.meta.eql(
2 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh let a line removed elsewhere cancel an added call (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi
printf "const c1 = 1;\nconst c2 = 2;\nconst m = std.meta.eql(1, 1);\n$call    x, y);\n" > runtime/native/calls.zig
printf "$call    x, y) and ready;\n" > runtime/native/other.zig
git commit --quiet -am arguments
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/calls.zig:4: added std.meta.eql: const h = std.meta.eql(
1 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh missed changed arguments under an unchanged opener (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi
printf '// zig fmt: off\nconst s = "a"\n++ "b";\nfn g() !void {\n    return error.PublicationRefused;\n}\n' > runtime/native/joined.zig
git add -A
git commit --quiet -m joined
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/joined.zig:5: added PublicationRefused raiser: return error.PublicationRefused;
1 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh read an added line as a file header (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi
cat > runtime/native/tasks/writes.zig <<'ZIG'
fn w(row: anytype, task: anytype) void {
    const cut = row.cut;
    _ = .{ .cut = cut };
    row.cut = null;
    task.blocker = .publication_refused;
    if (ready) row.cut = null;
    switch (value) {
        inline else => |entry| entry.cut = next,
    }
    if (row.cut == null) return;
    const text = "if (ready) row.cut = null;";
    const data =
        \\row.cut = null;
    ;
    rows[index].cut =
        next;
}
ZIG
printf 'fn w(row: anytype) void {\n    row.cut = null;\n}\n' > runtime/native/tasks/turn_verdict.zig
printf 'fn v(row: anytype) void {\n    row.cut = null;\n}\n' > runtime/native/tasks/a_validation.zig
git add -A
git commit --quiet -m writers
git config diff.noprefix false
git config diff.dstPrefix destination/
git config diff.srcPrefix source/
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/tasks/writes.zig:4: added refusal writer: row.cut = null;
runtime/native/tasks/writes.zig:5: added refusal writer: task.blocker = .publication_refused;
runtime/native/tasks/writes.zig:6: added refusal writer: if (ready) row.cut = null;
runtime/native/tasks/writes.zig:8: added refusal writer: inline else => |entry| entry.cut = next,
runtime/native/tasks/writes.zig:15: added refusal writer: rows[index].cut =
5 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh missed a refusal writer outside turn_verdict (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi
cat > test/literals.zig <<'ZIG'
const url = "https://example.invalid";
const escaped = "\"//";
const byte = '\'';
const @"a//b" = 3;
const data =
    \\// data
;
const x = "//"; // unwanted
const y = '\''; // unwanted
const z = "\\"; // unwanted
ZIG
git add test/literals.zig
git commit --quiet -m literals
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected=$(cat <<'REPORT'
test/literals.zig:8: review comment: const x = "//"; // unwanted
test/literals.zig:9: review comment: const y = '\''; // unwanted
test/literals.zig:10: review comment: const z = "\\"; // unwanted
REPORT
)
if [[ $status != 0 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh misclassified a trailing comment or literal (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi
git config diff.relative true
git config diff.interHunkContext 6
printf 'runtime/native/*.zig -diff\n' > .gitattributes
printf '%s\n' 'row.cut = null;' 'const a = 1;' 'const a2 = 1;' '// kept when moved' \
    'row.cut = next;' > runtime/native/old.zig
printf 'row.cut = null;\n' > 'runtime/native/quoted"name.zig'
git add .gitattributes runtime
git commit --quiet -m attributes
expected='runtime/native/old.zig:1: added refusal writer: row.cut = null;
runtime/native/old.zig:5: added refusal writer: row.cut = next;
runtime/native/quoted\"name.zig:1: added refusal writer: row.cut = null;
3 added lines break the added-lines rules.'
for setting in GIT_LITERAL_PATHSPECS=1 GIT_NOGLOB_PATHSPECS=1 GIT_GLOB_PATHSPECS=1 \
    GIT_ICASE_PATHSPECS=1 GIT_DIFF_OPTS=-u9 GIT_DIFF_OPTS=; do
    status=0
    (cd test && env "$setting" bash "$check" HEAD~1 HEAD) > report 2>&1 || status=$?
    if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
        printf 'check_added_lines.sh missed paths or lines under %s (status %s):\n' \
            "$setting" "$status" >&2
        cat report >&2
        exit 1
    fi
done

cat > runtime/native/split.zig <<'ZIG'
fn w(task: anytype) void {
    task.blocker =
        .publication_refused;
    task.scheduling.cut_cancel_refused =
        task.condition;
    task
        .cut = null;
    _ = .{
        .cut = null,
    };
    if (task
        .cut == null) return;
    const sample = "std.meta.eql(a, b)";
    const message = "error.PublicationRefused";
    const data =
        \\std.meta.eql(error.PublicationRefused, b)
    ;
    const quoted = "\"//std.meta.eql(";
    const byte = '(';
    _ = std.meta
        .eql(x, y);
    if (ready) return error
        .PublicationRefused;
    _ = "std.meta.eql("; return error.PublicationRefused;
}
ZIG
git add runtime/native/split.zig
git commit --quiet -m split
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/split.zig:2: added refusal writer: task.blocker =
runtime/native/split.zig:4: added refusal writer: task.scheduling.cut_cancel_refused =
runtime/native/split.zig:7: added refusal writer: .cut = null;
runtime/native/split.zig:20: added std.meta.eql: _ = std.meta
runtime/native/split.zig:22: added PublicationRefused raiser: if (ready) return error
runtime/native/split.zig:24: added PublicationRefused raiser: _ = "std.meta.eql("; return error.PublicationRefused;
6 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh misclassified split writes or literal contents (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi

cat > runtime/native/continued.zig <<'ZIG'
task.blocker =
    .ready;
task.scheduling.cut_cancel_refused =
    false;
row.cut =
    previous;
const matches = std.meta.eql(
    ")", other);
if (std.meta.eql(x, y)) task.blocker =
    .ready;
ZIG
git add runtime/native/continued.zig
git commit --quiet -m continued
sed -i.bak -e 's/\.ready/.publication_refused/' -e 's/false/true/' -e 's/previous/next/' \
    -e 's/")"/"("/' runtime/native/continued.zig
rm runtime/native/continued.zig.bak
git commit --quiet -am rhs
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/continued.zig:1: added refusal writer: task.blocker =
runtime/native/continued.zig:3: added refusal writer: task.scheduling.cut_cancel_refused =
runtime/native/continued.zig:5: added refusal writer: row.cut =
runtime/native/continued.zig:7: added std.meta.eql: const matches = std.meta.eql(
runtime/native/continued.zig:9: added refusal writer: if (std.meta.eql(x, y)) task.blocker =
5 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh missed a changed continuation (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi

cat > runtime/native/expressions.zig <<'ZIG'
work.value.blocker = if (cancelling) null else .publication_refused;
work.value.blocker = state.Blocker.publication_refused;
task.blocker = if (ready)
    .publication_refused
else
    null;
task.blocker = switch (choice) {
    .stop => state.Blocker
        .publication_refused,
    else => null,
};
task.blocker = if (before == .publication_refused) null else fallback;
task.blocker = switch (before) {
    .publication_refused, .waiting => null,
    else => before,
};
task.blocker = null; consume(.publication_refused);
task.blocker = parse(".publication_refused");
task.blocker = .publication_refused_later;
task.other_blocker = .publication_refused;
task.blocker = if (held) null else
    .waiting;
task.blocker = @as(?state.Blocker, .publication_refused);
task.blocker = if (source) |value| value else |_| .publication_refused;
task.blocker = fallback orelse .publication_refused;
task.blocker = if (matches(.publication_refused, before)) null else before;
task.blocker = if (.publication_refused == before) null else before;
task.blocker = blk: { break :blk .publication_refused; };
task.blocker = outer: {
    if (ready) {
        break :outer
            @as(?state.Blocker, state.Blocker.publication_refused);
    }
    break :outer null;
};
task.blocker = if (ok) null else result: {
    break :result inner: { break :inner .publication_refused; };
};
task.blocker = safe: {
    const other = ignored: { break :ignored .publication_refused; };
    if (other == .publication_refused) break :safe null;
    break :safe .ready;
};
task.blocker = switch (choice) {
    .stop => stop: { break :stop if (ready) .publication_refused else null; },
    else => null,
};
task.blocker = changed: {
    break :changed .ready;
};
task.blocker = parse("blk: { break :blk .publication_refused; }");
_ = event_meta.eqlById(a, b);
_ = event_meta.eql(a, b);
_ = std.meta.eqlById(a, b);
_ = other_error.PublicationRefused;
_ = error.PublicationRefusedLater;
task.other_cut_cancel_refused = false;
const eq = meta
    .
    eql;
_ = event_meta.eql(a, b) or std.meta.eql(a, b);
outer: {
    task.blocker = if (ready) break :outer else .publication_refused;
}
task.blocker = chosen: {
    const local = if (ready) break :chosen .ready else ignored: {
        break :ignored .publication_refused;
    };
    use(local);
    break :chosen null;
};
ZIG
git add runtime/native/expressions.zig
git commit --quiet -m expressions
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/expressions.zig:1: added refusal writer: work.value.blocker = if (cancelling) null else .publication_refused;
runtime/native/expressions.zig:2: added refusal writer: work.value.blocker = state.Blocker.publication_refused;
runtime/native/expressions.zig:3: added refusal writer: task.blocker = if (ready)
runtime/native/expressions.zig:7: added refusal writer: task.blocker = switch (choice) {
runtime/native/expressions.zig:23: added refusal writer: task.blocker = @as(?state.Blocker, .publication_refused);
runtime/native/expressions.zig:24: added refusal writer: task.blocker = if (source) |value| value else |_| .publication_refused;
runtime/native/expressions.zig:25: added refusal writer: task.blocker = fallback orelse .publication_refused;
runtime/native/expressions.zig:28: added refusal writer: task.blocker = blk: { break :blk .publication_refused; };
runtime/native/expressions.zig:29: added refusal writer: task.blocker = outer: {
runtime/native/expressions.zig:36: added refusal writer: task.blocker = if (ok) null else result: {
runtime/native/expressions.zig:44: added refusal writer: task.blocker = switch (choice) {
runtime/native/expressions.zig:58: added std.meta.eql: const eq = meta
runtime/native/expressions.zig:61: added std.meta.eql: _ = event_meta.eql(a, b) or std.meta.eql(a, b);
runtime/native/expressions.zig:63: added refusal writer: task.blocker = if (ready) break :outer else .publication_refused;
14 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh misclassified refusal expressions (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi
sed -i.bak -e 's/^    \.waiting;/    state.Blocker.publication_refused;/' \
    -e 's/:changed \.ready;/:changed .publication_refused;/' runtime/native/expressions.zig
rm runtime/native/expressions.zig.bak
git commit --quiet -am expression-change
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/expressions.zig:21: added refusal writer: task.blocker = if (held) null else
runtime/native/expressions.zig:48: added refusal writer: task.blocker = changed: {
2 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh missed a changed branch (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi

cat > runtime/native/loops.zig <<'ZIG'
task.blocker = for (values) |value| {
    if (value) break .ready;
} else null;
ZIG
git add runtime/native/loops.zig
git commit --quiet -m loop
sed -i.bak 's/break \.ready;/break .publication_refused;/' runtime/native/loops.zig
rm runtime/native/loops.zig.bak
cat >> runtime/native/loops.zig <<'ZIG'
task.blocker = target: while (next()) |value| {
    if (value) break :target .publication_refused;
} else null;
task.blocker = while (pending()) {
    if (ready) break .ready;
} else .publication_refused;
task.blocker = for (values, 0..) |value, i| {
    if (selected(value, i)) break .publication_refused;
} else null;
task.blocker = outer: while (pending()) {
    for (values) |value| {
        if (value) break :outer .publication_refused;
    }
} else null;
task.blocker = while (pending()) {
    for (values) |value| {
        if (value) break;
    } else break .publication_refused;
} else null;
task.blocker = while (pending()) {
    _ = for (values) |value| {
        if (value) break state.Blocker.publication_refused;
    } else state.Blocker.ready;
    break .ready;
} else null;
task.blocker = while (before != .publication_refused) {
    const local = state.Blocker.publication_refused;
    if (before == local) break null;
} else .ready;
task.blocker = if (select(
    \\one
    \\two
) and before != .publication_refused) .ready else null;
_ = Task{ .blocker = if (before == .publication_refused) .ready else null };
task.blocker = parse(".publication_refused"); task.blocker = .publication_refused;
ZIG
git commit --quiet -am loops
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/loops.zig:1: added refusal writer: task.blocker = for (values) |value| {
runtime/native/loops.zig:4: added refusal writer: task.blocker = target: while (next()) |value| {
runtime/native/loops.zig:7: added refusal writer: task.blocker = while (pending()) {
runtime/native/loops.zig:10: added refusal writer: task.blocker = for (values, 0..) |value, i| {
runtime/native/loops.zig:13: added refusal writer: task.blocker = outer: while (pending()) {
runtime/native/loops.zig:18: added refusal writer: task.blocker = while (pending()) {
runtime/native/loops.zig:38: added refusal writer: task.blocker = parse(".publication_refused"); task.blocker = .publication_refused;
7 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh misclassified loop results (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi

cat > runtime/native/targets.zig <<'ZIG'
task.blocker = while (pending) : (advance() catch break .publication_refused) {
    pending = false;
} else null;
task.blocker = pick: switch (ok) {
    true => break :pick .publication_refused,
    false => null,
};
task.blocker = outer: {
    break :@"outer" .publication_refused;
};
if (ok) task.blocker = if (before == .publication_refused) null else before else task.blocker = null;
if (ok)
    task.blocker = if (before == .publication_refused) null else before
else
    task.blocker = .ready;
if (ok)
    task.blocker = .publication_refused
else
    task.blocker = null;
task.blocker = while (outer()) {
    _ = while (inner()) : (advance() catch break state.Blocker.publication_refused) {
        next();
    } else state.Blocker.ready;
    break .ready;
} else null;
ZIG
git add runtime/native/targets.zig
git commit --quiet -m targets
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/targets.zig:1: added refusal writer: task.blocker = while (pending) : (advance() catch break .publication_refused) {
runtime/native/targets.zig:4: added refusal writer: task.blocker = pick: switch (ok) {
runtime/native/targets.zig:8: added refusal writer: task.blocker = outer: {
runtime/native/targets.zig:17: added refusal writer: task.blocker = .publication_refused
4 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh misclassified break targets or an enclosing else (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi

cat > runtime/native/fields.zig <<'ZIG'
@field(task, "blocker") = .publication_refused;
@field(task, "cut") = null;
@field(task.scheduling, "cut_cancel_refused") = false;
@field(@field(tasks[index(a, b)], "task"), "bl\x6fcker") = if (ready) null else .publication_refused;
@field(
    lookup(")", a, b),
    "blocker",
)
    = switch (choice) {
    .stop => .ready,
    else => null,
};
@field(task, "blocker") = if (before == .publication_refused) null else before;
@field(task, "blocker") = parse(".publication_refused");
@field(task, "blocker") = .publication_refused_later;
@field(task, "other_blocker") = .publication_refused;
@field(task, "cut_more") = false;
@field(task, name) = .publication_refused;
@field(task, "cu" ++ "t") = false;
@field(task, "cut").other = null;
@field(task, "cut")[i] = null;
_ = @field(task, "cut") == null;
_ = @field(task, "cut_cancel_refused") != true;
_ = "@field(task, \"cut\") = null;";
@field(task, "cut") = previous;
@field(task,
    \\cut
) = next;
@field(task, "blocker") = choose(.publication_refused);
_ = switch (status) { @field(task, "cut") => true, else => false };
@field(task, "cut").* = null;
@field(task, "other") = null; @field(task, "blocker") = .publication_refused;
ZIG
printf '%s\n' '@field(task, "cut") = null;' > runtime/native/tasks/validation.zig
printf '%s\n' '@field(task, "blocker") = .publication_refused;' >> runtime/native/tasks/turn_verdict.zig
printf '%s\n' '@field(task, "cut_cancel_refused") = true;' > test/fields.zig
git add runtime test
git commit --quiet -m fields
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/fields.zig:1: added refusal writer: @field(task, "blocker") = .publication_refused;
runtime/native/fields.zig:2: added refusal writer: @field(task, "cut") = null;
runtime/native/fields.zig:3: added refusal writer: @field(task.scheduling, "cut_cancel_refused") = false;
runtime/native/fields.zig:4: added refusal writer: @field(@field(tasks[index(a, b)], "task"), "bl\x6fcker") = if (ready) null else .publication_refused;
runtime/native/fields.zig:25: added refusal writer: @field(task, "cut") = previous;
runtime/native/fields.zig:26: added refusal writer: @field(task,
runtime/native/fields.zig:32: added refusal writer: @field(task, "other") = null; @field(task, "blocker") = .publication_refused;
7 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh misclassified @field writes (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi
sed -i.bak -e '1d' -e 's/\.stop => \.ready/.stop => .publication_refused/' runtime/native/fields.zig
rm runtime/native/fields.zig.bak
printf '%s\n' '@field(task, "blocker") = .publication_refused;' >> runtime/native/fields.zig
git commit --quiet -am field-change
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/fields.zig:4: added refusal writer: @field(
1 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh missed a changed @field branch or reported a move (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi

cat > runtime/native/selectors.zig <<'ZIG'
((task.blocker)) = .publication_refused;
(@field(task, "cut")) = null;
(task.scheduling.cut_cancel_refused) = false;
(task.cut) = null; (task.cut) = true;
task.blocker = @field(Blocker, "publication_refused");
task.blocker = @field(Blocker, "publication_\x72efused");
@field(task, "blocker") = @field(Blocker, "publication_\x72efused");
(
    @field(task, ("blocker"))
) = if (
    held
) null else @field(Blocker,
    \\publication_refused
);
_ = (task.cut) == null;
_ = @field(Blocker, "publication_refused");
(task.other_blocker) = .publication_refused;
(@field(task, "other")) = .publication_refused;
@field(task, names.cut) = false;
task.blocker = @field(Blocker, names.publication_refused);
task.blocker = @field(Blocker, "publication_refused_later");
task.blocker = choose(@field(Blocker, "publication_refused"));
task.blocker = if (before == @field(Blocker, "publication_refused")) null else before;
ZIG
git add runtime/native/selectors.zig
git commit --quiet -m selectors
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/selectors.zig:1: added refusal writer: ((task.blocker)) = .publication_refused;
runtime/native/selectors.zig:2: added refusal writer: (@field(task, "cut")) = null;
runtime/native/selectors.zig:3: added refusal writer: (task.scheduling.cut_cancel_refused) = false;
runtime/native/selectors.zig:4: added refusal writer: (task.cut) = null; (task.cut) = true;
runtime/native/selectors.zig:5: added refusal writer: task.blocker = @field(Blocker, "publication_refused");
runtime/native/selectors.zig:6: added refusal writer: task.blocker = @field(Blocker, "publication_\x72efused");
runtime/native/selectors.zig:7: added refusal writer: @field(task, "blocker") = @field(Blocker, "publication_\x72efused");
runtime/native/selectors.zig:9: added refusal writer: @field(task, ("blocker"))
8 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh misclassified grouped writers or selected values (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi
sed -i.bak -e '1d' -e 's/^    held$/    ready/' runtime/native/selectors.zig
rm runtime/native/selectors.zig.bak
printf '%s\n' '((task.blocker)) = .publication_refused;' >> runtime/native/selectors.zig
git commit --quiet -am selector-change
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/selectors.zig:8: added refusal writer: @field(task, ("blocker"))
1 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh missed a changed condition or reported a move (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi

cat > runtime/native/quoted.zig <<'ZIG'
(task.@"bl\x6fcker"
) = .ready;
_ = std.@"meta"
    .@"eql"(a, b);
row.@"cut" = null;
ZIG
git add runtime/native/quoted.zig
git commit --quiet -m quoted
cat > runtime/native/quoted.zig <<'ZIG'
row.@"cut" = null;
(task.@"bl\x6fcker"
) = .@"publication_\u{72}efused";
_ = std.@"meta"
    .@"eql"(a, c);
task.@"blocker" = .publication_refused;
@"a//b".@"c\u{75}t" = null;
task.scheduling.@"cut_cancel_refused" = false;
return error
    .@"Publication\x52efused";
_ = @"std".meta.@"eql"(a, b);
_ = @"error".PublicationRefused;
_ = @"meta.eql"(a, b);
_ = "task.@\"blocker\" = .publication_refused;";
const data =
    \\error.@"PublicationRefused"
;
if (row.@"cut" == null) return;
_ = .{ .@"cut" = null };
task.@"blocker" = if (before == .publication_refused) null else before;
task.@"other_blocker" = .publication_refused;
_ = @"other_meta".@"eql"(a, b);
_ = @"a\x2f\x2fb";
ZIG
git commit --quiet -am quoted-change
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected=$(cat <<'REPORT'
runtime/native/quoted.zig:2: added refusal writer: (task.@"bl\x6fcker"
runtime/native/quoted.zig:4: added std.meta.eql: _ = std.@"meta"
runtime/native/quoted.zig:6: added refusal writer: task.@"blocker" = .publication_refused;
runtime/native/quoted.zig:7: added refusal writer: @"a//b".@"c\u{75}t" = null;
runtime/native/quoted.zig:8: added refusal writer: task.scheduling.@"cut_cancel_refused" = false;
runtime/native/quoted.zig:9: added PublicationRefused raiser: return error
runtime/native/quoted.zig:11: added std.meta.eql: _ = @"std".meta.@"eql"(a, b);
7 added lines break the added-lines rules.
REPORT
)
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh misclassified quoted identifiers (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi

cat > runtime/native/reason.zig <<'ZIG'
const same = std.meta.eql("//", a);
@"row".@"cut" = null;
ZIG
git add runtime/native/reason.zig
git commit --quiet -m original
cat > runtime/native/reason.zig <<'ZIG'
// Reopening a newer turn would drop the previous receipt.
const same = std.meta.eql("//", a); // Compare against the recorded turn.
@"row".@"cut" = null; // A retired turn cannot retain a cut.
ZIG
git commit --quiet -am rationale
bash "$check" HEAD~1 HEAD > report
expected='runtime/native/reason.zig:1: review comment: // Reopening a newer turn would drop the previous receipt.
runtime/native/reason.zig:2: review comment: const same = std.meta.eql("//", a); // Compare against the recorded turn.
runtime/native/reason.zig:3: review comment: @"row".@"cut" = null; // A retired turn cannot retain a cut.'
if [[ "$(cat report)" != "$expected" ]]; then
    cat report >&2
    exit 1
fi
cat > runtime/native/reason.zig <<'ZIG'
const same = std.meta.eql("ab", a); // Compare against the recorded turn.
other.cut = null; // A retired turn cannot retain a cut.
// tiger: event-loop
// zig fmt: maybe
ZIG
git commit --quiet -am violations
status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/reason.zig:1: review comment: const same = std.meta.eql("ab", a); // Compare against the recorded turn.
runtime/native/reason.zig:1: added std.meta.eql: const same = std.meta.eql("ab", a); // Compare against the recorded turn.
runtime/native/reason.zig:2: review comment: other.cut = null; // A retired turn cannot retain a cut.
runtime/native/reason.zig:2: added refusal writer: other.cut = null; // A retired turn cannot retain a cut.
runtime/native/reason.zig:3: added malformed directive: // tiger: event-loop
runtime/native/reason.zig:4: added malformed directive: // zig fmt: maybe
4 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh lost a code or directive violation (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi
printf 'check_added_lines.sh lists comments and rejects malformed directives, equality calls, stray raisers and refusal writers.\n'
