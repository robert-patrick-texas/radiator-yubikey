#!/usr/bin/env bash
#
# yubikey-anycast.sh - Advertise Radiator's anycast addresses from this server
#                      only while its Radiator accepts logins.
#
# VERSION
#   In the file VERSION, next to this script; -V shows it.
#
# HOW IT WORKS
#   Every Radiator server has the same anycast addresses (one IPv4, one IPv6),
#   and FRR advertises them to the site's router with BGP while they are on
#   this server's loopback interface (lo). This script puts them there and
#   takes them away:
#     - Every INTERVAL seconds it logs in to the local Radiator (127.0.0.1)
#       as anycast-HOSTNAME, with a PIN and an OTP made from its own YubiKey
#       key, and checks that Radiator listens on the anycast addresses.
#     - With TACACS_KEY set, it also logs in over TACACS+ at the same time,
#       as the service account svc.anycast-HOSTNAME with its password, asks
#       for the session's authorization, as a network device does, and
#       checks that Radiator listens on TCP port TACACS_PORT on the anycast
#       addresses.
#     - After RISE good checks in a row it adds the addresses to lo, and FRR
#       advertises them. After FALL failed checks in a row it removes them;
#       FRR withdraws them, and the routers send RADIUS to another site.
#     - When it stops, it removes them, but not for a restart of its
#       service: systemd then has a restart job for yubikey-anycast.service,
#       and no job for radiator.service or frr.service, for which the new
#       check would have to wait. It gives the addresses a lifetime
#       (20 s and TIMEOUT): the kernel removes them if no new check takes
#       them over. The new check removes those that ADDRESSES no longer
#       names. If its first login works, the rest stay, with no lifetime. If
#       it fails, they go at once, not after FALL failures.
#   A good check is an accepted login: Radiator works, it reaches the
#   database's primary, and the primary saved the OTP's counter. With
#   TACACS+, both logins must pass: the TACACS+ one also proves Radiator's
#   TACACS+ service, and its password and group checks.
#
#   Like a YubiKey, the check counts its OTPs with a usage counter, saved on
#   disk and raised by one each time the check starts, and a session counter
#   (0-255) kept in memory. Radiator accepts usage counters up to 32767, so
#   one key makes about 8.4 million OTPs: 485 days at one check every 5 s.
#   'status' shows how many are left; 'enroll' makes a new key.
#
#   Maintenance: 'maintenance on' shuts BGP down on this server (FRR's
#   'bgp shutdown'). Every BGP session closes with a Cease notice
#   (Administrative Shutdown), and the routers withdraw this server's
#   anycast routes; Radiator and the check go on, so the server can still
#   be checked here. 'maintenance on --cluster' does the same on every
#   server: it sets a key in the cluster's etcd (ETCD_ENDPOINTS). The
#   running check keeps BGP shut down while this server's or the cluster's
#   maintenance is on, and open otherwise. It reads the cluster's key about
#   every 30 s, with a read that a member answers from its own data, and
#   keeps the last value it read while etcd does not answer. It changes FRR
#   only where it differs: at once with vtysh, and in /etc/frr/frr.conf
#   (the line ' bgp shutdown' right after 'router bgp ASN'), so that a
#   restart of FRR or a reboot keeps it.
#
#   The running check renews its key by itself every RENEW_DAYS days (or
#   sooner, when fewer than 30 days of OTPs are left), after a good check:
#   it gives the key a new private ID and AES key, in the database and in
#   its key file, and starts its counters again. It writes to the database
#   with Radiator's own login (from yubikey-cluster.conf, or yubikey.conf),
#   through the function anycast_renew, which changes only the keys of
#   anycast-* users ('yubikey-db.sh -b pg init' makes it). PostgreSQL only;
#   never in partition mode.
#
# COMMANDS
#   enroll         Make a new key for the check, and print it as CSV for
#                  'yubikey-db.sh import --replace -' (stop the check first)
#   enroll-tacacs  Make a new password for the TACACS+ login's service
#                  account, svc.anycast-HOSTNAME, and print it for
#                  'yubikey-db.sh service add' (stop the check first)
#   check          Log in once and print the result (not while the check
#                  runs)
#   renew          Renew the key now, as the running check does every
#                  RENEW_DAYS days (not while the check runs)
#   run            Run the check (yubikey-anycast.service does this)
#   status         Show whether the addresses are on lo, and the last check;
#                  exits 0 only while they are
#   withdraw       Remove the addresses from lo (after the service stops,
#                  systemd runs this too: then not for a restart)
#   maintenance on|off [--cluster]
#                  Shut BGP down on this server (on), or open it again
#                  (off), now and after a restart; with --cluster, on every
#                  server, through etcd. BGP stays shut down while either
#                  is on
#   maintenance status
#                  Print one line: "off", or "on: " and why (this server,
#                  the cluster, or both), with since when
#
# OPTIONS
#   -c FILE   The settings (default /etc/radiator/anycast.conf)
#
# FILES
#   /etc/radiator/anycast.conf        settings: see yubikey-anycast.example.conf
#   /var/lib/yubikey-anycast/key      the check's user name, PIN and YubiKey
#                                     values (mode 0600)
#   /var/lib/yubikey-anycast/counter  the last usage counter used
#   /var/lib/yubikey-anycast/key.next a renewed key whose renewal didn't
#                                     finish (the database's answer was lost)
#   /var/lib/yubikey-anycast/tacacs   the TACACS+ login's service account and
#                                     password (mode 0600)
#   /run/yubikey-anycast/status       the last check, written by 'run'
#   /var/lib/yubikey-anycast/maintenance
#                                     this server's maintenance: since=TIME
#                                     (no file: off)
#   /var/lib/yubikey-anycast/cluster  the cluster's maintenance, as last read
#                                     from etcd
#   /etc/frr/frr.conf                 FRR's settings: ' bgp shutdown' after
#                                     'router bgp ASN' while in maintenance
#   etcd key /radiator-yubikey/maintenance
#                                     the cluster's maintenance: "TIME HOST"
#                                     (no key: off)
#
# PREREQUISITES
#   Ubuntu UBUNTU LTS (versions.env), as root. perl with Crypt::Rijndael
#   (which Radiator's YubiKey support needs too), iproute2 (ip, ss) and
#   util-linux (flock).
#   net.ipv4.ip_nonlocal_bind=1 and net.ipv6.ip_nonlocal_bind=1, so that
#   Radiator can listen on the anycast addresses while they are not on lo.
#   Radiator's <Client 127.0.0.1>, and its Handler for anycast-* users from
#   radiator.example.conf. For TACACS+: radiator-groups.example.conf (its
#   <ServerTACACSPLUS>, and its Handlers for anycast-* and svc.anycast-*
#   users), the TACACSPLUSKey of <Client 127.0.0.1>, and a group that the
#   service account is in, with access to device group localhost. To renew
#   the key: PostgreSQL, psql (postgresql-client), and Radiator's login with
#   a password in its clause (as from another host). For maintenance: FRR
#   (vtysh), and for the cluster's, etcdctl (etcd-client) and the ETCD_*
#   settings.
#
# EXIT STATUS
#   0 success; 1 the check failed (check), or the addresses are not
#   advertised (status); 3 a problem with the settings, the key or the
#   system, which a restart won't fix (maintenance: also when etcd or FRR
#   refused a change).
#
# ENVIRONMENT (for tests)
#   ANYCAST_STATE_DIR  instead of /var/lib/yubikey-anycast
#   ANYCAST_RUN_DIR    instead of /run/yubikey-anycast
#   PROC_SYS           instead of /proc/sys
#   ANYCAST_CONF_D     instead of /etc/radiator/conf.d
#   ANYCAST_FRR_CONF   instead of /etc/frr/frr.conf
#   ANYCAST_ETCD_EVERY read etcd and check FRR every N checks (default:
#                      about 30 s)
#   IP, SS, PSQL       the ip, ss and psql commands to use
#   SYSTEMCTL          the systemctl command to use
#   VTYSH, ETCDCTL     the vtysh and etcdctl commands to use

set -uo pipefail
shopt -s extglob
umask 077   # the key file holds the AES key and the PIN, the tacacs file a password

