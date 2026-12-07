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
printf 'const a = 1;\n// kept when moved\n' > runtime/native/old.zig
git add -A
git commit --quiet -m base
printf 'const a = 1;\n' > runtime/native/old.zig
cat > runtime/native/new.zig <<'ZIG'
// kept when moved
// zig fmt: off
const b = 2;
// explains b
fn f(x: u8) void {
    while (true) { // tiger: event-loop
        if (std.meta.eql(x, 1)) return error.PublicationRefused;
    }
}
ZIG
printf 'fn g() !void {\n    return error.PublicationRefused;\n}\n' > runtime/native/tasks/cut_refusals.zig
printf 'test { try expectError(error.PublicationRefused, g()); }\n' > test/t.zig
git add -A
git commit --quiet -m head

status=0
bash "$check" HEAD~1 HEAD > report 2>&1 || status=$?
expected='runtime/native/new.zig:4: added comment: // explains b
runtime/native/new.zig:7: added std.meta.eql: if (std.meta.eql(x, 1)) return error.PublicationRefused;
2 added lines break the added-lines rules.'
if [[ $status != 1 || "$(cat report)" != "$expected" ]]; then
    printf 'check_added_lines.sh missed or misreported a break (status %s):\n' "$status" >&2
    cat report >&2
    exit 1
fi

sed -i.bak 's/if (std.meta.eql(x, 1)) //' runtime/native/new.zig
sed -i.bak '/explains b/d' runtime/native/new.zig
rm runtime/native/new.zig.bak
git commit --quiet -am raiser
status=0
bash "$check" HEAD~2 HEAD > report 2>&1 || status=$?
expected='runtime/native/new.zig:6: added PublicationRefused raiser: return error.PublicationRefused;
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
printf 'check_added_lines.sh rejects added comments, std.meta.eql and stray raisers.\n'
