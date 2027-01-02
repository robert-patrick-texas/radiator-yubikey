#!/usr/bin/env bash
#
# geo.sh - Test Radiator with PostgreSQL on three sites under Patroni, and one
# anycast address for all three, through reboots, power losses and network
# partitions, in Docker containers. geo2.sh has the rest of the three-site
# tests; each has its own lab, so the two run at the same time.
#
# Usage: tests/radiator/geo.sh IMAGE
#   IMAGE is the test image that tests/radiator/run.sh builds,
#   yk-radiator-test:<Radiator version>.
#
# The lab is in geo-lib.sh: one container per site (East1, East2 and West),
# each with etcd, PostgreSQL under Patroni, Radiator and FRR, a router
# for West, and a RADIUS client behind it, the NAS: yk-geo-* on
# 172.16.97.0/24 and fd53:97::/64, the NAS on 172.16.98.0/24 and
# fd53:98::/64. LAB and NET give the lab other names and subnets.
#
# Checks: the cluster forms with a synchronous standby; logins work at every
# site, and how long they take; Patroni's REST API tells the primary from the
# standbys; a reboot of each server, one at a time, loses no OTP, and East2,
# not West, takes over from the primary; so it does when the primary loses
# power; a Patroni crash on the primary changes nothing; the primary's site
# cut off steps down and is rewound when it rejoins. Planned switchovers bring
# the primary back to East1 after each failover. Two planned switchovers while
# four users at each site log in at the same time: every login is accepted
# (Radiator holds them while no server accepts writes), within 8 s, and no
# OTP is a replay.
# Anycast checks: all three sites advertise, and West answers the client,
# from the anycast address, over IPv4 and IPv6; the check's user is
# rejected from the client; West withdraws when its Radiator stops and when
# its check is stopped, and advertises again after; the router drops West
# within a second or two when it loses power (BFD); a site that can't reach
# the primary withdraws, and so does every site while there is none.
#
# GEO_REPEAT=N: set up the lab, then cut East1 off and move the primary back
# to it N times, as in the section "East1 (the primary's site) is cut off
# from the others", and nothing else. Each time, it prints whether the
# switchover back to East1 worked at the first try, patronictl's answer, and
# the members before the try. It ends with a count, such as
# "Switchback: 9 of 10 at the first try". It stops early if East1
# does not become the primary again.
# Set KEEP=1 to leave the containers running afterwards.

