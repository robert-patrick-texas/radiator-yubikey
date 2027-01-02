#!/usr/bin/env bash
#
# run.sh - Test yubikey-db.sh against a real Radiator, in a Docker container.
#
# Usage: tests/radiator/run.sh DIR [LAB...]
#   LAB: one of the labs below (all of them by default).
#   DIR holds the Radiator packages from Radiator Software, which are not part
#   of this repository: radiator_<version>_all.deb and
#   radiator-radius-utilxs_<version>_amd64.deb.
#
# Builds an Ubuntu image with Radiator, SQLite, PostgreSQL and Patroni
# (from PostgreSQL's apt repository), etcd and FRR, at the versions in
# versions.env, tagged
# yk-radiator-test:<Radiator version> and, for this run alone,
# yk-radiator-test:<Radiator version>-run<PID>. For the turn-key labs, it
# also builds their servers' image, yk-turnkey-base:<Ubuntu version>
# (turnkey-base.Dockerfile). Then it runs the labs, or only those named.
# Docker builds the images' packages again in each new week
# (date +%G-W%V), or when WEEK has a new value (WEEK=$(date +%s) for now).
# The labs:
#   e2e  e2e.sh in a throwaway container with this repository mounted
#        read-only: SQLite, PostgreSQL on the same host, cutover (about 1 min)
#   groups  groups.sh in a throwaway container, as e2e: logins over TACACS+
#        and RADIUS from devices in different device groups, by YubiKey and by
#        service account, on SQLite and then PostgreSQL, and the anycast
#        check over both (about 1 min)
#   syslog  syslog.sh in a throwaway container, as e2e: rsyslog sends the
#        records to a syslog server over RELP, TLS, TCP and UDP, which goes
#        away and comes back, and leaves out what the filter says (about 2 min;
#        apt-get needs network access)
#   ha   ha.sh: two PostgreSQL servers (primary and standby) and two Radiator
#        servers in separate containers, through failures (about 2 min)
#   geo  geo.sh: three sites, each with etcd, PostgreSQL under Patroni,
#        Radiator and FRR, with one anycast address, through reboots, power
#        losses, a Patroni crash and the primary's site cut off (about 7 min)
#   geo2  geo2.sh: a lab like geo's, its own: West cut off, the link
#        between the East sites broken, a standby copied again, two servers
#        down, then partition mode through the same failures, and the
#        automatic backups (about 7 min)
#   package  package.sh: the radiator-yubikey package and install.sh, on fresh
#        Ubuntu containers without Radiator, with Radiator Software's
#        packages, and with Radiator's source; the services under systemd
#        (about 4 min; apt-get in the containers needs network access)
#   turnkey  turnkey.sh: yubikey-turnkey's setup.sh on three fresh Ubuntu
#        servers at once, with two routers and a device: logins at the
#        anycast addresses over RADIUS and TACACS+, the health checks for
#        monitoring, the firewall, a second run, a reboot, a new device,
#        backups, new certificates, new passwords (about 7 min; apt-get
#        needs network access)
#   turnkey2  turnkey2.sh: a lab like turnkey's, its own: two servers lost,
#        --reset on all three and the last backup restored, a server started
#        over in place (about 8 min; apt-get needs network access)
#   turnkey3  turnkey3.sh: a lab like turnkey's, its own: servers rebuilt
#        (about 8 min; apt-get needs network access)
#   turnkey4  turnkey4.sh: a lab like turnkey's, its own: servers replaced
#        (about 8 min; apt-get needs network access)
#   turnkey5  turnkey5.sh: a lab like turnkey's, its own: maintenance (BGP
#        shut down on a server, a router shut down in site.toml, the
#        cluster's maintenance), then etcd down on two servers, then on all
#        three (about 6 min; apt-get needs network access)
#   upgrade  upgrade.sh: a lab like turnkey's, its own, set up with
#        radiator-yubikey OLD (upgrade.sh's OLD: from its git tag, or from
#        the release tarball that OLD_TARBALL=FILE names; while OLD is
#        empty, this folder), then upgraded to this version, to a newer
#        Radiator, and unattended upgrades of PostgreSQL and Patroni from
#        PostgreSQL's apt repository, one server at a time (about 8 min)
# One lab runs with its output on the terminal. Two or more run at the same
# time. Each writes its output to a log file in a new folder, yk-labs.* in $TMPDIR
# (/tmp by default). run.sh shows when each lab starts and ends, and for a
# lab that fails, its failed checks and its log file. Ctrl-C stops every
# lab.
# Each lab stops after about twice its usual time (LIMIT below), so one that
# hangs fails and the others still run; it removes its containers as it
# stops. Labs can also run from two shells: each has its own containers,
# networks and volume. A second run of the same lab stops at once with exit
# status 2, and leaves the running one alone. Needs Docker, usable without sudo (membership of the
# docker group). Exits 0 when every check passes.

