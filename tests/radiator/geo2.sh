#!/usr/bin/env bash
#
# geo2.sh - The second half of the three-site tests. geo.sh has the first
# half; each has its own lab, so the two run at the same time.
#
# Usage: tests/radiator/geo2.sh IMAGE
#   IMAGE is the test image that tests/radiator/run.sh builds,
#   yk-radiator-test:<Radiator version>.
#
# The lab is geo.sh's (geo-lib.sh), with its own names and subnets:
# yk-geo2-* on 172.16.105.0/24 and fd53:105::/64, the NAS on
# 172.16.106.0/24 and fd53:106::/64. LAB and NET give the lab other names
# and subnets. It sets up the three sites as geo.sh does, with the same
# checks.
#
# Checks: West cut off from both East sites rejects logins (it has no
# primary), doesn't promote itself, and catches up after; with the link
# between the East sites broken, East1 stays the primary through West; a
# standby can be copied again; with two servers down, the last one stops
# being the primary.
# Partition mode, as the guide's "Partition mode" section sets it up, then:
# a server that no other site answers logs users in from its own copy of the
# keys, and copies the counters back to the primary when the network is back
# (West cut off, the primary cut off, two servers down); one that still
# reaches another site doesn't. West's anycast check renews its key under
# systemd, and West's copy gets the new key.
# Automatic backups, last, with the guide's steps: on each site, the first
# (West's from a standby); one checked and decrypted on the client as the
# admins' machine, and restored on the primary after a login (it asks,
# keeps the counters that are ahead and the anycast checks' keys; refused on
# a standby); logins and anycast after it.
# Set KEEP=1 to leave the containers running afterwards.

set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname -- "$(dirname -- "$here")")
# shellcheck source=versions.env
. "$root/versions.env"
image=${1:?usage: tests/radiator/geo2.sh IMAGE}
LAB=${LAB:-geo2} NET=${NET:-105}
# shellcheck source=tests/radiator/geo-lib.sh disable=SC1091
. "$here/geo-lib.sh"

# mode_until LABEL SITE MODE [LIMIT]: wait up to LIMIT seconds (default 60)
# for SITE's partition mode service to be in MODE (normal or partition).
mode_until() {
    local start=$SECONDS out
    while ((SECONDS - start < ${4:-60})); do
        out=$(node "$2" partition-mode 2>/dev/null)
        [[ $out == "$3" ]] && break
        sleep 0.5
    done
    check "$1 [after $((SECONDS - T0)) s]" "$3" "$out"
}

# copied SITE: how many YubiKeys SITE's copy of the keys has.
copied() {
    docker exec "$L-$1" sqlite3 -cmd '.timeout 10000' /var/lib/yubikey-partition/keys.db 'SELECT count(*) FROM yubikeys'
}
# mode SITE: SITE's partition mode, normal or partition.
mode() { node "$1" partition-mode; }

lab_start
lab_setup

echo
echo "== West is cut off from both East sites"
login "OTP at West, just before"               ACCEPT west
partition west
T0=$SECONDS
logins "5 OTPs at East1, West cut off" east1
between "...no slower than usual (median ms)" 1 100 "$MS"
login "OTP at West: no primary within reach"    "REJECT: Yubikey secret not found in database" west
# The query times out (2 s), then 2 s for each East server: 6 s. Within 10 s
# of a new connection the hooks allow the query 6 s: 10 s.
between "...answered within 11 s (ms)" 1 11000 "$MS"
routes_until "West withdraws: its check can't log in" "$EAST" 40
nas "OTP from the NAS: East1 answers (the router still reaches it)" "ACCEPT from $ANY4 by east1" 4
login "OTP at East2"                            ACCEPT east2
during=$C
cluster "the East sites drop West from the cluster" "east1=leader east2=quorum" east1 45
check "West's PostgreSQL stays a standby" standby "$(node west role)"
login "OTP at West, still cut off"              "REJECT: Yubikey secret not found in database" west
T0=$SECONDS
heal west
cluster "West follows East1 again" "$NORMAL" east1
# Its old replication connection may wait for TCP to retry, or for
# wal_receiver_timeout (60 s) to replace it.
wait_for "West's standby has alice's counter ($during)" "$during" west "$ALICE" 90
login_settled "OTP $during again at West (used at East2 during the cut)" "REJECT: Replay attack detected" west "$during"
login_until "OTP at West" west 30
T0=$SECONDS
routes_until "West advertises again" "$ALL3" 30

