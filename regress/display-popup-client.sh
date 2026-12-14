#!/bin/sh

# A display-popup belongs to its target client, not its shared window.
PATH=/bin:/usr/bin
TERM=screen
LC_ALL=C
export PATH TERM LC_ALL

TEST_TMUX=${TEST_TMUX:-$(cd .. && pwd)/tmux}
DIR=$(mktemp -d) || exit 1
WAITER_A=
WAITER_B=

inner() { "$TEST_TMUX" -S "$DIR/inner" -f/dev/null "$@"; }
outer() { "$TEST_TMUX" -S "$DIR/outer" -f/dev/null "$@"; }

trap '
	"$TEST_TMUX" -N -S "$DIR/outer" kill-server 2>/dev/null
	"$TEST_TMUX" -N -S "$DIR/inner" kill-server 2>/dev/null
	for waiter in "$WAITER_A" "$WAITER_B"; do
		[ -n "$waiter" ] || continue
		kill "$waiter" 2>/dev/null
		wait "$waiter" 2>/dev/null
	done
	rm -rf "$DIR"
' EXIT
trap 'exit 1' 1 2 15

fail()
{
	printf '%s FAIL: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2
	for view in a: b:; do
		printf '%s\n' "Client $view" >&2
		outer capture-pane -p -t "$view" >&2 2>/dev/null
	done
	for view in a b; do
		[ ! -s "$DIR/wait.$view.err" ] || cat "$DIR/wait.$view.err" >&2
	done
	exit 1
}

wait_for_screen()
{
	n=0
	until outer capture-pane -p -t "$1" >"$DIR/screen" &&
	    grep -Fq "$2" "$DIR/screen"; do
		[ "$n" -lt 50 ] || return 1
		n=$((n + 1))
		sleep 0.1
	done
}

open_popup()
{
	popup_view=$1 popup_label=$2
	shift 2
	# Leave room to detect either popup leaking onto the other screen.
	case $popup_view in a) popup_tty=$A x=0 ;; b) popup_tty=$B x=40 ;; esac
	[ "$#" -ne 0 ] || set -- -x "$x" -y 8
	# Use a separate command queue from the terminal clients. The next command
	# prints only when display-popup has stopped waiting.
	(
		exec "$TEST_TMUX" -N -S "$DIR/inner" -f/dev/null display-popup \
		    -c "$popup_tty" -t "$BODY" -w 32 -h 8 -E "$@" \
		    /bin/sh "$DIR/reader" "$popup_label" \; display-message -p settled
	) >"$DIR/wait.$popup_view.out" 2>"$DIR/wait.$popup_view.err" &
	case $popup_view in a) WAITER_A=$! ;; b) WAITER_B=$! ;; esac
	wait_for_screen "$popup_view:" "$popup_label-READY" || fail "$popup_view did not render $popup_label"
	check_pending "$popup_view" "$!" "while $popup_label was open"
}

check_pending()
{
	if [ -s "$DIR/wait.$1.out" ] || ! kill -0 "$2" 2>/dev/null; then
		fail "$1's popup waiter settled $3"
	fi
}

wait_for_popup()
{
	case $1 in a) waiter=$WAITER_A ;; b) waiter=$WAITER_B ;; esac
	n=0
	while kill -0 "$waiter" 2>/dev/null; do
		[ "$n" -lt 50 ] || fail "$2 did not release $1's waiter"
		n=$((n + 1))
		sleep 0.1
	done
	rc=0
	wait "$waiter" || rc=$?
	case $1 in a) WAITER_A= ;; b) WAITER_B= ;; esac
	grep -qx settled "$DIR/wait.$1.out" || fail "$1's queue did not continue after $2 (exit $rc)"
	[ "$rc" -eq 129 ] || fail "$1's queue settled after $2 but exited $rc, expected 129 (128+SIGHUP)"
}

