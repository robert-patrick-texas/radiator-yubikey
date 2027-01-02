#!/bin/bash
#
# syslog.sh - Runs inside the container that tests/radiator/run.sh builds, with
# the repository at /repo (read-only) and network access, for apt-get. It sends
# Radiator's records to a syslog server, as [syslog] in site.toml sets it up:
# yubikey-turnkey makes the files of the server east1, and the syslog step of
# its setup.sh installs them beside Ubuntu's own /etc/rsyslog.conf. Radiator
# runs with radiator-groups.example.conf and SQLite, and a second rsyslogd is
# the syslog server, syslog.example.com. Each of the four methods, with a port
# for each type of record: every record arrives, once; then the syslog server
# away and back, rsyslog restarted in the meantime, a file rotated, and
# certificates with a wrong name. Then the filter, its line once an hour, the
# files' modes, and a faulty rsyslog configuration.
#
# The records on the syslog server are in /recv/PORT, a line for each.

# shellcheck disable=SC1003,SC2016  # text with quotes, backslashes and dollar signs, for the filter

set -uo pipefail

Y=/repo/yubikey-db.sh
RAD=/opt/radiator/radiator
LOG=/var/log/radiator/radiator.log
REC=/var/log/radiator/records
CONF=/etc/rsyslog.d/60-radiator-yubikey.conf
TLS=/etc/rsyslog.d/radiator-yubikey
STATS=/var/log/yubikey-syslog.stats
SITE=/tmp/site
pass=0 fail=0

check() {
    if [[ $3 == "$2" ]]; then
        pass=$((pass + 1)); printf 'PASS  %s: %s\n' "$1" "$3"
    else
        fail=$((fail + 1)); printf 'FAIL  %s: expected %s, got %s\n' "$1" "$2" "$3"
    fi
}
# within SECONDS COMMAND...: run COMMAND until it succeeds, for SECONDS at most.
within() {
    local end=$((SECONDS + $1))
    shift
    until "$@"; do ((SECONDS < end)) || return 1; sleep 0.2; done
}

echo "== Set up"
export DEBIAN_FRONTEND=noninteractive
(apt-get update && apt-get install -y --no-install-recommends rsyslog rsyslog-gnutls rsyslog-openssl rsyslog-relp logrotate) \
    >/tmp/apt.out 2>&1 || { tail -5 /tmp/apt.out; exit 1; }

# Ubuntu's AppArmor profile for rsyslog, which a container does not have, lets
# it read below /var/log, but not /, /var and /var/log themselves. So do these
# modes, for rsyslog's user, syslog.
chmod 0711 / /var
chmod 0731 /var/log

# The certificates: the syslog server's CA, a certificate for its name and one
# for another name. The server takes only east1's, from the cluster's CA.
mkdir -p /certs /recv "$SITE"
(cd /certs || exit
 openssl req -x509 -newkey rsa:2048 -nodes -days 9 -subj "/CN=Syslog CA" -keyout ca.key -out ca.crt
 for n in syslog.example.com other.example.com; do
     openssl req -newkey rsa:2048 -nodes -subj "/CN=$n" -addext "subjectAltName=DNS:$n" -keyout "$n.key" -out "$n.csr"
     openssl x509 -req -in "$n.csr" -CA ca.crt -CAkey ca.key -CAcreateserial -days 9 -copy_extensions copy -out "$n.crt"
 done) 2>/dev/null
echo '127.0.0.1 syslog.example.com' >>/etc/hosts

# Radiator, as the guide installs it.
install -m 0644 /repo/dictionary.yubikey /etc/radiator/dictionary.yubikey
touch /etc/radiator/dictionary.local
install -m 0640 -o root -g radiator /repo/radiator-groups.example.conf /etc/radiator/radiator.conf
install -d -o radiator -g adm -m 2750 "$REC"
mkdir -p /etc/radiator/clients.d /etc/radiator/conf.d /var/lib/radiator
chown radiator /var/lib/radiator
# BEGIN until the package "records" is merged: its hook, and the log clauses
if [[ -f /repo/yubikey-record.pl ]]; then
    install -m 0644 /repo/yubikey-record.pl /etc/radiator/yubikey-record.pl
else
    cat >/etc/radiator/yubikey-record.pl <<'HOOK'
