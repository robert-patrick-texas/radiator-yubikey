#!/bin/bash
#
# groups.sh - Runs inside the container that tests/radiator/run.sh builds, with
# the repository at /repo (read-only). Runs Radiator with
# radiator-groups.example.conf and the clauses from 'yubikey-db.sh config',
# and logs in over TACACS+ (with tacacs.pl) and RADIUS (with radpwtst), by
# YubiKey and by service account, from devices in different device groups:
# the login, the privilege level, the command rules and the RADIUS reply must
# be the ones the groups in the database give. The records of the logins and
# of the accounting must hold what the devices sent. Then the anycast check
# (yubikey-anycast.sh check) logs in over both, as it does on a server. With
# SQLite, then PostgreSQL.
#
# The devices are addresses in 127.0.0.0/8, which the loopback interface
# already has: core switches (127.0.0.11 and .12), an access subnet
# (127.0.0.20/30), one device of each platform (127.0.0.31 to .39, in TYPED's
# order), one of a platform of the site's own (.40) and anything else (the
# catch-all <Client DEFAULT>).
# Radiator listens on 127.0.0.1 and on 127.0.0.153, which stands in for the
# anycast address; and on ::1, which is an unlisted device too.

set -uo pipefail

Y=/repo/yubikey-db.sh
A=/repo/yubikey-anycast.sh
# shellcheck source=versions.env
. /repo/versions.env
RAD=/opt/radiator/radiator
LOG=/var/log/radiator/radiator.log
CONF=/etc/radiator/conf.d/yubikey.conf
RECORDS=/var/log/radiator/records
K1=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
B=()          # backend options for yubikey-db.sh
pass=0 fail=0

check() {
    if [[ $3 == "$2" ]]; then
        pass=$((pass + 1)); printf 'PASS  %s: %s\n' "$1" "$3"
    else
        fail=$((fail + 1)); printf 'FAIL  %s: expected %s, got %s\n' "$1" "$2" "$3"
    fi
}

# The OTPs of each user's YubiKey. One counter for all, in a file, since
# OTPs are made in $(...) subshells.
echo 0 >/tmp/counter
next() { local n; n=$(($(cat /tmp/counter) + 1)); echo "$n" >/tmp/counter; echo "$n"; }
alice() { /repo/tests/make-otp.sh vvccccbbcdef 4a6f8e2d1c3b $K1 "$(next)" 0; }
bob()   { /repo/tests/make-otp.sh vvccccbbcdeg 4a6f8e2d1c3c $K1 "$(next)" 0; }
carol() { /repo/tests/make-otp.sh vvccccbbcdeh 4a6f8e2d1c3d $K1 "$(next)" 0; }

# tac FROM KEY authen|author|acct USER ...: TACACS+ from the device at FROM.
tac() {
    local from=$1 key=$2 to=127.0.0.1
    shift 2
    if [[ $from == *:* ]]; then to=::1; fi
    perl /repo/tests/radiator/tacacs.pl $to "$key" "$from" "$@" 2>&1
}
MIXED=(127.0.0.13 mixed-key)   # a device group for the other types of device
TYPED=(ios nxos asa junos aoscx panos infoblox wti linux)   # the platforms, for roles
CORE=(127.0.0.11 core-key) CORE2=(127.0.0.12 core2-key) ACCESS=(127.0.0.21 access-key) OTHER=(127.0.0.99 other-key)

# rad FROM SECRET USER PASSWORD [SERVICE_TYPE]: RADIUS from the device at
# FROM: "ACCEPT" and the reply attributes, or "REJECT" (or "NO-ANSWER").
rad() {
    local out
    out=$(perl "$RAD/radpwtst" -dictionary "$RAD/dictionary,/etc/radiator/dictionary.yubikey,/etc/radiator/dictionary.local" \
            -s 127.0.0.1 -secret "$2" -bind_address "$1" -auth_port 1812 -noacct \
            -timeout 3 -trace 4 -user "$3" -password "$4" ${5:+-service_type "$5"} 2>&1)
    if grep -q '^OK' <<<"$out"; then
        printf 'ACCEPT'
        sed -n '/Access-Accept/,$s/^[[:space:]]*\([A-Za-z-]*\) = \(.*\)$/ \1=\2/p' <<<"$out" \
            | grep -v 'Message-Authenticator' | tr -d '\n'
    elif grep -q 'Rejected' <<<"$out"; then
        printf 'REJECT'
    else
        printf 'NO-ANSWER'
    fi
}

# burst FROM KEY USER PASSWORD: a TACACS+ login, then 8 exec authorizations
# at the same moment, each on its own connection, so that several of
# Radiator's farm processes answer, most of them without having seen the
# login. Prints the login's answer and how many authorizations got priv-lvl=15.
burst() {
    local i pids=()
    tac "$1" "$2" authen "$3" "$4" >/tmp/burst-login
    for i in $(seq 8); do tac "$1" "$2" author "$3" 'service=shell,cmd*' >"/tmp/burst$i" & pids+=($!); done
    wait "${pids[@]}"
    printf '%s %s' "$(cat /tmp/burst-login)" "$(cat /tmp/burst[1-8] | grep -c '^PASS_ADD priv-lvl=15$')"
}

# records FILE FIELD...: these FIELDs of each line in the records' FILE.log,
# a line for each ("-": not in the record); or what is wrong with a line.
# Python's own json reads them, as another program would.
records() {
    sleep 0.3
    python3 - "$RECORDS/$1.log" "${@:2}" <<'EOF'
import json, sys
order = "time server type protocol event user reason command device device_group from session session_time bytes_in bytes_out avpairs cut".split()
with open(sys.argv[1], "rb") as f:
    for line in f:
        d = json.loads(line.decode("utf-8", "strict"))
        if list(d) != [k for k in order if k in d] or len(line) > 8000:
            print("BAD", line[:100])
        print(*(ascii(d.get(k, "-"))[1:-1] if isinstance(d.get(k, "-"), str) else d[k] for k in sys.argv[2:]))
EOF
}

# aside FILE...: moves the records' FILE.log to KEPT. Radiator starts a new one
# with its next record; no_secrets reads them all.
KEPT=/tmp/records kept=0
mkdir "$KEPT"
aside() {
    local f
    for f in "$@"; do mv "$RECORDS/$f.log" "$KEPT/$f.$((++kept))"; done
}

# no_secrets: no record so far holds a secret of the logins above. It looks for
# alice's logins too, so that it can't pass without records.
no_secrets() {
    check "every record: alice's logins are there, and no PIN, password or OTP" '"accepted","user":"alice"' \
        "$(grep -rhoE '"accepted","user":"alice"|s3cr3t|password-[12]|vvccccbb' "$KEPT" "$RECORDS" | sort -u | paste -sd'|')"
}

changed() { sleep 2.1; }
H=$(hostname -s | tr '[:upper:]' '[:lower:]')   # the anycast check's users are anycast-H and svc.anycast-H