set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname -- "$(dirname -- "$here")")
image=${1:?usage: tests/radiator/geo.sh IMAGE}
REPEAT=${GEO_REPEAT:-0}
[[ $REPEAT =~ ^[0-9]+$ ]] || { echo "geo.sh: GEO_REPEAT must be a number" >&2; exit 2; }
REPEAT=$((10#$REPEAT))
LAB=${LAB:-geo} NET=${NET:-97}
# shellcheck source=tests/radiator/geo-lib.sh disable=SC1091
. "$here/geo-lib.sh"

# rest PATH SITE: the HTTP status of Patroni's REST API on SITE for PATH,
# asked from West.
rest() { node west api "$2" "$1"; }

# median_login SITE: 20 logins at SITE. Sets LAT[SITE] to the median of the
# last 15, in milliseconds. Each of Radiator's four processes opens its own
# connection to PostgreSQL the first time it handles a login, which takes
# several round trips; at most four logins pay for that, so the median is
# the time of a login on an open connection.
declare -A LAT
median_login() {
    local i out times=()
    for i in $(seq 20); do
        C=$((C + 1))
        out=$(node "$1" login alice s3cr3t "$C" 0)
        [[ $(head -1 <<<"$out") == ACCEPT ]] || { LAT[$1]="no: $(head -1 <<<"$out")"; return; }
        ((i > 5)) && times+=("$(tail -1 <<<"$out")")
    done
    LAT[$1]=$(printf '%s\n' "${times[@]}" | sort -n | sed -n 8p)
}

# The sites whose Radiator has a session with PRIMARY's PostgreSQL.
uses() {
    local n out=()
    for n in "${SITES[@]}"; do
        [[ $(node "$1" sql yubikey "SELECT count(*) FROM pg_stat_activity
                WHERE usename = 'radiator' AND client_addr = '${IP[$n]}'") -gt 0 ]] && out+=("$n")
    done
    echo "${out[*]}"
}

# rewinds NAME: how many times Patroni has run pg_rewind on NAME.
rewinds() {
    docker exec "$L-$1" journalctl -u patroni@yubikey | grep -c 'pg_rewind exit code=0'
}

# Four more users for each site, each with a YubiKey of their own, who log in
# there during the planned switchovers under load, as USER:PUBLIC_ID:PRIVATE_ID
# (load-east1-1:vvccccbbdccb:4a6f8e2d1c01, ...).
declare -A LOAD
MODHEX=cbdefghijklnrtuv
for i in 0 1 2; do
    for j in 1 2 3 4; do
        LOAD[${SITES[i]}]+="${LOAD[${SITES[i]}]:+ }load-${SITES[i]}-$j:vvccccbbdc${MODHEX:i:1}${MODHEX:j:1}:4a6f8e2d1c$i$j"
    done
done

# under_load TO FIRST: a planned switchover to TO while the LOAD users log in
# at their sites for 30 s (OTPs from usage counter FIRST on), four logins at a
# time at each site, so that all four of Radiator's processes there meet the
# switchover. Checks that each site answers every login, and accepts it:
# Radiator holds the logins while no server accepts writes. Sets SWLOG.
under_load() {
    local n t0 f users slow=() pids=()
    local -A res
    for n in "${SITES[@]}"; do
        res[$n]=$work/load-$n
        read -r -a users <<<"${LOAD[$n]}"
        node "$n" burst 30 "$2" "${users[@]}" >"${res[$n]}" &
        pids+=($!)
    done
    sleep 5
    t0=${EPOCHREALTIME/./}
    t0=${t0:0:-3}
    ctl_switchover "$1"
    wait "${pids[@]}"
    for n in "${SITES[@]}"; do
        # "LOGINS REJECTS NOREPLY EARLY END SLOWEST HELD": EARLY, the logins
        # not accepted before the switchover; END, the answer to the last
        # login; SLOWEST, the longest wait for an answer after the
        # switchover started, in ms; HELD, the logins that waited 1 s or
        # more.
        read -r -a f <<<"$(sort -n "${res[$n]}" | awk -v t0="$t0" '
            { n++; end = $2 }
            $2 != "ACCEPT" && $1 < t0 { early++ }
            $1 >= t0 && $3 > slowest { slowest = $3 }
            $1 >= t0 && $3 >= 1000 { held++ }
            $2 == "REJECT" { rej++ }
            $2 == "NOREPLY" { noreply++ }
            END { printf "%d %d %d %d %s %d %d\n", n, rej, noreply, early, end, slowest, held }')"
        check "$n, switchover to $1: ${f[0]} logins, ${f[6]} of them held 1 s or more" \
            "0 rejected, 0 unanswered, 0 failed before, ACCEPT at the end" \
            "${f[1]} rejected, ${f[2]} unanswered, ${f[3]} failed before, ${f[4]} at the end"
        between "...the slowest answered within 8 s (ms)" 0 8000 "${f[5]}"
        slow+=("${n^} $(tenths "${f[5]}") s")
    done
    SWLOG+="${SWLOG:+; }to $1: ${slow[*]}"
}
# tenths MS: MS milliseconds as seconds, to a tenth: "2.7".
tenths() {
    printf '%d.%d' $(($1 / 1000)) $(($1 % 1000 / 100))
}
SWLOG=''

# transitions SITE SINCE: when SITE's check withdrew and advertised the
# anycast addresses after the Unix time SINCE, in seconds from then, from its
# log: "withdrawn 13 s, advertised 41 s".
transitions() {
    docker exec "$L-$1" journalctl -u yubikey-anycast --since "@$2" -o short-unix 2>/dev/null \
        | awk -v t0="$2" '/: withdrawing / { printf "%swithdrawn %d s", sep, $1 - t0; sep = ", " }
                          /: advertising / { printf "%sadvertised %d s", sep, $1 - t0; sep = ", " }'
}

# load_replays SITE: how many of the LOAD users' logins SITE rejected as a
# replay.
load_replays() {
    docker exec "$L-$1" grep -c '"user":"load-.*"reason":"Replay' /var/log/radiator/records/logins.log
}

# east1_cut_off: the section "East1 (the primary's site) is cut off from the
# others", up to the primary back on East1. GEO_REPEAT runs it again and again.
east1_cut_off() {
    local before
    echo
    echo "== East1 (the primary's site) is cut off from the others"
    T0=$SECONDS
    partition east1
    login "OTP at East1: its commit waits for a standby it cannot reach" "NO REPLY" east1 "" 6
    login_until "OTP at East2 once Patroni promotes it" east2 60
    # Patroni stops East1's PostgreSQL as soon as it cannot reach etcd; the
    # stop waits for the connections to the standbys to time out
    # (wal_sender_timeout, 60 s), then it starts again as a standby.
    check "East1's PostgreSQL is no longer a primary" "stopping or standby" \
        "$(r=$(node east1 role 2>/dev/null); [[ $r == primary ]] && echo primary || echo "stopping or standby")"
    login "OTP at East1, still cut off"             "REJECT: Yubikey secret not found in database" east1
    # West's Radiator may not use East2 yet: a process that found no primary
    # rejects logins at once for up to 2 s (FailureBackoffTime), then
    # connects, East1 first (2 s to time out), then East2.
    login_until "OTP at West" west 10
    routes_until "West and East2 advertise; East1, cut off, does not" "west,east2 west,east2" 30
    T0=$SECONDS
    before=$(rewinds east1)
    heal east1
    cluster "East1 rejoins as a standby" "east1=quorum east2=leader west=quorum" east2
    check "...after pg_rewind removed its unconfirmed commit" 1 "$(($(rewinds east1) - before))"
    wait_for "East1 has East2's data (alice's counter)" "$C" east1 "$ALICE"
    T0=$SECONDS
    routes_until "East1 advertises again" "$ALL3" 30
    switchover east1 east1
    cluster "back to normal, East1 the primary" "$NORMAL" east1
}

lab_start
lab_setup

# GEO_REPEAT: East1 cut off again and again, and nothing else.
if ((REPEAT)); then
    first=0
    for i in $(seq "$REPEAT"); do
        east1_cut_off
        ok=no
        [[ $FIRST == *'Successfully switched over to "east1"'* ]] && { ok=yes; first=$((first + 1)); }
        echo "Switchback $i of $REPEAT, at the first try: $ok ($FIRST)"
        echo "  before the try: ${FIRST_TOPO:-no table}"
        # The next cycle needs East1 the primary again.
        [[ $(node east1 members 2>/dev/null) == "$NORMAL" ]] \
            || { echo "Stopped after switchback $i: East1 is not the primary again"; break; }
    done
    echo
    echo "Switchback: $first of $i at the first try"
    printf 'Three sites: %d passed, %d failed\n' "$pass" "$fail"
    [[ $fail -eq 0 ]]
    exit
fi

echo
echo "== Normal operation"
login "OTP at East1"                            ACCEPT east1
login "the same OTP at West"                    "REJECT: Replay attack detected" west "$C"
login "OTP at West"                             ACCEPT west
login "OTP at East2"                            ACCEPT east2
check "every site's Radiator uses east1" "east1 east2 west" "$(uses east1)"
check "Patroni's REST API: /primary on east1, east2, west" "200 503 503" "$(each rest primary)"
check "Patroni's REST API: /replica on east1, east2, west" "503 200 200" "$(each rest replica)"
check "Patroni's REST API: /health on east1, east2, west" "200 200 200" "$(each rest health)"
wait_for "West's standby has alice's counter ($C)" "$C" west "$ALICE"
for n in "${SITES[@]}"; do median_login "$n"; done
# At the East sites, mostly the time to write the commit to disk on the
# primary and on East2; the lab's three servers share one disk.
between "login time at East1, median ms"                           1 100 "${LAT[east1]}"
between "login time at East2, median ms"                           1 100 "${LAT[east2]}"
between "login time at West, median ms (two round trips to East1)" 110 300 "${LAT[west]}"

echo
echo "== Planned switchovers under load: four logins at a time at each site"
read -r -a all_load <<<"${LOAD[*]}"
for u in "${all_load[@]}"; do
    IFS=: read -r user pub priv <<<"$u"
    node west admin add -u "$user" -P "$pub" -p "$priv" -k $K1 -w s3cr3t >/dev/null &
done
wait
under_load east2 1
cluster "East2 is the primary" "east1=quorum east2=leader west=quorum" east2
under_load east1 1001
cluster "back to normal, East1 the primary" "$NORMAL" east1
check "none of their logins was rejected as a replay" 0 "$(($(each load_replays | tr ' ' +)))"
for u in "${all_load[@]}"; do node west admin delete "${u%%:*}" >/dev/null & done
wait
T0=$SECONDS
routes_until "all three sites advertise" "$ALL3" 60

echo
echo "== Anycast: one address for the three sites"
nas "OTP from the NAS behind West's router, IPv4" "ACCEPT from $ANY4 by west" 4
nas "OTP from the NAS, IPv6"                    "ACCEPT from $ANY6 by west" 6
read -r user password <<<"$(node west check-cred)"
nas_login "$ANY4" "$user" "$password"
check "the anycast check's user, from the NAS (an OTP ahead of the check's)" \
    "REJECT from $ANY4 by west" "$NAS"
check "...West's check is not disturbed" advertised "$(node west anycast-status | head -1 | cut -d' ' -f1)"
check "logins.log has that one, and none of the check's" "1 0" \
    "$(for e in refused accepted; do docker exec "$L-west" grep -c "\"event\":\"$e\",\"user\":\"anycast-west\"" /var/log/radiator/records/logins.log; done | paste -sd' ')"

echo
echo "== Anycast: Radiator stops at West"
T0=$SECONDS
docker exec "$L-west" systemctl stop radiator
routes_until "West withdraws after 3 failed checks" "$EAST" 40
between "...seconds after Radiator stopped" 10 17 "$RT"
withdraw_s=$RT
nas "OTP from the NAS, IPv4: East1 answers" "ACCEPT from $ANY4 by east1" 4
nas "OTP from the NAS, IPv6"                "ACCEPT from $ANY6 by east1" 6
T0=$SECONDS
docker exec "$L-west" systemctl start radiator
routes_until "West advertises again after 2 good checks" "$ALL3" 40
advertise_s=$RT
# Radiator started while the addresses were off lo: it listens on them
# because the server may bind to addresses it doesn't have.
nas "OTP from the NAS, IPv4: West again" "ACCEPT from $ANY4 by west" 4
nas "OTP from the NAS, IPv6"             "ACCEPT from $ANY6 by west" 6

echo
echo "== Anycast: stop West's check (maintenance)"
T0=$SECONDS
docker exec "$L-west" systemctl stop yubikey-anycast
routes_until "stopping the check withdraws West at once" "$EAST" 10
check "...the addresses are off lo" "not running, on lo: none" \
    "$(node west anycast-status | head -2 | paste -sd',' | sed 's/,/, /')"
nas "OTP from the NAS: East1 answers" "ACCEPT from $ANY4 by east1" 4
T0=$SECONDS
docker exec "$L-west" systemctl start yubikey-anycast
routes_until "West advertises again when its check starts" "$ALL3" 30

echo
echo "== Reboot West (a standby)"
docker stop -t 60 "$L-west" >/dev/null
check "West's anycast routes are gone" "$EAST" "$(node rtr routes)"
nas "OTP from the NAS while West is down: East1 answers" "ACCEPT from $ANY4 by east1" 4
logins "5 OTPs at East1, West down" east1
between "...no slower than usual (median ms)" 1 100 "$MS"
docker start "$L-west" >/dev/null
booted west
cluster "West is back and confirms commits again" "$NORMAL" east1
login "OTP at West after its reboot"            ACCEPT west
T0=$SECONDS
routes_until "West advertises again" "$ALL3" 30
nas "OTP from the NAS: West answers" "ACCEPT from $ANY4 by west" 4

echo
echo "== West loses power"
T0=$SECONDS
docker kill "$L-west" >/dev/null
routes_until "BFD: the router drops West's anycast routes" "$EAST" 10
bfd_s=$RT
between "...within 2 s" 0 2 "$RT"
nas "OTP from the NAS: East1 answers" "ACCEPT from $ANY4 by east1" 4
docker start "$L-west" >/dev/null
booted west
cluster "West is back" "$NORMAL" east1
T0=$SECONDS
routes_until "West advertises again" "$ALL3" 60

echo
echo "== Reboot East2 (the standby that usually confirms first)"
both_confirm "West may confirm East1's commits again"
docker stop -t 60 "$L-east2" >/dev/null
logins "5 OTPs at East1, East2 down" east1
between "...each commit now waits for West (median ms)" 55 300 "$MS"
docker start "$L-east2" >/dev/null
booted east2
cluster "East2 is back" "$NORMAL" east1
login "OTP at East2 after its reboot"           ACCEPT east2

echo
echo "== Reboot East1 (the primary)"
login "OTP at West, just before"                ACCEPT west
last=$C
T0=$SECONDS
docker stop -t 60 "$L-east1" >/dev/null
login_until "OTP at West while East1 shuts down" west 30
leader "East2 took over, not West" east2 east2
login "OTP $last again (from before the reboot)" "REJECT: Replay attack detected" east2 "$last"
docker start "$L-east1" >/dev/null
booted east1
cluster "East1 rejoins as a standby" "east1=quorum east2=leader west=quorum" east2
switchover east1 east2
cluster "back to normal, East1 the primary" "$NORMAL" east1
login "OTP at West"                             ACCEPT west

echo
echo "== The primary (East1) loses power"
login "OTP at East2, just before"               ACCEPT east2
last=$C
T0=$SECONDS
since=$(date +%s)
docker kill "$L-east1" >/dev/null
login "OTP at East2, no primary yet"            "REJECT: Yubikey secret not found in database" east2
login_until "OTP at East2 once Patroni promotes a standby" east2 60
leader "East2 took over, not West" east2 east2 10
# No site can log in until East2 is the primary, longer than three checks:
# West and East2 withdraw too, and the NAS gets no answer until they
# advertise again.
routes_until "West and East2 advertise again" "west,east2 west,east2" 60
nas "OTP from the NAS: West answers" "ACCEPT from $ANY4 by west" 4
for n in west east2; do
    tr=$(transitions "$n" "$since")
    check "$n withdrew while there was no primary, then advertised again [$tr]" yes \
        "$([[ $tr =~ ^withdrawn\ [0-9]+\ s,\ advertised\ [0-9]+\ s$ ]] && echo yes || echo "${tr:-no change}")"
    [[ $n == west ]] && { failover_s=${tr##*advertised }; failover_s=${failover_s% s}; }
done
login "OTP $last again (from before the power loss)" "REJECT: Replay attack detected" west "$last"
login "OTP at West"                             ACCEPT west
docker start "$L-east1" >/dev/null
booted east1
cluster "East1 rejoins as a standby" "east1=quorum east2=leader west=quorum" east2
T0=$SECONDS
routes_until "East1 advertises again" "$ALL3" 30
switchover east1 east1
cluster "back to normal, East1 the primary" "$NORMAL" east1

echo
echo "== Patroni on the primary (East1) crashes"
login "OTP at East1, just before"               ACCEPT east1
pid=$(docker exec "$L-east1" systemctl show -P MainPID patroni@yubikey)
T0=$SECONDS
docker exec "$L-east1" systemctl kill --kill-whom=main -s KILL patroni@yubikey
# systemd starts Patroni again 100 ms after the crash (the lab sets
# Restart=on-failure, and no RestartSec): wait up to 20 s for its new PID,
# and for the unit to be active. A unit of Type=notify, as in PostgreSQL's
# repository, stays "activating" until Patroni tells systemd it is ready.
while ((SECONDS - T0 < 20)); do
    p=$(docker exec "$L-east1" systemctl show -P MainPID patroni@yubikey)
    s=$(docker exec "$L-east1" systemctl is-active patroni@yubikey)
    [[ $p != 0 && $p != "$pid" && $s == active ]] && break
    sleep 0.2
done
check "systemd started Patroni again [after $((SECONDS - T0)) s]" active "$s"
login "OTP at East1"                            ACCEPT east1
login "OTP at West"                             ACCEPT west
# Wait until the new Patroni holds the lease again: /primary answers 200.
# If it never does, the lease runs out within 30 s (ttl) and the check fails.
while ((SECONDS - T0 < 40)); do
    [[ $(node east1 api east1 primary) == 200 ]] && break
    sleep 0.2
done
check "East1 kept the lease: no failover [after $((SECONDS - T0)) s]" "$NORMAL" "$(node east2 members)"

east1_cut_off

echo
echo "Login times (median, warm connections): East1 ${LAT[east1]} ms, East2 ${LAT[east2]} ms, West ${LAT[west]} ms"
echo "Anycast: West withdrawn ${withdraw_s} s after its Radiator stopped, back ${advertise_s} s after it started;" \
     "dropped in under $((bfd_s + 1)) s after a power loss (BFD); back ${failover_s} s after the primary lost power"
echo "Planned switchovers, four logins at a time at each site, all accepted; the slowest login: $SWLOG"
printf 'Three sites: %d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
