# shellcheck shell=bash
#
# geo-lib.sh - The lab of the three-site tests (geo.sh, geo2.sh), sourced by
# them after they set root (the repository), image (the test image that
# run.sh builds), and LAB and NET.
# Each lab has its own names and subnets, so that the labs can run at the
# same time. LAB names the containers, the networks, the volume and the
# lock: yk-LAB-*. NET sets the subnets: the sites' are 172.16.NET.0/24 and
# fd53:NET::/64, the NAS's the next ones (NET+1). geo.sh's lab (LAB=geo,
# NET=97):
#
#   yk-geo-east1  172.16.97.11  east1.yk.test: the usual primary
#   yk-geo-east2  .12           east2.yk.test
#   yk-geo-west   .13           west.yk.test: primary only as a last resort
#                               (failover_priority 1, not 2)
#   yk-geo-rtr    .2            West's router (FRR), preferring West, then
#                               East1, then East2; also on yk-geo-nas
#                               (172.16.98.0/24) as .2
#   yk-geo-nas    172.16.98.10  a RADIUS client behind the router, which
#                               logs in at the anycast addresses; also the
#                               admins' machine
#
# geo2.sh's: LAB=geo2, NET=105 (yk-geo2-*, 172.16.105.0/24, 172.16.106.0/24).
# Each takes LAB and NET from the environment if they are set there (run.sh
# clears them), so a lab can also run beside itself:
# LAB=geo3 NET=107 tests/radiator/geo.sh IMAGE.
#
# Each site runs systemd with etcd, PostgreSQL under Patroni
# (patroni@yubikey) and Radiator, as the guide's "Three sites" section sets
# them up. Traffic control in each container adds the WAN: 55 ms round trip
# between West and East, 4 ms between the East sites. Patroni keeps one
# standby synchronous ("ANY 1 (east2,west)"), so every committed login is on
# two sites. Every Radiator server lists PGHOST=east1,east2,west and uses
# whichever is the primary.
#
# Anycast, as the guide's "Anycast" section sets it up: each site's FRR
# advertises 192.0.2.153 and 2001:db8:153::153 with BGP, with BFD, while
# yubikey-anycast.sh keeps them on lo (while its logins work). The sites run
# yubikey-anycast.sh and yubikey-partition.sh from the radiator-yubikey
# package, with its systemd units. The steps in the containers are in
# geo-node.sh.
#
# The containers get CAP_SYS_ADMIN (systemd mounts its cgroups) and
# CAP_NET_ADMIN (traffic control in their own network), not --privileged:
# they see no host devices and cannot change host kernel settings.
#
# lab_start takes the lab's lock (one lab of each name at a time), removes a
# lab left from before (and this one at the end, unless KEEP=1), and makes
# work, a temporary folder (removed at the end); lab_setup starts the
# containers, and sets up etcd, Patroni, Radiator and anycast on the sites,
# with its checks. The rest are helpers: check, node, login, cluster, ...

# shellcheck disable=SC2034,SC2154  # the variables are the callers' (root, image), or theirs to use

pass=0 fail=0
SITES=(east1 east2 west)

# L: the prefix of the lab's names; N4, N6: the sites' subnets; D4, D6: the
# NAS's.
L=yk-$LAB N4=172.16.$NET N6=fd53:$NET D4=172.16.$((NET + 1)) D6=fd53:$((NET + 1))
declare -A IP=([east1]=$N4.11 [east2]=$N4.12 [west]=$N4.13 [rtr]=$N4.2)
declare -A IP6=([east1]=$N6::11 [east2]=$N6::12 [west]=$N6::13 [rtr]=$N6::2)
NAS4=$D4.10 NAS6=$D6::10

remove_lab() {
    docker rm -f "$L-east1" "$L-east2" "$L-west" "$L-rtr" "$L-nas" >/dev/null 2>&1
    docker network rm "$L" "$L-nas" >/dev/null 2>&1
    docker volume rm "$L-lab" >/dev/null 2>&1
}