echo
echo "== The link between East1 and East2 fails; both still reach West"
both_confirm "West may confirm East1's commits again"
T0=$SECONDS
node east1 cut east2
node east2 cut east1
logins "5 OTPs at East1" east1
between "...now confirmed by West (median ms)" 55 300 "$MS"
login "OTP at West"                             ACCEPT west
login "OTP at East2: East1 out of reach, the others are standbys" \
    "REJECT: Yubikey secret not found in database" east2
rejected=$SECONDS
routes_until "East2 withdraws" "west,east1 west,east1" 40
# 35 s since the rejected login, longer than the lease: sleep what is left.
left=$((35 - (SECONDS - rejected)))
((left <= 0)) || sleep "$left"
T0=$SECONDS
leader "East1 keeps the lease, through West's etcd" east1 west 5
login "OTP at East1"                            ACCEPT east1
node east1 heal east2
node east2 heal east1
cluster "East2 follows East1 again" "$NORMAL" east1
login_until "OTP at East2" east2 30
T0=$SECONDS
routes_until "East2 advertises again" "$ALL3" 30

echo
echo "== Copy a standby again from the primary (patronictl reinit)"
started=$(node west sql postgres "SELECT pg_postmaster_start_time()")
node east1 ctl reinit yubikey west --force --wait >/dev/null
check "West's PostgreSQL was replaced" yes \
    "$([[ $(node west sql postgres "SELECT pg_postmaster_start_time()") != "$started" ]] && echo yes || echo no)"
cluster "West streams again" "$NORMAL" east1
login "OTP at West"                             ACCEPT west
wait_for "West's copy has alice's counter ($C)" "$C" west "$ALICE"

echo
echo "== East2 and West down at the same time"
docker stop -t 60 "$L-east2" >/dev/null &
docker stop -t 60 "$L-west" >/dev/null &
wait
T0=$SECONDS
for _ in $(seq 60); do [[ $(node east1 role 2>/dev/null) == primary ]] || break; sleep 1; done
check "East1 is no longer a primary: etcd has no majority [after $((SECONDS - T0)) s]" "stopping or standby" \
    "$(r=$(node east1 role 2>/dev/null); [[ $r == primary ]] && echo primary || echo "stopping or standby")"
login "OTP at East1, alone"                     "REJECT: Yubikey secret not found in database" east1
routes_until "East1 withdraws too: no site advertises" "- -" 40
nas "OTP from the NAS: no answer" "NO REPLY by nobody" 4
docker start "$L-east2" "$L-west" >/dev/null
booted east2
booted west
one_leader "East2 and West back: a new leader"
back_to_east1
cluster "back to normal, East1 the primary" "$NORMAL" east1
login_until "OTP at West" west 30
T0=$SECONDS
routes_until "all three sites advertise again" "$ALL3" 30
nas "OTP from the NAS: West answers" "ACCEPT from $ANY4 by west" 4

echo
echo "== Partition mode: set up on the three servers"
for n in east1 east2; do node "$n" partition-setup >/dev/null & done
check "setup, at West" "moved yubikey.conf to yubikey-cluster.conf (in /etc/radiator/conf.d)|the copy: /var/lib/yubikey-partition/keys.db, 4 YubiKeys|Radiator's clause: yubikey.conf -> yubikey-cluster.conf; in partition mode -> yubikey-partition.conf" \
    "$(node west partition-setup | paste -sd'|')"
