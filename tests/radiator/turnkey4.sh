#!/usr/bin/env bash
#
# turnkey4.sh - Part of the turn-key tests, in a lab of its own, so that it
# runs at the same time as turnkey.sh, turnkey2.sh and turnkey3.sh. Three
# fresh Ubuntu servers set up as in turnkey.sh, with a YubiKey user
# and a service account; then servers replaced (West moved to new
# addresses, after --reset on it; East1, lost while the primary, replaced
# by east1b, a new name and addresses): site.toml, the routers, setup.sh on
# the two that stay (etcd with quorum only, the anycast checks swapped by
# the primary), then on the new one (the old etcd member removed), the
# primary moved to the new first server.
#
# Usage: tests/radiator/turnkey4.sh IMAGE DIR
#   IMAGE  the test image that run.sh builds
#   DIR    the Radiator packages, as for run.sh
#
# The lab is turnkey.sh's (turnkey-lib.sh), with its own names and subnets:
# yk-tk4-* on 172.16.111.0/24 and fd53:111::/64, the device on
# 172.16.112.0/24 and fd53:112::/64. Needs Docker, usable without sudo, and
# network access (apt-get on the servers). KEEP=1 leaves the containers
# running, and the tag of the servers' image. Exits 0 when every check
# passes.

# shellcheck disable=SC2016  # the containers' shells expand the commands given to "on"