start_radiator() {
    pkill -f radiusd 2>/dev/null
    while pgrep -f radiusd >/dev/null; do sleep 0.2; done
    rm -f "$LOG"
    su radiator -s /bin/sh -c "perl $RAD/radiusd -foreground -no_pid_file -config_file /etc/radiator/radiator.conf" \
        >/tmp/radiusd.out 2>&1 &
    for _ in $(seq 50); do
        grep -qs 'Server started' "$LOG" && return
        sleep 0.2
    done
    echo "radiusd did not start:"; tail -20 "$LOG" /tmp/radiusd.out; exit 1
}

# The configuration, as the guide installs it, with the test devices, and
# BindAddress set as for anycast.
install -m 0644 /repo/dictionary.yubikey /etc/radiator/dictionary.yubikey
printf 'VENDOR\tAcme\t32473\nVENDORATTR\t32473\tAcme-Admin-Role\t1\tstring\nVENDORATTR\t32473\tAcme-Note\t2\tstring\n' >/etc/radiator/dictionary.local
install -m 0644 /repo/yubikey-record.pl /etc/radiator/yubikey-record.pl
install -d -m 2750 -o radiator -g adm "$RECORDS"
install -m 0640 -o root -g radiator /repo/radiator-groups.example.conf /etc/radiator/radiator.conf
sed -i 's/^#BindAddress .*/BindAddress     127.0.0.1, 127.0.0.153, ipv6:::1/' /etc/radiator/radiator.conf
mkdir -p /etc/radiator/clients.d /etc/radiator/conf.d /var/lib/radiator
chown radiator /var/lib/radiator
cat >/etc/radiator/clients.d/test.conf <<'EOF'
<Client 127.0.0.11>
    Identifier     core
    Secret         core-secret
    TACACSPLUSKey  core-key
</Client>
<Client 127.0.0.12>
    Identifier     core
    Secret         core2-secret
    TACACSPLUSKey  core2-key
</Client>
<Client 127.0.0.13>
    Identifier     mixed
    Secret         mixed-secret
    TACACSPLUSKey  mixed-key
</Client>
<Client 127.0.0.20/30>
    Identifier     access
    Secret         access-secret
    TACACSPLUSKey  access-key
</Client>
<Client DEFAULT>
    Identifier     unlisted
    Secret         other-secret
    TACACSPLUSKey  other-key
</Client>
EOF
typed=("${TYPED[@]}" acme)
for i in "${!typed[@]}"; do
    printf '<Client 127.0.0.%d>\n    Identifier     typed\n    Secret         typed-secret\n    TACACSPLUSKey  typed-key\n    NasType        %s\n</Client>\n' \
        $((31 + i)) "${typed[i]}"
done >>/etc/radiator/clients.d/test.conf

# The users, service account and groups, in the database chosen by B.
#   netadmins (alice, carol): core at 15, every command but reload; access
#     at 15, every command; unlisted devices at 1.
#   helpdesk (bob, carol): access at 1, only show.
#   backup (svc.backup): core at 15, only show running-config and copy.
setup_db() {
    "$Y" "${B[@]}" add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $K1 -w s3cr3t >/dev/null
    "$Y" "${B[@]}" add -u bob   -P vvccccbbcdeg -p 4a6f8e2d1c3c -k $K1 -w s3cr3t >/dev/null
    "$Y" "${B[@]}" add -u carol -P vvccccbbcdeh -p 4a6f8e2d1c3d -k $K1 -w s3cr3t >/dev/null
    "$Y" "${B[@]}" add -u anycast-test -P vvccccbbcdei -p 4a6f8e2d1c3e -k $K1 -w s3cr3t >/dev/null
    printf 'backup-password-1\n' | "$Y" "${B[@]}" service add svc.backup >/dev/null
    "$Y" "${B[@]}" group add netadmins >/dev/null
    "$Y" "${B[@]}" group add helpdesk >/dev/null
    "$Y" "${B[@]}" group add backup >/dev/null
    "$Y" "${B[@]}" member add netadmins alice carol >/dev/null
    "$Y" "${B[@]}" member add helpdesk bob carol >/dev/null
    "$Y" "${B[@]}" member add backup svc.backup >/dev/null
    "$Y" "${B[@]}" access set netadmins core 15 -r 'cisco-avpair="shell:priv-lvl=15"' >/dev/null
    "$Y" "${B[@]}" rule add netadmins core 'deny service=shell cmd=reload' >/dev/null
    "$Y" "${B[@]}" rule add netadmins core 'permit service=shell' >/dev/null
    "$Y" "${B[@]}" access set netadmins access 15 >/dev/null
    "$Y" "${B[@]}" access set netadmins unlisted 1 >/dev/null
    "$Y" "${B[@]}" access set helpdesk access 1 -r 'cisco-avpair="shell:priv-lvl=1"' >/dev/null
    "$Y" "${B[@]}" rule add helpdesk access 'permit service=shell cmd=show' >/dev/null
    "$Y" "${B[@]}" rule add helpdesk access 'deny .*' >/dev/null
    "$Y" "${B[@]}" access set backup core 15 >/dev/null
    "$Y" "${B[@]}" rule add backup core 'permit service=shell cmd=show cmd-arg=running-config' >/dev/null
    "$Y" "${B[@]}" rule add backup core 'permit service=shell cmd=copy' >/dev/null
    "$Y" "${B[@]}" rule add backup core 'deny .*' >/dev/null
}

# The anycast check's key, its TACACS+ account, and a group for it with
# access to this server (device group localhost), as the guide sets them up.
setup_anycast() {
    "$A" enroll 2>/dev/null | "$Y" "${B[@]}" import --replace - >/dev/null
    "$A" enroll-tacacs 2>/dev/null | "$Y" "${B[@]}" service add "svc.anycast-$H" -l 'anycast check' >/dev/null
    "$Y" "${B[@]}" group add anycast-check >/dev/null
    "$Y" "${B[@]}" member add anycast-check "svc.anycast-$H" >/dev/null
    "$Y" "${B[@]}" access set anycast-check localhost 1 >/dev/null
}

# acheck [SETTING...]: 'yubikey-anycast.sh check' with these settings added,
# without the times, and its exit status.
acheck() {
    printf '%s\n' 'ADDRESSES=127.0.0.153' 'SECRET=local-test-secret' 'TACACS_KEY=local-test-key' "$@" \
        >/etc/radiator/anycast.conf
    local out rc
    out=$("$A" check 2>&1); rc=$?
    printf '%s exit %s' "$(sed -E 's/ in [0-9]+ ms//g' <<<"$out")" "$rc"
}

