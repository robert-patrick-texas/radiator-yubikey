#!/bin/bash
#
# e2e.sh - Runs inside the container that tests/radiator/run.sh builds, with
# the repository at /repo (read-only). Sets up databases with yubikey-db.sh,
# runs Radiator (radiusd) with the clause from 'yubikey-db.sh config', logs in
# with radpwtst, and checks each answer and Radiator's logged reason against
# the expected one. It also checks that 'yubikey-db.sh verify' reaches the
# same verdict as Radiator, that logins.log has each login with Radiator's
# answer, and that the example wrapper's records work.
# Covers SQLite (with and without Require2Factor), PostgreSQL over the local
# socket and over TLS, a user with two YubiKeys on both, a cutover from
# SQLite to PostgreSQL, the same OTP sent twice at the same moment to
# Radiator's farm (FarmSize, from radiator.example.conf), and a counter save
# whose answer is lost (PostgreSQL).
#
# OTPs come from tests/make-otp.sh: encrypted with openssl, independently of
# both Radiator and verify.

set -uo pipefail

Y=/repo/yubikey-db.sh
# shellcheck source=versions.env
. /repo/versions.env
PGCONF=/etc/postgresql/$POSTGRESQL/main
RAD=/opt/radiator/radiator
DB=/etc/radiator/db/yubicred.db
K1=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
K2=0f1e2d3c4b5a69788796a5b4c3d2e1f0
B=()          # backend options for yubikey-db.sh
VOPTS=()      # verify options that match Radiator's configuration
pass=0 fail=0

# otp PUBLIC_ID PRIVATE_ID AES_KEY COUNTER SESSION: the OTP such a YubiKey types.
otp() {
    /repo/tests/make-otp.sh "$@"
}

# Radiator runs with radiator.example.conf as /etc/radiator/radiator.conf, as
# the guide installs it, and the clause from 'yubikey-db.sh config' as
# /etc/radiator/conf.d/yubikey.conf. "no2fa" removes Require2Factor.
CONF=/etc/radiator/conf.d/yubikey.conf
LOG=/var/log/radiator/radiator.log
LOGINS=/var/log/radiator/records/logins.log
make_conf() {
    "$Y" "${B[@]}" config >"$CONF"
    if [[ ${1-} == no2fa ]]; then sed -i '/^ *Require2Factor/d' "$CONF"; fi
}

# Start radiusd as the packaged systemd unit does (as user radiator), with
# Trace 4 so the tests can read why a login was rejected.
start_radiator() {
    pkill -f radiusd 2>/dev/null
    sleep 0.5
    rm -f "$LOG"
    su radiator -s /bin/sh -c "perl $RAD/radiusd -foreground -no_pid_file -trace 4 -config_file /etc/radiator/radiator.conf" \
        >/tmp/radiusd.out 2>&1 &
    for _ in $(seq 50); do
        grep -qs 'Server started' "$LOG" && return
        sleep 0.2
    done
    echo "radiusd did not start:"; tail -20 "$LOG" /tmp/radiusd.out; exit 1
}

# Radiator's answer to one login: "ACCEPT", or "REJECT: <reason it logged>".
radiator_says() {
    local out before
    before=$(wc -l <"$LOG")
    out=$(perl "$RAD/radpwtst" -s 127.0.0.1 -secret local-test-secret -auth_port 1812 -noacct \
            -user "$1" -password "$2" 2>&1)
    if grep -q '^OK' <<<"$out"; then
        echo ACCEPT
    else
        sleep 0.1
        echo "REJECT: $(tail -n +$((before + 1)) "$LOG" \
                        | grep -o 'Access rejected for [^:]*: .*' | head -1 | sed 's/^[^:]*: //')"
    fi
}

