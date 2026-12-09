#!/bin/sh
# tog7-chain.sh: second falsification round in succ6/vt (4b5bd177 + stage tests), one slot hold.
S=/Users/tk/.claude/jobs/dcc298b9/tmp/closeout/p80/succ6
VT=$S/vt; L=$S/impl/logs; O=$S/impl/tog; P=zig-out-tog
cd $VT || exit 2
reset() {
  git -C $VT checkout -f -q 4b5bd177 || exit 3
  cp $S/impl/stage/p6/test/protean/*.zig $VT/test/protean/ || exit 3
  python3 $S/impl/edits/tog-p6.py $VT $1 || exit 3
  git -C $VT diff --stat >> $L/tog7$1-diff.txt
}
b() {
  name=$1; shift; s=$(date +%s)
  zig build -j4 --cache-dir $S/impl/cache "$@" > $L/$name.log 2>&1; rc=$?
  echo "$(date -u +%FT%TZ) $name exit $rc $(( $(date +%s) - s ))s" >> $L/status
  return $rc
}
t() {
  name=$1; exe=$2; shift 2; i=0
  for f in "$@"; do i=$((i+1)); ZW=$VT $S/impl/zt.sh $name-$i $exe "$f"; done
}
M1WORK="T-M1 a warm work's dropped slot key has its selection taken"
M1DROP="T-M1 a root's slot key dropped in process has its selection taken"
B7A="T-B7 an adaptive key's transient work refusal retries from its park"
PSU="a PrivateStageUnavailable import refused at its cut is recorded"
for ph in ${PHASES:-f a b c d}; do
  reset $ph
  if [ $ph = f ]; then
    touch $O/mark-f
    b tog7f-support check-native-owner-support --prefix $P
    drv=$(find $S/impl/cache/o -name test -type f -newer $O/mark-f | while read f; do grep -l -a "a read while armed drops the capture once" "$f"; done | head -1)
    if [ -n "$drv" ]; then cp "$drv" $O/f-driver; t tog7f-drv $O/f-driver "a read while armed drops the capture once and refuses as a value"; rm -f $O/f-driver
    else echo "$(date -u +%FT%TZ) tog7f-drv NO-BINARY" >> $L/status; fi
    continue
  fi
  if b tog7$ph-tasks build-native-owner-tasks-check --prefix $P; then cp $P/verification/native-owner-tasks $O/$ph-tasks
    case $ph in
      a) t tog7a-tasks $O/a-tasks "$B7A" ;;
      b) t tog7b-tasks $O/b-tasks "$PSU" "$M1WORK" "$M1DROP" ;;
      *) t tog7$ph-tasks $O/$ph-tasks "$M1WORK" "$M1DROP" ;;
    esac
    rm -f $O/$ph-tasks
  fi
done
git -C $VT checkout -f -q 4b5bd177
echo "$(date -u +%FT%TZ) tog7 chain done" >> $L/status
