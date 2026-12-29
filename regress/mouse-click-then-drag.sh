#!/bin/sh

# A press within the click timeout of the last one was a second click anywhere
# in the same pane, and moving the mouse afterwards did not change that. A drag
# started soon after a click was then also a double click: the word under the
# press replaced the text being dragged over, and the drag's end never copied.
#
# A press on another row or more than two cells away is a new click, and a drag
# that has started leaves no click waiting. Double and triple clicks on the
# spot are unchanged.

PATH=/bin:/usr/bin
TERM=screen
LC_ALL=C.UTF-8
export PATH TERM LC_ALL

[ -z "$TEST_TMUX" ] && TEST_TMUX=$(readlink -f ../tmux)
TMUX="$TEST_TMUX -Lclickdrag-inner-$$ -f/dev/null"
TMUX2="$TEST_TMUX -Lclickdrag-outer-$$ -f/dev/null"

cleanup()
{
	$TMUX kill-server 2>/dev/null
	$TMUX2 kill-server 2>/dev/null
}
trap cleanup 0 1 15

fail()
{
	echo "FAIL: $*" >&2
	exit 1
}

# Poll for up to five seconds; tmux has no event to wait on from a script.
wait_for()
{
	n=0
	while ! eval "$1"; do
		n=$((n + 1))
		[ $n -gt 50 ] && return 1
		sleep 0.1
	done
	return 0
}

# Send mouse input through the outer pane to the inner client in one write, so
# that all of it is inside the click timeout however slow the machine is. Each
# argument is an SGR sequence without its start: button;column;rowM or m.
mouse()
{
	keys=
	for i in "$@"; do
		keys="$keys$(printf '\033[<%s' "$i")"
	done
	$TMUX2 send-keys -t "$OUTER" -l "$keys"
}

$TMUX new-session -d -s s -x 60 -y 12 \
    "printf 'alpha beta gamma\\nsecond line\\n'; exec sleep 100" || exit 1
$TMUX set -g mouse on
$TMUX set -g mode-keys vi

$TMUX2 new-session -d -x 60 -y 13 "$TMUX attach -t s" || exit 1
$TMUX2 set -g status off
OUTER=$($TMUX2 list-panes -F '#{pane_id}')
wait_for '[ -n "$($TMUX list-clients)" ]' || fail "no client"
wait_for '$TMUX2 capture-pane -p -t "$OUTER" | grep -q second' ||
    fail "the pane did not draw"

# With the default bindings: a click, then a drag on another row that is held
# longer than the click timeout.
mouse '0;4;2M' '0;4;2m' '0;1;1M' '32;2;1M' '32;16;1M'
wait_for '[ "$($TMUX display-message -p "#{selection_end_x}")" = 15 ]' ||
    fail "the drag selected nothing"
sleep 0.5
mouse '0;16;1m'
wait_for '[ "$($TMUX display-message -p "#{pane_in_mode}")" = 0 ]' ||
    fail "the drag's end did not leave copy mode"
# The double click copies its word 0.3 seconds after it.
sleep 0.5
buffers=$($TMUX list-buffers -F '#{buffer_sample}')
[ "$buffers" = "alpha beta gamma" ] || fail "the drag copied: $buffers"

# From here on each event only writes down its name.
for i in MouseDown SecondClick DoubleClick TripleClick MouseDrag MouseDragEnd
do
	$TMUX bind -n ${i}1Pane set -ag @events "$i " || exit 1
done

# events NAME EXPECTED SEQUENCE...: the events a gesture causes, those of the
# click timer included.
events()
{
	name=$1 expected=$2
	shift 2
	$TMUX set -g @events ''
	mouse "$@"
	sleep 0.5
	got=$($TMUX show -gv @events)
	[ "$got" = "$expected " ] || fail "$name: got '$got', not '$expected '"
}

events "double click" "MouseDown SecondClick DoubleClick" \
    '0;5;1M' '0;5;1m' '0;5;1M' '0;5;1m'
events "triple click" "MouseDown SecondClick TripleClick" \
    '0;5;1M' '0;5;1m' '0;5;1M' '0;5;1m' '0;5;1M' '0;5;1m'
events "two cells right" "MouseDown SecondClick DoubleClick" \
    '0;5;1M' '0;5;1m' '0;7;1M' '0;7;1m'
events "two cells left" "MouseDown SecondClick DoubleClick" \
    '0;5;1M' '0;5;1m' '0;3;1M' '0;3;1m'

events "three cells right" "MouseDown MouseDown" \
    '0;5;1M' '0;5;1m' '0;8;1M' '0;8;1m'
events "three cells left" "MouseDown MouseDown" \
    '0;5;1M' '0;5;1m' '0;2;1M' '0;2;1m'
events "next row" "MouseDown MouseDown" \
    '0;5;1M' '0;5;1m' '0;5;2M' '0;5;2m'
events "third click elsewhere" "MouseDown SecondClick MouseDown" \
    '0;5;1M' '0;5;1m' '0;5;1M' '0;5;1m' '0;5;2M' '0;5;2m'
# The press that was too far away is itself the first click of the next two.
events "double click after a click elsewhere" \
    "MouseDown MouseDown SecondClick DoubleClick" \
    '0;5;1M' '0;5;1m' '0;5;2M' '0;5;2m' '0;5;2M' '0;5;2m'

events "drag from the second click" \
    "MouseDown SecondClick MouseDrag MouseDragEnd" \
    '0;5;1M' '0;5;1m' '0;5;1M' '32;9;1M' '0;9;1m'
events "click after a drag" "MouseDown MouseDrag MouseDragEnd MouseDown" \
    '0;5;1M' '32;9;1M' '0;9;1m' '0;5;1M' '0;5;1m'

exit 0