# verify's answer, ACCEPT or REJECT: verify_says USER PASSWORD OTP [live]. It
# runs on a copy of the SQLite database, so it does not use up the OTP,
# unless "live" is given (always for PostgreSQL).
verify_says() {
    local -a db=()
    if [[ ${#B[@]} -eq 0 && ${4-} != live ]]; then
        cp "$DB" /tmp/verify-copy.db
        db=(-d /tmp/verify-copy.db)
    fi
    if printf '%s\n%s\n' "$2" "$3" | "$Y" "${B[@]}" "${db[@]}" verify -u "$1" "${VOPTS[@]}" >/dev/null 2>&1; then
        echo ACCEPT
    else
        echo REJECT
    fi
}

# race LOCK COUNTER: alice sends the OTP for COUNTER twice at the same moment,
# while the shell command LOCK keeps the counters from being saved for 1.5 s,
# so both requests (in two farm processes) read the counters before either
# saves them. Sets ANSWERS to both answers, sorted: "ACCEPT ACCEPT", or
# "ACCEPT NO-ANSWER" when the second save is refused (Radiator then ignores
# the request), and WAITING to the number of Radiator sessions that waited
# on the lock in PostgreSQL.
ANSWERS='' WAITING=''
race() {
    local otp lock a b
    otp=$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 "$2" 0)
    eval "$1" & lock=$!
    sleep 0.3
    one_login "s3cr3t:$otp" >/tmp/race1 & a=$!
    one_login "s3cr3t:$otp" >/tmp/race2 & b=$!
    sleep 0.8
    WAITING=$(su postgres -c "psql -X -At -d yubikey -c \"SELECT count(*) FROM pg_stat_activity
                  WHERE usename = 'radiator' AND wait_event_type = 'Lock'\"" 2>/dev/null)
    wait "$lock" "$a" "$b"
    ANSWERS=$(sort /tmp/race1 /tmp/race2 | paste -sd ' ')
}
one_login() {
    if grep -q '^OK' < <(perl "$RAD/radpwtst" -s 127.0.0.1 -secret local-test-secret -auth_port 1812 -noacct \
            -timeout 6 -user alice -password "$1" 2>&1); then
        echo ACCEPT
    else
        echo NO-ANSWER
    fi
}
PG_LOCK="su postgres -c \"psql -X -q -d yubikey -c \\\"BEGIN; UPDATE yubikeys SET accessed = accessed WHERE username = 'alice'; SELECT pg_sleep(1.5); COMMIT;\\\"\" >/dev/null"
SQLITE_LOCK="su radiator -s /bin/sh -c \"printf 'BEGIN IMMEDIATE;\\n.shell sleep 1.5\\nCOMMIT;\\n' | sqlite3 $DB\""

# check LABEL EXPECTED ACTUAL: count and print one result.
check() {
    if [[ $3 == "$2" ]]; then
        pass=$((pass + 1)); printf 'PASS  %s: %s\n' "$1" "$3"
    else
        fail=$((fail + 1)); printf 'FAIL  %s: expected %s, got %s\n' "$1" "$2" "$3"
    fi
}

# recorded N: the logins in LOGINS after its line N, as "USER ANSWER", with
# the answer as radiator_says gives it. Python's own json reads the lines.
recorded() {
    tail -n "+$(($1 + 1))" "$LOGINS" | python3 -c '
import json, sys
for line in sys.stdin:
    d = json.loads(line)
    print(d["user"], "ACCEPT" if d["event"] == "accepted" else "REJECT: " + d["reason"])' 2>&1
}

# login LABEL EXPECTED USER PASSWORD OTP [nocolon]: ask verify (unless the
# database is PostgreSQL), then Radiator, and check both answers. A login
# that LOGINS doesn't have as Radiator answered it goes to MISSED: only the
# anycast check's logins must not be there.
MISSED=''
login() {
    local label=$1 expected=$2 user=$3 pw=$4 otp=$5 submitted r n want
    submitted=$otp
    if [[ -n $pw ]]; then submitted="$pw:$otp"; fi
    if [[ ${6-} == nocolon ]]; then submitted="$pw$otp"; fi
    if [[ ${#B[@]} -eq 0 ]]; then
        check "$label (verify)" "${expected%%:*}" "$(verify_says "$user" "$pw" "$otp")"
    fi
    n=$(wc -l <"$LOGINS")
    r=$(radiator_says "$user" "$submitted")
    check "$label (Radiator)" "$expected" "$r"
    want="$user $r"
    if [[ $user == anycast-* ]]; then want=''; fi
    # Radiator writes the line after it answers.
    for _ in $(seq 10); do [[ $(wc -l <"$LOGINS") == "$n" ]] || break; sleep 0.05; done
    [[ $(recorded "$n") == "$want" ]] || MISSED+="$label: $(recorded "$n"); "
}

install -m 0640 -o root -g radiator /repo/radiator.example.conf /etc/radiator/radiator.conf
install -m 0644 /repo/yubikey-record.pl /etc/radiator/yubikey-record.pl
install -d -m 2750 -o radiator -g adm "${LOGINS%/*}"
install -m 0640 -o radiator -g adm /dev/null "$LOGINS"

echo "== SQLite, with the clause from 'yubikey-db.sh config' (Require2Factor, CheckSecretId)"
"$Y" init --owner radiator:radiator >/dev/null 2>&1
"$Y" add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $K1 -w s3cr3t -l 'primary, slot 2' >/dev/null
"$Y" -e hex add -u hexie -P vvccccbbcdeg -p 4a6f8e2d1c3c -k $K2 -w s3cr3t >/dev/null
"$Y" add -u otponly -P vvccccbbcdeh -p 4a6f8e2d1c3d -k $K1 --no-password >/dev/null
"$Y" add -u inactive -P vvccccbbcdei -p 4a6f8e2d1c3e -k $K1 -w s3cr3t --inactive >/dev/null
"$Y" add -u truey -P vvccccbbcdej -p 4a6f8e2d1c3f -k $K1 -w s3cr3t >/dev/null
"$Y" add -u falsey -P vvccccbbcdek -p 4a6f8e2d1c40 -k $K1 -w s3cr3t >/dev/null
"$Y" -H clear add -u clearpw -P vvccccbbcdel -p 4a6f8e2d1c41 -k $K1 -w 'plain pw' >/dev/null
# Rows the script would not create: text active values, a 16-character public ID.
sqlite3 "$DB" "UPDATE yubikeys SET active = 'true' WHERE username = 'truey';
    UPDATE yubikeys SET active = 'false' WHERE username = 'falsey';
    INSERT INTO yubikeys SELECT 'longpub', password, 1, created, '', 'vvccccbbcdefghij', '4a6f8e2d1c42', secret, 0, 0, 0, ''
      FROM yubikeys WHERE username = 'alice';"
make_conf
check "radiusd -c accepts radiator.example.conf" "ok" \
    "$(perl "$RAD/radiusd" -c -foreground -no_pid_file -config_file /etc/radiator/radiator.conf >/dev/null 2>&1 && echo ok)"
start_radiator

login "password:OTP"                    ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 1 0)"
login "the same OTP again"              "REJECT: Replay attack detected" alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 1 0)"
login "passwordOTP, no colon"           ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 1 1)" nocolon
login "wrong password"                  "REJECT: Bad static password" alice wrong "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 2 0)"
login "OTP without the password"        "REJECT: Bad static password" alice '' "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 2 1)"
login "OTP made with another AES key"   "REJECT: Bad Yubikey password" alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K2 3 0)"
login "OTP with another private ID"     "REJECT: Bad Yubikey Secret-Id" alice s3cr3t "$(otp vvccccbbcdef 111111111111 $K1 3 0)"
login "trigger bit set (counter 0x8004)" ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 $((0x8004)) 0)"
login "next OTP (counter 5)"            ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 5 0)"
login "AES key stored as hex"           ACCEPT hexie s3cr3t "$(otp vvccccbbcdeg 4a6f8e2d1c3c $K2 1 0)"
login "no stored password"              "REJECT: Bad static password" otponly '' "$(otp vvccccbbcdeh 4a6f8e2d1c3d $K1 1 0)"
login "active=0"                        "REJECT: Yubikey is not active" inactive s3cr3t "$(otp vvccccbbcdei 4a6f8e2d1c3e $K1 1 0)"
login "active='true'"                   ACCEPT truey s3cr3t "$(otp vvccccbbcdej 4a6f8e2d1c3f $K1 1 0)"
login "active='false'"                  ACCEPT falsey s3cr3t "$(otp vvccccbbcdek 4a6f8e2d1c40 $K1 1 0)"
login "password stored in clear text"   ACCEPT clearpw 'plain pw' "$(otp vvccccbbcdel 4a6f8e2d1c41 $K1 1 0)"
# A YubiKey stored for the username DEFAULT logs in no one else: Radiator
# never falls back to a user called DEFAULT for a YubiKey clause, by default
# and with the NoDefault that 'config' writes.
"$Y" add -u DEFAULT -P vvccccbbcdbd -p 4a6f8e2d1c43 -k $K1 -w s3cr3t >/dev/null
login "another user with DEFAULT's YubiKey" "REJECT: Yubikey secret not found in database" \
    mallory s3cr3t "$(otp vvccccbbcdbd 4a6f8e2d1c43 $K1 1 0)"