set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname -- "$(dirname -- "$here")")
die() { printf 'run.sh: error: %s\n' "$*" >&2; exit 1; }
# geo.sh and geo2.sh read these from the environment (see geo-lib.sh). run.sh
# runs each geo lab in full, with its own names and subnets.
unset LAB NET GEO_REPEAT

LABS=(e2e groups syslog ha geo geo2 package turnkey turnkey2 turnkey3 turnkey4 turnkey5 upgrade)
# Minutes.
declare -A LIMIT=([e2e]=5 [groups]=5 [syslog]=5 [ha]=5 [geo]=15 [geo2]=15 [package]=10 [turnkey]=20 [turnkey2]=20 [turnkey3]=20 [turnkey4]=20 [turnkey5]=20 [upgrade]=20)

dir=${1:-}
[[ -n $dir && -d $dir ]] || die "usage: tests/radiator/run.sh DIR [LAB...] (DIR: the directory with the Radiator .deb packages; LAB: ${LABS[*]})"
shift
which=("$@")
if [[ ${#which[@]} -eq 0 || ${which[*]} == all ]]; then which=("${LABS[@]}"); fi
declare -A seen=()
for lab in "${which[@]}"; do
    [[ -n ${LIMIT[$lab]-} ]] || die "unknown lab '$lab' (${LABS[*]})"
    [[ -z ${seen[$lab]-} ]] || die "lab '$lab' is named twice"
    seen[$lab]=1
done
shopt -s nullglob
rad=("$dir"/radiator_*_all.deb)
utilxs=("$dir"/radiator-radius-utilxs_*.deb)
[[ ${#rad[@]} -eq 1 && ${#utilxs[@]} -eq 1 ]] \
    || die "$dir must hold exactly one radiator_*_all.deb and one radiator-radius-utilxs_*.deb"
command -v docker >/dev/null || die "docker not found"

version=$(dpkg-deb -f "${rad[0]}" Version)
image=yk-radiator-test:$version
# own: this run's tag of the image. A build in another run moves the shared
# tag, and Docker then deletes the old image if no other tag names it. So
# the labs run the own tag, and finish removes it at the end, also after
# Ctrl-C. The shared tag stays, as the next build's cache.
own=$image-run$$ keep=0
ctx=$(mktemp -d)
finish() {
    rm -rf -- "${ctx:?}"
    if ((keep)); then
        echo "KEEP=1: the image $own stays" >&2
    else
        docker image rm "$own" >/dev/null 2>&1 || true
    fi
}
trap finish EXIT
cp -- "${rad[0]}" "${utilxs[0]}" "$here/Dockerfile" "$ctx/"

echo "Building $own (Radiator $version) ..."
# shellcheck source=versions.env
. "$root/versions.env"
docker build -q --build-arg WEEK="${WEEK:-$(date +%G-W%V)}" --build-arg UBUNTU="$UBUNTU" \
    --build-arg POSTGRESQL="$POSTGRESQL" -t "$image" -t "$own" "$ctx" >/dev/null
# The servers' image of the turn-key labs (turnkey-lib.sh's BASE), from ctx,
# which holds Radiator's packages. Built here once: else the turn-key labs
# would all build it at the same moment. Each lab builds it again, from
# Docker's cache, with a tag of its own, and runs that tag; nothing runs
# this build, so it needs no tag of its own. turnkey-lib.sh needs a LAB and
# a NET; nothing here uses them.
for lab in "${which[@]}"; do
    case $lab in
        turnkey*|upgrade)
            # shellcheck source=tests/radiator/turnkey-lib.sh disable=SC1091
            (LAB=run NET=0; . "$here/turnkey-lib.sh"
             echo "Building $BASE (the servers of the turn-key labs) ..."; base_build "$ctx" "$BASE")
            break ;;
    esac
done
# With KEEP=1, every lab but e2e, groups and syslog keeps its containers. finish
# then keeps the own tag for them.
if [[ ${KEEP-} == 1 ]]; then
    for lab in "${which[@]}"; do [[ $lab == e2e || $lab == groups || $lab == syslog ]] || keep=1; done
fi

# lab_cmd LAB: set cmd to the command that runs LAB, within its time limit.
# --foreground: when the time is up, timeout stops the lab alone, and not
# the commands of the lab's EXIT trap, which removes its containers.
lab_cmd() {
    cmd=(timeout --foreground -k 1m "${LIMIT[$1]}m")
    case $1 in
        # --init: the lab stops when its time is up (bash as PID 1 would not).
        e2e|groups|syslog) cmd+=(docker run --rm --init -v "$root:/repo:ro" "$own" bash "/repo/tests/radiator/$1.sh") ;;
        ha|geo|geo2) cmd+=("$here/$1.sh" "$own") ;;
        *)          cmd+=("$here/$1.sh" "$own" "$dir") ;;
    esac
}
timed_out() {
    printf 'run.sh: %s stopped after %s min, about twice its usual time\n' "$1" "${LIMIT[$1]}" >&2
}

if [[ ${#which[@]} -eq 1 ]]; then
    lab=${which[0]} rc=0
    lab_cmd "$lab"
    "${cmd[@]}" || rc=$?
    if [[ $rc == 124 || $rc == 137 ]]; then timed_out "$lab"; fi
    [[ $rc == 0 ]] || exit 1
    exit 0
fi

# Two or more labs: all at once.
declare -A running=() began=()
logs=$(mktemp -d "${TMPDIR:-/tmp}/yk-labs.XXXXXX")
say() { printf '%(%H:%M:%S)T  %s\n' -1 "$*"; }
mmss() { printf '%d:%02d' $(($1 / 60)) $(($1 % 60)); }

# start LAB: run it in the background, its output in its log file. setsid
# gives it a session of its own, so Ctrl-C reaches run.sh alone: a lab
# started with & ignores SIGINT, and would not remove its containers.
# run.sh then stops each lab with TERM. run.sh's child is not a process
# group leader, so setsid runs timeout in place, and $! is timeout's PID.
start() {
    ((!stopping)) || return 0
    lab_cmd "$1"
    setsid "${cmd[@]}" </dev/null >"$logs/$1.log" 2>&1 &
    running[$!]=$1
    began[$1]=$SECONDS
    say "$1: started"
}
stopping=0
stop() {
    trap '' INT TERM HUP
    stopping=1
    echo "run.sh: stopping the labs; each removes its containers" >&2
    kill -TERM "${!running[@]}" 2>/dev/null || true
}
# A closed terminal stops the labs too: they have sessions of their own.
trap stop INT TERM HUP
# From here, run.sh checks each status itself: Ctrl-C can end a command of
# the loop below, and run.sh must still wait for the labs to stop.
set +e

echo "Running ${which[*]}; the logs are in $logs/"
for lab in "${which[@]}"; do start "$lab"; done
failed=()
while ((${#running[@]})); do
    rc=0
    wait -n -p pid "${!running[@]}" || rc=$?
    # Ctrl-C ends the wait with no PID: wait again, for the labs to stop.
    [[ -n ${pid-} ]] || continue
    lab=${running[$pid]}
    unset "running[$pid]"
    log=$logs/$lab.log
    took=$(mmss $((SECONDS - began[$lab])))
    if [[ $rc == 0 ]]; then
        say "$lab: passed in $took ($(grep -E '[0-9]+ passed, [0-9]+ failed$' "$log" | tail -n 1))"
    elif ((stopping)); then
        say "$lab: stopped after $took, log $log"
    else
        failed+=("$lab")
        say "$lab: FAILED in $took, log $log"
        if [[ $rc == 124 || $rc == 137 ]]; then timed_out "$lab"; fi
        # The failed checks, or else the end of the log.
        grep '^FAIL ' "$log" | sed 's/^/    /' || tail -n 5 "$log" | sed 's/^/    /'
    fi
done

ran=${#which[@]} n=${#failed[@]}
if ((stopping)); then
    echo "run.sh: stopped. Logs: $logs/" >&2
    exit 130
elif ((n)); then
    echo "run.sh: $n of $ran labs failed: ${failed[*]}. Logs: $logs/" >&2
    exit 1
fi
say "All $ran labs passed in $(mmss "$SECONDS")"