wait
# (The service updates the copy as it starts: wait for its lock.)
check "each server has a copy of the 4 YubiKeys (alice's, and the anycast checks')" "4 4 4" "$(each copied)"
check "normal mode: Radiator uses the cluster" "normal normal normal" "$(each mode)"
login "OTP at West"                             ACCEPT west

echo
echo "== Anycast: West's check renews its key, under systemd"
# Its key, made 366 days ago, is due: the running check renews it after its
# first good check, with Radiator's login from yubikey-cluster.conf.
docker exec "$L-west" systemctl stop yubikey-anycast
docker exec "$L-west" sed -i "s/^made=.*/made=$(($(date +%s) - 366 * 86400))/" /var/lib/yubikey-anycast/key
old_priv=$(docker exec "$L-west" sed -n 's/^private_id=//p' /var/lib/yubikey-anycast/key)
since=$(date +%s)
T0=$SECONDS
docker exec "$L-west" systemctl start yubikey-anycast
for _ in $(seq 30); do
    grep -q -e 'renewed the key' -e 'cannot renew' \
        < <(docker exec "$L-west" journalctl -u yubikey-anycast --since "@$since" -o cat) && break
    sleep 1
done
check "West's check renews its key" "renewed the key of anycast-west" \
    "$(docker exec "$L-west" journalctl -u yubikey-anycast --since "@$since" -o cat \
         | grep -o -e 'renewed the key of anycast-west' -e 'cannot renew the key: .*' | head -1)"
west_priv=$(docker exec "$L-west" sed -n 's/^private_id=//p' /var/lib/yubikey-anycast/key)
check "...with a new private ID, which the primary has" "new t" \
    "$([[ $west_priv != "$old_priv" ]] && echo new || echo same) $(node east1 sql yubikey \
        "SELECT userId = '$west_priv' FROM yubikeys WHERE username = 'anycast-west'")"
check "...and the next renewal is in 365 days" "key: next renewal on $(date -u -d '+365 days' +%F)" \
    "$(node west anycast-status | grep '^key:')"
routes_until "West advertises again" "$ALL3" 30
# yubikey-partition.service sees the new key file at its next check, long
# before SYNC (300 s), and updates the copy.
copied_key="copy: has the anycast check's new key"
for _ in $(seq 30); do
    grep -qxF "$copied_key" < <(docker exec "$L-west" journalctl -u yubikey-partition --since "@$since" -o cat) && break
    sleep 1
done
check "West's running service copies the new key" "$copied_key" \
    "$(docker exec "$L-west" journalctl -u yubikey-partition --since "@$since" -o cat | grep "^copy: .*new key")"
check "West's copy has the new key" 1 \
    "$(docker exec "$L-west" sqlite3 -cmd '.timeout 10000' /var/lib/yubikey-partition/keys.db \
         "SELECT userId = '$west_priv' FROM yubikeys WHERE username = 'anycast-west'")"

echo
echo "== Partition mode: West is cut off from both East sites"
login "OTP at East2, just before the cut"       ACCEPT east2
before_cut=$C
T0=$SECONDS
partition west
login "OTP at West, at once: no primary within reach" "REJECT: Yubikey secret not found in database" west
mode_until "West enters partition mode: no other site answers" west partition 40
part_s=$((SECONDS - T0))
# The copy is updated every 5 minutes, and again when partition mode begins.
login_settled "OTP $before_cut (used at East2 just before the cut) at West: in West's copy, a replay" \
    "REJECT: Replay attack detected" west "$before_cut"