sed -i '/^ *NoDefault *$/d' "$CONF"
start_radiator
login "...the same without NoDefault (Radiator's default)" "REJECT: Yubikey secret not found in database" \
    mallory s3cr3t "$(otp vvccccbbcdbd 4a6f8e2d1c43 $K1 2 0)"
login "...DEFAULT's YubiKey for DEFAULT itself" ACCEPT DEFAULT s3cr3t "$(otp vvccccbbcdbd 4a6f8e2d1c43 $K1 3 0)"
"$Y" delete DEFAULT >/dev/null
make_conf
start_radiator
login "16-character public ID"          "REJECT: Yubikey secret not found in database" longpub s3cr3t "$(otp vvccccbbcdefghij 4a6f8e2d1c42 $K1 1 0)"
check "UpdateQuery saved counter/low/high" "5|0|0" \
    "$(sqlite3 "$DB" "SELECT counter || '|' || low || '|' || high FROM yubikeys WHERE username = 'alice';")"

# verify saves counters on the live database, and Radiator must accept the next
# OTP: the trigger bit must not be saved as part of the counter.
r=$(printf '%s\n%s\n' s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 $((0x8010)) 0)" | "$Y" verify -u alice 2>&1 | tail -1)
check "verify, trigger bit set (counter 0x8010)" "Accepted. The OTP's counters were saved, so it cannot be used again." "$r"
check "verify saved the counter without the trigger bit" "16" "$(sqlite3 "$DB" "SELECT counter FROM yubikeys WHERE username = 'alice';")"
login "next OTP after verify (counter 17)" ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 17 0)"

