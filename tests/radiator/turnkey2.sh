#!/usr/bin/env bash
#
# turnkey2.sh - Part of the turn-key tests, in a lab of its own, so that it
# runs at the same time as the other turn-key labs. Three
# fresh Ubuntu servers set up as in turnkey.sh, with a YubiKey user
# and a service account; then two servers lost (East1 and East2: West in
# partition mode, then setup.sh --alone on it, refused while they answer,
# without a terminal and when not answered yes, and again with --yes; the
# two set up again at once, the counters of West's logins in between kept,
# the primary moved back); --reset on all three, then the last backup
# restored into the new cluster; and East2 started over in place, after
# --reset on it alone.
#
# Usage: tests/radiator/turnkey2.sh IMAGE DIR
#   IMAGE  the test image that run.sh builds
#   DIR    the Radiator packages, as for run.sh
#
# The lab is turnkey.sh's (turnkey-lib.sh), with its own names and subnets:
# yk-tk2-* on 172.16.103.0/24 and fd53:103::/64, the device on
# 172.16.104.0/24 and fd53:104::/64. Needs Docker, usable without sudo, and
# network access (apt-get on the servers). KEEP=1 leaves the containers
# running, and the tag of the servers' image. Exits 0 when every check
# passes.

# shellcheck disable=SC2016  # the containers' shells expand the commands given to "on"