use JSON::PP (); use Time::HiRes ();
my $i = 0;
my %order = map { $_ => $i++ } qw(time server type protocol event user reason command device device_group from session avpairs cut);
my $json = JSON::PP->new->utf8->sort_by(sub { $order{$JSON::PP::a} <=> $order{$JSON::PP::b} });
sub {
    my ($p, $result, $reason) = ref $_[0] ? $_[0] : @_[2, 0, 1];
    my ($s, $us) = Time::HiRes::gettimeofday(); my @t = gmtime $s;
    my %r = (time => sprintf('%04d-%02d-%02dT%02d:%02d:%02d.%06dZ', $t[5] + 1900, $t[4] + 1, @t[3, 2, 1, 0], $us),
        server => $main::hostname, protocol => $p->get_attr('YubiKey-Via') // 'radius', user => $p->get_attr('User-Name') // '',
        device => Radius::Util::inet_ntop($p->{RecvFromAddress}), device_group => $p->{Client}{Identifier} // '',
        from => $p->get_attr('Calling-Station-Id') // '');
    if (defined $result) {
        @r{qw(type event)} = ('login', $result == $main::ACCEPT ? 'accepted' : 'refused');
        $r{reason} = "$reason" if $result != $main::ACCEPT;
    } else {
        my @av = $p->get_attr('cisco-avpair');
        my ($cmd) = map { /^cmd=(.+)/s } @av;
        @r{qw(type event session)} = ('accounting', lc $p->get_attr('Acct-Status-Type'), $p->get_attr('Acct-Session-Id') // '');
        $r{command} = join(' ', $cmd, map { /^cmd-arg=(.*)/s } @av) if defined $cmd;
        $r{avpairs} = \@av if @av;
    }
    return $json->encode(\%r);
}
HOOK
    python3 - <<'PY'
p = "/etc/radiator/radiator.conf"
s = open(p).read()
hook = 'file:"%D/yubikey-record.pl"\n'
a = s.index("    Filename       %L/authentication.log")
b = s.index("</AuthLog>", a)
s = s[:a] + "    Filename  %L/records/logins.log\n    LogSuccess\n    LogFailure\n    LogFormatHook  " + hook + s[b:]
for f in ("tacacs", "radius"):
    s = s.replace(f"    AcctLogFileName  %L/{f}-accounting.log\n",
                  f"    AcctLogFileName  %L/records/{f}.log\n    AcctLogFileFormatHook  {hook}")
open(p, "w").write(s)
PY
fi
# END
cat >/etc/radiator/clients.d/test.conf <<'EOT'
<Client 127.0.0.11>
    Identifier     core
    Secret         core-secret
    TACACSPLUSKey  core-key
</Client>
EOT
"$Y" init --owner radiator:radiator >/dev/null 2>&1
"$Y" config >/etc/radiator/conf.d/yubikey.conf
for u in admin netmon; do printf 'password-%s-1\n' "$u" | "$Y" service add "svc.$u" >/dev/null; done
"$Y" group add net >/dev/null
for u in admin netmon; do "$Y" member add net "svc.$u" >/dev/null; done
"$Y" access set net core 15 >/dev/null
su radiator -s /bin/sh -c "umask 037; perl $RAD/radiusd -foreground -no_pid_file -config_file /etc/radiator/radiator.conf" \
    >/tmp/radiusd.out 2>&1 &
within 15 grep -qs 'Server started' "$LOG" || { echo "radiusd did not start:"; tail -20 "$LOG" /tmp/radiusd.out; exit 1; }

# login FROM USER PASSWORD: a RADIUS login from the device at 127.0.0.11, by
# a person at FROM. tlogin USER PASSWORD: over TACACS+.
login() {
    perl "$RAD/radpwtst" -s 127.0.0.1 -secret core-secret -bind_address 127.0.0.11 -auth_port 1812 -noacct \
        -timeout 3 -calling_station_id "$1" -user "$2" -password "$3" >/dev/null 2>&1
}
tlogin() { perl /repo/tests/radiator/tacacs.pl 127.0.0.1 core-key 127.0.0.11 authen "$@" >/dev/null 2>&1; }
# racct USER: RADIUS accounting, a start and a stop.
racct() {
    perl "$RAD/radpwtst" -s 127.0.0.1 -secret core-secret -bind_address 127.0.0.11 -acct_port 1813 -noauth \
        -timeout 3 -user "$1" >/dev/null 2>&1
}
# command_ FROM USER COMMAND...: TACACS+ accounting of each COMMAND, by USER at
# FROM. <NUL> stands for a byte 0.
cat >/tmp/command.pl <<'EOT'
use lib '/opt/radiator/radiator', '/opt/radiator/radiator-radius-utilxs';
use IO::Socket::IP;
BEGIN { eval { require IO::Socket::INET6 } or do { $INC{'IO/Socket/INET6.pm'} = 1; @IO::Socket::INET6::ISA = ('IO::Socket::IP') } }
use Radius::TacacsClient;
use Radius::Tacacsplus;
sub main::log {}
sub main::willLog { 0 }
my ($from, $user, @commands) = map { s/<NUL>/\0/gr } @ARGV;
my $c = Radius::TacacsClient->new(Host => '127.0.0.1', Port => 49, Key => 'core-key', LocalAddr => '127.0.0.11', Timeout => 5);
foreach (@commands) {
    my ($cmd, @args) = split / /;
    $c->accounting(SessionId => int(rand(1e9)), Username => $user, Userport => 'tty1', RemoteAddress => $from, AFlags => 4,
        AcctArgs => ['task_id=7', 'service=shell', "cmd=$cmd", map { "cmd-arg=$_" } @args]);
}
EOT
command_() { perl /tmp/command.pl "$@" 2>/dev/null; }

# server CERT [CLIENT]: start the syslog server for the METHOD, with the certificate
# for the name CERT, for the client with the name CLIENT only.
METHOD='' SERVER=''
server() {
    local p relp='' client=${2:-east1.example.com}
    {
        printf '%s\n' 'global(workDirectory="/recv" maxMessageSize="64k")' \
            'template(name="raw" type="string" string="%rawmsg%\n")'
        case $METHOD in
            udp) echo 'module(load="imudp")' ;;
            tcp) echo 'module(load="imtcp")' ;;
            tls) cat <<EOT
module(load="imtcp" StreamDriver.Name="ossl" StreamDriver.Mode="1" StreamDriver.AuthMode="x509/name"
       PermittedPeer=["$client"] StreamDriver.CAFile="$SITE/out/admin/ca.crt"
       StreamDriver.CertFile="/certs/$1.crt" StreamDriver.KeyFile="/certs/$1.key")
EOT
                ;;
            relp) echo 'module(load="imrelp" tls.tlslib="openssl")'
                relp="tls=\"on\" tls.cacert=\"$SITE/out/admin/ca.crt\" tls.mycert=\"/certs/$1.crt\"
                      tls.myprivkey=\"/certs/$1.key\" tls.authmode=\"name\" tls.permittedpeer=[\"$client\"]" ;;
        esac
        for p in 10514 10515 10516; do
            echo "ruleset(name=\"port$p\") { action(type=\"omfile\" file=\"/recv/$p\" template=\"raw\") }"
            case $METHOD in
                udp)     echo "input(type=\"imudp\" port=\"$p\" ruleset=\"port$p\")" ;;
                tcp|tls) echo "input(type=\"imtcp\" port=\"$p\" ruleset=\"port$p\")" ;;
                relp)    echo "input(type=\"imrelp\" port=\"$p\" ruleset=\"port$p\" $relp)" ;;
            esac
        done
    } >/tmp/server.conf
    rm -f /recv/pid
    rsyslogd -n -f /tmp/server.conf -i /recv/pid >/tmp/server.out 2>&1 &
    SERVER=$!
    within 10 test -s /recv/pid
    sleep 0.3
}
server_off() { kill "$SERVER"; wait "$SERVER" 2>/dev/null; }

