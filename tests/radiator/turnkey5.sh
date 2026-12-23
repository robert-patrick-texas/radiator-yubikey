#!/usr/bin/env bash
#
# turnkey5.sh - Part of the turn-key tests, in a lab of its own, so that it
# runs at the same time as the other turn-key labs. Three fresh Ubuntu
# servers set up as in turnkey.sh, with a YubiKey user and a service
# account; then BGP shut down on purpose: maintenance on West (kept through
# a restart of FRR and through setup.sh), a router shut down in site.toml
# (FRR reloaded, its other sessions kept), and maintenance for the cluster,
# each as the health checks and their service report it (yubikey-health.sh);
# then West started over while etcd is down, in maintenance from the start
# (start_in_maintenance), or in its own maintenance kept through --reset:
# setup.sh stopping when two servers' etcd is down, and waiting when all
# three's is, to join once the others start.
#
# Usage: tests/radiator/turnkey5.sh IMAGE DIR
#   IMAGE  the test image that run.sh builds
#   DIR    the Radiator packages, as for run.sh
#
# The lab is turnkey.sh's (turnkey-lib.sh), with its own names and subnets:
# yk-tk5-* on 172.16.115.0/24 and fd53:115::/64, the device on
# 172.16.116.0/24 and fd53:116::/64. Needs Docker, usable without sudo, and
# network access (apt-get on the servers). KEEP=1 leaves the containers
# running, and the tag of the servers' image. Exits 0 when every check
# passes.

# shellcheck disable=SC2016  # the containers' shells expand the commands given to "on"

