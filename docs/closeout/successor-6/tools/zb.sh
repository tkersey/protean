#!/bin/sh
# zb.sh NAME ARGS... : guarded zig build in the Protean apply-drops worktree (disk >= 30 GB, 12 GB RSS, 45 min, nice 15, -j4, own cache).
T=/Users/tk/.claude/jobs/dcc298b9/tmp/apply-drops
W=$T/protean
L=$T/protean-logs
name=$1; shift
free=$(df -g / | awk 'NR==2{print $4}')
if [ "$free" -lt 30 ]; then echo "DISK LOW: ${free} GB free, refusing $name" | tee -a $L/status; exit 99; fi
cd $W || exit 2
s=$(date +%s)
$T/protean-tools/wd.sh $L/$name.log 12582912 2700 zig build -j4 --cache-dir $T/protean-cache "$@"
rc=$?
echo "$(date -u +%FT%TZ) $name exit $rc $(( $(date +%s) - s ))s $(tail -1 $L/$name.log.wd) free=$(df -g / | awk 'NR==2{print $4}')G" >> $L/status
exit $rc