# The anycast check, logging in over RADIUS and TACACS+.
anycast_checks() {
    echo "-- The anycast check, over RADIUS and TACACS+"
    check "both logins" "ACCEPT; TACACS+ PASS exit 0" "$(acheck)"
    check "RADIUS only, without TACACS_KEY" "ACCEPT exit 0" "$(acheck 'TACACS_KEY=')"
    "$Y" "${B[@]}" service disable "svc.anycast-$H" >/dev/null
    check "its service account disabled" "ACCEPT; TACACS+ FAIL: No such user exit 1" "$(acheck)"
    "$Y" "${B[@]}" service enable "svc.anycast-$H" >/dev/null
    "$Y" "${B[@]}" access delete anycast-check localhost >/dev/null
    changed
    check "its group without access to localhost" "ACCEPT; TACACS+ FAIL: No such user exit 1" "$(acheck)"
    "$Y" "${B[@]}" access set anycast-check localhost 1 >/dev/null
    changed
    check "with access again" "ACCEPT; TACACS+ PASS exit 0" "$(acheck)"
    printf 'another-password-1\n' | "$Y" "${B[@]}" service password "svc.anycast-$H" >/dev/null
    check "another password in the database" "ACCEPT; TACACS+ FAIL: Bad Password exit 1" "$(acheck)"
    "$A" enroll-tacacs 2>/dev/null | "$Y" "${B[@]}" service password "svc.anycast-$H" >/dev/null
    check "a new one from enroll-tacacs, set with 'service password'" "ACCEPT; TACACS+ PASS exit 0" "$(acheck)"
    check "a wrong TACACS_KEY" "ACCEPT; TACACS+ BAD REPLY (wrong TACACS_KEY?) exit 1" "$(acheck 'TACACS_KEY=wrong-key')"
    check "nothing on TACACS_PORT" "ACCEPT; TACACS+ NO REPLY: Connection refused exit 1" "$(acheck 'TACACS_PORT=50')"
    check "an address Radiator doesn't listen on" \
        "ACCEPT, but Radiator does not listen on 127.0.0.154 port 1812; TACACS+ PASS, but Radiator does not listen on 127.0.0.154 TCP port 49 exit 1" \
        "$(acheck 'ADDRESSES="127.0.0.153 127.0.0.154"')"
    check "its TACACS+ account, from a device: refused" FAIL \
        "$(tac "${CORE[@]}" authen "svc.anycast-$H" "$(sed -n 's/^password=//p' /var/lib/yubikey-anycast/tacacs)")"
    check "its TACACS+ account over RADIUS, from a device: refused" REJECT \
        "$(rad 127.0.0.11 core-secret "svc.anycast-$H" "$(sed -n 's/^password=//p' /var/lib/yubikey-anycast/tacacs)")"
    check "only those two in logins.log" "tacacs refused|radius refused" \
        "$(records logins protocol event user | sed -n "s/ svc\.anycast-$H\$//p" | paste -sd'|')"
    aside logins
}

# The requests of other types of device, and the answers that the rules and
# the RADIUS reply in the guide's "Settings for each type of device" give.
device_types() {
    local r
    echo "-- Other types of device"
    "$Y" "${B[@]}" access set netadmins mixed 15 -r 'cisco-avpair="shell:priv-lvl=15",cisco-avpair="shell:roles=\"network-admin\"",Juniper-Local-User-Name=netadmins,Aruba-Admin-Role=administrators,PaloAlto-Admin-Role=superuser,Infoblox-Group-Info=netadmins,Service-Type=Administrative-User,Cisco-VPN-Privilege-Level=15' >/dev/null
    check "Junos, with no rules: refused" FAIL "$(tac "${MIXED[@]}" author alice 'service=junos-exec')"
    for r in 'permit service=shell' 'permit service=junos-exec {local-user-name=netadmins}' \
             'permit service=PaloAlto {PaloAlto-Admin-Role=superuser}' 'permit service=infoblox {infoblox-admin-group=netadmins}'; do
        "$Y" "${B[@]}" rule add netadmins mixed "$r" >/dev/null
    done
    changed
    check "Junos" "PASS_ADD local-user-name=netadmins" "$(tac "${MIXED[@]}" author alice 'service=junos-exec')"
    check "PAN-OS" "PASS_ADD PaloAlto-Admin-Role=superuser" "$(tac "${MIXED[@]}" author alice 'service=PaloAlto,protocol=firewall')"
    check "Infoblox" "PASS_ADD infoblox-admin-group=netadmins" "$(tac "${MIXED[@]}" author alice 'service=infoblox')"
    check "IOS, in the same device group: exec" "PASS_ADD priv-lvl=15" "$(tac "${MIXED[@]}" author alice 'service=shell,cmd*')"
    check "IOS: a command" PASS_ADD "$(tac "${MIXED[@]}" author alice 'service=shell,cmd=reload,cmd-arg=<cr>')"
    check "NX-OS: exec, a privilege level but no role" "PASS_ADD priv-lvl=15" \
        "$(tac "${MIXED[@]}" author alice 'service=shell,cmd=,cisco-av-pair*,shell:roles*')"
    check "a service with no rule: refused" FAIL "$(tac "${MIXED[@]}" author alice 'service=ppp,protocol=ip')"
    check "RADIUS: one reply for every type" \
        'ACCEPT cisco-avpair="shell:priv-lvl=15" cisco-avpair="shell:roles="network-admin"" Juniper-Local-User-Name="netadmins" Aruba-Admin-Role="administrators" PaloAlto-Admin-Role="superuser" Infoblox-Group-Info="netadmins" Service-Type=Administrative-User Cisco-VPN-Privilege-Level=15' \
        "$(rad 127.0.0.13 mixed-secret alice "s3cr3t:$(alice)")"
    "$Y" "${B[@]}" access delete netadmins mixed >/dev/null
}

