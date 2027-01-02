#!/usr/bin/env bash
#
# yubikey-health.sh - Check that this Radiator server and its cluster work:
#                     a table for people, or a plug-in's output for
#                     monitoring tools (Nagios and Checkmk).
#
# VERSION
#   In the file VERSION, next to this script; -V shows it.
#
# HOW IT WORKS
#   It runs the checks that apply to this server at the same time, each with
#   a time limit, so a run ends within about 8 seconds, even when a command
#   hangs (with TIMEOUT at 3, its default). It changes nothing,
#   and never shows a secret or a password. Each check gives one row: a
#   state (OK, WARNING, CRITICAL or UNKNOWN), a value and a detail. A check
#   of something this server doesn't have (Patroni, FRR, partition mode)
#   gives no row.
#     RADIUS      A login at 127.0.0.1 with a service account's password
#                 (PAP), and its time. Without an account: a Status-Server
#                 request (RFC 5997), which shows that Radiator answers, but
#                 not that it reaches the database.
#     TACACS+     A login with the account's password, then the session's
#                 authorization, as a network device makes them, and the
#                 time of both.
#     Radiator    The service runs, and listens on its ports at 127.0.0.1
#                 and at the anycast addresses.
#     BGP         FRR's sessions that are up, of those not shut down on
#                 purpose; and maintenance mode, where yubikey-anycast.sh
#                 has it ('maintenance status': on is a warning). Every
#                 session shut down on purpose is a warning too.
#     anycast     The anycast addresses advertised, the last check's age,
#                 and the check's key (yubikey-anycast.sh status).
#     Patroni     Each member's role, state and lag, the primary, and
#                 pending restarts, from Patroni's REST API.
#     PostgreSQL  Accepting connections; its role, version and replication;
#                 its connections against max_connections.
#     etcd        The health of each member.
#     partition   Partition mode (yubikey-partition.sh status).
#     backups     The backups (yubikey-backup.sh status).
#     syslog      With SYSLOG: the records on their way to the central
#                 syslog server, from rsyslog's counters: how many wait,
#                 whether they leave, and how many were thrown away. Never
#                 CRITICAL: the logins don't need it.
#     disk        The space used on / and where PostgreSQL keeps its data,
#                 and on /var/log when that is a file system of its own.
#     load        The 5-minute load average, for each processor.
#     memory      The memory in use (from MemAvailable), and the swap.
#     clock       The clock synchronized (NTP).
#     uptime      The time since the server started.
#   The logins use what the anycast check uses, unless the settings name
#   others: the secret and TACACS+ key of Radiator's <Client 127.0.0.1>
#   (/etc/radiator/anycast.conf), and the check's service account,
#   svc.anycast-HOSTNAME, with its password
#   (/var/lib/yubikey-anycast/tacacs).
#   Run as root, it checks everything. Run as another user, the checks that
#   need root say UNKNOWN 'needs root': BGP, anycast, etcd, partition mode,
#   the backups, PostgreSQL's role and connections without Patroni, and the
#   logins, unless the settings file has what they need.
#
# THE SERVICE FOR MONITORING
#   yubikey-health.socket listens on TCP port 4812. For each connection,
#   systemd starts yubikey-health@.service, which runs this script with
#   --serve as the user yubikey-health, not as root. It answers only the
#   addresses in ALLOW (127.0.0.1 and ::1 by default), and gives others no
#   answer. It reads one short line, the format (table, nagios or checkmk;
#   an empty line, or none within 2 s: table), runs the checks, sends the
#   result, and ends. The logins stay on the server: no secret or password
#   crosses the network. For the checks that need root, it makes one sudo
#   call, which yubikey-health.sudoers allows: this script with --root,
#   which runs their commands and prints their results. PostgreSQL's
#   connections, which need a database login, are left out. On another
#   machine, --poll asks the service, prints its answer, and exits with its
#   state, as a Nagios plug-in or a Checkmk datasource program does.
#
# OPTIONS
#   -c FILE     The settings (default /etc/radiator/health.conf, if it
#               exists; see yubikey-health.example.conf). A user who can't
#               read the default file runs without it: the logins then say
#               'needs root'
#   -f FORMAT   The output: table (the default), nagios or checkmk
#   --poll HOST[:PORT]
#               Ask the service on HOST (port 4812 by default; an IPv6
#               address in brackets: [2001:db8::31]:4812) for FORMAT, print
#               its answer (with checkmk, after the header of a local
#               section), and exit with its state. It reads no settings, and
#               needs no root: copy this script to the monitoring host
#   --serve     Answer one poll on standard input and output, as the
#               service (yubikey-health@.service runs it)
#   --root      As root: run the commands that the checks need root for,
#               and print their results, for the service (through sudo). It
#               reads no settings
#
# OUTPUT
#   table    The summary on the first line, then a row for each check.
#   nagios   One line, as a Nagios plug-in's (Icinga and others take them
#            too): YUBIKEY STATE - summary | performance data
#   checkmk  One line for each check, as a Checkmk local check:
#            STATE "radiator-yubikey NAME" METRICS VALUE: DETAIL
#
# FILES
#   /etc/radiator/health.conf        settings: see yubikey-health.example.conf
#   /etc/radiator/anycast.conf       the anycast check's settings (the
#                                    secret, the TACACS+ key, the ports, the
#                                    anycast addresses)
#   /var/lib/yubikey-anycast/tacacs  its service account and password
#   /etc/patroni/yubikey.yml         Patroni's settings (its REST API)
#   /etc/default/etcd                etcd's settings (its members, its TLS
#                                    files)
#   /etc/yubikey-turnkey/server.env  the turn-key setup's servers, and the
#                                    usual primary
#   /etc/sudoers.d/yubikey-health    the service's sudo rule (a copy of
#                                    yubikey-health.sudoers)
#   /var/log/yubikey-syslog.stats    rsyslog's counters, once a minute, and
#                                    yesterday's in yubikey-syslog.stats.1
#
# EXIT STATUS
#   As a Nagios plug-in's, in every format: 0 OK; 1 WARNING (a check
#   warns); 2 CRITICAL (a check failed); 3 UNKNOWN (a check couldn't tell,
#   and none failed or warns; or a problem with the options or settings).
#   --poll exits with the state of the answer, and 3 when there is none.
#
# ENVIRONMENT
#   HEALTH_CONF     The settings file, as -c
#   REMOTE_ADDR     --serve: the client's address (systemd sets it)
#   For tests:
#   SYSROOT         Look for the files (/etc, /proc, /run, /var) under this
#                   folder
#   HEALTH_EUID     Act as this user ID (0: as root) instead of the real one
#   HEALTH_SCRIPTS  The folder with yubikey-anycast.sh, yubikey-partition.sh
#                   and yubikey-backup.sh, instead of this script's own
#   SS              The ss command to use
#   SUDO            The sudo command to use (--serve)

# shellcheck disable=SC2329  # the check_ functions, which the main loop calls by name

set -uo pipefail

PROG=${0##*/}
# The version is in the file VERSION, next to this script (the package has it
# written here instead).
VERSION=$(cat -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/VERSION" 2>/dev/null) || VERSION=unknown
SYSROOT=${SYSROOT:-}
SELF=$(readlink -f -- "${BASH_SOURCE[0]}")
SCRIPTS=${HEALTH_SCRIPTS:-$(dirname -- "$SELF")}
MY_EUID=${HEALTH_EUID:-$EUID}
SS=${SS:-ss}
SUDO=${SUDO:-sudo}
CONF=${HEALTH_CONF:-$SYSROOT/etc/radiator/health.conf}
CONF_GIVEN=${HEALTH_CONF:+1}
ANYCAST_CONF=$SYSROOT/etc/radiator/anycast.conf
TACACS_FILE=$SYSROOT/var/lib/yubikey-anycast/tacacs
SERVER_ENV=$SYSROOT/etc/yubikey-turnkey/server.env
PATRONI_CONF=$SYSROOT/etc/patroni/yubikey.yml
ETCD_DEFAULT=$SYSROOT/etc/default/etcd
FRR_DAEMONS=$SYSROOT/etc/frr/daemons
PARTITION_CONF=$SYSROOT/etc/radiator/partition.conf
BACKUP_CONF=$SYSROOT/etc/radiator/backup.conf
SYSLOG_STATS=$SYSROOT/var/log/yubikey-syslog.stats
PROC=$SYSROOT/proc
FORMAT=table
# check (the default), serve, poll or root; POLL: --poll's HOST[:PORT].
MODE=check POLL='' POLL_PORT=4812
# The checks, in the order of their rows.
NAMES=(RADIUS TACACS+ Radiator BGP anycast Patroni PostgreSQL etcd partition backups syslog disk load memory clock uptime)

# Settings, from the settings file. The logins' settings left empty come
# from the anycast check's files.
SECRET='' TACACS_KEY='' ACCOUNT='' PASSWORD='' LOGIN_ADDRESS=127.0.0.1 PORT='' ACCT_PORT=1813
TACACS_PORT='' ADDRESSES='' TIMEOUT=3
LOGIN_WARN=500 LOGIN_CRIT=2000 DISK_WARN=80 DISK_CRIT=90 LOAD_WARN=2 LOAD_CRIT=4
MEM_WARN=90 MEM_CRIT=95 LAG_WARN=16 LAG_CRIT=1024 CONN_WARN=80 CONN_CRIT=90
PATRONI_URL='' PATRONI_CA='' PATRONI_MEMBERS='' USUAL_PRIMARY='' SYSLOG='' SKIP=''
ALLOW='127.0.0.1 ::1'
# From the anycast check's files. ANYCAST_HIDDEN: 1 when its settings file
# is there, but only root can read it.
A_SECRET='' A_TACACS_KEY='' A_PORT='' A_TACACS_PORT='' A_ADDRESSES='' A_ACCOUNT='' A_PASSWORD=''
ANYCAST_HIDDEN=0
# CONF_HIDDEN: 1 when the default settings file is there, but this user
# can't read it (on the turn-key setup, only root and the service can).
CONF_HIDDEN=0
# The service's results of the commands that need root, by name (see
# as_root and read_root).
declare -A ROOT_OUT=() ROOT_RC=()

die() {
    case $FORMAT in
        nagios)  printf 'YUBIKEY UNKNOWN - %s\n' "$*" ;;
        checkmk) printf '3 "radiator-yubikey" - %s\n' "$*" ;;
        *)       printf '%s: error: %s\n' "$PROG" "$*" >&2 ;;
    esac
    exit 3
}

usage() {
    cat <<EOF
Usage: $PROG [-c FILE] [-f table|nagios|checkmk]
       $PROG --poll HOST[:PORT] [-f table|nagios|checkmk]
       $PROG --serve [-c FILE]
       sudo $PROG --root

Checks this Radiator server and its cluster, and prints a table, or the
output of a Nagios plug-in or a Checkmk local check. Exits 0 OK, 1 WARNING,
2 CRITICAL or 3 UNKNOWN, in every format.

Options:
  -c FILE     The settings (default $CONF, if it exists)
  -f FORMAT   table (the default), nagios or checkmk
  --poll HOST[:PORT]
              Ask the service (yubikey-health.socket) on HOST, port
              $POLL_PORT by default, and print its answer; an IPv6 address
              in brackets: [2001:db8::31]:$POLL_PORT
  --serve     Answer one poll on standard input and output (the service)
  --root      As root: the results of the commands that need root (the
              service runs it through sudo)
  -h          Show this help
  -V          Show the version

Examples:
  sudo $PROG
  sudo $PROG -f nagios
  $PROG --poll east1.example.com -f nagios
EOF
}

# --------------------------------------------------------------------------
# Settings
# --------------------------------------------------------------------------

