#!/usr/bin/env bash
#
# upgrade.sh - Test the upgrades of a turn-key setup, as the guide's
# "Upgrade a turn-key setup" says to do them, with a TACACS+ login at the
# anycast address every second all along: three servers set up with
# radiator-yubikey 1.17.0 (its yubikey-turnkey and package, from the git tag
# v1.17.0 or its release tarball), then upgraded to this version
# (yubikey-turnkey again with the new package, setup.sh on the primary
# first, then on the other two; built from this folder, as 1.17.0.1 while
# VERSION is still 1.17.0); then
# a newer Radiator (DIR's again, as VERSION+lab1, with a changed sample
# radiator.conf: this server's stays); then the updates one server at a
# time, with needrestart as Ubuntu Server has it: PostgreSQL 18 and Patroni
# from PostgreSQL's apt repository, which setup.sh added (needrestart
# restarts Patroni for them: the standbys, a switchover, the old primary),
# and PostgreSQL again on the primary without the switchover, as the
# automatic updates do it: a failover.
#
# Usage: [OLD_TARBALL=FILE] tests/radiator/upgrade.sh IMAGE DIR
#   IMAGE  the test image that run.sh builds
#   DIR    the Radiator packages, as for run.sh
#   FILE   radiator-yubikey-1.17.0.tar.gz from its GitHub release, where the
#          git tag v1.17.0 is missing (as in an unpacked release tarball)
#
# The lab is turnkey.sh's (turnkey-lib.sh), with its own names and subnets,
# so it runs beside turnkey.sh to turnkey4.sh: yk-up-* on 172.16.101.0/24
# and fd53:101::/64, the device on 172.16.102.0/24 and fd53:102::/64. Needs
# Docker, usable without sudo, and network access (apt-get on the servers).
# KEEP=1 leaves the containers running, and the tag of the servers' image.
# Exits 0 when every check passes.

# shellcheck disable=SC2016  # the containers' shells expand the commands given to "on"