echo
echo "== Two YubiKeys for one user (SQLite): Radiator finds the row by user and public ID"
# Each YubiKey has its own row, so its own counters, PIN and active flag.
"$Y" add -u carol -P vvccccbbcdbb -p 4a6f8e2d1c60 -k $K1 -w pin-a -l 'primary, slot 2' >/dev/null
"$Y" add -u carol -P vvccccbbcdbc -p 4a6f8e2d1c61 -k $K2 -w pin-b -l 'spare, slot 2' >/dev/null
login "first YubiKey"                   ACCEPT carol pin-a "$(otp vvccccbbcdbb 4a6f8e2d1c60 $K1 5 0)"
login "second YubiKey, a lower counter" ACCEPT carol pin-b "$(otp vvccccbbcdbc 4a6f8e2d1c61 $K2 1 0)"
login "first YubiKey again"             ACCEPT carol pin-a "$(otp vvccccbbcdbb 4a6f8e2d1c60 $K1 6 0)"
login "second YubiKey's OTP again"      "REJECT: Replay attack detected" carol pin-b "$(otp vvccccbbcdbc 4a6f8e2d1c61 $K2 1 0)"
login "first YubiKey's PIN, second YubiKey" "REJECT: Bad static password" carol pin-a "$(otp vvccccbbcdbc 4a6f8e2d1c61 $K2 2 0)"
login "second YubiKey's PIN, first YubiKey" "REJECT: Bad static password" carol pin-b "$(otp vvccccbbcdbb 4a6f8e2d1c60 $K1 7 0)"
login "another user's YubiKey"          "REJECT: Yubikey secret not found in database" carol pin-a "$(otp vvccccbbcdeg 4a6f8e2d1c3c $K2 2 0)"
check "each YubiKey's counter saved in its own row" "vvccccbbcdbb 6|vvccccbbcdbc 1" \
    "$(sqlite3 "$DB" "SELECT tokenId || ' ' || counter FROM yubikeys WHERE username = 'carol' ORDER BY tokenId;" | paste -sd'|')"
verify_label() {    # verify_label PIN OTP: the label verify shows for carol's YubiKey
    cp "$DB" /tmp/verify-copy.db
    printf '%s\n%s\n' "$1" "$2" | "$Y" -d /tmp/verify-copy.db verify -u carol 2>&1 | sed -n 's/^  label: *//p'
}
check "verify names the YubiKey that typed the OTP" "primary, slot 2|spare, slot 2" \
    "$(verify_label pin-a "$(otp vvccccbbcdbb 4a6f8e2d1c60 $K1 10 0)")|$(verify_label pin-b "$(otp vvccccbbcdbc 4a6f8e2d1c61 $K2 10 0)")"
"$Y" disable carol vvccccbbcdbc >/dev/null 2>&1
login "second YubiKey disabled"         "REJECT: Yubikey is not active" carol pin-b "$(otp vvccccbbcdbc 4a6f8e2d1c61 $K2 2 0)"
login "first YubiKey still works"       ACCEPT carol pin-a "$(otp vvccccbbcdbb 4a6f8e2d1c60 $K1 7 0)"
"$Y" enable carol vvccccbbcdbc >/dev/null 2>&1
"$Y" delete carol vvccccbbcdbb >/dev/null 2>&1
login "first YubiKey deleted"           "REJECT: Yubikey secret not found in database" carol pin-a "$(otp vvccccbbcdbb 4a6f8e2d1c60 $K1 8 0)"
login "second YubiKey enabled again"    ACCEPT carol pin-b "$(otp vvccccbbcdbc 4a6f8e2d1c61 $K2 2 0)"

echo
echo "== SQLite, without Require2Factor"
make_conf no2fa
start_radiator
VOPTS=(--no-require2factor)
login "no stored password, OTP only"    ACCEPT otponly '' "$(otp vvccccbbcdeh 4a6f8e2d1c3d $K1 2 0)"
login "password not entered"            ACCEPT alice '' "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 18 0)"
login "wrong password entered"          "REJECT: Bad static password" alice wrong "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 19 0)"
login "password entered, none stored"   "REJECT: Bad static password" otponly x "$(otp vvccccbbcdeh 4a6f8e2d1c3d $K1 3 0)"
VOPTS=()