# turnkey METHOD [MORE-TOML]: what yubikey-turnkey says for [syslog] with this
# method; its files are in $SITE/out. In the file for rsyslog, only the
# time between two tries to reach the server is shorter: 2 s, not 10 s. (The
# certificate has the server's name in lower case.)
turnkey() {
    {
        cat /repo/site.example.toml
        printf '\n[syslog]\nserver = "Syslog.Example.com"\nport = 10514\nprotocol = "%s"\n' "$1"
        case $1 in tls|relp) echo 'ca = "/certs/ca.crt"' ;; esac
        printf '[syslog.ports]\ntacacs = 10515\nradius = 10516\n%s\n' "${2-}"
    } >"$SITE/site.toml"
    /repo/yubikey-turnkey "$SITE/site.toml" 2>&1
    sed -i 's/ action.resumeInterval="10"/ action.resumeInterval="2"/' "$SITE/out/east1/files$CONF"
}
install -m 0600 /repo/tests/turnkey/example-secrets.toml "$SITE/secrets.toml"
cp /repo/tests/turnkey/backup.crt "$SITE/"

# step: the syslog step of east1's setup.sh, with its functions. systemctl
# starts rsyslogd as its service does. (setup.sh itself needs systemd.) step
# cut: the step is killed where it starts to check the configuration.
cat >/tmp/step.sh <<'EOT'
source <(sed '$d' "$1/setup.sh")
HERE=$1
systemctl() {
    case "$*" in
        '-q is-active rsyslog') kill -0 "$(cat /tmp/rsyslog.pid 2>/dev/null)" 2>/dev/null ;;
        'restart rsyslog'|'try-restart rsyslog'|'start rsyslog')
            kill "$(cat /tmp/rsyslog.pid 2>/dev/null)" 2>/dev/null
            while kill -0 "$(cat /tmp/rsyslog.pid 2>/dev/null)" 2>/dev/null; do sleep 0.1; done
            setsid rsyslogd -n -iNONE </dev/null >>/tmp/rsyslog.out 2>&1 &
            echo $! >/tmp/rsyslog.pid
            sleep 0.5
            kill -0 $! ;;
        *) echo "systemctl $*: not in this test"; return 1 ;;
    esac
}
mkdir -p "$STATE"
read_env "$HERE/server.env"
if [[ ${2-} == cut ]]; then rsyslogd() { kill -KILL $$; }; fi
if [[ ${2-} == restart ]]; then systemctl restart rsyslog; else syslog_step; fi
exit "$PROBLEMS"
EOT
step() { bash /tmp/step.sh "$SITE/out/east1" "$@" 2>&1; }

