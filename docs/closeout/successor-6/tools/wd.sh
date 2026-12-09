#!/bin/sh
# wd.sh LOG LIMIT_KB WALL_S CMD... : run CMD under nice 15; every 2 s sum the RSS of its process tree;
# above LIMIT_KB or past WALL_S, kill exactly the PIDs of that tree. Status and peak in LOG.wd.
log=$1; limit=$2; wall=$3; shift 3
nice -n 15 "$@" > "$log" 2>&1 &
root=$!
echo "pid=$root start=$(date +%s) cmd=$*" >> "$log.wd"
start=$(date +%s)
peak=0
desc() { for c in $(pgrep -P "$1" 2>/dev/null); do echo "$c"; desc "$c"; done; }
while kill -0 $root 2>/dev/null; do
  tree="$(desc $root) $root"
  sum=0
  for p in $tree; do r=$(ps -o rss= -p $p 2>/dev/null | tr -d ' '); sum=$((sum + ${r:-0})); done
  [ $sum -gt $peak ] && peak=$sum
  now=$(date +%s)
  if [ $sum -gt "$limit" ] || [ $((now - start)) -gt "$wall" ]; then
    echo "WATCHDOG kill tree of $root rss=${sum}KB wall=$((now-start))s $(date)" >> "$log.wd"
    for p in $tree; do kill -9 $p 2>/dev/null; done
    break
  fi
  sleep 2
done
wait $root; rc=$?
echo "rc=$rc wall=$(( $(date +%s) - start ))s peak_kb=$peak" >> "$log.wd"
exit $rc
