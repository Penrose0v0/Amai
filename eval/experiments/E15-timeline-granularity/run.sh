#!/bin/zsh
# run.sh <label> <W120|W20>
E=${GRAN_WORK:?set GRAN_WORK to a scratch directory}
BIN=${AMAI_AGENT:-.build/debug/amai-agent}
rm -rf $E/$1; cp -R $E/base $E/$1
if [ "$2" = "W120" ]; then
  ranges=("14:00 16:00")
else
  ranges=("14:00 14:20" "14:20 14:40" "14:40 15:00" "15:00 15:20" "15:20 15:40" "15:40 16:00")
fi
for r in "${ranges[@]}"; do
  f=${r% *}; t=${r#* }
  $BIN shadow --store $E/$1 --from "2026-10-20T$f:00+09:00" --to "2026-10-20T$t:00+09:00" --executor claude --model sonnet --read-classification >> $E/$1.log 2>&1
done
python3 "$(dirname "$0")/score.py" $E/$1/amai.sqlite > $E/$1.score