set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname -- "$(dirname -- "$here")")
[[ $# -eq 2 && -d $2 ]] || { echo "usage: tests/radiator/upgrade.sh IMAGE DIR" >&2; exit 2; }
image=$1
# shellcheck disable=SC2034  # for turnkey-lib.sh
rads=$(cd -- "$2" && pwd)
# DIR's Radiator version, and as a regular expression.
RAD=$(dpkg-deb -f "$rads"/radiator_*_all.deb Version) || exit 2
RAD_RE=${RAD//./\\.} RAD_RE=${RAD_RE//+/\\+}
# shellcheck disable=SC2034  # for turnkey-lib.sh
LAB=up NET=101
# shellcheck source=tests/radiator/turnkey-lib.sh disable=SC1091
. "$here/turnkey-lib.sh"
OLD=1.17.0
# OLD's tree: from its git tag when this repository has it, or else from its
# release tarball (OLD_TARBALL), which holds one folder, radiator-yubikey-OLD/.
# old_tree writes it as a tar stream, in that folder.
if [[ -e $root/.git ]] && git -C "$root" rev-parse -q --verify "v$OLD^{tag}" >/dev/null; then
    old_from="git tag v$OLD"
    old_tree() { git -C "$root" archive --prefix="radiator-yubikey-$OLD/" "v$OLD"; }
elif [[ -n ${OLD_TARBALL-} ]]; then
    [[ $(tar -xzOf "$OLD_TARBALL" "radiator-yubikey-$OLD/VERSION" 2>/dev/null) == "$OLD" ]] \
        || { echo "upgrade.sh: $OLD_TARBALL is not the release tarball of $OLD" >&2; exit 2; }
    old_from=$OLD_TARBALL
    old_tree() { gzip -dc -- "$OLD_TARBALL"; }
else
    echo "upgrade.sh: no git tag v$OLD: set OLD_TARBALL to its release tarball, radiator-yubikey-$OLD.tar.gz" >&2
    exit 2
fi
lab_start
lab_prepare
# This version, from this folder, and its package; while its VERSION
# is still the old one's (before a release), as the next one's, OLD.1.
NEW=$(cat "$root/VERSION")
[[ $NEW == "$OLD" ]] && NEW=$OLD.1
# In a git checkout, the files that git tracks or would track, not the
# ignored ones (dist/, local files, databases); tar warns of a tracked file
# deleted but not yet staged, and leaves it out. Elsewhere, as in an
# unpacked release tarball, every file but dist/.
if [[ -e $root/.git ]]; then
    git -C "$root" ls-files -z -co --exclude-standard \
        | tar -C "$root" --null -T - --ignore-failed-read -c
else
    tar -C "$root" --exclude=./dist -c .
fi | docker run --rm -i -v "$L-lab:/lab" "$image" bash -c "mkdir -p /lab/new && tar -x -C /lab/new && echo $NEW >/lab/new/VERSION" \
    || exit 1
# Only Radiator Software's packages from DIR, here and for OLD below: a
# radiator-yubikey package there would replace the one built here.
lab 'mkdir -p /lab/pkgs-up && /lab/new/packaging/build-deb.sh /lab/pkgs-up >/dev/null \
     && cp /radiator/radiator_*_all.deb /radiator/radiator-radius-utilxs_*.deb /lab/pkgs-up/' || exit 1
gen_new() { lab "cd /lab && python3 /lab/new/yubikey-turnkey $1 2>&1"; }
# fresh NAME UNIT PID: new when UNIT's main process on NAME is not PID (the
# one from before the upgrade) and holds its script open as it is now. Bash
# keeps its script open, and /proc shows one that dpkg replaced as deleted.
# Else stopped-before, stopped, same, old-script or no-script.
fresh() {
    [[ ${3:-0} == 0 ]] && { echo stopped-before; return; }
    on "$1" 'p=$(systemctl show -P MainPID '"$2"') s=/opt/radiator-yubikey/'"$2"'.sh
        fds=$(ls -l "/proc/$p/fd" 2>/dev/null)
        if [[ $p == 0 ]]; then echo stopped
        elif [[ $p == '"$3"' ]]; then echo same
        elif [[ $fds == *"$s (deleted)"* ]]; then echo old-script
        elif [[ $fds == *"$s"* ]]; then echo new
        else echo no-script; fi'
}
# starts NAME UNIT EPOCH: how many times UNIT started on NAME since EPOCH,
# by systemd's "Started" lines in the journal (their message ID).
starts() {
    on "$1" "journalctl -q -o cat --since @$3 UNIT=$2.service MESSAGE_ID=39f53479d3a045ac8e11786248231fbf | wc -l"
}
# pgdg_state NAME: "pgdg" when NAME has PostgreSQL's apt repository, neither
# metapackage (postgresql, postgresql-client), and postgresql-18 marked as
# installed by hand; else what differs.
pgdg_state() {
    on "$1" 'r=pgdg
        [[ -f /etc/apt/sources.list.d/pgdg.sources ]] || r=no-repository
        for p in postgresql postgresql-client; do
            [[ $(dpkg-query -W -f "\${db:Status-Status}" $p 2>/dev/null) == installed ]] && r+=,$p
        done
        [[ $(apt-mark showmanual postgresql-18) == postgresql-18 ]] || r+=,postgresql-18-auto
        echo "$r"'
}
# from_repo NAME: "pgdg" when NAME runs PostgreSQL and Patroni from
# PostgreSQL's apt repository, as installed: the server's version names the
# repository's package, and Patroni's REST API gives the installed version.
# Else what it runs.
from_repo() {
    on "$1" 'v=$(runuser -u postgres -- psql -X -At -c "SHOW server_version")
        d=$(dpkg-query -W -f "\${Version}" patroni)
        r=$(patronictl -c /etc/patroni/18-main.yml version 18-main 2>/dev/null \
            | sed -n "s/^'"$1"': Patroni \([^ ]*\).*/\1/p")
        if [[ $v == *pgdg* && $d == *pgdg* && $d == "$r"-* ]]; then echo pgdg
        else echo "PostgreSQL $v, Patroni $d (running: ${r:-none})"; fi'
}
# plan NAME: what the guide's planned update, apt-get upgrade
# --with-new-pkgs, would install on NAME, simulated (nothing changes): for
# each package, "pgdg" for PostgreSQL's repository, "no" for nothing, or
# else the version.
plan() {
    on "$1" 'sim=$(apt-get -s -q upgrade --with-new-pkgs 2>/dev/null) r=()
        for p in postgresql-18 postgresql-client-18 patroni libpq5 postgresql-19 postgresql-client-19; do
            v=$(sed -nE "s/^Inst $p (\[[^]]*\] )?\(([^ ]+) .*/\2/p" <<<"$sim")
            case $v in *pgdg*) v=pgdg ;; "") v=no ;; esac
            r+=("$p=$v")
        done
        echo "${r[*]}"'
}
# settings NAME FILE: FILE on NAME without its comment and blank lines, as
# setup.sh compares it before it restarts the anycast check, partition mode
# or FRR.
settings() { on "$1" "grep -Ev '^[[:space:]]*([#!]|\$)' $2"; }

echo "== radiator-yubikey $OLD on three fresh servers (from $old_from)"
# Its tree, its package, and its folders, from turnkey.sh's site.toml.
old_tree | docker run --rm -i -v "$L-lab:/lab" "$image" \
    bash -c "mkdir -p /lab/old && tar -x -C /lab/old --strip-components=1 radiator-yubikey-$OLD" \
    || exit 1
lab 'mkdir -p /lab/pkgs-old && /lab/old/packaging/build-deb.sh /lab/pkgs-old >/dev/null \
     && cp /radiator/radiator_*_all.deb /radiator/radiator-radius-utilxs_*.deb /lab/pkgs-old/' || exit 1
site_toml '' | docker run --rm -i -v "$L-lab:/lab" "$image" bash -c 'cat >/lab/site.toml' || exit 1
out=$(lab 'cd /lab && python3 /lab/old/yubikey-turnkey -p /lab/pkgs-old site.toml 2>&1'); rc=$?
check "yubikey-turnkey $OLD makes the folders" 0 "$rc"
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
    check "$n: setup.sh $OLD" "0 $n is set up." "$rc $(tail -1 "$work/$n.log")"
    [[ $rc == 0 ]] || cat "$work/$n.log"
done
check "radiator-yubikey $OLD on the three" "$OLD $OLD $OLD" \
    "$(for n in "${SITES[@]}"; do on "$n" "dpkg-query -W -f '\${Version}' radiator-yubikey"; echo; done | paste -sd' ')"
check "Patroni: East1 the primary" "east1=leader east2=quorum west=quorum" \
    "$(until_eq 60 "east1=leader east2=quorum west=quorum" members west)"
# The admin's YubiKey user and service account, as in turnkey.sh.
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
echo "== Upgraded to $NEW: the primary first, then the other two"
# The main processes of the anycast check and of partition mode, before.
# Both run on all three (site.toml has no [partition], so it is on).
declare -A pid0=()
for n in "${SITES[@]}"; do
    for u in yubikey-anycast yubikey-partition; do pid0[$n.$u]=$(on "$n" "systemctl show -P MainPID $u"); done
done
t0=$(on east1 'date +%s')
probe_start
out=$(gen_new '-p /lab/pkgs-up site.toml'); rc=$?
check "yubikey-turnkey $NEW: the folders again" 0 "$rc"
# How many times each should start in the upgrade. The anycast check and
# partition mode: once, by the package; twice where its file in the new
# folder has new settings, since setup.sh then restarts it again. FRR: not
# at all; once where frr.conf has new settings.
declare -A due=()
for n in "${SITES[@]}"; do
    for u in anycast partition; do
        cf=etc/radiator/$u.conf due[$n.yubikey-$u]=2
        [[ $(settings "$n" "/$cf") == "$(settings "$n" "/lab/out/$n/files/$cf")" ]] && due[$n.yubikey-$u]=1
    done
    cf=etc/frr/frr.conf due[$n.frr]=1
    [[ $(settings "$n" "/$cf") == "$(settings "$n" "/lab/out/$n/files/$cf")" ]] && due[$n.frr]=0
done
# Nothing new from 1.17.0. (A release that makes new secrets shows them
# here, and in the guide's sample.)
check "it keeps every secret, and makes none" "" "$(grep '^secrets\.toml' <<<"$out")"
for n in east1 east2 west; do
    on "$n" "cp -a /lab/out/$n/. /root/turnkey/" || exit 1
    out=$(on "$n" '/root/turnkey/setup.sh'); rc=$?
    check "$n: setup.sh $NEW" "0 $n is set up." "$rc $(tail -1 <<<"$out")"
    [[ $rc == 0 ]] || printf '%s\n' "$out"
    check_match "$n: radiator-yubikey $NEW, with its install.sh" \
        "  \.\.    installing radiator-yubikey ${NEW//./\\.} with its install\.sh" "$out"
    if [[ $n == east1 ]]; then
        check "east1, the primary: no role's password changed" 0 "$(grep -c "new password" <<<"$out")"
    fi
done
check "radiator-yubikey $NEW on the three" "$NEW $NEW $NEW" \
    "$(for n in "${SITES[@]}"; do on "$n" "dpkg-query -W -f '\${Version}' radiator-yubikey"; echo; done | paste -sd' ')"
# setup.sh keeps PostgreSQL's repository, and removes the metapackages that
# 1.16.1 and older installed, which would bring its next major version.
# PostgreSQL and Patroni run on as they were, until the updates below.
check "PostgreSQL's repository on the three; no postgresql or postgresql-client" \
    "east1=pgdg east2=pgdg west=pgdg" \
    "$(for n in "${SITES[@]}"; do echo "$n=$(pgdg_state "$n")"; done | paste -sd' ')"
# Both run the new scripts: the package restarted them. setup.sh restarts
# them again only for new settings, not for the version in the first line
# of their files.
for u in yubikey-anycast yubikey-partition; do
    check "$u: a new process, with the new script, on the three" "east1=new east2=new west=new" \
        "$(for n in "${SITES[@]}"; do echo "$n=$(fresh "$n" $u "${pid0[$n.$u]}")"; done | paste -sd' ')"
    check "$u: started once on each, twice for new settings" \
        "$(for n in "${SITES[@]}"; do echo "$n=${due[$n.$u]}"; done | paste -sd' ')" \
        "$(for n in "${SITES[@]}"; do echo "$n=$(starts "$n" $u "$t0")"; done | paste -sd' ')"
done
check "frr: not restarted on the three, once for new settings" \
    "$(for n in "${SITES[@]}"; do echo "$n=${due[$n.frr]}"; done | paste -sd' ')" \
    "$(for n in "${SITES[@]}"; do echo "$n=$(starts "$n" frr "$t0")"; done | paste -sd' ')"
check "opsadmin's password: as set before, still noted" t \
    "$(on east1 "runuser -u postgres -- psql -X -At -c \"SELECT shobj_description(oid, 'pg_authid') LIKE 'yubikey-turnkey: password %' FROM pg_roles WHERE rolname = 'opsadmin'\"")"