set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname -- "$(dirname -- "$here")")
[[ $# -eq 2 && -d $2 ]] || { echo "usage: tests/radiator/turnkey5.sh IMAGE DIR" >&2; exit 2; }
image=$1
# shellcheck disable=SC2034  # for turnkey-lib.sh
rads=$(cd -- "$2" && pwd) LAB=tk5 NET=115
# shellcheck source=tests/radiator/turnkey-lib.sh disable=SC1091
. "$here/turnkey-lib.sh"
lab_start

# east1_primary: after Patroni lost its DCS (and demoted East1, perhaps),
# wait for a primary and two standbys, and move the primary back to East1
# if East2 has it.
east1_primary() {
    local m
    m=$(until_match 90 '^east1=(leader|quorum) east2=(leader|quorum) west=quorum$' members)
    check_match "Patroni: a primary and two standbys again" '^east1=(leader|quorum) east2=(leader|quorum) west=quorum$' "$m"
    if [[ $m == *east2=leader* ]]; then
        on east1 'patronictl -c /etc/patroni/yubikey.yml switchover --candidate east1 --force >/dev/null 2>&1'
    fi
    check "East1 the primary" "east1=leader east2=quorum west=quorum" \
        "$(until_eq 60 "east1=leader east2=quorum west=quorum" members)"
}

# maint NAME ARGS: yubikey-anycast.sh maintenance ARGS on NAME, as
# "EXIT-STATUS OUTPUT".
maint() {
    local out rc
    out=$(on "$1" "/opt/radiator-yubikey/yubikey-anycast.sh maintenance $2 2>&1"); rc=$?
    printf '%s %s\n' "$rc" "$out"
}

# health_bgp NAME [--poll]: the BGP line of the health checks on NAME, run
# as root; with --poll, of its service's answer, polled from NAME itself
# (the checks that need root go through the service's sudo rule).
health_bgp() {
    local args='-f checkmk'
    [[ ${2-} == --poll ]] && args='--poll 127.0.0.1 -f checkmk'
    on "$1" "/opt/radiator-yubikey/yubikey-health.sh $args | grep -F 'yubikey BGP'"
}

# established RTR NAME: how many times RTR's two sessions with server NAME
# came up ("?" for one it doesn't know).
established() {
    on "$1" "for a in ${IP[$2]} ${IP6[$2]}; do vtysh -c \"show bgp neighbors \$a json\" | python3 -c '
import json, sys
print(next(iter(json.load(sys.stdin).values()), {}).get(\"connectionsEstablished\", \"?\"))' 2>/dev/null || echo '?'; done | paste -sd' '"
}

lab_prepare
lab_three

echo
echo "== Maintenance on West: BGP shut down, kept through a restart of FRR"
# rtr1 prefers West, then East1; rtr2 is West's alone.
check "west: maintenance status" "0 off" "$(maint west status)"
check_match "west: maintenance on" \
    $'^0 maintenance on for this server, since [-0-9: ]+ UTC\nBGP: shut down \\(this server\\); changed: FRR, /etc/frr/frr\\.conf$' \
    "$(maint west on)"
check "rtr1: West withdrawn, East1 first" "east1,east2 east1,east2" "$(until_eq 30 "east1,east2 east1,east2" routes rtr1)"
check "rtr2: no route" "- -" "$(until_eq 30 "- -" routes rtr2)"
otp "${ALICE[@]}"
check "alice logs in at the anycast address" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
check "west: the running check follows" 1 \
    "$(until_eq 30 1 on west "journalctl -u yubikey-anycast -o cat | grep -c '^maintenance on (this server): BGP shut down$'")"
check_status "west: --status warns" west '^1 west: WARNING - BGP: shut down for maintenance \(this server since [-0-9: ]+ UTC\)$'
check_match "west: the health checks' BGP row warns: maintenance" \
    '^1 "radiator-yubikey BGP" .*: maintenance mode on: this server since [-0-9: ]+ UTC; ' "$(health_bgp west)"
check_match "and the service's answer, through its sudo rule" \
    '^1 "radiator-yubikey BGP" .*: maintenance mode on: this server since [-0-9: ]+ UTC; ' "$(health_bgp west --poll)"
on west 'systemctl restart frr'
check "west: FRR restarted with BGP shut down" 1 \
    "$(until_eq 30 1 on west "vtysh -c 'show running-config' 2>/dev/null | grep -c '^ bgp shutdown$'")"
sleep 5
check "rtr1: West still withdrawn" "east1,east2 east1,east2" "$(routes rtr1)"

echo
echo "== West's rtr2 shut down in site.toml, new servers in maintenance; setup.sh on West, in maintenance"
lab 'sed -i -e "/^name = \"rtr2\"/a shutdown = true" -e "/^\[anycast\]$/a start_in_maintenance = true" /lab/site.toml'
out=$(gen '-p /lab/pkgs site.toml'); rc=$?
check "yubikey-turnkey" 0 "$rc"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check "routers.md: rtr2 shut down, and how to open it" 1 "$(lab "grep -c '^\*\*Shut down:\*\*' /lab/out/routers.md")"
t=$(since west frr)
on west 'cp -a /lab/out/west/. /root/turnkey/'
out=$(on west '/root/turnkey/setup.sh'); rc=$?
check "west: setup.sh" "0 west is set up." "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check_match "it keeps the maintenance" '  \.\.    maintenance on: this server since [-0-9: ]+ UTC: BGP stays shut down' "$out"
check "FRR reloaded, not restarted" "$t" "$(since west frr)"
grep -E 'frr-reload|^        ' <<<"$out"
check "FRR: BGP shut down, and rtr2's two sessions" "1 2" \
    "$(on west "vtysh -c 'show running-config' | grep -c '^ bgp shutdown$'; vtysh -c 'show running-config' | grep -c '^ neighbor .* shutdown$'" | paste -sd' ')"
check "rtr1: West still withdrawn" "east1,east2 east1,east2" "$(routes rtr1)"
check_match "west: maintenance off" $'^0 maintenance off for this server\nBGP: open; changed: FRR, /etc/frr/frr\\.conf$' "$(maint west off)"
check "rtr1: West back, first" "west,east1,east2 west,east1,east2" "$(until_eq 90 "west,east1,east2 west,east1,east2" routes rtr1)"
check "rtr2: shut down in site.toml, no route" "- -" "$(routes rtr2)"
check_status "west: --status OK, rtr2's sessions shut down" west '^0 west: OK$'
check_match "its BGP line" "  ok    BGP: [^"$'\n'"]*${IP[rtr2]} shut down" "$(on west 'cat /tmp/status.out')"
check_match "the service's BGP row: OK, rtr2's two sessions shut down on purpose" \
    '^0 "radiator-yubikey BGP" [^ ]+ [1-9][0-9]* of [0-9]+ up: .*; 2 shut down$' "$(health_bgp west --poll)"

echo
echo "== rtr2 open again in site.toml: FRR reloaded, rtr1's sessions kept"
lab 'sed -i "/^shutdown = true$/d" /lab/site.toml'
out=$(gen '-p /lab/pkgs site.toml'); rc=$?
check "yubikey-turnkey" 0 "$rc"
n=$(established rtr1 west) t=$(since west frr)
on west 'cp -a /lab/out/west/. /root/turnkey/'
out=$(on west '/root/turnkey/setup.sh'); rc=$?
check "west: setup.sh" "0 west is set up." "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check "rtr2: West back" "west west" "$(until_eq 90 "west west" routes rtr2)"
check "rtr1: its sessions with West stayed up; FRR not restarted" "yes $n $t" \
    "$([[ $n =~ ^[0-9]+\ [0-9]+$ ]] && echo yes || echo no) $(established rtr1 west) $(since west frr)"
grep -E 'frr-reload|^        ' <<<"$out"
check "west: start_in_maintenance changes nothing here" "0 off" "$(maint west status)"

echo
echo "== rtr2 without BFD in site.toml (bfd = false); rtr2 itself still has it"
lab 'sed -i "/^name = \"rtr2\"/a bfd = false" /lab/site.toml'
out=$(gen '-p /lab/pkgs site.toml'); rc=$?
check "yubikey-turnkey" 0 "$rc"
n=$(established rtr1 west) t=$(since west frr)
on west 'cp -a /lab/out/west/. /root/turnkey/'
out=$(on west '/root/turnkey/setup.sh'); rc=$?
check "west: setup.sh" "0 west is set up." "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check "west: BGP with both routers, BFD with rtr1 only" "BGP 4, BFD 2" "$(until_eq 90 "BGP 4, BFD 2" sessions west)"
check "rtr2: West's routes" "west west" "$(until_eq 30 "west west" routes rtr2)"
# rtr2, whose BFD with West went away, drops the two sessions once, after
# about 30 s; they start again with the new timers.
hold_time() {
    on rtr2 "for a in ${IP[west]} ${IP6[west]}; do vtysh -c \"show bgp neighbors \$a json\" | python3 -c '
import json, sys
p = next(iter(json.load(sys.stdin).values()))
print(p[\"bgpTimerHoldTimeMsecs\"] // 1000 if p[\"bgpState\"] == \"Established\" else \"-\")'; done | paste -sd' '"
}
check "rtr2: 10 s without a message end its sessions with West" "10 10" "$(until_eq 90 "10 10" hold_time)"
check "rtr1: its sessions with West stayed up; FRR not restarted" "yes $n $t" \
    "$([[ $n =~ ^[0-9]+\ [0-9]+$ ]] && echo yes || echo no) $(established rtr1 west) $(since west frr)"
n=$(established rtr2 west)
sleep 40
check "rtr2: its sessions with West hold for 40 s, without BFD" "$n" "$(established rtr2 west)"
check_status "west: --status OK" west '^0 west: OK$'

echo
echo "== Maintenance for the cluster, set on East1, ended on West"
t=$SECONDS
check_match "east1: maintenance on --cluster" \
    $'^0 maintenance on for the cluster, since [-0-9: ]+ UTC: every server shuts BGP down within about 30 s\nBGP: shut down \\(the cluster\\); changed: FRR, /etc/frr/frr\\.conf$' \
    "$(maint east1 'on --cluster')"
got=$(until_eq 60 "- -" routes rtr1)
check "rtr1: no server advertises, after $((SECONDS - t)) s" "- -" "$got"
otp "${ALICE[@]}"
check "alice: no answer" "NO REPLY" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
check_match "east2: maintenance status" '^0 on: the cluster since [-0-9: ]+ UTC \(set on east1\)$' "$(maint east2 status)"
check_match "east2: the service's BGP row warns: the cluster's maintenance" \
    '^1 "radiator-yubikey BGP" .*: maintenance mode on: the cluster since [-0-9: ]+ UTC \(set on east1\); ' \
    "$(health_bgp east2 --poll)"
check_status "east2: --status warns" east2 \
    '^1 east2: WARNING - BGP: shut down for maintenance \(the cluster since [-0-9: ]+ UTC \(set on east1\)\)$'
check "west: its own maintenance off: BGP stays shut down" \
    "0 maintenance was off already for this server
BGP: stays shut down while the cluster is in maintenance ('maintenance off --cluster' ends it)" "$(maint west off)"
t=$SECONDS
check_match "west: maintenance off --cluster" \
    $'^0 maintenance off for the cluster: every server opens BGP within about 30 s, unless its own maintenance is on\nBGP: open; changed: FRR, /etc/frr/frr\\.conf$' \
    "$(maint west 'off --cluster')"
got=$(until_eq 90 "west,east1,east2 west,east1,east2" routes rtr1)
check "rtr1: all three advertise again, after $((SECONDS - t)) s" "west,east1,east2 west,east1,east2" "$got"
check "rtr2: West again" "west west" "$(until_eq 30 "west west" routes rtr2)"

echo
echo "== Two servers down: setup.sh can't add one back"
# East2's etcd stopped, and West started over: East1's etcd alone has no
# quorum, so West's member can't be removed and added again. (East1's peer
# port, which needs none, says the cluster has it from before.)
on east2 'systemctl stop etcd'
on west '/root/turnkey/setup.sh --reset west >/dev/null'
out=$(on west 'TURNKEY_WAIT=120 /root/turnkey/setup.sh 2>&1'); rc=$?
check "west: setup.sh stops" 1 "$rc"
check "at etcd, saying why" \
    'setup.sh: error: etcd: the cluster has this server'"'"'s member from before, and fewer than two servers run etcd, which adding it again needs. Start etcd on the other two (see "Rebuild a turn-key server" in the guide)' \
    "$(tail -1 <<<"$out")"
check "before West's etcd starts" gone "$(on west '[[ -e /var/lib/etcd/default ]] && echo there || echo gone')"
on east2 'systemctl start etcd'
out=$(on west '/root/turnkey/setup.sh'); rc=$?
check "with etcd on east2 again, west joins" "0 west is set up." "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check_match "etcd: West's member removed, added again, and joined" \
    "  \.\.    etcd: removed this server's member from before .*  ok    etcd: joined the cluster; 3 members healthy" "$out"
check_match "west: in maintenance from the start (start_in_maintenance)" '  \.\.    maintenance on \(start_in_maintenance in site\.toml\)' "$out"
# (Without quorum, Patroni demoted East1: either East may lead now.)
east1_primary
check "rtr1: West's BGP shut down, the others advertise" "east1,east2 east1,east2" \
    "$(until_eq 60 "east1,east2 east1,east2" routes rtr1)"
check_match "west: maintenance off" $'^0 maintenance off for this server\nBGP: open' "$(maint west off)"
check "rtr1: all three advertise" "west,east1,east2 west,east1,east2" \
    "$(until_eq 90 "west,east1,east2 west,east1,east2" routes rtr1)"
at_once status_ok "${SITES[@]}"

echo
echo "== All three servers' etcd down: West, started over, joins when the others start"
# With no etcd answering, West's starts as in a new cluster, as the member
# it was at first, which the cluster removed when it added West's again
# (above): once East1 and East2 run, they refuse it, and setup.sh adds
# West's member again. West is in maintenance first: --reset keeps it.
check_match "west: maintenance on" '^0 maintenance on for this server, since ' "$(maint west on)"
out=$(on west '/root/turnkey/setup.sh --reset west'); rc=$?
check "west: --reset keeps its maintenance" "0 yes yes" \
    "$rc $(grep -q 'This server stays in maintenance\.' <<<"$out" && echo yes) $(on west '[[ -f /var/lib/yubikey-anycast/maintenance ]] && echo yes')"
on east1 'systemctl stop etcd'
on east2 'systemctl stop etcd'
docker exec -d "$L-west" bash -c 'rm -f /root/setup.rc; /root/turnkey/setup.sh >/root/setup.out 2>&1; echo $? >/root/setup.rc'
check "west: its etcd waits, as in a new cluster" yes \
    "$(until_eq 180 yes on west '[[ -d /var/lib/etcd/default/member/wal ]] && echo yes')"
on east1 'systemctl start --no-block etcd'
on east2 'systemctl start --no-block etcd'
rc=$(until_match 900 '^[0-9]+$' on west 'cat /root/setup.rc')
out=$(on west 'cat /root/setup.out')
check "west: setup.sh, once East1 and East2 run etcd" "0 west is set up." "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check_match "etcd: refused, as the member it was at first" \
    "  \.\.    etcd: the others refused this server's etcd, started as in a new cluster: they have its member under another ID" "$out"
check_match "removed, added again, and joined" \
    "  \.\.    etcd: removed this server's member from before .*  ok    etcd: joined the cluster; 3 members healthy" "$out"
check "/etc/default/etcd: the folder's again" "" \
    "$(on west 'cmp /root/turnkey/files/etc/default/etcd /etc/default/etcd')"
check_match "west: in maintenance from the start again" '  \.\.    maintenance on \(start_in_maintenance in site\.toml\)' "$out"
east1_primary
check_match "west: maintenance off" $'^0 maintenance off for this server\nBGP: open' "$(maint west off)"
check "rtr1: all three advertise" "west,east1,east2 west,east1,east2" \
    "$(until_eq 90 "west,east1,east2 west,east1,east2" routes rtr1)"
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
at_once status_ok "${SITES[@]}"

echo
echo "Turnkey 5: $pass passed, $fail failed"
[[ $fail == 0 ]]