echo
echo "== The example wrapper (SQLite, Require2Factor)"
make_conf
start_radiator
wrapper() {    # wrapper NAME=VALUE...: run a copy of the wrapper with these settings
    local -a edits=(-e "s|^yubikey_db=''|yubikey_db='$Y'|")
    local kv
    for kv in "$@"; do edits+=(-e "s|^${kv%%=*}=[^ ]*|${kv%%=*}='${kv#*=}'|"); done
    sed "${edits[@]}" /repo/yubikey-db-user.example.sh >/tmp/user.sh
    chmod 700 /tmp/user.sh
    /tmp/user.sh </dev/null >/dev/null 2>&1
}
rec=(cred_username=wrapped cred_publicid=vvccccbbcder cred_privateid=4a6f8e2d1c50)
wrapper "${rec[@]}" cred_secret=$K1 cred_password=first
login "record added by the wrapper"     ACCEPT wrapped first "$(otp vvccccbbcder 4a6f8e2d1c50 $K1 4 0)"
wrapper "${rec[@]}" cred_secret=$K1 cred_password=second
login "old OTP after a password change" "REJECT: Replay attack detected" wrapped second "$(otp vvccccbbcder 4a6f8e2d1c50 $K1 3 0)"
login "new password, next OTP"          ACCEPT wrapped second "$(otp vvccccbbcder 4a6f8e2d1c50 $K1 5 0)"
wrapper "${rec[@]}" cred_secret=$K2 cred_password=second
login "reprogrammed key, counter 1"     ACCEPT wrapped second "$(otp vvccccbbcder 4a6f8e2d1c50 $K2 1 0)"

echo
echo "== PostgreSQL, Radiator logging in as role radiator over the local socket"
pkill -f radiusd
pg_ctlcluster "$POSTGRESQL" main start
su postgres -c "$Y -b pg init-pg --admin root" >/dev/null
B=(-b pg)
"$Y" -b pg add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $K1 -w s3cr3t -l 'primary, slot 2' >/dev/null
"$Y" -b pg -e hex add -u hexie -P vvccccbbcdeg -p 4a6f8e2d1c3c -k $K2 -w s3cr3t >/dev/null
"$Y" -b pg add -u inactive -P vvccccbbcdei -p 4a6f8e2d1c3e -k $K1 -w s3cr3t --inactive >/dev/null
make_conf
start_radiator
login "password:OTP"                    ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 1 0)"
login "the same OTP again"              "REJECT: Replay attack detected" alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 1 0)"
login "wrong password"                  "REJECT: Bad static password" alice wrong "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 2 0)"
login "AES key stored as hex"           ACCEPT hexie s3cr3t "$(otp vvccccbbcdeg 4a6f8e2d1c3c $K2 1 0)"
login "active=0"                        "REJECT: Yubikey is not active" inactive s3cr3t "$(otp vvccccbbcdei 4a6f8e2d1c3e $K1 1 0)"
check "to_timestamp(%5) set accessed" "t" \
    "$(psql -X -At -d yubikey -c "SELECT accessed > now() - interval '1 minute' FROM yubikeys WHERE username = 'alice';")"
# verify and Radiator share the counters.
check "verify, counter 3" ACCEPT "$(verify_says alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 3 0)" live)"
login "older OTP after verify (counter 2)" "REJECT: Replay attack detected" alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 2 1)"
login "newer OTP after verify (counter 4)" ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 4 0)"
check "verify, an OTP Radiator accepted" REJECT "$(verify_says alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 4 0)" live)"
# Two YubiKeys for one user, as on SQLite.
"$Y" -b pg add -u carol -P vvccccbbcdbb -p 4a6f8e2d1c60 -k $K1 -w pin-a -l 'primary, slot 2' >/dev/null
"$Y" -b pg add -u carol -P vvccccbbcdbc -p 4a6f8e2d1c61 -k $K2 -w pin-b -l 'spare, slot 2' >/dev/null
login "two YubiKeys: the first"         ACCEPT carol pin-a "$(otp vvccccbbcdbb 4a6f8e2d1c60 $K1 5 0)"
login "two YubiKeys: the second, a lower counter" ACCEPT carol pin-b "$(otp vvccccbbcdbc 4a6f8e2d1c61 $K2 1 0)"
login "two YubiKeys: the first again"   ACCEPT carol pin-a "$(otp vvccccbbcdbb 4a6f8e2d1c60 $K1 6 0)"
login "two YubiKeys: the second's OTP again" "REJECT: Replay attack detected" carol pin-b "$(otp vvccccbbcdbc 4a6f8e2d1c61 $K2 1 0)"
login "two YubiKeys: the first's PIN, the second" "REJECT: Bad static password" carol pin-a "$(otp vvccccbbcdbc 4a6f8e2d1c61 $K2 2 0)"
login "two YubiKeys: another user's YubiKey" "REJECT: Yubikey secret not found in database" carol pin-a "$(otp vvccccbbcdeg 4a6f8e2d1c3c $K2 2 0)"
check "two YubiKeys: each counter saved in its own row" "vvccccbbcdbb 6|vvccccbbcdbc 1" \
    "$(psql -X -At -d yubikey -c "SELECT tokenId || ' ' || counter FROM yubikeys WHERE username = 'carol' ORDER BY tokenId COLLATE \"C\";" | paste -sd'|')"
"$Y" -b pg disable carol vvccccbbcdbc >/dev/null 2>&1
login "two YubiKeys: the second disabled" "REJECT: Yubikey is not active" carol pin-b "$(otp vvccccbbcdbc 4a6f8e2d1c61 $K2 2 0)"
login "two YubiKeys: the first still works" ACCEPT carol pin-a "$(otp vvccccbbcdbb 4a6f8e2d1c60 $K1 7 0)"

