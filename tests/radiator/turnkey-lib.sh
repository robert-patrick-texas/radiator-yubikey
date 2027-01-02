# shellcheck shell=bash
#
# turnkey-lib.sh - The lab of the turn-key tests (turnkey.sh to turnkey5.sh,
# upgrade.sh), sourced by them after they set root (the repository), image
# (the test image that run.sh builds), rads (the Radiator packages), and
# LAB and NET.
# Each lab has its own names and subnets, so that the labs can run at the
# same time. LAB names the containers, the networks, the volume and the
# lock: yk-LAB-*. NET sets the subnets: the servers' are 172.16.NET.0/24
# and fd53:NET::/64, the device's the next ones (NET+1). turnkey.sh's lab
# (LAB=tk, NET=99):
#
#   yk-tk-east1  172.16.99.11  the usual primary         router: rtr1
#   yk-tk-east2  .12                                     router: rtr1
#   yk-tk-west   .13           the last resort           routers: rtr1 and rtr2
#   yk-tk-rtr1   .2            FRR, preferring West, then East1, then East2;
#                              also on yk-tk-nas (172.16.100.0/24) as .2
#   yk-tk-rtr2   .3            FRR, West's second router
#   yk-tk-nas    172.16.100.10 a device in device group core, and the
#                              admins' machine (the admin subnet)
#
# turnkey2.sh's: LAB=tk2, NET=103 (yk-tk2-*, 172.16.103.0/24, 172.16.104.0/24).
# turnkey3.sh's: LAB=tk3, NET=109 (yk-tk3-*, 172.16.109.0/24, 172.16.110.0/24).
# turnkey4.sh's: LAB=tk4, NET=111 (yk-tk4-*, 172.16.111.0/24, 172.16.112.0/24).
# turnkey5.sh's: LAB=tk5, NET=115 (yk-tk5-*, 172.16.115.0/24, 172.16.116.0/24).
# upgrade.sh's: LAB=up, NET=101 (yk-up-*, 172.16.101.0/24, 172.16.102.0/24).
#
# lab_start takes the lab's lock (one lab of each kind at a time), removes a
# lab left from before (and this one at the end, unless KEEP=1), and makes
# work, a temporary folder (removed at the end); lab_prepare makes the
# servers' image (with base_build, which run.sh also runs before the labs),
# the networks and the admins' volume (/lab, with the packages in
# /lab/pkgs); lab_machines starts the servers, the routers and the device;
# lab_three sets up the three servers, as turnkey2.sh to turnkey5.sh start.
# The rest are helpers: check, at_once, on NAME COMMAND, members, routes,
# radius, tac, admin, gen, secret, ...

# shellcheck disable=SC2016  # the containers' shells expand the commands given to "on"
# shellcheck disable=SC2034,SC2154  # the variables are the callers' (root, image, rads), or theirs to use

pass=0 fail=0
SITES=(east1 east2 west)
# shellcheck source=versions.env
. "$root/versions.env"
# The servers' image. BASE, the shared tag, is the next build's cache.
# run.sh builds it once, before the labs start; each lab builds it again,
# from Docker's cache, so that a lab also runs alone. A build that makes a
# new image moves BASE, and Docker then deletes the old image if no other
# tag names it. So each run also tags its build BASE_RUN, starts the servers
# from it, and removes it with the containers.
BASE=yk-turnkey-base:$UBUNTU
BASE_RUN=$BASE-$LAB-$$

# L: the prefix of the lab's names; N4, N6: the servers' subnets; D4, D6:
# the device's.
L=yk-$LAB N4=172.16.$NET N6=fd53:$NET D4=172.16.$((NET + 1)) D6=fd53:$((NET + 1))
declare -A IP=([east1]=$N4.11 [east2]=$N4.12 [west]=$N4.13 [rtr1]=$N4.2 [rtr2]=$N4.3 [east1b]=$N4.15)
declare -A IP6=([east1]=$N6::11 [east2]=$N6::12 [west]=$N6::13 [rtr1]=$N6::2 [rtr2]=$N6::3 [east1b]=$N6::15)
NAS4=$D4.10 NAS6=$D6::10 NAS_NET4=$D4.0/24 NAS_NET6=$D6::/64
ANY4=192.0.2.153 ANY6=2001:db8:153::153
K1=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
DOMAIN=tk.test