check_popup_formats()
{
	formats=$(inner display-message -p -c "$1" -t "$BODY" \
	    '#{client_popup_supported}|#{client_popup_pane}|#{window_modal_pane}') || exit 1
	if [ "$2" = any ]; then
		popup_id=${formats#1|}
		popup_id=${popup_id%|*}
		printf '%s\n' "$popup_id" | grep -Eq '^%[0-9]+$' || fail "$1 has no popup pane ID: $formats"
		set -- "$1" "$popup_id" "$3"
	fi
	[ "$formats" = "1|$2|$3" ] || fail "$1 popup formats: got '$formats', expected '1|$2|$3'"
}

check_views()
{
	clients=$(inner list-clients -F '#{client_tty} #{client_session} #{window_id}') || exit 1
	if [ "$A" = "$B" ] || [ -z "$A" ] || [ -z "$B" ] ||
	    ! printf '%s\n' "$clients" | grep -Fxq "$A $1 $2" ||
	    ! printf '%s\n' "$clients" | grep -Fxq "$B shared $WINDOW"; then
		fail "expected $A on $1 $2 and $B on shared $WINDOW; got: $clients"
	fi
}

type_key()
{
	outer send-keys -t "$1:" "$3" Enter || exit 1
	wait_for_screen "$1:" "$2-KEY:<$3>" || fail "$1 did not render $2-KEY:<$3>"
}

screen_position()
{
	awk -v marker="$1" 'col = index($0, marker) { printf "%d,%d\n", NR, col; exit }' "$DIR/screen"
}

resize_owner()
{
	outer resize-window -t a: -x "$1" -y "$2" || fail "could not resize A's terminal"
	n=0
	while :; do
		size=$(inner display-message -p -c "$A" '#{client_width}x#{client_height}') || exit 1
		[ "$size" = "${1}x${2}" ] && break
		[ "$n" -lt 50 ] || fail "A's TTY stayed at $size; expected ${1}x${2}"
		n=$((n + 1))
		sleep 0.1
	done
	size=$(inner display-message -p -c "$B" '#{client_width}x#{client_height}') || exit 1
	[ "$size" = 80x24 ] || fail "resizing A changed B's TTY to $size"
}

check_popup_and_body()
{
	outer send-keys -t a: "a-$1" Enter || exit 1
	wait_for_screen a: "POPUP-ONE-KEY:<a-$1>" || fail "A's popup stopped responding after $1"
	inner refresh-client -t "$B" || exit 1
	outer send-keys -t b: "b-$1" Enter || exit 1
	wait_for_screen b: "BODY-KEY:<b-$1>" || fail "B's body stopped responding after $1"
	grep -Fq 'POPUP-ONE' "$DIR/screen" && fail "B rendered A's popup after $1"
	check_pending a "$WAITER_A" "after $1"
}

cat >"$DIR/reader" <<'EOF' || exit 1
stty -echo || exit 1
printf '%s-READY\r\n' "$1"
while IFS= read -r key; do
	case $key in viewport-*) printf '\0337\033[7;21H%s\0338' "$key"; continue ;; esac
	printf '%s-KEY:<%s>\r\n' "$1" "$key"
done
EOF

BODY=$(inner new-session -d -s shared -x 80 -y 24 -PF '#{pane_id}' \
    /bin/sh "$DIR/reader" BODY) || exit 1
inner set -g status off \; set -g window-size manual || exit 1
WINDOW=$(inner display-message -p -t "$BODY" '#{window_id}') || exit 1

# Each outer pane is the actual terminal of one attached inner client.
for view in a b; do
	outer new-session -d -s "$view" -x 80 -y 24 /bin/sh -c \
	    'unset TMUX TMUX_PANE; exec "$@"' sh "$TEST_TMUX" \
	    -N -S "$DIR/inner" -f/dev/null attach-session -t shared || exit 1
	outer set -t "$view" status off || exit 1
	wait_for_screen "$view:" 'BODY-READY' || fail "$view did not render the shared pane"
done
A=$(outer display-message -p -t a: '#{pane_tty}') || exit 1
B=$(outer display-message -p -t b: '#{pane_tty}') || exit 1
check_views shared "$WINDOW"

open_popup a POPUP-ONE
outer send-keys -t a: a Enter || exit 1
wait_for_screen a: 'POPUP-ONE-KEY:<a>' || fail "A's key did not reach its popup"

# Redraw B after opening the popup. B must display new output from the body
# underneath the popup's rectangle, driven by a key typed through B's PTY.
inner refresh-client -t "$B" || exit 1
outer send-keys -t b: b Enter || exit 1
if ! wait_for_screen b: 'BODY-KEY:<b>'; then
	if grep -Fq 'POPUP-ONE-READY' "$DIR/screen"; then
		fail "B rendered A's popup and did not render its own body key"
	fi
	fail "B did not render its own body key while A's popup was open"