set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname -- "$(dirname -- "$here")")
[[ $# -eq 2 && -d $2 ]] || { echo "usage: tests/radiator/turnkey2.sh IMAGE DIR" >&2; exit 2; }
image=$1
# shellcheck disable=SC2034  # for turnkey-lib.sh
rads=$(cd -- "$2" && pwd) LAB=tk2 NET=103
# shellcheck source=tests/radiator/turnkey-lib.sh disable=SC1091
. "$here/turnkey-lib.sh"
lab_start
lab_prepare
lab_three

echo
echo "== Two servers lost: East1 and East2; West alone, then the two set up again"
out=$(on west '/root/turnkey/setup.sh --alone --yes 2>&1'); rc=$?
check_match "west: --alone while the others run: refused" \
    '^1 setup\.sh: error: --alone: the others answer \(TCP( '"${N4//./\\.}"'\.1[12]:[0-9]+)+\): it is only for when both are lost for good$' \
    "$rc $(tail -1 <<<"$out")"
docker rm -f "$L-east1" "$L-east2" >/dev/null
check "west: partition mode, by itself" "partition mode" \
    "$(until_eq 90 "partition mode" on west '/opt/radiator-yubikey/yubikey-partition.sh status | head -1 | cut -d" " -f1,2')"
# (Partition mode restarted Radiator, with the copy. Checks begun before
# failed, and may have withdrawn West: one that passed since, advertised.)
check "west: its check passes, with the copy" up "$(until_eq 90 up on west 's=/run/yubikey-anycast/status
    r=$(systemctl show -P ActiveEnterTimestamp --timestamp=unix radiator); r=${r#@}
    /opt/radiator-yubikey/yubikey-partition.sh status | grep -q "^Radiator uses: yubikey-partition.conf" \
        && [[ $(sed -n "s/^state=//p" $s) == advertised && $(sed -n "s/^last=//p" $s) == ACCEPT* ]] \
        && (( $(sed -n "s/^last_at=//p" $s) > r + 1 )) && echo up')"
check "rtr1: West alone" "west west" "$(until_eq 90 "west west" routes rtr1)"
otp "${ALICE[@]}"
USED=$OTP
check "alice logs in, through West, from its copy" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$USED")"
out=$(on west '/root/turnkey/setup.sh --alone </dev/null 2>&1'); rc=$?
check "west: --alone asks, on a terminal" "1 setup.sh: error: --alone: answer on a terminal, or add --yes" "$rc $(tail -1 <<<"$out")"
# On a terminal (script's): "no", then "yes".
alone() { docker exec -i "$L-west" script -qec '/root/turnkey/setup.sh --alone' /dev/null <<<"$1" | tr -d '\r'; }
out=$(alone no); rc=$?
check "west: answered no: nothing changed" "1 Make west the cluster alone? Type yes: setup.sh: error: --alone: nothing changed" \
    "$rc $(tail -1 <<<"$out")"
alone_done="  ok    west is the cluster alone. Now set up the other two again: new servers with the same names and addresses, their folders, and setup.sh on both (see \"Two servers lost\" in the guide)."
t=$SECONDS
out=$(alone yes); rc=$?
check "west: answered yes" "0 $alone_done" "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
echo "(it took $((SECONDS - t)) s)"
# (On the terminal, the answer shows before the question, and the next
# line after it.)
check_match "its steps" $'== alone: west\n  ok    the other two answer on none of etcd\'s, PostgreSQL\'s and Patroni\'s ports\n.*Make west the cluster alone\\? Type yes: (  \\.\\.    [^\n]*\n)*  ok    etcd: a cluster of one, west\n(  \\.\\.    [^\n]*\n)*  ok    Patroni: west\'s PostgreSQL is the primary\n  \\.\\.    partition mode stays on until one of the other two answers again; [^\n]*' "$out"
check "etcd: West its only member" "west" \
    "$(on west 'etcdctl --cacert /etc/etcd/tls/ca.crt --cert /etc/etcd/tls/server.crt --key /etc/etcd/tls/server.key \
                --endpoints https://'"${IP[west]}"':2379 member list' | awk -F', ' '{print $3}' | paste -sd' ')"
check "/etc/default/etcd: the folder's" "" "$(on west 'cmp /root/turnkey/files/etc/default/etcd /etc/default/etcd')"
check "Patroni: West the primary" "west=leader" "$(until_eq 30 "west=leader" members west)"
out=$(on west '/root/turnkey/setup.sh --alone --yes 2>&1'); rc=$?
check "west: --alone --yes again: nothing to do" "0 $alone_done" "$rc $(tail -1 <<<"$out")"
check_status "west: --status, alone" west '^[12] west: (WARNING|CRITICAL) - '
otp "${ALICE[@]}"
check "alice logs in, through West" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
at_once new_server east1 east2
t=$SECONDS
for n in east1 east2; do
    on "$n" '/root/turnkey/setup.sh' >"$work/$n.log" 2>&1 &
    echo $! >"$work/$n.pid"
done
for n in east1 east2; do
    wait "$(cat "$work/$n.pid")"; rc=$?
    check "$n: setup.sh on the new server, with West alone" "0 $n is set up." "$rc $(tail -1 "$work/$n.log")"
    if [[ $rc != 0 ]]; then
        echo "--- $n's setup.sh:"; cat "$work/$n.log"
        for s in west east1 east2; do
            echo "--- $s's etcd: its warnings"
            on "$s" "journalctl -u etcd --since '-40 min' -o cat | grep -E '\"level\":\"(warn|error)\"' | tail -30 | cut -c1-300"
        done
    fi
    check_match "$n: etcd: added as a learner, promoted, and joined" \
        $'  \\.\\.    etcd: added this server\'s member \\([0-9a-f]+\\), as a learner until it has caught up\n.*  \\.\\.    etcd: promoted this server\'s member, which has caught up\n(  \\.\\.    [^\n]*\n)*  ok    etcd: joined the cluster; 3 members healthy' \
        "$(cat "$work/$n.log")"
done
echo "(the two setup.sh took $((SECONDS - t)) s)"
check_match "east1: it copies West's cluster" \
    "  \.\.    the cluster exists, with west as its primary: this server copies it, as a standby" "$(cat "$work/east1.log")"
check "Patroni: West the primary, the Easts its standbys" "east1=quorum east2=quorum west=leader" \
    "$(until_eq 60 "east1=quorum east2=quorum west=leader" members west)"
check "west: partition mode left" "normal mode" \
    "$(until_eq 60 "normal mode" on west '/opt/radiator-yubikey/yubikey-partition.sh status | head -1 | cut -d" " -f1,2')"
check "alice's OTP used on West alone, again: refused" "REJECT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$USED")"
check "rtr1: all three advertise" "west,east1,east2 west,east1,east2" \
    "$(until_eq 60 "west,east1,east2 west,east1,east2" routes rtr1)"
on east1 'patronictl -c /etc/patroni/yubikey.yml switchover --candidate east1 --force >/dev/null 2>&1'
check "the primary moved back to East1" "east1=leader east2=quorum west=quorum" \
    "$(until_eq 60 "east1=leader east2=quorum west=quorum" members)"
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
at_once status_ok "${SITES[@]}"

echo
echo "== Start over: --reset on all three, then setup.sh again"
# (East1's backups now: the one its setup.sh made when it was rebuilt, and
# perhaps one from the daily timer, at about 03:00.)
backups=$(on east1 'cd /var/backups && ls yubikey-db.cms.* | paste -sd" "')
# start_over NAME: setup.sh --reset on NAME.
start_over() {
    local out rc
    out=$(on "$1" "/root/turnkey/setup.sh --reset $1"); rc=$?
    check "$1: setup.sh --reset" "0 gone" "$rc $(on "$1" "[[ -e /var/lib/etcd/default || -e /var/lib/postgresql/$POSTGRESQL/main ]] && echo there || echo gone")"
    [[ $rc == 0 ]] || printf '%s\n' "$out"
}
at_once start_over "${SITES[@]}"
check "--reset needs the server's name" 1 "$(on west '/root/turnkey/setup.sh --reset east1 >/dev/null 2>&1; echo $?')"
check "rtr1: none advertises" "- -" "$(until_eq 10 "- -" routes rtr1)"
for n in "${SITES[@]}"; do
    on "$n" '/root/turnkey/setup.sh' >"$work/$n.log" 2>&1 &
    echo $! >"$work/$n.pid"
done
for n in "${SITES[@]}"; do
    wait "$(cat "$work/$n.pid")"; rc=$?
    check "$n: setup.sh after --reset" "0 $n is set up." "$rc $(tail -1 "$work/$n.log")"
    if [[ $rc != 0 ]]; then echo "--- $n's setup.sh:"; cat "$work/$n.log"; fi
done
check "Patroni: a new cluster" "east1=leader east2=quorum west=quorum" "$(until_eq 60 "east1=leader east2=quorum west=quorum" members)"
check "rtr1: all three advertise" "west,east1,east2 west,east1,east2" "$(until_eq 30 "west,east1,east2 west,east1,east2" routes rtr1)"
otp "${ALICE[@]}"
check "the database is new: alice's YubiKey isn't in it" "REJECT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"

# As after losing the whole cluster: the last backup, restored into the new
# one. (The backups stayed; setup.sh made no new one, as one was there.)
check "east1: the backups stay after --reset" "$backups" \
    "$(on east1 'cd /var/backups && ls yubikey-db.cms.* | paste -sd" "')"
fetch east1 /var/backups/yubikey-db.cms.0 /root/last.cms
on nas 'bash /repo/yubikey-backup.sh decrypt --key /lab/backup.key --passin pass:lab-only /root/last.cms /root/last.dump >/dev/null' \
    || exit 1
put /root/last.dump east1 /root/last.dump
out=$(on east1 '/opt/radiator-yubikey/yubikey-backup.sh restore --yes /root/last.dump 2>&1'); rc=$?
check "east1: the last backup, restored into the new cluster" 0 "$rc"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check_match "the new cluster's anycast keys stay" 'and the keys of 3 anycast check\(s\)\.$' "$(tail -1 <<<"$out")"
check_match "the change log is back too, and ends with the restore" \
    'add +\| yubikey +\| alice vvccccbbcdef .*add +\| admin +\| opsadmin.*restore +\| database +\| yubikey +\| the backup made [^|]* *$' \
    "$(on east1 'cd / && runuser -u postgres -- /opt/radiator-yubikey/yubikey-db.sh -b pg log -n all' | paste -sd' ')"
otp "${ALICE[@]}"
check "alice logs in again" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
check "the groups are back: svc.backup over TACACS+" PASS "$(tac "$ANY4" "$CORE_KEY" "$NAS4" authen svc.backup backup-password-1234)"
sleep 10
check "rtr1: all three still advertise" "west,east1,east2 west,east1,east2" \
    "$(until_eq 30 "west,east1,east2 west,east1,east2" routes rtr1)"
at_once status_ok "${SITES[@]}"

echo
echo "== East2 started over in place: --reset on it alone, then setup.sh"
out=$(on east2 '/root/turnkey/setup.sh --reset east2'); rc=$?
check "east2: setup.sh --reset" "0 gone" "$rc $(on east2 "[[ -e /var/lib/etcd/default || -e /var/lib/postgresql/$POSTGRESQL/main ]] && echo there || echo gone")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
since=$(on east2 'date +%s')
out=$(on east2 '/root/turnkey/setup.sh'); rc=$?
check "east2: setup.sh" "0 east2 is set up." "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check_match "etcd: joined again" "  ok    etcd: joined the cluster; 3 members healthy" "$out"
check "Patroni: East2 copied the database" "east1=leader east2=quorum west=quorum" \
    "$(until_eq 60 "east1=leader east2=quorum west=quorum" members)"
check "rtr1: all three advertise" "west,east1,east2 west,east1,east2" \
    "$(until_eq 30 "west,east1,east2 west,east1,east2" routes rtr1)"
check "east2's check: none of its OTPs refused as used" 0 \
    "$(on east2 "journalctl -u yubikey-anycast --since @$since -o cat | grep -c 'moved ahead'")"
check "its backups stay" "yubikey-db.cms.0" "$(on east2 'ls /var/backups | grep -m1 yubikey-db')"
at_once status_ok "${SITES[@]}"

echo
echo "Turnkey 2: $pass passed, $fail failed"
[[ $fail == 0 ]]