remove_lab() {
    docker rm -f "$L-east1" "$L-east1b" "$L-east2" "$L-west" "$L-rtr1" "$L-rtr2" "$L-nas" >/dev/null 2>&1
    docker network rm "$L" "$L-nas" >/dev/null 2>&1
    docker volume rm "$L-lab" >/dev/null 2>&1
    # This lab's own tags of BASE: this run's, and any that a killed run or
    # KEEP=1 left. The lock keeps every other run of this lab out.
    docker images --format '{{.Repository}}:{{.Tag}}' --filter "reference=$BASE-$LAB-*" \
        | xargs -r docker image rm >/dev/null 2>&1
}

# kill_below PID: stop every process that PID started, and theirs, the
# deepest first. The EXIT trap runs it on the lab's shell before it removes
# the lab. Without it, a step still running would go on, and keep the lock:
# Ctrl-C does not reach a command started with & (at_once, lab_prepare,
# setup.sh on three servers), and run.sh's TERM reaches only the lab's shell.
kill_below() {
    local p
    for p in $(pgrep -P "$1"); do kill_below "$p"; kill "$p" 2>/dev/null; done
}

# lab_start: one lab of this kind at a time; no lab left from before;
# removed at the end, unless KEEP=1 (the containers and BASE_RUN stay).
# Sets work, a temporary folder, removed at the end (also with KEEP=1).
lab_start() {
    # A second run of the same lab would remove the first run's containers.
    # The kernel frees the lock when the script, and every command it
    # started, has ended. The lock file stays; it does no harm.
    exec 9>>"/tmp/yk-lab-$LAB.lock"
    flock -n 9 || { echo "${0##*/}: this lab is running on this host (lock /tmp/yk-lab-$LAB.lock). Try again when it ends." >&2; exit 2; }
    remove_lab
    work=$(mktemp -d) || exit 1
    # The trap first ignores INT and TERM. After Ctrl-C, run.sh's timeout
    # passes the signal on to the lab, and this second one would stop the
    # trap before it removes the lab.
    if [[ ${KEEP-} == 1 ]]; then
        trap 'trap "" INT TERM; kill_below $$; wait; rm -rf -- "${work:?}"; echo "KEEP=1: the containers are still running; the image $BASE_RUN stays"' EXIT
    else
        trap 'trap "" INT TERM; kill_below $$; wait; remove_lab; rm -rf -- "${work:?}"' EXIT
    fi
}

# check LABEL EXPECTED ACTUAL: count and print one result.
check() {
    if [[ $3 == "$2" ]]; then
        pass=$((pass + 1)); printf 'PASS  %s: %s\n' "$1" "$3"
    else
        fail=$((fail + 1)); printf 'FAIL  %s: expected %s, got %s\n' "$1" "$2" "$3"
    fi
}

# check_match LABEL REGEX ACTUAL (of more than a line, only the match shown)
check_match() {
    if [[ $3 =~ $2 ]]; then
        local shown=$3
        [[ $3 == *$'\n'* ]] && shown=${BASH_REMATCH[0]}
        pass=$((pass + 1)); printf 'PASS  %s: %s\n' "$1" "$shown"
    else
        fail=$((fail + 1)); printf 'FAIL  %s: expected /%s/, got %s\n' "$1" "$2" "$3"
    fi
}

# at_once FUNCTION NAME...: FUNCTION NAME for each NAME, all at the same
# time, for steps on different servers that the test does not order. Then
# their output, in the order of the names, and their checks counted. Each
# runs in a subshell, so the variables it sets stay there. One that fails
# (an exit, or a status other than 0) ends the lab, after the output of all.
# shellcheck disable=SC2030,SC2031  # each subshell counts its own checks
at_once() {
    local f=$1 n p q pids=() bad=0
    shift
    for n; do
        : >"$work/at_once.$n.count"
        (pass=0 fail=0; "$f" "$n" && echo "$pass $fail" >"$work/at_once.$n.count") >"$work/at_once.$n" 2>&1 &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
    for n; do
        cat "$work/at_once.$n"
        if read -r p q <"$work/at_once.$n.count"; then pass=$((pass + p)) fail=$((fail + q)); else bad=1; fi
    done
    ((bad == 0)) || exit 1
}

# on NAME COMMAND: run COMMAND with bash in container yk-LAB-NAME.
on() { docker exec "$L-$1" bash -c "$2"; }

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

