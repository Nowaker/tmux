#!/bin/sh

# A mouse click on a display-popup reaches the program inside it while the
# display-popup command is still waiting for that program. The popup is a
# modal floating pane capturing all keys; its waiting command holds the
# command queue, so a click queued there never arrived (GitHub issue 5719,
# fixed upstream in 26fcd377).

PATH=/bin:/usr/bin
TERM=screen

[ -z "$TEST_TMUX" ] && TEST_TMUX=$(readlink -f ../tmux)
TMUX="$TEST_TMUX -LtestA$$ -f/dev/null"
TMUX2="$TEST_TMUX -LtestB$$ -f/dev/null"
OUT=$(mktemp)

cleanup()
{
	$TMUX kill-server 2>/dev/null
	$TMUX2 kill-server 2>/dev/null
	rm -f "$OUT"
}
trap cleanup 0 1 15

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

cleanup
: >"$OUT"

$TMUX new-session -d -s s -x 80 -y 24 'cat' || exit 1
$TMUX set -g mouse on
$TMUX bind P display-popup -w 30 -h 6 -E \
	"stty raw -echo; printf 'READY\\033[?1000h\\033[?1006h'; exec cat >$OUT"
$TMUX2 new-session -d -x 80 -y 25 "$TMUX attach -t s" || exit 1
$TMUX2 set -g status off
OUTER=$($TMUX2 list-panes -F '#{pane_id}' | head -1)
wait_for '[ -n "$($TMUX list-clients)" ]' || { echo "FAIL: no client" >&2; exit 1; }

$TMUX2 send-keys -t "$OUTER" C-b P
wait_for '$TMUX2 capture-pane -p -t "$OUTER" | grep -q READY' || {
	echo "FAIL: popup did not open" >&2
	exit 1
}

# A key, then a press and release inside the popup.
$TMUX2 send-keys -t "$OUTER" -l 'z'
wait_for 'grep -q z "$OUT"' || { echo "FAIL: the popup program got no keys" >&2; exit 1; }
# SGR coordinates are 1-based; aim at the popup's second content cell.
POS=$($TMUX list-panes -F '#{?pane_floating_flag,#{pane_left} #{pane_top},}' | grep .)
X=$((${POS% *} + 2))
Y=$((${POS#* } + 2))
$TMUX2 send-keys -t "$OUTER" -l "$(printf '\033[<0;%s;%sM\033[<0;%s;%sm' $X $Y $X $Y)"
if ! wait_for 'grep -q "<0;" "$OUT"'; then
	echo "FAIL: the popup program got keys but no mouse input: $(cat -v "$OUT")" >&2
	exit 1
fi
exit 0
