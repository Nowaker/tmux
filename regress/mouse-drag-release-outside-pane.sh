#!/bin/sh

# A drag that starts in a pane belongs to that pane until the button is
# released, wherever the pointer is then. The drag updates already stayed
# with the pane, but the release was looked up at the pointer: over the
# divider it became MouseDragEnd1Border, over another pane it went to that
# pane and over the status line it became a status key. A copy-mode drag
# then never copied, the pane stayed in copy mode with its selection, and
# the next digits typed were taken as a repeat count. An application with
# mouse reporting never saw its drag end.
#
# The pointer is clamped to the nearest cell the pane shows, including on
# the first motion, under a status line at the top and in a window taller
# than the client. A drag whose pane closes ends with it.

PATH=/bin:/usr/bin
TERM=screen
LC_ALL=C.UTF-8
export PATH TERM LC_ALL

[ -z "$TEST_TMUX" ] && TEST_TMUX=$(readlink -f ../tmux)
TMUX="$TEST_TMUX -Ldragend-inner-$$ -f/dev/null"
TMUX2="$TEST_TMUX -Ldragend-outer-$$ -f/dev/null"
DIR=$(mktemp -d) || exit 1
OUT=$DIR/out

cleanup()
{
	$TMUX kill-server 2>/dev/null
	$TMUX2 kill-server 2>/dev/null
	rm -rf "$DIR"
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

# Send SGR mouse input through the outer pane to the inner client. Columns
# and rows are 1-based client coordinates.
mouse()
{
	$TMUX2 send-keys -t "$OUTER" -l "$(printf '\033[<%s;%s;%s%s' "$@")"
	sleep 0.1
}

TEXT="printf 'alpha beta gamma\\nsecond line\\n'; exec sleep 100"

$TMUX new-session -d -s s -x 60 -y 12 "$TEXT" || exit 1
$TMUX set -g mouse on
# A backward selection leaves out the cell the drag started on.
$TMUX set -g mode-keys emacs
$TMUX set -g status-position bottom
$TMUX split-window -h -l 20 'exec sleep 100' || exit 1
LEFT=$($TMUX display-message -p -t '{left}' '#{pane_id}')
WIDTH=$($TMUX display-message -p -t "$LEFT" '#{pane_width}')
DIVIDER=$((WIDTH + 1))
OTHER=$((WIDTH + 5))
STATUS=13

$TMUX2 new-session -d -x 60 -y 13 "$TMUX attach -t s" || exit 1
$TMUX2 set -g status off
OUTER=$($TMUX2 list-panes -F '#{pane_id}' | head -1)
wait_for '[ -n "$($TMUX list-clients)" ]' || fail "no client"
wait_for '$TMUX2 capture-pane -p -t "$OUTER" | grep -q second' ||
    fail "the left pane did not draw"

clear_buffers()
{
	while $TMUX delete-buffer 2>/dev/null; do :; done
}

in_mode()
{
	[ "$($TMUX display-message -p -t "$1" '#{pane_in_mode}')" = 1 ]
}

# Run the left pane's program again and wait for it to draw.
left()
{
	$TMUX respawn-pane -k -t "$LEFT" "$1" || exit 1
	wait_for "\$TMUX capture-pane -p -t '$LEFT' | grep -q '$2'" ||
	    fail "the left pane did not draw $2"
}

# drag NAME EXPECTED X Y [X Y]...: press in the left pane at the first
# point, move through the rest, release at the last and check the copy.
drag()
{
	name=$1 expected=$2
	shift 2
	$TMUX select-pane -t "$LEFT"
	clear_buffers
	mouse 0 "$1" "$2" M
	shift 2
	while [ $# -gt 2 ]; do
		mouse 32 "$1" "$2" M
		shift 2
	done
	mouse 32 "$1" "$2" M
	mouse 0 "$1" "$2" m
	wait_for "! in_mode '$LEFT'" ||
	    fail "$name: the pane stayed in copy mode"
	buffer=$($TMUX show-buffer 2>/dev/null)
	[ "$buffer" = "$expected" ] ||
	    fail "$name: copied '$buffer', not '$expected'"
}

TWO="alpha beta gamma
second line"
drag divider "$TWO" 1 1 4 1 8 2 "$DIVIDER" 2
drag other "$TWO" 1 1 4 1 8 2 "$OTHER" 2
drag status "$TWO" 1 1 4 1 8 2 10 "$STATUS"
# Only one motion, already past the edge.
drag "one motion" "$TWO" 1 1 "$DIVIDER" 2
drag "one motion to the other pane" "$TWO" 1 1 "$OTHER" 2

# A status line two rows tall at the top. Its second row is above the
# pane's first row, not on it.
$TMUX set -g status 2
$TMUX set -g status-position top
wait_for "\$TMUX2 capture-pane -p -t '$OUTER' | sed -n 4p | grep -q second" ||
    fail "the pane did not move under the status line"
drag "top status" "pha beta gamma
sec" 4 4 3 2
$TMUX set -g status on
$TMUX set -g status-position bottom

# A window taller than the client. The status line below it is past the
# last row the client shows, not the row after it.
$TMUX set -g window-size manual
$TMUX resize-window -t s -x 60 -y 30
LINES=
i=0
while [ "$i" -lt 13 ]; do
	LINES="$LINES l$i"
	i=$((i + 1))
done
left "printf '\\033[?25l'; printf '%s\\n'$LINES; exec sleep 100" l12
drag "tall window" "$(printf '%s\n' $LINES | sed '12q')" 1 1 4 "$STATUS"
$TMUX set -g window-size latest
$TMUX resize-window -t s -A
left "$TEXT" second

# An application with mouse reporting gets its drag's release, clamped to
# its own edge.
$TMUX bind -n MouseDragEnd1Pane send-keys -M
left "stty raw -echo; printf 'READY\\033[?1002h\\033[?1006h'; exec cat >$OUT" READY
$TMUX select-pane -t "$LEFT"
mouse 0 2 2 M
mouse 32 6 2 M
mouse 32 "$OTHER" 2 M
mouse 0 "$OTHER" 2 m
wait_for "grep -q '<0;$WIDTH;2m' '$OUT'" ||
    fail "the application got no clamped release: $(cat -v "$OUT")"
$TMUX unbind -n MouseDragEnd1Pane

# A drag whose pane closes ends with it: the rest of the gesture does not
# start a drag in the pane under the pointer, and the next drag works.
left "$TEXT" second
RIGHT=$($TMUX display-message -p -t '{right}' '#{pane_id}')
$TMUX respawn-pane -k -t "$RIGHT" \
    "printf 'right side\\n'; exec sleep 100" || exit 1
$TMUX select-pane -t "$LEFT"
clear_buffers
mouse 0 1 1 M
mouse 32 4 1 M
wait_for "in_mode '$LEFT'" || fail "the drag did not start copy mode"
$TMUX kill-pane -t "$LEFT"
wait_for "[ \"\$(\$TMUX display-message -p -t '$RIGHT' '#{pane_width}')\" = 60 ]" ||
    fail "the right pane did not take the window"
mouse 32 6 2 M
mouse 0 6 2 m
mouse 0 1 1 M
mouse 32 6 1 M
mouse 0 6 1 m
wait_for '[ "$($TMUX show-buffer 2>/dev/null)" = right ]' ||
    fail "a drag after the closed one copied '$($TMUX show-buffer 2>/dev/null)'"
# The next drag has been handled, so the closed one's events were too. A
# drag it started in the survivor would have copied a buffer of its own.
buffers=$($TMUX list-buffers -F '#{buffer_sample}')
[ "$buffers" = right ] ||
    fail "the closed pane's drag copied something: $buffers"

exit 0