# The admins, as the postgres superuser: one added, who then needs no password
# with the Linux login of the same name; and removed, which ends a session
# that took the admin role's rights with SET ROLE.
useradd jane.doe
as_postgres() { su postgres -c "$Y -b pg $*" 2>&1; }
as_jane() { su jane.doe -s /bin/sh -c "$Y -b pg $*" 2>&1; }
check "admin add" "Added admin jane.doe, who can change every account and read every AES key" \
    "$(as_postgres admin add jane.doe | head -1)"
check "the new admin lists an account, with no password" 1 "$(as_jane list alice | grep -c vvccccbbcdef)"
su postgres -c "psql -X -q -c \"ALTER ROLE \\\"jane.doe\\\" PASSWORD 'lab-jane-pw'\""
su jane.doe -s /bin/sh -c "psql -X -d yubikey -c 'SET ROLE yubikey_admin' -c 'SELECT pg_sleep(60)'" >/tmp/jane.out 2>&1 & jane=$!
for _ in $(seq 50); do
    [[ $(su postgres -c "psql -X -At -c \"SELECT count(*) FROM pg_stat_activity WHERE usename = 'jane.doe' AND wait_event = 'PgSleep'\"") == 0 ]] || break
    sleep 0.1
done
check "admin list: login, password, connected" "jane.doe yes yes|root no no" \
    "$(as_postgres admin list | sed -n 's/ *| */ /g; s/^ *//; s/ *$//; 3,${/./p}' | paste -sd'|')"
check "admin list as an admin: no answer about passwords" "jane.doe ? yes|root ? no" \
    "$(as_jane admin list | sed -n 's/ *| */ /g; s/^ *//; s/ *$//; 3,${/./p}' | paste -sd'|')"
check "admin add as an admin: refused" "yubikey-db.sh: error: admin add failed (run it as the postgres superuser, e.g. sudo -u postgres yubikey-db.sh -b pg admin add mallory)" \
    "$(as_jane admin add mallory | tail -1)"
check "admin remove" "Removed admin jane.doe (1 open session(s) ended)" "$(as_postgres admin remove jane.doe | head -1)"
wait "$jane"
check "the open session ended" 1 "$(grep -c 'terminating connection due to administrator command' /tmp/jane.out)"
check "the login is refused" 1 "$(as_jane list | grep -c 'role "jane.doe" does not exist')"
check "the only admin stays" "yubikey-db.sh: error: admin remove: root is the only admin; add another first" \
    "$(as_postgres admin remove root)"

# The change log: both changes, by postgres. An admin may not clear it;
# postgres may, and the log says who ran sudo.
# log_last N: the last N lines: by, action, object, name, detail.
log_last() {
    "$Y" -b pg log -n "$1" --json | perl -MJSON::PP -e 'local $/; print join "|", map { join " ", grep { $_ ne "" } @{$_}{qw(by action object name detail)} } @{decode_json(<STDIN>)}'
}
check "the log has both" "postgres add admin jane.doe|postgres delete admin jane.doe" "$(log_last 2)"
check "log clear as an admin: refused" 1 "$("$Y" -b pg log clear --yes 2>&1 | grep -c 'only the postgres superuser may clear the log')"
n=$("$Y" -b pg log -n all --json | grep -o '"id"' | wc -l)
check "log clear, with sudo" "Cleared the change log" "$(su postgres -c "SUDO_USER=ops $Y -b pg log clear --yes" 2>&1)"
check "one line is left, which says so" "postgres (ops) clear log the change log $n line(s) deleted" "$(log_last all)"
"$Y" -b pg label carol vvccccbbcdbb 'after it' >/dev/null
check "and the log goes on" "root change yubikey carol vvccccbbcdbb label: after it" "$(log_last 1)"

echo
echo "== PostgreSQL over TCP with TLS (verify-full) and a password, as from another host"
# A lab CA and a server certificate for "localhost", the name Radiator connects to.
(
    cd /tmp || exit
    openssl req -x509 -newkey rsa:3072 -nodes -days 30 -subj "/CN=lab CA" -keyout ca.key -out ca.crt
    openssl req -newkey rsa:3072 -nodes -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost" \
        -keyout server.key -out server.csr
    openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 30 -copy_extensions copy -out server.crt
) >/dev/null 2>&1
install -m 0644 -o postgres -g postgres /tmp/server.crt "$PGCONF/server.crt"
install -m 0600 -o postgres -g postgres /tmp/server.key "$PGCONF/server.key"
install -m 0644 /tmp/ca.crt /etc/radiator/pg-ca.crt
printf "ssl = on\nssl_cert_file = '%s/server.crt'\nssl_key_file = '%s/server.key'\n" "$PGCONF" "$PGCONF" \
    >"$PGCONF/conf.d/yubikey.conf"
