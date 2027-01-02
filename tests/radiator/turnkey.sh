#!/usr/bin/env bash
#
# turnkey.sh - Test yubikey-turnkey the way its runbook says to use it: make
# the folders from a site.toml, copy each to a fresh Ubuntu server
# (systemd, and nothing else installed), run setup.sh on the three at the
# same time, and check what they set up, from a device and from the
# routers.
#
# Usage: tests/radiator/turnkey.sh IMAGE DIR
#   IMAGE  the test image that run.sh builds: it runs the generator (as the
#          admins' machine), the routers (FRR) and the device
#   DIR    the Radiator packages, as for run.sh
#
# The lab, on the Docker network yk-tk (172.16.99.0/24, fd53:99::/64):
#   yk-tk-east1  .11  the usual primary         router: rtr1
#   yk-tk-east2  .12                            router: rtr1
#   yk-tk-west   .13  the last resort           routers: rtr1 and rtr2
#   yk-tk-rtr1   .2   FRR, preferring West, then East1, then East2; also on
#                     yk-tk-nas (172.16.100.0/24, fd53:100::/64) as .2
#   yk-tk-rtr2   .3   FRR, West's second router
#   yk-tk-nas    172.16.100.10 on yk-tk-nas: a device in device group core,
#                     and the admins' machine (the admin subnet)
# The servers start from the image yk-turnkey-base:UBUNTU (turnkey-base.Dockerfile:
# ubuntu:UBUNTU, with UBUNTU from versions.env, systemd and iproute2, and
# setup.sh's packages in apt's cache), so setup.sh installs everything with
# apt-get (it needs network access for apt-get update and PostgreSQL's
# repository); Radiator's and radiator-yubikey's packages come from
# yubikey-turnkey --packages.
# Each run builds the image under a tag of its own (see turnkey-lib.sh).
#
# Checks: the generator's output and --check; setup.sh --check; setup.sh on
# the three at once; the cluster, the anycast check and the BGP sessions;
# logins at the anycast addresses over RADIUS and TACACS+, IPv4 and IPv6,
# as a YubiKey user and a service account, refused for a group without
# access to the device's group and from an unknown device (the catch-all);
# West withdrawn from both of its routers when only its TACACS+ login
# fails, and when its check stops, but not when its check restarts;
# setup.sh --status, when all is well and
# when etcd, a router, the primary, the anycast check or the folder isn't;
# the health checks for monitoring, polled from the monitoring host (the
# device's machine): the whole stack, each format, the logins' times, the
# checks that need root through the sudo rule, no answer to another
# address, the firewall, and a poll's state when etcd, a router or a login
# fails;
# the backups (setup.sh's first, the daily ones on a standby, how many it
# keeps, --status when one is old or the timer is off, a check on the
# admin's machine, a restore on the primary: what it undoes, the counters
# and the anycast checks' keys it keeps, and a refusal on a standby); the
# firewall; setup.sh run again (nothing changes or restarts); a reboot; a
# new device and a platform of the site's own, from site.toml; a central
# syslog server (rsyslog on the admins' machine, over RELP with TLS: the
# records of the three servers, what the filter leaves out, the server away
# and back, the health check's row, and all of it gone again at the end);
# new certificates; and new passwords and keys
# (yubikey-turnkey --rotate: a standby run first waits for the primary,
# logins every second all along, replication with the new password, a
# switchover, the admin's old and new passwords and their own kept, a
# device's new key). More labs have the rest, each its own, so that they
# run at the same time: turnkey2.sh two servers lost and servers started
# over with --reset, turnkey3.sh servers rebuilt, turnkey4.sh servers
# replaced, turnkey5.sh maintenance and etcd down. The lab itself is in
# turnkey-lib.sh, with theirs and upgrade.sh's.
#
# Needs Docker, usable without sudo. KEEP=1 leaves the containers running,
# and the tag of the servers' image. Exits 0 when every check passes.

# shellcheck disable=SC2016  # the containers' shells expand the commands given to "on"