# Roles: what each platform gets, over RADIUS and TACACS+; a device with no
# platform, and its switches; a role that a platform has no name for.
typed() { rad "127.0.0.$1" typed-secret "$2" "$3"; }
roles() {
    local i r want
    local -A radius=([ios]='cisco-avpair="shell:priv-lvl=15"' [nxos]='cisco-avpair="shell:roles="network-admin""'
        [asa]='Service-Type=Administrative-User Cisco-VPN-Privilege-Level=15' [junos]='Juniper-Local-User-Name="NET-ADMIN"'
        [aoscx]='Aruba-Admin-Role="administrators"' [panos]='PaloAlto-Admin-Role="superuser"'
        [infoblox]='Infoblox-Group-Info="netadmins"' [wti]='WTI-Super=3' [linux]='')
    echo "-- Roles and platforms"
    "$Y" "${B[@]}" access set netadmins typed admin >/dev/null
    "$Y" "${B[@]}" access set backup typed read-only >/dev/null
    check "a Junos device, with no name for the role: RADIUS refused" REJECT "$(typed 34 alice "s3cr3t:$(alice)")"
    check "and TACACS+" FAIL "$(tac 127.0.0.34 typed-key authen alice "s3cr3t:$(alice)")"
    "$Y" "${B[@]}" role name admin junos NET-ADMIN >/dev/null
    "$Y" "${B[@]}" role name admin infoblox netadmins >/dev/null
    changed
    for i in "${!TYPED[@]}"; do
        want=${radius[${TYPED[i]}]}
        check "admin on ${TYPED[i]}: RADIUS" "ACCEPT${want:+ $want}" "$(typed $((31 + i)) alice "s3cr3t:$(alice)")"
    done
    check "read-only on ios" 'ACCEPT cisco-avpair="shell:priv-lvl=1"' "$(typed 31 svc.backup backup-password-1)"
    check "read-only on wti" 'ACCEPT WTI-Super=0' "$(typed 38 svc.backup backup-password-1)"
    check "read-only on linux, where RADIUS says yes or no only" ACCEPT "$(typed 39 svc.backup backup-password-1)"
    check "read-only on infoblox, with no name: refused" REJECT "$(typed 37 svc.backup backup-password-1)"

    # Over TACACS+ the request says what the device is, platform or not.
    "$Y" "${B[@]}" access set netadmins mixed admin >/dev/null
    "$Y" "${B[@]}" access set backup mixed read-only >/dev/null
    for r in 'IOS|service=shell,cmd*|priv-lvl=15' 'NX-OS|service=shell,cmd=,cisco-av-pair*,shell:roles*|priv-lvl=15 shell:roles*network-admin' \
             'Junos|service=junos-exec|local-user-name=NET-ADMIN' 'PAN-OS|service=PaloAlto,protocol=firewall|PaloAlto-Admin-Role=superuser' \
             'Infoblox|service=infoblox|infoblox-admin-group=netadmins' 'WTI|service=wti,protocol=tcp|priv-lvl=15'; do
        IFS='|' read -r i r want <<<"$r"
        check "admin over TACACS+, no platform: $i" "PASS_ADD $want" "$(tac "${MIXED[@]}" author alice "$r")"
    done
    check "admin: reload" PASS_ADD "$(tac "${MIXED[@]}" author alice 'service=shell,cmd=reload,cmd-arg=<cr>')"
    check "read-only: show" PASS_ADD "$(tac "${MIXED[@]}" author svc.backup 'service=shell,cmd=show,cmd-arg=version,cmd-arg=<cr>')"
    check "read-only: reload" FAIL "$(tac "${MIXED[@]}" author svc.backup 'service=shell,cmd=reload,cmd-arg=<cr>')"
    check "read-only: a Junos login, with no name for the role" FAIL "$(tac "${MIXED[@]}" author svc.backup 'service=junos-exec')"

    # RADIUS with no platform: the lines that are on.
    check "admin over RADIUS, no platform: every line but asa's" \
        'ACCEPT cisco-avpair="shell:priv-lvl=15" cisco-avpair="shell:roles*"network-admin"" Juniper-Local-User-Name="NET-ADMIN" Aruba-Admin-Role="administrators" PaloAlto-Admin-Role="superuser" Infoblox-Group-Info="netadmins" WTI-Super=3' \
        "$(rad 127.0.0.13 mixed-secret alice "s3cr3t:$(alice)")"
    for i in nxos junos panos infoblox wti; do "$Y" "${B[@]}" platform off $i >/dev/null; done
    "$Y" "${B[@]}" platform on asa >/dev/null
    check "the next login, with five off and asa on" \
        'ACCEPT cisco-avpair="shell:priv-lvl=15" Service-Type=Administrative-User Cisco-VPN-Privilege-Level=15 Aruba-Admin-Role="administrators"' \
        "$(rad 127.0.0.13 mixed-secret alice "s3cr3t:$(alice)")"
    check "a wti device still gets its own" 'ACCEPT WTI-Super=3' "$(typed 38 alice "s3cr3t:$(alice)")"
    check "no errors in Radiator's log" "" "$(grep -E 'ERR|Bad attribute|no such attribute' "$LOG" | grep -v 'Bad Key?')"
    for r in 'netadmins typed' 'netadmins mixed' 'backup typed' 'backup mixed'; do
        # shellcheck disable=SC2086  # two arguments
        "$Y" "${B[@]}" access delete $r >/dev/null
    done
}