# read_pairs FILE CALLBACK [lenient]: call CALLBACK NAME VALUE LINE for each
# NAME=value line of FILE. Blank lines and lines starting with # are skipped;
# a value may be in single or double quotes. The file is never run as shell
# code. Another line stops the script, or with lenient, is skipped.
read_pairs() {
    local file=$1 callback=$2 lenient=${3:-} line n=0 name value
    while IFS= read -r line || [[ -n $line ]]; do
        n=$((n + 1))
        [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
        if ! [[ $line =~ ^[[:space:]]*([A-Za-z_]+)[[:space:]]*=(.*)$ ]]; then
            [[ -n $lenient ]] && continue
            die "$file line $n: expected NAME=value"
        fi
        name=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
        value=${value#"${value%%[![:space:]]*}"} value=${value%"${value##*[![:space:]]}"}
        if [[ $value =~ ^\"(.*)\"$ || $value =~ ^\'(.*)\'$ ]]; then value=${BASH_REMATCH[1]}; fi
        "$callback" "$name" "$value" "$n"
    done <"$file"
}

conf_pair() {
    case $1 in
        SECRET|TACACS_KEY|ACCOUNT|PASSWORD|LOGIN_ADDRESS|PORT|ACCT_PORT|TACACS_PORT|ADDRESSES|TIMEOUT|\
        LOGIN_WARN|LOGIN_CRIT|DISK_WARN|DISK_CRIT|LOAD_WARN|LOAD_CRIT|MEM_WARN|MEM_CRIT|LAG_WARN|LAG_CRIT|\
        CONN_WARN|CONN_CRIT|PATRONI_URL|PATRONI_CA|PATRONI_MEMBERS|USUAL_PRIMARY|SYSLOG|SKIP|ALLOW)
            printf -v "$1" '%s' "$2" ;;
        *) die "$CONF line $3: unknown setting '$1'" ;;
    esac
}

# The settings that the logins share with the anycast check (it has others).
anycast_pair() {
    case $1 in
        SECRET|TACACS_KEY|PORT|TACACS_PORT|ADDRESSES) printf -v "A_$1" '%s' "$2" ;;
    esac
}

tacacs_pair() {
    case $1 in
        user)     A_ACCOUNT=$2 ;;
        password) A_PASSWORD=$2 ;;
    esac
}