# The records: the files have them all, as Radiator wrote them. got PORT: those
# that arrived at PORT, without the syslog header.
written() { cat "$REC/$1".log*; }
got() { sed -E 's/^<182>1 [^ ]+ [^ ]+ [^ ]+ - - - //' "/recv/$1" 2>/dev/null; }
declare -A PORT=([logins]=10514 [tacacs]=10515 [radius]=10516)
# count: for each type: how many of how many arrived, and how many twice.
count() {
    local t w g
    for t in logins tacacs radius; do
        w=$(written $t | wc -l)
        g=$(comm -12 <(written $t | sort -u) <(got "${PORT[$t]}" | sort -u) | wc -l)
        printf '%s %s of %s' "$t" "$g" "$w"
        g=$(got "${PORT[$t]}" | sort | uniq -d | wc -l)
        if [[ $g != 0 ]]; then printf ' (%s twice)' "$g"; fi
        printf '; '
    done
}
# missing: how many records did not arrive, of all types; the most of one type.
missing() {
    local t n all=0 most=0
    for t in logins tacacs radius; do
        n=$(comm -23 <(written $t | sort -u) <(got "${PORT[$t]}" | sort -u) | wc -l)
        all=$((all + n))
        if ((n > most)); then most=$n; fi
    done
    echo "$all $most"
}
none_missing() { [[ $(missing) == "0 0" ]]; }
at_most() { [[ $(missing | cut -d' ' -f2) -le $1 ]]; }
yes_if() { if "$@"; then echo yes; else echo no; fi; }
# clean: no records, neither here nor on the syslog server, and none waiting.
# (rsyslog stops first.)
clean() {
    kill "$(cat /tmp/rsyslog.pid 2>/dev/null)" 2>/dev/null
    while kill -0 "$(cat /tmp/rsyslog.pid 2>/dev/null)" 2>/dev/null; do sleep 0.1; done
    rm -f /recv/1051? /var/log/radiator/records/*.log* /var/spool/rsyslog/*
}
# some: a few records of each type.
some() {
    login 192.0.2.60 svc.admin password-admin-1
    login 192.0.2.60 svc.admin wrong
    tlogin svc.admin password-admin-1
    command_ 192.0.2.60 svc.admin 'configure terminal' 'show running-config'
    racct bob
}

for method in relp tls tcp udp; do
    echo
    echo "== $method"
    clean
    METHOD=$method
    out=$(turnkey "$method")
    clear=0
    [[ $method == tcp || $method == udp ]] && clear=1
    check "$method: yubikey-turnkey warns of clear text" "$clear" "$(grep -c 'warning: .*clear text' <<<"$out")"
    server syslog.example.com
    # rsyslog starts before the first record: none of the files is there.
    out=$(step)
    check "$method: setup.sh's step" "  ok    syslog: the records go to syslog.example.com ($method)" "$(tail -1 <<<"$out")"
    some
    # A line of 8000 bytes, the most that a record has.
    perl -e 'printf "{\"time\":\"x\",\"command\":\"%s\"}\n", "x" x 7974' >/tmp/long
    su radiator -s /bin/sh -c "umask 037; cat /tmp/long >>$REC/tacacs.log"
    within 10 none_missing
    check "$method: every record arrives once, each type at its port" \
        "logins 3 of 3; tacacs 3 of 3; radius 2 of 2; " "$(count)"
    check "$method: ...one of 8000 bytes too" 8000 "$(got 10515 | awk '{ if (length($0) > n) n = length($0) } END { print n + 1 }')"
    check "$method: ...as RFC 5424, with the type as the program's name" \
        "3 yubikey-logins 3 yubikey-tacacs 2 yubikey-radius" \
        "$(for p in 10514 10515 10516; do
               grep -oP '^<182>1 \d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}[+-]\d\d:\d\d [^ ]+ \Kyubikey-[a-z]+(?= - - - \{)' "/recv/$p" \
                   | sort | uniq -c | awk '{ print $1, $2 }'
           done | paste -sd' ')"
    [[ $method == udp ]] && { server_off; continue; }

    # The server away: 30 commands, a login and accounting, and a file
    # rotated as logrotate does it. Radiator notices nothing.
    server_off
    command_ 192.0.2.60 svc.admin "show run "{1..30}
    login 192.0.2.60 svc.admin password-admin-1
    mv "$REC/tacacs.log" "$REC/tacacs.log-20270101"
    command_ 192.0.2.60 svc.admin "show rotated "{1..5}
    racct bob
    sleep 1
    server syslog.example.com
    if [[ $method == tcp ]]; then within 15 none_missing; else within 15 at_most 1; fi
    sleep 1
    echo "      $(count)"
    # With RELP, a record that left just before can wait for the next one of
    # its type. With TLS, it is lost.
    case $method in
        relp) some; within 10 none_missing
              check "relp: the server away and back: after the next records, none missing" yes "$(yes_if none_missing)" ;;
        tls)  check "tls: the server away and back: 1 of each type missing, at most" yes "$(yes_if at_most 1)" ;;
        tcp)  check "tcp: the server away and back: none missing" yes "$(yes_if none_missing)" ;;
    esac

    # The same with a restart of rsyslog while the server is away. 9 records at
    # once come first: if rsyslog took them on their way together, the restart
    # would lose them all. (before: what the step above lost already.)
    before=$(missing | cut -d' ' -f2)
    server_off
    perl -e 'printf "{\"type\":\"at once\",\"n\":%d}\n", $_ for 1 .. 9' >/tmp/burst
    su radiator -s /bin/sh -c "umask 037; cat /tmp/burst >>$REC/tacacs.log"
    sleep 0.5
    command_ 192.0.2.60 svc.admin "show restart "{1..30}
    sleep 1
    step restart
    command_ 192.0.2.60 svc.admin "show restarted "{1..5}
    server syslog.example.com
    within 15 at_most 2
    some; sleep 2
    echo "      $(count)"
    check "$method: rsyslog restarted meanwhile: 3 more of a type missing, at most" yes "$(yes_if at_most $((before + 3)))"
    [[ $method == tcp ]] && { server_off; continue; }

    # A certificate with another name: nothing goes there. With the right one
    # back, tls sends what waited; relp needs a restart of rsyslog.
    server_off; clean
    server other.example.com
    step restart
    some; sleep 3
    check "$method: a syslog server with another name in its certificate gets nothing" "" "$(cat /recv/1051? 2>/dev/null)"
    server_off; server syslog.example.com
    if [[ $method == tls ]]; then
        within 15 none_missing
        check "tls: ...with the right certificate, all that waited" yes "$(yes_if none_missing)"
    else
        step restart; some
        within 10 grep -qs yubikey-radius /recv/10516
        check "relp: ...with the right certificate and a restart, the new ones" yes "$(yes_if test -s /recv/10514)"
    fi
    server_off; clean
    # Our own certificate: a syslog server that waits for another name takes
    # nothing over relp. (rsyslog as a server takes the first record over tls
    # before it checks the name: there, openssl shows what it got.)
    if [[ $method == relp ]]; then
        server syslog.example.com other.example.com
        step restart
        some; sleep 3
        check "relp: a syslog server that waits for another client gets nothing" "" "$(cat /recv/1051? 2>/dev/null)"
    else
        openssl s_server -accept 10514 -cert /certs/syslog.example.com.crt -key /certs/syslog.example.com.key \
            -CAfile "$SITE/out/admin/ca.crt" -Verify 1 -verify_return_error \
            < <(sleep 30) >/tmp/s_server.out 2>&1 &
        SERVER=$!
        sleep 0.5
        step restart
        login 192.0.2.60 svc.admin password-admin-1
        within 10 grep -qa yubikey-logins /tmp/s_server.out
        check "tls: our own certificate goes with the connection" "1 1" \
            "$(grep -ac '^subject=CN *= *east1.example.com$' /tmp/s_server.out) $(grep -ac '^[0-9]* *<182>1 .* yubikey-logins - - - {' /tmp/s_server.out)"
    fi
    server_off
done

echo
echo "== The filter, over relp"
clean
quiet='[[syslog.quiet]]
account = "svc.netmon"
from = ["192.0.2.50", "2001:DB8::50"]
commands = ["show ip arp", "show interfaces *"]
logins = true
[[syslog.quiet]]
account = "svc.commands"
from = ["192.0.2.50"]
commands = ["show version"]
[[syslog.quiet]]
account = '\''we"ird\$name% .*'\''
from = ["192.0.2.51"]
commands = ['\''say "$hi" \n %msg% [a-z]+ \'\'', "it'\''s $!r!user"]'
METHOD=relp
turnkey relp "$quiet" >/tmp/turnkey.out
server syslog.example.com
# The line once an hour: here after 3 counters, one a second.
sed -i 's/ interval="60" / interval="1" /; s/^    if \$\/yubikey_minutes < 60 /    if $\/yubikey_minutes < 3 /' \
    "$SITE/out/east1/files$CONF"
check "the test's shorter hour" 2 "$(grep -cE ' interval="1" |_minutes < 3 ' "$SITE/out/east1/files$CONF")"
step >/dev/null
# Left out: all of an entry matches.
login 192.0.2.50 svc.netmon password-netmon-1
command_ 192.0.2.50 svc.netmon 'show ip arp' 'show interfaces Gi1/0/1' 'show interfaces'
command_ 2001:DB8::50 svc.netmon 'show ip arp'
command_ 192.0.2.50 svc.commands 'show version'
command_ 192.0.2.51 'we"ird\$name% .*' 'say "$hi" \n %msg% [a-z]+ \' "it's \$!r!user"
within 10 grep -qs yubikey-quiet /recv/10515
# Sent: one part of an entry differs.
login 192.0.2.60 svc.netmon password-netmon-1
login 192.0.2.50 svc.netmon wrong
login 192.0.2.50 svc.commands wrong
command_ 192.0.2.50 svc.netmon 'show ip arp vrf x' 'show running-config' 'show interfacesx'
command_ 192.0.2.5 svc.netmon 'show ip arp'
command_ 192.0.2.50 svc.admin 'show ip arp'
command_ 192.0.2.50 svc.netmon.x 'show ip arp'
command_ 192.0.2.50 svc.commands 'show ip arp'
command_ 192.0.2.51 'we"ird\$name% .*' 'say "$hi" n %msg% a \' 'say'
command_ 192.0.2.51 'we"ird\$name% xx' 'say "$hi" \n %msg% [a-z]+ \'
command_ 192.0.2.50 svc.netmon 'show ip arp<NUL>reload' 'show interfaces <NUL>reload'
command_ 192.0.2.50 'svc.netmon<NUL>x' 'show ip arp'
sleep 3
field() { perl -MJSON::PP -ne 'BEGIN { binmode STDOUT, ":utf8"; @f = split / /, shift } s/^.*? - - - //; $r = eval { decode_json($_) } or die "not JSON: $_";
    print join(" | ", map { $r->{$_} // () } @f) =~ s/\0/<NUL>/gr, "\n" unless $r->{type} eq "left-out"' "$1" "$2"; }
check "sent: a login from elsewhere, and the refused ones" \
    "accepted | svc.netmon | 192.0.2.60; refused | svc.netmon | 192.0.2.50; refused | svc.commands | 192.0.2.50" \
    "$(field 'event user from' /recv/10514 | paste -sd';' | sed 's/;/; /g')"
check "sent: another command, address or account, and nothing else" 'svc.netmon | 192.0.2.50 | show interfaces
svc.netmon | 192.0.2.50 | show ip arp vrf x
svc.netmon | 192.0.2.50 | show running-config
svc.netmon | 192.0.2.50 | show interfacesx
svc.netmon | 192.0.2.5 | show ip arp
svc.admin | 192.0.2.50 | show ip arp
svc.netmon.x | 192.0.2.50 | show ip arp
svc.commands | 192.0.2.50 | show ip arp
we"ird\$name% .* | 192.0.2.51 | say "$hi" n %msg% a \
we"ird\$name% .* | 192.0.2.51 | say
we"ird\$name% xx | 192.0.2.51 | say "$hi" \n %msg% [a-z]+ \
svc.netmon | 192.0.2.50 | show ip arp<NUL>reload
svc.netmon | 192.0.2.50 | show interfaces <NUL>reload
svc.netmon<NUL>x | 192.0.2.50 | show ip arp' "$(field 'user from command' /recv/10515)"
# The lines of what was left out: their sum, and their form.
check "what was left out: counted for each account" 'svc.commands 1, svc.netmon 4, we"ird\$name% .* 2' \
    "$(grep ' yubikey-quiet ' /recv/10515 | perl -MJSON::PP -ne 's/^.*? - - - //; $a = decode_json($_)->{accounts}; $n{$_} += $a->{$_} for keys %$a;
       END { print join(", ", map { "$_ $n{$_}" } sort keys %n) }')"
check "...in its form, with no account that has none" 0 \
    "$(grep ' yubikey-quiet ' /recv/10515 \
        | grep -cvP '^<182>1 [^ ]+ [^ ]+ yubikey-quiet - - - \{"type":"left-out","server":"[^"]+","minutes":60,"accounts":\{".+":[1-9][0-9]*\}\}$')"
n=$(grep -c ' yubikey-quiet ' /recv/10515)
sleep 4
check "...and no line when nothing was left out" "$n" "$(grep -c ' yubikey-quiet ' /recv/10515)"
check "the files have them all" "4 20" "$(wc -l <"$REC/logins.log") $(wc -l <"$REC/tacacs.log")"

# A tool's work of 25 minutes at once, and one more command. (On a server whose
# host name is its full name, the records have that.)
perl -e 'printf "{\"server\":\"east1.example.com\",\"type\":\"%s\",\"user\":\"svc.netmon\",\"command\":\"show ip arp\",\"from\":\"192.0.2.50\",\"n\":%d}\n", "accounting", $_ for 1 .. 20000' >/tmp/many
su radiator -s /bin/sh -c "umask 037; cat /tmp/many >>$REC/tacacs.log"
command_ 192.0.2.60 svc.admin 'show clock'
check "20000 more left out: the command after them arrives within 5 s" yes \
    "$(yes_if within 5 grep -q '"command":"show clock"' /recv/10515)"
sleep 4
check "...and they are counted" 20000 \
    "$(grep ' yubikey-quiet ' /recv/10515 | tail -n +$((n + 1)) | grep -oP '"svc.netmon":\K\d+' | awk '{ s += $1 } END { print s }')"
check "...for the server that the records name" east1.example.com \
    "$(grep ' yubikey-quiet ' /recv/10515 | tail -1 | grep -oP '"server":"\K[^"]+')"

# Refused logins of one account in the same second.
n=$(wc -l </recv/10514)
pids=()
for _ in $(seq 12); do login 192.0.2.60 svc.admin wrong & pids+=($!); done
wait "${pids[@]}"
arrived() { [[ $(wc -l </recv/10514) -ge $1 ]]; }
within 5 arrived $((n + 12))
check "12 refused logins at once: all arrive" 12 "$(($(wc -l </recv/10514) - n))"

echo
echo "== The counters, the files' modes, and a fault in rsyslog's configuration"
check "the counters are for everybody, a line for each of ours" \
    "644 yubikey-logins yubikey-logins queue yubikey-logins queue[DA] yubikey-radius yubikey-radius queue yubikey-radius queue[DA] yubikey-records yubikey-tacacs yubikey-tacacs queue yubikey-tacacs queue[DA]" \
    "$(stat -c %a "$STATS") $(grep -oP '^[0-9T:.+-]+ \{ "name": "\K[^"]+' "$STATS" | sort -u | paste -sd' ')"
logrotate -f -s /tmp/logrotate.state /etc/logrotate.conf >/tmp/logrotate.out 2>&1
sleep 2
check "logrotate starts the counters' file again" "644 yes yes" \
    "$(stat -c %a "$STATS") $(yes_if test -s "$STATS.1") $(yes_if test "$(stat -c %s "$STATS")" -lt "$(stat -c %s "$STATS.1")")"
check "the folder, the key, its certificate and the CA's" \
    "750 root:syslog 640 root:syslog 644 root:root 644 root:root" \
    "$(stat -c '%a %U:%G' "$TLS" "$TLS/server.key" "$TLS/server.crt" "$TLS/ca.crt" | paste -sd' ')"
check "a user who is not in the group adm reads neither the records nor the key" "" \
    "$(su nobody -s /bin/sh -c "cat $REC/logins.log $TLS/server.key" 2>/dev/null)"
pid=$(cat /tmp/rsyslog.pid)
out=$(step)
check "the step again: rsyslog goes on" "$pid" "$(cat /tmp/rsyslog.pid)"
# A fault in our file, then in another one of the host's.
cp "$CONF" /tmp/before.conf
sed -i 's/^ruleset(name="yubikey-stats") {/& if $msg = then/' "$SITE/out/east1/files$CONF"
out=$(step)
check "a fault in our file: the step says so" 1 "$(grep -c "FAIL  rsyslogd finds a fault" <<<"$out")"
check "...with the file and the line" 1 "$(grep -c "error during parsing file $CONF, on or before line" <<<"$out")"
check "...the file from before is back, and rsyslog goes on" "yes $pid" \
    "$(yes_if cmp -s /tmp/before.conf "$CONF") $(cat /tmp/rsyslog.pid)"
step cut >/dev/null 2>&1
cut=$(yes_if cmp -s /tmp/before.conf "$CONF")
out=$(step)
check "...also after a run that stopped before the check" "no 1 yes $pid" \
    "$cut $(grep -c "FAIL  .* The settings from before are back, and rsyslog runs$" <<<"$out") $(yes_if cmp -s /tmp/before.conf "$CONF") $(cat /tmp/rsyslog.pid)"
echo 'module(load="imfile")' >/etc/rsyslog.d/90-host.conf
turnkey relp >/tmp/turnkey.out
out=$(step)
check "another file that loads imfile too: the same" "1 yes $pid" \
    "$(grep -c "module 'imfile' already in this config" <<<"$out") $(yes_if cmp -s /tmp/before.conf "$CONF") $(cat /tmp/rsyslog.pid)"
kill "$pid"
within 10 eval '! kill -0 "$pid" 2>/dev/null'
out=$(step)
check "...with rsyslog stopped: the step says whether it runs now" \
    "$(if kill -0 "$(cat /tmp/rsyslog.pid)" 2>/dev/null; then echo "rsyslog runs"; else echo "rsyslog doesn't run"; fi)" \
    "$(grep -oP 'FAIL  .* The settings from before are back, and \K.*' <<<"$out")"
rm -f /etc/rsyslog.d/90-host.conf
out=$(step)
check "without it, the step installs the new file" "yes yes" \
    "$(yes_if cmp -s "$SITE/out/east1/files$CONF" "$CONF") $(yes_if test "$(cat /tmp/rsyslog.pid)" != "$pid")"
# The host's own log.
logger -p user.notice "still-here" && sleep 0.5
check "the server's own log goes on, without our records" "1 0" \
    "$(grep -c still-here /var/log/syslog) $(grep -c '"type":"' /var/log/syslog)"

# Without [syslog]: first with another file that uses the module imfile, which
# ours loads.
no_syslog() {
    cp /repo/site.example.toml "$SITE/site.toml"
    /repo/yubikey-turnkey "$SITE/site.toml" >/tmp/turnkey.out 2>&1
}
no_syslog
pid=$(cat /tmp/rsyslog.pid)
echo 'input(type="imfile" File="/var/log/radiator/radiator.log" Tag="radiator")' >/etc/rsyslog.d/90-host.conf
out=$(step)
check "without [syslog], but another file needs ours: the step says so, and all goes on" "1 yes $pid" \
    "$(grep -c 'FAIL  .* The settings from before are back, and rsyslog runs$' <<<"$out") $(yes_if test -s "$CONF") $(cat /tmp/rsyslog.pid)"
rm -f /etc/rsyslog.d/90-host.conf
out=$(step)
check "without [syslog]: what the step made is gone" "" \
    "$(ls -d "$CONF" "$TLS" /etc/logrotate.d/radiator-yubikey-syslog "$STATS"* /var/spool/rsyslog/yubikey-* 2>/dev/null)"
check "...rsyslog runs without it, and the records stay" "yes yes yes" \
    "$(yes_if kill -0 "$(cat /tmp/rsyslog.pid)") $(yes_if test "$(cat /tmp/rsyslog.pid)" != "$pid") $(yes_if test -s "$REC/logins.log")"
check "...and the next run does nothing" "  ..    none (no [syslog] in site.toml)" "$(step | tail -1)"
# A fault on the first run, then no [syslog].
echo 'module(load="imfile")' >/etc/rsyslog.d/90-host.conf
turnkey relp >/tmp/turnkey.out
pid=$(cat /tmp/rsyslog.pid)
out=$(step)
check "a fault on the first run: our file is out again, and rsyslog goes on" "1 no $pid" \
    "$(grep -c 'FAIL  .* Our file is out again, and rsyslog runs$' <<<"$out") $(yes_if test -e "$CONF") $(cat /tmp/rsyslog.pid)"
no_syslog
step >/dev/null
check "...then without [syslog]: the key and the rest are gone" "" \
    "$(ls -d "$CONF" "$TLS" /etc/logrotate.d/radiator-yubikey-syslog /var/lib/yubikey-turnkey/*syslog* 2>/dev/null)"
check "Radiator logged no error" 0 "$(cat "$LOG"* | grep -c ': ERR')"

echo
printf 'rsyslog %s: %d passed, %d failed\n' "$(dpkg-query -W -f '${Version}' rsyslog)" "$pass" "$fail"
[[ $fail -eq 0 ]]