# A platform of the site's own, over RADIUS and TACACS+: a role with a name
# there, and one without. Its TACACS+ rule answers for its own service only.
own_platform() {
    local r x out
    local every='ACCEPT cisco-avpair="shell:priv-lvl=15" cisco-avpair="shell:roles*"network-admin"" Aruba-Admin-Role="administrators" PaloAlto-Admin-Role="superuser" WTI-Super=3'
    local acme='Acme-Admin-Role="superuser" Acme-Note="it'"'"'s 50%, "15" c:\dir"'
    local read_only=('service=shell,cmd*' 'service=shell,cmd=show,cmd-arg=version,cmd-arg=<cr>' 'service=shell,cmd=reload,cmd-arg=<cr>'
        'service=shell,cmd=configure,cmd-arg=terminal' 'service=shell' 'service=junos-exec' 'service=PaloAlto,protocol=firewall' 'service=infoblox'
        'service=wti' 'service=ppp,protocol=ip' 'service=acm' 'service=acmee' 'service=Acme' 'cmd=reload,service=acme')
    echo "-- A platform of the site's own"
    for r in 'admin junos' 'admin infoblox'; do
        # shellcheck disable=SC2086  # two arguments
        "$Y" "${B[@]}" role name $r '' >/dev/null
    done
    "$Y" "${B[@]}" platform off asa >/dev/null
    for r in nxos junos panos infoblox wti; do "$Y" "${B[@]}" platform on $r >/dev/null; done
    for r in typed mixed; do
        "$Y" "${B[@]}" access set netadmins $r admin >/dev/null
        "$Y" "${B[@]}" access set backup $r read-only >/dev/null
    done
    changed
    for r in "${read_only[@]}"; do tac "${MIXED[@]}" author svc.backup "$r"; done >/tmp/before
    "$Y" "${B[@]}" platform add acme -r 'Acme-Admin-Role="<role>",Acme-Note="it'"'"'s 50%%, \"<level>\" c:\dir",Acme-Unknown=1' \
        -t 'permit service=acme {role=<role> level=<level> note*it'"'"'s,50}' >/dev/null
    check "admin, with no name there yet: RADIUS refused" REJECT "$(typed 40 alice "s3cr3t:$(alice)")"
    "$Y" "${B[@]}" role name admin acme superuser >/dev/null
    changed
    check "admin: RADIUS, without the attribute that no dictionary has" "ACCEPT $acme" "$(typed 40 alice "s3cr3t:$(alice)")"
    check "Radiator's log names that attribute" yes "$(grep -q 'No such attribute Acme-Unknown' "$LOG" && echo yes)"
    check "read-only, with no name there: RADIUS refused" REJECT "$(typed 40 svc.backup backup-password-1)"
    check "and TACACS+" FAIL "$(tac 127.0.0.40 typed-key authen svc.backup backup-password-1)"
    check "and its service, from a device with no platform" FAIL "$(tac "${MIXED[@]}" author svc.backup 'service=acme')"
    check "a device with no platform gets its attributes too, the last" "$every $acme" "$(rad 127.0.0.13 mixed-secret alice "s3cr3t:$(alice)")"
    check "an ios device still gets only its own" 'ACCEPT cisco-avpair="shell:priv-lvl=15"' "$(typed 31 alice "s3cr3t:$(alice)")"
    check "admin over TACACS+" "PASS_ADD role=superuser level=15" "$(tac 127.0.0.40 typed-key author alice 'service=acme')"
    check "the same, when the device asks for the optional attribute" "PASS_ADD role=superuser level=15 note*it's,50" \
        "$(tac "${MIXED[@]}" author alice 'service=acme,note*')"
    "$Y" "${B[@]}" role name read-only acme 7 >/dev/null
    changed
    check "read-only, with a number for its name" "PASS_ADD role=7 level=1" "$(tac "${MIXED[@]}" author svc.backup 'service=acme')"
    for r in "${read_only[@]}"; do tac "${MIXED[@]}" author svc.backup "$r"; done >/tmp/after
    check "read-only: ${#read_only[@]} other services and commands, answered as without it" "" "$(diff /tmp/before /tmp/after)"
    check "of them, allowed: the exec of a shell, show, PAN-OS and WTI" 4 "$(grep -c '^PASS' /tmp/after)"
    "$Y" "${B[@]}" platform off acme >/dev/null
    check "off: a device with no platform gets the others'" "$every" "$(rad 127.0.0.13 mixed-secret alice "s3cr3t:$(alice)")"
    check "and its own device still gets them" "ACCEPT $acme" "$(typed 40 alice "s3cr3t:$(alice)")"
    x=$(printf 'x%.0s' {1..247})
    "$Y" "${B[@]}" platform add --update acme -r "Acme-Note=\"$x\"" -t "permit service=acme {a=xxxxxx$x b=1}" >/dev/null
    changed
    out=$(typed 40 alice "s3cr3t:$(alice)")
    check "the longest value that it takes, over RADIUS" 'ACCEPT Acme-Note="", 247 x' "${out//x/}, $(tr -cd x <<<"$out" | wc -c) x"
    out=$(tac 127.0.0.40 typed-key author alice 'service=acme')
    check "and over TACACS+" "PASS_ADD a= b=1, 253 x" "${out//x/}, $(tr -cd x <<<"$out" | wc -c) x"
    "$Y" "${B[@]}" platform delete acme >/dev/null
    changed
    check "deleted: its device gets what one with no platform gets" "$every" "$(typed 40 alice "s3cr3t:$(alice)")"
    check "and its service is refused" FAIL "$(tac 127.0.0.40 typed-key author alice 'service=acme')"
    check "no errors in Radiator's log" "" "$(grep -E 'ERR|Bad attribute|no such attribute' "$LOG" | grep -v 'Bad Key?')"
    for r in 'netadmins typed' 'netadmins mixed' 'backup typed' 'backup mixed'; do
        # shellcheck disable=SC2086  # two arguments
        "$Y" "${B[@]}" access delete $r >/dev/null
    done
}

# The records (yubikey-record.pl), and what may not break them.
record_files() {
    local i long pids=()
    echo "-- The records"
    aside logins
    tac "${CORE[@]}" authen alice "s3cr3t:$(alice)" >/dev/null
    tac "${CORE[@]}" authen bob "s3cr3t:$(bob)" >/dev/null
    tac "${CORE[@]}" authen svc.backup wrong-password-1 >/dev/null
    rad 127.0.0.11 core-secret svc.backup backup-password-1 >/dev/null
    rad 127.0.0.11 core-secret alice "s3cr3t:$(alice)x" >/dev/null
    check "logins: accepted and refused, TACACS+ and RADIUS, people and service accounts" \
        "tacacs accepted alice - 198.51.100.7|tacacs refused bob No such user 198.51.100.7|tacacs refused svc.backup Bad Password 198.51.100.7|radius accepted svc.backup - 987654321|radius refused alice Bad Yubikey password format 987654321" \
        "$(records logins protocol event user reason from | paste -sd'|')"
    aside logins
    tac ::1 other-key authen svc.backup backup-password-1 >/dev/null
    tac "${CORE[@]}" authen $'j\xfcrg "q"\n' x >/dev/null
    check "an IPv6 device; a name with a byte that isn't UTF-8, quotes and a line break" '::1 svc.backup|127.0.0.11 j\\xFCrg "q"\n' \
        "$(records logins device user | paste -sd'|')"
    aside logins
    for i in $(seq 5); do tac "${CORE[@]}" authen svc.backup wrong-password-1 >/dev/null; done
    check "one login refused 5 times: 5 lines, none equal to another" "5 5" \
        "$(records logins user | grep -cx svc.backup) $(LC_ALL=C sort -u "$RECORDS/logins.log" | wc -l)"
    aside logins

    tac "${CORE[@]}" acct alice stop 'task_id=8,service=shell,priv-lvl=15,cmd=show,cmd-arg=ip,cmd-arg=arp,cmd-arg=<cr>' >/dev/null
    tac "${CORE[@]}" acct alice stop 'task_id=9,service=shell,priv-lvl=15,cmd=show ip arp <cr>' >/dev/null
    tac "${CORE[@]}" acct alice update 'task_id=7,service=shell' >/dev/null
    check "TACACS+: a command, its arguments apart or not; an update" "stop show ip arp|stop show ip arp|update -" \
        "$(records tacacs event command | paste -sd'|')"
    aside tacacs
    long=$(printf ',cmd-arg=%0230d' $(seq 84))
    tac "${CORE[@]}" acct alice stop "task_id=9,service=shell,cmd=banner$long" >/dev/null
    check "a command of 19 KB: cut, in a line of 8000 bytes" "8000 stop alice - True" \
        "$(wc -c <"$RECORDS/tacacs.log") $(records tacacs event user avpairs cut)"
    aside tacacs
    # Radiator's four processes write to the same files at the same time.
    long=$(printf ',cmd-arg=%0200d' $(seq 15))
    for i in $(seq 60); do
        tac "${CORE[@]}" acct "user$i" stop "task_id=$i,cmd=banner$long" >/dev/null & pids+=($!)
        tac "${CORE[@]}" authen "svc.user$i" x >/dev/null & pids+=($!)
    done
    wait "${pids[@]}"
    check "120 records at once: a line for each, whole" "60 60" \
        "$(records tacacs user | grep -xE 'user[0-9]+' | sort -u | wc -l) $(records logins user | grep -xE 'svc\.user[0-9]+' | sort -u | wc -l)"
    aside tacacs logins
}

