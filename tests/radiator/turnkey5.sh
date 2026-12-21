#!/usr/bin/env bash
#
# turnkey5.sh - Part of the turn-key tests, in a lab of its own, so that it
# runs at the same time as the other turn-key labs. Three fresh Ubuntu
# servers set up as in turnkey.sh, with a YubiKey user and a service
# account; then West started over while etcd is down: setup.sh stopping
# when two servers' etcd is down, and waiting when all three's is, to join
# once the others start.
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

lab_prepare
lab_three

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
echo "Turnkey 5: $pass passed, $fail failed"
[[ $fail == 0 ]]