# until_eq SECONDS EXPECTED COMMAND: run COMMAND (in this shell) every second
# until it prints EXPECTED; print what it printed last.
until_eq() {
    local secs=$1 want=$2 got=''
    shift 2
    for _ in $(seq "$secs"); do
        got=$("$@" 2>/dev/null)
        [[ $got == "$want" ]] && break
        sleep 1
    done
    printf '%s\n' "$got"
}

# until_match SECONDS REGEX COMMAND: the same, until it matches REGEX.
until_match() {
    local secs=$1 re=$2 got=''
    shift 2
    for _ in $(seq "$secs"); do
        got=$("$@" 2>/dev/null)
        [[ $got =~ $re ]] && break
        sleep 1
    done
    printf '%s\n' "$got"
}

# status NAME: setup.sh --status on NAME, as "EXIT-STATUS FIRST-LINE" (all
# of it in NAME's /tmp/status.out).
status() { on "$1" '/root/turnkey/setup.sh --status >/tmp/status.out 2>&1; echo "$? $(head -1 /tmp/status.out)"'; }

# check_status LABEL NAME REGEX: wait up to 90 s for NAME's --status to
# match REGEX (rsyslog writes its first counters a minute after it starts); show all of it when it doesn't.
check_status() {
    local got
    got=$(until_match 90 "$3" status "$2")
    check_match "$1" "$3" "$got"
    [[ $got =~ $3 ]] || on "$2" 'cat /tmp/status.out'
}
# status_ok NAME: check_status "NAME: --status OK"; for all three at once:
# at_once status_ok "${SITES[@]}".
status_ok() { check_status "$1: --status OK" "$1" "^0 $1: OK\$"; }

# lab ' COMMAND': COMMAND on the admins' machine, which has /lab (the
# packages, site.toml, secrets.toml and out/), the repository and Radiator's
# packages.
lab() { docker run --rm -v "$root:/repo:ro" -v "$rads:/radiator:ro" -v "$L-lab:/lab" "$image" bash -c "$1"; }