# Radiator's role may log in over TCP only with TLS and its password.
sed -i '0,/^host /s//hostssl  yubikey  radiator  127.0.0.1\/32  scram-sha-256\nhostnossl  yubikey  radiator  127.0.0.1\/32  reject\n&/' \
    "$PGCONF/pg_hba.conf"
pg_ctlcluster "$POSTGRESQL" main restart
su postgres -c "psql -q -c \"ALTER ROLE radiator PASSWORD 'lab-radiator-pw'\""
export PGHOST=localhost PGSSLROOTCERT=/etc/radiator/pg-ca.crt
make_conf
sed -i 's/^\( *\)DBAuth *$/\1DBAuth       lab-radiator-pw/' "$CONF"
unset PGHOST PGSSLROOTCERT
check "DBSource from 'config'" "dbi:Pg:dbname=yubikey;host=localhost;port=5432;sslmode=verify-full;sslrootcert=/etc/radiator/pg-ca.crt;connect_timeout=2" \
    "$(awk '/^ +DBSource/ {print $2; exit}' "$CONF")"
start_radiator
login "password:OTP over TLS"           ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 5 0)"
login "the same OTP again"              "REJECT: Replay attack detected" alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 5 0)"
check "Radiator's session uses TLS" "t" \
    "$(su postgres -c "psql -At -c \"SELECT bool_and(s.ssl) FROM pg_stat_ssl s JOIN pg_stat_activity a USING (pid) WHERE a.usename = 'radiator'\"")"

# The anycast check renews its key with Radiator's login, as on the three
# sites. (Radiator listens on every address here, so the check also says it
# doesn't listen on the anycast address: only its first word counts.)
A=/repo/yubikey-anycast.sh
H=$(hostname -s | tr '[:upper:]' '[:lower:]')
printf 'ADDRESSES=127.0.0.153\nSECRET=local-test-secret\n' >/etc/radiator/anycast.conf
"$A" enroll 2>/dev/null | "$Y" -b pg import --replace - >/dev/null
check "the anycast check logs in" ACCEPT "$("$A" check | cut -d' ' -f1)"
read -r pin pub priv aes < <(sed -n 's/^\(pin\|public_id\|private_id\|aes_key\)=//p' /var/lib/yubikey-anycast/key | paste -sd' ')
check "it renews its key" "renewed the key of anycast-$H" "$("$A" renew | cut -d' ' -f1-5)"
check "the check logs in with the new key" ACCEPT "$("$A" check | cut -d' ' -f1)"
check "the new key's counters" "1 0" "$(su postgres -c "psql -At -F' ' -d yubikey -c \"SELECT counter, low FROM yubikeys WHERE username = 'anycast-$H'\"")"
login "the old key, from this server"   "REJECT: Bad Yubikey password" "anycast-$H" "$pin" "$(otp "$pub" "$priv" "$aes" 100 0)"

echo
echo "== Cutover from SQLite to PostgreSQL while Radiator runs (yubikey-db-migrate.sh)"
B=()
make_conf
start_radiator
login "on SQLite, before the copy"      ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 100 0)"
su postgres -c "$Y -b pg -d cutover init-pg --admin root" >/dev/null
r=$(/repo/yubikey-db-migrate.sh -d cutover --skip-invalid "$DB" 2>&1 | tail -2 | head -1)
check "first copy" "Committed." "$r"
login "on SQLite, after the copy"       ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 101 0)"
B=(-b pg -d cutover)
make_conf
start_radiator
r=$(/repo/yubikey-db-migrate.sh -d cutover --mode sync --skip-invalid "$DB" 2>&1 | tail -1)
check "sync after the switch" "Committed." "$r"
login "on PostgreSQL, OTP used on SQLite after the copy" "REJECT: Replay attack detected" \
    alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 101 0)"
login "on PostgreSQL, next OTP"         ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 102 0)"
login "on PostgreSQL, a migrated hex key" ACCEPT hexie s3cr3t "$(otp vvccccbbcdeg 4a6f8e2d1c3c $K2 2 0)"
login "on PostgreSQL, 'false' became 0" "REJECT: Yubikey is not active" falsey s3cr3t "$(otp vvccccbbcdek 4a6f8e2d1c40 $K1 2 0)"

echo
echo "== The same OTP twice at the same moment, in two farm processes (FarmSize 4)"
B=()
make_conf
start_radiator
check "Radiator runs 4 farm processes" 4 "$(pgrep -c -P "$(pgrep -o -f '^perl .*/radiusd ')")"
check "the shared duplicate cache is in /var/lib/radiator" yes \
    "$([[ -f /var/lib/radiator/dupcache ]] && echo yes || echo no)"
