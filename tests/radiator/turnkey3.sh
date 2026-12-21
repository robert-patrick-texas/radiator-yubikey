#!/usr/bin/env bash
#
# turnkey3.sh - Part of the turn-key tests, in a lab of its own, so that it
# runs at the same time as turnkey.sh, turnkey2.sh and turnkey4.sh. Three
# fresh Ubuntu servers set up as in turnkey.sh, with a YubiKey user
# and a service account; then West and East1 rebuilt on new servers with
# the same names and addresses, while the other two run (West's check
# renewed its key first; East1, the first server, lost while the
# primary); setup.sh stopping when two servers' etcd is down, and waiting
# when all three's is, to join once the others start.
#
# Usage: tests/radiator/turnkey3.sh IMAGE DIR
#   IMAGE  the test image that run.sh builds
#   DIR    the Radiator packages, as for run.sh
#
# The lab is turnkey.sh's (turnkey-lib.sh), with its own names and subnets:
# yk-tk3-* on 172.16.109.0/24 and fd53:109::/64, the device on
# 172.16.110.0/24 and fd53:110::/64. Needs Docker, usable without sudo, and
# network access (apt-get on the servers). KEEP=1 leaves the containers
# running, and the tag of the servers' image. Exits 0 when every check
# passes.

# shellcheck disable=SC2016  # the containers' shells expand the commands given to "on"