# Every check, against the database Radiator is using now.
logins() {
    local o r
    echo "-- TACACS+: login, then authorizations answered by any farm process"
    check "alice on a core switch, then 8 exec authorizations at once" "PASS 8" \
        "$(burst "${CORE[@]}" alice "s3cr3t:$(alice)")"
    check "an authorization with no login before it (Authorize-Only)" "PASS_ADD priv-lvl=15" \
        "$(tac "${CORE[@]}" author alice 'service=shell,cmd*')"
    check "the same, with an empty cmd= (exec on some devices)" "PASS_ADD priv-lvl=15" \
        "$(tac "${CORE[@]}" author alice 'service=shell,cmd=')"

    "$Y" "${B[@]}" access set netadmins localhost 1 >/dev/null
    r=$(perl /opt/radiator/radiator/goodies/tacacsplustest -s 127.0.0.1 -key local-test-key \
            -user alice -password "s3cr3t:$(alice)" -noacct -notrace; echo "exit $?")
    check "the guide's test with Radiator's tacacsplustest" "OK OK exit 0" "$(paste -sd ' ' <<<"$r")"
    "$Y" "${B[@]}" access delete netadmins localhost >/dev/null

    echo "-- TACACS+: commands"
    check "alice: show on core" PASS_ADD "$(tac "${CORE[@]}" author alice 'service=shell,cmd=show,cmd-arg=version,cmd-arg=<cr>')"
    check "alice: reload on core (denied by rule)" FAIL "$(tac "${CORE[@]}" author alice 'service=shell,cmd=reload,cmd-arg=<cr>')"
    check "alice: reload on access (no rules: every command)" PASS_ADD \
        "$(tac "${ACCESS[@]}" author alice 'service=shell,cmd=reload,cmd-arg=<cr>')"
    check "alice: a service other than shell" FAIL "$(tac "${CORE[@]}" author alice 'service=ppp,protocol=ip')"

    echo "-- TACACS+: device groups"
    check "bob on core: refused" FAIL "$(tac "${CORE[@]}" authen bob "s3cr3t:$(bob)")"
    check "bob on access" PASS "$(tac "${ACCESS[@]}" authen bob "s3cr3t:$(bob)")"
    check "bob: exec on access" "PASS_ADD priv-lvl=1" "$(tac "${ACCESS[@]}" author bob 'service=shell,cmd*')"
    check "bob: show on access" PASS_ADD "$(tac "${ACCESS[@]}" author bob 'service=shell,cmd=show,cmd-arg=interfaces,cmd-arg=<cr>')"
    check "bob: configure on access (denied)" FAIL \
        "$(tac "${ACCESS[@]}" author bob 'service=shell,cmd=configure,cmd-arg=terminal,cmd-arg=<cr>')"
    check "bob: exec on core, no login (a proper FAIL)" FAIL "$(tac "${CORE[@]}" author bob 'service=shell,cmd*')"
    check "bob: a command on core, no login" FAIL "$(tac "${CORE[@]}" author bob 'service=shell,cmd=show,cmd-arg=version,cmd-arg=<cr>')"
    check "an unknown user: exec" FAIL "$(tac "${CORE[@]}" author nobody 'service=shell,cmd*')"
    check "carol (helpdesk and netadmins) on access: the more privileged group" "PASS_ADD priv-lvl=15" \
        "$(tac "${ACCESS[@]}" author carol 'service=shell,cmd*')"
    check "alice on the second core switch, with its own key" PASS "$(tac "${CORE2[@]}" authen alice "s3cr3t:$(alice)")"
    check "the second core switch with the first one's key: no answer" ERROR \
        "$(tac 127.0.0.12 core-key authen alice "s3cr3t:$(alice)")"
    check "alice from an unlisted device (catch-all)" PASS "$(tac "${OTHER[@]}" authen alice "s3cr3t:$(alice)")"
    check "alice: exec there" "PASS_ADD priv-lvl=1" "$(tac "${OTHER[@]}" author alice 'service=shell,cmd*')"
    check "bob from an unlisted device: refused" FAIL "$(tac "${OTHER[@]}" authen bob "s3cr3t:$(bob)")"

    echo "-- TACACS+: service account"
    check "svc.backup on core" PASS "$(tac "${CORE[@]}" authen svc.backup backup-password-1)"
    check "svc.backup, wrong password" FAIL "$(tac "${CORE[@]}" authen svc.backup backup-password-2)"
    check "svc.backup: copy" PASS_ADD "$(tac "${CORE[@]}" author svc.backup 'service=shell,cmd=copy,cmd-arg=running-config,cmd-arg=tftp:')"
    check "svc.backup: show running-config" PASS_ADD \
        "$(tac "${CORE[@]}" author svc.backup 'service=shell,cmd=show,cmd-arg=running-config,cmd-arg=<cr>')"
    check "svc.backup: show version (denied)" FAIL \
        "$(tac "${CORE[@]}" author svc.backup 'service=shell,cmd=show,cmd-arg=version,cmd-arg=<cr>')"
    check "svc.backup on access: refused" FAIL "$(tac "${ACCESS[@]}" authen svc.backup backup-password-1)"
    "$Y" "${B[@]}" service disable svc.backup >/dev/null
    check "svc.backup, disabled" FAIL "$(tac "${CORE[@]}" authen svc.backup backup-password-1)"
    "$Y" "${B[@]}" service enable svc.backup >/dev/null

    echo "-- TACACS+: enable, accounting"
    o=$(alice)
    check "alice: enable with a new OTP" PASS "$(tac "${CORE[@]}" authen alice "s3cr3t:$o" enable)"
    check "alice: enable with the same OTP again" FAIL "$(tac "${CORE[@]}" authen alice "s3cr3t:$o" enable)"
    check "accounting start" SUCCESS "$(tac "${CORE[@]}" acct alice start)"
    check "accounting stop" SUCCESS "$(tac "${CORE[@]}" acct alice stop)"
    sleep 0.3
    check "both written to tacacs.log" \
        "accounting tacacs start alice 127.0.0.11 core 198.51.100.7 77 ['task_id=7', 'service=shell']|accounting tacacs stop alice 127.0.0.11 core 198.51.100.7 77 ['task_id=7', 'service=shell']" \
        "$(records tacacs type protocol event user device device_group from session avpairs | paste -sd'|')"
    check "RADIUS accounting, a start and a stop: answered" "2 2" \
        "$(for u in alice svc.backup; do
               perl "$RAD/radpwtst" -s 127.0.0.1 -secret core-secret -bind_address 127.0.0.11 -acct_port 1813 -noauth -user "$u" 2>&1 | grep -c '^OK'
           done | paste -sd ' ')"
    check "written to radius.log, for both kinds of account" \
        "accounting radius start alice 127.0.0.11 core|accounting radius stop alice 127.0.0.11 core|accounting radius start svc.backup 127.0.0.11 core|accounting radius stop svc.backup 127.0.0.11 core" \
        "$(records radius type protocol event user device device_group | paste -sd'|')"
    perl "$RAD/radpwtst" -s 127.0.0.1 -secret core-secret -bind_address 127.0.0.11 -acct_port 1813 -noauth -nostart -user alice \
        -session_time 3725 -input_octets 5 -output_octets 7 Acct-Input-Gigawords=2 >/dev/null 2>&1
    check "the stop of a session has its time and bytes, over 4 GB too; the start has none" "start - - -|stop 1000 20000 30000|stop 3725 8589934597 7" \
        "$(records radius user event session_time bytes_in bytes_out | sed -n 's/^alice //p' | paste -sd'|')"
    check "and not to tacacs.log" 2 "$(wc -l <"$RECORDS/tacacs.log")"
    aside tacacs radius

    echo "-- RADIUS"
    check "alice on core: the group's reply attributes" 'ACCEPT cisco-avpair="shell:priv-lvl=15"' \
        "$(rad 127.0.0.11 core-secret alice "s3cr3t:$(alice)")"
    check "bob on core: refused" REJECT "$(rad 127.0.0.11 core-secret bob "s3cr3t:$(bob)")"
    check "bob on access" 'ACCEPT cisco-avpair="shell:priv-lvl=1"' "$(rad 127.0.0.21 access-secret bob "s3cr3t:$(bob)")"
    check "alice on access (no reply attributes)" ACCEPT "$(rad 127.0.0.21 access-secret alice "s3cr3t:$(alice)")"
    check "alice from an unlisted device" ACCEPT "$(rad 127.0.0.99 other-secret alice "s3cr3t:$(alice)")"
    check "svc.backup on core" ACCEPT "$(rad 127.0.0.11 core-secret svc.backup backup-password-1)"
    check "Authorize-Only from a RADIUS client: refused" REJECT \
        "$(rad 127.0.0.11 core-secret alice whatever Authorize-Only)"
    check "the anycast check's user, from this server: no group needed" ACCEPT \
        "$(rad 127.0.0.1 local-test-secret anycast-test "s3cr3t:$(/repo/tests/make-otp.sh vvccccbbcdei 4a6f8e2d1c3e $K1 "$(next)" 0)")"
    check "the anycast check's user, from a device: refused" REJECT \
        "$(rad 127.0.0.11 core-secret anycast-test "s3cr3t:$(/repo/tests/make-otp.sh vvccccbbcdei 4a6f8e2d1c3e $K1 "$(next)" 0)")"

    echo "-- Changes in the database apply within 2 s, to sessions already open"
    # Radiator keeps the answer to a login or an authorization until its
    # next whole second (AuthorizationTimeout 0); changed() waits that out.
    "$Y" "${B[@]}" access set helpdesk core 5 >/dev/null
    check "bob on core, after 'access set helpdesk core 5'" PASS "$(tac "${CORE[@]}" authen bob "s3cr3t:$(bob)")"
    check "bob: exec there" "PASS_ADD priv-lvl=5" "$(tac "${CORE[@]}" author bob 'service=shell,cmd*')"
    "$Y" "${B[@]}" access delete helpdesk core >/dev/null
    changed
    check "bob: exec there, after 'access delete'" FAIL "$(tac "${CORE[@]}" author bob 'service=shell,cmd*')"
    "$Y" "${B[@]}" member delete netadmins carol >/dev/null
    changed
    check "carol on access, after leaving netadmins: helpdesk's level" "PASS_ADD priv-lvl=1" \
        "$(tac "${ACCESS[@]}" author carol 'service=shell,cmd*')"
    "$Y" "${B[@]}" member add netadmins carol >/dev/null
    check "alice logs in on core" PASS "$(tac "${CORE[@]}" authen alice "s3cr3t:$(alice)")"
    "$Y" "${B[@]}" disable alice >/dev/null
    changed
    check "alice: a command, after 'disable alice'" FAIL "$(tac "${CORE[@]}" author alice 'service=shell,cmd=show,cmd-arg=version,cmd-arg=<cr>')"
    "$Y" "${B[@]}" enable alice >/dev/null
    changed
    check "alice: a command, after 'enable alice'" PASS_ADD "$(tac "${CORE[@]}" author alice 'service=shell,cmd=show,cmd-arg=version,cmd-arg=<cr>')"
    r=$(grep -E 'ERR|Bad attribute' "$LOG" | grep -v 'Bad Key?')
    check "no errors in Radiator's log (but the wrong key's)" "" "$r"
}