set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname -- "$(dirname -- "$here")")
[[ $# -eq 2 && -d $2 ]] || { echo "usage: tests/radiator/turnkey4.sh IMAGE DIR" >&2; exit 2; }
image=$1
# shellcheck disable=SC2034  # for turnkey-lib.sh
rads=$(cd -- "$2" && pwd) LAB=tk4 NET=111
# shellcheck source=tests/radiator/turnkey-lib.sh disable=SC1091
. "$here/turnkey-lib.sh"
lab_start
lab_prepare
lab_three

echo
echo "== West moves: new addresses, the same name"
# Planned: West, a standby, started over and gone; then site.toml, the
# routers, the two that stay, and West at its new addresses.
on west '/root/turnkey/setup.sh --reset west >/dev/null' || exit 1
docker rm -f "$L-west" >/dev/null
check "rtr1: West gone" "east1,east2 east1,east2" "$(until_eq 60 "east1,east2 east1,east2" routes rtr1)"
old4=${IP[west]} old6=${IP6[west]}
IP[west]=$N4.14 IP6[west]=$N6::14
lab "sed -i 's/^ipv4 = \"$old4\"\$/ipv4 = \"${IP[west]}\"/; s/^ipv6 = \"$old6\"\$/ipv6 = \"${IP6[west]}\"/' /lab/site.toml" || exit 1
out=$(gen '-p /lab/pkgs site.toml')
check_match "the generator: West's new certificate" \
    'west has new addresses, and so a new certificate \(a server replaced: see the guide.s "Replace a turn-key server"\)' "$out"
# The routers' admin, from routers.md.
router_conf rtr1 east1 east2 west | docker exec -i "$L-rtr1" bash -c 'cat >/etc/frr/frr.conf && systemctl restart frr' || exit 1
router_conf rtr2 west | docker exec -i "$L-rtr2" bash -c 'cat >/etc/frr/frr.conf && systemctl restart frr' || exit 1
check "rtr1: East1 and East2 again" "east1,east2 east1,east2" "$(until_eq 60 "east1,east2 east1,east2" routes rtr1)"
# The new server, before the two that stay know it: their firewall drops
# its connections.
names=(--add-host "east1.$DOMAIN:${IP[east1]}" --add-host "east2.$DOMAIN:${IP[east2]}" --add-host "west.$DOMAIN:${IP[west]}")
new_server west || exit 1
check "west: --check, before the two that stay have run setup.sh: no answer from them" \
    "  WARN  no answer from ${IP[east1]} on TCP 2380 within 3 s: the servers must reach each other on TCP 2379, 2380, 5432 and 8008|  WARN  no answer from ${IP[east2]} on TCP 2380 within 3 s: the servers must reach each other on TCP 2379, 2380, 5432 and 8008" \
    "$(on west '/root/turnkey/setup.sh --check' | grep 'no answer from' | paste -sd'|')"
since=$(on east1 'systemctl show -P ActiveEnterTimestamp --timestamp=unix etcd')
for n in east1 east2; do
    on "$n" "cp -a /lab/out/$n/. /root/turnkey/" || exit 1
    out=$(on "$n" '/root/turnkey/setup.sh'); rc=$?
    check "$n: setup.sh with West's new addresses" "0 $n is set up." "$rc $(tail -1 <<<"$out")"
    [[ $rc == 0 ]] || printf '%s\n' "$out"
    check_match "$n: etcd, without West" '  ok    etcd: 2 of 3 members healthy \(not west\), with quorum' "$out"
done
check "east1: etcd not restarted (only ETCD_INITIAL_CLUSTER changed)" "$since" \
    "$(on east1 'systemctl show -P ActiveEnterTimestamp --timestamp=unix etcd')"
check "east1: /etc/hosts has West's new address" "${IP[west]} west.$DOMAIN west" "$(on east1 "getent hosts west.$DOMAIN" | tr -s ' ')"
check "east1: PostgreSQL lets it replicate" 1 \
    "$(on east1 "runuser -u postgres -- psql -X -At -c \"SELECT count(*) FROM pg_hba_file_rules WHERE 'replication' = ANY(database) AND address = '${IP[west]}'\"")"
out=$(on west '/root/turnkey/setup.sh'); rc=$?
check "west: setup.sh at its new addresses" "0 west is set up." "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check_match "etcd: its member at the old address removed, the new one added" \
    $'== etcd\n.*  \\.\\.    etcd: removed the member of west \\(https://'"${old4//./\\.}"$':2380\\), which isn\'t one of the three servers now\n  \\.\\.    etcd: added this server\'s member \\([0-9a-f]+\\), as a learner until it has caught up\n.*  ok    etcd: joined the cluster; 3 members healthy' "$out"
check "etcd: West's member, at its new address" "https://${IP[west]}:2380" \
    "$(on east1 'etcdctl --cacert /etc/etcd/tls/ca.crt --cert /etc/etcd/tls/server.crt --key /etc/etcd/tls/server.key \
                --endpoints https://'"${IP[east1]}"':2379 member list' | awk -F', ' '$3 == "west" {print $4}')"
check "Patroni: West copied the database" "east1=leader east2=quorum west=quorum" \
    "$(until_eq 60 "east1=leader east2=quorum west=quorum" members)"
check "rtr1: West advertises again, first" "west,east1,east2 west,east1,east2" \
    "$(until_eq 60 "west,east1,east2 west,east1,east2" routes rtr1)"
check "rtr2 too" "west west" "$(until_eq 60 "west west" routes rtr2)"
check "west: BGP and BFD with both routers" "BGP 4, BFD 4" "$(until_eq 30 "BGP 4, BFD 4" sessions west)"
otp "${ALICE[@]}"
check "alice logs in, through West" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
at_once status_ok "${SITES[@]}"

echo
echo "== East1 replaced: a new name and addresses, after it was lost"
docker rm -f "$L-east1" >/dev/null
check "Patroni: East2 takes over" "east2=leader west=quorum" "$(until_eq 90 "east2=leader west=quorum" members east2)"
check "rtr1: West and East2 advertise" "west,east2 west,east2" "$(until_eq 60 "west,east2 west,east2" routes rtr1)"
otp "${ALICE[@]}"
check "logins go on" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
lab "sed -i 's/^name = \"east1\"\$/name = \"east1b\"/; s/^fqdn = \"east1\.$DOMAIN\"\$/fqdn = \"east1b.$DOMAIN\"/;
            s/^ipv4 = \"${IP[east1]}\"\$/ipv4 = \"${IP[east1b]}\"/; s/^ipv6 = \"${IP6[east1]}\"\$/ipv6 = \"${IP6[east1b]}\"/' /lab/site.toml" \
    || exit 1
out=$(gen '-p /lab/pkgs site.toml')
check_match "the generator: East1's keys and certificate gone" \
    'the anycast keys and certificates of servers no longer in site\.toml are gone: east1 \(a server replaced' "$out"
SITES=(east1b east2 west)
router_conf rtr1 east1b east2 west | docker exec -i "$L-rtr1" bash -c 'cat >/etc/frr/frr.conf && systemctl restart frr' || exit 1
check "rtr1: West and East2 again" "west,east2 west,east2" "$(until_eq 60 "west,east2 west,east2" routes rtr1)"
for n in east2 west; do
    on "$n" "cp -a /lab/out/$n/. /root/turnkey/" || exit 1
    out=$(on "$n" '/root/turnkey/setup.sh'); rc=$?
    check "$n: setup.sh with east1b instead of East1" "0 $n is set up." "$rc $(tail -1 <<<"$out")"
    [[ $rc == 0 ]] || printf '%s\n' "$out"
    if [[ $n == east2 ]]; then
        check_match "east2, the primary: East1's anycast check out of the database, east1b's in" \
            $'  \\.\\.    removed the anycast check of east1, which isn\'t one of the servers now\n  \\.\\.    removed the service account svc\\.anycast-east1\n  ok    the anycast checks of east1b east2 west: keys, service accounts, group anycast-check' "$out"
    fi
done
names=(--add-host "east1b.$DOMAIN:${IP[east1b]}" --add-host "east2.$DOMAIN:${IP[east2]}" --add-host "west.$DOMAIN:${IP[west]}")
new_server east1b || exit 1
out=$(on east1b '/root/turnkey/setup.sh'); rc=$?
check "east1b: setup.sh, the new first server" "0 east1b is set up." "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check_match "etcd: East1's member removed, east1b's added" \
    $'  \\.\\.    etcd: removed the member of east1 \\(https://'"${IP[east1]//./\\.}"$':2380\\), which isn\'t one of the three servers now\n  \\.\\.    etcd: added this server\'s member \\([0-9a-f]+\\), as a learner until it has caught up\n.*  ok    etcd: joined the cluster; 3 members healthy' "$out"
check_match "Patroni: it copies East2's cluster" \
    "  \.\.    the cluster exists, with east2 as its primary: this server copies it, as a standby" "$out"
check_match "the database: its anycast check, from East2" "  ok    the database has this server's anycast check" "$out"
check "the database: the anycast checks of the three" "anycast-east1b anycast-east2 anycast-west|svc.anycast-east1b svc.anycast-east2 svc.anycast-west" \
    "$(on east2 "runuser -u postgres -- psql -X -At -d yubikey -c \"SELECT (SELECT string_agg(DISTINCT username::text COLLATE \\\"C\\\", ' ' ORDER BY username::text COLLATE \\\"C\\\") FROM yubikeys WHERE username LIKE 'anycast-%')
                 || '|' || (SELECT string_agg(username, ' ' ORDER BY username COLLATE \\\"C\\\") FROM service_accounts WHERE username LIKE 'svc.anycast-%')\"")"
check "Patroni: east1b a standby" "east1b=quorum east2=leader west=quorum" \
    "$(until_eq 60 "east1b=quorum east2=leader west=quorum" members east2)"
check_status "east1b: --status: the primary isn't east1b, which is ready to take it back" east1b \
    '^1 east1b: WARNING - Patroni: the primary is east2, not east1b; east1b is ready \(patronictl (-c /etc/patroni/yubikey\.yml )?switchover --candidate east1b\)'
check_match "the switchover: patronictl's answer" 'Successfully switched over to "east1b"' \
    "$(on east1b 'patronictl -c /etc/patroni/yubikey.yml switchover --candidate east1b --force 2>&1')"
check "the primary moved to east1b" "east1b=leader east2=quorum west=quorum" \
    "$(until_eq 60 "east1b=leader east2=quorum west=quorum" members east1b)"
check "rtr1: all three advertise" "west,east1b,east2 west,east1b,east2" \
    "$(until_eq 60 "west,east1b,east2 west,east1b,east2" routes rtr1)"
# (its last check may be from during the switchover)
check_match "east1b's check logs in over RADIUS and TACACS+" '^ACCEPT in [0-9]+ ms; TACACS\+ PASS' \
    "$(until_match 30 '^ACCEPT in [0-9]+ ms; TACACS\+ PASS' on east1b '/opt/radiator-yubikey/yubikey-anycast.sh status | sed -n "s/^last check: //p"')"
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
at_once status_ok "${SITES[@]}"

echo
echo "Turnkey 4: $pass passed, $fail failed"
[[ $fail == 0 ]]