# base_build CTX TAG...: the servers' image (turnkey-base.Dockerfile), tagged
# TAG..., from CTX, a folder with Radiator's two packages. Its apt cache
# holds the packages of setup.sh's packages step (want) and of install.sh
# (PACKAGES), read from their lists here. A package left out is only
# downloaded on each server, as before. In a new week (WEEK, as in run.sh),
# Docker downloads the newest packages again.
base_build() {
    local ctx=$1 pkgs t tags=()
    shift
    for t; do tags+=(-t "$t"); done
    # || true: a list not found must reach the check below, even under set -e.
    pkgs=$({ grep -zoP '\bwant\+?=\(\K[^)]*' "$root/yubikey-turnkey-setup.sh" || true
             grep -zoP '\bPACKAGES=\(\K[^)]*' "$root/install.sh" || true; } | tr -s '\0\n" ' ' ')
    pkgs=${pkgs//\$POSTGRESQL/$POSTGRESQL}
    if [[ " $pkgs " != *" postgresql-$POSTGRESQL "*" libauth-yubikey-decrypter-perl "* || $pkgs == *'$'* ]]; then
        echo "base_build: cannot read the packages from setup.sh (want) and install.sh (PACKAGES): $pkgs" >&2
        return 1
    fi
    docker build -q -f "$root/tests/radiator/turnkey-base.Dockerfile" --build-arg UBUNTU="$UBUNTU" \
        --build-arg PACKAGES="$pkgs" --build-arg WEEK="${WEEK:-$(date +%G-W%V)}" "${tags[@]}" "$ctx" >/dev/null
}

# lab_prepare: the servers' image, the networks, and the admins' volume with
# the packages (in /lab/pkgs) and the backups' key pair.
lab_prepare() {
    local build deb key rc=0
    echo "Building $BASE_RUN (a fresh Ubuntu $UBUNTU server, with setup.sh's packages in apt's cache) ..."
    docker network create --ipv6 --subnet "$N4.0/24" --subnet "$N6::/64" "$L" >/dev/null || exit 1
    docker network create --ipv6 --subnet "$NAS_NET4" --subnet "$NAS_NET6" "$L-nas" >/dev/null || exit 1
    docker volume create "$L-lab" >/dev/null || exit 1
    mkdir "$work/base" && cp -- "$rads"/radiator_*_all.deb "$rads"/radiator-radius-utilxs_*.deb "$work/base/" || exit 1
    # The image, the package and the key pair, at the same time.
    base_build "$work/base" "$BASE" "$BASE_RUN" &
    build=$!
    # Only Radiator Software's packages from DIR: a radiator-yubikey package
    # there would replace the one built here.
    lab 'mkdir -p /lab/pkgs && /repo/packaging/build-deb.sh /lab/pkgs >/dev/null \
         && cp /radiator/radiator_*_all.deb /radiator/radiator-radius-utilxs_*.deb /lab/pkgs/' &
    deb=$!
    # The backups' key pair, as the guide makes it (with the passphrase given
    # here instead of asked).
    lab 'cd /lab && openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 \
         | openssl pkcs8 -topk8 -v2 aes-256-cbc -iter 600000 -passout pass:lab-only -out backup.key \
         && openssl req -new -x509 -key backup.key -passin pass:lab-only -days 7300 -subj "/CN=yubikey-backups" -out backup.crt' &
    key=$!
    wait "$build" || rc=1
    wait "$deb" || rc=1
    wait "$key" || rc=1
    ((rc == 0)) || exit 1
}

site_toml() {
    cat <<EOF
# The lab of tests/radiator/turnkey.sh.
[site]
name = "Turnkey lab"

[[server]]
name = "east1"
fqdn = "east1.$DOMAIN"
ipv4 = "${IP[east1]}"
ipv6 = "${IP6[east1]}"
[[server.router]]
name = "rtr1"
ipv4 = "${IP[rtr1]}"
ipv6 = "${IP6[rtr1]}"
asn = 64500

[[server]]
name = "east2"
fqdn = "east2.$DOMAIN"
ipv4 = "${IP[east2]}"
ipv6 = "${IP6[east2]}"
[[server.router]]
name = "rtr1"
ipv4 = "${IP[rtr1]}"
ipv6 = "${IP6[rtr1]}"
asn = 64500

[[server]]
name = "west"
fqdn = "west.$DOMAIN"
ipv4 = "${IP[west]}"
ipv6 = "${IP6[west]}"
last_resort = true
[[server.router]]
name = "rtr1"
ipv4 = "${IP[rtr1]}"
ipv6 = "${IP6[rtr1]}"
asn = 64500
[[server.router]]
name = "rtr2"
ipv4 = "${IP[rtr2]}"
ipv6 = "${IP6[rtr2]}"
asn = 64500

[anycast]
ipv4 = "$ANY4"
ipv6 = "$ANY6"
asn = 65053

[admin]
logins = ["opsadmin"]
subnets = ["$NAS_NET4", "$NAS_NET6"]

[[device]]
address = "$NAS4"
group = "core"
name = "nas"

[[device]]
address = "$NAS6"
group = "core"
name = "nas (IPv6)"

[[device]]
address = "$D4.64/26"
group = "access"

[[group]]
name = "netadmins"
access = [ { devices = "core", level = 15, reply = 'Reply-Message="netadmins"' } ]

[[group]]
name = "helpdesk"
access = [ { devices = "access", level = 1, rules = ["permit service=shell cmd=show"] } ]

[backup]
certificate = "backup.crt"
keep = 3
$1
EOF
}

gen() { lab "cd /lab && python3 /repo/yubikey-turnkey $1 2>&1"; }

# secret PATH: a value from secrets.toml, such as device.172.16.100.10.secret.
secret() {
    lab "python3 -c 'import sys, tomllib
d = tomllib.load(open(\"/lab/secrets.toml\", \"rb\"))
for k in sys.argv[1].split(\"|\"): d = d[k]
print(d)' '$1'"
}

# SYS_PTRACE: root reads every process's /proc/PID/exe, as on a server (for
# needrestart). SIGRTMIN+3 makes systemd shut down cleanly, so 'docker restart' is a clean
# reboot. The servers may bind to addresses they don't have (Docker mounts
# /proc/sys read-only, so setup.sh can't set this itself; it checks it).
# Docker writes /etc/hosts anew at each start, without setup.sh's lines: it
# gets the servers' names too, as DNS would, and turnkey.sh's syslog server's. TURNKEY_WAIT=300: every setup.sh
# run in the lab waits at most 5 min for the other servers, not 30, so a lab
# that hangs fails within minutes.
names=(--add-host "east1.$DOMAIN:${IP[east1]}" --add-host "east2.$DOMAIN:${IP[east2]}" --add-host "west.$DOMAIN:${IP[west]}"
       --add-host "syslog.$DOMAIN:$NAS4")
# server NAME: a fresh server (also for one rebuilt).
server() {
    docker run -d --name "$L-$1" --hostname "$1" --network "$L" --ip "${IP[$1]}" --ip6 "${IP6[$1]}" "${names[@]}" \
        --sysctl net.ipv4.ip_nonlocal_bind=1 --sysctl net.ipv6.ip_nonlocal_bind=1 \
        --cap-add SYS_ADMIN --cap-add NET_ADMIN --cap-add SYS_PTRACE --security-opt apparmor=unconfined --cgroupns private \
        --tmpfs /run --tmpfs /run/lock --stop-signal SIGRTMIN+3 -v "$L-lab:/lab:ro" -e TURNKEY_WAIT=300 \
        "$BASE_RUN" sh -c 'mount -o remount,bind,rw /sys/fs/cgroup && exec /lib/systemd/systemd' >/dev/null
}
# The network around the servers: their routes to the device's network
# through rtr1, kept across reboots (the lab's, not setup.sh's job).
lab_route() {
    on "$1" "cat >/etc/systemd/system/lab-route.service <<'EOF'
[Unit]
Description=Lab route to the devices
After=network.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/sbin/ip route replace $NAS_NET4 via ${IP[rtr1]}
ExecStart=/sbin/ip -6 route replace $NAS_NET6 via ${IP6[rtr1]}
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload && systemctl enable --now lab-route 2>/dev/null"
}
# The routers: rtr1 peers with all three servers and prefers West, then
# East1, then East2; rtr2 with West only.
router_conf() {
    local name=$1; shift
    local -A pref=([west]=300 [east1]=200 [east1b]=200 [east2]=100)
    local n a af
    printf 'frr defaults traditional\nhostname %s\nlog syslog informational\n!\n' "$name"
    printf 'ip prefix-list RADIUS-ANYCAST seq 10 permit %s/32\nipv6 prefix-list RADIUS-ANYCAST seq 10 permit %s/128\n!\n' "$ANY4" "$ANY6"
    printf 'ip route %s/32 reject 250\nipv6 route %s/128 reject 250\n!\n' "$ANY4" "$ANY6"
    for n in "$@"; do
        printf 'route-map FROM-%s permit 10\n match ip address prefix-list RADIUS-ANYCAST\n set local-preference %s\nexit\n' "${n^^}" "${pref[$n]}"
        printf 'route-map FROM-%s permit 20\n match ipv6 address prefix-list RADIUS-ANYCAST\n set local-preference %s\nexit\n' "${n^^}" "${pref[$n]}"
    done
    printf 'route-map NOTHING deny 10\nexit\n!\nrouter bgp 64500\n bgp router-id %s\n no bgp default ipv4-unicast\n' "${IP[$name]}"
    for n in "$@"; do
        for a in "${IP[$n]}" "${IP6[$n]}"; do printf ' neighbor %s remote-as 65053\n neighbor %s bfd\n' "$a" "$a"; done
    done
    for af in ipv4 ipv6; do
        printf ' address-family %s unicast\n' "$af"
        for n in "$@"; do
            if [[ $af == ipv4 ]]; then a=${IP[$n]}; else a=${IP6[$n]}; fi
            printf '  neighbor %s activate\n  neighbor %s route-map FROM-%s in\n  neighbor %s route-map NOTHING out\n  neighbor %s maximum-prefix 1\n' \
                "$a" "$a" "${n^^}" "$a" "$a"
        done
        printf ' exit-address-family\n'
    done
    printf 'exit\n'
}
# lab_machines: the three servers (fresh), the routers and the device,
# with their routes; FRR on the routers.
lab_machines() {
    local n
    for n in "${SITES[@]}"; do server "$n" || exit 1; done
    for n in rtr1 rtr2; do
        docker run -d --name "$L-$n" --hostname "$n" --network "$L" --ip "${IP[$n]}" --ip6 "${IP6[$n]}" \
            --sysctl net.ipv4.ip_forward=1 --sysctl net.ipv6.conf.all.forwarding=1 \
            --cap-add SYS_ADMIN --cap-add NET_ADMIN --security-opt apparmor=unconfined --cgroupns private \
            --tmpfs /run --tmpfs /run/lock --stop-signal SIGRTMIN+3 \
            "$image" sh -c 'mount -o remount,bind,rw /sys/fs/cgroup && exec /lib/systemd/systemd' >/dev/null || exit 1
    done
    docker network connect --ip "$D4.2" --ip6 "$D6::2" "$L-nas" "$L-rtr1" || exit 1
    docker run -d --name "$L-nas" --hostname nas --network "$L-nas" --ip "$NAS4" --ip6 "$NAS6" --cap-add NET_ADMIN "${names[@]}" \
        -v "$root:/repo:ro" -v "$L-lab:/lab:ro" "$image" sleep infinity >/dev/null || exit 1
    for n in "${SITES[@]}" rtr1 rtr2; do booted "$n" || exit 1; done
    at_once lab_route "${SITES[@]}"
    on nas "ip route replace $ANY4/32 via $D4.2 && ip -6 route replace $ANY6/128 via $D6::2 \
            && ip route replace $N4.0/24 via $D4.2 && ip -6 route replace $N6::/64 via $D6::2" || exit 1
    router_conf rtr1 east1 east2 west | docker exec -i "$L-rtr1" bash -c 'cat >/etc/frr/frr.conf' || exit 1
    router_conf rtr2 west | docker exec -i "$L-rtr2" bash -c 'cat >/etc/frr/frr.conf' || exit 1
    at_once frr_start rtr1 rtr2
}
# frr_start RTR: FRR on RTR, with bgpd, bfdd and its frr.conf.
frr_start() {
    on "$1" "sed -i 's/^bgpd=no/bgpd=yes/; s/^bfdd=no/bfdd=yes/' /etc/frr/daemons && chown frr:frr /etc/frr/frr.conf \
             && chmod 0640 /etc/frr/frr.conf && systemctl restart frr"
}
# new_server NAME: a fresh server NAME (also for one rebuilt or replaced),
# booted, with its route and its folder in /root/turnkey.
new_server() {
    server "$1" && booted "$1" && lab_route "$1" \
        && on "$1" "cp -a /lab/out/$1 /root/turnkey && chmod 700 /root/turnkey"
}

# lab_three: what turnkey2.sh to turnkey5.sh start with: the folders, the
# servers, and setup.sh on the three at once; then, from the device's
# machine, the admin's YubiKey user alice and service account svc.backup,
# as in turnkey.sh. Sets CORE_SECRET, CORE_KEY and ALICE.
lab_three() {
    local n rc out a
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
}

# routes RTR: the sites whose anycast routes RTR has, IPv4 then IPv6, the one
# it uses first ("west,east1,east2 west,east1,east2"; "-": none).
routes() {
    local names=() n
    for n in "${SITES[@]}"; do names+=("${IP[$n]}=$n" "${IP6[$n]}=$n"); done
    on "$1" "for p in 'ipv4 $ANY4/32' 'ipv6 $ANY6/128'; do
        vtysh -c \"show bgp \${p% *} unicast \${p#* } json\" | python3 -c '
import json, sys
names = dict(a.split(\"=\") for a in sys.argv[1:])
paths = sorted(json.load(sys.stdin).get(\"paths\", []),
               key=lambda p: (not p.get(\"bestpath\", {}).get(\"overall\", False), -p.get(\"locPrf\", 0)))
print(\",\".join(names.get(p.get(\"peer\", {}).get(\"peerId\"), \"?\") for p in paths) or \"-\")' ${names[*]}
    done | paste -sd' '"
}
# sessions NAME: "BGP N, BFD M", the sessions up.
sessions() {
    on "$1" "vtysh -c 'show bgp summary json' | python3 -c '
import json, sys
print(sum(p.get(\"state\") == \"Established\" for af in json.load(sys.stdin).values() for p in af.get(\"peers\", {}).values()))' \
        | sed 's/^/BGP /'; vtysh -c 'show bfd peers json' | python3 -c '
import json, sys
print(sum(p.get(\"status\") == \"up\" for p in json.load(sys.stdin)))' | sed 's/^/BFD /'" | paste -sd, | sed 's/,/, /'
}

# members [SERVER]: each member's role, from East1's patronictl (or
# SERVER's).
members() {
    on "${1:-east1}" "patronictl -c /etc/patroni/yubikey.yml list -f json | python3 -c '
import json, sys
s = {(\"Leader\", \"running\"): \"leader\", (\"Quorum Standby\", \"streaming\"): \"quorum\"}
print(\" \".join(\"%s=%s\" % (m[\"Member\"], s.get((m[\"Role\"], m[\"State\"]), m[\"Role\"] + \"/\" + m[\"State\"]))
               for m in sorted(json.load(sys.stdin), key=lambda m: m[\"Member\"])))'"
}
# leader_now: the primary, as West's patronictl lists it.
leader_now() { members west | tr ' ' '\n' | sed -n 's/=leader$//p'; }
# switchover NAME: move the primary to NAME, again until it has it
# (Patroni refuses a standby that isn't one of the synchronous ones yet).
switchover() {
    local _
    for _ in 1 2 3 4 5 6; do
        on "$1" "patronictl -c /etc/patroni/yubikey.yml switchover --candidate $1 --force >/dev/null 2>&1"
        [[ $(until_eq 15 "$1" leader_now) == "$1" ]] && return 0
    done
    return 1
}
# since NAME UNIT: when UNIT last started on NAME (seconds since 1970).
since() { on "$1" "systemctl show -P ActiveEnterTimestamp --timestamp=unix $2 | tr -d @"; }

# admin COMMAND: yubikey-db.sh COMMAND on the admins' machine, with the
# files from out/admin.
admin() { docker exec -i "$L-nas" bash -c ". /lab/out/admin/pg.env && bash /repo/yubikey-db.sh $1"; }
# fetch NAME FILE COPY: the admin copies FILE from server NAME to COPY on
# their machine; put COPY NAME FILE: back to a server.
fetch() { on "$1" "cat $2" | docker exec -i "$L-nas" bash -c "cat >$3"; }
put() { on nas "cat $1" | docker exec -i "$L-$2" bash -c "umask 077 && cat >$3"; }

# otp PUBLIC_ID PRIVATE_ID: the YubiKey's next OTP, in OTP (each with a usage
# counter one higher than the last).
c=0 OTP=''
otp() { c=$((c + 1)); OTP=$(on nas "/repo/tests/make-otp.sh $1 $2 $K1 $c 0"); }

# radius SERVER SECRET USER PASSWORD: ACCEPT or REJECT, and where from.
radius() {
    on nas "out=\$(perl /opt/radiator/radiator/radpwtst -s $1 -secret '$2' -auth_port 1812 -noacct -timeout 3 -retries 0 \
                 -trace 4 -user '$3' -password '$4' 2>&1)
            from=\$(grep -o 'Received from [^ ]*' <<<\"\$out\" | head -1 | cut -d' ' -f3)
            if grep -q '^OK' <<<\"\$out\"; then echo \"ACCEPT from \$from\"; elif grep -q 'No reply' <<<\"\$out\"; then echo 'NO REPLY'; else echo \"REJECT from \$from\"; fi"
}
tac() { on nas "perl /repo/tests/radiator/tacacs.pl $1 '$2' $3 ${*:4}"; }

# probe_start: from the device, a TACACS+ login at the anycast address
# every second (svc.backup, in group backup, which has access to core),
# until probe_stop LABEL SECONDS, which checks that no stretch without a
# login lasted more than SECONDS, and shows the logins that failed.
# (CORE_KEY: the device's TACACS+ key.)
probe_start() {
    on nas 'echo run >/tmp/probe.state && : >/tmp/probe.log' || exit 1
    docker exec -d "$L-nas" bash -c "while [ \"\$(cat /tmp/probe.state)\" = run ]; do
            r=\$(timeout 8 perl /repo/tests/radiator/tacacs.pl $ANY4 '$CORE_KEY' $NAS4 authen svc.backup backup-password-1234 2>&1 | head -1)
            echo \"\$(date +%s) \${r:-NONE}\" >>/tmp/probe.log
            sleep 1
        done" || exit 1
}
probe_stop() {
    local gap
    on nas 'echo stop >/tmp/probe.state'
    sleep 2
    gap=$(on nas "awk '{ if (\$2 == \"PASS\") { if (start) { g = \$1 - start; if (g > max) max = g; start = 0 } }
                        else { bad++; if (!start) start = \$1 } }
                  END { printf \"%d logins, %d failed, the longest gap %d s\\n\", NR, bad, max }' /tmp/probe.log")
    if [[ $gap =~ gap\ ([0-9]+)\ s$ ]] && ((BASH_REMATCH[1] <= $2)); then
        check "$1: at most $2 s without one" "$gap" "$gap"
    else
        check "$1: at most $2 s without one" "at most $2 s" "$gap"
    fi
    on nas "grep -v ' PASS\$' /tmp/probe.log | head -20"
}
