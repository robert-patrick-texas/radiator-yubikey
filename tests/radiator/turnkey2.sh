#!/usr/bin/env bash
#
# turnkey2.sh - The second half of the turn-key tests. turnkey.sh has the
# first; each has its own lab, so the two run at the same time. Three fresh
# Ubuntu 26.04 servers set up as in turnkey.sh, with a YubiKey user and a
# service account; then two servers lost (East1 and East2: West in
# partition mode, then setup.sh --alone on it, refused while they answer,
# without a terminal and when not answered yes, and again with --yes; the
# two set up again at once, the counters of West's logins in between kept,
# the primary moved back); --reset on all three, then the last backup
# restored into the new cluster; then servers replaced (West moved to new
# addresses, after --reset on it; East1, lost while the primary, replaced
# by east1b, a new name and addresses): site.toml, the routers, setup.sh on
# the two that stay (etcd with quorum only, the anycast checks swapped by
# the primary), then on the new one (the old etcd member removed), the
# primary moved to the new first server.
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

echo "== Three servers, set up as in turnkey.sh"
site_toml '' | docker run --rm -i -v "$L-lab:/lab" "$image" bash -c 'cat >/lab/site.toml' || exit 1
out=$(gen '-p /lab/pkgs site.toml'); rc=$?
check "yubikey-turnkey makes the folders" 0 "$rc"
[[ $rc == 0 ]] || { printf '%s\n' "$out"; exit 1; }
CORE_SECRET=$(secret "device|$NAS4|secret") CORE_KEY=$(secret "device|$NAS4|tacacs_key")
lab_machines
for n in "${SITES[@]}"; do on "$n" "cp -a /lab/out/$n /root/turnkey && chmod 700 /root/turnkey" || exit 1; done
for n in "${SITES[@]}"; do
    on "$n" '/root/turnkey/setup.sh' >"$work/$n.log" 2>&1 &
    echo $! >"$work/$n.pid"
done
for n in "${SITES[@]}"; do
    wait "$(cat "$work/$n.pid")"; rc=$?
    check "$n: setup.sh" "0 $n is set up." "$rc $(tail -1 "$work/$n.log")"
    if [[ $rc != 0 ]]; then echo "--- $n's setup.sh:"; cat "$work/$n.log"; fi
done
check "Patroni: East1 leads, the others confirm its commits" "east1=leader east2=quorum west=quorum" \
    "$(until_eq 30 "east1=leader east2=quorum west=quorum" members)"
# The admin's YubiKey user and service account, as in turnkey.sh, from the
# device's machine.
on nas 'cp /lab/out/admin/ca.crt /root/.yubikey-ca.crt && install -m 0600 /lab/out/admin/pgpass /root/.pgpass' || exit 1
admin "import - <<'EOF'
alice,vvccccbbcdef,4a6f8e2d1c3b,$K1,s3cr3t,1
EOF
" >/dev/null 2>&1 || exit 1
printf '%s\n' 'backup-password-1234' | admin 'service add svc.backup' >/dev/null 2>&1
for a in 'member add netadmins alice' 'group add backup' 'member add backup svc.backup' 'access set backup core 15'; do
    admin "$a" >/dev/null 2>&1 </dev/null
done
ALICE=(vvccccbbcdef 4a6f8e2d1c3b)
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
check "svc.backup logs in over TACACS+" PASS "$(tac "$ANY4" "$CORE_KEY" "$NAS4" authen svc.backup backup-password-1234)"
check "rtr1: all three advertise" "west,east1,east2 west,east1,east2" \
    "$(until_eq 60 "west,east1,east2 west,east1,east2" routes rtr1)"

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
for n in east1 east2; do
    server "$n" && booted "$n" && lab_route "$n" || exit 1
    on "$n" "cp -a /lab/out/$n /root/turnkey && chmod 700 /root/turnkey" || exit 1
done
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
on east1 'patronictl -c /etc/patroni/18-main.yml switchover --candidate east1 --force >/dev/null 2>&1'
check "the primary moved back to East1" "east1=leader east2=quorum west=quorum" \
    "$(until_eq 60 "east1=leader east2=quorum west=quorum" members)"
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
for n in "${SITES[@]}"; do check_status "$n: --status OK" "$n" "^0 $n: OK\$"; done

echo
echo "== Start over: --reset on all three, then setup.sh again"
# (East1's backups now: the one its setup.sh made when it was rebuilt, and
# perhaps one from the daily timer, at about 03:00.)
backups=$(on east1 'cd /var/backups && ls yubikey-db.cms.* | paste -sd" "')
for n in "${SITES[@]}"; do
    out=$(on "$n" "/root/turnkey/setup.sh --reset $n"); rc=$?
    check "$n: setup.sh --reset" "0 gone" "$rc $(on "$n" '[[ -e /var/lib/etcd/default || -e /var/lib/postgresql/18/main ]] && echo there || echo gone')"
    [[ $rc == 0 ]] || printf '%s\n' "$out"
done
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
otp "${ALICE[@]}"
check "alice logs in again" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
check "the groups are back: svc.backup over TACACS+" PASS "$(tac "$ANY4" "$CORE_KEY" "$NAS4" authen svc.backup backup-password-1234)"
sleep 10
check "rtr1: all three still advertise" "west,east1,east2 west,east1,east2" \
    "$(until_eq 30 "west,east1,east2 west,east1,east2" routes rtr1)"
for n in "${SITES[@]}"; do check_status "$n: --status OK" "$n" "^0 $n: OK\$"; done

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
server west && booted west && lab_route west || exit 1
on west "cp -a /lab/out/west /root/turnkey && chmod 700 /root/turnkey" || exit 1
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
for n in "${SITES[@]}"; do check_status "$n: --status OK" "$n" "^0 $n: OK\$"; done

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
server east1b && booted east1b && lab_route east1b || exit 1
on east1b "cp -a /lab/out/east1b /root/turnkey && chmod 700 /root/turnkey" || exit 1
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
    '^1 east1b: WARNING - Patroni: the primary is east2, not east1b; east1b is ready \(patronictl switchover --candidate east1b\)'
check_match "the switchover: patronictl's answer" 'Successfully switched over to "east1b"' \
    "$(on east1b 'patronictl -c /etc/patroni/18-main.yml switchover --candidate east1b --force 2>&1')"
check "the primary moved to east1b" "east1b=leader east2=quorum west=quorum" \
    "$(until_eq 60 "east1b=leader east2=quorum west=quorum" members east1b)"
check "rtr1: all three advertise" "west,east1b,east2 west,east1b,east2" \
    "$(until_eq 60 "west,east1b,east2 west,east1b,east2" routes rtr1)"
# (its last check may be from during the switchover)
check_match "east1b's check logs in over RADIUS and TACACS+" '^ACCEPT in [0-9]+ ms; TACACS\+ PASS' \
    "$(until_match 30 '^ACCEPT in [0-9]+ ms; TACACS\+ PASS' on east1b '/opt/radiator-yubikey/yubikey-anycast.sh status | sed -n "s/^last check: //p"')"
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
for n in "${SITES[@]}"; do check_status "$n: --status OK" "$n" "^0 $n: OK\$"; done

echo
echo "Turnkey 2: $pass passed, $fail failed"
[[ $fail == 0 ]]