PROG=${0##*/}
# The version is in the file VERSION, next to this script (the package has it
# written here instead).
VERSION=$(cat -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/VERSION" 2>/dev/null) || VERSION=unknown
CONF=/etc/radiator/anycast.conf
STATE_DIR=${ANYCAST_STATE_DIR:-/var/lib/yubikey-anycast}
RUN_DIR=${ANYCAST_RUN_DIR:-/run/yubikey-anycast}
PROC_SYS=${PROC_SYS:-/proc/sys}
CONF_D=${ANYCAST_CONF_D:-/etc/radiator/conf.d}
FRR_CONF=${ANYCAST_FRR_CONF:-/etc/frr/frr.conf}
IP=${IP:-ip}
SS=${SS:-ss}
PSQL=${PSQL:-psql}
VTYSH=${VTYSH:-vtysh}
ETCDCTL=${ETCDCTL:-etcdctl}
SYSTEMCTL=${SYSTEMCTL:-systemctl}
MAX_COUNTER=32767   # Radiator ignores the usage counter's top bit

# Settings, from the settings file
ADDRESSES='' SECRET='' PORT=1812 INTERVAL=5 TIMEOUT=3 FALL=3 RISE=2
TACACS_KEY='' TACACS_PORT=49 RENEW_DAYS=365
ETCD_ENDPOINTS='' ETCD_CACERT='' ETCD_CERT='' ETCD_KEY=''
ADDR4=() ADDR6=()   # the anycast addresses, checked and written the way ip shows them
# The check's key, from the key file
K_USER='' K_PIN='' K_PUBLIC='' K_PRIVATE='' K_AES='' K_MADE=''
# The TACACS+ login's service account, from the tacacs file
T_USER='' T_PASSWORD=''

die()  { printf '%s: error: %s\n' "$PROG" "$*" >&2; exit 3; }
log()  { printf '%s\n' "$*"; }

usage() {
    cat <<EOF
Usage: $PROG [-c FILE] COMMAND

Commands:
  enroll         Make a new key for the check, and print it as CSV for
                 'yubikey-db.sh import --replace -' (stop the check first)
  enroll-tacacs  Make a new password for the TACACS+ login's service
                 account, svc.anycast-HOSTNAME, and print it for
                 'yubikey-db.sh service add' (stop the check first)
  check          Log in once and print the result (not while the check
                 runs)
  renew          Renew the key now, as the running check does every
                 RENEW_DAYS days (not while the check runs)
  run            Run the check (yubikey-anycast.service does this)
  status         Show whether the addresses are on lo, and the last check;
                 exits 0 only while they are
  withdraw       Remove the addresses from lo
  maintenance on|off [--cluster]
                 Shut BGP down on this server (on), or open it again
                 (off), now and after a restart; with --cluster, on every
                 server, through etcd. BGP stays shut down while either
                 is on
  maintenance status
                 Print one line: "off", or "on: " and why, with since when

Options:
  -c FILE   The settings (default $CONF)
  -h        Show this help
  -V        Show the version

Example:
  sudo systemctl stop yubikey-anycast
  sudo $PROG enroll | ./yubikey-db.sh -b pg import --replace -
  sudo $PROG enroll-tacacs | ./yubikey-db.sh -b pg service add svc.anycast-\$(hostname -s)
  sudo $PROG check
  sudo systemctl start yubikey-anycast
EOF
}

# --------------------------------------------------------------------------
# Settings and key
# --------------------------------------------------------------------------

# read_pairs FILE CALLBACK: call CALLBACK NAME VALUE LINE for each NAME=value
# line of FILE. Blank lines and lines starting with # are skipped; a value may
# be in single or double quotes. The file is never run as shell code.
read_pairs() {
    local file=$1 callback=$2 line n=0 name value
    while IFS= read -r line || [[ -n $line ]]; do
        n=$((n + 1))
        [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
        [[ $line =~ ^[[:space:]]*([A-Za-z_]+)[[:space:]]*=(.*)$ ]] || die "$file line $n: expected NAME=value"
        name=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
        value=${value#"${value%%[![:space:]]*}"} value=${value%"${value##*[![:space:]]}"}
        if [[ $value =~ ^\"(.*)\"$ || $value =~ ^\'(.*)\'$ ]]; then value=${BASH_REMATCH[1]}; fi
        "$callback" "$name" "$value" "$n"
    done <"$file"
}

conf_pair() {
    case $1 in
        ADDRESSES|SECRET|PORT|INTERVAL|TIMEOUT|FALL|RISE|TACACS_KEY|TACACS_PORT|RENEW_DAYS|\
        ETCD_ENDPOINTS|ETCD_CACERT|ETCD_CERT|ETCD_KEY) printf -v "$1" '%s' "$2" ;;
        *) die "$CONF line $3: unknown setting '$1'" ;;
    esac
}

# number NAME MIN MAX: check the setting NAME.
number() {
    local v=${!1}
    if ! [[ $v =~ ^[0-9]{1,5}$ ]] || ((10#$v < $2 || 10#$v > $3)); then
        die "$CONF: $1 must be a number from $2 to $3"
    fi
    printf -v "$1" '%d' "$((10#$v))"
}

load_conf() {
    [[ -f $CONF && -r $CONF ]] || die "cannot read $CONF"
    read_pairs "$CONF" conf_pair
    [[ -n $ADDRESSES ]] || die "$CONF: ADDRESSES is not set"
    [[ -n $SECRET ]] || die "$CONF: SECRET is not set"
    number PORT 1 65535
    number INTERVAL 1 3600
    number TIMEOUT 1 60
    ((TIMEOUT <= INTERVAL)) || die "$CONF: TIMEOUT must not be longer than INTERVAL"
    number FALL 1 100
    number RISE 1 100
    number TACACS_PORT 1 65535
    number RENEW_DAYS 0 3650
    # Check each address, and write it the way ip and ss show it.
    local family addr
    # shellcheck disable=SC2086  # ADDRESSES is a list
    while read -r family addr; do
        case $family in
            4) ADDR4+=("$addr") ;;
            6) ADDR6+=("$addr") ;;
            *) die "$CONF: '$addr' in ADDRESSES is not an IPv4 or IPv6 address" ;;
        esac
    done < <(perl -MSocket=inet_pton,inet_ntop,AF_INET,AF_INET6 -e '
        for (@ARGV) {
            if (defined(my $p = inet_pton(AF_INET, $_)))         { print "4 ", inet_ntop(AF_INET, $p), "\n" }
            elsif (/:/ && defined($p = inet_pton(AF_INET6, $_))) { print "6 ", inet_ntop(AF_INET6, $p), "\n" }
            else                                                 { print "? $_\n" }
        }' -- $ADDRESSES)
    ((${#ADDR4[@]} + ${#ADDR6[@]} > 0)) || die "$CONF: ADDRESSES has no address"
    # etcd's client URLs, separated by spaces.
    local -a eps
    read -ra eps <<<"$ETCD_ENDPOINTS"
    for addr in "${eps[@]}"; do
        [[ $addr =~ ^https?://[^,]+$ ]] || die "$CONF: '$addr' in ETCD_ENDPOINTS is not an http:// or https:// URL"
    done
    ETCD_ENDPOINTS=${eps[*]}
}

key_pair() {
    case $1 in
        user)       K_USER=$2 ;;
        pin)        K_PIN=$2 ;;
        public_id)  K_PUBLIC=$2 ;;
        private_id) K_PRIVATE=$2 ;;
        aes_key)    K_AES=$2 ;;
        made)       K_MADE=$2 ;;
        *) die "$STATE_DIR/key line $3: unknown name '$1'" ;;
    esac
}

load_key() {
    [[ -f $STATE_DIR/key ]] || die "no key in $STATE_DIR/key: run '$PROG enroll' first"
    read_pairs "$STATE_DIR/key" key_pair
    [[ $K_USER =~ ^anycast-[a-z0-9-]+$ && $K_PIN =~ ^[A-Za-z0-9]{8,}$ \
       && $K_PUBLIC =~ ^[cbdefghijklnrtuv]{12}$ && $K_PRIVATE =~ ^[0-9a-f]{12}$ \
       && $K_AES =~ ^[0-9a-f]{32}$ && $K_MADE =~ ^[0-9]{0,12}$ ]] || die "$STATE_DIR/key is damaged: run '$PROG enroll' again"
    # A key made before 1.10.0 has no made= line: it was made when its file
    # was written.
    [[ -n $K_MADE ]] || K_MADE=$(stat -c %Y "$STATE_DIR/key") || die "cannot read $STATE_DIR/key"
}

# write_key FILE PRIVATE_ID AES_KEY MADE: write a key with K_USER, K_PIN and
# K_PUBLIC to FILE, flushed to disk.
write_key() {
    if ! { printf '%s\n' "user=$K_USER" "pin=$K_PIN" "public_id=$K_PUBLIC" "private_id=$2" "aes_key=$3" "made=$4" \
               >"$1.new" && sync "$1.new" && mv -f "$1.new" "$1" && sync "$STATE_DIR"; }; then
        die "cannot write $1"
    fi
}

tacacs_pair() {
    case $1 in
        user)     T_USER=$2 ;;
        password) T_PASSWORD=$2 ;;
        *) die "$STATE_DIR/tacacs line $3: unknown name '$1'" ;;
    esac
}

# load_tacacs: with TACACS_KEY set, read the TACACS+ login's account.
load_tacacs() {
    [[ -n $TACACS_KEY ]] || return 0
    [[ -f $STATE_DIR/tacacs ]] || die "no $STATE_DIR/tacacs (TACACS_KEY is set): run '$PROG enroll-tacacs' first"
    read_pairs "$STATE_DIR/tacacs" tacacs_pair
    [[ $T_USER =~ ^svc\.anycast-[a-z0-9-]+$ && $T_PASSWORD =~ ^[[:graph:]]{12,}$ ]] \
        || die "$STATE_DIR/tacacs is damaged: run '$PROG enroll-tacacs' again"
}

