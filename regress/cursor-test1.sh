#!/bin/sh

PATH=/bin:/usr/bin
TERM=screen

[ -z "$TEST_TMUX" ] && TEST_TMUX=$(readlink -f ../tmux)
TMUX="$TEST_TMUX -LtestA$$ -f/dev/null"
$TMUX kill-server 2>/dev/null

TMP=$(mktemp)
trap 'rm -f "$TMP"; $TMUX kill-server 2>/dev/null' 0 1 15

$TMUX -f/dev/null new -d -x40 -y10 \
      "cat cursor-test.txt; printf '\033[9;15H\033]2;cursor-ready\007'; cat" || exit 1
$TMUX set -g window-size manual || exit 1

i=0
while [ "$($TMUX display -pF '#{pane_title}')" != cursor-ready ]; do
	[ "$i" -lt 50 ] || { echo "cursor fixture did not finish" >&2; exit 1; }
	sleep 0.1
	i=$((i + 1))
done

$TMUX display -pF '#{cursor_x} #{cursor_y} #{cursor_character}' >>$TMP
$TMUX capturep -p|awk '{print NR-1,$0}' >>$TMP
$TMUX resizew -x10 || exit 1
$TMUX display -pF '#{cursor_x} #{cursor_y} #{cursor_character}' >>$TMP
$TMUX capturep -p|awk '{print NR-1,$0}' >>$TMP
$TMUX resizew -x50 || exit 1
$TMUX display -pF '#{cursor_x} #{cursor_y} #{cursor_character}' >>$TMP
$TMUX capturep -p|awk '{print NR-1,$0}' >>$TMP

cmp -s $TMP cursor-test1.result || exit 1

exit 0