fi
grep -Fq 'POPUP-ONE-READY' "$DIR/screen" && fail "B rendered A's popup"
grep -Fq 'BODY-KEY:<a>' "$DIR/screen" && fail "A's popup key leaked to the body"
[ ! -s "$DIR/wait.a.out" ] || fail "waiter settled before popup close"

resize_owner 28 6
check_popup_and_body shrink
resize_owner 80 24
check_popup_and_body grow

inner display-popup -C -c "$B" -t "$BODY" || fail "nonowner close command failed"
check_popup_and_body nonowner

inner display-popup -C -c "$A" -t "$BODY" || exit 1
wait_for_popup a 'closing the popup'
check_popup_formats "$A" '' ''
check_popup_formats "$B" '' ''

open_popup a POPUP-A
check_popup_formats "$A" any ''
POPUP_A=$popup_id
check_popup_formats "$B" '' ''
open_popup b POPUP-B
check_popup_formats "$B" any ''
POPUP_B=$popup_id
[ "$POPUP_A" != "$POPUP_B" ] || fail "Both TTYs reported the same popup pane $POPUP_A"
check_popup_formats "$A" "$POPUP_A" ''
type_key a POPUP-A a-both
type_key b POPUP-B b-both
grep -Eq 'POPUP-A|<a-both>' "$DIR/screen" && fail "A's popup output leaked onto B's TTY"
outer capture-pane -p -t a: >"$DIR/screen" || exit 1
grep -Fq 'POPUP-A-KEY:<a-both>' "$DIR/screen" || fail "B's key displaced A's popup output"
grep -Eq 'POPUP-B|<b-both>' "$DIR/screen" && fail "B's popup output leaked onto A's TTY"
check_pending a "$WAITER_A" 'before closing A'
inner display-popup -C -c "$A" -t "$BODY" || exit 1
wait_for_popup a 'closing A while both popups were open'
check_popup_formats "$A" '' ''
check_popup_formats "$B" "$POPUP_B" ''
type_key a BODY a-close
grep -Fq 'POPUP-B' "$DIR/screen" && fail "A rendered B's popup after closing its own"
type_key b POPUP-B b-close
check_pending b "$WAITER_B" 'after closing A'

# Overlap B's popup to test which pane is drawn on top.
MODAL=$(inner new-pane -OPF '#{pane_id}' -t "$BODY" -x 32 -y 8 -X 40 -Y 0 \
    /bin/sh "$DIR/reader" MODAL) || fail "could not create the shared modal"
modal_view=$(inner display-message -p -t "$BODY" '#{window_id}:#{window_modal_pane}') || exit 1
[ "$modal_view" = "$WINDOW:$MODAL" ] || fail "expected modal $MODAL in $WINDOW; got $modal_view"
wait_for_screen a: MODAL-READY || fail "A did not render the shared modal"
inner display-popup -E -c "$A" -t "$BODY" /bin/false || fail "popup ran with a shared modal already open"
check_popup_formats "$A" '' "$MODAL"
check_popup_formats "$B" "$POPUP_B" "$MODAL"
type_key a MODAL a-modal
grep -Fq 'POPUP-B' "$DIR/screen" && fail "A rendered B's popup over the shared modal"
type_key b POPUP-B b-modal
grep -Fq 'MODAL-' "$DIR/screen" && fail "shared modal rendered over B's popup"
check_pending b "$WAITER_B" 'with the shared modal open'
inner kill-pane -t "$MODAL" || exit 1

# Grouped sessions share the actual windows but select them independently.
inner new-session -d -s grouped -t shared || exit 1
OTHER=$(inner new-window -dPF '#{window_id}' -t grouped: \
    /bin/sh "$DIR/reader" OTHER) || exit 1
inner switch-client -c "$A" -t grouped || exit 1
check_views grouped "$WINDOW"
open_popup a POPUP-WINDOW
inner select-window -t "grouped:$OTHER" || exit 1
check_views grouped "$OTHER"
wait_for_popup a 'changing the selected window in A'