# read_counter: set COUNTER to the last usage counter used, from its file.
COUNTER=0
read_counter() {
    [[ -f $STATE_DIR/counter ]] || die "no $STATE_DIR/counter: run '$PROG enroll' first"
    COUNTER=$(<"$STATE_DIR/counter")
    [[ $COUNTER =~ ^[0-9]{1,5}$ ]] || die "$STATE_DIR/counter is damaged: run '$PROG enroll' again"
    COUNTER=$((10#$COUNTER))
}

# save_counter N: write the usage counter, and flush it to disk before it is
# used, so that no OTP is made twice even after a power loss.
save_counter() {
    if ! { printf '%d\n' "$1" >"$STATE_DIR/counter.new" && sync "$STATE_DIR/counter.new" \
           && mv -f "$STATE_DIR/counter.new" "$STATE_DIR/counter" && sync "$STATE_DIR"; }; then
        die "cannot write $STATE_DIR/counter"
    fi
}

# lock: hold the lock on the check's files until this script ends, or fail.
lock() {
    install -d -m 0700 "$STATE_DIR" || die "cannot create $STATE_DIR"
    exec 9>>"$STATE_DIR/lock" || die "cannot open $STATE_DIR/lock"
    flock -n 9 || die "the check is running (systemctl stop yubikey-anycast first)"
}

# running: whether 'run' holds the lock.
running() { [[ -f $STATE_DIR/lock ]] && ! flock -n "$STATE_DIR/lock" true 2>/dev/null; }

# --------------------------------------------------------------------------
# The addresses on lo
# --------------------------------------------------------------------------

# The anycast addresses that are on lo now.
on_lo() {
    local have a
    have=" $("$IP" -o addr show dev lo 2>/dev/null | awk '{print $4}' | tr '\n' ' ') "
    for a in "${ADDR4[@]}"; do [[ $have == *" $a/32 "* ]] && printf '%s\n' "$a"; done
    for a in "${ADDR6[@]}"; do [[ $have == *" $a/128 "* ]] && printf '%s\n' "$a"; done
    return 0
}

# put_on_lo / take_off_lo: add or remove the addresses that are missing or
# still there. Prints an error for each that fails.
put_on_lo() {
    local have a
    have=" $(on_lo | tr '\n' ' ') "
    for a in "${ADDR4[@]}"; do
        [[ $have == *" $a "* ]] || "$IP" -4 addr add "$a/32" dev lo || log "error: cannot add $a to lo"
    done
    for a in "${ADDR6[@]}"; do
        [[ $have == *" $a "* ]] || "$IP" -6 addr add "$a/128" dev lo nodad || log "error: cannot add $a to lo"
    done
}
take_off_lo() { take_off < <(on_lo); }
# take_off: remove the addresses on standard input.
take_off() {
    local a
    while read -r a; do
        if [[ $a == *:* ]]; then "$IP" -6 addr del "$a/128" dev lo; else "$IP" -4 addr del "$a/32" dev lo; fi \
            || log "error: cannot remove $a from lo"
    done
}

# lifetime SECONDS|forever: how long the kernel keeps the anycast addresses
# that are on lo.
lifetime() {
    local a rc=0
    while read -r a; do
        if [[ $a == *:* ]]; then
            "$IP" -6 addr change "$a/128" dev lo valid_lft "$1" preferred_lft "$1" || rc=1
        else
            "$IP" -4 addr change "$a/32" dev lo valid_lft "$1" preferred_lft "$1" || rc=1
        fi
    done < <(on_lo)
    return "$rc"
}

# The addresses on lo that a check kept for a restart: those with a lifetime
# (nothing else gives one to an address on lo).
kept_on_lo() {
    "$IP" -o addr show dev lo 2>/dev/null | awk '
        $4 ~ /^[0-9.]+\/32$|:.*\/128$/ {
            for (i = 5; i < NF; i++) if ($i == "valid_lft" && $(i + 1) != "forever") { sub(/\/.*/, "", $4); print $4; next }
        }'
}

# restarting: whether systemd is restarting the check, and not Radiator or
# FRR with it: the new check starts after them, and until then a stop could
# not take the addresses off. No when systemctl fails, or doesn't answer
# within 2 s. systemd stops the service with a TERM to each of its processes,
# and while it still does, also to the systemctl that the stop has started
# (status 143): ask again. Once systemd answers, it has sent them all.
restarting() {
    local jobs unit type rc=1 tries=10
    until jobs=$(timeout -k 1 2 "$SYSTEMCTL" list-jobs --no-legend yubikey-anycast.service radiator.service frr.service 2>/dev/null); do
        if [[ $? != 143 ]] || ((--tries == 0)); then return 1; fi
    done
    while read -r _ unit type _; do
        case $unit in
            yubikey-anycast.service) [[ $type == restart ]] || return 1; rc=0 ;;
            radiator.service | frr.service) return 1 ;;
        esac
    done <<<"$jobs"
    return "$rc"
}

# not_listening u|t PORT: the anycast addresses Radiator doesn't listen on,
# over UDP (u) or TCP (t), at PORT.
not_listening() {
    local have a
    have=" $("$SS" "-Hl${1}n" 2>/dev/null | awk '{print $4}' | tr '\n' ' ') "
    for a in "${ADDR4[@]}"; do [[ $have == *" $a:$2 "* ]] || printf '%s\n' "$a"; done
    for a in "${ADDR6[@]}"; do [[ $have == *" [$a]:$2 "* ]] || printf '%s\n' "$a"; done
    return 0
}

# --------------------------------------------------------------------------
# One login
# --------------------------------------------------------------------------

# The login, in Perl: makes the OTP, sends an Access-Request to Radiator on
# 127.0.0.1, and prints one line: "ACCEPT in N ms", "REJECT in N ms: REASON",
# "NO REPLY within N s" or "NO REPLY: ERROR". Its input, on standard input
# (never on a command line), is NAME=value lines.
# shellcheck disable=SC2016  # Perl code, not shell
LOGIN_PL='
use strict;
use warnings;
use Socket qw(PF_INET SOCK_DGRAM inet_aton pack_sockaddr_in);
use Digest::MD5 qw(md5);
use Time::HiRes qw(time);

# Bytes in and on the wire, whatever PERL_UNICODE or PERL5OPT say.
binmode STDIN;
my %a;
while (<STDIN>) { chomp; my ($k, $v) = split /=/, $_, 2; $a{$k} = $v }
eval { require Crypt::Rijndael; 1 }
    or do { print "ERROR: the Perl module Crypt::Rijndael is missing (libcrypt-rijndael-perl)\n"; exit };
open my $ur, "<:raw", "/dev/urandom" or die "/dev/urandom: $!\n";
read($ur, my $rnd, 22) == 22 or die "/dev/urandom: short read\n";

# The OTP, as a YubiKey makes it: private ID, usage counter, timestamp
# (3 bytes), session counter, random (2 bytes), CRC-16; AES-encrypted, in
# modhex, after the public ID.
my $token = pack("H12 v a3 C a2", $a{private_id}, $a{counter}, substr($rnd, 0, 3),
                 $a{session}, substr($rnd, 3, 2));
my $crc = 0xffff;
for my $b (unpack "C*", $token) {
    $crc ^= $b;
    for (1 .. 8) { my $lsb = $crc & 1; $crc >>= 1; $crc ^= 0x8408 if $lsb }
}
$token .= pack("v", ~$crc & 0xffff);
my $aes = Crypt::Rijndael->new(pack("H32", $a{aes_key}), Crypt::Rijndael::MODE_ECB());
(my $otp = unpack("H*", $aes->encrypt($token))) =~ tr/0-9a-f/cbdefghijklnrtuv/;
my $password = "$a{pin}:$a{public_id}$otp";

# The Access-Request (RFC 2865), with a Message-Authenticator (RFC 3579)
# first.
sub attr { pack("C C", $_[0], 2 + length $_[1]) . $_[1] }
sub hmac_md5 {
    my ($k, $m) = @_;
    $k = md5($k) if length $k > 64;
    $k .= "\0" x (64 - length $k);
    md5(($k ^ ("\x5c" x 64)) . md5(($k ^ ("\x36" x 64)) . $m));
}
my $id = ord substr($rnd, 5, 1);
my $auth = substr($rnd, 6, 16);
my $pw = $password . ("\0" x ((16 - length($password) % 16) % 16));
my ($hidden, $prev) = ("", $auth);
for (my $i = 0; $i < length $pw; $i += 16) {
    $prev = substr($pw, $i, 16) ^ md5($a{secret} . $prev);
    $hidden .= $prev;
}
my $attrs = attr(80, "\0" x 16) . attr(1, $a{user}) . attr(2, $hidden)
          . attr(4, inet_aton("127.0.0.1")) . attr(32, "yubikey-anycast");
my $req = pack("C C n", 1, $id, 20 + length $attrs) . $auth . $attrs;
substr($req, 22, 16) = hmac_md5($a{secret}, $req);