# number NAME MIN MAX: check the setting NAME, a whole number.
number() {
    local v=${!1}
    if ! [[ $v =~ ^[0-9]{1,7}$ ]] || ((10#$v < $2 || 10#$v > $3)); then
        die "$CONF: $1 must be a number from $2 to $3"
    fi
    printf -v "$1" '%d' "$((10#$v))"
}

# limits WARN CRIT MAX: check a pair of thresholds, whole numbers up to MAX,
# WARN no higher than CRIT.
limits() {
    number "$1" 0 "$3"
    number "$2" 0 "$3"
    ((${!1} <= ${!2})) || die "$CONF: $1 must not be higher than $2"
}

# canonical ADDRESS...: each address the way ss shows it (IPv6 shortened),
# or ?ADDRESS when it is none.
canonical() {
    perl -MSocket=inet_pton,inet_ntop,AF_INET,AF_INET6 -e '
        for (@ARGV) {
            if (defined(my $p = inet_pton(AF_INET, $_)))         { print inet_ntop(AF_INET, $p), "\n" }
            elsif (/:/ && defined($p = inet_pton(AF_INET6, $_))) { print inet_ntop(AF_INET6, $p), "\n" }
            else                                                 { print "?$_\n" }
        }' -- "$@"
}

load_conf() {
    local name a list re
    if [[ -z $CONF_GIVEN && $MODE == check && -f $CONF && ! -r $CONF ]]; then
        CONF_HIDDEN=1
    elif [[ -e $CONF || -n $CONF_GIVEN ]]; then
        [[ -f $CONF && -r $CONF ]] || die "cannot read $CONF"
        read_pairs "$CONF" conf_pair
    fi
    number TIMEOUT 1 30
    [[ -z $PORT ]] || number PORT 1 65535
    [[ -z $TACACS_PORT ]] || number TACACS_PORT 1 65535
    number ACCT_PORT 0 65535
    limits LOGIN_WARN LOGIN_CRIT 60000
    limits DISK_WARN DISK_CRIT 100
    limits MEM_WARN MEM_CRIT 100
    limits LAG_WARN LAG_CRIT 1000000
    limits CONN_WARN CONN_CRIT 100
    for name in LOAD_WARN LOAD_CRIT; do
        [[ ${!name} =~ ^[0-9]{1,3}(\.[0-9]{1,2})?$ ]] || die "$CONF: $name must be a number, such as 2 or 1.5"
    done
    LC_ALL=C awk -v w="$LOAD_WARN" -v c="$LOAD_CRIT" 'BEGIN { exit !(w + 0 <= c + 0) }' \
        || die "$CONF: LOAD_WARN must not be higher than LOAD_CRIT"
    [[ -z $ACCOUNT || -n $PASSWORD ]] || die "$CONF: ACCOUNT needs its PASSWORD"
    [[ -z $PATRONI_URL || $PATRONI_URL =~ ^https?://[^[:space:]/]+$ ]] \
        || die "$CONF: PATRONI_URL must be http:// or https://, a host and a port, such as https://east1.example.com:8008"
    for name in $SKIP; do
        for a in "${NAMES[@]}"; do [[ ${name,,} == "${a,,}" ]] && continue 2; done
        die "$CONF: SKIP: '$name' is not a check (${NAMES[*]})"
    done
    re='^[A-Za-z0-9._ -]*$'
    [[ $PATRONI_MEMBERS =~ $re ]] \
        || die "$CONF: PATRONI_MEMBERS: names (letters, digits, '.', '_' and '-'), separated by spaces"
    [[ $USUAL_PRIMARY =~ ^[A-Za-z0-9._-]*$ ]] || die "$CONF: USUAL_PRIMARY: one name (letters, digits, '.', '_' and '-')"
    re='^(udp|tcp|tls|relp) [A-Za-z0-9._:-]+( [1-9][0-9]{0,4}){3}$'
    read -r -a list <<<"$SYSLOG"
    if [[ -n $SYSLOG ]] && { ! [[ $SYSLOG =~ $re ]] || ((list[2] > 65535 || list[3] > 65535 || list[4] > 65535)); }; then
        die "$CONF: SYSLOG must be udp, tcp, tls or relp, the server, and its ports for logins, TACACS+ and RADIUS, such as relp syslog.example.com 10514 10514 10514"
    fi
    read -r -a list <<<"$ALLOW"
    a=$(bad_subnets "${list[@]}" | paste -sd' ')
    [[ -z $a ]] || die "$CONF: ALLOW: not an address or a subnet: $a"

    # What the settings file leaves empty, from the anycast check's files.
    if [[ -e $ANYCAST_CONF ]]; then
        if [[ -r $ANYCAST_CONF ]]; then read_pairs "$ANYCAST_CONF" anycast_pair lenient; else ANYCAST_HIDDEN=1; fi
    fi
    SECRET=${SECRET:-$A_SECRET} TACACS_KEY=${TACACS_KEY:-$A_TACACS_KEY} ADDRESSES=${ADDRESSES:-$A_ADDRESSES}
    PORT=${PORT:-${A_PORT:-1812}} TACACS_PORT=${TACACS_PORT:-${A_TACACS_PORT:-49}}
    if [[ -z $ACCOUNT && -r $TACACS_FILE ]]; then
        read_pairs "$TACACS_FILE" tacacs_pair lenient
        if [[ -n $A_ACCOUNT && -n $A_PASSWORD ]]; then ACCOUNT=$A_ACCOUNT PASSWORD=$A_PASSWORD; fi
    fi
    # shellcheck disable=SC2086  # ADDRESSES is a list
    a=$(canonical "$LOGIN_ADDRESS" $ADDRESSES | sed -n 's/^?//p' | paste -sd' ')
    [[ -z $a ]] || die "not an IPv4 or IPv6 address, in LOGIN_ADDRESS or ADDRESSES: $a"
}

# bad_subnets ENTRY...: each ENTRY that is neither an IPv4 or IPv6 address
# nor a subnet (ADDRESS/LENGTH).
bad_subnets() {
    perl -MSocket=inet_pton,AF_INET,AF_INET6 -e '
        for (@ARGV) {
            my ($n, $len) = m{^([^/]+)(?:/([0-9]{1,3}))?$} or do { print "$_\n"; next };
            my $p = inet_pton($n =~ /:/ ? AF_INET6 : AF_INET, $n);
            print "$_\n" unless defined $p && (!defined $len || $len <= 8 * length $p);
        }' -- "$@"
}

# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------

# as_root NAME CMD...: run CMD, with a time limit, as root. Every command
# that needs root goes through here, by NAME. As another user, it runs
# nothing: as the service (--serve), it gives NAME's result from the
# service's one sudo call (see read_root), and otherwise returns 77.
as_root() {
    local name=$1
    shift
    if ((MY_EUID == 0)); then
        timeout 8 "$@"
    elif [[ -n ${ROOT_RC[$name]-} ]]; then
        printf '%s' "${ROOT_OUT[$name]}"
        return "${ROOT_RC[$name]}"
    else
        return 77
    fi
}

# want NAME: whether the check NAME is not in SKIP.
want() {
    local s
    for s in $SKIP; do [[ ${s,,} == "${1,,}" ]] && return 1; done
    return 0
}

# row STATE NAME VALUE DETAIL [PERF...]: print a check's row, unless SKIP
# has it. Each PERF is a measurement as Nagios writes them:
# LABEL=VALUE[UNIT];WARN;CRIT;MIN;MAX.
row() {
    want "$2" || return 0
    local value=${3//[$'\t\n']/ } detail=${4//[$'\t\n']/ }
    printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "${value:--}" "${detail:--}" "${*:5}"
}

# level VALUE WARN CRIT: OK, WARNING or CRITICAL, for a number above WARN or
# CRIT.
level() {
    LC_ALL=C awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN { print (v + 0 > c + 0 ? "CRITICAL" : v + 0 > w + 0 ? "WARNING" : "OK") }'
}

# worst STATE...: the worst of the states: CRITICAL, WARNING, UNKNOWN, OK.
worst() {
    local s w=OK
    for s in "$@"; do
        case $s in
            CRITICAL) w=CRITICAL ;;
            WARNING)  [[ $w == CRITICAL ]] || w=WARNING ;;
            UNKNOWN)  [[ $w == OK ]] && w=UNKNOWN ;;
        esac
    done
    printf '%s\n' "$w"
}

# hostport ADDRESS PORT: ADDRESS:PORT, as ss shows it ([ADDRESS]:PORT for
# IPv6).
hostport() { if [[ $1 == *:* ]]; then printf '[%s]:%s\n' "$1" "$2"; else printf '%s:%s\n' "$1" "$2"; fi; }

# listens SOCKETS ADDRESS PORT: whether SOCKETS (ss's local addresses, each
# between spaces) has ADDRESS:PORT, or PORT on every address.
listens() {
    local any=0.0.0.0
    [[ $2 == *:* ]] && any='[::]'
    [[ $1 == *" $(hostport "$2" "$3") "* || $1 == *" $any:$3 "* || $1 == *" *:$3 "* ]]
}

# env_value FILE NAME: the value of the last NAME=value line in FILE, with
# its quotes taken off (as in /etc/default/etcd and server.env).
env_value() {
    local line v=''
    while IFS= read -r line; do
        [[ $line =~ ^[[:space:]]*$2=(.*)$ ]] || continue
        v=${BASH_REMATCH[1]}
        if [[ $v =~ ^\"(.*)\"$ || $v =~ ^\'(.*)\'$ ]]; then v=${BASH_REMATCH[1]}; fi
    done <"$1"
    printf '%s\n' "$v"
}

# --------------------------------------------------------------------------
# The logins: copies of yubikey-anycast.sh's, with a password in place of
# the OTP, and LOGIN_ADDRESS to send to
# --------------------------------------------------------------------------

# The RADIUS login, in Perl: an Access-Request with the user's password
# (PAP), or without a user, a Status-Server request (RFC 5997), to Radiator
# at the address and port given. It prints one line: "ACCEPT in N ms",
# "REJECT in N ms: REASON", "NO REPLY within N s" or "NO REPLY: ERROR". Its
# input, on standard input (never on a command line), is NAME=value lines.
# shellcheck disable=SC2016  # Perl code, not shell
RADIUS_PL='
use strict;
use warnings;
use IO::Socket::IP;
use Digest::MD5 qw(md5);
use Time::HiRes qw(time);

# Bytes in and on the wire, whatever PERL_UNICODE or PERL5OPT say.
binmode STDIN;
my %a;
while (<STDIN>) { chomp; my ($k, $v) = split /=/, $_, 2; $a{$k} = $v }
open my $ur, "<:raw", "/dev/urandom" or die "/dev/urandom: $!\n";
read($ur, my $rnd, 17) == 17 or die "/dev/urandom: short read\n";

# The request (RFC 2865), with a Message-Authenticator (RFC 3579) first.
sub attr { pack("C C", $_[0], 2 + length $_[1]) . $_[1] }
sub hmac_md5 {
    my ($k, $m) = @_;
    $k = md5($k) if length $k > 64;
    $k .= "\0" x (64 - length $k);
    md5(($k ^ ("\x5c" x 64)) . md5(($k ^ ("\x36" x 64)) . $m));
}
my $id = ord substr($rnd, 0, 1);
my $auth = substr($rnd, 1, 16);
my ($code, $attrs) = (12, attr(80, "\0" x 16));   # Status-Server
if (length $a{user}) {
    my $pw = $a{password} . ("\0" x ((16 - length($a{password}) % 16) % 16));
    my ($hidden, $prev) = ("", $auth);
    for (my $i = 0; $i < length $pw; $i += 16) {
        $prev = substr($pw, $i, 16) ^ md5($a{secret} . $prev);
        $hidden .= $prev;
    }
    ($code, $attrs) = (1, $attrs . attr(1, $a{user}) . attr(2, $hidden));   # Access-Request
}
$attrs .= attr(32, "yubikey-health");
my $req = pack("C C n", $code, $id, 20 + length $attrs) . $auth . $attrs;
substr($req, 22, 16) = hmac_md5($a{secret}, $req);

my $s = IO::Socket::IP->new(PeerHost => $a{address}, PeerPort => $a{port}, Proto => "udp")
    or do { print "NO REPLY: $!\n"; exit };
binmode $s;
my $start = time;
send($s, $req, 0) or do { print "NO REPLY: $!\n"; exit };
my $rin = "";
vec($rin, fileno $s, 1) = 1;
while ((my $left = $start + $a{timeout} - time) > 0) {
    select(my $rout = $rin, undef, undef, $left) > 0 or last;
    # Nothing listening on the port: "Connection refused".
    defined recv($s, my $rep, 4096, 0) or do { print "NO REPLY: $!\n"; exit };
    next if length $rep < 20;
    my ($rcode, $rid, $len) = unpack "C C n", $rep;
    next if $rid != $id || $len < 20 || $len > length $rep;
    $rep = substr($rep, 0, $len);
    # Only a reply signed with the same secret counts.
    next if md5(substr($rep, 0, 4) . $auth . substr($rep, 20) . $a{secret}) ne substr($rep, 4, 16);
    my $ms = int((time - $start) * 1000 + 0.5);
    my @msg;
    for (my $i = 20; $i + 2 <= $len; ) {
        my ($t, $l) = unpack "C C", substr($rep, $i, 2);
        last if $l < 2;
        push @msg, substr($rep, $i + 2, $l - 2) if $t == 18;   # Reply-Message
        $i += $l;
    }
    if    ($rcode == 2) { print "ACCEPT in $ms ms\n" }
    elsif ($rcode == 3) { print "REJECT in $ms ms", (@msg ? ": " . join(" ", @msg) : ""), "\n" }
    else                { print "UNEXPECTED REPLY (code $rcode) in $ms ms\n" }
    exit;
}
print "NO REPLY within $a{timeout} s\n";
'

# The TACACS+ login, in Perl, as a network device makes one (RFC 8907): an
# ASCII login (the user name, then the password when Radiator asks for it),
# then, on a new connection, the authorization of the session (service=shell
# cmd*). It prints one line: "PASS in N ms" (both passed), "FAIL in N ms",
# "authorization FAIL in N ms" (each with Radiator's message, if any),
# "ERROR ...", "NO REPLY within N s", "NO REPLY: ERROR", "CLOSED in N ms"
# (Radiator closed the connection) or "BAD REPLY in N ms (wrong
# TACACS_KEY?)". Its input, on standard input, is NAME=value lines.
# shellcheck disable=SC2016  # Perl code, not shell
TACACS_PL='
use strict;
use warnings;
use IO::Socket::IP;
use Digest::MD5 qw(md5);
use Time::HiRes qw(time);

# Bytes in, whatever PERL_UNICODE or PERL5OPT say.
binmode STDIN;
my %a;
while (<STDIN>) { chomp; my ($k, $v) = split /=/, $_, 2; $a{$k} = $v }
open my $ur, "<:raw", "/dev/urandom" or die "/dev/urandom: $!\n";
my $start = time;
my $deadline = $start + $a{timeout};
my ($port, $rem) = ("yubikey-health", "127.0.0.1");

sub done { print @_, "\n"; exit }
sub ms { int((time - $start) * 1000 + 0.5) . " ms" }
sub no_reply { done(!defined $_[0] || time >= $deadline ? "NO REPLY within $a{timeout} s" : "NO REPLY: $_[0]") }
sub bad { done("BAD REPLY in ", ms(), " (wrong TACACS_KEY?)") }

# A packet body is hidden by XOR with MD5 hashes of the session ID, the
# key, the version, the sequence number and the hash before.
sub hide {
    my ($sid, $ver, $seq, $body) = @_;
    my ($out, $pad) = ("", "");
    for (my $i = 0; $i < length $body; $i += 16) {
        $pad = md5(pack("N", $sid) . $a{key} . pack("C C", $ver, $seq) . $pad);
        $out .= substr($body, $i, 16) ^ $pad;
    }
    substr($out, 0, length $body);
}

# A new connection, with a new session ID.
sub session {
    my $left = $deadline - time;
    $left > 0 or no_reply();
    my $s = IO::Socket::IP->new(PeerHost => $a{address}, PeerPort => $a{port}, Proto => "tcp",
                                Timeout => $left) or no_reply($!);
    read($ur, my $r, 4) == 4 or die "/dev/urandom: short read\n";
    { s => $s, sid => unpack("N", $r) };
}

# request SESSION TYPE SEQ BODY: send a packet (version 12.0), and return
# the body of the reply, SEQ + 1.
sub request {
    my ($c, $type, $seq, $body) = @_;
    my $ver = 0xc0;
    defined syswrite($c->{s}, pack("C C C C N N", $ver, $type, $seq, 0, $c->{sid}, length $body)
                              . hide($c->{sid}, $ver, $seq, $body)) or no_reply($!);
    my $buf = "";
    while (1) {
        if (length $buf >= 12) {
            my ($v, $t, $sq, undef, $sid, $len) = unpack "C C C C N N", $buf;
            bad() if $v >> 4 != 0xc || $t != $type || $sq != $seq + 1 || $sid != $c->{sid} || $len > 65535;
            return hide($sid, $v, $sq, substr($buf, 12, $len)) if length $buf >= 12 + $len;
        }
        my $left = $deadline - time;
        my $rin = "";
        vec($rin, fileno $c->{s}, 1) = 1;
        $left > 0 && select(my $rout = $rin, undef, undef, $left) > 0 or no_reply();
        my $n = sysread($c->{s}, $buf, 4096, length $buf);
        defined $n or no_reply($!);
        $n or done("CLOSED in ", ms());
    }
}

# The status and message of an authentication reply.
sub authen_reply {
    my $b = shift;
    length $b >= 6 or bad();
    my ($st, undef, $ml, $dl) = unpack "C C n n", $b;
    6 + $ml + $dl == length $b or bad();
    ($st, substr($b, 6, $ml));
}
sub with_msg { length $_[0] ? ": $_[0]" : "" }

# The login: START (action login, privilege level 1, ASCII, service login),
# then the password in a CONTINUE when Radiator asks for it (GETPASS).
my $c = session();
my ($st, $msg) = authen_reply(request($c, 1, 1, pack("C8", 1, 1, 1, 1, length $a{user}, length $port, length $rem, 0)
                                                . $a{user} . $port . $rem));
($st, $msg) = authen_reply(request($c, 1, 3, pack("n n C", length $a{password}, 0, 0) . $a{password})) if $st == 5;
close $c->{s};
$st == 1 or done($st == 2 ? "FAIL" : $st == 7 ? "ERROR" : "UNEXPECTED REPLY (status $st)", " in ", ms(), with_msg($msg));

# The authorization of the session, by TACACS+ (method 6), on a new
# connection.
$c = session();
my @args = ("service=shell", "cmd*");
my $b = request($c, 2, 1, pack("C8", 6, 1, 1, 1, length $a{user}, length $port, length $rem, scalar @args)
                          . pack("C*", map { length } @args) . $a{user} . $port . $rem . join("", @args));
close $c->{s};
length $b >= 6 or bad();
my ($ast, $n, $ml, $dl) = unpack "C C n n", $b;
my $total = 6 + $n + $ml + $dl;
$total += $_ for unpack "C*", substr($b, 6, $n);
$total == length $b or bad();
$msg = substr($b, 6 + $n, $ml);
# PASS_ADD (1) or PASS_REPL (2): the session may start.
done("PASS in ", ms()) if $ast == 1 || $ast == 2;
done($ast == 0x10 ? "authorization FAIL" : $ast == 0x11 ? "authorization ERROR" : "UNEXPECTED authorization REPLY (status $ast)",
     " in ", ms(), with_msg($msg));
'

# login_row NAME LABEL GOOD RESULT WHAT: the row of a login, from its result
# line. OK when the result starts with GOOD (ACCEPT, PASS), and WARNING or
# CRITICAL when it took longer than LOGIN_WARN or LOGIN_CRIT; CRITICAL when
# it failed. WHAT says how it logged in.
login_row() {
    local name=$1 label=$2 good=$3 out=$4 what=$5 ms='' state=CRITICAL perf=()
    if [[ $out =~ ^(.*)\ in\ ([0-9]+)\ ms(.*)$ ]]; then
        ms=${BASH_REMATCH[2]} out=${BASH_REMATCH[1]}${BASH_REMATCH[3]}
        perf=("$label=${ms}ms;$LOGIN_WARN;$LOGIN_CRIT;0")
    fi
    if [[ $out == "$good"* ]]; then
        state=$(level "$ms" "$LOGIN_WARN" "$LOGIN_CRIT")
        case $state in
            WARNING)  out+=", slower than LOGIN_WARN ($LOGIN_WARN ms)" ;;
            CRITICAL) out+=", slower than LOGIN_CRIT ($LOGIN_CRIT ms)" ;;
        esac
    fi
    row "$state" "$name" "${ms:+$ms ms}" "$what: $out" "${perf[@]}"
}

# radiator_here: whether Radiator is set up on this server.
radiator_here() { [[ -d $SYSROOT/etc/radiator ]]; }

check_radius() {
    want RADIUS && radiator_here || return 0
    local out what
    if [[ -z $SECRET ]]; then
        if ((CONF_HIDDEN)); then
            row UNKNOWN RADIUS - "needs root to read $CONF (or -c FILE)"
        elif ((ANYCAST_HIDDEN)); then
            row UNKNOWN RADIUS - "needs root to read $ANYCAST_CONF (or SECRET in $CONF)"
        else
            row UNKNOWN RADIUS - "no secret to log in with: set SECRET in $CONF"
        fi
        return
    fi
    if [[ -n $ACCOUNT ]]; then
        what="$ACCOUNT at $(hostport "$LOGIN_ADDRESS" "$PORT")"
    else
        what="Status-Server at $(hostport "$LOGIN_ADDRESS" "$PORT") (no service account to log in with)"
    fi
    out=$(printf '%s\n' "secret=$SECRET" "address=$LOGIN_ADDRESS" "port=$PORT" "timeout=$TIMEOUT" \
              "user=$ACCOUNT" "password=$PASSWORD" | perl -e "$RADIUS_PL" 2>&1)
    out=${out:-ERROR: no result}
    login_row RADIUS radius ACCEPT "${out%%$'\n'*}" "$what"
}

check_tacacs() {
    want TACACS+ && radiator_here || return 0
    local out
    if [[ -z $TACACS_KEY ]]; then
        if ((CONF_HIDDEN)); then
            row UNKNOWN TACACS+ - "needs root to read $CONF (or -c FILE)"
        elif ((ANYCAST_HIDDEN)); then
            row UNKNOWN TACACS+ - "needs root to read $ANYCAST_CONF (or TACACS_KEY in $CONF)"
        fi
        return
    fi
    if [[ -z $ACCOUNT ]]; then
        row UNKNOWN TACACS+ - "no service account to log in with: set ACCOUNT and PASSWORD in $CONF"
        return
    fi
    out=$(printf '%s\n' "key=$TACACS_KEY" "address=$LOGIN_ADDRESS" "port=$TACACS_PORT" "timeout=$TIMEOUT" \
              "user=$ACCOUNT" "password=$PASSWORD" | perl -e "$TACACS_PL" 2>&1)
    out=${out:-ERROR: no result}
    login_row TACACS+ tacacs PASS "${out%%$'\n'*}" "$ACCOUNT at $(hostport "$LOGIN_ADDRESS" "$TACACS_PORT")"
}

# --------------------------------------------------------------------------
# Radiator, BGP and the anycast check
# --------------------------------------------------------------------------

# Radiator's service, and its sockets: UDP PORT and ACCT_PORT (unless 0),
# and with TACACS+, TCP TACACS_PORT, at LOGIN_ADDRESS and the anycast
# addresses.
check_radiator() {
    want Radiator && radiator_here || return 0
    local udp tcp a p miss=() addrs=() ports where
    # Only where systemd runs (not in a plain container).
    if [[ -d $SYSROOT/run/systemd/system ]] && ! timeout 5 systemctl -q is-active radiator; then
        row CRITICAL Radiator stopped "the service isn't running (systemctl status radiator)"
        return
    fi
    udp=" $("$SS" -Hlun 2>/dev/null | awk '{ print $4 }' | tr '\n' ' ') "
    tcp=" $("$SS" -Hltn 2>/dev/null | awk '{ print $4 }' | tr '\n' ' ') "
    # shellcheck disable=SC2086  # ADDRESSES is a list
    mapfile -t addrs < <(canonical "$LOGIN_ADDRESS" $ADDRESSES | awk '!seen[$0]++')
    for a in "${addrs[@]}"; do
        for p in "$PORT" "$ACCT_PORT"; do
            ((p)) || continue
            listens "$udp" "$a" "$p" || miss+=("UDP $(hostport "$a" "$p")")
        done
        if [[ -n $TACACS_KEY ]]; then
            listens "$tcp" "$a" "$TACACS_PORT" || miss+=("TCP $(hostport "$a" "$TACACS_PORT")")
        fi
    done
    if ((${#miss[@]})); then
        where=$(printf '%s, ' "${miss[@]}")
        row CRITICAL Radiator "not listening" "not listening on ${where%, } (see Radiator's log)"
        return
    fi
    ports="UDP $PORT"
    ((ACCT_PORT)) && ports+=" and $ACCT_PORT"
    [[ -n $TACACS_KEY ]] && ports+=", TCP $TACACS_PORT"
    where=$(printf '%s, ' "${addrs[@]}")
    where=${where%, }
    if ((ANYCAST_HIDDEN)) && [[ -z $ADDRESSES || -z $TACACS_KEY ]]; then
        where+="; not checked: the anycast addresses or TACACS+ (needs root to read $ANYCAST_CONF, or ADDRESSES and TACACS_KEY in $CONF)"
    fi
    row OK Radiator listening "on $ports, at $where"
}

# The commands of yubikey-anycast.sh and FRR that need root.
anycast_status()     { as_root anycast "$SCRIPTS/yubikey-anycast.sh" status; }
maintenance_status() { as_root maintenance "$SCRIPTS/yubikey-anycast.sh" maintenance status; }
frr_summary()        { as_root bgp vtysh -c 'show bgp summary json'; }

# bgp_here: whether FRR runs bgpd on this server. The service knows from
# its results from root: --root runs vtysh only then. Another user who
# can't read FRR's daemons file (or its folder) can't tell: then the check
# says that it needs root.
bgp_here() {
    if [[ -n ${ROOT_RC[root]-} ]]; then
        [[ -n ${ROOT_RC[bgp]-} ]]
    elif [[ -r $FRR_DAEMONS ]]; then
        grep -q '^bgpd=yes' "$FRR_DAEMONS"
    else
        [[ -e ${FRR_DAEMONS%/*} ]] && ((MY_EUID != 0))
    fi
}

# has_maintenance: whether yubikey-anycast.sh has maintenance mode, where
# the anycast check is set up ('maintenance status' reads its settings).
# (Not 'COMMAND | grep -q': with pipefail, grep's early exit can fail
# COMMAND with SIGPIPE.)
has_maintenance() {
    [[ -e $ANYCAST_CONF ]] || return 1
    grep -qw maintenance <<<"$("$SCRIPTS/yubikey-anycast.sh" -h 2>/dev/null)"
}

# bgp_sessions: FRR's BGP sessions, as UP<tab>IN USE<tab>SHUT DOWN<tab>
# "ADDRESS STATE, ..." (of those in use). A session shut down on purpose
# (FRR's "neighbor ... shutdown" or "bgp shutdown": "Idle (Admin)") is not
# in use. Returns 1 when FRR doesn't answer, 77 without root.
bgp_sessions() {
    local json rc
    json=$(frr_summary 2>/dev/null); rc=$?
    ((rc == 77)) && return 77
    ((rc == 0)) || return 1
    python3 -c '
import json, sys
peers = {}
for af in json.loads(sys.argv[1]).values():
    if isinstance(af, dict):
        peers.update(af.get("peers") or {})
shut = [a for a, p in peers.items() if p.get("peerState") == "Admin" or str(p.get("state", "")).startswith("Idle (Admin)")]
used = {a: str(p.get("state", "?")) for a, p in peers.items() if a not in shut}
up = sum(s == "Established" for s in used.values())
print("%d\t%d\t%d\t%s" % (up, len(used), len(shut), ", ".join("%s %s" % (a, s) for a, s in sorted(used.items()))))
' "$json" 2>/dev/null
}

# BGP and the anycast check, with maintenance mode: while it is on, BGP's
# sessions are shut down on purpose, and the anycast addresses may be
# withdrawn: a warning, not a failure.
# The three commands run at the same time.
check_frr() {
    want BGP || want anycast || return 0
    local maint='' out rc up used shut text state first last ago key days mfd='' bfd='' afd=''
    local -a states=()
    if has_maintenance; then
        exec {mfd}< <(maintenance_status 2>&1; echo "rc=$?")
    fi
    # BGP, where FRR runs bgpd.
    if want BGP && bgp_here; then
        exec {bfd}< <(bgp_sessions; echo "rc=$?")
    fi
    # The anycast check, where it is set up.
    if want anycast && [[ -e $ANYCAST_CONF ]]; then
        exec {afd}< <(anycast_status 2>&1; echo "rc=$?")
    fi

    if [[ -n $mfd ]]; then
        out=$(cat <&"$mfd"); exec {mfd}<&-
        rc=${out##*rc=} out=${out%rc=*}
        if ((rc == 77)); then
            maint='needs root'
        else
            maint=${out%%$'\n'*}
            [[ $maint == on* || $maint == off* ]] || maint="cannot tell (yubikey-anycast.sh maintenance status: ${maint:-exit $rc})"
        fi
    fi

    if [[ -n $bfd ]]; then
        IFS=$'\t' read -r up used shut text <&"$bfd"
        exec {bfd}<&-
        if [[ $up == rc=77 ]]; then
            row UNKNOWN BGP - "needs root (vtysh)"
        elif [[ $up == rc=* ]]; then
            row CRITICAL BGP - "cannot ask FRR (vtysh -c 'show bgp summary')"
        else
            if ((used == 0 && shut)); then
                state=WARNING text="every session shut down on purpose ($shut): no router sends devices here"
            elif ((used == 0)); then
                state=OK text="no session in use"
            elif ((up == used)); then
                state=OK
            elif ((up > 0)); then
                state=WARNING
            else
                state=CRITICAL text="no session up ($text): no router sends devices here"
            fi
            ((shut && used)) && text+="; $shut shut down"
            case $maint in
                '' | off*) ;;
                on*) state=WARNING text="maintenance mode $maint; $text" ;;
                *)   state=$(worst "$state" UNKNOWN) text="maintenance mode: $maint; $text" ;;
            esac
            row "$state" BGP "$up of $used up" "$text" "bgp_up=$up;;;0;$used"
        fi
    fi

    [[ -n $afd ]] || return 0
    out=$(cat <&"$afd"); exec {afd}<&-
    rc=${out##*rc=} out=${out%rc=*} out=${out%$'\n'}
    if ((rc == 77)); then
        row UNKNOWN anycast - "needs root (yubikey-anycast.sh status)"
        return
    fi
    first=${out%%$'\n'*}
    last=$(sed -n 's/^last check: //p' <<<"$out")
    ago=$(sed -nE 's/.*, ([0-9]+) s ago$/\1/p' <<<"$last")
    key=$(sed -n 's/^key: //p' <<<"$out")
    days=$(sed -nE 's/^OTPs left: [0-9]+ \(([0-9]+) days .*/\1/p' <<<"$out")
    text="$first${last:+; last check: $last}"
    states=(OK)
    if ((rc != 0)); then
        if [[ $maint == on* ]]; then states+=(WARNING) text="maintenance mode $maint; $text"; else states+=(CRITICAL); fi
    elif [[ -n $ago ]] && ((ago > 60)); then
        states+=(WARNING) text+=" (more than 60 s ago)"
    fi
    if [[ -n $days ]] && ((days < 7)); then
        states+=(CRITICAL) text+="; the check's key: OTPs for $days days left${key:+ ($key)}"
    elif [[ $key =~ ^next\ renewal\ on\ ([0-9]{4}-[0-9]{2}-[0-9]{2})$ ]]; then
        if [[ ${BASH_REMATCH[1]} < $(date +%F) ]]; then
            states+=(WARNING) text+="; the check's key: the renewal of ${BASH_REMATCH[1]} hasn't worked yet (journalctl -u yubikey-anycast)"
        fi
    elif [[ -n $key ]]; then
        states+=(WARNING) text+="; the check's key: $key"
    fi
    case $first in
        advertised*) out=advertised ;;
        withdrawn*)  out=withdrawn ;;
        *)           out=${first%% since*} ;;
    esac
    row "$(worst "${states[@]}")" anycast "$out" "$text" ${ago:+"anycast_age=${ago}s;60;;0"}
}

# --------------------------------------------------------------------------
# Patroni and PostgreSQL
# --------------------------------------------------------------------------

# pg_sql PORT SQL: run SQL in the database postgres, as postgres, over the
# socket; print the row, its fields separated by |.
pg_sql() {
    (cd / && as_root pg runuser -u postgres -- psql -X -q -At -F'|' \
        -d "port=$1 dbname=postgres connect_timeout=2 options='-c statement_timeout=4s'" -c "$2")
}

# pg_probe PORT: pg_isready's exit status and answer, and when PostgreSQL
# accepts connections, the row of PG_SQL (nothing without root): a line
# each.
pg_probe() {
    local text rc sql=''
    text=$(timeout 5 pg_isready -t 2 -p "$1" 2>&1); rc=$?
    text=${text%%$'\n'*}
    if ((rc == 0)); then
        sql=$(pg_sql "$1" "$PG_SQL" 2>&1)
        (($? == 77)) && sql=''
    fi
    printf '%s\n' "$rc" "${text##* - }" "${sql%%$'\n'*}"
}

# One row about this server's PostgreSQL: whether it is in recovery, its
# version, its client connections and max_connections; on a standby, the
# WAL receiver's status and the bytes received but not replayed yet; on the
# primary, its standbys (NAME STATE BYTES-BEHIND, ...) and its physical
# replication slots that no standby uses.
PG_SQL="SELECT pg_is_in_recovery(), current_setting('server_version'),
       (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend'),
       current_setting('max_connections'),
       CASE WHEN pg_is_in_recovery() THEN coalesce((SELECT status FROM pg_stat_wal_receiver), 'none') END,
       CASE WHEN pg_is_in_recovery() THEN pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn())::bigint END,
       CASE WHEN NOT pg_is_in_recovery() THEN (SELECT string_agg(coalesce(nullif(application_name, ''), host(client_addr), '?')
                || ' ' || state || ' ' || coalesce(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)::bigint, -1),
                ',' ORDER BY application_name COLLATE \"C\") FROM pg_stat_replication) END,
       CASE WHEN NOT pg_is_in_recovery() THEN (SELECT string_agg(slot_name, ' ' ORDER BY slot_name COLLATE \"C\")
                FROM pg_replication_slots WHERE slot_type = 'physical' AND NOT active) END"

# The Patroni and PostgreSQL rows, in Python, from Patroni's REST API
# (/cluster and /patroni, in H_CLUSTER and H_PATRONI), pg_lsclusters
# (H_PG: VERSION PORT DATA-FOLDER), pg_isready (its exit status, and
# H_READY_TEXT) and the query above (H_SQL). Patroni's rules are setup.sh's
# (status_patroni): a primary, each member running or streaming, none more
# than LAG_WARN MB behind, no pending restart; and on the turn-key setup,
# whether the usual primary (FIRST) can take the primary back.
# shellcheck disable=SC2016  # Python code, not shell
PG_PY='
import json, os, sys

me, first, names, lag_warn, lag_crit, conn_warn, conn_crit, ready = sys.argv[1:9]
names = names.split()
lag_warn, lag_crit, conn_warn, conn_crit = int(lag_warn), int(lag_crit), int(conn_warn), int(conn_crit)


def env_json(name):
    try:
        return json.loads(os.environ.get(name) or "null")
    except ValueError:
        return None


def mb(v):
    return round(v / 1048576) if isinstance(v, int) else None


def row(state, name, value, detail, *perf):
    print("\t".join((state, name, value or "-", detail or "-", " ".join(perf))))


def worst(states):
    for s in ("CRITICAL", "WARNING", "UNKNOWN"):
        if s in states:
            return s
    return "OK"


def label(name):
    return "".join(c if c.isalnum() else "_" for c in name)


def role(m):
    return m["role"].replace("_", " ").title()


def behind(m):
    if m["role"] in ("leader", "standby_leader"):
        return None
    lags = [mb(m.get(k)) for k in ("receive_lag", "replay_lag", "lag")]
    lags = [v for v in lags if v is not None]
    return max(lags) if lags else None


def ready_to_lead(m, lead):
    if m is None or m["state"] != "streaming" or (behind(m) or 0) > lag_warn:
        return "%s is not ready" % first
    lag, tags = behind(m), m.get("tags") or {}
    try:
        prio = int(tags.get("failover_priority", 1))
    except (TypeError, ValueError):
        prio = 1
    if m["role"] == "replica":
        why = "a Replica, not a Quorum Standby"
    elif tags.get("nofailover"):
        why = "tagged nofailover"
    elif tags.get("nofailover") is None and prio <= 0:
        why = "tagged failover_priority %d" % prio
    elif lag != 0:
        why = "lag unknown" if lag is None else "lag %d MB" % lag
    elif m.get("timeline") != lead.get("timeline"):
        why = "on timeline %s, the primary on %s" % (m.get("timeline", "unknown"), lead.get("timeline", "unknown"))
    else:
        return "%s is ready (patronictl switchover --candidate %s)" % (first, first)
    return "%s is not ready: %s" % (first, why)


cluster, patroni = env_json("H_CLUSTER"), env_json("H_PATRONI")
ms = {m["name"]: m for m in (cluster or {}).get("members", [])}
if patroni and not me:
    me = (patroni.get("patroni") or {}).get("name", "")
mine = ms.get(me)

# Patroni
if os.environ.get("H_PATRONI_ROW"):
    print(os.environ["H_PATRONI_ROW"])
elif cluster is not None:
    crit, warn, parts, perf = [], [], [], []
    leader = [n for n, m in ms.items() if m["role"] in ("leader", "standby_leader") and m["state"] == "running"]
    if not leader:
        crit.append("no primary")
    elif first and leader[0] != first:
        warn.append("the primary is %s, not %s; %s" % (leader[0], first, ready_to_lead(ms.get(first), ms[leader[0]])))
    if cluster.get("pause"):
        warn.append("Patroni is paused (patronictl resume)")
    for n in names or sorted(ms):
        m = ms.get(n)
        if m is None:
            (crit if n == me else warn).append("%s is missing" % n)
            continue
        good = m["state"] == ("running" if m["role"] in ("leader", "standby_leader") else "streaming")
        lag = behind(m)
        parts.append("%s %s%s%s" % (n, role(m), "" if good else ", " + m["state"],
                                    "" if lag is None else ", lag %d MB" % lag))
        if lag is not None:
            perf.append("lag_%s=%dMB;%d;%d;0" % (label(n), lag, lag_warn, lag_crit))
        if not good:
            (crit if n == me else warn).append("%s is %s" % (n, m["state"]))
        elif lag is not None and lag > lag_crit:
            crit.append("%s is %d MB behind" % (n, lag))
        elif lag is not None and lag > lag_warn:
            warn.append("%s is %d MB behind" % (n, lag))
        if m.get("pending_restart"):
            why = ", ".join(sorted(m.get("pending_restart_reason") or {}))
            warn.append("%s needs a restart%s" % (n, " (%s)" % why if why else ""))
    text = "; ".join(parts)
    if crit or warn:
        text = "%s (%s)" % ("; ".join(crit + warn), text)
    row("CRITICAL" if crit else "WARNING" if warn else "OK", "Patroni", role(mine) if mine else "missing", text, *perf)

# PostgreSQL
pg = os.environ.get("H_PG", "").split()
if len(pg) >= 2:
    version, port = pg[0], pg[1]
    if ready != "0":
        row("CRITICAL", "PostgreSQL", "down", "not accepting connections on port %s (pg_isready: %s)"
            % (port, os.environ.get("H_READY_TEXT") or "no answer"))
        sys.exit()
    states, parts, perf = ["OK"], [], []
    sql = os.environ.get("H_SQL", "")
    q = sql.split("|") if sql.count("|") == 7 else None
    primary = None
    if q:
        primary = q[0] == "f"
        version = q[1].split()[0]
    elif patroni and patroni.get("role") in ("primary", "replica", "standby_leader"):
        primary = patroni["role"] == "primary"
        v = patroni.get("server_version")
        if isinstance(v, int) and v >= 100000:
            version = "%d.%d" % (v // 10000, v % 10000)
    parts.append("accepting connections")
    if primary is True:
        standbys = []
        if q and q[6]:
            for s in q[6].split(","):
                n, st, b = s.rsplit(" ", 2)
                lag = mb(int(b)) if b != "-1" else None
                standbys.append("%s %s%s" % (n, st, "" if lag is None else " %d MB behind" % lag))
        elif not q and patroni:
            for r in patroni.get("replication") or []:
                n = r.get("application_name") or "?"
                lag = behind(ms[n]) if n in ms else None
                standbys.append("%s %s%s" % (n, r.get("state", "?"), "" if lag is None else " %d MB behind" % lag))
        parts.append("standbys: %s" % (", ".join(standbys) or "none"))
        if q and q[7] and cluster is None:
            states.append("WARNING")
            parts.append("a replication slot no standby uses: %s" % q[7])
    elif primary is False:
        lag = behind(mine) if mine else None
        if lag is None and q and q[5]:
            lag = mb(int(q[5]))
        if q and q[4] != "streaming":
            states.append("WARNING")
            parts.append("not streaming from the primary (WAL receiver: %s)" % q[4])
        if lag is not None:
            parts.append("lag %d MB" % lag)
            perf.append("lag=%dMB;%d;%d;0" % (lag, lag_warn, lag_crit))
            if lag > lag_crit:
                states.append("CRITICAL")
            elif lag > lag_warn:
                states.append("WARNING")
    if q:
        conns, most = int(q[2]), int(q[3])
        parts.append("%d of %d connections" % (conns, most))
        perf.append("connections=%d;%d;%d;0;%d" % (conns, most * conn_warn // 100, most * conn_crit // 100, most))
        if conns * 100 > most * conn_crit:
            states.append("CRITICAL")
        elif conns * 100 > most * conn_warn:
            states.append("WARNING")
    elif sql:
        states.append("WARNING")
        parts.append("cannot query it: %s" % sql)
    elif primary is None:
        parts.append("its role and connections: needs root")
    else:
        parts.append("its connections: needs root")
    parts.append("version %s" % version)
    value = "primary" if primary is True else "standby" if primary is False else "accepting"
    row(worst(states), "PostgreSQL", value, "; ".join(parts), *perf)
'

# pg_cluster: the local PostgreSQL cluster, from pg_lsclusters, as VERSION
# PORT DATA-FOLDER: the first one online, or the first one. Nothing
# without one. pg_lsclusters fails for a user other than root and postgres
# when only postgres may read the cluster's settings, as Patroni makes them
# (the service): then the first cluster in /etc/postgresql, with Debian's
# defaults, port 5432 and its data in /var/lib/postgresql.
pg_cluster() {
    local out d
    out=$(pg_lsclusters -h 2>/dev/null | awk '$4 ~ /^online/ && o == "" { o = $1 " " $3 " " $6 }
                                             NR == 1 { f = $1 " " $3 " " $6 }
                                             END { if (o != "") print o; else if (f != "") print f }')
    if [[ -z $out ]]; then
        for d in "$SYSROOT"/etc/postgresql/[0-9]*/*/; do
            [[ -d $d ]] || continue
            d=${d%/} d=${d#"$SYSROOT/etc/postgresql/"}
            out="${d%%/*} 5432 /var/lib/postgresql/$d"
            break
        done
    fi
    [[ -z $out ]] || printf '%s\n' "$out"
}

# yaml_value TEXT KEY: the value of the first "KEY: value" line of TEXT,
# without its quotes.
yaml_value() {
    local line re="^[[:space:]]*$2:[[:space:]]*[\"']?([^\"'[:space:]]+)"
    while IFS= read -r line; do
        [[ $line =~ $re ]] && { printf '%s\n' "${BASH_REMATCH[1]}"; return; }
    done <<<"$1"
}

# patroni_api: set PATRONI_URL and PATRONI_CA, unless the settings set them,
# from Patroni's settings: restapi's connect_address and cafile, with https
# when it has a certfile. Returns 1 without Patroni, 77 when only root can
# read its settings.
patroni_api() {
    local block addr
    [[ -n $PATRONI_URL ]] && return 0
    [[ -e $PATRONI_CONF ]] || return 1
    [[ -r $PATRONI_CONF ]] || return 77
    block=$(awk '/^restapi:/ { r = 1; next } /^[^[:space:]#]/ { r = 0 } r' "$PATRONI_CONF")
    addr=$(yaml_value "$block" connect_address)
    [[ -n $addr ]] || return 1
    if [[ -n $(yaml_value "$block" certfile) ]]; then PATRONI_URL=https://$addr; else PATRONI_URL=http://$addr; fi
    [[ -n $PATRONI_CA ]] || PATRONI_CA=$(yaml_value "$block" cafile)
}

# api PATH: GET PATH from Patroni's REST API.
api() { curl -sf --max-time 3 ${PATRONI_CA:+--cacert "$PATRONI_CA"} "$PATRONI_URL/$1" 2>/dev/null; }

check_patroni_pg() {
    want Patroni || want PostgreSQL || return 0
    local rc cluster='' patroni='' prow='' pg='' port ready=0 ready_text='' sql='' me='' first='' names='' line fd pgfd=''
    local -a f
    # PostgreSQL, at the same time as Patroni's REST API.
    if want PostgreSQL && pg=$(pg_cluster) && [[ -n $pg ]]; then
        read -r _ port _ <<<"$pg"
        exec {pgfd}< <(pg_probe "$port")
    fi
    patroni_api; rc=$?
    if ((rc == 77)); then
        prow=$(row UNKNOWN Patroni - "needs root to read $PATRONI_CONF (or PATRONI_URL in $CONF)")
    elif ((rc == 0)); then
        exec {fd}< <(api patroni)
        cluster=$(api cluster) || prow=$(row CRITICAL Patroni - "no answer from this server's Patroni ($PATRONI_URL/cluster)")
        patroni=$(cat <&"$fd")
        exec {fd}<&-
        # The turn-key setup's servers, and the usual primary; the settings'
        # come first.
        if [[ -r $SERVER_ENV ]]; then
            me=$(env_value "$SERVER_ENV" NAME) first=$(env_value "$SERVER_ENV" FIRST) names=$(env_value "$SERVER_ENV" SERVERS)
        fi
        first=${USUAL_PRIMARY:-$first} names=${PATRONI_MEMBERS:-$names}
    fi
    if [[ -n $pgfd ]]; then
        { read -r ready; read -r ready_text; read -r sql; } <&"$pgfd"
        exec {pgfd}<&-
    fi
    H_CLUSTER=$cluster H_PATRONI=$patroni H_PATRONI_ROW=$prow H_PG=$pg H_SQL=$sql H_READY_TEXT=$ready_text \
        python3 -c "$PG_PY" "$me" "$first" "$names" "$LAG_WARN" "$LAG_CRIT" "$CONN_WARN" "$CONN_CRIT" "$ready" \
        | while IFS= read -r line; do
            IFS=$'\t' read -r -a f <<<"$line"
            if want "${f[1]}"; then printf '%s\n' "$line"; fi
        done
}

# --------------------------------------------------------------------------
# etcd, partition mode, the backups
# --------------------------------------------------------------------------

# etcd_settings: etcd's members, from ETCD_INITIAL_CLUSTER in
# /etc/default/etcd (NAME=PEER-URL,...), in E_NAMES, their client URLs (at
# port 2379) in E_EPS, and etcd's TLS files in E_CA, E_CERT and E_KEY.
# Returns 1 without them, 77 when only root can read the file.
E_NAMES=() E_EPS=() E_CA='' E_CERT='' E_KEY=''
etcd_settings() {
    local initial m
    [[ -e $ETCD_DEFAULT ]] || return 1
    [[ -r $ETCD_DEFAULT ]] || return 77
    initial=$(env_value "$ETCD_DEFAULT" ETCD_INITIAL_CLUSTER)
    [[ -n $initial ]] || return 1
    E_CA=$(env_value "$ETCD_DEFAULT" ETCD_TRUSTED_CA_FILE)
    E_CERT=$(env_value "$ETCD_DEFAULT" ETCD_CERT_FILE)
    E_KEY=$(env_value "$ETCD_DEFAULT" ETCD_KEY_FILE)
    for m in ${initial//,/ }; do
        E_NAMES+=("${m%%=*}")
        m=${m#*=}
        E_EPS+=("${m%:2380}:2379")
    done
}

# etcd_health: etcdctl's endpoint health of each member (etcd_settings),
# with etcd's TLS files (none when empty), which need root.
etcd_health() {
    as_root etcd etcdctl ${E_CA:+--cacert "$E_CA"} ${E_CERT:+--cert "$E_CERT"} ${E_KEY:+--key "$E_KEY"} \
        --endpoints "$(IFS=,; echo "${E_EPS[*]}")" --dial-timeout 2s --command-timeout 4s endpoint health
}

# etcd's members, and their health.
check_etcd() {
    want etcd || return 0
    local eps=() names=() out rc n=0 i down=()
    etcd_settings; rc=$?
    if ((rc == 77)); then row UNKNOWN etcd - "needs root to read $ETCD_DEFAULT"; return; fi
    ((rc == 0)) || return 0
    eps=("${E_EPS[@]}") names=("${E_NAMES[@]}")
    out=$(etcd_health 2>&1); rc=$?
    if ((rc == 77)); then row UNKNOWN etcd - "needs root (etcdctl, with etcd's key)"; return; fi
    for i in "${!eps[@]}"; do
        if grep -qF "${eps[i]} is healthy" <<<"$out"; then n=$((n + 1)); else down+=("${names[i]}"); fi
    done
    if ((n == ${#eps[@]})); then
        row OK etcd "$n of ${#eps[@]} healthy" "${names[*]}" "etcd_healthy=$n;;;0;${#eps[@]}"
    elif ((n * 2 > ${#eps[@]})); then
        row WARNING etcd "$n of ${#eps[@]} healthy" "not healthy: ${down[*]}" "etcd_healthy=$n;;;0;${#eps[@]}"
    else
        row CRITICAL etcd "$n of ${#eps[@]} healthy" "no quorum; not healthy: ${down[*]}" "etcd_healthy=$n;;;0;${#eps[@]}"
    fi
}

# The commands of yubikey-partition.sh and yubikey-backup.sh that need root.
partition_status() { as_root partition "$SCRIPTS/yubikey-partition.sh" status; }
backup_status()    { as_root backups "$SCRIPTS/yubikey-backup.sh" status; }

# Partition mode, where it is set up, as setup.sh's status_partition sees it.
check_partition() {
    want partition && [[ -e $PARTITION_CONF ]] || return 0
    local out rc first copy failed
    out=$(partition_status 2>&1); rc=$?
    if ((rc == 77)); then row UNKNOWN partition - "needs root (yubikey-partition.sh status)"; return; fi
    first=${out%%$'\n'*}
    copy=$(sed -n 's/^copy: //p' <<<"$out")
    failed=$(sed -n 's/^copy not updated: //p' <<<"$out")
    if [[ $first == *'not running'* ]] || ((rc > 1)); then
        row CRITICAL partition "not running" "$first (systemctl status yubikey-partition)"
    elif ((rc)); then
        row WARNING partition "partition mode" "$first: Radiator uses this server's copy (${copy:-?}); journalctl -u yubikey-partition"
    elif [[ -n $failed ]]; then
        row WARNING partition "normal mode" "$first; the copy isn't updated: $failed"
    else
        row OK partition "normal mode" "$first; the copy: ${copy:-?}"
    fi
}

# The backups, where they are set up, as setup.sh's status_backup sees them.
check_backups() {
    want backups && [[ -e $BACKUP_CONF ]] || return 0
    local out rc first kept
    out=$(backup_status 2>&1); rc=$?
    if ((rc == 77)); then row UNKNOWN backups - "needs root (yubikey-backup.sh status)"; return; fi
    first=${out%%$'\n'*}
    kept=$(sed -n 's/^kept: \([0-9]* of [0-9]*\).*/\1 kept/p' <<<"$out")
    if [[ -d $SYSROOT/run/systemd/system ]] && ! timeout 5 systemctl -q is-active yubikey-backup.timer; then
        row WARNING backups "timer off" "the daily timer is off (systemctl enable --now yubikey-backup.timer); $first"
    elif ((rc == 0)); then
        row OK backups ok "$first${kept:+, $kept}"
    else
        row WARNING backups failed "$first (yubikey-backup.sh status; journalctl -u yubikey-backup)"
    fi
}

# --------------------------------------------------------------------------
# The records on their way to the central syslog server
# --------------------------------------------------------------------------

# The syslog row, in Python, from rsyslog's counters (STATS, and STATS.1
# right after the rotation), the server's addresses (H_ADDRESSES, from
# getent) and the TCP connections (ss's, on standard input).
#
# The counters come once a minute, a line for each action and queue: the
# time, and a JSON object. They start again at 0 when rsyslog does. For each
# kind of record:
#   waiting  The size of its queue in memory and of the one on disk (the name
#            with [DA]). A record is in one of the two. But while rsyslog
#            moves records to the disk, some count in both.
#   left     The records that rsyslog took, without those that wait or were
#            thrown away: sent, as far as rsyslog knows. "processed" counts
#            what it took. "enqueued" would not do: it counts a record again
#            when rsyslog puts it back after a failure. "resumed" comes off
#            too: each time that rsyslog connects again, it counts one record
#            as sent, also to a server that never answers.
#   stuck    For how many seconds some waited and none left: the time from
#            line to line, added up, each step from 0 to 120 s. So a clock
#            set back or forward changes little. A start of rsyslog is no
#            sign that some left: while the server is away, it loses a few.
# A server that vanishes without a word leaves the connection open, and
# rsyslog counts the records as sent. But TCP sends them again, after 0.2 s,
# 0.4 s and so on up to 2 minutes: the 11th time comes after 5 minutes.
# One fault can stay hidden: a RELP server that hangs, but keeps its
# connection open. rsyslog sends up to about 300 records ahead of the answers,
# and counts them as sent. Only those after them wait, and with few records a
# minute, not even those.
# shellcheck disable=SC2016  # Python code, not shell
SYSLOG_PY='
import datetime, ipaddress, json, os, re, sys, time

stats, shown, proto, server = sys.argv[1:5]
ports = [int(p) for p in sys.argv[5:8]]
TAIL = 262144    # bytes of the counters to read: about 2 hours


def row(state, value, detail, *perf):
    print("\t".join((state, "syslog", value, detail, " ".join(perf))))
    sys.exit()


def lines():
    size = os.path.getsize(stats)
    for name in [stats] if size >= TAIL or not os.path.exists(stats + ".1") else [stats + ".1", stats]:
        with open(name, "rb") as f:
            f.seek(max(0, os.path.getsize(name) - TAIL))
            yield from f


# The counters of each minute, by name, with their time.
def samples():
    when, counters = 0, {}
    for line in lines():
        stamp, _, text = line.partition(b" ")
        try:
            t = datetime.datetime.fromisoformat(stamp.decode()).timestamp()
            c = json.loads(text)
            name = c["name"]
        except (ValueError, TypeError, KeyError):
            continue    # the first line or the last one, cut off
        if counters and (name in counters or abs(t - when) > 1):
            yield when, counters
            counters = {}
        when = t
        counters[name] = c
    if counters:
        yield when, counters


def thrown(c):
    return c.get("discarded.full", 0) + c.get("discarded.nf", 0)


last, newest, kinds = 0, {}, {}
try:
    for last, counters in samples():
        newest.update(counters)
        for kind in ("logins", "tacacs", "radius"):
            action, queue, disk = (counters.get("yubikey-" + kind + s) for s in ("", " queue", " queue[DA]"))
            if not (action and queue and disk):
                continue
            taken, waiting = action["processed"], queue["size"] + disk["size"]
            left, stuck = taken - waiting - thrown(queue) - thrown(disk) - action["resumed"], 0
            if kind in kinds and waiting and kinds[kind][1]:
                taken0, _, left0, stuck0, last0 = kinds[kind]
                restarted = taken < taken0
                if restarted or left <= left0:
                    stuck = stuck0 + min(max(round(last - last0), 0), 120)
                    left = left if restarted else left0
            kinds[kind] = taken, waiting, left, stuck, last
except FileNotFoundError:
    pass
except PermissionError:
    row("UNKNOWN", "-", "cannot read %s" % shown)
age = time.time() - last
if not kinds:
    old = "no counters in %s" % shown
elif age > 180:
    old = "the newest counters in %s are %d min old" % (shown, age // 60)
elif age < -180:
    old = "the newest counters in %s have a time in the future" % shown
else:
    old = ""
if old:
    row("WARNING", "not sending",
        old + ": rsyslog started in the last minute, is not running, or does not send (systemctl status rsyslog)")


# An address as getent or ss shows it: an IPv4 address in the form of IPv6
# (::ffff:192.0.2.5) counts as IPv4.
def address(text):
    a = ipaddress.ip_address(text.strip("[]").split("%")[0])
    return getattr(a, "ipv4_mapped", None) or a


# The ports with a connection to the server, and those of them where it
# does not answer.
addresses = {address(a.split()[0]) for a in os.environ["H_ADDRESSES"].splitlines()}
connected, silent = set(), set()
for line in sys.stdin:
    f = line.split()
    host, _, port = f[4].rpartition(":")
    if f[0] != "ESTAB" or int(port) not in ports or address(host) not in addresses:
        continue
    connected.add(int(port))
    timer = re.search(r"timer:\(on,[^,]*,([0-9]+)\)", line)
    if timer and int(timer[1]) >= 11:
        silent.add(int(port))


def port_list(some):
    return ("port " if len(some) == 1 else "ports ") + ", ".join(str(p) for p in sorted(some))


if proto == "udp":
    link = "nothing tells whether the records arrive"
elif silent:
    link = "connected, but no answer for 5 minutes or more"
    if silent != set(ports):
        link += " on %s" % port_list(silent)
elif connected == set(ports):
    link = "connected"
elif connected:
    link = "connected, but not to %s" % port_list(set(ports) - connected)
elif not addresses:
    link = "cannot look up its address"
elif not any(k[0] or k[1] for k in kinds.values()):
    link = "no connection yet (no record since rsyslog started)"
else:
    link = "no connection open"
waiting = sum(k[1] for k in kinds.values())
stuck = ["%s %d" % (name, k[1]) for name, k in kinds.items() if k[3] >= 300]
lost = sum(thrown(c) for c in newest.values())
problems = []
if stuck:
    problems.append("%d waiting, and none sent in the last 5 minutes (%s; systemctl status rsyslog)"
                    % (waiting, ", ".join(stuck)))
if lost:
    problems.append("%d thrown away since rsyslog started: a queue was full" % lost)
row("WARNING" if problems or silent else "OK", "%d waiting" % waiting,
    "; ".join([*problems, "%s to %s, %s: %s" % (proto, server, port_list(set(ports)), link)]),
    "syslog_waiting=%d;;;0" % waiting)
'

check_syslog() {
    want syslog && [[ -n $SYSLOG ]] || return 0
    local proto server ports addresses='' out
    read -r proto server ports <<<"$SYSLOG"
    if [[ $proto != udp ]]; then addresses=$(timeout 3 getent -A ahosts "$server"); fi
    # shellcheck disable=SC2086  # the three ports
    out=$("$SS" -Htno 2>/dev/null \
        | H_ADDRESSES=$addresses python3 -I -c "$SYSLOG_PY" "$SYSLOG_STATS" "${SYSLOG_STATS#"$SYSROOT"}" "$proto" "$server" $ports)
    if [[ -n $out ]]; then printf '%s\n' "$out"; else row UNKNOWN syslog - "cannot read ${SYSLOG_STATS#"$SYSROOT"}"; fi
}

# --------------------------------------------------------------------------
# The system
# --------------------------------------------------------------------------

# The space used on /, where PostgreSQL keeps its data (or /var/lib) and on
# /var/log, each file system once. df needs only the data folder's path, not
# access to it. REAL, that path without links, tells the data's file system
# from that of /var/log.
check_disk() {
    want disk || return 0
    local data real out state value text perf
    data=$(pg_cluster | awk '{ print $3 }')
    [[ -n $data ]] || data=$SYSROOT/var/lib
    real=$(readlink -f -- "$data" 2>/dev/null) || real=$data
    out=$(LC_ALL=C timeout 5 df -P -k -- "$SYSROOT/" "$data" "$SYSROOT/var/log" 2>/dev/null | LC_ALL=C awk -v w="$DISK_WARN" -v c="$DISK_CRIT" -v data="$data" -v real="$real" '
        NR == 1 { next }
        {
            mount = $6; for (i = 7; i <= NF; i++) mount = mount " " $i
            if (mount in seen) next
            seen[mount] = 1
            used = $5 + 0
            # After /: the file system that holds the data, then that of /var/log.
            path = n ? "/var/log" : mount; label = n ? "disk_log" : "disk_root"
            if (n && !held && index(real "/", mount "/") == 1) { held = 1; path = data; label = "disk_data" }
            text = text (n ? "; " : "") sprintf("%s %d%% used, %.0f GiB free", path, used, $4 / 1048576)
            perf = perf (n ? " " : "") sprintf("%s=%d%%;%d;%d;0;100", label, used, w, c)
            if (used > top) top = used
            n++
        }
        END {
            if (!n) exit
            state = (top > c ? "CRITICAL" : top > w ? "WARNING" : "OK")
            if (state != "OK") text = text sprintf("; more than %s (%d%%)", state == "CRITICAL" ? "DISK_CRIT" : "DISK_WARN", state == "CRITICAL" ? c : w)
            printf "%s\t%d%% used\t%s\t%s\n", state, top, text, perf
        }')
    if [[ -z $out ]]; then row UNKNOWN disk - "cannot read the space used (df)"; return; fi
    IFS=$'\t' read -r state value text perf <<<"$out"
    # shellcheck disable=SC2086  # perf is a list
    row "$state" disk "$value" "$text" $perf
}

check_load() {
    want load || return 0
    local cpus l1 l5 l15 out state w c note=''
    cpus=$(nproc 2>/dev/null)
    [[ $cpus =~ ^[1-9][0-9]*$ ]] || cpus=1
    if ! read -r l1 l5 l15 _ <"$PROC/loadavg" 2>/dev/null; then row UNKNOWN load - "cannot read $PROC/loadavg"; return; fi
    # The thresholds for each processor, and for all of them.
    out=$(LC_ALL=C awk -v l="$l5" -v n="$cpus" -v w="$LOAD_WARN" -v c="$LOAD_CRIT" \
              'BEGIN { printf "%s %g %g\n", (l / n > c ? "CRITICAL" : l / n > w ? "WARNING" : "OK"), w * n, c * n }')
    read -r state w c <<<"$out"
    case $state in
        WARNING)  note="; the 5-minute load is more than LOAD_WARN ($LOAD_WARN) for each processor" ;;
        CRITICAL) note="; the 5-minute load is more than LOAD_CRIT ($LOAD_CRIT) for each processor" ;;
    esac
    row "$state" load "$l5" "$l1, $l5, $l15 (1, 5 and 15 minutes), $cpus processors$note" \
        "load1=$l1;;;0" "load5=$l5;$w;$c;0" "load15=$l15;;;0"
}

check_memory() {
    want memory || return 0
    local out state value text perf
    out=$(LC_ALL=C awk -v w="$MEM_WARN" -v c="$MEM_CRIT" '
        { v[$1] = $2 }
        END {
            t = v["MemTotal:"]; a = v["MemAvailable:"]; st = v["SwapTotal:"]; sf = v["SwapFree:"]
            if (!t || a == "") exit
            u = int(100 * (t - a) / t + 0.5); su = st ? int(100 * (st - sf) / st + 0.5) : 0
            state = (u > c ? "CRITICAL" : u > w ? "WARNING" : "OK")
            text = sprintf("%.1f of %.1f GiB in use", (t - a) / 1048576, t / 1048576)
            if (state != "OK") text = text sprintf(", more than %s (%d%%)", state == "CRITICAL" ? "MEM_CRIT" : "MEM_WARN", state == "CRITICAL" ? c : w)
            text = text (st ? sprintf("; swap: %.1f of %.1f GiB in use", (st - sf) / 1048576, st / 1048576) : "; no swap")
            printf "%s\t%d%% used\t%s\tmemory=%d%%;%d;%d;0;100 swap=%d%%;;;0;100\n", state, u, text, u, w, c, su
        }' "$PROC/meminfo" 2>/dev/null)
    if [[ -z $out ]]; then row UNKNOWN memory - "cannot read $PROC/meminfo"; return; fi
    IFS=$'\t' read -r state value text perf <<<"$out"
    # shellcheck disable=SC2086  # perf is a list
    row "$state" memory "$value" "$text" $perf
}

check_clock() {
    want clock || return 0
    case $(timeout 5 timedatectl show -p NTPSynchronized --value 2>/dev/null) in
        yes) row OK clock synchronized "by NTP" ;;
        no)  row WARNING clock "not synchronized" "the clock isn't synchronized by NTP (timedatectl)" ;;
        *)   row UNKNOWN clock - "cannot tell whether the clock is synchronized (timedatectl)" ;;
    esac
}

check_uptime() {
    want uptime || return 0
    local s
    if ! read -r s _ <"$PROC/uptime" 2>/dev/null || ! [[ $s =~ ^[0-9]+ ]]; then
        row UNKNOWN uptime - "cannot read $PROC/uptime"
        return
    fi
    s=${BASH_REMATCH[0]}
    if ((s >= 86400)); then
        row OK uptime "$((s / 86400)) days" "up $((s / 86400)) days, $((s % 86400 / 3600)) hours" "uptime=${s}s;;;0"
    else
        row OK uptime "$((s / 3600)) hours" "up $((s / 3600)) hours, $((s % 3600 / 60)) minutes" "uptime=${s}s;;;0"
    fi
}

# --------------------------------------------------------------------------
# Output
# --------------------------------------------------------------------------

STATES=() CHECKS=() VALUES=() DETAILS=() PERFS=()

code() { case $1 in OK) echo 0 ;; WARNING) echo 1 ;; CRITICAL) echo 2 ;; *) echo 3 ;; esac; }

# summary: the problems, the worst first, or how many checks pass.
summary() {
    local s i out=''
    for s in CRITICAL WARNING UNKNOWN; do
        for i in "${!STATES[@]}"; do
            [[ ${STATES[i]} == "$s" ]] && out+="${out:+; }${CHECKS[i]}: ${DETAILS[i]}"
        done
    done
    if [[ -z $out ]]; then
        if ((${#STATES[@]} == 1)); then out="1 check passes"; else out="all ${#STATES[@]} checks pass"; fi
    fi
    printf '%s\n' "$out"
}

print_table() {
    local host i w1=5 w2=5 w3=5
    host=$(hostname -s 2>/dev/null) || host=localhost
    printf '%s: %s - %s\n\n' "$host" "$STATE" "$(summary)"
    for i in "${!STATES[@]}"; do
        ((${#CHECKS[i]} > w1)) && w1=${#CHECKS[i]}
        ((${#STATES[i]} > w2)) && w2=${#STATES[i]}
        ((${#VALUES[i]} > w3)) && w3=${#VALUES[i]}
    done
    printf "%-${w1}s  %-${w2}s  %-${w3}s  %s\n" CHECK STATE VALUE DETAIL
    for i in "${!STATES[@]}"; do
        printf "%-${w1}s  %-${w2}s  %-${w3}s  %s\n" "${CHECKS[i]}" "${STATES[i]}" "${VALUES[i]}" "${DETAILS[i]}"
    done
}

print_nagios() {
    local perf
    perf=$(printf '%s ' "${PERFS[@]}" | tr -s ' ')
    perf=${perf# } perf=${perf% }
    printf 'YUBIKEY %s - %s%s\n' "$STATE" "$(summary)" "${perf:+ | $perf}"
}

# Checkmk's metrics have no units, and are separated by |.
print_checkmk() {
    local i p m re='^([^=]+)=([-0-9.]+)[A-Za-z%]*(;.*)?$'
    for i in "${!STATES[@]}"; do
        m=''
        for p in ${PERFS[i]}; do
            [[ $p =~ $re ]] && m+="${m:+|}${BASH_REMATCH[1]}=${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
        done
        printf '%s "radiator-yubikey %s" %s %s: %s\n' "$(code "${STATES[i]}")" "${CHECKS[i]}" "${m:--}" "${VALUES[i]}" "${DETAILS[i]}"
    done
}

# --------------------------------------------------------------------------
# The service for monitoring: --serve, --root and --poll
# --------------------------------------------------------------------------

# The commands that need root, by the names that as_root gives them: the
# service gets their results from one sudo call (--root).
ROOT_NAMES=(anycast maintenance bgp etcd partition backups)

# root_one NAME: run NAME's command, as root, and print its result: a line
# "== NAME STATUS LINES", then its output, of LINES lines.
root_one() {
    local out rc n=0
    case $1 in
        anycast)     out=$(anycast_status 2>&1) ;;
        maintenance) out=$(maintenance_status 2>&1) ;;
        bgp)         out=$(frr_summary 2>/dev/null) ;;
        etcd)        out=$(etcd_health 2>&1) ;;
        partition)   out=$(partition_status 2>&1) ;;
        backups)     out=$(backup_status 2>&1) ;;
    esac
    rc=$?
    [[ -z $out ]] || n=$(grep -c '' <<<"$out")
    printf '== %s %d %d\n' "$1" "$rc" "$n"
    ((n == 0)) || printf '%s\n' "$out"
}

# root_results (--root, as root): the result of each command that the
# checks need root for, of those that apply to this server, all run at the
# same time: for the service, through sudo (yubikey-health.sudoers). It
# reads no settings, and runs nothing else. Its first result, "root",
# says that the rest are all that apply.
root_results() {
    local n fd
    local -a fds=()
    ((MY_EUID == 0)) || die "--root runs as root only (the service runs it through sudo)"
    printf '== root 0 0\n'
    for n in "${ROOT_NAMES[@]}"; do
        case $n in
            anycast)     [[ -e $ANYCAST_CONF ]] || continue ;;
            maintenance) has_maintenance || continue ;;
            bgp)         bgp_here || continue ;;
            etcd)        etcd_settings || continue ;;
            partition)   [[ -e $PARTITION_CONF ]] || continue ;;
            backups)     [[ -e $BACKUP_CONF ]] || continue ;;
        esac
        exec {fd}< <(root_one "$n")
        fds+=("$fd")
    done
    for fd in "${fds[@]}"; do
        cat <&"$fd"
        exec {fd}<&-
    done
}

# read_root: the results that --root prints (see root_one), from standard
# input, in ROOT_OUT and ROOT_RC. It stops at the first line it doesn't
# expect.
read_root() {
    local mark name rc n i line out
    while read -r mark name rc n; do
        [[ $mark == "==" && $name =~ ^[a-z]+$ && $rc =~ ^[0-9]{1,3}$ && $n =~ ^[0-9]{1,5}$ ]] || return 0
        out=''
        for ((i = 0; i < n; i++)); do
            IFS= read -r line || return 0
            out+=$line$'\n'
        done
        ROOT_OUT[$name]=$out ROOT_RC[$name]=$rc
    done
}

# allowed ADDRESS: whether ADDRESS, a client's, is in ALLOW: one of its
# addresses, or in one of its subnets. An IPv4 address in IPv6's form
# (::ffff:192.0.2.5) counts as IPv4. (The match is setup.sh's in_subnets.)
allowed() {
    local -a list
    read -r -a list <<<"$ALLOW"
    perl -MSocket=inet_pton,AF_INET,AF_INET6 -e '
        sub bits { my $p = inet_pton($_[0] =~ /:/ ? AF_INET6 : AF_INET, $_[0]); defined $p ? unpack("B*", $p) : undef }
        my $c = shift;
        $c =~ s/%.*//;
        $c = $1 if $c =~ /^::ffff:([0-9.]+)$/i;
        my $a = bits($c) // exit 1;
        for (@ARGV) {
            my ($n, $len) = split m{/};
            my $b = bits($n) // next;
            $len //= length $b;
            exit 0 if length($a) == length($b) && substr($a, 0, $len) eq substr($b, 0, $len);
        }
        exit 1' -- "$1" "${list[@]}"
}

# serve (--serve): the start of an answer to one poll, as
# yubikey-health@.service runs it, with the client's connection on standard
# input and output. A client not in ALLOW (REMOTE_ADDR, which systemd sets)
# gets no answer. Another sends one line, the format, within 2 s (an empty
# line, or none: table); the script reads 16 characters at most, and
# nothing after that line. It sets FORMAT: the checks and the answer
# follow.
serve() {
    local req=''
    if ! allowed "${REMOTE_ADDR:-}"; then
        printf '%s: no answer to %s: not in ALLOW\n' "$PROG" "${REMOTE_ADDR:-an unknown address}" >&2
        exit 0
    fi
    IFS= read -r -t 2 -n 16 req || true
    req=${req%$'\r'}
    # Nothing else reads from the client.
    exec </dev/null
    case $req in
        '' | table)       FORMAT=table ;;
        nagios | checkmk) FORMAT=$req ;;
        *)                FORMAT=nagios; die "bad request: send table, nagios or checkmk" ;;
    esac
}

# poll (--poll): ask the service on POLL (HOST, HOST:PORT, or in brackets,
# as an IPv6 address with a port needs: [HOST]:PORT) for FORMAT, within
# 20 s, and print its answer; for checkmk,
# after the header of a local section, as a Checkmk datasource program
# prints it. Then exit with the state that the answer carries.
poll() {
    local host=$POLL port=$POLL_PORT out state line re='^\[([^]]+)\](:([0-9]+))?$'
    local -a states=()
    if [[ $POLL =~ $re ]]; then
        host=${BASH_REMATCH[1]} port=${BASH_REMATCH[3]:-$port}
    elif [[ $POLL =~ ^([^:]+):([0-9]+)$ ]]; then
        host=${BASH_REMATCH[1]} port=${BASH_REMATCH[2]}
    fi
    if [[ $FORMAT == checkmk ]]; then printf '<<<local:sep(0)>>>\n'; fi
    [[ $host =~ ^[A-Za-z0-9._:-]+$ ]] || die "--poll: '$POLL' is not a host name or an address"
    if ! [[ $port =~ ^[0-9]{1,5}$ ]] || ((10#$port < 1 || 10#$port > 65535)); then die "--poll: '$port' is not a port"; fi
    # shellcheck disable=SC2016  # the inner shell's arguments
    out=$(timeout 20 bash -c 'exec 3<>"/dev/tcp/$1/$2" && printf "%s\n" "$3" >&3 && head -c 65536 <&3' \
              _ "$host" "$port" "$FORMAT" 2>/dev/null)
    [[ -n $out ]] || die "no answer from $(hostport "$host" "$port"): the service is off there, this host is not in its ALLOW, or its settings are wrong (journalctl -u 'yubikey-health@*' there)"
    printf '%s\n' "$out"
    case $FORMAT in
        nagios) [[ $out =~ ^YUBIKEY\ (OK|WARNING|CRITICAL|UNKNOWN)\ - ]] && state=${BASH_REMATCH[1]} ;;
        table)  [[ $out =~ ^[^[:space:]:]+:\ (OK|WARNING|CRITICAL|UNKNOWN)\ - ]] && state=${BASH_REMATCH[1]} ;;
        checkmk)
            while IFS= read -r line; do
                case ${line%% *} in
                    0) states+=(OK) ;;
                    1) states+=(WARNING) ;;
                    2) states+=(CRITICAL) ;;
                    *) states+=(UNKNOWN) ;;
                esac
            done <<<"$out"
            state=$(worst "${states[@]}") ;;
    esac
    exit "$(code "${state:-UNKNOWN}")"
}

# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------

# set_mode MODE: --poll, --serve or --root, which go alone.
set_mode() {
    [[ $MODE == check || $MODE == "$1" ]] || die "--poll, --serve and --root go alone (see '$PROG -h')"
    MODE=$1
}

while [[ $# -gt 0 ]]; do
    case $1 in
        -c)                   [[ $# -ge 2 ]] || die "-c needs a file"; CONF=$2 CONF_GIVEN=1; shift 2 ;;
        -f)                   [[ $# -ge 2 ]] || die "-f needs a format"; FORMAT=$2; shift 2 ;;
        --poll)               [[ $# -ge 2 ]] || die "--poll needs a host"; set_mode poll; POLL=$2; shift 2 ;;
        --serve)              set_mode serve; shift ;;
        --root)               set_mode root; shift ;;
        -h|--help|help)       usage; exit 0 ;;
        -V|--version|version) printf '%s %s\n' "$PROG" "$VERSION"; exit 0 ;;
        *)                    die "unknown option '$1' (see '$PROG -h')" ;;
    esac
done
case $FORMAT in
    table|nagios|checkmk) ;;
    *) bad=$FORMAT FORMAT=table; die "unknown format '$bad': table, nagios or checkmk" ;;
esac
# --poll and --root read no settings.
case $MODE in
    poll) poll ;;
    root) root_results; exit 0 ;;