# remove_work: remove work, the lab's temporary folder.
remove_work() {
    local w=${work#/tmp/yk-geo-work.}
    rm -rf -- "/tmp/yk-geo-work.${w:?}"
}

# lab_start: one run of this lab at a time on this host: a second run would
# remove the first run's containers. The kernel frees the lock when the
# script, and every command it started, has ended. The lock file stays; it
# does no harm. Removes a lab left from before; sets work, a temporary
# folder, removed at the end (also with KEEP=1).
lab_start() {
    exec 9>>"/tmp/yk-lab-$LAB.lock"
    flock -n 9 || { echo "${0##*/}: another $LAB lab is running on this host (lock /tmp/yk-lab-$LAB.lock). Try again when it ends." >&2; exit 2; }
    remove_lab
    work=$(mktemp -d /tmp/yk-geo-work.XXXXXX) || exit 1
    if [[ ${KEEP-} == 1 ]]; then
        trap 'remove_work; echo "KEEP=1: the containers are still running"' EXIT
    else
        trap 'remove_lab; remove_work' EXIT
    fi
}

# node NAME COMMAND [ARGS]: one geo-node.sh step on a site's server.
node() {
    local n=$1; shift
    docker exec "$L-$n" bash /repo/tests/radiator/geo-node.sh "$@"
}

# each COMMAND [ARGS]: run COMMAND ARGS SITE for the three sites at once;
# print their outputs on one line, in the order of SITES.
each() {
    local n f=$work/each-$BASHPID pids=()
    for n in "${SITES[@]}"; do "$@" "$n" >"$f-$n" & pids+=($!); done
    wait "${pids[@]}"
    for n in "${SITES[@]}"; do cat "$f-$n"; done | paste -sd' '
}

# booted NAME: wait for systemd on NAME to finish starting its services.
booted() {
    local s
    for _ in $(seq 120); do
        s=$(docker exec "$L-$1" systemctl is-system-running 2>/dev/null)
        [[ $s == running || $s == degraded ]] && return 0
        sleep 0.5
    done
    echo "$1 did not finish booting ($s)"
    return 1
}

# check LABEL EXPECTED ACTUAL: count and print one result.
check() {
    if [[ $3 == "$2" ]]; then
        pass=$((pass + 1)); printf 'PASS  %s: %s\n' "$1" "$3"
    else
        fail=$((fail + 1)); printf 'FAIL  %s: expected %s, got %s\n' "$1" "$2" "$3"
    fi
}

# between LABEL LOW HIGH VALUE: check that VALUE is a number from LOW to HIGH.
between() {
    if [[ $4 =~ ^[0-9]+$ ]] && (($4 >= $2 && $4 <= $3)); then
        pass=$((pass + 1)); printf 'PASS  %s: %s (%s to %s)\n' "$1" "$4" "$2" "$3"
    else
        fail=$((fail + 1)); printf 'FAIL  %s: expected %s to %s, got %s\n' "$1" "$2" "$3" "$4"
    fi
}

# OTPs are alice's, session 0; C is the counter of the last one sent.
C=0

# login LABEL EXPECTED SITE [COUNTER [TIMEOUT]]: alice logs in at SITE with
# the OTP for COUNTER, by default a new one, waiting up to TIMEOUT seconds
# (default 15) for an answer. Sets MS to the time Radiator took to answer.
MS=0
login() {
    local out counter=${4:-$((C + 1))}
    ((counter > C)) && C=$counter
    out=$(node "$3" login alice s3cr3t "$counter" 0 "${5:-15}")
    MS=$(tail -1 <<<"$out")
    check "$1 [$3, OTP $counter, $MS ms]" "$2" "$(head -1 <<<"$out")"
}

# logins LABEL SITE: five new OTPs at SITE, all to be accepted. Sets MS to
# the median time Radiator took to answer.
logins() {
    local i out answers=() times=()
    for i in 1 2 3 4 5; do
        C=$((C + 1))
        out=$(node "$2" login alice s3cr3t "$C" 0)
        answers+=("$(head -1 <<<"$out")")
        times+=("$(tail -1 <<<"$out")")
    done
    MS=$(printf '%s\n' "${times[@]}" | sort -n | sed -n 3p)
    check "$1 [$2, OTPs $((C - 4)) to $C, median $MS ms]" "ACCEPT ACCEPT ACCEPT ACCEPT ACCEPT" "${answers[*]}"
}

# login_settled LABEL EXPECTED SITE COUNTER: alice logs in at SITE with
# COUNTER's OTP, once a second while there is no answer or Radiator can't
# reach its database (for up to 20 s, as when it restarts); then checks the
# answer. A replayed OTP stays rejected, however often it is sent.
login_settled() {
    local out answer start=$SECONDS
    while :; do
        out=$(node "$3" login alice s3cr3t "$4" 0 5)
        answer=$(head -1 <<<"$out")
        [[ $answer == "NO REPLY" || $answer == "REJECT: Yubikey secret not found in database" ]] || break
        ((SECONDS - start < 20)) || break
        sleep 1
    done
    MS=$(tail -1 <<<"$out")
    check "$1 [$3, OTP $4, $MS ms]" "$2" "$(head -1 <<<"$out")"
}

# login_until LABEL SITE [LIMIT]: a new OTP at SITE once a second until one
# is accepted, for up to LIMIT seconds (default 60). Reports the seconds
# since T0, which the caller sets when the failure starts.
T0=0
login_until() {
    local out start=$SECONDS
    while ((SECONDS - start < ${3:-60})); do
        C=$((C + 1))
        out=$(node "$2" login alice s3cr3t "$C" 0 5 | head -1)
        [[ $out == ACCEPT ]] && break
        sleep 1
    done
    check "$1 [$2, OTP $C, after $((SECONDS - T0)) s]" ACCEPT "$out"
}

# topology LABEL: prints LABEL, then patronictl's table of the members on
# stdin as one line: each member's role, state, timeline (TL) and lag. The
# table is from 'list', or the first one that 'switchover' prints. The lag is
# how far the member's received changes are behind the last position the
# leader wrote to etcd, in MB, rounded; the replay lag follows when it
# differs: "east1 (Quorum Standby, streaming, TL 4, lag 2 MB, replay lag
# 3 MB), east2 (Leader, running, TL 4)". Prints nothing without a table.
topology() {
    awk -F'|' -v label="$1" '
        function trim(s) { gsub(/^ +| +$/, "", s); return s }
        function cell(c) { return (c in col) ? trim($col[c]) : "" }
        !/^[+|]/ { if (seen) exit; next }
        { seen = 1 }
        /^\+/ { next }
        !header {
            for (i = 2; i < NF; i++) {
                c = trim($i)
                if (c == "Lag") c = (lags++ ? "Replay Lag" : "Receive Lag")
                col[c] = i
            }
            header = 1; next
        }
        cell("Member") == "" { next }
        {
            s = cell("Member") " (" cell("Role") ", " cell("State")
            if (cell("TL") != "") s = s ", TL " cell("TL")
            r = cell("Receive Lag"); p = cell("Replay Lag")
            if (r != "" && r == p) s = s ", lag " r " MB"
            else if (r != "" || p != "")
                s = s ", lag " (r == "" ? "unknown" : r " MB") ", replay lag " (p == "" ? "unknown" : p " MB")
            out = out (out == "" ? "" : ", ") s ")"
        }
        END { if (out != "") print label out }'
}

# cluster LABEL EXPECTED FROM [LIMIT]: poll the members' roles, as FROM sees
# them in etcd, for up to LIMIT seconds (default 60). When they don't match,
# it also prints the members as patronictl on FROM lists them (see topology).
cluster() {
    local start=$SECONDS out
    while ((SECONDS - start < ${4:-60})); do
        out=$(node "$3" members 2>/dev/null)
        [[ $out == "$2" ]] && break
        sleep 0.2
    done
    check "$1 [after $((SECONDS - start)) s]" "$2" "$out"
    [[ $out == "$2" ]] || node "$3" ctl list 2>/dev/null | topology "  patronictl list on $3: "
}

# leader LABEL NAME FROM [LIMIT]: wait for NAME to be the running leader, as
# FROM sees it, for up to LIMIT seconds (default 60). A member that stopped
# stays in the list until its entry in etcd expires (ttl, 30 s).
leader() {
    local start=$SECONDS out
    while ((SECONDS - start < ${4:-60})); do
        out=$(node "$3" members 2>/dev/null)
        [[ " $out " == *" $2=leader "* ]] && break
        sleep 0.2
    done
    check "$1 [after $((SECONDS - T0)) s]" "$2=leader" "$(grep -o '[a-z0-9]*=leader' <<<"$out")"
}

# wait_for LABEL EXPECTED NODE SQL [LIMIT]: poll SQL on NODE for up to LIMIT
# seconds (default 10).
wait_for() {
    local start=$SECONDS out
    while ((SECONDS - start < ${5:-10})); do
        out=$(node "$3" sql yubikey "$4" 2>/dev/null)
        [[ $out == "$2" ]] && break
        sleep 0.2
    done
    check "$1 [after $((SECONDS - start)) s]" "$2" "$out"
}

# both_confirm LABEL: wait until either standby may confirm East1's commits.
# When a standby is back, Patroni shows it as "quorum" some seconds before
# PostgreSQL's synchronous_standby_names has it again. Until then, commits
# wait for the other standby alone: a login at East1 gets no answer when a
# lab takes that one away.
both_confirm() { wait_for "$1" "ANY 1 (east2,west)" east1 "SHOW synchronous_standby_names" 60; }

# partition SITE: cut SITE off from the other two sites, on the three at
# once; heal SITE: undo it.
partition() {
    local n others=() pids=()
    for n in "${SITES[@]}"; do [[ $n != "$1" ]] && others+=("$n"); done
    node "$1" cut "${others[@]}" & pids+=($!)
    for n in "${others[@]}"; do node "$n" cut "$1" & pids+=($!); done
    wait "${pids[@]}"
}
heal() {
    local n others=() pids=()
    for n in "${SITES[@]}"; do [[ $n != "$1" ]] && others+=("$n"); done
    node "$1" heal "${others[@]}" & pids+=($!)
    for n in "${others[@]}"; do node "$n" heal "$1" & pids+=($!); done
    wait "${pids[@]}"
}

# ctl_switchover TO: a planned switchover to TO, with patronictl. Patroni
# can refuse it while TO is not ready, as just after TO rejoined, and
# patronictl then still exits 0. So it tries again, for up to 30 s, until
# patronictl reports TO switched to or already the leader. A try with no
# result in time can still succeed: the next try then finds TO the leader.
# For each try that failed, it prints patronictl's answer, then the members
# as patronictl listed them before the try (see topology). Sets FIRST to the
# first try's answer, and FIRST_TOPO to the members before it. Patroni
# switches over only to a Quorum Standby at most 1 MB behind
# (maximum_lag_on_failover) whose REST API answers the leader within 2 s.
ctl_switchover() {
    local out answer try=0 start=$SECONDS
    while :; do
        try=$((try + 1))
        out=$(node "$1" ctl switchover --candidate "$1" --force 2>&1)
        answer=$(grep -v -e '^[+|]' -e '^Current cluster topology' <<<"$out" | paste -sd' ')
        ((try > 1)) || { FIRST=$answer; FIRST_TOPO=$(topology '' <<<"$out"); }
        [[ $out == *"Successfully switched over to \"$1\""* || $out == *"Member $1 is already the leader"* ]] && return 0
        printf 'switchover to %s: %s\n' "$1" "$answer"
        topology '  before the try: ' <<<"$out"
        ((SECONDS - start < 30)) || return 0
        sleep 2
    done
}

# switchover TO SITE: a planned switchover from the current leader to TO;
# reports how long logins at SITE are rejected.
switchover() {
    T0=$SECONDS
    ctl_switchover "$1"
    login_until "OTP at $2 after a planned switchover to $1" "$2" 30
}
# back_to_east1: the same to East1, unless Patroni chose it already (then a
# login there instead: the same number of checks either way).
back_to_east1() {
    if [[ $(node east1 members) == "$NORMAL" ]]; then
        T0=$SECONDS
        login_until "OTP at east1, already the primary" east1 30
    else
        switchover east1 east1
    fi
}

# one_leader LABEL: wait for all three to be up, streaming, with East1 or
# East2 as the leader, for up to 90 s.
one_leader() {
    local start=$SECONDS out
    while ((SECONDS - start < 90)); do
        out=$(node east1 members 2>/dev/null)
        [[ $out =~ ^east1=(leader|quorum)\ east2=(leader|quorum)\ west=quorum$ && $out == *leader* ]] && break
        sleep 0.2
    done
    check "$1 [after $((SECONDS - start)) s]" "one leader in the East, all streaming" \
        "$( [[ $out =~ ^east1=(leader|quorum)\ east2=(leader|quorum)\ west=quorum$ && $out == *leader* ]] \
            && echo "one leader in the East, all streaming" || echo "$out")"
}

# routes_until LABEL EXPECTED [LIMIT]: wait up to LIMIT seconds (default 60)
# for the anycast routes on West's router to be EXPECTED, as geo-node.sh
# 'routes' prints them. Sets RT to the seconds since T0.
RT=0
routes_until() {
    local start=$SECONDS out
    while ((SECONDS - start < ${3:-60})); do
        out=$(node rtr routes 2>/dev/null)
        [[ $out == "$2" ]] && break
        sleep 0.5
    done
    RT=$((SECONDS - T0))
    check "$1 [after $RT s]" "$2" "$out"
}

# nas_count SITE: the number of logins from the NAS in SITE's authentication
# log, "x" when SITE is down. nas_logins: each site's, on one line.
nas_count() {
    local out
    out=$(docker exec "$L-$1" grep -c "client='\($NAS4\|$NAS6\)'" \
              /var/log/radiator/authentication.log 2>/dev/null)
    echo "${out:-x}"
}
nas_logins() { each nas_count; }

# nas_login ADDRESS USER PASSWORD: one login from the NAS, behind West's
# router. Sets NAS to "ANSWER by SITE" (SITE from the authentication logs:
# "nobody" when none logged it) and MS to Radiator's time.
NAS=''
nas_login() {
    local before after out who=() i
    before=$(nas_logins)
    out=$(docker exec "$L-nas" bash /repo/tests/radiator/geo-node.sh nas-login "$@")
    MS=$(tail -1 <<<"$out")
    for _ in 1 2 3 4 5; do
        after=$(nas_logins)
        [[ $after != "$before" ]] && break
        [[ $out == "NO REPLY"* ]] && break
        sleep 0.2
    done
    read -ra b <<<"$before"
    read -ra a <<<"$after"
    for i in 0 1 2; do [[ ${a[i]} != "${b[i]}" && ${a[i]} != x ]] && who+=("${SITES[i]}"); done
    NAS="$(head -1 <<<"$out") by ${who[*]:-nobody}"
}

# nas LABEL EXPECTED FAMILY: alice logs in from the NAS with a new OTP, at
# the IPv4 (FAMILY 4) or IPv6 (6) anycast address.
ANY4=192.0.2.153 ANY6=2001:db8:153::153
K1=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
nas() {
    local addr=$ANY4
    [[ $3 == 6 ]] && addr=ipv6:$ANY6
    C=$((C + 1))
    nas_login "$addr" alice "s3cr3t:$(docker exec "$L-nas" /repo/tests/make-otp.sh vvccccbbcdef 4a6f8e2d1c3b $K1 "$C" 0)"
    check "$1 [OTP $C, $MS ms]" "$2" "$NAS"
}

ALICE="SELECT counter FROM yubikeys WHERE username = 'alice'"
NORMAL="east1=leader east2=quorum west=quorum"
ALL3="west,east1,east2 west,east1,east2"
EAST="east1,east2 east1,east2"

# lab_setup: the networks, the volume with the radiator-yubikey package, and
# the containers; then etcd, Patroni, Radiator and anycast on the sites, as
# the guide sets them up, with the setup's checks.
lab_setup() {
    local n p pids=() sysctls
    docker network create --ipv6 --subnet "$N4.0/24" --subnet "$N6::/64" "$L" >/dev/null || exit 1
    docker network create --ipv6 --subnet "$D4.0/24" --subnet "$D6::/64" "$L-nas" >/dev/null || exit 1
    docker volume create "$L-lab" >/dev/null || exit 1
    # The radiator-yubikey package, in the shared volume, for the sites to install.
    docker run --rm -v "$root:/repo:ro" -v "$L-lab:/lab" "$image" /repo/packaging/build-deb.sh /lab/deb >/dev/null || exit 1
    # SIGRTMIN+3 makes systemd shut down cleanly, so 'docker stop' and 'docker
    # restart' are a clean shutdown and reboot; 'docker kill' is a power loss.
    # The sites may bind to addresses they don't have (the anycast addresses
    # while they are off lo); the router forwards. The host names are short:
    # Docker maps a container's host name to its IPv6 address too, and the
    # servers reach each other over IPv4 only (as their /etc/hosts lines say).
    # NET tells geo-node.sh the lab's subnets.
    for n in "${SITES[@]}" rtr; do
        if [[ $n == rtr ]]; then
            sysctls=(--sysctl net.ipv4.ip_forward=1 --sysctl net.ipv6.conf.all.forwarding=1)
        else
            sysctls=(--sysctl net.ipv4.ip_nonlocal_bind=1 --sysctl net.ipv6.ip_nonlocal_bind=1)
        fi
        docker run -d --name "$L-$n" --hostname "$n" --network "$L" --ip "${IP[$n]}" \
            --ip6 "${IP6[$n]}" "${sysctls[@]}" -e NET="$NET" \
            --add-host "east1.yk.test:${IP[east1]}" --add-host "east2.yk.test:${IP[east2]}" \
            --add-host "west.yk.test:${IP[west]}" \
            --cap-add SYS_ADMIN --cap-add NET_ADMIN --security-opt apparmor=unconfined --cgroupns private \
            --tmpfs /run --tmpfs /run/lock --stop-signal SIGRTMIN+3 \
            -v "$root:/repo:ro" -v "$L-lab:/lab" "$image" \
            sh -c 'mount -o remount,bind,rw /sys/fs/cgroup && exec /lib/systemd/systemd' >/dev/null || exit 1
    done
    docker network connect --ip "$D4.2" --ip6 "$D6::2" "$L-nas" "$L-rtr" || exit 1
    docker run -d --name "$L-nas" --hostname nas --network "$L-nas" --ip "$NAS4" \
        --ip6 "$NAS6" -e NET="$NET" --cap-add NET_ADMIN -v "$root:/repo:ro" "$image" sleep infinity >/dev/null || exit 1

    echo "== Setup: etcd, Patroni and Radiator on three sites"
    for n in "${SITES[@]}"; do booted "$n" || exit 1; done
    node east1 pki
    # Each site's own steps run on the three sites at once.
    for n in "${SITES[@]}"; do { node "$n" wan-install; node "$n" etcd-setup; } & done
    wait
    between "round trip West to East1 (ms)"  55 60 "$(node west rtt east1)"
    between "round trip East1 to East2 (ms)" 4 8   "$(node east1 rtt east2)"
    for n in "${SITES[@]}"; do node "$n" etcd-start & done
    wait
    check "etcd: three members, all healthy" 3 \
        "$(node west etcdctl endpoint health --cluster 2>&1 | grep -c 'is healthy')"
    node east1 patroni-setup 2 &
    node east2 patroni-setup 2 &
    node west patroni-setup 1 &
    wait
    node east1 patroni-start
    cluster "Patroni bootstraps the database on east1" "east1=leader" east1
    node east2 patroni-start
    node west patroni-start
    cluster "east2 and west are copied from east1 and confirm its commits" "$NORMAL" east1
    check "east1 waits for one of the two standbys" "ANY 1 (east2,west)" \
        "$(node east1 sql postgres 'SHOW synchronous_standby_names')"
    node east1 db-init
    for n in "${SITES[@]}"; do node "$n" rad-setup & pids+=($!); done
    for p in "${pids[@]}"; do wait "$p" || exit 1; done
    check "DBSource from 'config'" \
        "dbi:Pg:dbname=yubikey;host=east1.yk.test,east2.yk.test,west.yk.test;port=5432;sslmode=verify-full;sslrootcert=/etc/radiator/pg-ca.crt;connect_timeout=2;target_session_attrs=read-write" \
        "$(docker exec "$L-west" awk '/^ +DBSource/ {print $2; exit}' /etc/radiator/conf.d/yubikey.conf)"
    node west admin add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $K1 -w s3cr3t >/dev/null
    check "the admin adds alice at West; she is on the primary" alice \
        "$(node east1 sql yubikey 'SELECT username FROM yubikeys')"
    node nas nas-setup
    # The router first, so that it listens when the sites open their BGP sessions.
    node rtr router-setup
    for n in "${SITES[@]}"; do node "$n" frr-setup & done
    wait
    T0=$SECONDS
    for n in "${SITES[@]}"; do node "$n" anycast-setup >"$work/anycast-$n" & done
    wait
    check "the anycast check's first login, at each site" "ACCEPT ACCEPT ACCEPT" \
        "$(for n in "${SITES[@]}"; do cut -d' ' -f1 "$work/anycast-$n"; done | paste -sd' ')"
    routes_until "West's router has the anycast routes of all three sites, West's first" "$ALL3"
    check "...a BGP session with BFD to each site, over IPv4 and over IPv6" "BGP 6, BFD 6" "$(node rtr sessions)"
}
