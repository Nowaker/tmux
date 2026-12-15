#!/bin/sh

# A cluster widened by a combining character (VS16, a skin tone modifier, a
# regional indicator) whose right half is hidden by a floating pane, a popup
# or a menu must still leave the cursor after both of its columns. The
# combine path used to return before moving the cursor when the widened cell
# was partly obscured, so the next character landed on the cluster's padding
# half, erased the cluster and pulled the rest of the line one column left.

PATH=/bin:/usr/bin
TERM=screen
LC_ALL=C.UTF-8
export PATH TERM LC_ALL

[ -z "$TEST_TMUX" ] && TEST_TMUX=$(readlink -f ../tmux)
TMUX="$TEST_TMUX -Lcombine-obscured-$$ -f/dev/null"

DIR=$(mktemp -d) || exit 1
CAPTURE=$DIR/capture

fail()
{
	echo "$*" >&2
	[ -s "$CAPTURE" ] && cat "$CAPTURE" >&2
	exit 1
}

cleanup()
{
	$TMUX kill-server 2>/dev/null
	rm -rf "$DIR"
}
trap cleanup 0 1 15

$TMUX new-session -d -x 30 -y 8 'exec sleep 100' || exit 1
BASE=$($TMUX display-message -p '#{pane_id}')
FLOAT=$($TMUX new-pane -d -PF '#{pane_id}' -x 6 -y 3 -X 10 -Y 2 \
    'exec sleep 100') || exit 1

# The floating pane's left border is the column before its content. Put the
# cluster's base one column further left so only its padding half is hidden.
LEFT=$($TMUX display-message -p -t "$FLOAT" '#{pane_left}')
ROW=$(($($TMUX display-message -p -t "$FLOAT" '#{pane_top}') + 1))
COLUMN=$((LEFT - 1))
PREFIX=$(printf "%$((COLUMN - 1))s" '' | tr ' ' a)

for kind in variation modifier flag; do
	case "$kind" in
	variation)
		combine_seq='\342\234\224\357\270\217'
		text='✔️'
		;;
	modifier)
		combine_seq='\342\230\235\360\237\217\273'
		text='☝🏻'
		;;
	flag)
		combine_seq='\360\237\207\254\360\237\207\247'
		text='🇬🇧'
		;;
	esac

	$TMUX respawn-pane -k -t "$BASE" \
	    "printf '\033[?7l\033[$ROW;1H$PREFIX${combine_seq}XYZ'; exec sleep 100" ||
	    exit 1

	i=0
	while [ "$i" -lt 50 ]; do
		$TMUX capture-pane -p -t "$BASE" -S $((ROW - 1)) -E $((ROW - 1)) \
		    >"$CAPTURE" 2>/dev/null
		grep -q Z "$CAPTURE" && break
		sleep 0.1
		i=$((i + 1))
	done
	[ "$(cat "$CAPTURE")" = "$PREFIX${text}XYZ" ] ||
	    fail "$kind: cluster under the floating pane's border was not kept"
	[ "$($TMUX display-message -p -t "$BASE" '#{cursor_x}')" = \
	    "$((COLUMN + 4))" ] || fail "$kind: cursor is not after XYZ"
done

exit 0