login_until "OTP at West, from West's copy of the keys" west 30
west_otp=$C
login "OTP at East1"                            ACCEPT east1
login "OTP $C (just used at East1) again at West: accepted, the risk of partition mode" ACCEPT west "$C"
login "OTP $west_otp (used at West) again at West" "REJECT: Replay attack detected" west "$west_otp"
node east1 admin disable alice >/dev/null
login "OTP at West while alice is disabled at East1: accepted (West can't know)" ACCEPT west
node east1 admin enable alice >/dev/null
last_west=$C
routes_until "West advertises again, logging in from its copy" "$ALL3" 40
nas "OTP from the NAS: West answers, from its copy" "ACCEPT from $ANY4 by west" 4
last_west=$C
T0=$SECONDS
heal west
mode_until "West leaves partition mode once East answers and the primary is reachable" west normal 60
wait_for "the primary has alice's counter from West's copy ($last_west)" "$last_west" east1 "$ALICE" 10
login "OTP $last_west (used at West while cut off) at East2: a replay" "REJECT: Replay attack detected" east2 "$last_west"
login_until "OTP at West, through the primary again" west 30

echo
echo "== Partition mode: East1 (the primary's site) is cut off from the others"
T0=$SECONDS
partition east1
mode_until "East1 enters partition mode" east1 partition 60
login_until "OTP at East1, from its copy" east1 60
east1_otp=$C
login_until "OTP at East2 once Patroni promotes it" east2 60
# West may not use East2 yet, as in the same cut without partition mode.
login_until "OTP at West" west 10
check "West and East2 stayed in normal mode: they answer each other" "normal normal" \
    "$(node west partition-mode) $(node east2 partition-mode)"
T0=$SECONDS
heal east1
mode_until "East1 leaves partition mode" east1 normal 90
cluster "East1 rejoins as a standby" "east1=quorum east2=leader west=quorum" east2 90
login "OTP $east1_otp (used at East1 while cut off) at West: a replay" "REJECT: Replay attack detected" west "$east1_otp"
switchover east1 east1
cluster "back to normal, East1 the primary" "$NORMAL" east1

echo
echo "== Partition mode: East2 and West down at the same time"
docker stop -t 60 "$L-east2" >/dev/null &
docker stop -t 60 "$L-west" >/dev/null &
wait
T0=$SECONDS
mode_until "East1, alone, enters partition mode" east1 partition 60
login_until "OTP at East1, from its copy" east1 60
alone_otp=$C
docker start "$L-east2" "$L-west" >/dev/null
booted east2
booted west
T0=$SECONDS
mode_until "East1 leaves partition mode once there is a primary again" east1 normal 120
one_leader "a leader in the East, all streaming"
back_to_east1
cluster "back to normal, East1 the primary" "$NORMAL" east1
login "OTP $alone_otp (used at East1 alone) at West: a replay" "REJECT: Replay attack detected" west "$alone_otp"
login_until "OTP at West" west 30

echo
echo "== Partition mode: the link between East1 and East2 fails"
T0=$SECONDS
node east1 cut east2
node east2 cut east1
login "OTP at East2: East1 out of reach" "REJECT: Yubikey secret not found in database" east2
# 20 s since the cut (T0), longer than three checks: sleep what is left.
left=$((20 - (SECONDS - T0)))
((left <= 0)) || sleep "$left"
check "East2 stays in normal mode: West still answers" normal "$(node east2 partition-mode)"
node east1 heal east2
node east2 heal east1
cluster "East2 follows East1 again" "$NORMAL" east1
login_until "OTP at East2" east2 30
T0=$SECONDS
routes_until "all three sites advertise" "$ALL3" 30

echo
echo "== Automatic backups, as the guide sets them up"
# The admins' machine is the client (the NAS). Step 1 there, with the
# passphrase given instead of asked.
admin() { docker exec -i "$L-nas" bash -c "$1"; }
admin 'cd /root && openssl genpkey -quiet -algorithm RSA -pkeyopt rsa_keygen_bits:4096 \
       | openssl pkcs8 -topk8 -v2 aes-256-cbc -iter 600000 -passout pass:geo-only -out backup.key \
       && openssl req -new -x509 -key backup.key -passin pass:geo-only -days 7300 -subj "/CN=yubikey-backups" -out backup.crt' \
    || exit 1