set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname -- "$(dirname -- "$here")")
[[ $# -eq 2 && -d $2 ]] || { echo "usage: tests/radiator/turnkey.sh IMAGE DIR" >&2; exit 2; }
image=$1
# shellcheck disable=SC2034  # for turnkey-lib.sh
rads=$(cd -- "$2" && pwd) LAB=tk NET=99
# shellcheck source=tests/radiator/turnkey-lib.sh disable=SC1091
. "$here/turnkey-lib.sh"
lab_start

lab_prepare
# The device's machine is the monitoring host too.
MONITORING="[monitoring]
hosts = [\"$NAS4\", \"$NAS6\"]"
site_toml "$MONITORING" | docker run --rm -i -v "$L-lab:/lab" "$image" bash -c 'cat >/lab/site.toml' || exit 1

echo "== The generator"
out=$(gen '-p /lab/pkgs site.toml'); rc=$?
check "yubikey-turnkey makes the folders" 0 "$rc"
[[ $rc == 0 ]] || { printf '%s\n' "$out"; exit 1; }
check "secrets.toml is the admin's only" 600 "$(lab 'stat -c %a /lab/secrets.toml')"
check "out/ is the admin's only" 700 "$(lab 'stat -c %a /lab/out')"
check "a server's folder has setup.sh and the packages" \
    "install.sh radiator radiator-radius-utilxs radiator-yubikey setup.sh" \
    "$(lab 'cd /lab/out/west && ls *.deb install.sh setup.sh | sed "s/_.*//" | sort -u | paste -sd" "')"
check "--check: up to date" "0 up to date" \
    "$(lab 'cd /lab && python3 /repo/yubikey-turnkey --check -p /lab/pkgs site.toml >/tmp/o; echo $? $(sed "s/.*: //" /tmp/o)')"
check "the same input gives the same output" "out: up to date" "$(gen '-p /lab/pkgs site.toml')"

CORE_SECRET=$(secret "device|$NAS4|secret") CORE_KEY=$(secret "device|$NAS4|tacacs_key")
CORE6_SECRET=$(secret "device|$NAS6|secret") CORE6_KEY=$(secret "device|$NAS6|tacacs_key")
CATCH_KEY=$(secret 'catch_all|tacacs_key')

lab_machines

echo
echo "== setup.sh"
for n in "${SITES[@]}"; do on "$n" "cp -a /lab/out/$n /root/turnkey && chmod 700 /root/turnkey" || exit 1; done
# fresh_check NAME: setup.sh --check on NAME, a fresh server.
fresh_check() {
    local out rc
    out=$(on "$1" '/root/turnkey/setup.sh --check'); rc=$?
    check "$1: setup.sh --check on a fresh server" "0 Nothing to fix." "$rc $(tail -1 <<<"$out")"
    [[ $rc == 0 ]] || printf '%s\n' "$out"
}
at_once fresh_check "${SITES[@]}"
start=$SECONDS
for n in "${SITES[@]}"; do
    on "$n" '/root/turnkey/setup.sh' >"$work/$n.log" 2>&1 &
    echo $! >"$work/$n.pid"
done
for n in "${SITES[@]}"; do
    wait "$(cat "$work/$n.pid")"; rc=$?
    check "$n: setup.sh" "0 $n is set up." "$rc $(tail -1 "$work/$n.log")"
    if [[ $rc != 0 ]]; then echo "--- $n's setup.sh:"; cat "$work/$n.log"; fi
done
echo "(the three setup.sh took $((SECONDS - start)) s)"
for n in "${SITES[@]}"; do sed -n '/== report/,$p' "$work/$n.log" | sed "s/^/$n: /"; done

check "west: /etc/hosts has the three servers, IPv4 only" \
    "${IP[east1]} east1.$DOMAIN east1|${IP[east2]} east2.$DOMAIN east2|${IP[west]} west.$DOMAIN west" \
    "$(on west 'sed -n "/^# BEGIN yubikey-turnkey/,/^# END/{/^#/d;p}" /etc/hosts' | tr '\t' ' ' | paste -sd'|')"
check "and the host name no other address" "" "$(on west 'grep -v "^#" /etc/hosts | grep -wn west | grep -v "${IP[west]}"')"

echo
echo "== The cluster and the anycast check"
check "Patroni: East1 leads, the others confirm its commits" "east1=leader east2=quorum west=quorum" \
    "$(until_eq 30 "east1=leader east2=quorum west=quorum" members)"
# anycast_up NAME: NAME's anycast check advertises, its last check logged
# in, and partition mode is in normal mode.
anycast_up() {
    check "$1: the anycast check advertises" advertised \
        "$(until_eq 30 advertised on "$1" '/opt/radiator-yubikey/yubikey-anycast.sh status | head -1 | cut -d" " -f1')"
    check_match "$1: its last check logged in over RADIUS and TACACS+" '^ACCEPT in [0-9]+ ms; TACACS\+ PASS in [0-9]+ ms' \
        "$(until_match 30 '^ACCEPT in [0-9]+ ms; TACACS\+ PASS in [0-9]+ ms' on "$1" '/opt/radiator-yubikey/yubikey-anycast.sh status | sed -n "s/^last check: //p"')"
    check "$1: partition mode, normal" "normal" \
        "$(on "$1" '/opt/radiator-yubikey/yubikey-partition.sh status | head -1 | cut -d" " -f1')"
}
at_once anycast_up "${SITES[@]}"
check "rtr1: the routes of all three, West first" "west,east1,east2 west,east1,east2" \
    "$(until_eq 30 "west,east1,east2 west,east1,east2" routes rtr1)"
check "rtr2 (West's second router): West's routes" "west west" "$(until_eq 30 "west west" routes rtr2)"
check "rtr1: BGP and BFD with the three servers, IPv4 and IPv6" "BGP 6, BFD 6" "$(until_eq 30 "BGP 6, BFD 6" sessions rtr1)"
check "west: BGP sessions with both routers" "BGP 4, BFD 4" "$(until_eq 30 "BGP 4, BFD 4" sessions west)"
# FRR takes BFD echo packets by default (50 ms), but a server doesn't return
# them: a router that uses echo, as Cisco IOS does, would drop BFD and BGP.
check "rtr1: the servers tell it to send no BFD echo" "0 0 0 0 0 0" \
    "$(on rtr1 "vtysh -c 'show bfd peers json' | python3 -c '
import json, sys
print(*(p.get(\"remote-echo-receive-interval\") for p in json.load(sys.stdin)))'")"

echo
echo "== setup.sh --status"
all_well() { check_status "$1: --status: all is well" "$1" "^0 $1: OK\$"; }
at_once all_well "${SITES[@]}"
on east1 'cat /tmp/status.out' | sed 's/^/east1: /'
echo "(east1's --status took $(on east1 's=$(date +%s%N); /root/turnkey/setup.sh --status >/dev/null; echo $((($(date +%s%N) - s) / 1000000))') ms)"
check "every line ok" 0 "$(on east1 'tail -n +3 /tmp/status.out | grep -cv "^  ok    "')"
check "west: the package's copy, without the folder" "0 west: OK" \
    "$(on west 'mv /root/turnkey /root/turnkey.away
                /opt/radiator-yubikey/yubikey-turnkey-setup.sh --status >/tmp/status.out 2>&1; echo "$? $(head -1 /tmp/status.out)"
                mv /root/turnkey.away /root/turnkey')"
check "not as root: UNKNOWN" "3 UNKNOWN - run it as root (sudo /opt/radiator-yubikey/yubikey-turnkey-setup.sh --status)" \
    "$(on west 'out=$(runuser -u nobody -- /opt/radiator-yubikey/yubikey-turnkey-setup.sh --status); echo "$? $out"')"

echo
echo "== The health checks for monitoring"
# hpoll WHERE ARGS...: yubikey-health.sh --poll ARGS... on WHERE (nas, the
# monitoring host, with the repository's copy; or a server, with the
# package's), then its exit status, as "[exit N]".
hpoll() {
    local where=$1 script=/opt/radiator-yubikey/yubikey-health.sh
    shift
    [[ $where == nas ]] && script=/repo/yubikey-health.sh
    on "$where" "bash $script --poll $* 2>&1; echo \"[exit \$?]\""
}
# health_ok NAME: NAME's whole stack OK, polled from the monitoring host,
# over IPv4 and IPv6.
health_ok() {
    local out
    out=$(hpoll nas "${IP[$1]} -f nagios")
    check_match "$1: a poll over IPv4: all OK, with the logins' times" \
        '^YUBIKEY OK - all 15 checks pass \| radius=[0-9]+ms;500;2000;0 tacacs=[0-9]+ms;500;2000;0 .*\[exit 0\]$' "$out"
    check_match "$1: over IPv6" '^YUBIKEY OK - all 15 checks pass .*\[exit 0\]$' "$(hpoll nas "${IP6[$1]} -f nagios")"
}
at_once health_ok "${SITES[@]}"
out=$(hpoll nas "${IP[east1]}")
check_match "east1: the table" '^east1: OK - all 15 checks pass' "$out"
check_match "the RADIUS login at 127.0.0.1, as the anycast check's account" \
    'RADIUS +OK +[0-9]+ ms +svc\.anycast-east1 at 127\.0\.0\.1:1812: ACCEPT' "$out"
check_match "the TACACS+ login" 'TACACS\+ +OK +[0-9]+ ms +svc\.anycast-east1 at 127\.0\.0\.1:49: PASS' "$out"
check_match "BGP and the anycast check, through the sudo rule" 'BGP +OK +2 of 2 up .*anycast +OK +advertised' "$out"
check_match "Patroni and PostgreSQL, with no database login" \
    'Patroni +OK +Leader .*PostgreSQL +OK +primary +accepting connections; .*its connections: needs root' "$out"
check_match "etcd, through the sudo rule" 'etcd +OK +3 of 3 healthy' "$out"
[[ $out =~ RADIUS ]] || printf '%s\n' "$out"
out=$(hpoll nas "${IP[west]} -f checkmk")
check_match "west: Checkmk's local section" $'^<<<local:sep\\(0\\)>>>\n0 "radiator-yubikey RADIUS" radius=' "$out"
check "the service's user, its settings and its sudo rule" \
    "/nonexistent:/usr/sbin/nologin 640 root:yubikey-health 440 root:root" \
    "$(on east1 'echo $(getent passwd yubikey-health | cut -d: -f6,7) $(stat -c "%a %U:%G" /etc/radiator/health.conf /etc/sudoers.d/yubikey-health)')"
check_match "the service runs the checks that need root through sudo, as yubikey-health" '^[1-9]' \
    "$(on east1 'journalctl --no-pager -o cat | grep -c "yubikey-health.*/opt/radiator-yubikey/yubikey-health\.sh --root"')"
check_match "east1, from itself: 127.0.0.1" '^YUBIKEY OK .*\[exit 0\]$' "$(hpoll east1 '127.0.0.1 -f nagios')"
check_match "and ::1" '^YUBIKEY OK .*\[exit 0\]$' "$(hpoll east1 '::1 -f nagios')"
check "from its own address, which isn't in its list: no answer" \
    "YUBIKEY UNKNOWN - no answer from ${IP[east1]}:4812: the service is off there, this host is not in its ALLOW, or its settings are wrong (journalctl -u 'yubikey-health@*' there)|[exit 3]" \
    "$(hpoll east1 "${IP[east1]} -f nagios" | paste -sd'|')"
check "the firewall lets the monitoring host in, IPv4 and IPv6" "1 1" \
    "$(on east1 'echo $(iptables -S INPUT | grep -c -- "--dport 4812") $(ip6tables -S INPUT | grep -c -- "--dport 4812")')"
check "and not rtr2" "timeout" \
    "$(on rtr2 "timeout 3 bash -c 'exec 3<>/dev/tcp/${IP[east1]}/4812' 2>/dev/null && echo open || { [[ \$? == 124 ]] && echo timeout || echo refused; }")"
check_match "setup.sh --status: the socket listens" '^  ok    health checks: listening on TCP port 4812, for this server and ' \
    "$(on east1 'grep "health checks:" /tmp/status.out')"

echo
echo "== Logins at the anycast addresses"
# The admin, from the device's machine (in the admin subnet), with the files
# from out/admin.
on nas 'cp /lab/out/admin/ca.crt /root/.yubikey-ca.crt && install -m 0600 /lab/out/admin/pgpass /root/.pgpass' || exit 1
out=$(admin "import - <<'EOF'
alice,vvccccbbcdef,4a6f8e2d1c3b,$K1,s3cr3t,1
bob,vvccccbbcdeg,4a6f8e2d1c3c,$K1,s3cr3t,1
EOF
") || printf '%s\n' "$out"
check "the admin loads YubiKeys over TLS, from the admin subnet" "Imported 2 row(s)" "$(grep -o 'Imported 2 row(s)' <<<"$out")"
printf '%s\n' 'backup-password-1234' | admin 'service add svc.backup' >/dev/null 2>&1
for a in 'member add netadmins alice' 'member add helpdesk bob' 'group add backup' 'member add backup svc.backup' \
         'access set backup core 15'; do
    admin "$a" >/dev/null 2>&1 </dev/null
done
ALICE=(vvccccbbcdef 4a6f8e2d1c3b) BOB=(vvccccbbcdeg 4a6f8e2d1c3c)
otp "${ALICE[@]}"
check "RADIUS over IPv4: alice (netadmins) on a core device" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
otp "${ALICE[@]}"
check "RADIUS over IPv6" "ACCEPT from $ANY6" "$(radius "$ANY6" "$CORE6_SECRET" alice "s3cr3t:$OTP")"
otp "${ALICE[@]}"
check "TACACS+ over IPv4: alice" PASS "$(tac "$ANY4" "$CORE_KEY" "$NAS4" authen alice "s3cr3t:$OTP")"
otp "${ALICE[@]}"
check "TACACS+ over IPv6" PASS "$(tac "$ANY6" "$CORE6_KEY" "$NAS6" authen alice "s3cr3t:$OTP")"
check "TACACS+ authorization: netadmins' level 15" "PASS_ADD priv-lvl=15" \
    "$(tac "$ANY4" "$CORE_KEY" "$NAS4" author alice service=shell,cmd*)"
otp "${BOB[@]}"
check "bob (helpdesk, access devices only) on a core device: RADIUS" "REJECT from $ANY4" \
    "$(radius "$ANY4" "$CORE_SECRET" bob "s3cr3t:$OTP")"
otp "${BOB[@]}"
check "and TACACS+" FAIL "$(tac "$ANY4" "$CORE_KEY" "$NAS4" authen bob "s3cr3t:$OTP")"
check "the service account svc.backup over TACACS+" PASS "$(tac "$ANY4" "$CORE_KEY" "$NAS4" authen svc.backup backup-password-1234)"
check "and over RADIUS" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" svc.backup backup-password-1234)"
check "west: both in the records, in their folder; the rotation is the package's" \
    "2750 radiator:adm|tacacs accepted svc.backup|radius accepted svc.backup|same" \
    "$(on west 'd=/var/log/radiator/records; stat -c "%a %U:%G" $d
        tail -n 2 $d/logins.log | sed -E "s/.*\"protocol\":\"([a-z]*)\",\"event\":\"([a-z]*)\",\"user\":\"([a-z.]*)\".*/\1 \2 \3/"
        cmp /etc/logrotate.d/radiator-yubikey /opt/radiator-yubikey/radiator-yubikey.logrotate && echo same' | paste -sd'|')"
on nas "ip addr add $D4.20/24 dev eth0" || exit 1
check "an unknown device (the catch-all, device group unlisted): no access" FAIL \
    "$(tac "$ANY4" "$CATCH_KEY" $D4.20 authen svc.backup backup-password-1234)"
admin 'access set backup unlisted 1' >/dev/null 2>&1 </dev/null
check "with access to unlisted" PASS "$(tac "$ANY4" "$CATCH_KEY" $D4.20 authen svc.backup backup-password-1234)"
check "the check's user is refused from a device" "REJECT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" anycast-west x:y)"

echo
echo "== Backups"
for n in "${SITES[@]}"; do
    check "$n: setup.sh made the first backup, for the group adm" "640 root:adm" \
        "$(on "$n" 'stat -c "%a %U:%G" /var/backups/yubikey-db.cms.0')"
    check_match "$n: the daily timer, next at about 03:00" '^active .* 03:[0-3][0-9]:[0-9]{2} ' \
        "$(on "$n" 'echo "$(systemctl is-active yubikey-backup.timer) $(systemctl show -P NextElapseUSecRealtime yubikey-backup.timer)"')"
done
check "west: secrets.toml, encrypted, from the folder" same \
    "$(on west 'cmp -s /var/backups/yubikey-turnkey-secrets.toml.cms /lab/out/secrets.toml.cms && echo same')"
for _ in 1 2 3; do on west 'systemctl start yubikey-backup.service'; done
check "west: three more, as the timer makes them: it keeps 3" "yubikey-db.cms.0 yubikey-db.cms.1 yubikey-db.cms.2" \
    "$(on west 'cd /var/backups && ls yubikey-db.cms.* | paste -sd" "')"
check_match "west: from its own PostgreSQL, a standby" '^made /var/backups/yubikey-db\.cms\.0 \([0-9]+ KB, of database yubikey on a standby\); keeping 3$' \
    "$(on west 'journalctl -u yubikey-backup -o cat | grep "^made" | tail -1')"
check_status "west: --status OK" west '^0 west: OK$'
check_match "with its line" '^  ok    backups: the newest backup is 0 min old, 3 of 3 kept$' "$(on west 'grep "backups:" /tmp/status.out')"
on east2 'touch -d "-30 hours" /var/backups/yubikey-db.cms.0'
check_status "east2: the newest 30 hours old: WARNING" east2 \
    '^1 east2: WARNING - backups: the newest backup is 30 h old: none was made in the last 26 hours'
on east2 'systemctl start yubikey-backup.service'
check_status "a new one: OK" east2 '^0 east2: OK$'
on east2 'systemctl stop yubikey-backup.timer'
check_status "the timer stopped: WARNING" east2 '^1 east2: WARNING - backups: the daily timer is off'
on east2 'systemctl start yubikey-backup.timer'
check_status "started: OK" east2 '^0 east2: OK$'

# The admin fetches east1's newest, checks it, and decrypts it on their
# machine, with the key (in /lab); the dump goes to the primary.
on east1 'systemctl start yubikey-backup.service'
fetch east1 /var/backups/yubikey-db.cms.0 /root/east1.cms
out=$(on nas 'bash /repo/yubikey-backup.sh check --key /lab/backup.key --passin pass:lab-only /root/east1.cms')
check_match "the admin's machine: it decrypts and reads back whole" \
    '^/root/east1\.cms: a whole backup of the YubiKey database, made [0-9-]+ [0-9:]+ UTC \(PostgreSQL '"$POSTGRESQL" "$(head -1 <<<"$out")"
check "with the YubiKeys, the service accounts and the groups" \
    "  it holds 5 YubiKeys (of 5 users), 4 service accounts, 4 groups" "$(tail -1 <<<"$out")"
on nas 'bash /repo/yubikey-backup.sh decrypt --key /lab/backup.key --passin pass:lab-only /root/east1.cms /root/east1.dump >/dev/null' \
    || exit 1
put /root/east1.dump east1 /root/east1.dump
put /root/east1.dump east2 /root/east1.dump
# Since that backup: alice logs in (her counters move ahead), bob's YubiKey
# is deleted, svc.backup leaves the group backup, and West's check renews
# its key.
otp "${ALICE[@]}"
USED=$OTP
check "alice logs in after the backup" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$USED")"
admin 'delete bob vvccccbbcdeg' >/dev/null 2>&1 </dev/null
admin 'member delete backup svc.backup' >/dev/null 2>&1 </dev/null
check_match "west's check renews its key" '^renewed the key of anycast-west' \
    "$(on west 'systemctl stop yubikey-anycast && /opt/radiator-yubikey/yubikey-anycast.sh renew; systemctl start yubikey-anycast')"
check "east2, a standby: no restore there" \
    "3 yubikey-backup.sh: error: this server's PostgreSQL is a standby: restore on the primary" \
    "$(on east2 'out=$(/opt/radiator-yubikey/yubikey-backup.sh restore --yes /root/east1.dump 2>&1); echo "$? $out"')"
out=$(on east1 '/opt/radiator-yubikey/yubikey-backup.sh restore --yes /root/east1.dump 2>&1'); rc=$?
check "east1, the primary: the restore" 0 "$rc"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check "it says that bob's YubiKey comes back" "  YubiKeys deleted since the backup, which come back: bob vvccccbbcdeg" \
    "$(grep '^  YubiKeys' <<<"$out")"
check "and the group's member" "  Groups changed since the backup, which are put back as they were: backup (members)" \
    "$(grep '^  Groups' <<<"$out")"
check "it keeps alice's counters, and the three checks' keys" \
    "Kept the counters of 1 YubiKey(s) that were ahead, and the keys of 3 anycast check(s)." "$(tail -1 <<<"$out")"
check "alice's OTP from after the backup: still refused" "REJECT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$USED")"
otp "${ALICE[@]}"
check "her next one: accepted" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
check "bob's YubiKey is back" 1 "$(admin 'list bob' 2>/dev/null </dev/null | grep -c vvccccbbcdeg)"
check "svc.backup is in the group backup again" PASS "$(tac "$ANY4" "$CORE_KEY" "$NAS4" authen svc.backup backup-password-1234)"
sleep 10
check "west's renewed key stays: all three still advertise" "west,east1,east2 west,east1,east2" \
    "$(until_eq 30 "west,east1,east2 west,east1,east2" routes rtr1)"
check_match "west's check logs in" '^ACCEPT in [0-9]+ ms; TACACS\+ PASS' \
    "$(on west '/opt/radiator-yubikey/yubikey-anycast.sh status | sed -n "s/^last check: //p"')"
check_status "east1: --status OK" east1 '^0 east1: OK$'

echo
echo "== West withdraws when only its TACACS+ login fails, from both routers"
admin 'service disable svc.anycast-west' >/dev/null 2>&1 </dev/null
check "rtr1: West gone" "east1,east2 east1,east2" "$(until_eq 40 "east1,east2 east1,east2" routes rtr1)"
check "rtr2: West gone" "- -" "$(until_eq 10 "- -" routes rtr2)"
check_match "west's check: RADIUS works, TACACS+ refused" '^ACCEPT in [0-9]+ ms; TACACS\+ FAIL in [0-9]+ ms: No such user' \
    "$(on west '/opt/radiator-yubikey/yubikey-anycast.sh status | sed -n "s/^last check: //p"')"
check_status "west: --status: CRITICAL, withdrawn" west '^2 west: CRITICAL - anycast: withdrawn since .*TACACS\+ FAIL'
check_match "a poll of west: CRITICAL, the TACACS+ login refused" '^YUBIKEY CRITICAL - .*TACACS\+: .*FAIL.*\[exit 2\]$' \
    "$(until_match 30 '^YUBIKEY CRITICAL - .*TACACS\+: .*FAIL.*\[exit 2\]$' hpoll nas "${IP[west]} -f nagios")"
otp "${ALICE[@]}"
check "RADIUS at the anycast address: East1 answers" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
admin 'service enable svc.anycast-west' >/dev/null 2>&1 </dev/null
check "West back on rtr1" "west,east1,east2 west,east1,east2" "$(until_eq 40 "west,east1,east2 west,east1,east2" routes rtr1)"
check "and on rtr2" "west west" "$(until_eq 10 "west west" routes rtr2)"
on west 'systemctl stop yubikey-anycast'
check "West's check stopped: gone from rtr2 at once" "- -" "$(until_eq 10 "- -" routes rtr2)"
on west 'systemctl start yubikey-anycast'
check "and back" "west west" "$(until_eq 30 "west west" routes rtr2)"
# A restart of the check, unlike the stop above, never takes the addresses
# off lo: ip monitor sees each removal, however short.
check "West's check restarted: a new process, no address removed from lo, both there to stay" "new 0 2" \
    "$(on west 'pid=$(systemctl show -P MainPID yubikey-anycast)
                ip monitor address dev lo >/run/lo.monitor & mon=$!
                sleep 1
                systemctl restart yubikey-anycast
                for _ in $(seq 60); do /opt/radiator-yubikey/yubikey-anycast.sh status >/dev/null && break; sleep 0.5; done
                sleep 1
                kill "$mon"
                [[ $(systemctl show -P MainPID yubikey-anycast) != "$pid" ]] && echo new
                grep -c "^Deleted" /run/lo.monitor
                ip -o addr show dev lo | grep -c "scope global.*valid_lft forever"' | paste -sd' ')"

echo
echo "== What --status sees"
on east2 'systemctl stop etcd'
check_status "etcd stopped on east2: east1 warns" east1 '^1 east1: WARNING - etcd: 2 of 3 members healthy \(not east2\)$'
check_match "and a poll of east1 warns" '^YUBIKEY WARNING - .*etcd: not healthy: east2.*\[exit 1\]$' \
    "$(until_match 30 '^YUBIKEY WARNING - .*etcd: not healthy: east2.*\[exit 1\]$' hpoll nas "${IP[east1]} -f nagios")"
check_status "east2: CRITICAL" east2 '^2 east2: CRITICAL - not running: etcd .*etcd: 2 of 3 members healthy \(not east2\)'
on east2 'systemctl start etcd'
check_status "etcd started: east2 OK" east2 '^0 east2: OK$'
on rtr2 'systemctl stop frr'
check_status "rtr2 stopped: west warns" west '^1 west: WARNING - BGP: .*Established.*(Active|Connect|Idle)'
check_match "and a poll of west warns" '^YUBIKEY WARNING - .*BGP: .*\[exit 1\]$' \
    "$(until_match 30 '^YUBIKEY WARNING - .*BGP: .*\[exit 1\]$' hpoll nas "${IP[west]} -f nagios")"
on rtr2 'systemctl start frr'
check_status "rtr2 back: west OK" west '^0 west: OK$'
on east1 'patronictl -c /etc/patroni/yubikey.yml switchover --candidate east2 --force >/dev/null 2>&1'
check "the primary moved to east2" "east1=quorum east2=leader west=quorum" \
    "$(until_eq 60 "east1=quorum east2=leader west=quorum" members)"
check_status "east1 warns: the primary isn't east1, which is ready to take it back" east1 \
    '^1 east1: WARNING - Patroni: the primary is east2, not east1; east1 is ready \(patronictl (-c /etc/patroni/yubikey\.yml )?switchover --candidate east1\)'
check_match "the switchover back: patronictl's answer" 'Successfully switched over to "east1"' \
    "$(on east1 'patronictl -c /etc/patroni/yubikey.yml switchover --candidate east1 --force 2>&1')"
check "and back to east1" "east1=leader east2=quorum west=quorum" \
    "$(until_eq 60 "east1=leader east2=quorum west=quorum" members)"
check_status "east1: OK" east1 '^0 east1: OK$'

echo
echo "== The firewall"
check "east1: INPUT drops what isn't allowed" "-P INPUT DROP" "$(on east1 'iptables -S INPUT | head -1')"
check "and IPv6" "-P INPUT DROP" "$(on east1 'ip6tables -S INPUT | head -1')"
check "ufw isn't running" "inactive" "$(on east1 'systemctl is-active ufw')"
check "PostgreSQL from outside the admin subnet (rtr2): no answer" "timeout" \
    "$(on rtr2 "timeout 3 bash -c 'exec 3<>/dev/tcp/${IP[east1]}/5432' 2>/dev/null && echo open || { [[ \$? == 124 ]] && echo timeout || echo refused; }")"
check "Patroni's API from the admin subnet" 200 \
    "$(on nas "curl -s -o /dev/null -w '%{http_code}' --cacert /lab/out/admin/ca.crt https://east1.$DOMAIN:8008/primary")"

echo
echo "== setup.sh again"
pid=$(on west 'systemctl show -p MainPID --value radiator')
out=$(on west '/root/turnkey/setup.sh'); rc=$?
check "west: setup.sh again" "0 west is set up." "$rc $(tail -1 <<<"$out")"
check "it changes nothing" "" "$(grep -E '^  \.\.    (installed|updated|removed)' <<<"$out")"
check "and restarts nothing (Radiator's PID)" "$pid" "$(on west 'systemctl show -p MainPID --value radiator')"
out=$(on west '/root/turnkey/setup.sh --check'); rc=$?
check "setup.sh --check on a server it set up" "0 Nothing to fix." "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"

echo
echo "== A reboot"
docker restart "$L-west" >/dev/null && booted west
check "west: the firewall is back" "-P INPUT DROP" "$(on west 'iptables -S INPUT | head -1')"
check "Patroni: west streams again" "west=quorum" \
    "$(until_eq 60 west=quorum bash -c "docker exec $L-west patronictl -c /etc/patroni/yubikey.yml list -f json | python3 -c '
import json, sys
print(\" \".join(\"%s=%s\" % (m[\"Member\"], \"quorum\" if m[\"Role\"] == \"Quorum Standby\" and m[\"State\"] == \"streaming\" else m[\"Role\"]) for m in json.load(sys.stdin) if m[\"Member\"] == \"west\"))'")"
check "rtr2: West advertises again" "west west" "$(until_eq 60 "west west" routes rtr2)"

echo
echo "== A new device, and a platform of the site's own, from site.toml"
MORE="$MONITORING
[[device]]
address = \"$D4.20\"
group = \"lab2\"
platform = \"wti\"
[[platform]]
name = \"acme\"
radius_reply = 'Acme-Admin-Role=\"<role>\"'
tacacs_rule = \"permit service=acme {role=<role> level=<level>}\"
roles = { admin = \"superuser\" }
dictionary = \"\"\"
VENDOR Acme 32473
VENDORATTR 32473 Acme-Admin-Role 1 string
\"\"\""
site_toml "$MORE" | docker run --rm -i -v "$L-lab:/lab" "$image" bash -c 'cat >/lab/site.toml' || exit 1
out=$(gen '-p /lab/pkgs site.toml')
check_match "the generator writes the folders again" 'out/east1/: [0-9]+ written' "$out"
check "with the new device's file in each" 3 "$(lab 'ls /lab/out/*/files/etc/radiator/clients.d/lab2.conf | wc -l')"
LAB2_KEY=$(secret "device|$D4.20|tacacs_key")
for n in "${SITES[@]}"; do
    on "$n" "cp -a /lab/out/$n/. /root/turnkey/" || exit 1
    if [[ $n == west ]]; then
        check "west: --status: the folder isn't set up yet" \
            "1 west: WARNING - setup.sh: /root/turnkey has changed since setup.sh last finished: run it" "$(status west)"
    fi
    out=$(on "$n" '/root/turnkey/setup.sh'); rc=$?
    check "$n: setup.sh with the new device" "0 $n is set up." "$rc $(tail -1 <<<"$out")"
    [[ $rc == 0 ]] || printf '%s\n' "$out"
done
check_status "west: --status: OK again" west '^0 west: OK$'
check "the new device, in device group lab2: no access yet" FAIL \
    "$(tac "$ANY4" "$LAB2_KEY" $D4.20 authen svc.backup backup-password-1234)"
admin 'access set backup lab2 1' >/dev/null 2>&1 </dev/null
check "with access to lab2" PASS "$(tac "$ANY4" "$LAB2_KEY" $D4.20 authen svc.backup backup-password-1234)"
check "its platform, for Radiator, on the three" "wti wti wti" \
    "$(for n in "${SITES[@]}"; do on "$n" "sed -n 's/^ *NasType *//p' /etc/radiator/clients.d/lab2.conf"; done | paste -sd' ')"
admin 'access set backup lab2 admin' >/dev/null 2>&1 </dev/null
sleep 2.1
check "with the role admin: TACACS+" "PASS_ADD priv-lvl=15" "$(tac "$ANY4" "$LAB2_KEY" $D4.20 author svc.backup service=wti,protocol=tcp)"
check "the site's own platform, which setup.sh made: TACACS+" "PASS_ADD role=superuser level=15" \
    "$(tac "$ANY4" "$LAB2_KEY" $D4.20 author svc.backup service=acme)"
check "and its dictionary line, on the three" "1 1 1" \
    "$(for n in "${SITES[@]}"; do on "$n" "grep -c '^VENDORATTR .*Acme-Admin-Role' /etc/radiator/dictionary.local"; done | paste -sd' ')"
LAB2_SECRET=$(secret "device|$D4.20|secret")
check "and RADIUS: only WTI's attribute" "WTI-Super=3" \
    "$(on nas "perl /opt/radiator/radiator/radpwtst -dictionary /opt/radiator/radiator/dictionary,/repo/dictionary.yubikey -bind_address $D4.20 \
               -s $ANY4 -secret '$LAB2_SECRET' -auth_port 1812 -noacct -timeout 3 -retries 0 -trace 4 -user svc.backup -password backup-password-1234 2>&1" \
        | sed -n '/Access-Accept/,$s/^[[:space:]]*\([A-Za-z-]*\) = \(.*\)$/\1=\2/p' | grep -v Message-Authenticator | paste -sd' ')"
check_match "the change log, on a standby, has the admin's change" 'opsadmin +\| change +\| access +\| backup on lab2 +\| role admin \(was level 1\)' \
    "$(on west 'cd / && runuser -u postgres -- /opt/radiator-yubikey/yubikey-db.sh -b pg log -n 1')"

echo
echo "== A central syslog server, from site.toml"
# It is rsyslog on the admins' machine, with a certificate from a CA of its
# own. It takes RELP over TLS, from the three servers only.
lab 'cd /lab && openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=Syslog lab CA" -keyout syslog-ca.key -out syslog-ca.crt \
     && openssl req -newkey rsa:2048 -nodes -subj "/CN=syslog.'"$DOMAIN"'" -addext "subjectAltName=DNS:syslog.'"$DOMAIN"'" \
            -keyout syslog.key -out syslog.csr \
     && openssl x509 -req -in syslog.csr -CA syslog-ca.crt -CAkey syslog-ca.key -CAcreateserial -days 30 -copy_extensions copy -out syslog.crt' \
    >/dev/null 2>&1 || exit 1
on nas 'apt-get -qq update && DEBIAN_FRONTEND=noninteractive apt-get -qq install -y --no-install-recommends rsyslog rsyslog-relp' \
    >/dev/null 2>&1 || { echo "cannot install rsyslog on the admins' machine"; exit 1; }
on nas "mkdir -p /root/syslog && cat >/root/syslog/conf <<'EOF'
global(workDirectory=\"/root/syslog\")
module(load=\"imrelp\" tls.tlslib=\"gnutls\")
template(name=\"raw\" type=\"string\" string=\"%rawmsg%\\n\")
input(type=\"imrelp\" port=\"10514\" tls=\"on\" tls.cacert=\"/lab/out/admin/ca.crt\" tls.mycert=\"/lab/syslog.crt\" tls.myprivkey=\"/lab/syslog.key\"
      tls.authmode=\"name\" tls.permittedpeer=[\"east1.$DOMAIN\", \"east2.$DOMAIN\", \"west.$DOMAIN\"])
action(type=\"omfile\" file=\"/root/syslog/got\" template=\"raw\")
EOF" || exit 1
syslog_on()  { on nas 'rsyslogd -f /root/syslog/conf -i /root/syslog/pid'; }
syslog_off() { on nas 'kill $(cat /root/syslog/pid) && while [ -e /root/syslog/pid ]; do sleep 0.1; done'; }
# got REGEX: how many records that match it the syslog server has.
got() { on nas "grep -cE -- '$1' /root/syslog/got"; }
# refused NAME USER: a login of USER on the server NAME itself, which refuses
# it: a record of NAME's own. from_each USER: one on each server, and the
# servers whose record the syslog server gets, within 60 s.
refused() {
    on "$1" 's=$(sed -n "s/^SECRET=\"\(.*\)\"/\1/p" /etc/radiator/anycast.conf)
        perl /opt/radiator/radiator/radpwtst -s 127.0.0.1 -secret "$s" -auth_port 1812 -noacct -timeout 3 -user '"$2"' -password x >/dev/null 2>&1'
}
senders() {
    on nas "grep -E '\"event\":\"refused\",\"user\":\"$1\"' /root/syslog/got | sed 's/.*\"server\":\"\([a-z0-9]*\)\".*/\1/' | sort -u | paste -sd' '"
}
from_each() {
    local n
    for n in "${SITES[@]}"; do refused "$n" "$1"; done
    until_eq 60 "east1 east2 west" senders "$1"
}
SYSLOG="[syslog]
server = \"syslog.$DOMAIN\"
port = 10514
protocol = \"relp\"
ca = \"syslog-ca.crt\"
[[syslog.quiet]]
account = \"svc.backup\"
from = [\"198.51.100.7\"]
commands = [\"show ip arp\"]
logins = true"
syslog_on
site_toml "$MORE
$SYSLOG" | docker run --rm -i -v "$L-lab:/lab" "$image" bash -c 'cat >/lab/site.toml' || exit 1
out=$(gen '-p /lab/pkgs site.toml')
check_match "the generator writes the folders again" 'out/east1/: [0-9]+ written' "$out"
pid=$(on west 'systemctl show -p MainPID --value radiator')
for n in "${SITES[@]}"; do
    on "$n" "cp -a /lab/out/$n/. /root/turnkey/" || exit 1
    out=$(on "$n" '/root/turnkey/setup.sh'); rc=$?
    check "$n: setup.sh with [syslog]" "0 $n is set up. 1" \
        "$rc $(tail -1 <<<"$out") $(grep -c "^  ok    syslog: the records go to syslog\.$DOMAIN (relp)\$" <<<"$out")"
    [[ $rc == 0 ]] || printf '%s\n' "$out"
done
check "Radiator goes on, with no restart" "$pid" "$(on west 'systemctl show -p MainPID --value radiator')"
check "a login refused on each server: the syslog server has all three" "east1 east2 west" "$(from_each svc.nobody-1)"
# (The first time, rsyslog also sends the records of the day so far.)
before=$(got '"event":"accepted","user":"alice"')
quiet='"event":"accepted","user":"svc.backup".*"from":"198.51.100.7"'
check "the day's records so far came too, without the quiet account's logins" "yes 0" "$([[ $before -gt 0 ]] && echo yes) $(got "$quiet")"
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
check "her login arrives" $((before + 1)) "$(until_eq 30 $((before + 1)) got '"event":"accepted","user":"alice"')"
quiet_login=$(tac "$ANY4" "$CORE_KEY" "$NAS4" authen svc.backup backup-password-1234)
for r in 'cmd=show,cmd-arg=ip,cmd-arg=arp,cmd-arg=<cr>' 'cmd=configure,cmd-arg=terminal,cmd-arg=<cr>'; do
    tac "$ANY4" "$CORE_KEY" "$NAS4" acct svc.backup stop "'task_id=9,service=shell,$r'" >/dev/null
done
check "a command of a quiet account that isn't on its list arrives" 1 "$(until_eq 30 1 got '"user":"svc.backup","command":"configure terminal"')"
check "its login and the command on the list don't; the servers' files have them" "PASS 0 0 1" \
    "$quiet_login $(got "$quiet") $(got 'show ip arp') $(for n in "${SITES[@]}"; do
        on "$n" 'cat /var/log/radiator/records/tacacs.log 2>/dev/null'; done | grep -c '"command":"show ip arp"')"
syslog_off
otp "${ALICE[@]}"
check "the syslog server away: alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
for n in "${SITES[@]}"; do refused "$n" svc.nobody-2; done
sleep 3
syslog_on
# Over RELP, the first record after the server went away waits for the next
# one of its type.
check "back: a new record of each server arrives" "east1 east2 west" "$(from_each svc.nobody-3)"
check "and the one from the time without it" "east1 east2 west" "$(until_eq 30 "east1 east2 west" senders svc.nobody-2)"
pid=$(on west 'systemctl show -p MainPID --value rsyslog')
out=$(on west '/root/turnkey/setup.sh'); rc=$?
check "west: setup.sh again: nothing changes, and rsyslog goes on" "0 0 $pid" \
    "$rc $(grep -cE '^  \.\.    (installed|updated|removed)' <<<"$out") $(on west 'systemctl show -p MainPID --value rsyslog')"
at_once status_ok "${SITES[@]}"
check_match "--status says where the records go" "^  ok    syslog: 0 waiting; relp to syslog\.$DOMAIN, port 10514: connected\$" \
    "$(on east1 'grep "syslog:" /tmp/status.out')"
check_match "a poll has the row, and all is OK" "^east1: OK - all 16 checks pass.*syslog +OK +0 waiting +relp to syslog\.$DOMAIN, port 10514: connected" \
    "$(hpoll nas "${IP[east1]}")"

echo
echo "== New certificates, one server at a time"
# served HOST PORT [starttls]: the serial of the certificate a server presents.
served() {
    on nas "openssl s_client -connect $1:$2 ${3:+-starttls $3} -CAfile /lab/out/admin/ca.crt </dev/null 2>/dev/null \
            | openssl x509 -noout -serial"
}
old=$(served "east1.$DOMAIN" 8008)
out=$(gen '--renew-certs -p /lab/pkgs site.toml')
# (In each folder the certificate and key, for etcd, for Patroni and for
# rsyslog, and the copy of secrets.toml.)
check_match "the generator makes new ones" "out/east1/: 7 written" "$out"
for n in east2 west east1; do
    on "$n" "cp -a /lab/out/$n/. /root/turnkey/" || exit 1
    out=$(on "$n" '/root/turnkey/setup.sh'); rc=$?
    check "$n: setup.sh with the new certificate" "0 $n is set up." "$rc $(tail -1 <<<"$out")"
    [[ $rc == 0 ]] || printf '%s\n' "$out"
    new=$(on "$n" 'openssl x509 -noout -serial -in /etc/patroni/tls/server.crt')
    # Patroni takes up a reload in its own loop, within 10 s.
    check "$n: Patroni's REST API presents it" "$new" "$(until_eq 30 "$new" served "$n.$DOMAIN" 8008)"
    check "$n: PostgreSQL presents it" "$new" "$(served "$n.$DOMAIN" 5432 postgres)"
    check "$n: etcd presents it" "$new" \
        "$(on "$n" "openssl s_client -connect ${IP[$n]}:2379 -cert /etc/etcd/tls/server.crt -key /etc/etcd/tls/server.key \
                    -CAfile /etc/etcd/tls/ca.crt </dev/null 2>/dev/null | openssl x509 -noout -serial")"
done
check "the syslog server takes the records of all three with them" "east1 east2 west" "$(from_each svc.nobody-4)"
check "east1's is a new one" new "$(if [[ $old != "$new" ]]; then echo new; else echo old; fi)"
check "etcd: 3 members healthy" 3 \
    "$(on east1 'etcdctl --cacert /etc/etcd/tls/ca.crt --cert /etc/etcd/tls/server.crt --key /etc/etcd/tls/server.key \
                 --endpoints https://'"${IP[east1]}"':2379 endpoint health --cluster 2>&1 | grep -c "is healthy"')"
check "Patroni: as before" "east1=leader east2=quorum west=quorum" "$(until_eq 60 "east1=leader east2=quorum west=quorum" members)"
check "rtr1: all three advertise" "west,east1,east2 west,east1,east2" "$(until_eq 30 "west,east1,east2 west,east1,east2" routes rtr1)"
otp "${ALICE[@]}"
check "and log users in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"

echo
echo "== New passwords and keys: --rotate"
prim=$(leader_now)
others=()
for n in "${SITES[@]}"; do
    [[ $n == "$prim" ]] || others+=("$n")
    # (The admin's machine, by the servers' names, as DNS would.)
    on nas "grep -q ' $n\.$DOMAIN\$' /etc/hosts || echo '${IP[$n]} $n.$DOMAIN' >>/etc/hosts" || exit 1
done
# A TACACS+ login through the anycast address every second, from now on.
probe_start
out=$(gen '--rotate radiator,patroni,admins,localhost -p /lab/pkgs site.toml')
check_match "the generator: new passwords, and the order to run setup.sh in" \
    'new database passwords \(radiator, replicator, rewinder and opsadmin\): copy the folders, and run setup\.sh on the primary first' "$out"
for n in "${SITES[@]}"; do on "$n" "cp -a /lab/out/$n/. /root/turnkey/" || exit 1; done
# West, a standby, first: it waits until the primary has the new passwords.
on west '/root/turnkey/setup.sh' >"$work/west.log" 2>&1 &
west_pid=$!
check "west, a standby, first: it waits for the primary" 1 \
    "$(until_eq 120 1 grep -c "waiting for the primary, $prim, to have the new passwords of replicator and rewinder (run setup.sh there first)" "$work/west.log")"
check "Patroni: West streams all along" "quorum" \
    "$(members west | tr ' ' '\n' | sed -n 's/^west=//p')"
out=$(on "$prim" '/root/turnkey/setup.sh'); rc=$?
check "$prim, the primary: setup.sh" "0 $prim is set up." "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check_match "$prim: it gives the roles their new passwords" \
    $'  \\.\\.    set radiator\'s new password\n  \\.\\.    set replicator\'s new password\n  \\.\\.    set rewinder\'s new password\n  \\.\\.    set opsadmin\'s new password\n' "$out"
wait "$west_pid"; rc=$?
check "west: then it goes on" "0 west is set up." "$rc $(tail -1 "$work/west.log")"
[[ $rc == 0 ]] || cat "$work/west.log"
for n in "${others[@]}"; do
    [[ $n == west ]] && continue
    out=$(on "$n" '/root/turnkey/setup.sh'); rc=$?
    check "$n: setup.sh, after the primary: no wait" "0 $n is set up. 0" \
        "$rc $(tail -1 <<<"$out") $(grep -c 'waiting for the primary' <<<"$out")"
    [[ $rc == 0 ]] || printf '%s\n' "$out"
done
want="$prim=leader"
for n in "${others[@]}"; do want+=" $n=quorum"; done
want=$(tr ' ' '\n' <<<"$want" | sort | paste -sd' ')
check "Patroni: the two stream" "$want" "$(until_eq 60 "$want" members west)"
check "replicator has its new SCRAM verifier" "$(secret 'cluster|replication_scram' | tr -d '\n' | md5sum | cut -d' ' -f1)" \
    "$(on "$prim" "runuser -u postgres -- psql -X -At -c \"SELECT md5(rolpassword) FROM pg_authid WHERE rolname = 'replicator'\"")"
# The standbys' replication connections cut on the primary: they connect
# again, with the new password.
check "the primary's WAL senders stopped" "t t" \
    "$(on "$prim" "runuser -u postgres -- psql -X -At -c 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication'" | paste -sd' ')"
sleep 2
check "the standbys stream again, with the new replication password" 2 \
    "$(until_eq 60 2 on "$prim" "runuser -u postgres -- psql -X -At -c \"SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming'\"")"
check "Patroni: both standbys again" "$want" "$(until_eq 60 "$want" members west)"
# Patroni's REST API: a switchover, asked on a standby, and back.
on west "patronictl -c /etc/patroni/yubikey.yml switchover --candidate ${others[0]} --force >/dev/null 2>&1"
check "a switchover asked on West, with the new REST API password" "${others[0]}" "$(until_eq 60 "${others[0]}" leader_now)"
want2="${others[0]}=leader"
for n in "$prim" "${others[@]:1}"; do want2+=" $n=quorum"; done
want2=$(tr ' ' '\n' <<<"$want2" | sort | paste -sd' ')
check "Patroni: $prim a standby" "$want2" "$(until_eq 90 "$want2" members west)"
on "$prim" "patronictl -c /etc/patroni/yubikey.yml switchover --candidate $prim --force >/dev/null 2>&1"
check "and back" "$want" "$(until_eq 90 "$want" members west)"
# The admin: the old ~/.pgpass is refused, the new one works.
admin_login() { if admin 'list' >/dev/null 2>&1 </dev/null; then echo works; else echo refused; fi; }
check "the admin's old password: refused" refused "$(admin_login)"
on nas 'install -m 0600 /lab/out/admin/pgpass /root/.pgpass' || exit 1
check "the new one, from admin/pgpass" works "$(admin_login)"
# localhost's new secret and key: each check logs in, all three advertise.
# new_key NAME: NAME's check logs in, with localhost's new secret and key.
new_key() {
    check_match "$1's check logs in, with localhost's new secret and key" '^ACCEPT in [0-9]+ ms; TACACS\+ PASS' \
        "$(until_match 60 '^ACCEPT in [0-9]+ ms; TACACS\+ PASS' on "$1" '/opt/radiator-yubikey/yubikey-anycast.sh status | sed -n "s/^last check: //p"')"
}
at_once new_key "${SITES[@]}"
check_match "rtr1: all three advertise" '^([a-z0-9]+,){2}[a-z0-9]+ ([a-z0-9]+,){2}[a-z0-9]+$' \
    "$(until_match 60 '^([a-z0-9]+,){2}[a-z0-9]+ ([a-z0-9]+,){2}[a-z0-9]+$' routes rtr1)"
probe_stop "logins all along" 15

# An admin's own new password stays, until secrets.toml has a new one.
on nas ". /lab/out/admin/pg.env && psql -X -q 'dbname=yubikey target_session_attrs=read-write' \
             -c \"ALTER ROLE opsadmin PASSWORD 'MyOwnPassword-2026'\" && sed -i 's/:opsadmin:.*/:opsadmin:MyOwnPassword-2026/' /root/.pgpass" \
    || exit 1
out=$(on "$prim" '/root/turnkey/setup.sh'); rc=$?
check "$prim: setup.sh again" "0 $prim is set up." "$rc $(tail -1 <<<"$out")"
check "the admin's own password stays" works "$(admin_login)"
# A device's new secret and key, and the admin's: the old key is refused
# once setup.sh has run on the three; the new one works. And another admin,
# whose login has a dot, as a Linux login may.
lab "sed -i 's/^logins = \\[.*/logins = [\"opsadmin\", \"jane.doe\"]/' /lab/site.toml" || exit 1
out=$(gen "--rotate device:$D4.20,admin:opsadmin -p /lab/pkgs site.toml")
check_match "the generator: new secrets for the device" \
    'new RADIUS secrets and TACACS\+ keys for '"${D4//./\\.}"'\.20: once setup\.sh has run on the three servers, put them on the devices' "$out"
check_match "and a password for the new admin" "jane\.doe's password" "$out"
for n in "$prim" "${others[@]}"; do
    on "$n" "cp -a /lab/out/$n/. /root/turnkey/" || exit 1
    out=$(on "$n" '/root/turnkey/setup.sh'); rc=$?
    check "$n: setup.sh with the device's new secrets" "0 $n is set up." "$rc $(tail -1 <<<"$out")"
    [[ $rc == 0 ]] || printf '%s\n' "$out"
done
check_match "the device's old key: refused" '^(FAIL|ERROR)' "$(tac "$ANY4" "$LAB2_KEY" $D4.20 authen svc.backup backup-password-1234)"
LAB2_KEY=$(secret "device|$D4.20|tacacs_key")
check "the new one" PASS "$(tac "$ANY4" "$LAB2_KEY" $D4.20 authen svc.backup backup-password-1234)"
check "the admin's own password: replaced" refused "$(admin_login)"
on nas 'install -m 0600 /lab/out/admin/pgpass /root/.pgpass' || exit 1
check "the new one from admin/pgpass" works "$(admin_login)"
# jane.doe changes the groups: from the admin's machine, with the password in
# admin/pgpass, and on the primary, with the Linux login of the same name.
# jane SCRIPT: the commands, with yubikey-db.sh at SCRIPT.
jane() { echo "$1 -b pg group add jane-test >/dev/null && $1 -b pg group delete jane-test"; }
check_match "jane.doe, over the network" '^Deleted group jane-test' \
    "$(on nas ". /lab/out/admin/pg.env && export PGUSER=jane.doe && $(jane 'bash /repo/yubikey-db.sh')" 2>&1 | tail -1)"
on "$prim" 'useradd jane.doe' || exit 1
check_match "jane.doe on $prim, with no password" '^Deleted group jane-test' \
    "$(on "$prim" "cd / && runuser -u jane.doe -- bash -c '$(jane /opt/radiator-yubikey/yubikey-db.sh)'" 2>&1 | tail -1)"
at_once status_ok "${SITES[@]}"
# jane.doe removed: on the primary only.
ydb_admin() { on "$1" "cd / && runuser -u postgres -- /opt/radiator-yubikey/yubikey-db.sh -b pg admin $2" 2>&1; }
check_match "admin remove on ${others[0]}, a standby: refused" 'this server is a standby; run it on the primary' \
    "$(ydb_admin "${others[0]}" 'remove jane.doe')"
check "admin list there" "jane.doe opsadmin" \
    "$(ydb_admin "${others[0]}" list | sed -n 's/^ *\([a-z.]*\) *| yes .*/\1/p' | paste -sd' ')"
check_match "admin remove on $prim, the primary" '^Removed admin jane\.doe' "$(ydb_admin "$prim" 'remove jane.doe' | head -1)"
check_match "jane.doe, over the network: refused" 'password authentication failed|does not exist' \
    "$(on nas ". /lab/out/admin/pg.env && export PGUSER=jane.doe && bash /repo/yubikey-db.sh -b pg list" 2>&1)"

echo
echo "== Without the syslog server"
site_toml "$MORE" | docker run --rm -i -v "$L-lab:/lab" "$image" bash -c 'cat >/lab/site.toml' || exit 1
out=$(gen '-p /lab/pkgs site.toml')
on west "cp -a /lab/out/west/. /root/turnkey/" || exit 1
out=$(on west '/root/turnkey/setup.sh'); rc=$?
check "west: setup.sh without [syslog]" "0 west is set up." "$rc $(tail -1 <<<"$out")"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check "what it had made for rsyslog is gone; rsyslog runs, and the records stay" "0 active yes" \
    "$(on west 'echo $(ls -d /etc/rsyslog.d/*radiator-yubikey* /etc/logrotate.d/radiator-yubikey-syslog /var/log/yubikey-syslog.stats* \
                          /var/spool/rsyslog/yubikey-* 2>/dev/null | wc -l) $(systemctl is-active rsyslog) $(test -s /var/log/radiator/records/logins.log && echo yes)')"
check_status "west: --status OK" west '^0 west: OK$'

echo
echo "Turnkey: $pass passed, $fail failed"
[[ $fail == 0 ]]