sqlite3 "$DB" "DROP TRIGGER yubikeys_counters_forward;"
race "$SQLITE_LOCK" 200
check "SQLite without the trigger (before 1.2.1): both accepted" "ACCEPT ACCEPT" "$ANSWERS"
"$Y" init >/dev/null 2>&1
check "SQLite: init adds the trigger" 1 \
    "$(sqlite3 "$DB" "SELECT count(*) FROM sqlite_master WHERE type = 'trigger' AND name = 'yubikeys_counters_forward';")"
race "$SQLITE_LOCK" 201
check "SQLite with the trigger: one accepted, one not answered" "ACCEPT NO-ANSWER" "$ANSWERS"
check "Radiator's reason for the second" 1 "$(grep -c 'Access ignored for alice: Database update failed' "$LOG")"
login "SQLite, the next OTP"            ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 202 0)"
B=(-b pg)
make_conf
start_radiator
su postgres -c "psql -X -q -d yubikey -c 'DROP TRIGGER yubikeys_counters_forward ON yubikeys'"
race "$PG_LOCK" 200
check "PostgreSQL without the trigger (before 1.2.1): both accepted" "ACCEPT ACCEPT" "$ANSWERS"
check "both requests waited to save" 2 "$WAITING"
"$Y" -b pg init >/dev/null
race "$PG_LOCK" 201
check "PostgreSQL with the trigger: one accepted, one not answered" "ACCEPT NO-ANSWER" "$ANSWERS"
check "both requests waited to save" 2 "$WAITING"
check "Radiator logged the refused save" 1 "$(grep -c 'counter violation: YubiKey vvccccbbcdef already used' "$LOG")"
login "PostgreSQL, the next OTP"        ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 202 0)"

echo
echo "== A save whose answer Radiator never gets (PostgreSQL)"
# lost COUNTER: alice logs in with the OTP for COUNTER while every commit
# waits for a standby that doesn't exist; once Radiator's save waits, its
# session is ended, as a primary's fast shutdown ends it in a switchover.
# The save is committed, but Radiator only sees its connection drop, and
# saves again. Sets ANSWERS to Radiator's answer and WAITING to the number of
# saves that waited for the standby.
lost() {
    local a
    pgsu "ALTER SYSTEM SET synchronous_standby_names = 'nobody'" "SELECT pg_reload_conf()" >/dev/null
    one_login "s3cr3t:$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 "$1" 0)" >/tmp/lost & a=$!
    for _ in $(seq 50); do
        WAITING=$(pgsu "SELECT count(*) FROM pg_stat_activity WHERE usename = 'radiator' AND wait_event = 'SyncRep'")
        [[ $WAITING == 0 ]] || break
        sleep 0.1
    done
    pgsu "ALTER SYSTEM RESET synchronous_standby_names" \
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = 'radiator' AND wait_event = 'SyncRep'" \
        "SELECT pg_reload_conf()" >/dev/null
    wait "$a"
    ANSWERS=$(cat /tmp/lost)
}
pgsu() {
    su postgres -c "psql -X -q -At -v ON_ERROR_STOP=1 -d yubikey$(printf ' -c %q' "$@")"
}
ALICE_COUNTER="SELECT counter FROM yubikeys WHERE username = 'alice'"
make_conf
sed -i "s/ and set_config('yubikey.login_id', '%{RequestVar:yk_login_id}', true) is not null//" "$CONF"
start_radiator
lost 203
check "with the UpdateQuery of 1.8.1: not answered" "NO-ANSWER 1" "$ANSWERS $WAITING"
check "...though the save was committed" 203 "$(pgsu "$ALICE_COUNTER")"
check "...Radiator saved again, and the database refused it" 1 \
    "$(grep -c 'counter violation: YubiKey vvccccbbcdef already used' "$LOG")"
make_conf
start_radiator
lost 204
check "with the UpdateQuery from 'config': accepted" "ACCEPT 1" "$ANSWERS $WAITING"
check "...Radiator saw the connection drop" "server closed the connection unexpectedly" \
    "$(grep -o "do failed for 'update yubikeys .*" "$LOG" | sed "s/^.*is not null': *//" | head -1)"
check "...and saved again, without a counter violation" "204 0" \
    "$(pgsu "$ALICE_COUNTER") $(grep -c 'counter violation' "$LOG")"
check "...the database no longer waits for a standby" "" "$(pgsu 'SHOW synchronous_standby_names')"
login "the same OTP again"              "REJECT: Replay attack detected" alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 204 0)"
login "PostgreSQL, the next OTP"        ACCEPT alice s3cr3t "$(otp vvccccbbcdef 4a6f8e2d1c3b $K1 205 0)"

echo
echo "== logins.log"
check "it has each login as Radiator answered it, and none of the anycast check's" "" "$MISSED"
check "no PIN and no OTP" 0 "$(grep -cE 's3cr3t|pin-[ab]|plain pw|vvccccbb' "$LOGINS")"

echo
printf 'Radiator %s: %d passed, %d failed\n' \
    "$(dpkg-query -W -f '${Version}' radiator)" "$pass" "$fail"
[[ $fail -eq 0 ]]
