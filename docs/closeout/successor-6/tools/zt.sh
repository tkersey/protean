#!/bin/sh
# zt.sh NAME EXE : run every test of EXE from the repo root under the watchdog.
T=/Users/tk/.claude/jobs/dcc298b9/tmp/apply-drops
W=$T/protean
L=$T/protean-logs
name=$1; exe=$2
cd $W || exit 2
s=$(date +%s)
$T/protean-tools/wd.sh $L/$name.log 12582912 2700 node $T/protean-tools/run-tests.mjs $exe ""
rc=$?
echo "$(date -u +%FT%TZ) $name exit $rc $(( $(date +%s) - s ))s $(tail -1 $L/$name.log) $(tail -1 $L/$name.log.wd)" >> $L/status
exit $rc
