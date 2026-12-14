#!/bin/sh

[ -n "$TMUX_REGRESS_ROOT" ] || exec python3 "$(dirname "$0")/run-regress.py" "$0"

PATH=/bin:/usr/bin
TERM=screen
LC_ALL=C
export PATH TERM LC_ALL

inner() { "$TEST_TMUX" -Lpopup-drag-inner -f/dev/null "$@"; }
outer() { "$TEST_TMUX" -Lpopup-drag-outer -f/dev/null "$@"; }

fail()
{
	printf '%s\n' "$*" >&2
	exit 1
}

mouse()
{
	sequence=$(printf '\033[<%s;%s;%s' "$1" "$2" "$3")
	outer send-keys -t owner: -l "$sequence" || exit 1
}

expect_frame()
{
	n=0
	while :; do
		frame=$(inner display-message -p -t "$popup" \
		    '#{pane_x},#{pane_y} #{pane_width}x#{pane_height}') || exit 1
		[ "$frame" = "$2" ] && return
		[ "$n" -lt 50 ] || fail "$1: expected $2, got $frame"
		n=$((n + 1))
		sleep 0.1
	done
}

expect_screen()
{
	n=0
	until outer capture-pane -p -t owner: | grep -Fq "$1"; do
		[ "$n" -lt 50 ] || fail "owner terminal did not render $1"
		n=$((n + 1))
		sleep 0.1
	done
}

inner new-session -d -s body -x 80 -y 24 'exec sleep 100' || exit 1
inner set -g status off \; set -g mouse on \; set -g window-size manual \; \
    set -g pane-scrollbars on \; set -g pane-scrollbars-style 'width=2,pad=1' || exit 1
outer new-session -d -s owner -x 40 -y 12 "$TEST_TMUX" -N -Lpopup-drag-inner \
    -f/dev/null attach-session -t body || exit 1
outer set -g status off || exit 1

n=0
until owner=$(inner list-clients -F '#{client_tty} #{client_width}x#{client_height}') &&
    [ "${owner#* }" = 40x12 ]; do
	[ "$n" -lt 50 ] || fail "owner failed to attach at 40x12: $owner"
	n=$((n + 1))
	sleep 0.1
done
owner=${owner% *}
inner refresh-client -t "$owner" -R 20 \; refresh-client -t "$owner" -D 6 || exit 1
view=$(inner display-message -p -c "$owner" '#{window_offset_x},#{window_offset_y}') || exit 1
[ "$view" = 20,6 ] || fail "expected viewport offset 20,6, got $view"

for side in right left; do
	inner set -g pane-scrollbars-position "$side" || exit 1
	inner run-shell -b -C "display-popup -c $owner -x 0 -y 8 -w 24 -h 8 -E /bin/sh -c 'printf READY-$side; exec sleep 100'" || exit 1
	expect_screen "READY-$side"
	popup=$(inner display-message -p -c "$owner" '#{client_popup_pane}') || exit 1
	[ -n "$popup" ] || fail "$side: owner has no popup pane"
	if [ "$side" = right ]; then
		expect_frame 'clamped popup with right scrollbar' '21,7 19x6'
		# Right border is at terminal column 24, beyond the reserved strip.
		mouse 0 24 4M
		mouse 32 22 4M
		expect_frame 'first leftward drag of right border' '21,7 17x6'
		mouse 32 20 4M
		expect_frame 'second leftward drag of right border' '21,7 15x6'
		mouse 32 18 4M
		expect_frame 'continued right-border drag across scrollbar' '21,7 13x6'
		mouse 0 18 4m
	else
		expect_frame 'clamped popup with left scrollbar' '24,7 19x6'
		# Grab the cell beside the top-left corner; it must keep its offset.
		mouse 0 2 1M
		mouse 32 4 2M
		expect_frame 'first top-left corner drag' '26,8 17x5'
		mouse 32 6 3M
		expect_frame 'second top-left corner drag' '28,9 15x4'
		mouse 0 6 3m
		mouse 0 12 3M
		mouse 32 15 5M
		expect_frame 'top border move' '31,11 15x4'
		mouse 32 26 5M
		expect_frame 'top border move before right clamp' '42,11 15x4'
		mouse 32 40 5M
		expect_frame 'top border move clamped at right edge' '44,11 15x4'
		mouse 32 37 5M
		expect_frame 'top border move reverses without resizing' '41,11 15x4'
		mouse 0 37 5m

		inner set -t body status-position bottom \; set -t body status-right DRAG-STATUS \; \
		    set -t body status on || exit 1
		expect_screen DRAG-STATUS
		mouse 0 27 5M
		mouse 32 29 5M
		expect_frame 'moving before release over status' '43,11 15x4'
		mouse 0 29 12m
		mouse 0 29 12M
		mouse 32 27 6M
		# Echo through the same PTY to confirm the re-entry motion was processed.
		outer send-keys -t owner: Enter \; send-keys -t owner: -l REENTRY || exit 1
		expect_screen REENTRY
		expect_frame 'status-row re-entry must not continue the old drag' '43,11 15x4'
		mouse 0 27 6m
	fi
	inner display-popup -C -c "$owner" || exit 1
done
