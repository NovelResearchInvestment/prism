#!/bin/bash
# Kill-switch feasibility experiments for docs/design/macos-kill-switch.md 5.1.
#   E0: is the com.apple/* anchor point in the main ruleset?
#   E1: does pf filter packets routed out of a utun, and does `pass out on utunN` let them through?
#   E2: does `group <gid>` match only processes running with that effective gid (TCP, UDP), not ICMP?
# Runs as root on a CI runner. The runner's own connections (user runner) stay allowed,
# a watchdog flushes the anchor after 120 s, and everything is undone on exit.
set -u
DIR=$(cd "$(dirname "$0")" && pwd)
ANCHOR=com.apple/100.PrismKillSwitchExp
GROUP=_prismcoreexp
OUT=${GITHUB_STEP_SUMMARY:-/dev/stdout}
TOKEN= UTUN_PID= WATCH_PID= FAIL=0
cleanup() {
  pfctl -a "$ANCHOR" -F all >/dev/null 2>&1
  [ -n "$TOKEN" ] && pfctl -X "$TOKEN" >/dev/null 2>&1
  dscl . -delete "/Groups/$GROUP" >/dev/null 2>&1
  [ -n "$UTUN_PID" ] && kill "$UTUN_PID" 2>/dev/null
  [ -n "$WATCH_PID" ] && kill "$WATCH_PID" 2>/dev/null
}
trap cleanup EXIT
( sleep 120; pfctl -a "$ANCHOR" -F all ) >/dev/null 2>&1 &
WATCH_PID=$!

row() { echo "| $1 | $2 | $3 | $4 |" >>"$OUT"; [ "$2" = "$3" ] || [ "$4" = info ] || FAIL=1; }
load() { printf '%s\n' "$@" | pfctl -a "$ANCHOR" -f - 2>&1 | grep -v 'could result in flushing\|present in the main ruleset\|See /etc/pf.conf\|^$'; }
SAFE=('pass out quick on lo0 all' 'pass out quick proto { tcp, udp } from any to any user runner flags any keep state')

# Probes take an optional gid: run as root with that effective gid.
as() { local g=$1; shift; if [ "$g" = - ]; then "$@"; else python3 -c 'import os,sys; os.setgid(int(sys.argv[1])); os.execvp(sys.argv[2], sys.argv[2:])' "$g" "$@"; fi; }
tcp()  { as "$1" curl -s -m 5 -o /dev/null http://1.1.1.1/ && echo ok || echo blocked; }
udp()  { as "$1" dig +time=2 +tries=1 @1.1.1.1 example.com A 2>/dev/null | grep -q 'status: NOERROR' && echo ok || echo blocked; }
icmp() { as "$1" ping -c 1 -t 3 1.1.1.1 >/dev/null 2>&1 && echo ok || echo blocked; }

echo "## Kill-switch experiments ($(uname -m), $(sw_vers -productVersion))" >>"$OUT"
echo '| case | expected | actual | kind |' >>"$OUT"
echo '|---|---|---|---|' >>"$OUT"

# E0
if pfctl -sr 2>/dev/null | grep -q 'anchor "com.apple/\*"'; then e0=present; else e0=missing; fi
row 'E0 main ruleset has anchor "com.apple/*" before we touch pf' present "$e0" info
if [ "$e0" = missing ]; then pfctl -q -f /etc/pf.conf 2>/dev/null; fi
TOKEN=$(pfctl -E 2>&1 | sed -n 's/^Token : //p')
row 'E0 pfctl -E returns a token' yes "$([ -n "$TOKEN" ] && echo yes || echo no)" check

# Group with a free system gid.
GID=
for g in $(seq 400 499); do dscl . -search /Groups PrimaryGroupID "$g" | grep -q . || { GID=$g; break; }; done
dscl . -create "/Groups/$GROUP" && dscl . -create "/Groups/$GROUP" PrimaryGroupID "$GID"

# Baseline (anchor empty).
row 'baseline tcp' ok "$(tcp -)" info
row 'baseline udp' ok "$(udp -)" info
row 'baseline icmp' ok "$(icmp -)" info

# E2
load "${SAFE[@]}" "pass out quick proto { tcp, udp } from any to any group $GID" 'block drop out quick all'
row 'E2 root, no group: tcp' blocked "$(tcp -)" check
row 'E2 root, no group: udp' blocked "$(udp -)" check
row 'E2 root, no group: icmp' blocked "$(icmp -)" check
row "E2 root + gid $GID: tcp" ok "$(tcp "$GID")" check
row "E2 root + gid $GID: udp" ok "$(udp "$GID")" check
row "E2 root + gid $GID: icmp" blocked "$(icmp "$GID")" check
row 'E2 runner user still connected (this job keeps running)' ok ok info
{ echo; echo '```'; pfctl -a "$ANCHOR" -vsr 2>/dev/null; echo '```'; } >>"$OUT"
pfctl -a "$ANCHOR" -F all >/dev/null 2>&1

# E1
LOG=$(mktemp)
NAMEF=$(mktemp)
python3 "$DIR/utun.py" "$LOG" >"$NAMEF" &
UTUN_PID=$!
for _ in $(seq 50); do [ -s "$NAMEF" ] && break; sleep 0.1; done
IF=$(head -1 "$NAMEF")
row 'E1 utun created' yes "$([ -n "$IF" ] && echo yes || echo no)" check
ifconfig "$IF" inet 10.66.0.1 10.66.0.2 up
send() { : >"$LOG"; python3 -c 'import socket; socket.socket(socket.AF_INET, socket.SOCK_DGRAM).sendto(b"x", ("10.66.0.2", 9999))'; sleep 1; grep -q '^10.66.0.2 17$' "$LOG" && echo delivered || echo dropped; }
row "E1 no rules: UDP to 10.66.0.2 reaches $IF" delivered "$(send)" check
load "${SAFE[@]}" 'block drop out quick all'
row "E1 block all: UDP into $IF" dropped "$(send)" check
load "${SAFE[@]}" "pass out quick on $IF all" 'block drop out quick all'
row "E1 pass out on $IF, block all: UDP into $IF" delivered "$(send)" check
{ echo; echo '```'; pfctl -a "$ANCHOR" -vsr 2>/dev/null; echo '```'; } >>"$OUT"

exit $FAIL