# yubikey-health.sh, as root, with the anycast check's settings and service
# account (as on a server): the logins over RADIUS and TACACS+, each with a
# time, Radiator, and PostgreSQL, in each format. Then a wrong password;
# without the account, a Status-Server request; and as another user. (The
# anycast check doesn't run here, and the container has no clock service.)
health_checks() {
    local out rc
    echo "-- yubikey-health.sh"
    printf '%s\n' 'ADDRESSES=127.0.0.153' 'SECRET=local-test-secret' 'TACACS_KEY=local-test-key' >/etc/radiator/anycast.conf
    chmod 600 /etc/radiator/anycast.conf
    printf 'SKIP="anycast clock"\n' >/etc/radiator/health.conf
    out=$(/repo/yubikey-health.sh); rc=$?
    check "the table: OK, exit 0" "$H: OK - all 8 checks pass, exit 0" "$(head -1 <<<"$out"), exit $rc"
    check "RADIUS: the service account's login, with a time" yes \
        "$(grep -Eq "^RADIUS +OK +[0-9]+ ms +svc\.anycast-$H at 127\.0\.0\.1:1812: ACCEPT$" <<<"$out" && echo yes || echo "$out")"
    check "TACACS+: its login and authorization, with a time" yes \
        "$(grep -Eq "^TACACS\+ +OK +[0-9]+ ms +svc\.anycast-$H at 127\.0\.0\.1:49: PASS$" <<<"$out" && echo yes || echo "$out")"
    check "Radiator: listening at 127.0.0.1 and the anycast address" yes \
        "$(grep -Eq '^Radiator +OK +listening +on UDP 1812 and 1813, TCP 49, at 127\.0\.0\.1, 127\.0\.0\.153$' <<<"$out" && echo yes || echo "$out")"
    check "PostgreSQL: the primary, with no standby" yes \
        "$(grep -Eq "^PostgreSQL +OK +primary +accepting connections; standbys: none; [0-9]+ of [0-9]+ connections; version $POSTGRESQL\.[0-9]+$" <<<"$out" \
            && echo yes || echo "$out")"
    out=$(/repo/yubikey-health.sh -f nagios); rc=$?
    check "Nagios: one line, OK, the times as performance data, exit 0" yes \
        "$([[ $rc == 0 && $(wc -l <<<"$out") == 1 \
              && $out =~ ^'YUBIKEY OK - all 8 checks pass | radius='[0-9]+'ms;500;2000;0 tacacs='[0-9]+'ms;500;2000;0 ' ]] && echo yes || echo "$out")"
    out=$(/repo/yubikey-health.sh -f checkmk); rc=$?
    check "Checkmk: a line for each check, each OK, exit 0" "8 8 0" \
        "$(wc -l <<<"$out") $(grep -c '^0 "radiator-yubikey [A-Za-z+]*" ' <<<"$out") $rc"
    check "Checkmk: the RADIUS login's time as a metric" yes \
        "$(grep -Eq '^0 "radiator-yubikey RADIUS" radius=[0-9]+;500;2000;0 [0-9]+ ms: ' <<<"$out" && echo yes || echo "$out")"
    printf 'SKIP="anycast clock"\nACCOUNT=svc.anycast-%s\nPASSWORD=wrong-password-1\n' "$H" >/etc/radiator/health.conf
    out=$(/repo/yubikey-health.sh -f nagios); rc=$?
    check "a wrong password: both logins refused, CRITICAL, exit 2" "YUBIKEY CRITICAL - RADIUS: svc.anycast-$H at 127.0.0.1:1812: REJECT: Bad Password; TACACS+: svc.anycast-$H at 127.0.0.1:49: FAIL: Bad Password, exit 2" \
        "${out%% | *}, exit $rc"
    # (Without an account, the TACACS+ row is UNKNOWN: left out.)
    printf 'SKIP="anycast clock TACACS+"\n' >/etc/radiator/health.conf
    mv /var/lib/yubikey-anycast/tacacs /var/lib/yubikey-anycast/tacacs.off
    out=$(/repo/yubikey-health.sh -f checkmk); rc=$?
    mv /var/lib/yubikey-anycast/tacacs.off /var/lib/yubikey-anycast/tacacs
    check "without an account: Radiator answers a Status-Server request, exit 0" yes \
        "$(grep -Eq '^0 "radiator-yubikey RADIUS" radius=[0-9]+;500;2000;0 [0-9]+ ms: Status-Server at 127\.0\.0\.1:1812 \(no service account to log in with\): ACCEPT$' <<<"$out" \
            && [[ $rc == 0 ]] && echo yes || echo "$out exit $rc")"
    printf 'SKIP="anycast clock"\n' >/tmp/health.conf
    chmod 644 /tmp/health.conf
    out=$(su nobody -s /bin/sh -c '/repo/yubikey-health.sh -c /tmp/health.conf -f nagios'); rc=$?
    check "as another user: the logins need root, UNKNOWN, exit 3" yes \
        "$([[ $rc == 3 && $out == 'YUBIKEY UNKNOWN - RADIUS: needs root to read /etc/radiator/anycast.conf (or SECRET in /tmp/health.conf); TACACS+: needs root'* ]] \
            && echo yes || echo "$out exit $rc")"
    rm -f /etc/radiator/health.conf /tmp/health.conf
}