set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname -- "$(dirname -- "$here")")
[[ $# -eq 2 && -d $2 ]] || { echo "usage: tests/radiator/turnkey3.sh IMAGE DIR" >&2; exit 2; }
image=$1
# shellcheck disable=SC2034  # for turnkey-lib.sh
rads=$(cd -- "$2" && pwd) LAB=tk3 NET=109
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

lab_prepare
lab_three

echo
echo "== West rebuilt: a new server with the same name and addresses"
# West's check renews its key, as in turnkey.sh. Then West's disk is lost:
# the key in its folder is no longer the one the database has.
on west 'systemctl stop yubikey-anycast && /opt/radiator-yubikey/yubikey-anycast.sh renew >/dev/null; systemctl start yubikey-anycast'
renewed=$(on west 'sed -n "s/^private_id=//p" /var/lib/yubikey-anycast/key')
check "west's check has a renewed key, not its folder's" renewed \
    "$([[ $renewed != "$(on east1 'sed -n "s/^private_id=//p" /lab/out/west/files/var/lib/yubikey-anycast/key')" ]] && echo renewed)"
docker rm -f "$L-west" >/dev/null
check "rtr1: West gone" "east1,east2 east1,east2" "$(until_eq 30 "east1,east2 east1,east2" routes rtr1)"
otp "${ALICE[@]}"
check "logins go on" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
check_status "east1: --status without West" east1 \
    '^1 east1: WARNING - etcd: 2 of 3 members healthy \(not west\); Patroni: west is missing'
new_server west || exit 1
t=$SECONDS
out=$(on west '/root/turnkey/setup.sh'); rc=$?
check "west: setup.sh on the new server, the other two running" "0 west is set up." "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
echo "(it took $((SECONDS - t)) s)"
check_match "etcd: West's member from before removed, added again as a learner, promoted, and joined" \
    $'== etcd\n.*  \\.\\.    etcd: removed this server\'s member from before \\([0-9a-f]+\\), to add it again\n  \\.\\.    etcd: added this server\'s member \\([0-9a-f]+\\), as a learner until it has caught up\n.*  \\.\\.    etcd: promoted this server\'s member, which has caught up\n(  \\.\\.    [^\n]*\n)*  ok    etcd: joined the cluster; 3 members healthy' "$out"
check "/etc/default/etcd: the folder's again" "" \
    "$(on west 'cmp /root/turnkey/files/etc/default/etcd /etc/default/etcd')"
check "Patroni: West copied the database" "east1=leader east2=quorum west=quorum" \
    "$(until_eq 60 "east1=leader east2=quorum west=quorum" members)"
check_match "the check's key, from the database" \
    $'== anycast\n.*  \\.\\.    the anycast check\'s key from the database: renewed on [0-9-]{10}\n[^=]*  ok    the anycast check: [^\n]*' "$out"
check "the renewed one" "$renewed" "$(on west 'sed -n "s/^private_id=//p" /var/lib/yubikey-anycast/key')"
check "rtr1: West advertises again, first" "west,east1,east2 west,east1,east2" \
    "$(until_eq 30 "west,east1,east2 west,east1,east2" routes rtr1)"
check "rtr2 too" "west west" "$(until_eq 30 "west west" routes rtr2)"
check "west: BGP and BFD with both routers" "BGP 4, BFD 4" "$(until_eq 30 "BGP 4, BFD 4" sessions west)"
check_match "west's check logs in over RADIUS and TACACS+" '^ACCEPT in [0-9]+ ms; TACACS\+ PASS' \
    "$(until_match 30 '^ACCEPT in [0-9]+ ms; TACACS\+ PASS' on west '/opt/radiator-yubikey/yubikey-anycast.sh status | sed -n "s/^last check: //p"')"
check "with the database's counter: none of its OTPs refused as used" 0 \
    "$(on west 'journalctl -u yubikey-anycast -o cat | grep -c "moved ahead"')"
otp "${ALICE[@]}"
check "alice logs in, through West" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
check "west: a backup, made by setup.sh" "yubikey-db.cms.0" "$(on west 'ls /var/backups | grep -m1 yubikey-db')"
at_once status_ok "${SITES[@]}"
out=$(on west '/root/turnkey/setup.sh'); rc=$?
check "west: setup.sh again: nothing changes" "0 west is set up.|" \
    "$rc $(tail -1 <<<"$out")|$(grep -E '^  \.\.    (installed|updated|removed|etcd)' <<<"$out")"

echo
echo "== East1 rebuilt: the first server, lost while the primary"
docker rm -f "$L-east1" >/dev/null
check "Patroni: East2 takes over" "east2=leader west=quorum" \
    "$(until_eq 90 "east2=leader west=quorum" members east2)"
check "rtr1: West and East2 advertise" "west,east2 west,east2" "$(until_eq 60 "west,east2 west,east2" routes rtr1)"
otp "${ALICE[@]}"
check "logins go on" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
new_server east1 || exit 1
out=$(on east1 '/root/turnkey/setup.sh'); rc=$?
check "east1: setup.sh on the new server" "0 east1 is set up." "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check_match "etcd: joined again" "  ok    etcd: joined the cluster; 3 members healthy" "$out"
check_match "Patroni: it copies the cluster that runs" \
    "  \.\.    the cluster exists, with east2 as its primary: this server copies it, as a standby" "$out"
check_match "the database: left as it is" \
    "  \.\.    this server's PostgreSQL isn't the primary now: the database was made before; left as it is" "$out"
check "Patroni: East1 a standby" "east1=quorum east2=leader west=quorum" \
    "$(until_eq 60 "east1=quorum east2=leader west=quorum" members east2)"
check "its check's key: the folder's, never renewed" \
    "$(on east1 'sed -n "s/^private_id=//p" /root/turnkey/files/var/lib/yubikey-anycast/key')" \
    "$(on east1 'sed -n "s/^private_id=//p" /var/lib/yubikey-anycast/key')"
check "rtr1: all three advertise" "west,east1,east2 west,east1,east2" \
    "$(until_eq 30 "west,east1,east2 west,east1,east2" routes rtr1)"
check "its counter: the database's" \
    "$(on east1 "runuser -u postgres -- psql -X -At -d yubikey -c \"SELECT counter FROM yubikeys WHERE username = 'anycast-east1'\"")" \
    "$(on east1 'cat /var/lib/yubikey-anycast/counter')"
check "east1's check: none of its OTPs refused as used" 0 \
    "$(on east1 'journalctl -u yubikey-anycast -o cat | grep -c "moved ahead"')"
check_status "east1: --status: the primary isn't east1, which is ready to take it back" east1 \
    '^1 east1: WARNING - Patroni: the primary is east2, not east1; east1 is ready \(patronictl (-c /etc/patroni/yubikey\.yml )?switchover --candidate east1\) \(east1 Quorum Standby, lag 0 MB; east2 Leader; west Quorum Standby, lag [0-9]+ MB\)$'
check_match "the switchover back: patronictl's answer" 'Successfully switched over to "east1"' \
    "$(on east1 'patronictl -c /etc/patroni/yubikey.yml switchover --candidate east1 --force 2>&1')"
check "moved back, as the guide says" "east1=leader east2=quorum west=quorum" \
    "$(until_eq 60 "east1=leader east2=quorum west=quorum" members)"
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
at_once status_ok "${SITES[@]}"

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
# (Without quorum, Patroni demoted East1: either East may lead now.)
east1_primary
at_once status_ok "${SITES[@]}"

echo
echo "== All three servers' etcd down: West, started over, joins when the others start"
# With no etcd answering, West's starts as in a new cluster, as the member
# it was at first, which the cluster removed when it added West's again
# (above): once East1 and East2 run, they refuse it, and setup.sh adds
# West's member again.
on west '/root/turnkey/setup.sh --reset west >/dev/null'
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
east1_primary
check "rtr1: all three advertise" "west,east1,east2 west,east1,east2" \
    "$(until_eq 90 "west,east1,east2 west,east1,east2" routes rtr1)"
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
at_once status_ok "${SITES[@]}"

echo
echo "Turnkey 3: $pass passed, $fail failed"
[[ $fail == 0 ]]