check "the admin logs in as before" 1 "$(admin 'list alice' 2>/dev/null </dev/null | grep -c vvccccbbcdef)"
for n in "${SITES[@]}"; do check_status "$n: --status OK" "$n" "^0 $n: OK\$"; done
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
probe_stop "logins all along" 15

echo
echo "== A newer Radiator, one server at a time"
# DIR's Radiator again, as RAD+lab1, with a line more in its sample
# radiator.conf (a conffile, which this server's replaced).
lab "R=$RAD"'; set -e; cd /lab; mkdir -p pkgs-new rad; dpkg-deb -R "pkgs-up/radiator_${R}_all.deb" rad
     sed -i "s/^Version: .*/Version: $R+lab1/" rad/DEBIAN/control
     echo "# $R+lab1" >>rad/etc/radiator/radiator.conf
     (cd rad && find . -type f ! -path "./DEBIAN/*" -printf "%P\0" | xargs -0 md5sum >DEBIAN/md5sums)
     dpkg-deb -b --root-owner-group rad "pkgs-new/radiator_${R}+lab1_all.deb" >/dev/null
     cp pkgs-up/radiator-radius-utilxs_*.deb pkgs-up/radiator-yubikey_*_all.deb pkgs-up/install.sh pkgs-new/' || exit 1