rc=0
off_window_error=$(inner display-popup -c "$A" -t "$BODY" -E /bin/true 2>&1) || rc=$?
[ "$rc" -eq 1 ] || fail "off-window popup for $BODY exited $rc, expected 1: $off_window_error"
case $off_window_error in
*"current window: $BODY") ;;
*) fail "off-window popup did not name $BODY as mismatched: $off_window_error" ;;
esac

# Set the command queue's current window without moving B out of it.
inner switch-client -E -c "$B" -t "shared:$WINDOW" \; \
    display-popup -c "$A" -E /usr/bin/touch "$DIR/owner-popup-ran" ||
	fail "could not open A's popup without -t"
[ -f "$DIR/owner-popup-ran" ] || fail "A's popup without -t returned without running"

type_key a OTHER a-window
grep -Fq 'POPUP-WINDOW' "$DIR/screen" && fail "A kept its popup in the other window"
type_key b POPUP-B b-window
check_pending b "$WAITER_B" 'after A changed windows'

inner select-window -t "grouped:$WINDOW" || exit 1
check_views grouped "$WINDOW"
open_popup a POPUP-SESSION
inner switch-client -c "$A" -t shared || exit 1
check_views shared "$WINDOW"
wait_for_popup a 'changing the session in A on the same window'
type_key a BODY a-session
grep -Fq 'POPUP-SESSION' "$DIR/screen" && fail "A kept its popup after switching sessions"
type_key b POPUP-B b-session
check_pending b "$WAITER_B" 'after A switched sessions'
inner display-popup -C -c "$B" -t "$BODY" || exit 1
wait_for_popup b 'closing B after A switched views'
check_popup_formats "$B" '' ''

resize_owner 40 12
inner refresh-client -t "$A" -R 20 \; refresh-client -t "$A" -D 6 || exit 1
viewport_fmt='#{window_width}x#{window_height} #{window_offset_x},#{window_offset_y}'
before=$(inner display-message -p -c "$A" -t "$BODY" "$viewport_fmt") || exit 1
[ "$before" = '80x24 20,6' ] || fail "wrong viewport before opening: $before"
outer send-keys -t b: viewport-before Enter || exit 1
wait_for_screen a: viewport-before || fail "A did not render the panned body"
[ "$(screen_position viewport-before)" = 1,1 ] || fail "A's panned body did not start at 1,1"

# The fork's -x is the window column; -y is the popup bottom in the window.
open_popup a PANNED -x 24 -y 16
opened=$(inner display-message -p -c "$A" -t "$BODY" "$viewport_fmt") || exit 1
body_at=$(screen_position viewport-before) popup_at=$(screen_position PANNED-READY)
outer send-keys -t b: viewport-opened Enter || exit 1
wait_for_screen b: viewport-opened || fail "B stopped rendering the body with A panned"
[ "$(screen_position viewport-opened)" = 7,21 ] || fail "B's viewport moved with A's"
grep -Fq PANNED-READY "$DIR/screen" && fail "B rendered A's panned popup"

inner display-popup -C -c "$A" -t "$BODY" || exit 1
wait_for_popup a 'closing the panned popup'
closed=$(inner display-message -p -c "$A" -t "$BODY" "$viewport_fmt") || exit 1
outer send-keys -t a: viewport-closed Enter || exit 1
wait_for_screen a: viewport-closed || fail "A did not render body input after closing its panned popup"
[ "$closed:$(screen_position viewport-closed)" = "$before:1,1" ] ||
	fail "wrong viewport after closing: $closed (before $before)"
grep -Fq PANNED-READY "$DIR/screen" && fail "A still rendered its closed panned popup"
resize_owner 80 24

open_popup a POPUP-TWO
inner detach-client -t "$A" || exit 1
wait_for_popup a 'detaching the owner'
outer send-keys -t b: c Enter || exit 1
wait_for_screen b: 'BODY-KEY:<c>' || fail "B stopped receiving body output after A detached"
grep -Fq 'POPUP-TWO-READY' "$DIR/screen" && fail "B still rendered A's popup after detach"

# Report the saved opening frame after verifying the original detach case.
[ "$opened:$body_at:$popup_at" = "$before:1,1:4,6" ] ||
	fail "A's panned popup: before $before, open $opened, closed $closed; open body at ${body_at:-hidden}, popup at ${popup_at:-hidden} (expected 1,1 and 4,6)"
exit 0