socket(my $s, PF_INET, SOCK_DGRAM, 0) or die "socket: $!\n";
binmode $s;
connect($s, pack_sockaddr_in($a{port}, inet_aton("127.0.0.1"))) or die "connect: $!\n";
my $start = time;
send($s, $req, 0) or do { print "NO REPLY: $!\n"; exit };
my $rin = "";
vec($rin, fileno $s, 1) = 1;
while ((my $left = $start + $a{timeout} - time) > 0) {
    select(my $rout = $rin, undef, undef, $left) > 0 or last;
    # Nothing listening on the port: "Connection refused".
    defined recv($s, my $rep, 4096, 0) or do { print "NO REPLY: $!\n"; exit };
    next if length $rep < 20;
    my ($code, $rid, $len) = unpack "C C n", $rep;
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
    if    ($code == 2) { print "ACCEPT in $ms ms\n" }
    elsif ($code == 3) { print "REJECT in $ms ms", (@msg ? ": " . join(" ", @msg) : ""), "\n" }
    else               { print "UNEXPECTED REPLY (code $code) in $ms ms\n" }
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
use IO::Socket::INET;
use Digest::MD5 qw(md5);
use Time::HiRes qw(time);

# Bytes in, whatever PERL_UNICODE or PERL5OPT say.
binmode STDIN;
my %a;
while (<STDIN>) { chomp; my ($k, $v) = split /=/, $_, 2; $a{$k} = $v }
open my $ur, "<:raw", "/dev/urandom" or die "/dev/urandom: $!\n";
my $start = time;
my $deadline = $start + $a{timeout};
my ($port, $rem) = ("yubikey-anycast", "127.0.0.1");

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
    my $s = IO::Socket::INET->new(PeerAddr => "127.0.0.1", PeerPort => $a{port}, Proto => "tcp",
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

# attempt COUNTER SESSION: one login with that OTP, and with TACACS_KEY set,
# the TACACS+ login at the same time; then, for each one that passed, check
# that Radiator listens on the anycast addresses. Sets RESULT, one line for
# both ("ACCEPT in 12 ms; TACACS+ PASS in 9 ms"), RADIUS_RESULT, and GOOD,
# 1 when both passed.
RESULT='' RADIUS_RESULT='' GOOD=0
attempt() {
    local out tacacs='' fd missing
    if [[ -n $TACACS_KEY ]]; then
        exec {fd}< <(printf '%s\n' "key=$TACACS_KEY" "port=$TACACS_PORT" "timeout=$TIMEOUT" \
                         "user=$T_USER" "password=$T_PASSWORD" | perl -e "$TACACS_PL" 2>&1)
    fi
    out=$(printf '%s\n' "secret=$SECRET" "port=$PORT" "timeout=$TIMEOUT" "user=$K_USER" \
              "pin=$K_PIN" "public_id=$K_PUBLIC" "private_id=$K_PRIVATE" "aes_key=$K_AES" \
              "counter=$1" "session=$2" | perl -e "$LOGIN_PL" 2>&1)
    out=${out:-ERROR: no result}
    out=${out%%$'\n'*}
    GOOD=0
    if [[ $out == ACCEPT* ]]; then
        missing=$(not_listening u "$PORT" | paste -sd' ')
        if [[ -n $missing ]]; then out="$out, but Radiator does not listen on $missing port $PORT"; else GOOD=1; fi
    fi
    RADIUS_RESULT=$out
    if [[ -n $TACACS_KEY ]]; then
        tacacs=$(cat <&"$fd")
        exec {fd}<&-
        tacacs=${tacacs:-ERROR: no result}
        tacacs=${tacacs%%$'\n'*}
        if [[ $tacacs == PASS* ]]; then
            missing=$(not_listening t "$TACACS_PORT" | paste -sd' ')
            [[ -z $missing ]] || tacacs="$tacacs, but Radiator does not listen on $missing TCP port $TACACS_PORT"
        fi
        [[ $tacacs == PASS* && $tacacs != *", but "* ]] || GOOD=0
        out="$out; TACACS+ $tacacs"
    fi
    RESULT=$out
}

# otps_left COUNTER SESSION: how many OTPs this key has left after that one.
otps_left() { echo $(((MAX_COUNTER - $1) * 256 + 255 - $2)); }

days() { echo $(($1 * INTERVAL / 86400)); }

# --------------------------------------------------------------------------
# Renewing the key
# --------------------------------------------------------------------------

# The clause with Radiator's database login: yubikey-cluster.conf when
# partition mode is set up (yubikey.conf is then a link to it, or to the
# copy's clause), else yubikey.conf.
radiator_clause() {
    if [[ -f $CONF_D/yubikey-cluster.conf ]]; then
        printf '%s\n' "$CONF_D/yubikey-cluster.conf"
    else
        printf '%s\n' "$CONF_D/yubikey.conf"
    fi
}

partition_mode() { [[ $(readlink "$CONF_D/yubikey.conf" 2>/dev/null) == yubikey-partition.conf ]]; }

# db_query SQL: run SQL in Radiator's database, logged in as Radiator is
# (the DBSource, DBUsername and DBAuth of its clause), and print the answer,
# or the first line of the error. Returns 1 when it failed (try again
# later), 2 when it can't work here. The password goes through a password
# file, never a command line. HOME is RUN_DIR: in yubikey-anycast.service,
# root's home can't be read (ProtectHome, and no CAP_DAC_OVERRIDE), and
# libpq refuses to connect over TLS when it can't tell whether
# ~/.postgresql/postgresql.crt exists.
db_query() {
    local file dsn user pass conninfo pf out rc
    file=$(radiator_clause)
    [[ -r $file ]] || { echo "cannot read $file"; return 2; }
    dsn=$(sed -n 's/^[[:space:]]*DBSource[[:space:]]\{1,\}\([^[:space:]]*\).*/\1/p' "$file" | head -1)
    [[ $dsn == dbi:Pg:* ]] || { echo "Radiator's database (DBSource in $file) isn't PostgreSQL"; return 2; }
    command -v "$PSQL" >/dev/null || { echo "psql is missing (sudo apt install postgresql-client)"; return 2; }
    user=$(sed -n 's/^[[:space:]]*DBUsername[[:space:]]\{1,\}\([^[:space:]]*\).*/\1/p' "$file" | head -1)
    pass=$(sed -n 's/^[[:space:]]*DBAuth[[:space:]]\{1,\}\(.*[^[:space:]]\)[[:space:]]*$/\1/p' "$file" | head -1)
    conninfo=${dsn#dbi:Pg:}
    conninfo=${conninfo//;/ }
    [[ -n $user ]] && conninfo+=" user=$user"
    mkdir -p "$RUN_DIR" || { echo "cannot create $RUN_DIR"; return 2; }
    pf=$RUN_DIR/pgpass
    pass=${pass//\\/\\\\}
    printf '*:*:*:*:%s\n' "${pass//:/\\:}" >"$pf" || { echo "cannot write $pf"; return 2; }
    out=$(HOME=$RUN_DIR PGPASSFILE=$pf PGAPPNAME=$PROG PGOPTIONS='-c statement_timeout=10s' "$PSQL" -X -q -At \
              -v ON_ERROR_STOP=1 -v VERBOSITY=terse -d "$conninfo" -c "$1" 2>&1)
    rc=$?
    rm -f "$pf"
    printf '%s\n' "${out%%$'\n'*}"
    return $((rc ? 1 : 0))
}

# renew: give the key a new private ID and AES key, in the database (with
# anycast_renew, which keeps the user, PIN and public ID, and starts the
# counters again) and then in the key file, and start the counter file
# again. Until the database has it, the new key waits in key.next: a renewal
# whose answer was lost is finished with the same values, which
# anycast_renew accepts again. Sets MSG; returns 0 when renewed, 1 when it
# failed (try again later), 2 when it can't work here.
MSG=''
renew() {
    local priv='' aes='' made='' out rc
    if partition_mode; then
        MSG="this server is in partition mode (Radiator uses the copy)"
        return 1
    fi
    if [[ -f $STATE_DIR/key.next ]]; then
        priv=$(sed -n 's/^private_id=\([0-9a-f]\{12\}\)$/\1/p' "$STATE_DIR/key.next")
        aes=$(sed -n 's/^aes_key=\([0-9a-f]\{32\}\)$/\1/p' "$STATE_DIR/key.next")
        made=$(sed -n 's/^made=\([0-9]\{1,12\}\)$/\1/p' "$STATE_DIR/key.next")
    fi
    if [[ -z $priv || -z $aes || -z $made ]]; then
        read -r priv aes < <(perl -e 'open my $u, "<:raw", "/dev/urandom" or die; read($u, my $b, 22) == 22 or die;
                                      my $h = unpack "H*", $b; print substr($h, 0, 12), " ", substr($h, 12), "\n"')
        [[ $priv =~ ^[0-9a-f]{12}$ && $aes =~ ^[0-9a-f]{32}$ ]] || { MSG="cannot make a key"; return 1; }
        made=$(date +%s)
        write_key "$STATE_DIR/key.next" "$priv" "$aes" "$made"
    fi
    out=$(db_query "SELECT anycast_renew('$K_PUBLIC', '$K_PRIVATE', '$priv', '$aes')")
    rc=$?
    if ((rc == 2)); then
        rm -f "$STATE_DIR/key.next"
        MSG=$out
        return 2
    elif ((rc)); then
        if [[ $out == *"function anycast_renew"*"does not exist"* ]]; then
            out="the database has no function anycast_renew: run 'yubikey-db.sh -b pg init' (once)"
        fi
        MSG=$out
        return 1
    fi
    case $out in
        t) ;;
        f) rm -f "$STATE_DIR/key.next"
           MSG="the database has no key for $K_USER with public ID $K_PUBLIC and this key file's private ID (was it replaced with 'enroll'?)"
           return 1 ;;
        *) MSG="unexpected answer from the database: $out"
           return 1 ;;
    esac
    # The database has the new key: start its counter again, then use it.
    save_counter 0
    { mv -f "$STATE_DIR/key.next" "$STATE_DIR/key" && sync "$STATE_DIR"; } || die "cannot write $STATE_DIR/key"
    K_PRIVATE=$priv K_AES=$aes K_MADE=$made
    MSG="renewed the key of $K_USER (public ID $K_PUBLIC): a new private ID and AES key"
    return 0
}

# renew_at LEFT: when the key is due for renewal, with LEFT OTPs left:
# RENEW_DAYS after it was made, or sooner, when only 30 days of OTPs are
# left.
renew_at() {
    local at=$((K_MADE + RENEW_DAYS * 86400)) soon
    soon=$(($(date +%s) + $1 * INTERVAL - 30 * 86400))
    echo $((soon < at ? soon : at))
}

# renewal LEFT: what the check will do about renewing the key.
renewal() {
    if [[ -f $STATE_DIR/key.next ]]; then
        echo "a renewal isn't finished (it will be, or run 'renew')"
    elif ((RENEW_DAYS == 0)); then
        echo "no automatic renewal (RENEW_DAYS=0)"
    else
        echo "next renewal on $(date -d "@$(renew_at "$1")" +%F)"
    fi
}

# --------------------------------------------------------------------------
# Maintenance: BGP shut down on purpose
# --------------------------------------------------------------------------

MAINT_KEY=/radiator-yubikey/maintenance   # the cluster's maintenance, in etcd
# Why a change of the key fails: the turn-key anycast.conf names only this
# server's member.
ETCD_HELP="it needs an etcd member in ETCD_ENDPOINTS that answers, and two of the three members up; or run it on another server"

# when TIME: a time (seconds since 1970) as 'status' shows it.
when() { date -d "@$1" '+%F %T %Z'; }

# local_since: since when this server's maintenance is on (seconds since
# 1970); nothing when it is off.
local_since() {
    local s
    [[ -f $STATE_DIR/maintenance ]] || return 0
    s=$(sed -n 's/^since=\([0-9]\{1,12\}\)$/\1/p' "$STATE_DIR/maintenance" 2>/dev/null)
    [[ -n $s ]] || s=$(stat -c %Y "$STATE_DIR/maintenance" 2>/dev/null) || s=0
    printf '%s\n' "$s"
}

# etcd_ ARGS...: etcdctl ARGS, at ETCD_ENDPOINTS, with the settings' TLS
# files.
etcd_() {
    local -a tls=()
    [[ -n $ETCD_CACERT ]] && tls+=(--cacert "$ETCD_CACERT")
    [[ -n $ETCD_CERT ]] && tls+=(--cert "$ETCD_CERT")
    [[ -n $ETCD_KEY ]] && tls+=(--key "$ETCD_KEY")
    "$ETCDCTL" --endpoints "${ETCD_ENDPOINTS// /,}" "${tls[@]}" --dial-timeout 2s --command-timeout 3s "$@"
}

# etcd_error OUTPUT: etcdctl's error, from the last line of its output.
etcd_error() {
    local e=${1##*$'\n'}
    e=${e#Error: }
    printf '%s\n' "${e:-no answer}"
}

# The cluster's maintenance: CLUSTER (on or off), C_SINCE and C_HOST (from
# the key's value, "TIME HOST"), C_ERR (why etcd didn't answer).
CLUSTER=off C_SINCE='' C_HOST='' C_ERR=''

# cluster_set VALUE: CLUSTER, C_SINCE and C_HOST from the key's value (none:
# off).
cluster_set() {
    CLUSTER=off C_SINCE='' C_HOST=''
    [[ -n $1 ]] || return 0
    CLUSTER=on
    if [[ $1 =~ ^([0-9]{1,12})\ ([A-Za-z0-9.-]+)$ ]]; then C_SINCE=${BASH_REMATCH[1]} C_HOST=${BASH_REMATCH[2]}; fi
}

# cluster_save VALUE: keep the key's value, as last read, in STATE_DIR/cluster.
cluster_save() {
    [[ -f $STATE_DIR/cluster && $(<"$STATE_DIR/cluster") == "$1" ]] && return 0
    { printf '%s\n' "$1" >"$STATE_DIR/cluster.new" && mv -f "$STATE_DIR/cluster.new" "$STATE_DIR/cluster"; } 2>/dev/null \
        || log "error: cannot write $STATE_DIR/cluster"
}

# cluster_cached: the cluster's maintenance as last read (off if never).
cluster_cached() {
    local v=''
    [[ -f $STATE_DIR/cluster ]] && v=$(<"$STATE_DIR/cluster")
    cluster_set "$v"
}

# cluster_read [--no-save]: the cluster's maintenance, from etcd, with a
# serializable read: a member answers from its own data, without quorum.
# Saves it (see cluster_save), unless --no-save. Returns 1, with C_ERR, when
# etcd doesn't answer, and leaves CLUSTER as it was. Without ETCD_ENDPOINTS:
# off.
cluster_read() {
    local out rc
    C_ERR=''
    if [[ -z $ETCD_ENDPOINTS ]]; then cluster_set ''; return 0; fi
    if ! command -v "$ETCDCTL" >/dev/null; then
        C_ERR="etcdctl is missing (sudo apt install etcd-client)"
        return 1
    fi
    # The value from standard output only, its lines marked with '=':
    # etcdctl may log a warning on standard error, and still read.
    out=$({ etcd_ get --consistency=s --print-value-only "$MAINT_KEY" | sed 's/^/=/'; exit "${PIPESTATUS[0]}"; } 2>&1)
    rc=$?
    if ((rc)); then
        C_ERR=$(etcd_error "$(grep -v '^=' <<<"$out")")
        return 1
    fi
    out=$(sed -n 's/^=//p' <<<"$out")
    cluster_set "$out"
    [[ ${1-} == --no-save ]] || cluster_save "$out"
}

# maint_why: M_WHY, why BGP is to be shut down: "this server", "the
# cluster", "this server and the cluster", or nothing (open).
M_WHY=''
maint_why() {
    M_WHY=''
    [[ -f $STATE_DIR/maintenance ]] && M_WHY="this server"
    [[ $CLUSTER == on ]] && M_WHY+="${M_WHY:+ and }the cluster"
    return 0
}

# maint_line: the maintenance in one line: "off", or "on: " and why, with
# since when.
maint_line() {
    local s line=''
    s=$(local_since)
    [[ -n $s ]] && line="this server since $(when "$s")"
    if [[ $CLUSTER == on ]]; then
        line+="${line:+; }the cluster"
        if [[ -n $C_SINCE ]]; then line+=" since $(when "$C_SINCE") (set on $C_HOST)"; fi
    fi
    line=${line:+on: $line}
    line=${line:-off}
    if [[ -n $C_ERR ]]; then line+=" (etcd: $C_ERR; the cluster's flag as last read)"; fi
    printf '%s\n' "$line"
}

# bgp_state: in FRR's configuration, on standard input, the first 'router
# bgp ASN' (not a VRF's): "none" when there is none, "shut" when it has
# 'bgp shutdown', else "open". Its block ends at the next line that starts
# in the first column, but not at a comment ('!'), as in FRR.
bgp_state() {
    awk '/^router bgp [0-9.]+[[:space:]]*$/ { if (!seen) b = 1; seen = 1; next }
         b && /^[^[:space:]!]/ { b = 0 }
         b && /^[[:space:]]+bgp shutdown([[:space:]]|$)/ { shut = 1 }
         END { print (!seen ? "none" : shut ? "shut" : "open") }'
}

# bgp_set on|off: FRR's configuration, from standard input, with BGP shut
# down (on: ' bgp shutdown' right after the first 'router bgp ASN') or open
# (off: no 'bgp shutdown' there). The rest stays as it is.
bgp_set() {
    awk -v on="$1" '
        /^router bgp [0-9.]+[[:space:]]*$/ && !seen { seen = 1; b = 1; print; if (on == "on") print " bgp shutdown"; next }
        b && /^[^[:space:]!]/ { b = 0 }
        b && /^[[:space:]]+bgp shutdown([[:space:]]|$)/ { next }
        { print }'
}

# frr_sync on|off: BGP shut down (on) or open (off): in FRR now, with
# vtysh, and in FRR_CONF, for FRR's next start. It changes only what
# differs. Sets FRR_DID, what it changed ("FRR", the file, or both), and
# FRR_NOTE, what it left as it is, and why. Returns 0 when BGP is as asked
# now, or will be when FRR starts; 1 when it could change neither (on
# only); 2 when a change failed.
FRR_DID='' FRR_NOTE=''
frr_sync() {
    local want=shut cmd='bgp shutdown' verb='shut BGP down' cfg have asn out new conf_note='' run_note='' did=()
    if [[ $1 == off ]]; then want=open cmd='no bgp shutdown' verb='open BGP'; fi
    FRR_DID='' FRR_NOTE=''
    # The file, for FRR's next start: only the one line changes.
    if [[ ! -e $FRR_CONF ]]; then
        conf_note="no $FRR_CONF"
    elif ! have=$(bgp_state 2>/dev/null <"$FRR_CONF"); then
        FRR_NOTE="cannot read $FRR_CONF"
        return 2
    elif [[ $have == none ]]; then
        conf_note="no 'router bgp' in $FRR_CONF"
    elif [[ $have != "$want" ]]; then
        # (The name in a variable: lintian takes a dot in chown's argument
        # for its old form, USER.GROUP.)
        new=$FRR_CONF.yubikey-anycast
        if ! { bgp_set "$1" <"$FRR_CONF" >"$new" && chmod --reference="$FRR_CONF" "$new" \
               && chown --reference="$FRR_CONF" "$new" && sync "$new" && mv -f "$new" "$FRR_CONF"; } 2>/dev/null; then
            # (No fixed folder: the tests name another. The guard and the
            # fixed ending stand in for it.)
            rm -f "${FRR_CONF:?}.yubikey-anycast"
            FRR_NOTE="cannot write $FRR_CONF"
            return 2
        fi
        did+=("$FRR_CONF")
    fi
    # FRR now.
    if ! command -v "$VTYSH" >/dev/null; then
        run_note="no vtysh (FRR isn't installed)"
    elif ! cfg=$(timeout 10 "$VTYSH" -c 'show running-config' 2>&1); then
        run_note="FRR does not answer (${cfg##*$'\n'})"
    else
        have=$(bgp_state <<<"$cfg")
        if [[ $have == none ]]; then
            run_note="FRR runs no BGP"
        elif [[ $have != "$want" ]]; then
            asn=$(sed -n 's/^router bgp \([0-9.]*\)[[:space:]]*$/\1/p' <<<"$cfg" | head -1)
            out=$(timeout 10 "$VTYSH" -c 'configure terminal' -c "router bgp $asn" -c "$cmd" 2>&1)
            if ! cfg=$(timeout 10 "$VTYSH" -c 'show running-config' 2>&1) || [[ $(bgp_state <<<"$cfg") != "$want" ]]; then
                FRR_DID=${did[*]-}
                FRR_NOTE="vtysh did not $verb: ${out:-no answer}"
                return 2
            fi
            did=(FRR "${did[@]}")
        fi
    fi
    FRR_DID=${did[*]}
    FRR_DID=${FRR_DID// /, }
    [[ $want == shut ]] || return 0
    if [[ -n $conf_note && -n $run_note ]]; then
        FRR_NOTE="$conf_note, and $run_note"
        return 1
    elif [[ -n $run_note ]]; then
        FRR_NOTE="$run_note: it starts with BGP shut down ($FRR_CONF)"
    elif [[ -n $conf_note ]]; then
        FRR_NOTE="$conf_note: a restart of FRR would open BGP"
    fi
    return 0
}

# frr_lock / frr_unlock: hold the lock on the flags and FRR's changes, or
# let it go. The running check and the maintenance command both change
# them: each reads the flags again once it holds the lock. frr_lock fails,
# with FRR_NOTE, after 10 s.
FRR_LOCK=''
frr_lock() {
    FRR_DID='' FRR_NOTE=''
    if ! exec {FRR_LOCK}>>"$STATE_DIR/frr.lock"; then FRR_NOTE="cannot open $STATE_DIR/frr.lock"; return 1; fi
    flock -w 10 "$FRR_LOCK" && return 0
    frr_unlock
    FRR_NOTE="another $PROG holds $STATE_DIR/frr.lock"
    return 1
}
frr_unlock() { exec {FRR_LOCK}>&-; }

# maint_step: the running check's part, before each check: BGP as the two
# flags say. It reads the cluster's flag from etcd, and checks FRR, every
# ETCD_EVERY checks (about 30 s), and this server's flag (a file) at every
# check. It changes FRR only where it differs, and logs each change, and
# each new problem once.
M_POLL=0 M_WANT='' M_MSG='' M_ERR='' ETCD_EVERY=6
maint_step() {
    local verify=0 want=off msg rc
    if ((M_POLL <= 0)); then M_POLL=$ETCD_EVERY verify=1; fi
    M_POLL=$((M_POLL - 1))
    maint_why
    [[ -n $M_WHY ]] && want=on
    [[ $want != "$M_WANT" ]] || ((verify)) || return 0
    # The flags again, under the lock: the maintenance command changes them,
    # and FRR, under it too. The cluster's: from etcd, or else as last read
    # by this check or the command (both save it).
    if frr_lock; then
        if [[ -z $ETCD_ENDPOINTS ]]; then
            cluster_set ''
        elif ! ((verify)); then
            cluster_cached
        elif cluster_read; then
            [[ -n $M_ERR ]] && log "etcd answers again: the cluster's maintenance is $CLUSTER"
            M_ERR=''
        else
            cluster_cached
            if [[ -z $M_ERR ]]; then
                M_ERR=$C_ERR
                log "cannot read the cluster's maintenance from etcd: $C_ERR; it stays $CLUSTER, as last read"
            fi
        fi
        maint_why
        want=off
        [[ -n $M_WHY ]] && want=on
        frr_sync "$want"
        rc=$?
        frr_unlock
    else
        rc=2
    fi
    if ((rc == 2)); then
        msg="cannot $([[ $want == on ]] && echo 'shut BGP down' || echo 'open BGP'): $FRR_NOTE"
    elif ((rc == 1)); then
        msg="BGP not shut down: $FRR_NOTE"
    elif [[ $want == on ]]; then
        msg="BGP shut down${FRR_NOTE:+; $FRR_NOTE}"
    else
        msg="BGP open"
    fi
    if [[ $want == on ]]; then msg="maintenance on ($M_WHY): $msg"; else msg="maintenance off: $msg"; fi
    # Logged when FRR differed from the flags, when the flags changed (but
    # not 'off' at the start, with nothing to change), or for a new problem.
    if [[ -n $FRR_DID ]] || { [[ $want != "$M_WANT" ]] && [[ -n $M_WANT || $want == on ]]; } \
       || { { ((rc)) || [[ -n $FRR_NOTE ]]; } && [[ $msg != "$M_MSG" ]]; }; then
        log "$msg${FRR_DID:+ (changed: $FRR_DID)}"
    fi
    M_WANT=$want M_MSG=$msg
}

# --------------------------------------------------------------------------
# Commands
# --------------------------------------------------------------------------

# short_host: this server's short name, in lower case, for the check's users.
short_host() {
    local host
    host=$(hostname -s 2>/dev/null) || die "cannot read the host name"
    host=${host,,}
    [[ $host =~ ^[a-z0-9-]+$ ]] || die "host name '$host' must be letters, digits and '-'"
    printf '%s\n' "$host"
}

cmd_enroll() {
    local host pub priv aes pin old
    lock
    host=$(short_host) || exit
    read -r pub priv aes pin < <(perl -e '
        open my $u, "<:raw", "/dev/urandom" or die; read($u, my $b, 40) == 40 or die;
        my $h = unpack "H*", $b;
        (my $pub = substr($h, 0, 10)) =~ tr/0-9a-f/cbdefghijklnrtuv/;
        my @c = ("A" .. "Z", "a" .. "z", 0 .. 9);
        print join(" ", "vv$pub", substr($h, 10, 12), substr($h, 22, 32),
                   join("", map { $c[$_ % 62] } unpack "C20", substr($b, 20, 20))), "\n"')
    [[ -n $pin ]] || die "cannot make a key"
    # A new key keeps the public ID, so that importing it replaces the old one.
    if [[ -f $STATE_DIR/key ]]; then
        old=$(sed -n 's/^public_id=\([cbdefghijklnrtuv]\{12\}\)$/\1/p' "$STATE_DIR/key")
        if [[ -n $old ]]; then pub=$old; fi
    fi
    K_USER=anycast-$host K_PIN=$pin K_PUBLIC=$pub
    write_key "$STATE_DIR/key" "$priv" "$aes" "$(date +%s)"
    rm -f "$STATE_DIR/key.next"
    save_counter 0
    printf 'username,public_id,private_id,aes_key,password,active\n'
    printf 'anycast-%s,%s,%s,%s,%s,1\n' "$host" "$pub" "$priv" "$aes" "$pin"
    printf '%s: a new key for anycast-%s is in %s/key; load it into the database with: yubikey-db.sh import --replace -\n' \
        "$PROG" "$host" "$STATE_DIR" >&2
}

# A new password for the TACACS+ login's service account: 32 letters and
# digits, kept in the tacacs file and printed once, for 'yubikey-db.sh
# service add' (or 'service password') to read from standard input.
cmd_enroll_tacacs() {
    local host pw
    lock
    host=$(short_host) || exit
    pw=$(perl -e '
        open my $u, "<:raw", "/dev/urandom" or die;
        my @c = ("A" .. "Z", "a" .. "z", 0 .. 9);
        my $pw = "";
        while (length $pw < 32) {
            read($u, my $b, 1) == 1 or die;
            $pw .= $c[ord($b) % 62] if ord($b) < 248;
        }
        print $pw') && [[ ${#pw} == 32 ]] || die "cannot make a password"
    if ! { printf '%s\n' "user=svc.anycast-$host" "password=$pw" >"$STATE_DIR/tacacs.new" \
           && sync "$STATE_DIR/tacacs.new" && mv -f "$STATE_DIR/tacacs.new" "$STATE_DIR/tacacs"; }; then
        die "cannot write $STATE_DIR/tacacs"
    fi
    printf '%s\n' "$pw"
    printf '%s: a new password for svc.anycast-%s is in %s/tacacs; load it into the database with: yubikey-db.sh service add svc.anycast-%s (or service password svc.anycast-%s)\n' \
        "$PROG" "$host" "$STATE_DIR" "$host" "$host" >&2
}

cmd_check() {
    local counter
    load_conf
    lock
    load_key
    load_tacacs
    read_counter
    counter=$((COUNTER + 1))
    ((counter <= MAX_COUNTER)) || die "this key has no OTPs left: run '$PROG enroll'"
    save_counter "$counter"
    if [[ -f $STATE_DIR/key.next ]]; then
        printf '%s: a renewal of the key isn'"'"'t finished: run '"'"'%s renew'"'"'\n' "$PROG" "$PROG" >&2
    fi
    attempt "$counter" 0
    printf '%s\n' "$RESULT"
    ((GOOD))
}

cmd_renew() {
    local rc
    load_conf
    lock
    load_key
    renew
    rc=$?
    if ((rc)); then
        printf '%s: cannot renew the key: %s\n' "$PROG" "$MSG" >&2
        ((rc == 1)) || exit 3
        return 1
    fi
    printf '%s; %s\n' "$MSG" "$(renewal "$(otps_left 1 0)")"
}

cmd_withdraw() {
    local gone
    # As the service's ExecStopPost, where systemd says how the check ended
    # (success: it stopped when asked): leave the addresses kept for a restart.
    if [[ ${SERVICE_RESULT-} == success ]] && restarting; then return 0; fi
    # Those kept for a restart first: load_conf ends this script when the
    # new settings are bad.
    gone=$(kept_on_lo | paste -sd' ')
    take_off < <(kept_on_lo)
    if [[ -n $gone ]]; then log "removed $gone from lo"; fi
    load_conf
    gone=$(on_lo | paste -sd' ')
    take_off_lo
    if [[ -n $gone ]]; then log "removed $gone from lo"; fi
}

# maint_apply on|off: after 'maintenance on' or 'off', BGP as the two flags
# say on this server, at once (the running check would within INTERVAL, or
# about 30 s for the cluster's flag), with the lock held. Says what it did;
# exits 3 when a change failed.
maint_apply() {
    local rc want=off ends="'maintenance off'"
    maint_why
    [[ -n $M_WHY ]] && want=on
    [[ $M_WHY == "the cluster" ]] && ends="'maintenance off --cluster'"
    frr_sync "$want"
    rc=$?
    if ((rc == 2)); then
        die "BGP: $FRR_NOTE"
    elif ((rc == 1)); then
        log "BGP: not shut down yet: $FRR_NOTE (the running check shuts it down when FRR runs BGP)"
    elif [[ $want == on && $1 == off ]]; then
        log "BGP: stays shut down while $M_WHY is in maintenance ($ends ends it)${FRR_DID:+; changed: $FRR_DID}"
    elif [[ $want == on ]]; then
        log "BGP: shut down ($M_WHY)${FRR_DID:+; changed: $FRR_DID}${FRR_NOTE:+; $FRR_NOTE}"
    else
        log "BGP: open${FRR_DID:+; changed: $FRR_DID}"
    fi
}

cmd_maintenance() {
    local what=${1-} cluster=0 s out now host
    case $what in
        on|off|status) shift ;;
        *) die "maintenance needs on, off or status (see '$PROG help')" ;;
    esac
    while [[ $# -gt 0 ]]; do
        case $1 in
            --cluster) cluster=1 ;;
            *) die "unknown argument '$1' (see '$PROG help')" ;;
        esac
        shift
    done
    [[ $what != status || $cluster == 0 ]] || die "'maintenance status' shows the cluster's too, without --cluster"
    load_conf
    if ((cluster)) && [[ -z $ETCD_ENDPOINTS ]]; then
        die "$CONF: ETCD_ENDPOINTS is not set: the cluster's maintenance needs etcd"
    fi
    # 'status' only reads: the health checks' service runs it where
    # /var/lib is read-only (yubikey-health.sh --root, through sudo).
    if [[ $what == status ]]; then
        cluster_cached
        cluster_read --no-save
        maint_line
        return 0
    fi
    install -d -m 0700 "$STATE_DIR" || die "cannot create $STATE_DIR"
    # Held until the end, so that the running check sees the new flag and
    # FRR changed together.
    frr_lock || die "$FRR_NOTE"
    cluster_cached
    now=$(date +%s)
    if ((cluster)); then
        if [[ $what == on ]]; then
            host=$(short_host) || exit
            if cluster_read && [[ $CLUSTER == on ]]; then
                log "maintenance was on already for the cluster${C_SINCE:+, since $(when "$C_SINCE") (set on $C_HOST)}"
            else
                out=$(etcd_ put "$MAINT_KEY" "$now $host" 2>&1) \
                    || die "cannot set the cluster's maintenance in etcd: $(etcd_error "$out") ($ETCD_HELP)"
                cluster_set "$now $host"
                cluster_save "$now $host"
                log "maintenance on for the cluster, since $(when "$now"): every server shuts BGP down within about 30 s"
            fi
        else
            out=$(etcd_ del "$MAINT_KEY" 2>&1) \
                || die "cannot end the cluster's maintenance in etcd: $(etcd_error "$out") ($ETCD_HELP)"
            cluster_set ''
            cluster_save ''
            if [[ $out == 0 ]]; then
                log "maintenance was off already for the cluster"
            else
                log "maintenance off for the cluster: every server opens BGP within about 30 s, unless its own maintenance is on"
            fi
        fi
        C_ERR=''
    else
        cluster_read
        case $what in
            on)
                s=$(local_since)
                if [[ -n $s ]]; then
                    log "maintenance was on already for this server, since $(when "$s")"
                else
                    { printf 'since=%s\n' "$now" >"$STATE_DIR/maintenance.new" \
                        && mv -f "$STATE_DIR/maintenance.new" "$STATE_DIR/maintenance"; } \
                        || die "cannot write $STATE_DIR/maintenance"
                    log "maintenance on for this server, since $(when "$now")"
                fi ;;
            off)
                if [[ -f $STATE_DIR/maintenance ]]; then
                    # (The guard and the fixed name, as in frr_sync.)
                    rm -f "${STATE_DIR:?}/maintenance" || die "cannot remove $STATE_DIR/maintenance"
                    log "maintenance off for this server"
                else
                    log "maintenance was off already for this server"
                fi ;;
        esac
    fi
    maint_apply "$what"
}

cmd_status() {
    local -A st=()
    local on name value left='' renew=''
    load_conf
    on=$(on_lo | paste -sd' ')
    if [[ -f $RUN_DIR/status ]] && running; then
        while IFS='=' read -r name value; do st[$name]=$value; done <"$RUN_DIR/status"
        printf '%s since %s\n' "${st[state]}" "$(date -d "@${st[since]}" '+%F %T %Z')"
        printf 'last check: %s, %d s ago\n' "${st[last]}" "$(($(date +%s) - st[last_at]))"
        left=${st[left]} renew=${st[renew]-}
    else
        printf 'not running\n'
        if [[ -f $STATE_DIR/counter && -f $STATE_DIR/key ]]; then
            read_counter
            load_key
            left=$(otps_left "$COUNTER" 255)
            renew=$(renewal "$left")
        fi
    fi
    printf 'on lo: %s\n' "${on:-none}"
    if [[ -n ${st[maintenance]-} ]]; then
        printf 'maintenance: on (%s): BGP shut down\n' "${st[maintenance]}"
    fi
    if [[ -n $left ]]; then
        printf 'OTPs left: %d (%d days at one check every %d s)\n' "$left" "$(days "$left")" "$INTERVAL"
    fi
    if [[ -n $renew ]]; then
        printf 'key: %s\n' "$renew"
    fi
    [[ ${st[state]-} == advertised && -n $on ]]
}

cmd_run() {
    local counter session=0 skip=0 good_n=0 bad_n=0 state=withdrawn since last='' result kind
    local start now elapsed left pause sleeper='' all next_try=0 last_try=0 renew_off='' due rc
    local adopted=0
    load_conf
    lock
    load_key
    load_tacacs
    if ((${#ADDR4[@]})) && [[ $(cat "$PROC_SYS/net/ipv4/ip_nonlocal_bind" 2>/dev/null) != 1 ]]; then
        die "net.ipv4.ip_nonlocal_bind is not 1: Radiator could not listen on ${ADDR4[*]} while it is not on lo"
    fi
    if ((${#ADDR6[@]})) && [[ $(cat "$PROC_SYS/net/ipv6/ip_nonlocal_bind" 2>/dev/null) != 1 ]]; then
        die "net.ipv6.ip_nonlocal_bind is not 1: Radiator could not listen on ${ADDR6[*]} while it is not on lo"
    fi
    mkdir -p "$RUN_DIR" || die "cannot create $RUN_DIR"
    # Take over the addresses that the last check kept for this restart,
    # without those that ADDRESSES no longer names. None kept: start withdrawn.
    # Before the traps below, so that they know which: if this script ends
    # before them, the service's ExecStopPost decides.
    take_off < <(kept_on_lo | grep -vxF -f <(on_lo))
    if [[ -n $(kept_on_lo) ]]; then
        state=advertised adopted=1
    else
        take_off_lo
    fi
    read_counter
    counter=$((COUNTER + 1))
    ((counter <= MAX_COUNTER)) || die "this key has no OTPs left: run '$PROG enroll'"
    save_counter "$counter"
    all="${ADDR4[*]} ${ADDR6[*]}"
    all=${all# }; all=${all% }
    # Maintenance: etcd and FRR every ETCD_EVERY checks, about 30 s.
    ETCD_EVERY=${ANYCAST_ETCD_EVERY:-$(((30 + INTERVAL - 1) / INTERVAL))}
    [[ $ETCD_EVERY =~ ^[1-9][0-9]{0,4}$ ]] || die "ANYCAST_ETCD_EVERY must be a number from 1"
    cluster_cached

    # The state, the last check and the renewal, for 'status'.
    write_status() {
        printf '%s\n' "state=$state" "since=$since" "last=$result" "last_at=$(date +%s)" "left=$left" \
            "renew=${renew_off:-$(renewal "$left")}" "maintenance=$M_WHY" >"$RUN_DIR/status.new" \
            && mv -f "$RUN_DIR/status.new" "$RUN_DIR/status"
    }

    stop() {
        local keep=$((20 + TIMEOUT)) msg="stopped; $all removed from lo"
        [[ -n $sleeper ]] && kill "$sleeper" 2>/dev/null
        # Before its first check, a check that took the addresses over
        # leaves them the lifetime they have: restarts alone never extend it.
        if [[ $state == advertised ]] && restarting && { ((adopted)) || lifetime "$keep"; }; then
            trap - EXIT
            msg="stopped for a restart; $all kept on lo for up to $keep s"
        else
            take_off_lo
        fi
        rm -f "$RUN_DIR/status" "$RUN_DIR/status.new"
        log "$msg"
        exit 0
    }
    trap stop TERM INT HUP
    # In this shell only: bash also runs it in a child that gets TERM while
    # it still expands its words (as stop's kill of the sleep can find it).
    trap '((BASHPID == $$)) && take_off_lo' EXIT

    since=$(date +%s)
    left=$(otps_left "$counter" 0)
    log "started: $K_USER logs in every $INTERVAL s${TACACS_KEY:+, and $T_USER over TACACS+}; $all on lo after $RISE good checks, off after $FALL failed; $left OTPs left ($(days "$left") days); key made $(date -d "@$K_MADE" +%F), $(renewal "$left")"
    while :; do
        start=${EPOCHREALTIME/[.,]/}
        # Addresses kept for a restart wait for nothing but the login: etcd
        # and FRR, which may be slow to answer, come at the next check.
        if ((adopted)); then maint_why; else maint_step; fi
        attempt "$counter" "$session"
        result=$RESULT
        left=$(otps_left "$counter" "$session")
        kind=${result// in +([0-9]) ms/}
        [[ $kind == "$last" ]] || log "check: $result"
        last=$kind
        if ((GOOD)); then
            good_n=$((good_n + 1)) bad_n=0 skip=0
        else
            bad_n=$((bad_n + 1)) good_n=0
        fi
        if ((adopted && GOOD)); then
            adopted=0
            put_on_lo
            lifetime forever || log "error: cannot take the lifetime off the addresses on lo"
            log "still advertising $all: the first check after the restart is good"
        elif ((adopted)); then
            state=withdrawn adopted=0 since=$(date +%s)
            take_off_lo
            log "withdrawing $all: the first check after the restart failed"
        elif [[ $state == withdrawn ]] && ((good_n >= RISE)); then
            state=advertised since=$(date +%s)
            put_on_lo
            log "advertising $all: $good_n good checks"
        elif [[ $state == advertised ]] && ((bad_n >= FALL)); then
            state=withdrawn since=$(date +%s)
            take_off_lo
            log "withdrawing $all: $bad_n failed checks"
        elif [[ $state == advertised ]]; then
            put_on_lo       # in case someone removed one
        else
            take_off_lo
        fi
        write_status

        # The next OTP. Radiator rejects one whose counters are not above the
        # last ones it saw ("Replay attack detected"), which happens only if
        # the counter file went back (restored from a backup, say): then skip
        # ahead, twice as far each time.
        session=$((session + 1))
        if [[ $RADIUS_RESULT == *"Replay attack detected"* ]]; then
            skip=$((skip ? skip * 2 : 1))
            counter=$((counter + skip)) session=0
            ((counter <= MAX_COUNTER)) && log "usage counter moved ahead to $counter"
        elif ((session > 255)); then
            counter=$((counter + 1)) session=0
        fi
        if ((session == 0)); then
            if ((counter > MAX_COUNTER)); then
                rm -f "$RUN_DIR/status" "$RUN_DIR/status.new"
                die "this key has no OTPs left: run '$PROG enroll'; $all removed from lo"
            fi
            save_counter "$counter"
            left=$(otps_left "$counter" 0)
            (($(days "$left") < 30)) && log "warning: $left OTPs left ($(days "$left") days): run '$PROG enroll' soon"
        fi

        # Renew the key when it is due, after a good check; after a failure,
        # try again an hour later. A renewal that didn't finish (its answer
        # was lost) is tried again too, every 6 * INTERVAL seconds (30 s by
        # default) while the old key's logins fail: the database may have the
        # new key.
        now=$(date +%s) due=0
        if [[ -n $renew_off ]]; then
            :
        elif [[ -f $STATE_DIR/key.next ]]; then
            if ((GOOD ? now >= next_try : now >= last_try + 6 * INTERVAL)); then due=1; fi
        elif ((RENEW_DAYS && GOOD && now >= next_try)) && ((now >= $(renew_at "$left"))); then
            due=1
            log "renewing the key (made $(date -d "@$K_MADE" +%F))"
        fi
        if ((due)); then
            last_try=$now
            renew
            rc=$?
            if ((rc == 0)); then
                counter=1 session=0
                save_counter 1
                left=$(otps_left 1 0)
                log "$MSG; $(renewal "$(otps_left 1 0)")"
            elif ((rc == 1)); then
                next_try=$((now + 3600))
                log "cannot renew the key: $MSG; trying again in 1 hour, or sooner if the check's logins fail"
            else
                renew_off="no automatic renewal: $MSG"
                log "cannot renew the key: $MSG; renew it by hand ('$PROG enroll')"
            fi
            write_status
        fi

        # A clock set back makes elapsed negative: then wait INTERVAL, not
        # the time it went back.
        now=${EPOCHREALTIME/[.,]/}
        elapsed=$((now - start))
        if ((elapsed < 0)); then elapsed=0; fi
        if ((elapsed < INTERVAL * 1000000)); then
            printf -v pause '%d.%06d' $(((INTERVAL * 1000000 - elapsed) / 1000000)) $(((INTERVAL * 1000000 - elapsed) % 1000000))
            sleep "$pause" 9>&- &
            sleeper=$!
            wait "$sleeper"
            sleeper=
        fi
    done
}

# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------

while [[ $# -gt 0 ]]; do
    case $1 in
        -c)                   CONF=${2:?-c needs a file}; shift 2 ;;
        -h|--help|help)       usage; exit 0 ;;
        -V|--version|version) printf '%s %s\n' "$PROG" "$VERSION"; exit 0 ;;
        -*)                   die "unknown option '$1' (see '$PROG help')" ;;
        *)                    break ;;
    esac
done
[[ $# -ge 1 ]] || { usage >&2; exit 3; }
[[ $1 == maintenance || $# -eq 1 ]] || die "'$1' takes no arguments (see '$PROG help')"

case $1 in
    enroll)        cmd_enroll ;;
    enroll-tacacs) cmd_enroll_tacacs ;;
    check)         cmd_check ;;
    renew)         cmd_renew ;;
    run)           cmd_run ;;
    status)        cmd_status ;;
    withdraw)      cmd_withdraw ;;
    maintenance)   shift; cmd_maintenance "$@" ;;
    *)             die "unknown command '$1' (see '$PROG help')" ;;
esac
