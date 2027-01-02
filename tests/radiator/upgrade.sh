#!/usr/bin/env bash
#
# upgrade.sh - Test the upgrades of a turn-key setup, as the guide's
# "Upgrade a turn-key setup" says to do them, with a TACACS+ login at the
# anycast address every second all along: three servers set up with
# radiator-yubikey OLD (its yubikey-turnkey and package, from the git tag
# vOLD or its release tarball; while OLD below is empty, this folder as
# VERSION), then upgraded to this version (yubikey-turnkey again with the
# new package, setup.sh on the primary first, then on the other two; built
# from this folder, as OLD.1 while VERSION is still OLD), which restarts
# Radiator, reloads Patroni and loads the firewall again only for new
# settings; then a newer Radiator (DIR's again, as VERSION+lab1, with a
# changed sample radiator.conf: this server's stays); then the automatic
# updates from PostgreSQL's apt repository, which setup.sh adds to
# unattended-upgrades, with needrestart as Ubuntu Server has it. Each
# server's timer runs an hour apart from 06:00, East1 (the first server)
# last. Before setup.sh, the lab installs the second-newest builds of
# PostgreSQL and Patroni that the repository holds. unattended-upgrade on
# each server in turn takes the newest, and needrestart restarts Patroni:
# on the standbys, then on the primary, which fails over. Where the
# repository holds one build only, the lab prints SKIP for that update.
# Last, yubikey-update --cluster, on the admins' machine: it gets the next
# release (this folder, as NEXT) from an HTTPS server that stands in for
# GitHub, checks its signature, and upgrades the three over SSH; then
# yubikey-update on that machine itself, with apt.
#
# Usage: [OLD_TARBALL=FILE] tests/radiator/upgrade.sh IMAGE DIR
#   IMAGE  the test image that run.sh builds
#   DIR    the Radiator packages, as for run.sh
#   FILE   radiator-yubikey-OLD.tar.gz from its GitHub release, where the
#          git tag vOLD is missing (as in an unpacked release tarball)
#
# The lab is turnkey.sh's (turnkey-lib.sh), with its own names and subnets,
# so it runs beside the turn-key labs: yk-up-* on 172.16.101.0/24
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
# OLD: the release that the servers start from. Empty: this folder, as
# VERSION, until the release of 2.0.0 (AGENTS.md's release steps set OLD).
OLD=2.4.0
# this_tree: this folder as a tar stream. In a git checkout, the files that
# git tracks or would track, not the ignored ones (dist/, local files,
# databases); tar warns of a tracked file deleted but not yet staged, and
# leaves it out. Elsewhere, as in an unpacked release tarball, every file
# but dist/.
this_tree() {
    if [[ -e $root/.git ]]; then
        git -C "$root" ls-files -z -co --exclude-standard \
            | tar -C "$root" --null -T - --ignore-failed-read -c
    else
        tar -C "$root" --exclude=./dist -c .
    fi
}
# OLD's tree: this folder while OLD is empty; else from its git tag when
# this repository has it, or else from its release tarball (OLD_TARBALL),
# which holds one folder, radiator-yubikey-OLD/. old_tree writes it as a tar
# stream, in that folder (strip=1), or without one (strip=0).
NEW=$(cat "$root/VERSION")
if [[ -z $OLD ]]; then
    OLD=$NEW old_from="this folder" strip=0
    old_tree() { this_tree; }
elif [[ -e $root/.git ]] && git -C "$root" rev-parse -q --verify "v$OLD^{tag}" >/dev/null; then
    old_from="git tag v$OLD" strip=1
    old_tree() { git -C "$root" archive --prefix="radiator-yubikey-$OLD/" "v$OLD"; }
elif [[ -n ${OLD_TARBALL-} ]]; then
    [[ $(tar -xzOf "$OLD_TARBALL" "radiator-yubikey-$OLD/VERSION" 2>/dev/null) == "$OLD" ]] \
        || { echo "upgrade.sh: $OLD_TARBALL is not the release tarball of $OLD" >&2; exit 2; }
    old_from=$OLD_TARBALL strip=1
    old_tree() { gzip -dc -- "$OLD_TARBALL"; }
else
    echo "upgrade.sh: no git tag v$OLD: set OLD_TARBALL to its release tarball, radiator-yubikey-$OLD.tar.gz" >&2
    exit 2