esac
load_conf
if [[ $MODE == serve ]]; then serve; fi

# Every check at once, each in its own process: each prints its rows, read
# here in this order. The service, when it isn't root, first makes its one
# sudo call, and starts the checks that need its results when it has them.
ALL=(radius tacacs radiator frr patroni_pg etcd partition backups syslog disk load memory clock uptime)
declare -A FDS=()
start_checks() {
    local c
    for c; do
        exec {fd}< <("check_$c" 2>/dev/null)
        FDS[$c]=$fd
    done
}
if [[ $MODE == serve ]] && ((MY_EUID != 0)) && { want BGP || want anycast || want etcd || want partition || want backups; }; then
    exec {rfd}< <(timeout 15 "$SUDO" -n -- "$SELF" --root </dev/null)
    start_checks radius tacacs radiator patroni_pg syslog disk load memory clock uptime
    read_root <&"$rfd"
    exec {rfd}<&-
    start_checks frr etcd partition backups
else
    start_checks "${ALL[@]}"
fi
for c in "${ALL[@]}"; do
    fd=${FDS[$c]}
    while IFS=$'\t' read -r s n v d p; do
        STATES+=("$s") CHECKS+=("$n") VALUES+=("$v") DETAILS+=("$d") PERFS+=("$p")
    done <&"$fd"
    exec {fd}<&-
done
STATE=$(worst "${STATES[@]}")

case $FORMAT in
    table)   print_table ;;
    nagios)  print_nagios ;;
    checkmk) print_checkmk ;;
esac
exit "$(code "$STATE")"