probe_start
out=$(gen_new '-p /lab/pkgs-new site.toml'); rc=$?
check "yubikey-turnkey: the folders with the new Radiator" 0 "$rc"
for n in east1 east2 west; do
    before=$(since "$n" radiator)
    on "$n" "cp -a /lab/out/$n/. /root/turnkey/" || exit 1
    out=$(on "$n" '/root/turnkey/setup.sh'); rc=$?
    check "$n: setup.sh" "0 $n is set up." "$rc $(tail -1 <<<"$out")"
    [[ $rc == 0 ]] || printf '%s\n' "$out"
    check_match "$n: the folder's Radiator replaces the old one" "  \.\.    radiator $RAD_RE: replaced by the folder's $RAD_RE\+lab1" "$out"
    check "$n: Radiator $RAD+lab1, restarted" "$RAD+lab1 restarted" \
        "$(on "$n" "dpkg-query -W -f '\${Version}' radiator") $( (($(since "$n" radiator) > before)) && echo restarted)"
    check "$n: its radiator.conf stays; the package's new one beside it" "same 1" \
        "$(on "$n" 'cmp -s /root/turnkey/files/etc/radiator/radiator.conf /etc/radiator/radiator.conf && echo same; grep -cF "# '"$RAD"'+lab1" /etc/radiator/radiator.conf.dpkg-dist' | paste -sd' ')"
done
out=$(on west '/root/turnkey/setup.sh'); rc=$?
check "west: setup.sh again: Radiator left as it is" "0 west is set up. 0" "$rc $(tail -1 <<<"$out") $(grep -c 'radiator [0-9]' <<<"$out")"
probe_stop "logins all along" 15