fi
lab_start
lab_prepare
# This version, from this folder, and its package; while its VERSION
# is still the old one's (before a release), as the next one's, OLD.1.
[[ $NEW == "$OLD" ]] && NEW=$OLD.1
# The release after that, for yubikey-update.
NEXT=99.0.0
this_tree | docker run --rm -i -v "$L-lab:/lab" "$image" bash -c "mkdir -p /lab/new && tar -x -C /lab/new && echo $NEW >/lab/new/VERSION" \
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
# reloads NAME UNIT EPOCH: how many times UNIT reloaded on NAME since EPOCH,
# by systemd's "Reloaded" lines.
reloads() {
    on "$1" "journalctl -q -o cat --since @$3 UNIT=$2.service MESSAGE_ID=7b05ebc668384222baa8881179cfda54 | wc -l"
}
# pgdg_state NAME: "pgdg" when NAME has PostgreSQL's apt repository, neither
# metapackage (postgresql, postgresql-client), and postgresql-POSTGRESQL
# marked as installed by hand; else what differs.
pgdg_state() {
    on "$1" 'r=pgdg
        [[ -f /etc/apt/sources.list.d/pgdg.sources ]] || r=no-repository
        for p in postgresql postgresql-client; do
            [[ $(dpkg-query -W -f "\${db:Status-Status}" $p 2>/dev/null) == installed ]] && r+=,$p
        done
        [[ $(apt-mark showmanual '"$PG_PKG"') == '"$PG_PKG"' ]] || r+=,'"$PG_PKG"'-auto
        echo "$r"'
}
# from_repo NAME: "pgdg" when NAME runs PostgreSQL and Patroni from
# PostgreSQL's apt repository, as installed: the server's version names the
# repository's package, and Patroni's REST API gives the installed version.
# Else what it runs.
from_repo() {
    on "$1" 'v=$(runuser -u postgres -- psql -X -At -c "SHOW server_version")
        d=$(dpkg-query -W -f "\${Version}" patroni)
        r=$(patronictl -c /etc/patroni/yubikey.yml version yubikey 2>/dev/null \
            | sed -n "s/^'"$1"': Patroni \([^ ]*\).*/\1/p")
        if [[ $v == *pgdg* && $d == *pgdg* && $d == "$r"-* ]]; then echo pgdg
        else echo "PostgreSQL $v, Patroni $d (running: ${r:-none})"; fi'
}
# The updates: PostgreSQL's server and client packages, and Patroni.
PG_PKG=postgresql-$POSTGRESQL PGC_PKG=postgresql-client-$POSTGRESQL
# pgdg_repo NAME: PostgreSQL's apt repository on NAME, as setup.sh adds it.
pgdg_repo() {
    on "$1" 'export DEBIAN_FRONTEND=noninteractive
        apt-get -q update && apt-get -q -y install postgresql-common ca-certificates \
        && /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y' >/dev/null 2>&1 \
        || { echo "$1: cannot add PostgreSQL's apt repository"; return 1; }
}
# builds PACKAGE: the builds of PACKAGE in PostgreSQL's apt repository, the
# newest first, as East1's index lists them.
builds() {
    on east1 "apt-cache madison $1 | awk '\$5 ~ /apt[.]postgresql[.]org/ && \$NF == \"Packages\" {print \$3}' | uniq"
}
# install_older NAME: the older builds (older) on NAME, before setup.sh,
# which keeps what is installed.
install_older() {
    on "$1" "DEBIAN_FRONTEND=noninteractive apt-get -q -y install ${older[*]}" >/dev/null 2>&1 \
        || { echo "$1: cannot install ${older[*]}"; return 1; }
}
# installed NAME: each package that the updates move (upd), as installed on
# NAME: PACKAGE=VERSION.
installed() {
    on "$1" "for p in ${upd[*]}; do echo \"\$p=\$(dpkg-query -W -f '\${Version}' \$p)\"; done | paste -sd' '"
}
# timer NAME: when NAME's apt-daily-upgrade.timer runs unattended-upgrade,
# as HH:MM=NAME (HH:MM,HH:MM=NAME for more than one time).
timer() {
    on "$1" "systemctl show -P TimersCalendar apt-daily-upgrade.timer | grep -o 'OnCalendar=[^;]*' \
             | sed -E 's/.*([0-9]{2}:[0-9]{2}):[0-9]{2}.*/\1/' | paste -sd, | sed 's/\$/=$1/'"
}
# uu NAME: unattended-upgrade on NAME, as its timer runs it; the end of its
# log when it fails.
uu() {
    on "$1" 'unattended-upgrade; r=$?; ((r == 0)) || tail -n 20 /var/log/unattended-upgrades/unattended-upgrades.log; exit $r'
}
# settings NAME FILE: FILE on NAME without its comment and blank lines, as
# setup.sh compares it before it restarts the anycast check, partition mode
# or FRR.
settings() { on "$1" "grep -Ev '^[[:space:]]*([#!]|\$)' $2"; }
# new_step NAME STEP: 1 when NAME's new folder gives STEP's service new
# settings, as setup.sh counts them: a file of STEP that is new, has a new
# mode or owner, or changed in more than comments; for radiator also the new
# package's dictionary, hook and database clause. Else 0.
new_step() {
    on "$1" 's() { grep -aEv "^[[:space:]]*([#!]|\$)" "$@" 2>/dev/null; }
        d=/lab/out/'"$1"' r=0
        while read -r st kind mode owner policy path; do
            [[ $st == '"$2"' && $kind == file && $policy == replace ]] || continue
            [[ -e /$path && $(stat -c "%a %U:%G" "/$path") == "${mode#0} $owner" ]] \
                && cmp -s <(s "$d/files/$path") <(s "/$path") || r=1
        done < <(grep -v "^#" "$d/files.list")
        if [[ '"$2"' == radiator ]]; then
            for f in dictionary.yubikey yubikey-record.pl; do
                cmp -s <(s /lab/new/$f) <(s /etc/radiator/$f) || r=1
            done
            c() { PGHOST=a,b PGSSLMODE=verify-full "$@" -b pg config | s; }
            cmp -s <(c /opt/radiator-yubikey/yubikey-db.sh) <(c bash /lab/new/yubikey-db.sh) || r=1
        fi
        echo $r'
}

