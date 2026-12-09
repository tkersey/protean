#!/bin/sh
T=/Users/tk/.claude/jobs/dcc298b9/tmp/apply-drops
W=$T/protean
L=$T/protean-logs
cd $W
echo "$(date -u +%FT%TZ) gates start head $(git rev-parse HEAD) clean=$(git status --porcelain | wc -l | tr -d ' ')" >> $L/status
s=$(date +%s); xargs zig fmt --check < repo_zig_paths.txt > $L/fmt.log 2>&1; echo "$(date -u +%FT%TZ) fmt exit $? $(( $(date +%s) - s ))s files=$(wc -l < repo_zig_paths.txt | tr -d ' ')" >> $L/status
s=$(date +%s); sh tools/check_zig_paths.sh > $L/paths.log 2>&1; echo "$(date -u +%FT%TZ) check_zig_paths exit $? $(( $(date +%s) - s ))s" >> $L/status
s=$(date +%s); nice -n 15 bash tools/tiger-style.sh origin/perf/protean-p2 HEAD > $L/tiger.log 2>&1; echo "$(date -u +%FT%TZ) tiger exit $? $(( $(date +%s) - s ))s" >> $L/status
$T/protean-tools/zb.sh build-owner build-native-owner-tasks-check -Doptimize=safe --summary failures && $T/protean-tools/zt.sh owner-all zig-out/verification/native-owner-tasks
$T/protean-tools/zb.sh build-ws build-workspace-general-check -Doptimize=safe --summary failures && $T/protean-tools/zt.sh ws-all zig-out/verification/workspace-general
echo "$(date -u +%FT%TZ) gates DONE" >> $L/status