echo
echo "== Updates one server at a time: PostgreSQL's repository"
# The guide's command, simulated: packages only from the repository (or none
# where the server has its newest already), and not the next major version,
# which the metapackages would bring.
check_match "west: apt-get upgrade --with-new-pkgs takes only the repository's packages, no PostgreSQL 19" \
    '^postgresql-18=(pgdg|no) postgresql-client-18=(pgdg|no) patroni=(pgdg|no) libpq5=(pgdg|no) postgresql-19=no postgresql-client-19=no$' \
    "$(plan west)"
# needrestart, as Ubuntu Server has it. update NAME [VAR=VALUE [PACKAGE...]]:
# PostgreSQL 18, Patroni, libpq5 and postgresql-common (or PACKAGE...) from
# PostgreSQL's repository, the same again, which replaces their files as an
# update would (over Ubuntu's when the servers started from 1.16.1 or
# older). needrestart then restarts Patroni, which restarts PostgreSQL.
for n in "${SITES[@]}"; do
    on "$n" 'DEBIAN_FRONTEND=noninteractive apt-get -q -y install needrestart >/dev/null 2>&1' || exit 1
done
update() {
    local pkgs=${*:3}
    on "$1" "DEBIAN_FRONTEND=noninteractive ${2-} apt-get -q -y install --reinstall \
             ${pkgs:-postgresql-18 patroni libpq5 postgresql-common} >/dev/null 2>&1"
}
patroni_unit=patroni@18-main
before=$(since west $patroni_unit)
update west NEEDRESTART_MODE=l
check "west: with NEEDRESTART_MODE=l, as setup.sh runs apt-get: Patroni not restarted" same \
    "$( (($(since west $patroni_unit) == before)) && echo same)"
probe_start
for n in west east2; do
    before=$(since "$n" $patroni_unit)
    update "$n"
    check "$n, a standby: needrestart restarts Patroni" restarted "$( (($(since "$n" $patroni_unit) > before)) && echo restarted)"
    check "Patroni: $n streams again" "east1=leader east2=quorum west=quorum" \
        "$(until_eq 90 "east1=leader east2=quorum west=quorum" members west)"
done
switchover east2
check "the primary moved to East2, updated" "east1=quorum east2=leader west=quorum" \
    "$(until_eq 90 "east1=quorum east2=leader west=quorum" members west)"
before=$(since east1 $patroni_unit)
update east1
check "east1, now a standby: needrestart restarts Patroni" restarted "$( (($(since east1 $patroni_unit) > before)) && echo restarted)"
check "Patroni: east1 streams again" "east1=quorum east2=leader west=quorum" \
    "$(until_eq 90 "east1=quorum east2=leader west=quorum" members west)"
switchover east1
check "the primary back on East1" "east1=leader east2=quorum west=quorum" \
    "$(until_eq 90 "east1=leader east2=quorum west=quorum" members west)"
probe_stop "logins all along" 15
check "the three run PostgreSQL 18 and Patroni from PostgreSQL's repository" "east1=pgdg east2=pgdg west=pgdg" \
    "$(for n in "${SITES[@]}"; do echo "$n=$(from_repo "$n")"; done | paste -sd' ')"
on east1 'echo "      $(psql -V), $(patroni --version), libpq5 $(dpkg-query -W -f "\${Version}" libpq5)"'
# An update on the primary, without the switchover, as unattended-upgrades
# makes one (of PostgreSQL, or of a library it uses): here PostgreSQL alone
# again, so Radiator doesn't restart. needrestart restarts Patroni there,
# which stops PostgreSQL, and another server takes over.
probe_start
update east1 '' postgresql-18
check_match "east1, the primary: needrestart restarts Patroni, and the other two fail over" '^(east2|west)$' \
    "$(until_match 90 '^(east2|west)$' leader_now)"
m=$(until_match 90 '^east1=quorum east2=(leader|quorum) west=(leader|quorum)$' members west)
check_match "Patroni: east1 a standby, streaming" '^east1=quorum east2=(leader|quorum) west=(leader|quorum)$' "$m"
probe_stop "logins: an unplanned failover" 30
switchover east1
check "the primary back on East1" "east1=leader east2=quorum west=quorum" \
    "$(until_eq 90 "east1=leader east2=quorum west=quorum" members west)"
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
for n in "${SITES[@]}"; do check_status "$n: --status OK" "$n" "^0 $n: OK\$"; done

echo
echo "Upgrade: $pass passed, $fail failed"
[[ $fail == 0 ]]