check "radiusd -c accepts radiator-groups.example.conf" ok \
    "$("$Y" config >"$CONF" 2>/dev/null && su radiator -s /bin/sh -c \
        "perl $RAD/radiusd -c -foreground -no_pid_file -config_file /etc/radiator/radiator.conf" >/dev/null 2>&1 && echo ok)"

echo "== SQLite"
"$Y" init --owner radiator:radiator >/dev/null 2>&1
setup_db
setup_anycast
"$Y" config >"$CONF"
start_radiator
logins
record_files
device_types
roles
own_platform
anycast_checks

echo
echo "== PostgreSQL (local socket)"
pg_ctlcluster "$POSTGRESQL" main start
su postgres -c "$Y -b pg init-pg --admin root" >/dev/null
B=(-b pg)
setup_db
setup_anycast
"$Y" "${B[@]}" config >"$CONF"
start_radiator
logins
record_files
device_types
roles
own_platform
anycast_checks
health_checks

echo "-- PostgreSQL restarts, as in a planned switchover: logins wait, then pass"
# The stop cuts off each of Radiator's processes' connection. A login that
# comes while no server takes a connection waits, and Radiator tries again
# every 0.5 s (for up to 5 s), until PostgreSQL is back about a second later:
# in the YubiKey check, the service account's password check and the group
# check alike. Four at once, so that several processes hold one.
pg_ctlcluster "$POSTGRESQL" main stop -m fast
pids=()
{ sleep 1; pg_ctlcluster "$POSTGRESQL" main start; } & pids+=($!)
tac "${CORE[@]}" authen svc.backup backup-password-1 >/tmp/held1 & pids+=($!)
tac "${CORE[@]}" author alice 'service=shell,cmd*' >/tmp/held2 & pids+=($!)
rad 127.0.0.11 core-secret svc.backup backup-password-1 >/tmp/held3 & pids+=($!)
rad 127.0.0.11 core-secret alice "s3cr3t:$(alice)" >/tmp/held4 & pids+=($!)
wait "${pids[@]}"
check "svc.backup over TACACS+" PASS "$(cat /tmp/held1)"
check "an exec authorization for alice (the group check only)" "PASS_ADD priv-lvl=15" "$(cat /tmp/held2)"
check "svc.backup over RADIUS" ACCEPT "$(cat /tmp/held3)"
check "alice over RADIUS" 'ACCEPT cisco-avpair="shell:priv-lvl=15"' "$(cat /tmp/held4)"

echo "-- PostgreSQL stopped"
# Each of Radiator's processes holds the first request it gets for 5 s, as
# above, then refuses it (Radiator counts it as no such user), and keeps
# that answer until its next whole second; after that, with no database server
# answering, it gives no answer (a TACACS+ error), so the device may try
# another server. Which process gets which request varies, so a refusal
# may come after errors. Nothing is allowed. With 4 processes, each
# refusing for at most a second, and about 4 requests a second, at most 16
# of 20 requests are refused.
pg_ctlcluster "$POSTGRESQL" main stop -m fast
changed
for i in $(seq 20); do tac "${CORE[@]}" author alice 'service=shell,cmd*' | cut -d' ' -f1; sleep 0.25; done >/tmp/down
check "20 TACACS+ authorizations, 0.25 s apart: none allowed" 0 "$(grep -c PASS /tmp/down)"
check "...each refused or an error" 20 "$(grep -c -E '^(FAIL|ERROR)$' /tmp/down)"
r=$(paste -sd ' ' /tmp/down)
if [[ $(grep -c '^ERROR$' /tmp/down) -ge 4 ]]; then r=yes; fi
check "...at least 4 errors" yes "$r"
# RADIUS logins stop at the YubiKey check, as without groups: held, then
# rejected (see the guide's Troubleshooting).
for i in $(seq 4); do rad 127.0.0.11 core-secret alice "s3cr3t:$(alice)"; echo; done >/tmp/down
check "4 RADIUS logins: none accepted" 0 "$(grep -c ACCEPT /tmp/down)"
pg_ctlcluster "$POSTGRESQL" main start

echo "-- Every record of this run"
no_secrets

echo
printf 'Radiator %s: %d passed, %d failed\n' \
    "$(dpkg-query -W -f '${Version}' radiator)" "$pass" "$fail"
[[ $fail -eq 0 ]]