echo "== radiator-yubikey $OLD on three fresh servers (from $old_from)"
# Its tree, its package, and its folders, from turnkey.sh's site.toml.
old_tree | docker run --rm -i -v "$L-lab:/lab" "$image" \
    bash -c "mkdir -p /lab/old && tar -x -C /lab/old --strip-components=$strip" \
    || exit 1
lab 'mkdir -p /lab/pkgs-old && /lab/old/packaging/build-deb.sh /lab/pkgs-old >/dev/null \
     && cp /radiator/radiator_*_all.deb /radiator/radiator-radius-utilxs_*.deb /lab/pkgs-old/' || exit 1
site_toml '' | docker run --rm -i -v "$L-lab:/lab" "$image" bash -c 'cat >/lab/site.toml' || exit 1
out=$(lab 'cd /lab && python3 /lab/old/yubikey-turnkey -p /lab/pkgs-old site.toml 2>&1'); rc=$?
check "yubikey-turnkey $OLD makes the folders" 0 "$rc"
[[ $rc == 0 ]] || { printf '%s\n' "$out"; exit 1; }
CORE_SECRET=$(secret "device|$NAS4|secret") CORE_KEY=$(secret "device|$NAS4|tacacs_key")
lab_machines
# For the updates at the end: the second-newest builds in PostgreSQL's
# repository, installed before setup.sh. A package with one build there
# gets no update, and its check prints SKIP.
at_once pgdg_repo "${SITES[@]}"
declare -A NEWEST=() OLDER=()
upd=() older=()
for p in "$PG_PKG" patroni; do
    mapfile -t b < <(builds "$p")
    if ((${#b[@]} >= 2)); then
        NEWEST[$p]=${b[0]} OLDER[$p]=${b[1]}
        upd+=("$p") older+=("$p=${b[1]}")
    else
        echo "SKIP  the update of $p: PostgreSQL's repository holds no older build (${b[*]:-none})"
    fi
done
[[ -n ${OLDER[$PG_PKG]-} ]] && older+=("$PGC_PKG=${OLDER[$PG_PKG]}")
if ((${#older[@]})); then
    echo "      before setup.sh: ${older[*]}"
    at_once install_older "${SITES[@]}"
fi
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
# The admin's own copy of yubikey-db.sh is OLD's too: this version's may
# change nothing in OLD's database, until init has run.
admin_old() { docker exec -i "$L-nas" bash -c ". /lab/out/admin/pg.env && bash /lab/old/yubikey-db.sh $1"; }
admin_old "import - <<'EOF'
alice,vvccccbbcdef,4a6f8e2d1c3b,$K1,s3cr3t,1
EOF
" >/dev/null 2>&1 || exit 1
printf '%s\n' 'backup-password-1234' | admin_old 'service add svc.backup' >/dev/null 2>&1
for a in 'member add netadmins alice' 'group add backup' 'member add backup svc.backup' 'access set backup core 15'; do
    admin_old "$a" >/dev/null 2>&1 </dev/null
done
ALICE=(vvccccbbcdef 4a6f8e2d1c3b)
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
check "svc.backup logs in over TACACS+" PASS "$(tac "$ANY4" "$CORE_KEY" "$NAS4" authen svc.backup backup-password-1234)"
check "rtr1: all three advertise" "west,east1,east2 west,east1,east2" \
    "$(until_eq 60 "west,east1,east2 west,east1,east2" routes rtr1)"

# A backup that OLD makes, for a restore after the upgrade.
on east1 'systemctl start yubikey-backup.service' || exit 1
fetch east1 /var/backups/yubikey-db.cms.0 /root/old.cms

echo
echo "== Upgraded to $NEW: the primary first, then the other two"
# The main processes of the anycast check, of partition mode and of
# Radiator, before. All run on all three (site.toml has no [partition], so
# it is on). And a chain of the lab's own in the firewall:
# iptables-restore would remove it.
declare -A pid0=()
for n in "${SITES[@]}"; do
    for u in yubikey-anycast yubikey-partition radiator; do pid0[$n.$u]=$(on "$n" "systemctl show -P MainPID $u"); done
    on "$n" 'iptables -N yk-lab && ip6tables -N yk-lab' || exit 1
    # ip monitor sees each address removed from lo, however short.
    docker exec -d "$L-$n" bash -c 'exec ip monitor address dev lo >/run/lo.monitor' || exit 1
done
t0=$(on east1 'date +%s')
probe_start
out=$(gen_new '-p /lab/pkgs-up site.toml'); rc=$?
check "yubikey-turnkey $NEW: the folders again" 0 "$rc"
# How many times each should start in the upgrade. The anycast check and
# partition mode: once, by the package; twice where its file in the new
# folder has new settings, since setup.sh then restarts it again. FRR: not
# at all; where frr.conf has new settings, setup.sh runs frr-reload.py.
declare -A due=()
for n in "${SITES[@]}"; do
    for u in anycast partition; do
        cf=etc/radiator/$u.conf due[$n.yubikey-$u]=2
        [[ $(settings "$n" "/$cf") == "$(settings "$n" "/lab/out/$n/files/$cf")" ]] && due[$n.yubikey-$u]=1
    done
    cf=etc/frr/frr.conf due[$n.frr]=1
    [[ $(settings "$n" "/$cf") == "$(settings "$n" "/lab/out/$n/files/$cf")" ]] && due[$n.frr]=0
    # Radiator, Patroni and the firewall: not at all; once where their
    # files have new settings.
    for st in radiator patroni firewall; do due[$n.$st]=$(new_step "$n" $st); done
done
# Nothing new from OLD. (A release that makes new secrets shows them here,
# and in the guide's sample.)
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
# PostgreSQL's repository stays, with no metapackage (postgresql,
# postgresql-client): it would bring PostgreSQL's next major version.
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
check "the anycast addresses stayed on lo through the restarts, on the three" "east1=0 east2=0 west=0" \
    "$(for n in "${SITES[@]}"; do echo "$n=$(on "$n" 'pgrep -x ip >/dev/null && grep -c "^Deleted" /run/lo.monitor')"; done | paste -sd' ')"
check "frr: not restarted on the three" "east1=0 east2=0 west=0" \
    "$(for n in "${SITES[@]}"; do echo "$n=$(starts "$n" frr "$t0")"; done | paste -sd' ')"
check "frr: frr-reload.py where frr.conf has new settings" \
    "$(for n in "${SITES[@]}"; do echo "$n=${due[$n.frr]}"; done | paste -sd' ')" \
    "$(for n in "${SITES[@]}"; do
           echo "$n=$(on "$n" "[ \$(stat -c %Y /var/log/frr/frr-reload.log 2>/dev/null || echo 0) -ge $t0 ] && echo 1 || echo 0")"
       done | paste -sd' ')"
# A restart of Radiator closes the TACACS+ connections that are open; a
# reload of the firewall removes the rules added since.
check "Radiator: the same process on the three, a new one for new settings" \
    "$(for n in "${SITES[@]}"; do w=same; [[ ${due[$n.radiator]} == 1 ]] && w=new; echo "$n=$w"; done | paste -sd' ')" \
    "$(for n in "${SITES[@]}"; do
           w=new; [[ $(on "$n" 'systemctl show -P MainPID radiator') == "${pid0[$n.radiator]}" ]] && w=same; echo "$n=$w"
       done | paste -sd' ')"
check "Patroni: not reloaded on the three, once for new settings" \
    "$(for n in "${SITES[@]}"; do echo "$n=${due[$n.patroni]}"; done | paste -sd' ')" \
    "$(for n in "${SITES[@]}"; do echo "$n=$(reloads "$n" patroni@yubikey "$t0")"; done | paste -sd' ')"
check "the firewall: kept on the three, loaded again for new settings" \
    "$(for n in "${SITES[@]}"; do w=kept; [[ ${due[$n.firewall]} == 1 ]] && w=loaded; echo "$n=$w"; done | paste -sd' ')" \
    "$(for n in "${SITES[@]}"; do
           echo "$n=$(on "$n" 'if iptables -X yk-lab 2>/dev/null && ip6tables -X yk-lab 2>/dev/null; then echo kept; else echo loaded; fi')"
       done | paste -sd' ')"
check "opsadmin's password: as set before, still noted" t \
    "$(on east1 "runuser -u postgres -- psql -X -At -c \"SELECT shobj_description(oid, 'pg_authid') LIKE 'yubikey-turnkey: password %' FROM pg_roles WHERE rolname = 'opsadmin'\"")"
check "the admin logs in as before" 1 "$(admin 'list alice' 2>/dev/null </dev/null | grep -c vvccccbbcdef)"
for n in "${SITES[@]}"; do check_status "$n: --status OK" "$n" "^0 $n: OK\$"; done
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
probe_stop "logins all along" 15

echo
echo "== The records"
# West takes the device's logins.
check "west: the records go on in the same file, from before the upgrade and after it" "yes yes" \
    "$(on west 'python3 - '"$t0"' <<"EOF"
import datetime, json, sys
times = [datetime.datetime.fromisoformat(r["time"]).timestamp()
         for r in map(json.loads, open("/var/log/radiator/records/logins.log"))
         if (r["event"], r["user"]) == ("accepted", "alice")]
t0 = int(sys.argv[1])
print(*("yes" if any(x) else "no" for x in ([t < t0 for t in times], [t > t0 for t in times])))
EOF')"
check "nothing is sent: rsyslog has no file of ours on the three" "0 0 0" \
    "$(for n in "${SITES[@]}"; do on "$n" 'ls -d /etc/rsyslog.d/*radiator-yubikey* 2>/dev/null | wc -l'; done | paste -sd' ')"

echo
echo "== The change log, roles and platforms, and a backup that $OLD made"
# (Nothing here stops the probe's checks: its logins use group backup.)
ydb() { on east1 "cd / && runuser -u postgres -- /opt/radiator-yubikey/yubikey-db.sh -b pg $1"; }
check_match "a platform of the site's own, in the database that $OLD made" '^Added platform acme' \
    "$(ydb "platform add acme -t 'permit service=acme {level=<level>}'")"
sleep 2.1
check "partition mode's clause on the three: the new group check, by itself" "1 1 1" \
    "$(for n in "${SITES[@]}"; do until_eq 60 1 on "$n" 'grep -c role_replies /etc/radiator/conf.d/yubikey-partition.conf'; done | paste -sd' ')"
check "netadmins' access is as it was" 1 "$(ydb 'access list netadmins' | grep -c ' 15 .*Reply-Message="netadmins"')"
admin 'access set netadmins core admin' >/dev/null 2>&1 </dev/null
admin 'role name admin junos NET-ADMIN' >/dev/null 2>&1 </dev/null
sleep 2.1
check "with the role admin, a Junos login" "PASS_ADD local-user-name=NET-ADMIN" \
    "$(tac "$ANY4" "$CORE_KEY" "$NAS4" author alice service=junos-exec)"
check "and one on the site's own platform" "PASS_ADD level=15" "$(tac "$ANY4" "$CORE_KEY" "$NAS4" author alice service=acme)"
on nas 'bash /repo/yubikey-backup.sh decrypt --key /lab/backup.key --passin pass:lab-only /root/old.cms /root/old.dump >/dev/null' || exit 1
put /root/old.dump east1 /root/old.dump
out=$(on east1 '/opt/radiator-yubikey/yubikey-backup.sh restore --yes /root/old.dump 2>&1'); rc=$?
check "the backup of $OLD, restored into $NEW" 0 "$rc"
[[ $rc == 0 ]] || printf '%s\n' "$out"
check "it undoes netadmins' role" 1 "$(grep -c 'Groups changed since the backup.*netadmins (access)' <<<"$out")"
check_match "the log keeps its lines, and has the restore" 'role +\| admin +\| junos name: NET-ADMIN.*restore +\| database +\| yubikey +\| the backup made' \
    "$(ydb 'log -n 2' | paste -sd' ')"
admin 'label alice vvccccbbcdef spare' >/dev/null 2>&1 </dev/null
check_match "and goes on" 'opsadmin +\| change +\| yubikey +\| alice vvccccbbcdef +\| label: spare' "$(ydb 'log -n 1')"
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
check "TACACS+: her level from the backup" "PASS_ADD priv-lvl=15" "$(tac "$ANY4" "$CORE_KEY" "$NAS4" author alice service=shell,cmd*)"
check "the restore takes the platform out again: $OLD's backup has none" 0 "$(ydb 'platform list' | grep -c acme)"
for n in "${SITES[@]}"; do check_status "$n: --status OK" "$n" "^0 $n: OK\$"; done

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
echo "== Unattended upgrades one server at a time: PostgreSQL's repository"
# Each server's apt-daily-upgrade.timer, with setup.sh's drop-in: an hour
# apart from 06:00, East1 (the first server, the usual primary) last, so
# that two servers never restart Patroni at once.
check_match "apt-daily-upgrade.timer: an hour apart from 06:00, East1 last" \
    '^06:00=(east2|west) 07:00=(east2|west) 08:00=east1$' \
    "$(for n in "${SITES[@]}"; do timer "$n"; done | LC_ALL=C sort | paste -sd' ')"
check "apt-daily-upgrade.timer: a random delay of up to 15 min" "east1=15min east2=15min west=15min" \
    "$(for n in "${SITES[@]}"; do echo "$n=$(on "$n" 'systemctl show -P RandomizedDelayUSec apt-daily-upgrade.timer')"; done | paste -sd' ')"
# unattended-upgrades and needrestart, as Ubuntu Server has them (the
# servers' image lacks them). A file of the lab's own keeps Ubuntu's
# release, for new dependencies, but not its security updates: so
# unattended-upgrade takes only the updates of PostgreSQL's repository,
# which setup.sh's 52radiator-yubikey adds, and not the week's others.
for n in "${SITES[@]}"; do
    on "$n" 'DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get -q -y install unattended-upgrades needrestart >/dev/null 2>&1 &&
        printf "%s\n" "#clear Unattended-Upgrade::Allowed-Origins;" \
            "Unattended-Upgrade::Allowed-Origins { \"\${distro_id}:\${distro_codename}\"; };" >/etc/apt/apt.conf.d/51lab' || exit 1
done
patroni_unit=patroni@yubikey
# libpq5 again, which Patroni uses: needrestart leaves Patroni running.
before=$(since west $patroni_unit)
on west 'DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get -q -y install --reinstall libpq5 >/dev/null 2>&1'
check "west: with NEEDRESTART_MODE=l, as setup.sh runs apt-get: Patroni not restarted" same \
    "$( (($(since west $patroni_unit) == before)) && echo same)"
if ((${#upd[@]} == 0)); then
    echo "SKIP  unattended-upgrade: no older build to update from (see above)"
else
    want_old=$(for p in "${upd[@]}"; do echo "$p=${OLDER[$p]}"; done | paste -sd' ')
    want_new=$(for p in "${upd[@]}"; do echo "$p=${NEWEST[$p]}"; done | paste -sd' ')
    check "the three: the older builds, as installed before setup.sh" \
        "east1=($want_old) east2=($want_old) west=($want_old)" \
        "$(for n in "${SITES[@]}"; do echo "$n=($(installed "$n"))"; done | paste -sd' ')"
    # The standbys first, then East1, the primary, as their timers run them.
    # There, needrestart's restart of Patroni is a failover.
    probe_start
    for n in east2 west; do
        before=$(since "$n" $patroni_unit)
        out=$(uu "$n"); rc=$?
        check "$n, a standby: unattended-upgrade takes the newest builds" "0 $want_new" "$rc $(installed "$n")"
        [[ $rc == 0 ]] || printf '%s\n' "$out"
        check "$n: needrestart restarts Patroni" restarted "$( (($(since "$n" $patroni_unit) > before)) && echo restarted)"
        check "Patroni: $n streams again" "east1=leader east2=quorum west=quorum" \
            "$(until_eq 90 "east1=leader east2=quorum west=quorum" members west)"
    done
    probe_stop "logins all along" 15
    probe_start
    out=$(uu east1); rc=$?
    check "east1, the primary: unattended-upgrade takes the newest builds" "0 $want_new" "$rc $(installed east1)"
    [[ $rc == 0 ]] || printf '%s\n' "$out"
    check_match "east1: needrestart restarts Patroni, and the other two fail over" '^(east2|west)$' \
        "$(until_match 90 '^(east2|west)$' leader_now)"
    m=$(until_match 90 '^east1=quorum east2=(leader|quorum) west=(leader|quorum)$' members west)
    check_match "Patroni: east1 a standby, streaming" '^east1=quorum east2=(leader|quorum) west=(leader|quorum)$' "$m"
    probe_stop "logins: an unplanned failover" 30
    switchover east1
    check "the primary back on East1" "east1=leader east2=quorum west=quorum" \
        "$(until_eq 90 "east1=leader east2=quorum west=quorum" members west)"
fi
check "the three run PostgreSQL and Patroni from PostgreSQL's repository" "east1=pgdg east2=pgdg west=pgdg" \
    "$(for n in "${SITES[@]}"; do echo "$n=$(from_repo "$n")"; done | paste -sd' ')"
on east1 'echo "      $(psql -V), $(patroni --version), libpq5 $(dpkg-query -W -f "\${Version}" libpq5)"'
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
for n in "${SITES[@]}"; do check_status "$n: --status OK" "$n" "^0 $n: OK\$"; done

echo
echo "== The next release, $NEXT, with yubikey-update"
# The lab's own GitHub, on the admins' machine: an HTTPS server with a
# certificate that curl trusts, and release NEXT, signed with the lab's key:
# this folder as NEXT. The admins' yubikey-update, in /root/tools, is this
# folder's, and trusts that key.
lab 'set -e; mkdir -p /lab/hub /lab/next && cd /lab
     ssh-keygen -q -t ed25519 -N "" -f /lab/release-key && ssh-keygen -q -t ed25519 -N "" -f /lab/ssh-key
     cp -a new/. next/ && echo '"$NEXT"' >next/VERSION
     printf "radiator-yubikey-release namespaces=\"radiator-yubikey-release\" %s\n" "$(cut -d" " -f1,2 release-key.pub)" >next/packaging/release-signers
     cp next/packaging/release-signers new/packaging/
     next/packaging/build-deb.sh /lab/hub >/dev/null 2>&1
     mkdir -p /lab/pkgs-key && new/packaging/build-deb.sh /lab/pkgs-key >/dev/null 2>&1
     cd hub && sha256sum radiator-yubikey_*_all.deb install.sh >SHA256SUMS && ssh-keygen -q -Y sign -f /lab/release-key -n radiator-yubikey-release SHA256SUMS
     openssl req -x509 -newkey rsa:2048 -nodes -days 9 -subj /CN=hub.'"$DOMAIN"' -addext subjectAltName=DNS:hub.'"$DOMAIN"' -keyout /lab/hub.key -out /lab/hub.crt 2>/dev/null' || exit 1
on nas 'set -e; echo "127.0.0.1 hub.'"$DOMAIN"'" >>/etc/hosts
        cp -a /lab/new /root/tools; cp -a /lab/hub /root/hub
        mkdir -p /root/site /root/.ssh && cd /lab && cp -a site.toml secrets.toml backup.crt out /root/site/ && cp -a pkgs-new /root/site/packages
        install -m 0600 /lab/ssh-key /root/.ssh/id_ed25519
        cat >/root/hub.py <<"EOF"
import http.server, ssl
class Hub(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_GET(self):
        if self.path == "/releases/latest":
            self.send_response(302)
            self.send_header("Location", "https://hub.'"$DOMAIN"':8443/releases/tag/v'"$NEXT"'")
            self.send_header("Content-Length", "0")
            self.end_headers()
        else:
            self.path = "/" + self.path.removeprefix("/releases/download/v'"$NEXT"'/")
            super().do_GET()
s = http.server.ThreadingHTTPServer(("127.0.0.1", 8443), lambda *a: Hub(*a, directory="/root/hub"))
c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
c.load_cert_chain("/lab/hub.crt", "/lab/hub.key")
s.socket = c.wrap_socket(s.socket, server_side=True)
s.serve_forever()
EOF' || exit 1
docker exec -d "$L-nas" python3 /root/hub.py
# SSH on the servers, as an admin has it: on East1 with a login of their own,
# which has sudo; on the others, as root.
ssh_server() {
    on "$1" 'DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get -q -y install openssh-server >/dev/null 2>&1 || exit 1
        useradd -m -s /bin/bash op && echo "op ALL=(ALL) NOPASSWD: ALL" >/etc/sudoers.d/op
        for h in /root /home/op; do install -d -m 0700 $h/.ssh && cp /lab/ssh-key.pub $h/.ssh/authorized_keys; done
        chown -R op: /home/op/.ssh; systemctl enable --now ssh 2>/dev/null'
}
at_once ssh_server "${SITES[@]}"
for n in "${SITES[@]}"; do on "$n" 'cut -d" " -f1,2 /etc/ssh/ssh_host_ed25519_key.pub' | sed "s/^/$n.$DOMAIN /"; done | docker exec -i "$L-nas" bash -c 'cat >/root/.ssh/known_hosts'
on nas 'cd /root/site && python3 - <<"EOF"
s = open("site.toml").read()
a = "fqdn = \"east1.'"$DOMAIN"'\"\n"
assert s.count(a) == 1
open("site.toml", "w").write(s.replace(a, a + "ssh = \"op@east1.'"$DOMAIN"'\"\n").replace("fqdn = \"west", "ssh = \"root@west.'"$DOMAIN"'\"\nfqdn = \"west"))
EOF' || exit 1
# update ARGS: yubikey-update on the admins' machine; its exit status is the
# last line.
update() { on nas "cd /root/site && UPDATE_URL=https://hub.$DOMAIN:8443 CURL_CA_BUNDLE=/lab/hub.crt ${UPDATE:-/root/tools/yubikey-update} $* 2>&1; echo \"[exit \$?]\""; }
versions() { for n in "${SITES[@]}"; do on "$n" "dpkg-query -W -f '\${Version} ' radiator-yubikey"; done | sed 's/ $//'; }
out=$(update --cluster site.toml --check)
check_match "--check: $NEXT is out, for all three" "$NEXT is out, and its signature is good\. To upgrade: east1 (east2 west|west east2).*\[exit 100\]\$" "$out"
on nas 'echo >>/root/hub/radiator-yubikey_'"$NEXT"'_all.deb'
check_match "a package that was changed after the signing: refused" "does not match its line in SHA256SUMS: nothing installed.*\[exit 1\]\$" \
    "$(update --cluster site.toml --yes)"
check "and the servers are as they were" "$NEW $NEW $NEW" "$(versions)"
on nas 'cp /lab/hub/*.deb /root/hub/'
probe_start
out=$(update --cluster site.toml --yes)
check_match "the three upgraded, with the new version's own command" "The three servers run $NEXT\..*\[exit 0\]\$" "$out"
[[ $out == *'[exit 0]' ]] || printf '%s\n' "$out"
check "the primary first, then the other, the last resort last" "east1 east2 west" \
    "$(sed -n "s/^== \([a-z0-9]*\): $NEXT\$/\1/p" <<<"$out" | paste -sd' ')"
check "a backup before the first" "a backup on east1|east1: $NEXT" "$(sed -n 's/^== \(a backup.*\|east1: .*\)$/\1/p' <<<"$out" | paste -sd'|')"
probe_stop "logins all along" 15
check "radiator-yubikey $NEXT on the three" "$NEXT $NEXT $NEXT" "$(versions)"
check "no secret is new" same "$(on nas 'cmp -s /lab/secrets.toml /root/site/secrets.toml && echo same')"
for n in "${SITES[@]}"; do check_status "$n: --status OK" "$n" "^0 $n: OK\$"; done
check_match "again, with the scripts in tools/: nothing to do" "The three servers run $NEXT, the newest release\..*\[exit 0\]\$" \
    "$(UPDATE=/root/site/tools/yubikey-update update --cluster site.toml --yes)"
otp "${ALICE[@]}"
check "alice logs in" "ACCEPT from $ANY4" "$(radius "$ANY4" "$CORE_SECRET" alice "s3cr3t:$OTP")"
# On the admins' machine itself, with the package installed.
on nas 'DEBIAN_FRONTEND=noninteractive apt-get -q -y install /lab/pkgs-key/radiator-yubikey_*_all.deb >/dev/null 2>&1' || exit 1
check_match "one machine: updated, with apt" "Updated from ${NEW//./\\.} to $NEXT\..*\[exit 0\]\$" "$(UPDATE=/opt/radiator-yubikey/yubikey-update update --yes)"
check "its package" "$NEXT" "$(on nas "dpkg-query -W -f '\${Version}' radiator-yubikey")"
check_match "and again: nothing newer" "there is no newer release.*\[exit 0\]\$" "$(UPDATE=/opt/radiator-yubikey/yubikey-update update --check)"
check "no temporary folder left" "" "$(on nas 'ls -d /tmp/yubikey-update.* 2>/dev/null')"

echo
echo "Upgrade: $pass passed, $fail failed"
[[ $fail == 0 ]]