# Step 2 on each server, with the certificate copied to it.
for n in "${SITES[@]}"; do
    admin 'cat /root/backup.crt' | docker exec -i "$L-$n" bash -c 'cat >/root/backup.crt' || exit 1
    out=$(docker exec "$L-$n" bash -c 'cd /root &&
        install -D -m 0644 backup.crt /etc/radiator/backup.crt &&
        install -D -m 0644 /opt/radiator-yubikey/yubikey-backup.example.conf /etc/radiator/backup.conf &&
        systemctl enable --now yubikey-backup.timer 2>/dev/null &&
        systemctl start yubikey-backup.service &&
        /opt/radiator-yubikey/yubikey-backup.sh status'); rc=$?
    check "$n: step 2: the first backup" "0 the newest backup is 0 min old" "$rc $(head -1 <<<"$out")"
    check "$n: for the group adm; the timer runs" "640 root:adm active" \
        "$(docker exec "$L-$n" bash -c 'echo "$(stat -c "%a %U:%G" /var/backups/yubikey-db.cms.0) $(systemctl is-active yubikey-backup.timer)"')"
done
check "west's: from a standby" yes \
    "$(grep -q 'of database yubikey on a standby); keeping 7$' \
         < <(docker exec "$L-west" journalctl -u yubikey-backup -o cat) && echo yes)"
# Steps 3 and 4: east1's, fetched and checked on the admins' machine.
docker exec "$L-east1" cat /var/backups/yubikey-db.cms.0 | admin 'cat >/root/db1.cms' || exit 1
out=$(admin 'cd /root && bash /repo/yubikey-backup.sh check --key backup.key --passin pass:geo-only db1.cms')
check "step 4: it decrypts and reads back whole" yes \
    "$([[ $out =~ ^db1\.cms:\ a\ whole\ backup\ of\ the\ YubiKey\ database,\ made\ .*\ UTC\ \(PostgreSQL\ $POSTGRESQL ]] && echo yes || echo "$out")"
# Step 5, after a login (its counters move ahead): the dump decrypted
# there, restored on the primary, which asks first (on a terminal).
login "OTP at East1, after the backup" ACCEPT east1
after=$C
admin 'cd /root && bash /repo/yubikey-backup.sh decrypt --key backup.key --passin pass:geo-only db1.cms yubikey-db.dump >/dev/null' \
    || exit 1
for n in east1 east2; do admin 'cat /root/yubikey-db.dump' | docker exec -i "$L-$n" bash -c 'umask 077 && cat >/root/yubikey-db.dump'; done
check "on a standby (east2): refused" "this server's PostgreSQL is a standby: restore on the primary" \
    "$(docker exec "$L-east2" bash -c 'cd /root && /opt/radiator-yubikey/yubikey-backup.sh restore yubikey-db.dump 2>&1' | sed 's/^yubikey-backup.sh: error: //')"
out=$(docker exec -i "$L-east1" bash -c 'cd /root && script -qec "/opt/radiator-yubikey/yubikey-backup.sh restore yubikey-db.dump" /dev/null' <<<yes); rc=$?
check "step 5: east1 asks, and restores" 0 "$rc"
check "it keeps alice's counters, and the three checks' keys" \
    "Kept the counters of 1 YubiKey(s) that were ahead, and the keys of 3 anycast check(s)." \
    "$(tr -d '\r' <<<"$out" | tail -1)"
[[ $rc == 0 ]] || printf '%s\n' "$out"
docker exec "$L-east1" shred -u /root/yubikey-db.dump && admin 'shred -u /root/yubikey-db.dump'
login "the OTP from after the backup, at West: still a replay" "REJECT: Replay attack detected" west "$after"
login "a new one at West" ACCEPT west
login "and at East2" ACCEPT east2
routes_until "all three sites still advertise" "$ALL3" 30

echo
echo "Partition mode: West, cut off, used its copy ${part_s} s after the cut"
printf 'Three sites 2: %d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
