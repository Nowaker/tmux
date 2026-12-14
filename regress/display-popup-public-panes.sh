#!/bin/sh

PATH=/bin:/usr/bin
TERM=screen
LC_ALL=C
export PATH TERM LC_ALL

TEST_TMUX=${TEST_TMUX:-$(cd .. && pwd)/tmux}
DIR=$(mktemp -d) || exit 1

inner() { "$TEST_TMUX" -S "$DIR/inner" -f/dev/null "$@"; }
outer() { "$TEST_TMUX" -S "$DIR/outer" -f/dev/null "$@"; }

trap '
	inner -N kill-server 2>/dev/null
	outer -N kill-server 2>/dev/null
	rm -rf "$DIR"
' EXIT
trap 'exit 1' 1 2 15

fail() { printf '%s\n' "$*" >&2; exit 1; }
check() { "$@" || fail "command failed: $*"; }
fmt() { inner -N display-message -p -t "$1" "$2"; }

wait_screen()
{
	i=0
	until outer -N capture-pane -p -t "$1" >"$DIR/screen" &&
	    grep -Fq "$2" "$DIR/screen"; do
		[ "$i" -lt 50 ] || fail "$1 did not render $2"
		i=$((i + 1))
		sleep 0.1
	done
}

body=$(inner new-session -d -s shared -x 80 -y 24 -PF '#{pane_id}' \
    'printf "BODY-READY\033[3;2HUNDER-POPUP\n"; exec cat') || exit 1
check inner set -g status off
check inner set -gw pane-base-index 5
back=$(inner new-pane -dPF '#{pane_id}' -t "$body" -x 25 -y 6 -X 2 -Y 12 \
    'cat') || exit 1
for view in a b; do
	check outer new-session -d -s "$view" -x 80 -y 24 /bin/sh -c \
	    'unset TMUX TMUX_PANE; exec "$@"' sh "$TEST_TMUX" \
	    -N -S "$DIR/inner" -f/dev/null attach-session -t shared
	check outer set -t "$view" status off
	wait_screen "$view:" BODY-READY
done
owner=$(outer display-message -p -t a: '#{pane_tty}') || exit 1

inner display-popup -E -c "$owner" -t "$body" -x 0 -y 9 -w 32 -h 8 \
    -T PRIVATE-POPUP 'printf "PRIVATE-READY\n"; exec cat' \; \
    display-message -p settled >"$DIR/wait.out" &
waiter=$!
wait_screen a: PRIVATE-READY
popup=$(inner list-panes -t shared:0 -F '#{pane_id}' \
    -f '#{==:#{pane_title},PRIVATE-POPUP}') || exit 1
[ -n "$popup" ] || fail "list-panes did not enumerate the popup"
front=$(inner new-pane -dPF '#{pane_id}' -t "$body" -x 25 -y 6 -X 46 -Y 9 \
    'cat') || exit 1

[ "$(fmt "$front" '#{pane_index}')" = 7 ] || fail "private popup changed pane_index"
[ "$(fmt shared:0.7 '#{pane_id}')" = "$front" ] || fail "numeric target did not resolve public pane 7"
[ "$(fmt shared:0.+2 '#{pane_id}')" = "$front" ] || fail "next pane did not skip the private popup"
[ "$(fmt shared:0.-2 '#{pane_id}')" = "$back" ] || fail "previous pane did not skip the private popup"
[ -z "$(fmt "$popup" '#{pane_index}')" ] || fail "private popup has a public pane index"

layout=$(fmt shared:0 '#{window_layout}') || exit 1
case "$layout" in
*'"i":7,"z":0,"I":"'"$front"'"'*) ;;
*) fail "layout did not assign the top public float index 7 and z-index 0" ;;
esac
case "$layout" in
*'"i":6,"z":1,"I":"'"$back"'"'*) ;;
*) fail "layout counted the private popup in the lower float's z-index" ;;
esac
check inner move-pane -t "$front" -P backward
[ "$(fmt "$front" '#{pane_z}')" = 1 ] || fail "relative z move stopped at the private popup"
check inner move-pane -t "$back" -z 1
[ "$(fmt "$back" '#{pane_z}')" = 1 ] || fail "move-pane -z counted the private popup"
[ "$(fmt "$front" '#{pane_z}')" = 0 ] || fail "move-pane -z did not raise the other public float"

check inner set -gw display-panes-format 'Public-#{pane_index}'
# Let panes mode zoom the body so real floats do not cover their previews.
check inner display-panes -d 0 -t "$body"
wait_screen b: Public-6
grep -Fq Public-7 "$DIR/screen" || fail "display-panes omitted a public float"
grep -Fq UNDER-POPUP "$DIR/screen" || fail "display-panes covered the body with a private popup"
if grep -Fq PRIVATE-READY "$DIR/screen"; then
	fail "display-panes showed a private popup"
fi
check inner send-keys -t "$body" q
check inner choose-tree -t "$body" -F 'Tree-#{pane_id}'
wait_screen b: "Tree-$front"
if grep -Fq "Tree-$popup" "$DIR/screen"; then
	fail "choose-tree listed a private popup"
fi
check inner send-keys -t "$body" q

if inner kill-pane -a -t "$popup" 2>/dev/null; then
	fail "kill-pane -a accepted a private keep target"
fi
[ "$(fmt shared:0 '#{pane_id}:#{window_panes}')" = "$body:3" ] ||
	fail "bulk rejection did not preserve the public panes and active pane"
check inner kill-pane -a -t "$body"
[ "$(fmt shared:0 '#{pane_id}:#{window_panes}')" = "$body:1" ] ||
	fail "bulk kill with a public keep target did not leave one public pane"
check inner kill-pane -t "$popup"

i=0
while kill -0 "$waiter" 2>/dev/null; do
	[ "$i" -lt 50 ] || fail "explicit popup kill did not release the waiter"
	i=$((i + 1))
	sleep 0.1
done
status=0
wait "$waiter" || status=$?
[ "$status" -eq 129 ] || fail "cancelled popup exited $status, expected 129"
grep -qx settled "$DIR/wait.out" || fail "cancelled popup did not continue the queue"

fallback_body=$(inner new-window -t shared: -n last-fallback -PF '#{pane_id}' \
    'printf "FALLBACK-BODY\n"; exec cat') || exit 1
wait_screen a: FALLBACK-BODY
wait_screen b: FALLBACK-BODY
check inner bind-key Y display-popup -E -w 32 -h 8 \
    'printf "FALLBACK-POPUP\n"; exec cat'
check outer send-keys -t a: C-b Y
wait_screen a: FALLBACK-POPUP
fallback_float=$(inner new-pane -dPF '#{pane_id}' -t "$fallback_body" \
    -x 25 -y 6 -X 46 -Y 9 'cat') || exit 1
[ "$(fmt "$fallback_body" '#{pane_active}:#{window_panes}')" = 1:2 ] ||
	fail "last-pane fixture must start with the body active and two public panes"
last=$(inner list-panes -t shared:last-fallback -F '#{pane_id}' -f '#{pane_last}') || exit 1
[ -z "$last" ] || fail "last-pane fixture already had a last pane: $last"

check inner bind-key L last-pane
check outer send-keys -t b: C-b L
i=0
until [ "$(fmt shared:last-fallback '#{pane_id}')" = "$fallback_float" ]; do
	[ "$i" -lt 50 ] || fail "last-pane from B did not select the detached public float"
	i=$((i + 1))
	sleep 0.1
done
exit 0
