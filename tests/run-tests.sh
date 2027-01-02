#!/usr/bin/env bash
#
# run-tests.sh - Regression tests for yubikey-db.sh (and yubikey-anycast.sh).
#
# Runs yubikey-db.sh through a fixed set of scenarios against throwaway
# databases and compares the combined transcript (commands, output, exit
# codes, and final table contents) with tests/expected/<scenario>.out.
# Values that change on every run (timestamps, temp paths, password salts)
# are replaced with placeholders before comparing.
#
# Usage:
#   tests/run-tests.sh            run every scenario and report pass/fail
#   tests/run-tests.sh --update   rewrite the expected files from this run
#   tests/run-tests.sh NAME...    run only the named scenarios
#   JOBS=N tests/run-tests.sh     run N scenarios at once (default: two for
#                                 each processor, 4 to 16); the results show
#                                 in the usual order
#
#   YUBIKEY_DB_SH=/path/to/yubikey-db.sh tests/run-tests.sh
#                                 test another copy of the script (it must be
#                                 named yubikey-db.sh, which appears in messages)
#
# Needs: bash 4+, sqlite3, perl. Run as a normal user, not root (one scenario
# checks permission errors, which root bypasses). The verify scenarios also
# need openssl (to make test OTPs) and the Perl module Crypt::Rijndael, and
# are skipped without them; so are the anycast scenarios, which need the
# Perl module. The install scenario needs dpkg-deb, and is skipped without it.
#
# The pg_* and migrate_* scenarios (except *_offline) also need psql and a
# PostgreSQL server of the version in versions.env (POSTGRESQL), or later, that
# this user can reach with the default libpq settings, as a role with CREATEDB
# and CREATEROLE, for example:
#     sudo -u postgres createuser --createdb --createrole "$USER"
# pg_radiator also logs in over TCP to 127.0.0.1 with a password, which
# Ubuntu's default pg_hba.conf allows. The scenarios create databases and roles
# named yk_test_<pid>_*, and drop them afterwards. They are skipped when no
# server is reachable. pg_collation also needs a server built with ICU, and is
# skipped without it.

set -uo pipefail
unset SUDO_USER     # the change log would name it

TESTS_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname -- "$TESTS_DIR")
SCRIPT=${YUBIKEY_DB_SH:-$ROOT/yubikey-db.sh}   # override to test another copy
MIGRATE=$ROOT/yubikey-db-migrate.sh
ANYCAST=$ROOT/yubikey-anycast.sh
PARTITION=$ROOT/yubikey-partition.sh
HEALTH=$ROOT/yubikey-health.sh
VERSION=$(cat "$ROOT/VERSION")
# From versions.env: the PostgreSQL major version that the scripts need, the
# Ubuntu release, and the oldest Python for yubikey-turnkey.
PG_MAJOR=$(sed -n 's/^POSTGRESQL=//p' "$ROOT/versions.env")
UBUNTU=$(sed -n 's/^UBUNTU=//p' "$ROOT/versions.env")
PYTHON=$(sed -n 's/^PYTHON=//p' "$ROOT/versions.env")
HOST_S=abc     # a made-up host name: the anycast check's user is anycast-HOST_S (see make_fakes)
EXPECTED=$TESTS_DIR/expected
UPDATE=0
TMPROOT=       # per-run temp directory, removed on exit
WORK=          # a scenario's own scratch directory under TMPROOT
PGT=yk_test_$$ # prefix for throwaway PostgreSQL databases and roles (a
               # scenario adds _N to it, for its own)
PGDB=${PGT}_db
PG_OK=0        # 1 when a PostgreSQL server of PG_MAJOR or later is reachable
ICU_OK=0       # 1 when that server has ICU collations
OTP_OK=0       # 1 when openssl and Crypt::Rijndael are available
PG_SKIP_REASON="no PostgreSQL server reachable"

cleanup() {
    if [[ $PG_OK == 1 ]]; then pg_cleanup_run; fi
    if [[ -n $TMPROOT ]]; then rm -rf -- "$TMPROOT"; fi
}
trap cleanup EXIT

# --------------------------------------------------------------------------
# Helpers used by the scenarios. Each writes to stdout, which is captured as
# the scenario's transcript.
# --------------------------------------------------------------------------

# Run yubikey-db-migrate.sh the same way: run_migrate [VAR=x ...] -- ARGS...
# (the -- is needed only with environment assignments)
run_migrate() {
    local -a envs=()
    if [[ " $* " == *" -- "* ]]; then
        while [[ $1 != -- ]]; do envs+=("$1"); shift; done
        shift
    fi
    local out rc=0
    out=$(env "${envs[@]}" "$MIGRATE" "$@" </dev/null 2>&1) || rc=$?
    printf '$ %syubikey-db-migrate.sh %s\n%s%s[exit %d]\n\n' "${envs[*]:+${envs[*]} }" "$*" "$out" "${out:+$'\n'}" "$rc"
}

# Run yubikey-db.sh with stdin from /dev/null (so it never prompts) and record
# the command, its merged stdout/stderr, and its exit code.
run() {
    local out rc=0
    out=$("$SCRIPT" "$@" </dev/null 2>&1) || rc=$?
    printf '$ yubikey-db.sh %s\n%s%s[exit %d]\n\n' "$*" "$out" "${out:+$'\n'}" "$rc"
}

# Same as run, with environment assignments in front: run_env VAR=x -- ARGS...
run_env() {
    local -a envs=()
    while [[ $1 != -- ]]; do envs+=("$1"); shift; done
    shift
    local out rc=0
    out=$(env "${envs[@]}" "$SCRIPT" "$@" </dev/null 2>&1) || rc=$?
    printf '$ %s yubikey-db.sh %s\n%s%s[exit %d]\n\n' "${envs[*]}" "$*" "$out" "${out:+$'\n'}" "$rc"
}

# Same as run, with LINEs (CSV rows, or values to answer prompts) as standard
# input: run_lines LINE... -- ARGS...
run_lines() {
    local -a lines=()
    while [[ $1 != -- ]]; do lines+=("$1"); shift; done
    shift
    local out rc=0 shown
    out=$(printf '%s\n' "${lines[@]}" | "$SCRIPT" "$@" 2>&1) || rc=$?
    # The LINEs quoted as in a UTF-8 locale, whatever the caller's: in C,
    # bash quotes a non-ASCII letter as an octal escape.
    shown=$(LC_ALL=C.UTF-8; printf '%s' "${lines[*]@Q}")
    printf '$ printf %%s\\n %s | yubikey-db.sh %s\n%s%s[exit %d]\n\n' "$shown" "$*" "$out" "${out:+$'\n'}" "$rc"
}

# Same as run, with standard input from a file: run_from FILE ARGS...
run_from() {
    local in=$1 out rc=0
    shift
    out=$("$SCRIPT" "$@" <"$in" 2>&1) || rc=$?
    printf '$ yubikey-db.sh %s < %s\n%s%s[exit %d]\n\n' "$*" "${in##*/}" "$out" "${out:+$'\n'}" "$rc"
}

# Print the OTP a YubiKey programmed with these values would type:
# otp PUBLIC_ID PRIVATE_ID AES_KEY COUNTER SESSION. make-otp.sh encrypts it
# with openssl, independently of the Perl code that 'verify' decrypts it with.
otp() {
    "$TESTS_DIR/make-otp.sh" "$@"
}

# Copy the example wrapper to $WORK/user.sh with the given settings, mode 0700:
# make_wrapper NAME=VALUE... (e.g. cred_username=alice)
make_wrapper() {
    local -a edits=(-e "s|^yubikey_db=''|yubikey_db='$SCRIPT'|")
    local kv
    for kv in "$@"; do edits+=(-e "s|^${kv%%=*}=[^ ]*|${kv%%=*}='${kv#*=}'|"); done
    sed "${edits[@]}" "$ROOT/yubikey-db-user.example.sh" >"$WORK/user.sh"
    chmod 700 "$WORK/user.sh"
}

# Run the wrapper made by make_wrapper, with no terminal, and record it.
run_wrapper() {
    local out rc=0
    out=$("$WORK/user.sh" </dev/null 2>&1) || rc=$?
    printf '$ user.sh\n%s%s[exit %d]\n\n' "$out" "${out:+$'\n'}" "$rc"
}

# Print every row and column of the yubikeys table, so the test sees exactly
# what was stored (including secrets, which these test values are).
dump() {
    printf '# yubikeys table in %s\n' "${1##*/}"
    sqlite3 -batch -header -separator ' | ' "$1" \
        'SELECT username, password, active, typeof(active) AS active_type, created,
                accessed, tokenId, userId, secret, counter, low, high, label
           FROM yubikeys ORDER BY userId;'
    echo
}

schema() {
    printf '# schema of %s\n' "${1##*/}"
    sqlite3 -batch "$1" .schema
    echo
}

# Make a SQLite database as yubikey-db.sh 1.7.0 made it (no label column),
# with one used key: old_sqlite_db FILE
old_sqlite_db() {
    sqlite3 -batch "$1" <<'EOF'
CREATE TABLE yubikeys (
    username varchar(255) not null,
    password varchar(64)  not null,
    active   boolean default false,
    created  datetime not null,
    accessed datetime not null,
    tokenId  varchar(60) unique not null,   -- YubiKey public ID (modhex)
    userId   varchar(60) unique not null,   -- YubiKey private ID (hex)
    secret   varchar(60) not null,          -- AES key (base64 or hex)
    counter  int default 0,
    low      int default 0,
    high     int default 0,
    primary key (userId)
);
CREATE INDEX yubikeys_username ON yubikeys (username);
CREATE TRIGGER yubikeys_counters_forward
BEFORE UPDATE OF counter, low ON yubikeys
FOR EACH ROW WHEN NEW.counter < OLD.counter OR (NEW.counter = OLD.counter AND NEW.low <= OLD.low)
BEGIN
    SELECT RAISE(ABORT, 'counter violation: this YubiKey already used this OTP or a later one');
END;
INSERT INTO yubikeys VALUES ('olduser', '', 1, '2026-07-01 08:00:00', '2026-10-01 12:00:00', 'vvccccbbcdef',
    '4a6f8e2d1c3b', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 4, 1, 0);
EOF
}

# Make the database of this version one of 2.2.0: no change log, roles or
# platforms. old_log_db FILE (SQLite); old_log_pg (PostgreSQL).
old_log_db() {
    sqlite3 -batch "$1" <<'EOF'
DROP VIEW access_replies;
DROP VIEW role_replies;
ALTER TABLE group_access RENAME TO new_access;
CREATE TABLE group_access (
    user_group   varchar(64) NOT NULL REFERENCES user_groups (name) ON DELETE CASCADE,
    device_group varchar(64) NOT NULL,
    priv_lvl     smallint    NOT NULL CHECK (priv_lvl BETWEEN 0 AND 15),
    radius_reply text        NOT NULL DEFAULT '',
    PRIMARY KEY (user_group, device_group)
);
INSERT INTO group_access SELECT user_group, device_group, priv_lvl, radius_reply FROM new_access;
DROP TABLE new_access;
DROP TABLE role_names;
DROP TABLE roles;
DROP TABLE platforms;
DROP TABLE change_log;
CREATE VIEW access_replies AS SELECT m.username, a.* FROM group_members m JOIN group_access a ON a.user_group = m.user_group;
EOF
}
old_log_pg() {
    local t
    pgq "$PGDB" "SET ROLE ${PGT}_admin; DROP VIEW access_replies, role_replies; ALTER TABLE group_access DROP COLUMN role;
                 DROP TABLE role_names, roles, platforms CASCADE;
                 CREATE VIEW access_replies AS SELECT m.username, a.*, ''::text AS tacacs_reply
                     FROM group_members m JOIN group_access a ON a.user_group = m.user_group;"
    for t in yubikeys service_accounts user_groups group_members group_access group_rules role_names roles platforms; do
        pgq "$PGDB" "SET client_min_messages = warning; SET ROLE ${PGT}_admin; DROP FUNCTION log_$t() CASCADE;"
    done
    pgq "$PGDB" "SET ROLE ${PGT}_admin; DROP TABLE change_log;"
}

# Make it one of 2.3.0: no columns for platforms of the site's own. old_own_db
# FILE (SQLite); old_own_pg (PostgreSQL).
old_own_db() {
    sqlite3 -batch "$1" <<'EOF'
DROP VIEW access_replies;
DROP VIEW role_replies;
ALTER TABLE platforms DROP COLUMN radius_reply;
ALTER TABLE platforms DROP COLUMN tacacs_rule;
CREATE VIEW role_replies AS SELECT r.name AS role, p.name AS platform, 1 AS allowed, '' AS radius_reply, '' AS shared, '' AS tacacs_rules
    FROM roles r CROSS JOIN platforms p;
CREATE VIEW access_replies AS SELECT m.username, a.*, '' AS tacacs_reply FROM group_members m JOIN group_access a ON a.user_group = m.user_group;
EOF
}
old_own_pg() {
    pgq "$PGDB" "SET client_min_messages = warning; SET ROLE ${PGT}_admin; DROP VIEW access_replies, role_replies; DROP FUNCTION log_platforms() CASCADE;
                 ALTER TABLE platforms DROP COLUMN radius_reply, DROP COLUMN tacacs_rule;
                 CREATE VIEW role_replies AS SELECT r.name AS role, p.name::text AS platform, 1 AS allowed, ''::text AS radius_reply, ''::text AS shared,
                         ''::text AS tacacs_rules FROM roles r CROSS JOIN platforms p;
                 CREATE VIEW access_replies AS SELECT m.username, a.user_group, a.device_group, a.priv_lvl, a.radius_reply, ''::text AS tacacs_reply, a.role
                     FROM group_members m JOIN group_access a ON a.user_group = m.user_group;"
}

# Check that a stored {crypt} hash matches a password, without printing the hash.
check_crypt() {
    local db=$1 user=$2 pw=$3
    verify_crypt "$user" "$pw" "$(sqlite3 -batch "$db" "SELECT password FROM yubikeys WHERE username = '$user';")"
}

check_crypt_pg() {
    local user=$1 pw=$2
    verify_crypt "$user" "$pw" "$(pgq "$PGDB" "SELECT password FROM yubikeys WHERE username = '$user';")"
}

verify_crypt() {
    local user=$1 pw=$2 stored=$3
    printf '# crypt check for %s: ' "$user"
    PW=$pw STORED=$stored perl -e '
        my $h = $ENV{STORED};
        $h =~ s/^\{crypt\}// or do { print "not a {crypt} value\n"; exit };
        print crypt($ENV{PW}, $h) eq $h ? "match\n" : "MISMATCH\n";'
    echo
}

# Write a CSV file into the scratch directory: csv NAME <<EOF ... EOF
csv() {
    cat >"$WORK/$1"
    chmod 600 "$WORK/$1"
}

# Run one SQL command as this user, unaligned and without headers: pgq DB SQL
pgq() {
    psql -X -q -v ON_ERROR_STOP=1 --no-align --tuples-only -d "$1" -c "$2"
}

# The change log, one line to each, without what differs between two runs:
# the time, the number, and this user's name. log_lines OPTIONS...
log_lines() {
    "$SCRIPT" "$@" log -n all --json | ME=$(id -un) perl -MJSON::PP -e 'local $/; binmode STDOUT, ":utf8";
        for (@{decode_json(<STDIN>)}) {
            $_->{by} =~ s/^\Q$ENV{ME}\E(?= |$)/<USER>/;
            printf "%s %s: %s [%s] by %s\n", @{$_}{qw(action object name detail by)};
        }'
}

# Print a query result with headers, columns separated by ' | ': pgtable SQL
pgtable() {
    psql -X -q -v ON_ERROR_STOP=1 --no-align --field-separator ' | ' \
        --pset footer=off -d "$PGDB" -c "$1"
}

dump_pg() {
    printf '# yubikeys table in %s\n' "$PGDB"
    pgtable "SELECT username, password, active, pg_typeof(active) AS active_type,
                    to_char(created AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS created,
                    to_char(accessed AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS accessed,
                    tokenId, userId, secret, counter, low, high, label
               FROM yubikeys ORDER BY userId COLLATE \"C\";"
    echo
}

# Table definition, ownership and privileges, from catalog queries. NOT NULL
# constraints are left out of the constraint list; the column list shows them.
schema_pg() {
    printf '# columns\n'
    pgtable "SELECT column_name, data_type, character_maximum_length AS max_length,
                    is_nullable, column_default
               FROM information_schema.columns
              WHERE table_name = 'yubikeys' ORDER BY ordinal_position;"
    printf '# constraints (NOT NULL is shown in the columns above)\n'
    pgtable "SELECT conname, pg_get_constraintdef(oid) AS definition FROM pg_constraint
              WHERE conrelid = 'yubikeys'::regclass AND contype <> 'n' ORDER BY conname;"
    printf '# indexes\n'
    pgtable "SELECT indexname FROM pg_indexes WHERE tablename = 'yubikeys' ORDER BY indexname;"
    printf '# triggers\n'
    pgtable "SELECT tgname, pg_get_triggerdef(oid) AS definition FROM pg_trigger
              WHERE tgrelid = 'yubikeys'::regclass AND NOT tgisinternal ORDER BY tgname;"
    printf '# owners\n'
    pgtable "SELECT (SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = current_database()) AS database_owner,
                    (SELECT tableowner FROM pg_tables WHERE tablename = 'yubikeys') AS table_owner;"
    printf '# privileges for roles other than the owner\n'
    pgtable "SELECT grantee, privilege_type, string_agg(column_name, ', ' ORDER BY column_name) AS columns
               FROM information_schema.column_privileges
              WHERE table_name = 'yubikeys' AND grantee LIKE '${PGT}%' AND grantee <> '${PGT}_admin'
              GROUP BY grantee, privilege_type ORDER BY grantee, privilege_type;"
    pgtable "SELECT grantee, privilege_type AS table_level_privilege
               FROM information_schema.table_privileges
              WHERE table_name = 'yubikeys' AND grantee <> '${PGT}_admin' ORDER BY 1, 2;"
    pgtable "SELECT datacl AS database_acl FROM pg_database WHERE datname = current_database();"
    printf '# members of the admin role (test roles only)\n'
    pgtable "SELECT r.rolname AS member FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member
              WHERE m.roleid = '${PGT}_admin'::regrole AND r.rolname LIKE '${PGT}%' ORDER BY 1;"
    echo
}

# created and accessed in UTC, in a format the timestamp placeholder does not
# replace, so the values themselves are checked. A created time set during
# the run shows as "now".
times_pg() {
    printf '# times in %s (UTC)\n' "$PGDB"
    pgtable "SELECT username,
                    CASE WHEN created > now() - interval '1 hour' THEN 'now'
                         ELSE to_char(created AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS') END AS created,
                    to_char(accessed AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS') AS accessed
               FROM yubikeys ORDER BY username COLLATE \"C\";"
    echo
}

# Build src.db in the scratch directory as an existing SQLite installation:
# rows added by yubikey-db.sh (one already used, with counters), plus rows in
# the format of the old example statements.
make_source() {
    "$SCRIPT" -d "$WORK/src.db" init >/dev/null 2>&1
    csv example.csv <"$ROOT/users.example.csv"
    "$SCRIPT" -d "$WORK/src.db" import example.csv >/dev/null
    sqlite3 "$WORK/src.db" <<'EOF'
UPDATE yubikeys SET created = '2026-07-01 08:00:00';
UPDATE yubikeys SET counter = 40, low = 7, accessed = '2026-10-01 12:00:00' WHERE username = 'test.user';
-- old example format: text active, literal created, hex key, modhex private ID, plaintext PIN
INSERT INTO yubikeys VALUES ('olduser', 'plainpin', 'true', 'current_timestamp', '2026-09-01 10:00:00',
    'vvccccbbcdef', 'tttttttttttt', '00112233445566778899AABBCCDDEEFF', 12, 3, 0, '');
-- NULL active and counters
INSERT INTO yubikeys VALUES ('nulluser', '', NULL, '2026-08-01 08:00:00', '',
    'vvccccbbcdeg', 'cccccccccccd', '0f1e2d3c4b5a69788796a5b4c3d2e1f0', NULL, NULL, NULL, 'nulls, from an old tool');
EOF
}

# Run SQL as the Radiator role over TCP, the way Radiator connects from
# another host, and record the output: as_radiator SQL
# Run one SQL statement on the SQLite database and print it, its output and
# its exit status: as_sqlite SQL
as_sqlite() {
    local out rc=0
    out=$(sqlite3 -batch "$DB" "$1" 2>&1) || rc=$?
    printf '$ sqlite> %s\n%s%s[exit %d]\n\n' "$1" "$out" "${out:+$'\n'}" "$rc"
}

as_radiator() {
    local out rc=0
    out=$(PGPASSWORD=test-only psql -X -q --no-align --field-separator ' | ' --pset footer=off \
            -v VERBOSITY=terse -h 127.0.0.1 -U "${PGT}_radiator" -d "$PGDB" -c "$1" 2>&1) || rc=$?
    printf '$ radiator> %s\n%s%s[exit %d]\n\n' "$1" "$out" "${out:+$'\n'}" "$rc"
}

# Radiator's UpdateQuery from 'config', with its %-substitutions filled in
# for test.user2's YubiKey, run as Radiator's role: radiator_save COUNTER
# LOW TIME LOGIN_ID (the ID that YubiKeyConnect gives each login).
radiator_save() {
    local q
    q=$("$SCRIPT" -b pg -d "$PGDB" config | sed -n 's/^ *UpdateQuery *//p')
    q=${q//'%0'/$1} q=${q//'%1'/$2} q=${q//'%2'/0} q=${q//'%3'/"'test.user2'"}
    q=${q//'%5'/$3} q=${q//'%7'/"'cbdefghijklr'"} q=${q//'%{RequestVar:yk_login_id}'/$4}
    as_radiator "$q"
}

pg_cleanup() {
    psql -X -q -d postgres >/dev/null 2>&1 <<EOF
DROP DATABASE IF EXISTS ${PGT}_db WITH (FORCE);
DROP DATABASE IF EXISTS ${PGT}_empty WITH (FORCE);
DROP ROLE IF EXISTS ${PGT}_op, "${PGT}_jane.doe", ${PGT}_dba, ${PGT}_team, ${PGT}_radiator, ${PGT}_admin;
EOF
}

# At the end, drop every database and role of this run (named PGT_*). Each
# scenario drops its own, but not when it is stopped.
pg_cleanup_run() {
    psql -X -q -d postgres >/dev/null 2>&1 <<EOF
SELECT format('DROP DATABASE IF EXISTS %I WITH (FORCE)', datname) FROM pg_database WHERE starts_with(datname, '${PGT}_') \gexec
SELECT format('DROP ROLE IF EXISTS %I', rolname) FROM pg_roles WHERE starts_with(rolname, '${PGT}_') \gexec
EOF
}

# Replace values that differ between runs with fixed placeholders (and the
# version, so that a new one changes no transcript). So do the versions from
# versions.env: PostgreSQL's major version shows as <POSTGRESQL> (the one
# before it as <POSTGRESQL-1>), and the Ubuntu release as <UBUNTU>.
# shellcheck disable=SC2016  # the $ signs in the sed patterns are literal
normalize() {
    sed -E \
        -e "s/^([a-z-]+\.sh) ${VERSION//./\\.}\$/\1 <VERSION>/" \
        -e "s|$WORK|<WORK>|g" \
        -e "s|$ROOT|<ROOT>|g" \
        -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}/<TIMESTAMP>/g' \
        -e 's/\{crypt\}\$6\$[^ |,]*/{crypt}$6$<HASH>/g' \
        -e 's/(if Radiator does not run as) [^ ]+$/\1 <USER>/' \
        -e "s/$PGT/<T>/g" \
        -e 's/connection to server .* failed:/connection to server <SERVER> failed:/' \
        -e "s/\(is $(id -un) a member of/(is <USER> a member of/" \
        -e "s/anycast-$HOST_S\b/anycast-<HOST>/g" \
        -e 's/ in [0-9]+ ms/ in <N> ms/g' \
        -e 's/(does not listen on [^;]*) port [0-9]+/\1 port <PORT>/g' \
        -e 's/\b(made|on) [0-9]{4}-[0-9]{2}-[0-9]{2}\b/\1 <DATE>/g' \
        -e 's/ UTC \(PostgreSQL [0-9]+(\.[0-9]+)*\)$/ UTC (PostgreSQL <PG>)/' \
        -e "s/\b(PostgreSQL |postgresql-(client-)?|postgresql\/|POSTGRESQL=\")$PG_MAJOR\b/\1<POSTGRESQL>/g" \
        -e "s/\b$PG_MAJOR([ \/]main)\b/<POSTGRESQL>\1/g" \
        -e "s/\b(runs )$((PG_MAJOR - 1))\./\1<POSTGRESQL-1>./" \
        -e "s/\b(Ubuntu |UBUNTU=\")${UBUNTU//./\\.}\b/\1<UBUNTU>/g"
}

# --------------------------------------------------------------------------
# Scenarios. Each function runs in the scratch directory with DB set to a
# fresh database path that does not exist yet.
# --------------------------------------------------------------------------

# add --update and import --update: a YubiKey already in the database keeps
# its times and counters when its private ID and AES key are unchanged, and
# is replaced (counters reset) when they changed. Also import from stdin.
scenario_update() {
    local k1=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d k2=0f1e2d3c4b5a69788796a5b4c3d2e1f0
    local header=username,public_id,private_id,aes_key,password,active
    run -d "$DB" init >/dev/null

    # Not in the database yet: added.
    run -d "$DB" add --update -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k1 -w 's3cr3t'
    sqlite3 "$DB" "UPDATE yubikeys SET counter = 7, low = 3, high = 1, created = '2026-07-01 08:00:00', accessed = '2026-10-01 12:00:00';"

    # The same YubiKey with a new password and inactive: counters and times kept.
    run -d "$DB" add --update -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k1 -w 'n3w' --inactive
    check_crypt "$DB" alice 'n3w'
    times_sqlite "$DB"
    # Under another username, stored as hex this time: still the same YubiKey.
    run -d "$DB" -e hex add --update -u alice.b -P VVCCCCBBCDEF -p 4A6F8E2D1C3B -k ${k1^^} --no-password
    dump "$DB"
    # And back to base64: the hex key it finds is the same key.
    run -d "$DB" add --update -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k1 --no-password
    dump "$DB"
    # Reprogrammed with a new AES key: replaced, counters and times reset.
    run -d "$DB" add --update -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k2 --no-password
    dump "$DB"
    times_sqlite "$DB"

    # From standard input: a new key, an unchanged one (with counters), and
    # one reprogrammed with a new private ID. Only the changed rows report.
    "$SCRIPT" -d "$DB" add -u bob -P vvccccbbcdeg -p 4a6f8e2d1c3c -k $k1 --no-password >/dev/null
    "$SCRIPT" -d "$DB" add -u carol -P vvccccbbcdeh -p 4a6f8e2d1c3d -k $k1 --no-password >/dev/null
    sqlite3 "$DB" "UPDATE yubikeys SET counter = 5, low = 1 WHERE username IN ('bob', 'carol');"
    run_lines "$header" "bob,vvccccbbcdeg,4a6f8e2d1c3c,$k1,pw,1" "carol,vvccccbbcdeh,999999999999,$k1,,1" \
              "dave,vvccccbbcdei,4a6f8e2d1c3e,$k1,,1" -- -d "$DB" import --update -
    dump "$DB"
    # Without --update the same rows are refused, and nothing changes.
    run_lines "bob,vvccccbbcdeg,4a6f8e2d1c3c,$k1,other,0" "erin,vvccccbbcdej,4a6f8e2d1c3f,$k1" -- -d "$DB" import -
    run_lines "erin,vvccccbbcdej,4a6f8e2d1c3f,$k1" -- -d "$DB" import --dry-run -
    run -d "$DB" list

    # Onboarding takes only 12-character public IDs, which is all Radiator
    # reads from a login.
    run -d "$DB" add -u frank -P vvccccbbcdefgh -p 4a6f8e2d1c40 -k $k1 --no-password
    run_lines "frank,vvccccbbcd,4a6f8e2d1c40,$k1" -- -d "$DB" import --dry-run -

    run -d "$DB" add --update --replace -u x
    run -d "$DB" import --replace --update x.csv
    run -d "$DB" import --update --from-export x.csv
    run -d "$DB" import -x

    # An export restored from standard input.
    "$SCRIPT" -d "$DB" export all.csv >/dev/null 2>&1
    "$SCRIPT" -d "$WORK/restored.db" init >/dev/null 2>&1
    run_from all.csv -d "$WORK/restored.db" import --from-export -
    "$SCRIPT" -d "$WORK/restored.db" export restored.csv >/dev/null 2>&1
    compare_exports all.csv restored.csv
}

# Counters only move forward. Each statement is Radiator's UpdateQuery from
# 'config' with an OTP's counter and session counter filled in.
scenario_counters() {
    local q="update yubikeys set accessed=datetime(1791314814,'unixepoch'), high=0"
    local k="where username='alice' and tokenId='vvccccbbcdef'"
    run -d "$DB" init >/dev/null
    run -d "$DB" add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d -w s3cr3t >/dev/null
    as_sqlite "$q, counter=5, low=2 $k"     # saved
    as_sqlite "$q, counter=5, low=2 $k"     # the same OTP again: refused
    as_sqlite "$q, counter=5, low=1 $k"     # an older OTP: refused
    as_sqlite "$q, counter=4, low=9 $k"     # refused
    as_sqlite "$q, counter=5, low=3 $k"     # saved
    as_sqlite "update yubikeys set active=0 $k"   # other columns: not affected
    dump "$DB"
    # A database made before 1.2.1 has no trigger: init adds it.
    sqlite3 "$DB" "DROP TRIGGER yubikeys_counters_forward;"
    as_sqlite "$q, counter=5, low=3 $k"
    run -d "$DB" init
    as_sqlite "$q, counter=5, low=3 $k"
}

scenario_verify() {
    local k1=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d k2=0f1e2d3c4b5a69788796a5b4c3d2e1f0 ssha
    run -d "$DB" init >/dev/null
    "$SCRIPT" -d "$DB" add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k1 -w 's3cr3t' >/dev/null
    "$SCRIPT" -d "$DB" add -u alice -P vvccccbbcdeg -p 4a6f8e2d1c3c -k $k2 -w 's3cr3t' -l 'spare, slot 2' >/dev/null
    "$SCRIPT" -d "$DB" -e hex add -u bob -P vvccccbbcdeh -p 4a6f8e2d1c3d -k $k2 --no-password >/dev/null
    "$SCRIPT" -d "$DB" add -u carol -P vvccccbbcdei -p 4a6f8e2d1c3e -k $k1 -w 's3cr3t' --inactive >/dev/null
    "$SCRIPT" -d "$DB" -H clear add -u dave -P vvccccbbcdej -p 4a6f8e2d1c3f -k $k1 -w '{weird}pw' >/dev/null
    "$SCRIPT" -d "$DB" -H clear add -u erin -P vvccccbbcdek -p 4a6f8e2d1c40 -k $k1 -w 'plain pw' >/dev/null
    # The sample OTP from Yubico's libyubikey README, which was not made by otp():
    # it decrypts to private ID 8792ebfe26cc, counter 19, session 17. Its public
    # ID has 8 characters, so it is still rejected, as Radiator rejects it. The
    # row is inserted directly, since 'add' takes only 12-character public IDs.
    sqlite3 "$DB" "INSERT INTO yubikeys VALUES ('yubico', '', 1, '2026-07-01 08:00:00', '', 'dteffuje',
        '8792ebfe26cc', 'ecde18dbe76fbd0c33330f1c354871db', 0, 0, 0, '');"
    run_lines '' dteffujehknhfjbrjnlnldnhcujvddbikngjrtgh -- -d "$DB" verify -u yubico --no-require2factor

    # Accepted; the counters are saved, so the same OTP is then a replay.
    run_lines 's3cr3t' "$(otp vvccccbbcdef 4a6f8e2d1c3b $k1 3 1)" -- -d "$DB" verify -u alice
    run_lines 's3cr3t' "$(otp vvccccbbcdef 4a6f8e2d1c3b $k1 3 1)" -- -d "$DB" verify -u alice
    run_lines 's3cr3t' "$(otp vvccccbbcdef 4a6f8e2d1c3b $k1 2 9)" -- -d "$DB" verify -u alice
    # The next OTP in the same session, and the username read from stdin too.
    run_lines alice 's3cr3t' "$(otp vvccccbbcdef 4a6f8e2d1c3b $k1 3 2)" -- -d "$DB" verify
    # Wrong password, or none: rejected, and the counters do not move.
    run_lines 'wrong' "$(otp vvccccbbcdef 4a6f8e2d1c3b $k1 4 0)" -- -d "$DB" verify -u alice
    run_lines '' "$(otp vvccccbbcdef 4a6f8e2d1c3b $k1 4 0)" -- -d "$DB" verify -u alice
    # Wrong AES key, wrong private ID, another of alice's keys.
    run_lines 's3cr3t' "$(otp vvccccbbcdef 4a6f8e2d1c3b $k2 9 0)" -- -d "$DB" verify -u alice
    run_lines 's3cr3t' "$(otp vvccccbbcdef 111111111111 $k1 9 0)" -- -d "$DB" verify -u alice
    run_lines 's3cr3t' "$(otp vvccccbbcdeg 4a6f8e2d1c3c $k2 1 0)" -- -d "$DB" verify -u alice
    # The counter's top bit only says how the OTP was triggered: 0x8005 is 5.
    run_lines 's3cr3t' "$(otp vvccccbbcdef 4a6f8e2d1c3b $k1 $((0x8005)) 0)" -- -d "$DB" verify -u alice
    dump "$DB"

    # No stored password (key stored as hex): rejected with Require2Factor.
    # Without it the OTP alone is enough, even for alice, who has a password,
    # but a password that is entered is still checked.
    run_lines '' "$(otp vvccccbbcdeh 4a6f8e2d1c3d $k2 1 0)" -- -d "$DB" verify -u bob
    run_lines '' "$(otp vvccccbbcdeh 4a6f8e2d1c3d $k2 1 0)" -- -d "$DB" verify -u bob --no-require2factor
    run_lines 'extra' "$(otp vvccccbbcdeh 4a6f8e2d1c3d $k2 2 0)" -- -d "$DB" verify -u bob --no-require2factor
    run_lines '' "$(otp vvccccbbcdef 4a6f8e2d1c3b $k1 6 0)" -- -d "$DB" verify -u alice --no-require2factor
    # active=0 disables a key; the text 'false' does not.
    run_lines 's3cr3t' "$(otp vvccccbbcdei 4a6f8e2d1c3e $k1 1 0)" -- -d "$DB" verify -u carol
    sqlite3 "$DB" "UPDATE yubikeys SET active = 'false' WHERE username = 'carol';"
    run_lines 's3cr3t' "$(otp vvccccbbcdei 4a6f8e2d1c3e $k1 1 0)" -- -d "$DB" verify -u carol
    # A {clear} password; a plain-text password.
    run_lines '{weird}pw' "$(otp vvccccbbcdej 4a6f8e2d1c3f $k1 1 0)" -- -d "$DB" verify -u dave
    run_lines 'plain pw' "$(otp vvccccbbcdek 4a6f8e2d1c40 $k1 1 0)" -- -d "$DB" verify -u erin
    # An {SSHA} password and a NULL counter; a format the check cannot read; a
    # broken key.
    ssha=$(perl -MDigest::SHA=sha1 -MMIME::Base64 -e 'print "{SSHA}", encode_base64(sha1("anything" . "NaCl") . "NaCl", "")')
    sqlite3 "$DB" "UPDATE yubikeys SET password = '$ssha', counter = NULL WHERE username = 'dave';
                   UPDATE yubikeys SET secret = 'not-a-key' WHERE username = 'erin';"
    run_lines 'wrong' "$(otp vvccccbbcdej 4a6f8e2d1c3f $k1 1 0)" -- -d "$DB" verify -u dave
    run_lines 'anything' "$(otp vvccccbbcdej 4a6f8e2d1c3f $k1 1 0)" -- -d "$DB" verify -u dave
    sqlite3 "$DB" "UPDATE yubikeys SET password = '{nthash}0123456789abcdef0123456789abcdef' WHERE username = 'dave';"
    run_lines 'anything' "$(otp vvccccbbcdej 4a6f8e2d1c3f $k1 2 0)" -- -d "$DB" verify -u dave
    run_lines 'plain pw' "$(otp vvccccbbcdek 4a6f8e2d1c40 $k1 2 0)" -- -d "$DB" verify -u erin

    # Unknown user, a key that is not the user's, and a user without that key.
    run_lines '' "$(otp vvccccbbcdeh 4a6f8e2d1c3d $k2 5 0)" -- -d "$DB" verify -u nobody
    run_lines '' "$(otp vvccccbbcdeh 4a6f8e2d1c3d $k2 5 0)" -- -d "$DB" verify -u alice
    run_lines '' "$(otp vvccccbbcdel 4a6f8e2d1c41 $k2 5 0)" -- -d "$DB" verify -u alice
    # Not an OTP (not echoed back), no input, a bad option, no database.
    run_lines 's3cr3t' 's3cr3t' -- -d "$DB" verify -u alice
    run_lines 's3cr3t' "$(otp '' 4a6f8e2d1c3b $k1 5 0)" -- -d "$DB" verify -u alice
    run -d "$DB" verify -u alice
    run -d "$DB" verify --bogus
    run -d "$WORK/none.db" verify -u alice
    dump "$DB"

    # PERL_UNICODE changes nothing: add hashes the bytes of a password such as
    # pé, as Radiator checks them, and verify checks the same bytes.
    run_env PERL_UNICODE=SDA -- -d "$DB" add -u frank -P vvccccbbcden -p 4a6f8e2d1c42 -k $k1 -w 'pé' -l 'clé 1'
    check_crypt "$DB" frank 'pé'
    echo '# with PERL_UNICODE=SDA:'
    PERL_UNICODE=SDA run_lines 'pé' "$(otp vvccccbbcden 4a6f8e2d1c42 $k1 1 0)" -- -d "$DB" verify -u frank
    run_lines 'pé' "$(otp vvccccbbcden 4a6f8e2d1c42 $k1 2 0)" -- -d "$DB" verify -u frank
}

# The example wrapper: add, update (counters kept), reprogram (counters
# reset), and the values it refuses.
scenario_wrapper() {
    local k1=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d k2=0f1e2d3c4b5a69788796a5b4c3d2e1f0
    local -a rec=(cred_username=test.user cred_publicid=vvccccbbcdef cred_privateid=4a6f8e2d1c3b db_name="$DB")
    run -d "$DB" init >/dev/null
    make_wrapper "${rec[@]}" cred_secret=$k1 cred_password=abc123
    run_wrapper
    check_crypt "$DB" test.user abc123
    sqlite3 "$DB" "UPDATE yubikeys SET counter = 7, low = 3, accessed = '2026-10-01 12:00:00';"
    make_wrapper "${rec[@]}" cred_secret=$k1 cred_password=n3w cred_active=0 'cred_label=spare slot 2'
    run_wrapper
    check_crypt "$DB" test.user n3w
    make_wrapper "${rec[@]}" cred_secret=$k2
    run_wrapper
    dump "$DB"

    make_wrapper "${rec[@]}"
    run_wrapper
    make_wrapper "${rec[@]}" cred_secret=$k1 cred_password=a,b
    run_wrapper
    make_wrapper "${rec[@]}" cred_secret=$k1 'cred_password="quoted"'
    run_wrapper
    make_wrapper "${rec[@]}" cred_secret=$k1 'cred_label=spare, slot 2'
    run_wrapper
    make_wrapper "${rec[@]}" cred_secret=$k1 require2factor=maybe
    run_wrapper
    make_wrapper "${rec[@]}" cred_secret=bad-key
    chmod 744 "$WORK/user.sh"
    run_wrapper
    make_wrapper "${rec[@]}" cred_secret=$k1 db_name="$WORK/none.db"
    run_wrapper
    dump "$DB"
}

scenario_help() {
    run --help
    run --version
    run
    run bogus
    run --bogus-option list
    run -e rot13 list
    run -H md5 list
}

scenario_init() {
    run -d "$DB" list
    run -d "$DB" init
    schema "$DB"
    run -d "$DB" init
    stat -c '# db mode %a' "$DB"
    run -d "$WORK/sub/dir/yk.db" init
    stat -c '# new directory mode %a' "$WORK/sub/dir"
    run -d "$DB" list
    run -d "$DB" init --bogus
}

scenario_import() {
    run -d "$DB" init >/dev/null
    csv example.csv <"$ROOT/users.example.csv"
    run -d "$DB" import --dry-run example.csv
    run -d "$DB" import example.csv
    dump "$DB"
    check_crypt "$DB" test.user abc123
    run -d "$DB" list
    run -d "$DB" list test.user2
    run -d "$DB" list nobody
    run -d "$DB" list a b

    # Importing the same rows again fails and is rolled back.
    run -d "$DB" import example.csv
    run -d "$DB" list
}

scenario_import_formats() {
    run -d "$DB" init >/dev/null
    csv formats.csv <<'EOF'
# comment line, then a blank line

  alice , VVCCCCBBCDEF , 4A:6F:8E:2D:1C:3B , "6b1f 0a9d 2c7e 4f3a 8b5d 0c1e 9f2a 7b6d" , , YES
"bob",vvccccbbcdeg,ttttttttttttt,0f1e2d3c4b5a69788796a5b4c3d2e1f0
bob,vvccccbbcdeh,vvvvvvvvvvvv,0f1e2d3c4b5a69788796a5b4c3d2e1f0,,off
carol@example.com,vvccccbbcdei,0a1b2c3d4e5f,00112233445566778899aabbccddeeff,{weird}pw,n
EOF
    # Windows line endings on one more row
    printf 'dave,vvccccbbcdej,0a1b2c3d4e60,00112233445566778899aabbccddeef0,,1\r\n' >>"$WORK/formats.csv"

    # bob's first row has a 13-character private ID, so the import is refused...
    run -d "$DB" import "$WORK/formats.csv"
    # ...unless invalid rows are skipped.
    run -d "$DB" import --skip-invalid "$WORK/formats.csv"
    dump "$DB"
}

scenario_import_errors() {
    run -d "$DB" init >/dev/null
    csv bad.csv <<'EOF'
username,public_id,private_id,aes_key,password,active
bad user,vvccccbbcdef,4a6f8e2d1c3b,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
ok1,abc,4a6f8e2d1c3b,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
ok2,vvccccbbcdef,4a6f8e2d1c3,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
ok3,vvccccbbcdeg,4a6f8e2d1c3c,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6
ok4,vvccccbbcdeh,4a6f8e2d1c3d,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d,,maybe
ok5,vvccccbbcdei
ok6,vvccccbbcdei,4a6f8e2d1c3e,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d,pw,1,label,extra
dup1,vvccccbbcdej,4a6f8e2d1c3f,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
dup2,vvccccbbcdej,4a6f8e2d1c40,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
dup3,vvccccbbcdek,4a6f8e2d1c3f,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
EOF
    run -d "$DB" import --dry-run "$WORK/bad.csv"
    run -d "$DB" import --skip-invalid --dry-run "$WORK/bad.csv"
    run -d "$DB" import --skip-invalid "$WORK/bad.csv"
    dump "$DB"

    csv empty.csv <<'EOF'
# nothing but a comment
EOF
    run -d "$DB" import "$WORK/empty.csv"
    run -d "$DB" import
    run -d "$DB" import "$WORK/missing.csv"
    run -d "$DB" import "$WORK/bad.csv" "$WORK/empty.csv"
    run -d "$DB" import --bogus "$WORK/bad.csv"

    # A world-readable CSV produces a warning.
    chmod 644 "$WORK/empty.csv"
    run -d "$DB" import --dry-run "$WORK/empty.csv"

    # Importing into a database that does not exist yet.
    run -d "$WORK/none.db" import bad.csv
}

scenario_add() {
    run -d "$DB" init >/dev/null
    run -d "$DB" add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d -w 's3cr3t'
    check_crypt "$DB" alice 's3cr3t'
    run -d "$DB" add -u bob -P vvccccbbcdeg -p cccccccccccb -k 0f1e2d3c4b5a69788796a5b4c3d2e1f0 --no-password --inactive
    dump "$DB"

    # Duplicate public ID, then the same with --replace (counters reset).
    sqlite3 "$DB" "UPDATE yubikeys SET counter = 7, low = 3, accessed = '2026-01-01 00:00:00' WHERE username = 'alice';"
    run -d "$DB" add -u alice -P vvccccbbcdef -p 111111111111 -k 00000000000000000000000000000000 --no-password
    run -d "$DB" add --replace -u alice -P vvccccbbcdef -p 111111111111 -k 00000000000000000000000000000000 --no-password
    dump "$DB"

    # --replace when the new row clashes with two existing rows (one by
    # public ID, one by private ID): both are replaced by the single new row.
    run -d "$DB" add --replace -u carol -P vvccccbbcdeg -p 111111111111 -k ffffffffffffffffffffffffffffffff --no-password
    dump "$DB"

    # Missing values with no terminal to prompt on.
    run -d "$DB" add -u dave -P vvccccbbcdeh
    run -d "$DB" add -u dave -P vvccccbbcdeh -p 4a6f8e2d1c3b -k 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
    run -d "$DB" add -u 'bad name' -P vvccccbbcdeh -p 4a6f8e2d1c3b -k 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d --no-password
    run -d "$DB" add --bogus
    run -d "$WORK/none.db" add -u x -P vvccccbbcdeh -p 4a6f8e2d1c3b -k 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d --no-password
}

scenario_encodings() {
    run -d "$DB" -e hex -H clear init >/dev/null
    run -d "$DB" -e hex -H clear add -u hexuser -P vvccccbbcdef -p 4a6f8e2d1c3b -k 6B1F0A9D2C7E4F3A8B5D0C1E9F2A7B6D -w 'plain pw'
    run -d "$DB" -H clear add -u braceuser -P vvccccbbcdeg -p 4a6f8e2d1c3c -k 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d -w '{SHA}not-really'
    run_env SECRET_ENCODING=hex PASSWORD_HASH=clear -- -d "$DB" add -u envuser -P vvccccbbcdeh -p 4a6f8e2d1c3d -k 00112233445566778899aabbccddeeff -w "it's"
    dump "$DB"
}

scenario_modify() {
    run -d "$DB" init >/dev/null
    csv users.csv <<'EOF'
alice,vvccccbbcdef,4a6f8e2d1c3b,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
alice,vvccccbbcdeg,4a6f8e2d1c3c,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
bob,vvccccbbcdeh,4a6f8e2d1c3d,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
carol,vvccccbbcdei,4a6f8e2d1c3e,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
EOF
    run -d "$DB" import "$WORK/users.csv"
    run -d "$DB" disable alice
    run -d "$DB" enable alice VVCCCCBBCDEG
    run -d "$DB" disable bob
    dump "$DB"
    run -d "$DB" delete alice vvccccbbcdef
    run -d "$DB" delete bob
    run -d "$DB" delete bob
    # Quotes in arguments must not change the SQL: these match no rows,
    # and carol must still be active afterwards.
    run -d "$DB" enable "o'brien"
    run -d "$DB" disable "x' OR '1'='1"
    run -d "$DB" disable carol "x' OR '1'='1"
    run -d "$DB" enable
    run -d "$DB" disable a b c
    dump "$DB"
}

scenario_permissions() {
    run -d "$DB" init >/dev/null
    csv example.csv <"$ROOT/users.example.csv"
    run -d "$DB" import example.csv >/dev/null
    chmod 444 "$DB"
    run -d "$DB" disable test.user
    run -d "$DB" list test.user
    chmod 000 "$DB"
    run -d "$DB" list
    chmod 640 "$DB"
    mkdir "$WORK/ro" && chmod 555 "$WORK/ro"
    run -d "$WORK/ro/yk.db" init
    chmod 755 "$WORK/ro"
}

scenario_tools() {
    run_env SQLITE3=/nonexistent/sqlite3 -- -d "$DB" init
    run_env SQLITE3=/nonexistent/sqlite3 -- -d "$DB" config
}

scenario_config() {
    run config
    run -d /srv/radius/yubi.db -e hex config
    run_env DB_FILE=/opt/yk.db -- config
}

# Rows for the export scenarios: keys stored as base64 and as hex, a
# {crypt} password, a clear password with a comma and a quote, an inactive
# key, and a key that has been used (counters and accessed set).
export_rows() {
    local -a b=("$@")    # backend options, e.g. -b pg -d DB
    csv example.csv <"$ROOT/users.example.csv"
    "$SCRIPT" "${b[@]}" import example.csv >/dev/null
    "$SCRIPT" "${b[@]}" -e hex -H clear add -u comma.user -P vvccccbbcdef -p cccccccccccb \
        -k 00112233445566778899AABBCCDDEEFF -w 'a,b"c' --inactive </dev/null >/dev/null
}

scenario_export() {
    run -d "$DB" export out.csv
    run -d "$DB" init >/dev/null
    run -d "$DB" export empty.csv
    cat empty.csv; echo

    export_rows -d "$DB"
    sqlite3 "$DB" "UPDATE yubikeys SET counter = 40, low = 7, high = 1, accessed = '2026-10-01 12:00:00' WHERE username = 'test.user';"
    run -d "$DB" export out.csv
    stat -c '# out.csv mode %a' out.csv
    cat out.csv; echo
    check_crypt "$DB" test.user abc123

    run -d "$DB" export out.csv
    run -d "$DB" export --force out.csv
    run -d "$DB" export -
    run -d "$DB" export
    run -d "$DB" export a.csv b.csv
    run -d "$DB" export --bogus x.csv
    run -d "$DB" export "$WORK"
    run -d "$DB" export "$WORK/missing/x.csv"
    local -a leftovers=(.yubikey-export.*)
    [[ -e ${leftovers[0]} ]] || leftovers=()
    printf '# temporary files left: %d\n\n' "${#leftovers[@]}"

    # A stored key that is neither hex nor base64 is exported as it is.
    sqlite3 "$DB" "UPDATE yubikeys SET secret = 'not-a-key' WHERE username = 'test.user2';"
    run -d "$DB" export -
}

# A database to restore from: the export rows, a used key, a key in the old
# example format, and a username that onboarding import would not accept.
restore_source() {
    "$SCRIPT" -d "$WORK/src.db" init >/dev/null 2>&1
    export_rows -d "$WORK/src.db"
    sqlite3 "$WORK/src.db" "UPDATE yubikeys SET counter = 40, low = 7, high = 1, accessed = '2026-10-01 12:00:00', created = '2026-07-01 08:00:00' WHERE username = 'test.user';
        INSERT INTO yubikeys VALUES ('DOMAIN\\old user', 'plainpin', 'true', 'current_timestamp', '2026-09-01 10:00:00',
            'vvccccbbcdeg', 'tttttttttttt', '00112233445566778899AABBCCDDEEFF', 12, 3, 0, 'old, \"quoted\" key');"
    "$SCRIPT" -d "$WORK/src.db" export source.csv >/dev/null 2>&1
}

# Compare two export files, with times masked (a time set to "now" during the
# run can differ by a second); times_sqlite and times_pg check times exactly.
compare_exports() {
    printf '# %s vs %s (times masked): ' "$1" "$2"
    if cmp -s <(normalize <"$1") <(normalize <"$2"); then
        echo identical
    else
        echo differs:; diff <(normalize <"$1") <(normalize <"$2")
    fi
    echo
}

# SQLite counterpart of times_pg: created and accessed exactly, in a format the
# timestamp placeholder does not replace; a time set during the run is "now".
times_sqlite() {
    printf '# times in %s (UTC)\n' "${1##*/}"
    sqlite3 -batch -header -separator ' | ' "$1" \
        "SELECT username,
                CASE WHEN created >= datetime('now', '-1 hour') THEN 'now' ELSE replace(created, ' ', 'T') END AS created,
                replace(accessed, ' ', 'T') AS accessed
           FROM yubikeys ORDER BY username;"
    echo
}

scenario_restore() {
    restore_source
    cat source.csv; echo
    run -d "$DB" init >/dev/null

    # The default import is for onboarding and does not take an export.
    run -d "$DB" import source.csv

    run -d "$DB" import --from-export --dry-run source.csv
    run -d "$DB" import --from-export source.csv
    check_crypt "$DB" test.user abc123
    times_sqlite "$DB"
    "$SCRIPT" -d "$DB" export restored.csv >/dev/null 2>&1
    # Identical except the old-format row, which import normalizes.
    compare_exports source.csv restored.csv

    # Without --replace, existing keys make the whole restore fail.
    run -d "$DB" import --from-export source.csv

    # With --replace, the export's values come back, but counters never move
    # backward: test.user is ahead in the database (99/1) and keeps it;
    # the old-format key is behind (2/0) and gets the export's 12/3.
    # Moving a counter back needs the trigger out of the way (it exists to
    # refuse exactly that); init puts it back.
    sqlite3 "$DB" "DROP TRIGGER yubikeys_counters_forward;
        UPDATE yubikeys SET counter = 99, low = 1, accessed = '2026-10-12 11:00:00' WHERE username = 'test.user';
        UPDATE yubikeys SET counter = 2, low = 0 WHERE username = 'DOMAIN\\old user';
        UPDATE yubikeys SET password = 'changed', active = 0 WHERE username = 'test.user2';"
    "$SCRIPT" -d "$DB" init >/dev/null 2>&1
    run -d "$DB" import --from-export --replace source.csv
    dump "$DB"
    times_sqlite "$DB"
    "$SCRIPT" -d "$DB" export replaced.csv >/dev/null 2>&1
    compare_exports restored.csv replaced.csv
}

scenario_restore_errors() {
    run -d "$DB" init >/dev/null
    local header=username,public_id,private_id,aes_key,password,active,created,accessed,counter,low,high
    csv onboarding.csv <"$ROOT/users.example.csv"
    run -d "$DB" import --from-export onboarding.csv
    csv empty.csv </dev/null
    run -d "$DB" import --from-export empty.csv
    printf '%s\nalice,vvccccbbcdef,4a6f8e2d1c3b,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d,"unterminated,1,,,0,0,0\n' "$header" >bad1.csv
    run -d "$DB" import --from-export bad1.csv
    printf '%s\nalice,vvccccbbcdef,4a6f8e2d1c3b,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d,pass"word,1,,,0,0,0\n' "$header" >bad2.csv
    run -d "$DB" import --from-export bad2.csv

    {
        echo "$header"
        echo 'ok1,vvccccbbcdef,4a6f8e2d1c3b,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d,,1,2026-07-01 08:00:00,,0,0,0'
        echo 'short,vvccccbbcdeg,4a6f8e2d1c3c'
        printf 'bell\a,vvccccbbcdeh,4a6f8e2d1c3d,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d,,1,,,0,0,0\n'
        echo 'badkey,vvccccbbcdei,4a6f8e2d1c3e,ASNFZ4mrze8BI0VniavN7w==,,1,,,0,0,0'
        echo 'badcount,vvccccbbcdej,4a6f8e2d1c3f,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d,,1,,,x,0,0'
        echo 'dup,vvccccbbcdef,4a6f8e2d1c40,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d,,1,,,0,0,0'
        echo 'badtimes,vvccccbbcdek,4a6f8e2d1c41,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d,,1,2026-13-01 00:00:00,yesterday,5,1,0'
        # quoted fields: a comma, a doubled quote and a line break; Windows line ending
        printf 'multi,vvccccbbcdel,4a6f8e2d1c42,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d,"line1\nline2, ""q""",0,2026-07-01 08:00:00,2026-10-01 12:00:00,3,2,0\r\n'
    } >mixed.csv
    chmod 600 mixed.csv
    run -d "$DB" import --from-export mixed.csv
    run -d "$DB" import --from-export --skip-invalid mixed.csv
    dump "$DB"
}

scenario_pg_restore() {
    restore_source
    run -b pg -d "$PGDB" init-pg >/dev/null
    # A SQLite export restored into PostgreSQL, then exported again.
    run -b pg -d "$PGDB" import --from-export source.csv
    check_crypt_pg test.user abc123
    "$SCRIPT" -b pg -d "$PGDB" export restored.csv >/dev/null 2>&1
    compare_exports source.csv restored.csv
    times_pg

    pgq "$PGDB" "ALTER TABLE yubikeys DISABLE TRIGGER yubikeys_counters_forward;
        UPDATE yubikeys SET counter = 99, low = 1, accessed = '2026-10-12 11:00:00+00' WHERE username = 'test.user';
        UPDATE yubikeys SET counter = 2, low = 0 WHERE username = 'DOMAIN\\old user';
        UPDATE yubikeys SET password = 'changed', active = 0 WHERE username = 'test.user2';
        ALTER TABLE yubikeys ENABLE TRIGGER yubikeys_counters_forward;"
    run -b pg -d "$PGDB" import --from-export --replace source.csv
    dump_pg
    times_pg
}

scenario_pg_update() {
    local k1=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d k2=0f1e2d3c4b5a69788796a5b4c3d2e1f0
    run -b pg -d "$PGDB" init-pg >/dev/null
    run -b pg -d "$PGDB" add --update -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k1 -w 's3cr3t'
    pgq "$PGDB" "UPDATE yubikeys SET counter = 7, low = 3, high = 1, created = '2026-07-01 08:00:00+00', accessed = '2026-10-01 12:00:00+00';"
    run -b pg -d "$PGDB" add --update -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k1 -w 'n3w' --inactive
    check_crypt_pg alice 'n3w'
    run -b pg -d "$PGDB" -e hex add --update -u alice.b -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k1 --no-password
    dump_pg
    times_pg
    run -b pg -d "$PGDB" add --update -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k2 --no-password
    dump_pg
    times_pg

    "$SCRIPT" -b pg -d "$PGDB" add -u bob -P vvccccbbcdeg -p 4a6f8e2d1c3c -k $k1 --no-password >/dev/null
    "$SCRIPT" -b pg -d "$PGDB" add -u carol -P vvccccbbcdeh -p 4a6f8e2d1c3d -k $k1 --no-password >/dev/null
    pgq "$PGDB" "UPDATE yubikeys SET counter = 5, low = 1 WHERE username IN ('bob', 'carol');"
    run_lines username,public_id,private_id,aes_key,password,active "bob,vvccccbbcdeg,4a6f8e2d1c3c,$k1,pw,1" \
              "carol,vvccccbbcdeh,999999999999,$k1,,1" "dave,vvccccbbcdei,4a6f8e2d1c3e,$k1,,1" \
              -- -b pg -d "$PGDB" import --update -
    dump_pg
    run_lines "bob,vvccccbbcdeg,4a6f8e2d1c3c,$k1,other,0" "erin,vvccccbbcdej,4a6f8e2d1c3f,$k1" -- -b pg -d "$PGDB" import -
    run -b pg -d "$PGDB" list

    # The example wrapper, against PostgreSQL.
    make_wrapper cred_username=bob cred_publicid=vvccccbbcdeg cred_privateid=4a6f8e2d1c3c cred_secret=$k1 \
                 cred_password=wrapped db_backend=pg db_name="$PGDB"
    run_wrapper
    check_crypt_pg bob wrapped
}

scenario_pg_verify() {
    local k1=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
    run -b pg -d "$PGDB" init-pg >/dev/null
    "$SCRIPT" -b pg -d "$PGDB" add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k1 -w 's3cr3t' >/dev/null
    "$SCRIPT" -b pg -d "$PGDB" add -u carol -P vvccccbbcdei -p 4a6f8e2d1c3e -k $k1 --no-password --inactive >/dev/null
    run_lines 's3cr3t' "$(otp vvccccbbcdef 4a6f8e2d1c3b $k1 3 1)" -- -b pg -d "$PGDB" verify -u alice
    run_lines 's3cr3t' "$(otp vvccccbbcdef 4a6f8e2d1c3b $k1 3 1)" -- -b pg -d "$PGDB" verify -u alice
    run_lines 'wrong' "$(otp vvccccbbcdef 4a6f8e2d1c3b $k1 4 0)" -- -b pg -d "$PGDB" verify -u alice
    run_lines '' "$(otp vvccccbbcdei 4a6f8e2d1c3e $k1 1 0)" -- -b pg -d "$PGDB" verify -u carol
    dump_pg
    # Radiator's login role cannot run it (it cannot read the table in full).
    pgq postgres "ALTER ROLE ${PGT}_radiator PASSWORD 'test-only';"
    local out rc=0
    out=$(printf '%s\n' 's3cr3t' "$(otp vvccccbbcdef 4a6f8e2d1c3b $k1 5 0)" \
            | PGHOST=127.0.0.1 PGUSER="${PGT}_radiator" PGPASSWORD=test-only "$SCRIPT" -b pg -d "$PGDB" verify -u alice 2>&1) || rc=$?
    printf '$ (as radiator) yubikey-db.sh -b pg -d <T>_db verify -u alice\n%s\n[exit %d]\n\n' "$out" "$rc"
}

scenario_pg_export() {
    run -b pg -d "$PGDB" init-pg >/dev/null
    export_rows -b pg -d "$PGDB"
    pgq "$PGDB" "UPDATE yubikeys SET counter = 40, low = 7, high = 1, accessed = '2026-10-01 12:00:00+00' WHERE username = 'test.user';"
    run -b pg -d "$PGDB" export out.csv
    stat -c '# out.csv mode %a' out.csv
    cat out.csv; echo
    run -b pg -d "$PGDB" export -
    # Radiator's login role cannot export.
    pgq postgres "ALTER ROLE ${PGT}_radiator PASSWORD 'test-only';"
    run_env PGHOST=127.0.0.1 PGUSER="${PGT}_radiator" PGPASSWORD=test-only -- -b pg -d "$PGDB" export radiator.csv
}

# PostgreSQL behavior that needs no server.
scenario_pg_offline() {
    local env old=$((PG_MAJOR - 1))
    local -a assignments
    run -b mysql list
    run init-pg
    run_env PSQL=/nonexistent/psql -- -b pg list
    run_env PG_ADMIN_ROLE=Bad-Name -- -b pg list
    # PostgreSQL older than PG_MAJOR is refused (a stand-in psql reports the
    # major version before it).
    printf '#!/bin/sh\ncat >/dev/null\necho "%s|%s"\n' $((old * 10000 + 4)) "$old.4" >"$WORK/psql-old"
    chmod +x "$WORK/psql-old"
    run_env PSQL="$WORK/psql-old" -- -b pg -d yubikey init-pg
    run_env PSQL="$WORK/psql-old" -- -b pg -d yubikey init
    run -b pg config
    for env in DB_BACKEND=pg PGHOST=db.example.com PGHOST=/var/run/postgresql \
               'PGHOST=db.example.com PGPORT=6432 PGSSLMODE=require' \
               'PGHOST=db.example.com PGSSLROOTCERT=/etc/radiator/pg-ca.crt' PGSERVICE=yubikey \
               'PGSERVICE=yubikey PGDATABASE=radius' PG_RADIATOR_ROLE=radiusd \
               'PGHOST=db1.example.com,db2.example.com PGSSLROOTCERT=/etc/radiator/pg-ca.crt' \
               'PGHOST=db1,db2 PGCONNECT_TIMEOUT=3 PGTARGETSESSIONATTRS=primary' PGCONNECT_TIMEOUT=0; do
        read -ra assignments <<<"$env"
        printf '$ %s yubikey-db.sh -b pg config | grep -E "DB|ConnectTimeout"\n' "$env"
        env "${assignments[@]}" "$SCRIPT" -b pg config 2>&1 | grep -E '^ +(DB(Source|Username)|ConnectTimeout)|error'
        echo
    done
    printf '$ yubikey-db.sh -b pg -d radius config | grep DB\n'
    "$SCRIPT" -b pg -d radius config | grep -E '^ +DB(Source|Username)'
    echo
}

scenario_pg_init() {
    run -b pg -d "$PGDB" list
    run -b pg -d "$PGDB" init-pg --admin "${PGT}_op" --admin "${PGT}_jane.doe"
    schema_pg
    run -b pg -d "$PGDB" init-pg
    run -b pg -d "$PGDB" init
    run -b pg -d "$PGDB" list
    run -b pg -d "$PGDB" init --bogus
    run -b pg -d "$PGDB" init-pg --bogus
    run -b pg -d "$PGDB" init-pg --admin Bad-Login
    run -b pg -d "$PGDB" init-pg --admin jane..doe
    run -b pg -d bad-name init-pg
    run -b pg -d "$PGDB" init-pg --set-password
    pgq postgres "CREATE DATABASE ${PGT}_empty;"
    run -b pg -d "${PGT}_empty" list
}

# The admins: list, add and remove. This user may create roles, but is no
# superuser, so list shows "?" for a password. It made the admin role, and is
# a member of it: a role with other rights, which remove leaves alone. The
# e2e lab runs these as postgres, with a password and an open session.
scenario_pg_admin() {
    # admin list without the width of its columns, which the roles' names
    # set, and with <USER> for this user.
    admin_list() { run "$@" admin list | sed -E "s/^ $(id -un) /<USER> /; s/ +/ /g; s/-{3,}/---/g"; }
    local -a P=(-b pg -d "$PGDB")
    run -d "$WORK/x.db" admin list
    run "${P[@]}" init-pg --admin "${PGT}_op" >/dev/null
    admin_list "${P[@]}"
    run "${P[@]}" admin add "${PGT}_jane.doe"
    run "${P[@]}" admin add "${PGT}_jane.doe"
    admin_list "${P[@]}"
    # A role that is there already, with a login or without one.
    pgq postgres "CREATE ROLE ${PGT}_dba LOGIN CREATEDB; CREATE ROLE ${PGT}_team;"
    run "${P[@]}" admin add "${PGT}_dba"
    run "${P[@]}" admin add "${PGT}_team"
    run "${P[@]}" admin add "${PGT}_radiator"
    run "${P[@]}" admin add Bad-Login
    run "${P[@]}" admin add
    run "${P[@]}" admin add a b
    run "${P[@]}" admin list extra
    run "${P[@]}" admin bogus
    run "${P[@]}" admin remove "${PGT}_dba"
    run "${P[@]}" admin remove "${PGT}_radiator"
    run "${P[@]}" admin remove nobody
    run "${P[@]}" admin remove "jane'doe"
    run "${P[@]}" admin remove "${PGT}_jane.doe"
    run "${P[@]}" admin remove "${PGT}_jane.doe"
    admin_list "${P[@]}"
    # One that owns something stays. So does the only one.
    pgq "$PGDB" "SET ROLE ${PGT}_admin; CREATE TABLE notes (); ALTER TABLE notes OWNER TO ${PGT}_admin;
                 GRANT SELECT ON notes TO ${PGT}_op;"
    run "${P[@]}" admin remove "${PGT}_op"
    pgq "$PGDB" "SET ROLE ${PGT}_admin; DROP TABLE notes;"
    pgq postgres "REVOKE ${PGT}_admin FROM ${PGT}_dba; REVOKE ${PGT}_admin FROM CURRENT_USER;"
    run -b pg -d postgres admin remove "${PGT}_op"
    admin_list -b pg -d postgres
    # The clean-up drops the database, so this user needs its rights back.
    pgq postgres "GRANT ${PGT}_admin TO CURRENT_USER;"
}

scenario_pg_import() {
    run -b pg -d "$PGDB" init-pg >/dev/null
    csv example.csv <"$ROOT/users.example.csv"
    run -b pg -d "$PGDB" import --dry-run example.csv
    run -b pg -d "$PGDB" import example.csv
    dump_pg
    check_crypt_pg test.user abc123
    run -b pg -d "$PGDB" list
    run -b pg -d "$PGDB" list test.user2
    run -b pg -d "$PGDB" list nobody

    # Importing the same rows again fails and is rolled back.
    run -b pg -d "$PGDB" import example.csv
    run -b pg -d "$PGDB" list
    # With --replace the rows are overwritten, and their counters reset.
    pgq "$PGDB" "UPDATE yubikeys SET counter = 9;"
    run -b pg -d "$PGDB" import --replace example.csv
    run -b pg -d "$PGDB" list
}

scenario_pg_add() {
    run -b pg -d "$PGDB" init-pg >/dev/null
    run -b pg -d "$PGDB" add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d -w 's3cr3t'
    check_crypt_pg alice 's3cr3t'
    run -b pg -d "$PGDB" add -u bob -P vvccccbbcdeg -p cccccccccccb -k 0f1e2d3c4b5a69788796a5b4c3d2e1f0 --no-password --inactive
    dump_pg

    # Duplicate public ID, then the same with --replace (counters reset).
    pgq "$PGDB" "UPDATE yubikeys SET counter = 7, low = 3, accessed = now() WHERE username = 'alice';"
    run -b pg -d "$PGDB" add -u alice -P vvccccbbcdef -p 111111111111 -k 00000000000000000000000000000000 --no-password
    run -b pg -d "$PGDB" add --replace -u alice -P vvccccbbcdef -p 111111111111 -k 00000000000000000000000000000000 --no-password
    dump_pg

    # --replace when the new row clashes with two existing rows (one by
    # public ID, one by private ID): both are replaced by the single new row.
    run -b pg -d "$PGDB" add --replace -u carol -P vvccccbbcdeg -p 111111111111 -k ffffffffffffffffffffffffffffffff --no-password
    dump_pg
}

scenario_pg_encodings() {
    run -b pg -d "$PGDB" init-pg >/dev/null
    run -b pg -d "$PGDB" -e hex -H clear add -u hexuser -P vvccccbbcdef -p 4a6f8e2d1c3b -k 6B1F0A9D2C7E4F3A8B5D0C1E9F2A7B6D -w 'plain pw'
    run -b pg -d "$PGDB" -H clear add -u braceuser -P vvccccbbcdeg -p 4a6f8e2d1c3c -k 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d -w '{SHA}not-really'
    # Quotes, backslashes and dollar signs must be stored exactly as given.
    run -b pg -d "$PGDB" -H clear add -u quoteuser -P vvccccbbcdeh -p 4a6f8e2d1c3d -k 00112233445566778899aabbccddeeff -w "it's \\ \$\$ :x"
    dump_pg
}

scenario_pg_modify() {
    run -b pg -d "$PGDB" init-pg >/dev/null
    csv users.csv <<'EOF'
alice,vvccccbbcdef,4a6f8e2d1c3b,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
alice,vvccccbbcdeg,4a6f8e2d1c3c,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
bob,vvccccbbcdeh,4a6f8e2d1c3d,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
carol,vvccccbbcdei,4a6f8e2d1c3e,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
EOF
    run -b pg -d "$PGDB" import "$WORK/users.csv"
    run -b pg -d "$PGDB" disable alice
    run -b pg -d "$PGDB" enable alice VVCCCCBBCDEG
    run -b pg -d "$PGDB" disable bob
    dump_pg
    run -b pg -d "$PGDB" delete alice vvccccbbcdef
    run -b pg -d "$PGDB" delete bob
    run -b pg -d "$PGDB" delete bob
    # Quotes in arguments must not change the SQL: these match no rows,
    # and carol must still be active afterwards.
    run -b pg -d "$PGDB" enable "o'brien"
    run -b pg -d "$PGDB" disable "x' OR '1'='1"
    run -b pg -d "$PGDB" disable carol "x' OR '1'='1"
    dump_pg
}

# What Radiator's login role can and cannot do, using the queries from
# 'config' with Radiator's %-substitutions filled in.
scenario_pg_radiator() {
    run -b pg -d "$PGDB" init-pg >/dev/null
    csv example.csv <"$ROOT/users.example.csv"
    run -b pg -d "$PGDB" import example.csv >/dev/null
    pgq postgres "ALTER ROLE ${PGT}_radiator PASSWORD 'test-only';"

    as_radiator "select secret, active, userId, counter, low, high, password from yubikeys where username='test.user2' and tokenId='cbdefghijklr'"
    radiator_save 5 2 1791314814 login-a
    run -b pg -d "$PGDB" list test.user2

    # Counters only move forward: the same OTP saved twice (two logins at
    # the same moment), or an older one, is refused.
    radiator_save 5 2 1791314815 login-b
    radiator_save 4 9 1791314815 login-b
    # Except the same counters saved again by the same login, as Radiator
    # does when the answer to its first save was lost (the primary stopped
    # while the save waited for a standby). Older counters stay refused, and
    # so does a save that names no login: Radiator's clause before this
    # version, or one whose login ID is missing.
    radiator_save 5 2 1791314815 login-a
    radiator_save 4 9 1791314815 login-a
    as_radiator "update yubikeys set accessed=to_timestamp(1791314815), counter=5, low=2, high=0 where username='test.user2' and tokenId='cbdefghijklr'"
    radiator_save 5 2 1791314815 ''
    radiator_save 5 3 1791314815 login-c
    pgtable "SELECT counter, low, login_id FROM yubikeys WHERE username = 'test.user2';"
    echo
    # A save that names no login (an older clause, or the scripts) leaves no
    # login ID behind, so no later save can match it.
    as_radiator "update yubikeys set accessed=to_timestamp(1791314816), counter=5, low=4, high=0 where username='test.user2' and tokenId='cbdefghijklr'"
    pgtable "SELECT counter, low, login_id FROM yubikeys WHERE username = 'test.user2';"
    echo
    radiator_save 5 4 1791314816 ''
    # Radiator's role can neither read nor write the login ID.
    as_radiator "select login_id from yubikeys"
    as_radiator "update yubikeys set login_id = 'login-c'"

    # A table made by 1.8.1 has no login_id column, and its trigger refuses
    # every second save of the same counters. Radiator's clause saves there
    # as before, and init adds the column.
    pgq "$PGDB" "ALTER TABLE yubikeys DROP COLUMN login_id;
        CREATE OR REPLACE FUNCTION yubikeys_counters_forward() RETURNS trigger LANGUAGE plpgsql AS \$\$
        BEGIN
            RAISE EXCEPTION 'counter violation: YubiKey % already used this OTP or a later one', OLD.tokenId
                USING ERRCODE = 'check_violation';
        END \$\$;
        CREATE OR REPLACE TRIGGER yubikeys_counters_forward
            BEFORE UPDATE OF counter, low ON yubikeys FOR EACH ROW
            WHEN ((NEW.counter, NEW.low) <= (OLD.counter, OLD.low))
            EXECUTE FUNCTION yubikeys_counters_forward();"
    radiator_save 6 0 1791314817 login-d
    radiator_save 6 0 1791314817 login-d
    run -b pg -d "$PGDB" init
    radiator_save 7 0 1791314818 login-e
    radiator_save 7 0 1791314818 login-e

    # A database made before 1.2.1 has no trigger: init adds it.
    pgq "$PGDB" "DROP TRIGGER yubikeys_counters_forward ON yubikeys;"
    as_radiator "update yubikeys set counter=7, low=0 where username='test.user2' and tokenId='cbdefghijklr'"
    run -b pg -d "$PGDB" init
    as_radiator "update yubikeys set counter=7, low=0 where username='test.user2' and tokenId='cbdefghijklr'"

    as_radiator "update yubikeys set active=1 where username='test.user2'"
    as_radiator "insert into yubikeys (username, tokenId, userId, secret) values ('x', 'x', 'x', 'x')"
    as_radiator "delete from yubikeys"
    as_radiator "select * from yubikeys"

    # The management script refuses to run as Radiator's role.
    run_env PGHOST=127.0.0.1 PGUSER="${PGT}_radiator" PGPASSWORD=test-only -- -b pg -d "$PGDB" list
    run_env PGHOST=127.0.0.1 PGUSER="${PGT}_radiator" PGPASSWORD=test-only -- -b pg -d "$PGDB" disable test.user
}

# Labels: set by add, import (the 7th field) and label; kept by --update and
# --replace when none is given; listed, exported and restored. A database made
# before 1.8.0 gets the label column from init.
scenario_labels() {
    local k1=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d k2=0f1e2d3c4b5a69788796a5b4c3d2e1f0
    local old_header=username,public_id,private_id,aes_key,password,active,created,accessed,counter,low,high
    run -d "$DB" init >/dev/null
    run -d "$DB" add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k1 --no-password -l 'primary, slot 1'
    run -d "$DB" add -u alice -P vvccccbbcdeg -p 4a6f8e2d1c3c -k $k2 --no-password
    csv labels.csv <<'EOF'
username,public_id,private_id,aes_key,password,active,label
bob,vvccccbbcdeh,4a6f8e2d1c3d,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d,,1,  "spare slot 2"
bob,vvccccbbcdei,4a6f8e2d1c3e,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d,,,clé de secours
carol,vvccccbbcdej,4a6f8e2d1c3f,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
EOF
    run -d "$DB" import labels.csv
    run -d "$DB" list
    run -d "$DB" list bob

    # One YubiKey of one user at a time; '' removes the label.
    run -d "$DB" label alice VVCCCCBBCDEG "alice's backup, slot 2"
    run -d "$DB" label carol vvccccbbcdej 'loaner'
    run -d "$DB" label carol vvccccbbcdej ''
    run -d "$DB" label bob vvccccbbcdef 'not bob'"'"'s'
    run -d "$DB" label nobody vvccccbbcdef x
    run -d "$DB" label alice vvccccbbcdef "x' OR '1'='1"
    run -d "$DB" label alice vvccccbbcdef "$(printf '%0255d' 0)"
    run -d "$DB" label alice vvccccbbcdef "$(printf '%0256d' 0)"
    run -d "$DB" label alice vvccccbbcdef $'tab\there'
    run -d "$DB" label alice vvccccbbcdef
    run -d "$DB" label alice vvccccbbcdef a b
    run -d "$WORK/none.db" label alice vvccccbbcdef x
    run -d "$DB" label alice vvccccbbcdef 'primary, slot 1'
    dump "$DB"

    # Without a label, --update and --replace keep the YubiKey's label, also
    # when its keys changed; a label that is given replaces it.
    sqlite3 "$DB" "UPDATE yubikeys SET counter = 5, low = 1 WHERE username IN ('alice', 'bob');"
    run -d "$DB" add --update -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k1 -w 'n3w'
    run -d "$DB" add --replace -u alice -P vvccccbbcdeg -p 4a6f8e2d1c3c -k $k2 --no-password
    run_lines "bob,vvccccbbcdeh,999999999999,$k1,,0" "bob,vvccccbbcdei,4a6f8e2d1c3e,$k1,,1,new label" \
              -- -d "$DB" import --update -
    run -d "$DB" add --update -u carol -P vvccccbbcdej -p 4a6f8e2d1c3f -k $k1 --no-password -l 'loaner, returned'
    dump "$DB"

    # Invalid labels in a CSV file.
    {
        printf 'dave,vvccccbbcdek,4a6f8e2d1c40,%s,,1,bell\a\n' $k1
        printf 'erin,vvccccbbcdel,4a6f8e2d1c41,%s,,1,bad \xff byte\n' $k1
        printf 'frank,vvccccbbcdeu,4a6f8e2d1c42,%s,,1,%0256d\n' $k1 0
        printf 'gina,vvccccbbcden,4a6f8e2d1c43,%s,,1,a,b\n' $k1
    } >bad.csv
    chmod 600 bad.csv
    run -d "$DB" import --dry-run bad.csv

    # UTF-8 labels go to the one Perl process that import starts. The rows
    # after a bad label still get the right answers. The limit counts
    # characters: 255 é (510 bytes) pass.
    {
        printf 'hank,vvccccbbcdeb,4a6f8e2d1c46,%s,,1,clé 1\n' $k1
        printf 'hank,vvccccbbcdec,4a6f8e2d1c47,%s,,1,%s\n' $k1 "$(printf 'é%.0s' {1..255})"
        printf 'ivy,vvccccbbcded,4a6f8e2d1c48,%s,,1,bad \xff byte\n' $k1
        printf 'ivy,vvccccbbcdee,4a6f8e2d1c49,%s,,1,%s\n' $k1 "$(printf 'é%.0s' {1..256})"
        printf 'jack,vvccccbbcdef,4a6f8e2d1c4a,%s,,1,next \xc2\x85 line\n' $k1
        printf 'jack,vvccccbbcdeg,4a6f8e2d1c4b,%s,pw,1,ключ 2\n' $k1
    } >utf8.csv
    chmod 600 utf8.csv
    run -d "$WORK/utf8.db" init >/dev/null
    # A stand-in perl counts the starts: one for the whole import.
    mkdir bin
    cat >bin/perl <<EOF
#!/bin/sh
echo >>"$WORK/perl-starts"
exec $(command -v perl) "\$@"
EOF
    chmod +x bin/perl
    : >perl-starts
    PATH=$WORK/bin:$PATH run -d "$WORK/utf8.db" import --skip-invalid utf8.csv
    echo "perl starts: $(wc -l <perl-starts)"
    echo
    sqlite3 -batch -separator ' | ' "$WORK/utf8.db" \
        'SELECT username, tokenId, length(label), substr(label, 1, 12) FROM yubikeys ORDER BY userId;'
    echo
    # PERL_UNICODE changes nothing: export and restore pass labels such as
    # clé and ключ as their bytes.
    "$SCRIPT" -d "$WORK/utf8.db" export utf8-export.csv >/dev/null 2>&1
    run_env PERL_UNICODE=SDA -- -d "$WORK/utf8.db" export utf8-sda.csv
    compare_exports utf8-export.csv utf8-sda.csv
    "$SCRIPT" -d "$WORK/utf8-sda.db" init >/dev/null 2>&1
    run_env PERL_UNICODE=SDA -- -d "$WORK/utf8-sda.db" import --from-export utf8-export.csv
    "$SCRIPT" -d "$WORK/utf8-sda.db" export utf8-restored.csv >/dev/null 2>&1
    compare_exports utf8-export.csv utf8-restored.csv

    # Export and restore keep the labels.
    run -d "$DB" export -
    "$SCRIPT" -d "$DB" export all.csv >/dev/null 2>&1
    "$SCRIPT" -d "$WORK/restored.db" init >/dev/null 2>&1
    run -d "$WORK/restored.db" import --from-export all.csv
    "$SCRIPT" -d "$WORK/restored.db" export restored.csv >/dev/null 2>&1
    compare_exports all.csv restored.csv

    # An export made before 1.8.0 (no label column) still restores; with
    # --replace, the YubiKeys keep their labels.
    printf '%s\n' "$old_header" "alice,vvccccbbcdef,4a6f8e2d1c3b,$k1,,1,2026-07-01 08:00:00,,9,0,0" \
        "henry,vvccccbbcder,4a6f8e2d1c44,$k1,,1,2026-07-01 08:00:00,,0,0,0" \
        "ivan,vvccccbbcdet,4a6f8e2d1c45,$k1,,1,2026-07-01 08:00:00,,0,0,0,a label" >old-export.csv
    chmod 600 old-export.csv
    run -d "$DB" import --from-export --replace old-export.csv
    run -d "$DB" import --from-export --replace --skip-invalid old-export.csv
    run -d "$DB" list

    # A database made before 1.8.0: the commands ask for init, which adds the
    # column at the end, as a new table has it.
    old_sqlite_db "$WORK/old.db"
    run -d "$WORK/old.db" list
    run -d "$WORK/old.db" label olduser vvccccbbcdef x
    run -d "$WORK/old.db" init
    schema "$WORK/old.db"
    run -d "$WORK/old.db" init
    run -d "$WORK/old.db" label olduser vvccccbbcdef 'after the upgrade'
    dump "$WORK/old.db"
    # A file with no yubikeys table.
    sqlite3 "$WORK/other.db" "CREATE TABLE users (name text);"
    run -d "$WORK/other.db" list
}

scenario_pg_labels() {
    local k1=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d k2=0f1e2d3c4b5a69788796a5b4c3d2e1f0
    local old_header=username,public_id,private_id,aes_key,password,active,created,accessed,counter,low,high
    run -b pg -d "$PGDB" init-pg >/dev/null
    run -b pg -d "$PGDB" add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k1 --no-password -l 'primary, slot 1'
    run_lines username,public_id,private_id,aes_key,password,active,label \
              "alice,vvccccbbcdeg,4a6f8e2d1c3c,$k2,,1,clé de secours" "bob,vvccccbbcdeh,4a6f8e2d1c3d,$k1" \
              -- -b pg -d "$PGDB" import -
    run -b pg -d "$PGDB" label bob VVCCCCBBCDEH "bob's only key"
    run -b pg -d "$PGDB" label bob vvccccbbcdef x
    run -b pg -d "$PGDB" label alice vvccccbbcdef "$(printf '%0256d' 0)"
    run -b pg -d "$PGDB" label alice vvccccbbcdef "x' OR '1'='1 \\ \$\$"
    run -b pg -d "$PGDB" list

    # Without a label, --update and --replace keep the YubiKey's label.
    pgq "$PGDB" "UPDATE yubikeys SET counter = 5, low = 1 WHERE username = 'alice';"
    run -b pg -d "$PGDB" add --update -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $k1 -w 'n3w'
    run -b pg -d "$PGDB" add --replace -u alice -P vvccccbbcdeg -p 4a6f8e2d1c3c -k $k2 --no-password
    run_lines "bob,vvccccbbcdeh,999999999999,$k1,,1" -- -b pg -d "$PGDB" import --update -
    run -b pg -d "$PGDB" label alice vvccccbbcdef 'primary, slot 1'
    dump_pg

    # Export and restore keep the labels; an export made before 1.8.0 still
    # restores, and with --replace the YubiKeys keep their labels.
    run -b pg -d "$PGDB" export -
    printf '%s\n' "$old_header" "alice,vvccccbbcdef,4a6f8e2d1c3b,$k1,,1,2026-07-01 08:00:00,,9,0,0" \
        "henry,vvccccbbcder,4a6f8e2d1c44,$k1,,1,2026-07-01 08:00:00,,0,0,0" >old-export.csv
    chmod 600 old-export.csv
    run -b pg -d "$PGDB" import --from-export --replace old-export.csv
    run -b pg -d "$PGDB" list

    # Radiator's login role cannot read or change labels.
    pgq postgres "ALTER ROLE ${PGT}_radiator PASSWORD 'test-only';"
    as_radiator "select label from yubikeys"
    as_radiator "update yubikeys set label = 'x'"

    # A table made before 1.8.0: the commands ask for init, which adds the
    # column; Radiator's grants stay as they were.
    pgq "$PGDB" "DROP TRIGGER log_yubikeys ON yubikeys; ALTER TABLE yubikeys DROP COLUMN label;"
    run -b pg -d "$PGDB" list
    run -b pg -d "$PGDB" label alice vvccccbbcdef x
    run -b pg -d "$PGDB" init
    run -b pg -d "$PGDB" init
    schema_pg
    run -b pg -d "$PGDB" label alice vvccccbbcdef 'after the upgrade'
    run -b pg -d "$PGDB" list
}

# Migration checks that need no PostgreSQL server.
scenario_migrate_offline() {
    run_migrate --version
    run_migrate
    run_migrate --mode copy src.db
    run_migrate -e rot13 src.db
    run_migrate --bogus src.db
    run_migrate a.db b.db
    # A missing source. psql may not be installed here: the scenario needs no
    # server, and true stands in for it.
    run_migrate PSQL=true -- "$WORK/missing.db"
}

scenario_migrate_new() {
    make_source
    run -b pg -d "$PGDB" init-pg >/dev/null
    sha256sum src.db >src.sum

    run_migrate -d "$PGDB" --dry-run src.db
    run -b pg -d "$PGDB" list
    run_migrate -d "$PGDB" src.db
    dump_pg
    times_pg
    check_crypt_pg test.user abc123
    printf '# SQLite source unchanged: %s\n\n' "$(sha256sum -c --quiet src.sum >/dev/null 2>&1 && echo yes || echo NO)"

    # A second first-time migration is refused.
    run_migrate -d "$PGDB" src.db

    # AES keys stored as hex instead.
    pgq "$PGDB" "DELETE FROM yubikeys;"
    run_migrate -d "$PGDB" -e hex src.db
    dump_pg

    # A SQLite database made before 1.8.0, with no label column.
    old_sqlite_db "$WORK/old.db"
    pgq "$PGDB" "DELETE FROM yubikeys;"
    run_migrate -d "$PGDB" old.db
    dump_pg

    # PERL_UNICODE changes nothing: a label such as clé is copied and checked
    # as its bytes.
    cp src.db utf8.db
    sqlite3 utf8.db "UPDATE yubikeys SET label = 'clé 1' WHERE username = 'olduser';"
    pgq "$PGDB" "DELETE FROM yubikeys;"
    run_migrate PERL_UNICODE=SDA -- -d "$PGDB" utf8.db
    pgq "$PGDB" "SELECT username || ': ' || label FROM yubikeys WHERE label <> '' ORDER BY username;"
    echo
}

# Cutover: after the first copy, SQLite and PostgreSQL both change, then sync.
scenario_migrate_sync() {
    make_source
    run -b pg -d "$PGDB" init-pg >/dev/null
    run_migrate -d "$PGDB" src.db >/dev/null

    # SQLite: test.user logs in again (counter ahead), and a key is added.
    sqlite3 src.db "UPDATE yubikeys SET counter = 41, low = 2, accessed = '2026-10-12 09:00:00' WHERE username = 'test.user';
        INSERT INTO yubikeys VALUES ('newuser', '', 1, '2026-10-11 08:00:00', '', 'vvccccbbcdeh', 'cccccccccccf', '0f1e2d3c4b5a69788796a5b4c3d2e1f0', 0, 0, 0, 'added on SQLite');"
    # PostgreSQL: olduser logs in via Radiator (counter ahead of SQLite) and
    # gets a label, an admin changes test.user2's password, and a key exists
    # only here.
    pgq "$PGDB" "UPDATE yubikeys SET counter = 15, low = 1, accessed = '2026-10-12 10:00:00+00', label = 'labeled in PostgreSQL' WHERE username = 'olduser';
        UPDATE yubikeys SET password = 'changed-in-pg' WHERE username = 'test.user2';
        INSERT INTO yubikeys (username, tokenId, userId, secret) VALUES ('pgonly', 'vvccccbbcdei', '999999999999', 'ABEiM0RVZneImaq7zN3u/w==');"

    run_migrate -d "$PGDB" --mode sync --dry-run src.db
    run_migrate -d "$PGDB" --mode sync src.db
    dump_pg
    times_pg
    # The change log has the added key, and not the counters.
    log_lines -b pg -d "$PGDB" | tail -n 3
    echo
    # Running it again changes nothing.
    run_migrate -d "$PGDB" --mode sync src.db

    # A SQLite key whose public ID belongs to a different key in PostgreSQL.
    sqlite3 src.db "INSERT INTO yubikeys VALUES ('clash', '', 1, '2026-08-01 08:00:00', '', 'vvccccbbcdei', '777777777777', '0f1e2d3c4b5a69788796a5b4c3d2e1f0', 0, 0, 0, '');"
    run_migrate -d "$PGDB" --mode sync src.db
    run_migrate -d "$PGDB" --mode sync --skip-invalid src.db

    # Service accounts and groups are not copied, and a warning says so.
    run_lines 'backup-password-1' -- -d src.db service add svc.backup >/dev/null
    run -d src.db group add netadmins >/dev/null
    run_migrate -d "$PGDB" --mode sync --dry-run --skip-invalid src.db
}

scenario_migrate_invalid() {
    "$SCRIPT" -d "$WORK/src.db" init >/dev/null 2>&1
    sqlite3 src.db <<'EOF'
INSERT INTO yubikeys VALUES ('good', '', 1, '2026-07-01 08:00:00', '', 'vvccccbbcdef', '4a6f8e2d1c3b', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 0, 0, 0, '');
INSERT INTO yubikeys VALUES ('', '', 1, '2026-07-01 08:00:00', '', 'vvccccbbcdeg', '4a6f8e2d1c3c', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 0, 0, 0, '');
INSERT INTO yubikeys VALUES ('bell' || char(7), '', 1, '2026-07-01 08:00:00', '', 'vvccccbbcdeh', '4a6f8e2d1c3d', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 0, 0, 0, '');
INSERT INTO yubikeys VALUES ('badpub', '', 1, '2026-07-01 08:00:00', '', 'abc', '4a6f8e2d1c3e', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 0, 0, 0, '');
INSERT INTO yubikeys VALUES ('badpriv', '', 1, '2026-07-01 08:00:00', '', 'vvccccbbcdei', 'xyz', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 0, 0, 0, '');
INSERT INTO yubikeys VALUES ('badkey', '', 1, '2026-07-01 08:00:00', '', 'vvccccbbcdej', '4a6f8e2d1c40', 'not-a-key', 0, 0, 0, '');
INSERT INTO yubikeys VALUES ('badactive', '', 'maybe', '2026-07-01 08:00:00', '', 'vvccccbbcdek', '4a6f8e2d1c41', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 0, 0, 0, '');
INSERT INTO yubikeys VALUES ('badcounter', '', 1, '2026-07-01 08:00:00', '', 'vvccccbbcdel', '4a6f8e2d1c42', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 'x', 0, 0, '');
-- the same private ID twice once lowercased
INSERT INTO yubikeys VALUES ('dup1', '', 1, '2026-07-01 08:00:00', '', 'vvccccbbcden', 'cccccccccccb', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 0, 0, 0, '');
INSERT INTO yubikeys VALUES ('dup2', '', 1, '2026-07-01 08:00:00', '', 'vvccccbbcder', 'CCCCCCCCCCCB', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 0, 0, 0, '');
-- the text 'false', which Radiator treats as active, becomes 0 (reported)
INSERT INTO yubikeys VALUES ('offuser', '', 'false', '2026-07-01 08:00:00', '', 'vvccccbbcdeu', '4a6f8e2d1c44', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 0, 0, 0, '');
-- a bad accessed time is cleared, not rejected
INSERT INTO yubikeys VALUES ('badtime', '', 1, '2026-07-01 08:00:00', 'yesterday', 'vvccccbbcdet', '4a6f8e2d1c43', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 0, 0, 0, '');
-- labels: too long, or with a control character
INSERT INTO yubikeys VALUES ('longlabel', '', 1, '2026-07-01 08:00:00', '', 'vvccccbbcdev', '4a6f8e2d1c45', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 0, 0, 0, hex(zeroblob(128)));
INSERT INTO yubikeys VALUES ('tablabel', '', 1, '2026-07-01 08:00:00', '', 'vvccccbbcdbc', '4a6f8e2d1c46', '6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d', 0, 0, 0, 'tab' || char(9) || 'label');
EOF
    run -b pg -d "$PGDB" init-pg >/dev/null
    run_migrate -d "$PGDB" src.db
    run -b pg -d "$PGDB" list
    run_migrate -d "$PGDB" --skip-invalid src.db
    dump_pg
}

scenario_migrate_errors() {
    make_source
    printf 'not a database\n' >text.db
    sqlite3 other.db "CREATE TABLE users (name text);"

    run_migrate -d "${PGT}_db" src.db
    run -b pg -d "$PGDB" init-pg >/dev/null
    pgq postgres "CREATE DATABASE ${PGT}_empty;"
    run_migrate -d "${PGT}_empty" src.db
    run_migrate -d "$PGDB" text.db
    run_migrate -d "$PGDB" other.db

    # Radiator's login role cannot migrate.
    pgq postgres "ALTER ROLE ${PGT}_radiator PASSWORD 'test-only';"
    run_migrate PGHOST=127.0.0.1 PGUSER="${PGT}_radiator" PGPASSWORD=test-only -- -d "$PGDB" src.db

    # If the fingerprint read disagrees with the copied data, nothing is
    # committed. A stand-in sqlite3 alters one password in the JSON read only.
    cat >sqlite3-tamper <<EOF
#!/bin/sh
case " \$* " in
    *" -json "*) $(command -v sqlite3) "\$@" | sed 's/"plainpin"/"tampered"/' ;;
    *)           exec $(command -v sqlite3) "\$@" ;;
esac
EOF
    chmod +x sqlite3-tamper
    run_migrate SQLITE3="$WORK/sqlite3-tamper" -- -d "$PGDB" src.db
    run -b pg -d "$PGDB" list

    # A PostgreSQL table made before 1.8.0 must be brought up to date first.
    pgq "$PGDB" "DROP TRIGGER log_yubikeys ON yubikeys; ALTER TABLE yubikeys DROP COLUMN label;"
    run_migrate -d "$PGDB" src.db
}

# --------------------------------------------------------------------------
# yubikey-anycast.sh, against stand-ins: a RADIUS server that checks each
# request the way Radiator's AuthBy SQLYUBIKEY checks a login (the
# Message-Authenticator, the user, PIN and public ID, the OTP and its
# counters), a TACACS+ server that checks the login and authorization the
# way Radiator's <ServerTACACSPLUS> answers them, and ip and ss commands that
# keep lo's addresses and the listening sockets in files.
# --------------------------------------------------------------------------

# Start the stand-in RADIUS server, with the shared secret SECRET, for the
# check's key in $WORK/state/key. It reads what to do with each request from
# $WORK/radius/mode: accept (check it, as Radiator would), reject, silent (no
# answer), badsecret (sign the answer with another secret), or "ahead N" (the
# database's usage counter moves N past the last OTP accepted; then accept),
# and logs each OTP to $WORK/radius/log. Sets RADIUS_PID and PORT.
start_radius() {
    mkdir -p "$WORK/radius"
    rm -f -- "${WORK:?}/radius/port"    # from a server started before
    echo accept >"$WORK/radius/mode"
    cat >"$WORK/radius/server.pl" <<'EOF'
use strict;
use warnings;
use Socket qw(PF_INET SOCK_DGRAM INADDR_LOOPBACK pack_sockaddr_in unpack_sockaddr_in);
use Digest::MD5 qw(md5);
use Crypt::Rijndael;

my ($dir, $keyfile, $secret) = @ARGV;
socket(my $s, PF_INET, SOCK_DGRAM, 0) or die "socket: $!";
bind($s, pack_sockaddr_in(0, INADDR_LOOPBACK)) or die "bind: $!";
my ($port) = unpack_sockaddr_in(getsockname($s));
open my $fh, ">", "$dir/port.tmp" or die;
print $fh "$port\n";
close $fh;
rename "$dir/port.tmp", "$dir/port" or die;

sub hmac_md5 {
    my ($k, $m) = @_;
    $k = md5($k) if length $k > 64;
    $k .= "\0" x (64 - length $k);
    md5(($k ^ ("\x5c" x 64)) . md5(($k ^ ("\x36" x 64)) . $m));
}
sub slurp { open my $f, "<", $_[0] or return ""; local $/; my $c = <$f> // ""; $c =~ s/\s+\z//; $c }
sub note { open my $f, ">>", "$dir/log" or die; print $f "$_[0]\n"; close $f }

# The counters of each key (by private ID), as in a row just imported with
# --replace or renewed.
my %seen;
while (1) {
    my $from = recv($s, my $req, 4096, 0);
    next unless defined $from && length $req >= 20;
    my $mode = slurp("$dir/mode");
    next if $mode eq "silent";
    my ($code, $id, $len) = unpack "C C n", $req;
    my $auth = substr($req, 4, 16);
    my (%attr, $ma_at);
    for (my $i = 20; $i + 2 <= $len; ) {
        my ($t, $l) = unpack "C C", substr($req, $i, 2);
        last if $l < 2;
        $attr{$t} = substr($req, $i + 2, $l - 2);
        $ma_at = $i + 2 if $t == 80;
        $i += $l;
    }
    # Radiator drops a request without a correct Message-Authenticator.
    my $zeroed = $req;
    substr($zeroed, $ma_at, 16) = "\0" x 16 if defined $ma_at;
    if (!defined $ma_at || hmac_md5($secret, $zeroed) ne $attr{80}) { note("wrong Message-Authenticator: dropped"); next }
    my ($pw, $prev, $hidden) = ("", $auth, $attr{2} // "");
    for (my $i = 0; $i < length $hidden; $i += 16) {
        my $c = substr($hidden, $i, 16);
        $pw .= $c ^ md5($secret . $prev);
        $prev = $c;
    }
    $pw =~ s/\0+\z//;
    my ($pin, $otp) = split /:/, $pw, 2;
    $otp //= "";
    my $user = $attr{1} // "";
    my %k = map { /^(\w+)=(.*)$/ ? ($1, $2) : () } split /\n/, slurp($keyfile);
    my ($result, $reason) = (2, "");
    if ($mode eq "reject") {
        ($result, $reason) = (3, "Yubikey secret not found in database");
        note("$user: rejected, as told");
    } elsif ($user ne ($k{user} // "") || $pin ne ($k{pin} // "") || substr($otp, 0, 12) ne ($k{public_id} // "")) {
        ($result, $reason) = (3, "Wrong user, PIN or public ID");
    } else {
        (my $hex = substr($otp, 12)) =~ tr/cbdefghijklnrtuv/0123456789abcdef/;
        my $token = Crypt::Rijndael->new(pack("H32", $k{aes_key}), Crypt::Rijndael::MODE_ECB())
                                   ->decrypt(pack("H32", $hex));
        my $crc = 0xffff;
        for my $b (unpack "C*", $token) {
            $crc ^= $b;
            for (1 .. 8) { my $lsb = $crc & 1; $crc >>= 1; $crc ^= 0x8408 if $lsb }
        }
        my ($priv, $c, $sess) = unpack "H12 v x3 C", $token;
        $c &= 0x7fff;
        my $last = $seen{$k{private_id}} //= [0, 0];
        my ($counter, $session) = @$last;
        if ($mode =~ /^ahead (\d+)$/) {
            ($counter, $session) = ($counter + $1, 0);
            @$last = ($counter, $session);
            open my $m, ">", "$dir/mode" or die;
            print $m "accept\n";
            close $m;
        }
        if ($crc != 0xf0b8 || $priv ne $k{private_id}) {
            ($result, $reason) = (3, "Wrong OTP");
        } elsif ($counter > $c || ($counter == $c && $session >= $sess)) {
            ($result, $reason) = (3, "Replay attack detected");
        } else {
            @$last = ($c, $sess);
        }
        note("$user: OTP with usage counter $c, session $sess: " . ($result == 2 ? "accepted" : "rejected: $reason"));
    }
    my $attrs = $result == 3 ? pack("C C", 18, 2 + length $reason) . $reason : "";
    my $rep = pack("C C n", $result, $id, 20 + length $attrs) . $auth . $attrs;
    substr($rep, 4, 16) = md5($rep . ($mode eq "badsecret" ? "another secret" : $secret));
    send($s, $rep, 0, $from);
}
EOF
    perl "$WORK/radius/server.pl" "$WORK/radius" "$WORK/state/key" "$1" &
    RADIUS_PID=$!
    for _ in $(seq 50); do [[ -s $WORK/radius/port ]] && break; sleep 0.1; done
    PORT=$(<"$WORK/radius/port")
}

# Start the stand-in TACACS+ server, with the key KEY, for the account in
# $WORK/state/tacacs. Like Radiator, it asks for the password of an ASCII
# login, answers an authorization of service=shell with priv-lvl=1, and
# answers a request it can't decrypt with an error, then closes the
# connection. It reads what to do with each connection from
# $WORK/tacacs/mode: accept (check the user and password), fail (refuse the
# login), authorfail (refuse the authorization), silent (no answer), close
# (close the connection at once) or badkey (answer with another key), and
# logs each request to $WORK/tacacs/log. Sets TACACS_PID and TPORT.
start_tacacs() {
    mkdir -p "$WORK/tacacs"
    rm -f -- "${WORK:?}/tacacs/port"    # from a server started before
    echo accept >"$WORK/tacacs/mode"
    cat >"$WORK/tacacs/server.pl" <<'EOF'
use strict;
use warnings;
use IO::Socket::INET;
use Digest::MD5 qw(md5);

my ($dir, $file, $key) = @ARGV;
my $l = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => 0, Listen => 5, Proto => "tcp")
    or die "listen: $!";
open my $fh, ">", "$dir/port.tmp" or die;
print $fh $l->sockport, "\n";
close $fh;
rename "$dir/port.tmp", "$dir/port" or die;

sub slurp { open my $f, "<", $_[0] or return ""; local $/; my $c = <$f> // ""; $c =~ s/\s+\z//; $c }
sub note { open my $f, ">>", "$dir/log" or die; print $f "$_[0]\n"; close $f }
sub hide {
    my ($k, $sid, $ver, $seq, $body) = @_;
    my ($out, $pad) = ("", "");
    for (my $i = 0; $i < length $body; $i += 16) {
        $pad = md5(pack("N", $sid) . $k . pack("C C", $ver, $seq) . $pad);
        $out .= substr($body, $i, 16) ^ $pad;
    }
    substr($out, 0, length $body);
}
# One packet from the connection: (version, type, seq, session ID, body),
# the body decrypted with KEY.
sub packet {
    my $c = shift;
    my $buf = "";
    while (length $buf < 12 || length $buf < 12 + unpack("x8 N", $buf)) {
        sysread($c, $buf, 4096, length $buf) or return;
    }
    my ($v, $t, $seq, undef, $sid, $len) = unpack "C C C C N N", $buf;
    ($v, $t, $seq, $sid, hide($key, $sid, $v, $seq, substr($buf, 12, $len)));
}
sub reply {
    my ($c, $k, $v, $t, $seq, $sid, $body) = @_;
    syswrite($c, pack("C C C C N N", $v, $t, $seq, 0, $sid, length $body) . hide($k, $sid, $v, $seq, $body));
}
sub authen { my ($st, $msg) = @_; pack("C C n n", $st, 0, length $msg, 0) . $msg }

my @held;   # connections kept open without an answer
while (my $c = $l->accept) {
    my $mode = slurp("$dir/mode");
    my %k = map { /^(\w+)=(.*)$/ ? ($1, $2) : () } split /\n/, slurp($file);
    my $rk = $mode eq "badkey" ? "another key" : $key;
    my ($v, $t, $seq, $sid, $body) = packet($c) or next;
    if ($mode eq "close") { close $c; note("closed"); next }
    if ($mode eq "silent") { push @held, $c; note("no answer"); next }
    note("answers with another key") if $mode eq "badkey";
    if ($t == 1) {
        my ($action, $priv, $type, $svc, $ul, $pl, $rl, $dl, $rest) = unpack "C8 a*", $body;
        if ($ul + $pl + $rl + $dl != length $rest) {
            reply($c, $rk, $v, $t, $seq + 1, $sid, authen(7, "Inconsistent lengths"));
            note("authentication: cannot decrypt (a wrong key?)");
            next;
        }
        my $user = substr($rest, 0, $ul);
        my $port = substr($rest, $ul, $pl);
        reply($c, $rk, $v, $t, $seq + 1, $sid, authen(5, "Password: "));
        (undef, undef, $seq, undef, $body) = packet($c) or next;
        my ($ml, undef, undef, $pw) = unpack "n n C a*", $body;
        $pw = substr($pw, 0, $ml);
        my $ok = $mode ne "fail" && $user eq ($k{user} // "") && $pw eq ($k{password} // "");
        reply($c, $rk, $v, $t, $seq + 1, $sid, $ok ? authen(1, "") : authen(2, "No such user"));
        note("authentication: ASCII login (type $type, action $action, service $svc, priv-lvl $priv) of $user from port $port: "
             . ($ok ? "PASS" : "FAIL"));
    } elsif ($t == 2) {
        my ($meth, $priv, $type, $svc, $ul, $pl, $rl, $n, $rest) = unpack "C8 a*", $body;
        my @lens = unpack "C$n", $rest;
        my $i = $n + $ul + $pl + $rl;
        my @args = map { my $a = substr($rest, $i, $_); $i += $_; $a } @lens;
        my $user = substr($rest, $n, $ul);
        my $ok = $mode ne "authorfail" && $args[0] eq "service=shell";
        my @r = $ok ? ("priv-lvl=1") : ();
        reply($c, $rk, $v, $t, $seq + 1, $sid, pack("C C n n", $ok ? 1 : 0x10, scalar @r, 0, 0)
                                               . pack("C*", map { length } @r) . join("", @r));
        note("authorization (method $meth) of $user: @args: " . ($ok ? "PASS_ADD @r" : "FAIL"));
    }
    close $c;
}
EOF
    perl "$WORK/tacacs/server.pl" "$WORK/tacacs" "$WORK/state/tacacs" "$1" &
    TACACS_PID=$!
    for _ in $(seq 50); do [[ -s $WORK/tacacs/port ]] && break; sleep 0.1; done
    TPORT=$(<"$WORK/tacacs/port")
}

# A stand-in for sleep, in $WORK/fakes, for the services that run in the
# background ('run'), with $WORK/fakes first on PATH. It waits a tenth of
# the time asked. So a service checks about every 0.1 s, not every 1 s: the
# scripts allow no INTERVAL shorter than 1 s. The scenarios wait for the
# results of the checks, not for set times.
fake_sleep() {
    mkdir -p "$WORK/fakes"
    cat >"$WORK/fakes/sleep" <<'EOF'
#!/bin/sh
exec perl -e 'select undef, undef, undef, $ARGV[0] / 10' "$1"
EOF
    chmod +x "$WORK/fakes/sleep"
}

# Stand-ins for ip and ss: $WORK/lo has lo's addresses besides 127.0.0.1
# (ADDRESS/PREFIX lines), and ip logs each change to $WORK/ip.log;
# $WORK/lo.lifetime has those with a lifetime (ADDRESS/PREFIX SECONDS),
# which never ends here; $WORK/listen and $WORK/listen-tcp have the UDP and TCP sockets ss lists
# (see listening). Also $WORK/proc, with net.ipv4.ip_nonlocal_bind and
# net.ipv6.ip_nonlocal_bind set to 1. And stand-ins for hostname and sleep
# (fake_sleep), in $WORK/fakes, which anycast_env and start_run put first on
# PATH: hostname prints $HOST_S, since 'list' makes its username column as
# wide as anycast-HOST.
make_fakes() {
    : >"$WORK/lo"
    : >"$WORK/lo.lifetime"
    : >"$WORK/listen"
    : >"$WORK/listen-tcp"
    cat >"$WORK/ip" <<'EOF'
#!/bin/bash
lo=$FAKE_DIR/lo
case "$*" in
    "-o addr show dev lo")
        echo '1: lo    inet 127.0.0.1/8 scope host lo\       valid_lft forever preferred_lft forever'
        while read -r a; do
            if [[ $a == *:* ]]; then f=inet6; else f=inet; fi
            t=$(sed -n "s|^$a \(.*\)|\1sec|p" "$lo.lifetime")
            echo "1: lo    $f $a scope global ${t:+dynamic }lo\\       valid_lft ${t:-forever} preferred_lft ${t:-forever}"
        done <"$lo" ;;
    "-4 addr add "*" dev lo" | "-6 addr add "*" dev lo nodad")
        grep -qxF "$4" "$lo" && { echo "RTNETLINK answers: File exists" >&2; exit 2; }
        echo "$4" >>"$lo"
        echo "ip $*" >>"$FAKE_DIR/ip.log" ;;
    "-4 addr change "*" dev lo valid_lft "* | "-6 addr change "*" dev lo valid_lft "*)
        grep -qxF "$4" "$lo" || { echo "RTNETLINK answers: No such file or directory" >&2; exit 2; }
        grep -vF "$4 " "$lo.lifetime" >"$lo.lifetime.new"
        [[ $8 == forever ]] || echo "$4 $8" >>"$lo.lifetime.new"
        mv "$lo.lifetime.new" "$lo.lifetime"
        echo "ip $*" >>"$FAKE_DIR/ip.log" ;;
    "-4 addr del "*" dev lo" | "-6 addr del "*" dev lo")
        grep -qxF "$4" "$lo" || { echo "RTNETLINK answers: Cannot assign requested address" >&2; exit 2; }
        grep -vxF "$4" "$lo" >"$lo.new"
        mv "$lo.new" "$lo"
        grep -vF "$4 " "$lo.lifetime" >"$lo.lifetime.new"
        mv "$lo.lifetime.new" "$lo.lifetime"
        echo "ip $*" >>"$FAKE_DIR/ip.log" ;;
    *)  echo "ip stand-in: unexpected arguments: $*" >&2; exit 1 ;;
esac
EOF
    cat >"$WORK/ss" <<'EOF'
#!/bin/bash
case "$*" in
    -Hlun) cat "$FAKE_DIR/listen" ;;
    -Hltn) cat "$FAKE_DIR/listen-tcp" ;;
    -Htno) cat "$FAKE_DIR/connected" ;;
    *)     echo "ss stand-in: unexpected arguments: $*" >&2; exit 1 ;;
esac
EOF
    mkdir -p "$WORK/fakes"
    cat >"$WORK/fakes/hostname" <<EOF
#!/bin/bash
case "\$*" in
    -s) echo $HOST_S ;;
    *)  echo "hostname stand-in: unexpected arguments: \$*" >&2; exit 1 ;;
esac
EOF
    chmod +x "$WORK/ip" "$WORK/ss" "$WORK/fakes/hostname"
    fake_sleep
    mkdir -p "$WORK/proc/net/ipv4" "$WORK/proc/net/ipv6"
    echo 1 >"$WORK/proc/net/ipv4/ip_nonlocal_bind"
    echo 1 >"$WORK/proc/net/ipv6/ip_nonlocal_bind"
}

# listening ADDRESS:PORT...: the UDP sockets the ss stand-in lists.
listening() {
    : >"$WORK/listen"
    local a
    for a in "$@"; do printf 'UNCONN 0      0      %s      0.0.0.0:*\n' "$a" >>"$WORK/listen"; done
}

# listening_tcp ADDRESS:PORT...: the TCP sockets it lists.
listening_tcp() {
    : >"$WORK/listen-tcp"
    local a
    for a in "$@"; do printf 'LISTEN 0      4096   %s      0.0.0.0:*\n' "$a" >>"$WORK/listen-tcp"; done
}

# Run yubikey-anycast.sh with the test's directories and stand-ins (those
# for vtysh and etcdctl are made by frr_fakes; without them, FRR is not
# installed. The one for systemctl is made by scenario_anycast_restart;
# without it, no stop is known to be a restart).
anycast_env() {
    env TZ=UTC PATH="$WORK/fakes:$PATH" ANYCAST_STATE_DIR="$WORK/state" ANYCAST_RUN_DIR="$WORK/run" PROC_SYS="$WORK/proc" \
        ANYCAST_CONF_D="$WORK/conf.d" ANYCAST_FRR_CONF="$WORK/frr.conf" IP="$WORK/ip" SS="$WORK/ss" VTYSH="$WORK/vtysh" \
        ETCDCTL="$WORK/etcdctl" SYSTEMCTL="$WORK/systemctl" FAKE_DIR="$WORK" "$ANYCAST" "$@"
}

# Start 'run' in the background, its output in $WORK/run.log. Sets RUN_PID
# (the script's own process, which env replaces itself with).
start_run() {
    env TZ=UTC PATH="$WORK/fakes:$PATH" ANYCAST_STATE_DIR="$WORK/state" ANYCAST_RUN_DIR="$WORK/run" PROC_SYS="$WORK/proc" \
        ANYCAST_CONF_D="$WORK/conf.d" ANYCAST_FRR_CONF="$WORK/frr.conf" IP="$WORK/ip" SS="$WORK/ss" VTYSH="$WORK/vtysh" \
        ETCDCTL="$WORK/etcdctl" SYSTEMCTL="$WORK/systemctl" FAKE_DIR="$WORK" "$ANYCAST" -c anycast.conf run >"$WORK/run.log" 2>&1 &
    RUN_PID=$!
}

# Run it, with no standard input, and record it: any ARGS...
any() {
    local out rc=0
    out=$(anycast_env "$@" </dev/null 2>&1) || rc=$?
    printf '$ yubikey-anycast.sh %s\n%s%s[exit %d]\n\n' "$*" "$out" "${out:+$'\n'}" "$rc"
}

# enroll: 'enroll', recorded with the new key's random values masked (each
# masked only if it has the right form), then 'yubikey-db.sh import
# --replace -' with its output into $DB.
enroll() {
    local rc=0
    anycast_env enroll >"$WORK/enroll.csv" 2>"$WORK/enroll.err" || rc=$?
    printf '$ yubikey-anycast.sh enroll\n'
    sed -E 's/^(anycast-[a-z0-9-]+),vv[cbdefghijklnrtuv]{10},[0-9a-f]{12},[0-9a-f]{32},[A-Za-z0-9]{20},1$/\1,vv<PUBLIC ID>,<PRIVATE ID>,<AES KEY>,<PIN>,1/' \
        "$WORK/enroll.csv"
    cat "$WORK/enroll.err"
    printf '[exit %d]\n\n' "$rc"
    run_from "$WORK/enroll.csv" -d "$DB" import --replace -
}

# enroll_tacacs: 'enroll-tacacs', recorded with the new password masked (if
# it has the right form), then 'yubikey-db.sh service add' (or 'service
# password', if the account exists) with its output into $DB.
enroll_tacacs() {
    local rc=0 sub=add
    anycast_env enroll-tacacs >"$WORK/enroll.pw" 2>"$WORK/enroll.err" || rc=$?
    printf '$ yubikey-anycast.sh enroll-tacacs\n'
    sed -E 's/^[A-Za-z0-9]{32}$/<PASSWORD>/' "$WORK/enroll.pw"
    cat "$WORK/enroll.err"
    printf '[exit %d]\n\n' "$rc"
    if [[ -n $(sqlite3 "$DB" "SELECT 1 FROM service_accounts WHERE username = 'svc.anycast-$HOST_S'") ]]; then sub=password; fi
    run_from "$WORK/enroll.pw" -d "$DB" service "$sub" "svc.anycast-$HOST_S"
}

# conf LINE...: write the settings file anycast.conf.
conf() { printf '%s\n' "$@" >"$WORK/anycast.conf"; }

# wait_status STATE: wait up to 10 s for the running check to be in STATE.
wait_status() {
    for _ in $(seq 100); do
        grep -qx "state=$1" "$WORK/run/status" 2>/dev/null && return
        sleep 0.1
    done
    echo "# timed out waiting for state=$1"
}

# The commands, the settings, the key, and one login at a time.
scenario_anycast() {
    make_fakes
    any
    any -V
    any bogus
    any -c missing.conf check
    conf 'ADDRESSES=192.0.2.153' 'SECRET=x' 'BOGUS=1'
    any -c anycast.conf check
    conf 'ADDRESSES="192.0.2.153 2001:db8::1 300.1.1.1"' 'SECRET=x'
    any -c anycast.conf withdraw
    conf 'ADDRESSES=192.0.2.153' 'SECRET=x' 'INTERVAL=0'
    any -c anycast.conf withdraw
    conf 'ADDRESSES=192.0.2.153' 'SECRET=x' 'TIMEOUT=6'
    any -c anycast.conf withdraw
    conf 'SECRET=x'
    any -c anycast.conf withdraw
    conf '# no secret' 'ADDRESSES = 192.0.2.153' 'SECRET'
    any -c anycast.conf withdraw

    # No key yet.
    conf 'ADDRESSES = "192.0.2.153  2001:DB8:153:0::153"' "SECRET='a secret with spaces'" 'TIMEOUT=1'
    any -c anycast.conf check

    # A key, in the database. A second one keeps the public ID, and
    # replaces the first in the database.
    run -d "$DB" init >/dev/null
    enroll
    stat -c '# %n mode %a' state state/key state/counter
    printf '# key file: %s\n' "$(cut -d= -f1 state/key | paste -sd' ')"
    first=$(grep public_id state/key)
    enroll
    printf '# same public ID: %s\n\n' "$([[ $(grep public_id state/key) == "$first" ]] && echo yes || echo no)"
    run -d "$DB" list | sed -E 's/vv[cbdefghijklnrtuv]{10}/vv<PUBLIC ID>/'

    # Logins. Radiator must also listen on both anycast addresses.
    start_radius 'a secret with spaces'
    conf 'ADDRESSES = "192.0.2.153  2001:DB8:153:0::153"' "SECRET='a secret with spaces'" 'TIMEOUT=1' "PORT=$PORT"
    any -c anycast.conf check
    listening "192.0.2.153:$PORT"
    any -c anycast.conf check
    listening "192.0.2.153:$PORT" "[2001:db8:153::153]:$PORT"
    any -c anycast.conf check
    any -c anycast.conf check
    echo reject >radius/mode
    any -c anycast.conf check
    echo silent >radius/mode
    any -c anycast.conf check
    # An answer signed with another secret is not Radiator's.
    echo badsecret >radius/mode
    any -c anycast.conf check
    echo accept >radius/mode
    conf 'ADDRESSES=192.0.2.153' 'SECRET=wrong' 'TIMEOUT=1' "PORT=$PORT"
    any -c anycast.conf check
    conf 'ADDRESSES = "192.0.2.153  2001:DB8:153:0::153"' "SECRET='a secret with spaces'" 'TIMEOUT=1' "PORT=$PORT"
    # The database is ahead of the counter file (restored from a backup).
    echo 'ahead 10' >radius/mode
    any -c anycast.conf check
    printf '# the server saw:\n'
    cat radius/log
    echo

    # TACACS+ too: with TACACS_KEY, the check also logs in over TACACS+, as
    # the account that enroll-tacacs makes, at the same time, and both must
    # pass. The counter file first moves past the OTPs the RADIUS server has
    # seen.
    echo 100 >state/counter
    local -a base=('ADDRESSES = "192.0.2.153  2001:DB8:153:0::153"' "SECRET='a secret with spaces'" 'TIMEOUT=1' "PORT=$PORT")
    conf "${base[@]}" "TACACS_KEY='a key'" 'TACACS_PORT=0'
    any -c anycast.conf check
    conf "${base[@]}" "TACACS_KEY='a key'"
    any -c anycast.conf check
    enroll_tacacs
    stat -c '# %n mode %a' state/tacacs
    printf '# tacacs file: %s\n\n' "$(cut -d= -f1 state/tacacs | paste -sd' ')"
    start_tacacs 'a key'
    conf "${base[@]}" "TACACS_KEY='a key'" "TACACS_PORT=$TPORT"
    any -c anycast.conf check
    listening_tcp "192.0.2.153:$TPORT" "[2001:db8:153::153]:$TPORT"
    any -c anycast.conf check
    echo fail >tacacs/mode
    any -c anycast.conf check
    echo authorfail >tacacs/mode
    any -c anycast.conf check
    echo silent >tacacs/mode
    any -c anycast.conf check
    echo close >tacacs/mode
    any -c anycast.conf check
    # An answer with another key, and the check with another key.
    echo badkey >tacacs/mode
    any -c anycast.conf check
    echo accept >tacacs/mode
    conf "${base[@]}" "TACACS_KEY='another key'" "TACACS_PORT=$TPORT"
    any -c anycast.conf check
    # Only the RADIUS login fails.
    conf "${base[@]}" "TACACS_KEY='a key'" "TACACS_PORT=$TPORT"
    echo reject >radius/mode
    any -c anycast.conf check
    echo accept >radius/mode
    # A new password, set in the database with 'service password'.
    enroll_tacacs
    any -c anycast.conf check
    printf '# the TACACS+ server saw:\n'
    cat tacacs/log
    echo
    kill "$TACACS_PID"
    wait "$TACACS_PID" 2>/dev/null
    any -c anycast.conf check
    cp state/tacacs tacacs.saved
    echo 'user=svc.someone-else' >state/tacacs
    any -c anycast.conf check
    echo 'name=x' >state/tacacs
    any -c anycast.conf check
    mv tacacs.saved state/tacacs
    conf "${base[@]}"

    # Nothing listening on the port.
    kill "$RADIUS_PID"
    wait "$RADIUS_PID" 2>/dev/null
    any -c anycast.conf check

    # PERL_UNICODE changes nothing: a secret and a TACACS+ key such as sécret
    # go out as their bytes.
    start_radius 'sécret'
    start_tacacs 'clé'
    listening "192.0.2.153:$PORT"
    listening_tcp "192.0.2.153:$TPORT"
    conf 'ADDRESSES=192.0.2.153' "SECRET='sécret'" 'TIMEOUT=1' "PORT=$PORT" "TACACS_KEY='clé'" "TACACS_PORT=$TPORT"
    echo '# with PERL_UNICODE=SDA:'
    PERL_UNICODE=SDA any -c anycast.conf check
    kill "$RADIUS_PID" "$TACACS_PID"
    wait "$RADIUS_PID" "$TACACS_PID" 2>/dev/null
    conf "${base[@]}"

    # The counter file.
    echo 1000 >state/counter
    any -c anycast.conf status
    echo 32767 >state/counter
    any -c anycast.conf check
    echo junk >state/counter
    any -c anycast.conf check

    # withdraw, with the addresses on lo.
    printf '%s\n' 192.0.2.153/32 2001:db8:153::153/128 >lo
    any -c anycast.conf withdraw
    any -c anycast.conf withdraw
    printf '# ip calls:\n'
    cat ip.log
}

# The running check, over RADIUS and TACACS+: the addresses go on lo after
# RISE good checks, off after FALL failed ones (of either login), back if
# removed, off when it stops; it skips ahead past OTPs the database has
# already seen.
scenario_anycast_run() {
    make_fakes
    run -d "$DB" init >/dev/null
    enroll >/dev/null
    enroll_tacacs >/dev/null
    start_radius s3cret
    start_tacacs k3y
    conf 'ADDRESSES="192.0.2.153 2001:db8:153::153"' 'SECRET=s3cret' "PORT=$PORT" \
         'INTERVAL=1' 'TIMEOUT=1' 'FALL=3' 'RISE=2' 'TACACS_KEY=k3y' "TACACS_PORT=$TPORT"
    listening "192.0.2.153:$PORT" "[2001:db8:153::153]:$PORT"
    listening_tcp "192.0.2.153:$TPORT" "[2001:db8:153::153]:$TPORT"
    echo 0 >proc/net/ipv6/ip_nonlocal_bind
    any -c anycast.conf run
    echo 1 >proc/net/ipv6/ip_nonlocal_bind

    start_run
    wait_status advertised
    printf '# on lo: %s\n\n' "$(paste -sd' ' lo)"
    any -c anycast.conf status | sed -E 's/[0-9]+ (s ago|days)/<N> \1/; s/OTPs left: [0-9]+/OTPs left: <N>/'
    any -c anycast.conf check
    any enroll

    echo reject >radius/mode
    wait_status withdrawn
    printf '# on lo: %s\n\n' "$(paste -sd' ' lo)"
    any -c anycast.conf status | sed -E 's/[0-9]+ (s ago|days)/<N> \1/; s/OTPs left: [0-9]+/OTPs left: <N>/'
    echo accept >radius/mode
    wait_status advertised

    # Only the TACACS+ login fails.
    echo fail >tacacs/mode
    wait_status withdrawn
    printf '# on lo: %s\n\n' "$(paste -sd' ' lo)"
    echo accept >tacacs/mode
    wait_status advertised

    # Two OTPs rejected as replays, then one accepted: still advertised.
    echo 'ahead 1' >radius/mode
    for _ in $(seq 100); do
        [[ $(grep -c 'check: ACCEPT.*TACACS+ PASS' run.log) == 4 ]] && break
        sleep 0.1
    done
    printf '# %s\n' "$(grep state= run/status)"

    # An address removed by hand goes back on lo.
    grep -v : lo >lo.new; mv lo.new lo
    for _ in $(seq 30); do
        [[ $(wc -l <lo) == 2 ]] && break
        sleep 0.1
    done
    printf '# on lo: %s\n\n' "$(paste -sd' ' lo)"

    kill -TERM "$RUN_PID"
    wait "$RUN_PID"
    printf '# run exited with %d; its log:\n' "$?"
    cat run.log
    printf '\n# ip calls:\n'
    cat ip.log
    printf '# on lo: %s; status file: %s\n\n' "$(paste -sd' ' lo)" "$(ls run)"
    printf '# the server saw, from the first replay:\n'
    awk '/Replay/ { p = 1 } p { print } p && /accepted/ { exit }' radius/log \
        | sed -E 's/usage counter 1, session [0-9]+/usage counter 1, session <N>/'
    kill "$RADIUS_PID" "$TACACS_PID"
    wait "$RADIUS_PID" "$TACACS_PID" 2>/dev/null
}

# frr_fakes: stand-ins for vtysh and etcdctl, in $WORK. vtysh keeps FRR's
# running configuration in $WORK/frr-running (FRR doesn't answer while it
# is missing), changes it for 'bgp shutdown' and 'no bgp shutdown' (unless
# $WORK/frr-refuse exists), and logs each change to $WORK/vtysh.log.
# etcdctl keeps each key in $WORK/etcd/ (the key's last part as the file's
# name), logs each change to $WORK/etcdctl.log, and its last arguments to
# $WORK/etcdctl.args. It doesn't answer while $WORK/etcd-down exists, and
# makes no change while $WORK/etcd-noquorum does. A read must be
# serializable. Also $WORK/frr.conf, a server's, and FRR running it.
frr_fakes() {
    mkdir -p "$WORK/etcd"
    cat >"$WORK/vtysh" <<'EOF'
#!/bin/bash
run=$FAKE_DIR/frr-running
[[ -f $run ]] || { echo 'Exiting: failed to connect to any daemons.' >&2; exit 1; }
case "$*" in
    "-c show running-config")
        printf 'Building configuration...\n\nCurrent configuration:\n'
        cat "$run" ;;
    "-c configure terminal -c router bgp "*" -c bgp shutdown" | "-c configure terminal -c router bgp "*" -c no bgp shutdown")
        [[ -f $FAKE_DIR/frr-refuse ]] && { echo '% Command incomplete' >&2; exit 1; }
        on=on; [[ $6 == no* ]] && on=off
        awk -v r="$4" -v on="$on" '
            $0 == r { b = 1; print; if (on == "on") print " bgp shutdown"; next }
            b && /^[^ ]/ { b = 0 }
            b && /^ bgp shutdown$/ { next }
            { print }' "$run" >"$run.new" && mv "$run.new" "$run"
        echo "vtysh: $4: $6" >>"$FAKE_DIR/vtysh.log" ;;
    *)  echo "vtysh stand-in: unexpected arguments: $*" >&2; exit 1 ;;
esac
EOF
    cat >"$WORK/etcdctl" <<'EOF'
#!/bin/bash
echo "$*" >"$FAKE_DIR/etcdctl.args"
while [[ $1 == --* && $1 != --consistency=* ]]; do shift 2; done
if [[ -f $FAKE_DIR/etcd-down ]]; then
    echo '{"level":"warn","msg":"retrying of unary invoker failed","error":"rpc error: code = DeadlineExceeded desc = context deadline exceeded"}' >&2
    echo 'Error: context deadline exceeded' >&2
    exit 1
fi
# A warning, as etcdctl logs one for a member that doesn't answer, and goes on.
[[ -f $FAKE_DIR/etcd-warn ]] && echo '{"level":"warn","msg":"retrying of unary invoker failed"}' >&2
db=$FAKE_DIR/etcd
case $1 in
    get)
        [[ $2 == --consistency=s && $3 == --print-value-only ]] || { echo "etcdctl stand-in: not a serializable read: $*" >&2; exit 1; }
        cat "$db/${4##*/}" 2>/dev/null; exit 0 ;;
    put|del)
        [[ -f $FAKE_DIR/etcd-noquorum ]] && { echo 'Error: etcdserver: request timed out' >&2; exit 1; }
        echo "etcdctl $1 $2${3:+ <VALUE>}" >>"$FAKE_DIR/etcdctl.log" ;;&
    put)
        printf '%s\n' "$3" >"$db/${2##*/}"; echo OK ;;
    del)
        if [[ -f $db/${2##*/} ]]; then rm -f -- "${FAKE_DIR:?}/etcd/${2##*/}"; echo 1; else echo 0; fi ;;
    *)  echo "etcdctl stand-in: unexpected arguments: $*" >&2; exit 1 ;;
esac
EOF
    chmod +x "$WORK/vtysh" "$WORK/etcdctl"
    cat >"$WORK/frr.conf" <<'EOF'
! frr.conf - Made by yubikey-turnkey
frr defaults traditional
hostname abc
!
router bgp 65053
 bgp router-id 192.0.2.31
 no bgp default ipv4-unicast
 neighbor 192.0.2.1 remote-as 64500
 !
 address-family ipv4 unicast
  network 192.0.2.153/32
  neighbor 192.0.2.1 activate
 exit-address-family
exit
EOF
    chmod 0640 "$WORK/frr.conf"
    cp "$WORK/frr.conf" "$WORK/frr-running"
    cp "$WORK/frr.conf" "$WORK/frr.conf.turnkey"
}

# bgp_lines: FRR's 'bgp shutdown' lines, in frr.conf and in FRR.
bgp_lines() {
    printf '# frr.conf: %s; FRR: %s\n\n' "$(grep -n 'bgp shutdown' frr.conf | paste -sd' ')" \
        "$(if [[ -f frr-running ]]; then grep -n 'bgp shutdown' frr-running | paste -sd' '; else echo down; fi)"
}

# wait_log TEXT [N]: wait up to 10 s for the running check to log a line
# with TEXT (N of them).
wait_log() {
    for _ in $(seq 100); do
        (($(grep -cF -- "$1" "$WORK/run.log") >= ${2:-1})) && return
        sleep 0.1
    done
    echo "# timed out waiting for '$1' in run.log"
}

# A restart of the check's service: the addresses stay on lo, with a
# lifetime, only when systemd says that it restarts the check, and the new
# check takes them over: its first check decides. After a stop, a crash or a
# start that fails, or when systemctl can't say, they come off.
scenario_anycast_restart() {
    make_fakes
    # The stand-in for systemctl lists the jobs in $WORK/jobs, or fails, or
    # hangs, or gets a TERM (each time, or the first two times), as
    # $WORK/jobs says. It counts its calls in $WORK/calls.
    cat >"$WORK/systemctl" <<'EOF'
#!/bin/bash
[[ $* == "list-jobs --no-legend yubikey-anycast.service radiator.service frr.service" ]] || { echo "systemctl stand-in: unexpected arguments: $*" >&2; exit 1; }
echo call >>"$FAKE_DIR/calls"
case $(<"$FAKE_DIR/jobs") in
    killed) kill -TERM $$ ;;
    killed-twice) [[ $(wc -l <"$FAKE_DIR/calls") -gt 2 ]] || kill -TERM $$
          echo '7 yubikey-anycast.service restart running' ;;
    fail) echo '7 yubikey-anycast.service restart running'; exit 1 ;;
    hang) echo '7 yubikey-anycast.service restart running'; exec perl -e 'sleep 60' ;;
    *)    cat "$FAKE_DIR/jobs" ;;
esac
EOF
    chmod +x "$WORK/systemctl"
    jobs_are() { printf '%s\n' "$@" >"$WORK/jobs"; }
    show_lo() { printf '# on lo: %s; with a lifetime: %s\n\n' "$(paste -sd' ' lo)" "$(paste -sd, lo.lifetime)"; }
    # end_run: TERM to the running check, as systemd stops it, then its log
    # from its second line and what is on lo.
    end_run() {
        kill -TERM "$RUN_PID"
        wait "$RUN_PID"
        printf '# run exited with %d; its log:\n' "$?"
        sed 1d run.log
        show_lo
    }
    # after_stop RESULT: withdraw, as systemd runs it once the check ended.
    after_stop() {
        printf '# after the stop (SERVICE_RESULT=%s):\n' "$1"
        SERVICE_RESULT=$1 any -c anycast.conf withdraw
        show_lo
    }
    run -d "$DB" init >/dev/null
    enroll >/dev/null
    start_radius s3cret
    settings() {
        conf "ADDRESSES=\"$*\"" 'SECRET=s3cret' "PORT=$PORT" 'INTERVAL=1' 'TIMEOUT=1' 'FALL=3' 'RISE=2'
    }
    settings 192.0.2.153 2001:db8:153::153
    listening "192.0.2.153:$PORT" "192.0.2.154:$PORT" "[2001:db8:153::153]:$PORT"
    local restart='7 yubikey-anycast.service restart running'

    echo "## A restart: the addresses stay, and the first check is good"
    jobs_are "$restart"
    start_run
    wait_status advertised
    end_run
    after_stop success
    jobs_are ''
    start_run
    wait_status advertised
    show_lo

    echo "## A restart, and the new check is stopped before its first check ends: the lifetime isn't extended"
    jobs_are "$restart"
    end_run
    echo silent >radius/mode
    : >ip.log
    start_run
    wait_log 'started:'
    end_run
    printf '# ip calls: %s\n\n' "$(cat ip.log)"

    echo "## The new check is stopped while it still starts: ExecStopPost decides"
    # A stand-in for sync, which the check runs to save its counter.
    cat >fakes/sync <<'EOF'
#!/bin/bash
kill -TERM "$PPID"
EOF
    chmod +x fakes/sync
    start_run
    wait "$RUN_PID" 2>/dev/null
    rm -f fakes/sync
    after_stop success

    echo "## The first check fails: off at once, after one login and before FRR is asked"
    # One log for the logins, the changes on lo, and vtysh.
    cat >vtysh <<'EOF'
#!/bin/bash
echo vtysh >>"$FAKE_DIR/ip.log"
exit 1
EOF
    chmod +x vtysh
    : >ip.log
    ln -sf ../ip.log radius/log
    echo reject >radius/mode
    start_run
    wait_status withdrawn
    sed '/ -6 addr del /q' ip.log
    show_lo
    echo accept >radius/mode
    wait_status advertised

    echo "## A restart with another address in ADDRESSES: the old one goes"
    end_run
    settings 192.0.2.153 192.0.2.154
    start_run
    wait_status advertised
    show_lo

    echo "## A restart with bad settings: no check runs, and the addresses come off"
    end_run
    conf 'ADDRESSES=192.0.2.153' 'NONSENSE=1'
    any -c anycast.conf run
    after_stop exit-code
    settings 192.0.2.153 2001:db8:153::153

    echo "## 'withdraw' by hand during a restart"
    start_run
    wait_status advertised
    end_run
    any -c anycast.conf withdraw
    show_lo

    echo "## systemd's TERM reaches systemctl too, twice: asked again, the addresses stay"
    start_run
    wait_status advertised
    jobs_are killed-twice
    : >calls
    end_run
    printf '# systemctl calls: %d\n\n' "$(wc -l <calls)"

    echo "## Each time: the addresses come off"
    jobs_are "$restart"
    start_run
    wait_status advertised
    jobs_are killed
    : >calls
    end_run
    printf '# systemctl calls: %d\n\n' "$(wc -l <calls)"
    jobs_are "$restart"

    echo "## The check crashed, just as a restart was asked for"
    start_run
    wait_status advertised
    { kill -KILL "$RUN_PID"; wait "$RUN_PID"; } 2>/dev/null
    rm -f run/status
    after_stop signal

    local what
    for what in '7 yubikey-anycast.service stop running' '' fail hang "$restart"$'\n8 radiator.service restart waiting' \
                "$restart"$'\n8 frr.service restart waiting'; do
        printf '## Not a restart of the check alone: %s\n' "${what//$'\n'/; }"
        jobs_are "$what"
        start_run
        wait_status advertised
        end_run
    done
    kill "$RADIUS_PID"
    wait "$RADIUS_PID" 2>/dev/null
}

# Maintenance: BGP shut down on this server (a file) and on the cluster
# (etcd), by the command and by the running check, which reads etcd every
# few checks and keeps the last value read while etcd doesn't answer; the
# line in frr.conf added once and removed.
scenario_anycast_maintenance() {
    make_fakes
    frr_fakes
    conf 'ADDRESSES="192.0.2.153 2001:db8:153::153"' 'SECRET=x'
    any maintenance
    any maintenance bogus
    any maintenance on now
    any maintenance status --cluster
    any withdraw now
    any -c anycast.conf maintenance on --cluster
    any -c anycast.conf maintenance status
    any -c anycast.conf maintenance on
    bgp_lines
    printf '# frr.conf, besides that line: '
    diff <(grep -v '^ bgp shutdown$' frr.conf) frr.conf.turnkey && echo as it was
    stat -c '# frr.conf: mode %a' frr.conf
    echo
    any -c anycast.conf maintenance on
    any -c anycast.conf maintenance status
    any -c anycast.conf maintenance off
    bgp_lines
    any -c anycast.conf maintenance off

    # The cluster's, in etcd.
    conf 'ADDRESSES="192.0.2.153 2001:db8:153::153"' 'SECRET=x' \
         'ETCD_ENDPOINTS="https://192.0.2.31:2379  https://198.51.100.32:2379"' \
         'ETCD_CACERT=/etc/etcd/tls/ca.crt' 'ETCD_CERT=/etc/etcd/tls/server.crt' 'ETCD_KEY=/etc/etcd/tls/server.key'
    any -c anycast.conf maintenance on --cluster
    sed -E 's/ [0-9]{10} / <TIME> /' etcdctl.args
    sed -E 's/^[0-9]{10} /<TIME> /' etcd/maintenance
    bgp_lines
    any -c anycast.conf maintenance on --cluster
    any -c anycast.conf maintenance status
    any -c anycast.conf maintenance off
    any -c anycast.conf maintenance on
    any -c anycast.conf maintenance status
    any -c anycast.conf maintenance off --cluster
    bgp_lines
    any -c anycast.conf maintenance off --cluster
    any -c anycast.conf maintenance off
    bgp_lines
    printf 'x\n' >etcd/maintenance
    any -c anycast.conf maintenance status
    any -c anycast.conf maintenance off --cluster
    conf 'ADDRESSES="192.0.2.153"' 'SECRET=x' 'ETCD_ENDPOINTS="192.0.2.31:2379"'
    any -c anycast.conf maintenance status

    # etcd doesn't answer: the cluster's flag as last read; or it has no
    # quorum, which a change needs.
    conf 'ADDRESSES="192.0.2.153"' 'SECRET=x' 'ETCD_ENDPOINTS=https://192.0.2.31:2379'
    any -c anycast.conf maintenance on --cluster
    touch etcd-down
    any -c anycast.conf maintenance status
    any -c anycast.conf maintenance off
    any -c anycast.conf maintenance off --cluster
    rm -f -- "${WORK:?}/etcd-down"
    touch etcd-noquorum
    any -c anycast.conf maintenance off --cluster
    rm -f -- "${WORK:?}/etcd-noquorum"
    any -c anycast.conf maintenance off --cluster
    bgp_lines
    # A read that works, with a warning on standard error: the warning is
    # not the key's value.
    touch etcd-warn
    any -c anycast.conf maintenance status
    rm -f -- "${WORK:?}/etcd-warn"

    # FRR doesn't answer, refuses, or runs no BGP; frr.conf without BGP.
    mv frr-running frr-running.off
    any -c anycast.conf maintenance on
    bgp_lines
    any -c anycast.conf maintenance off
    mv frr-running.off frr-running
    touch frr-refuse
    any -c anycast.conf maintenance on
    any -c anycast.conf maintenance off
    rm -f -- "${WORK:?}/frr-refuse"
    printf 'frr defaults traditional\nhostname abc\n' >frr.conf
    cp frr.conf frr-running
    any -c anycast.conf maintenance on
    mv frr-running frr-running.off
    any -c anycast.conf maintenance off
    any -c anycast.conf maintenance on
    any -c anycast.conf maintenance off
    # A comment ('!') in the first column of 'router bgp' doesn't end it, as
    # in FRR: the 'bgp shutdown' after it counts, and goes.
    printf 'router bgp 65053\n bgp router-id 192.0.2.31\n!\n bgp shutdown\n neighbor 192.0.2.1 remote-as 64500\n' >frr.conf
    printf 'router bgp 65053\n bgp router-id 192.0.2.31\n bgp shutdown\n neighbor 192.0.2.1 remote-as 64500\n' >frr-running
    any -c anycast.conf maintenance on
    bgp_lines
    any -c anycast.conf maintenance off
    bgp_lines
    mv frr.conf.turnkey frr.conf
    cp frr.conf frr-running
    printf '# vtysh:\n'
    cat vtysh.log
    printf '# etcdctl:\n'
    cat etcdctl.log
    echo
    : >vtysh.log
    : >etcdctl.log

    # The running check: this server's flag at each check; the cluster's,
    # and FRR, every 3 checks (ANYCAST_ETCD_EVERY), and as last read while
    # etcd doesn't answer. Radiator and the check go on: the addresses stay
    # on lo.
    run -d "$DB" init >/dev/null
    enroll >/dev/null
    start_radius s3cret
    conf 'ADDRESSES="192.0.2.153 2001:db8:153::153"' 'SECRET=s3cret' "PORT=$PORT" 'INTERVAL=1' 'TIMEOUT=1' \
         'ETCD_ENDPOINTS=https://192.0.2.31:2379'
    listening "192.0.2.153:$PORT" "[2001:db8:153::153]:$PORT"
    export ANYCAST_ETCD_EVERY=3
    start_run
    wait_status advertised
    any -c anycast.conf maintenance on
    wait_log 'maintenance on (this server)'
    any -c anycast.conf status | sed -E 's/[0-9]+ (s ago|days)/<N> \1/; s/OTPs left: [0-9]+/OTPs left: <N>/'
    any -c anycast.conf maintenance off
    wait_log 'maintenance off'
    # Another server turns the cluster's on.
    printf '1700000000 east2\n' >etcd/maintenance
    wait_log 'maintenance on (the cluster)'
    bgp_lines
    touch etcd-down
    wait_log 'cannot read'
    # Opened by hand: shut down again at the next read.
    grep -v '^ bgp shutdown$' frr-running >frr-running.new
    mv frr-running.new frr-running
    wait_log 'maintenance on (the cluster)' 2
    bgp_lines
    # FRR stops; then starts with frr.conf.
    mv frr-running frr-running.off
    wait_log 'FRR does not answer'
    cp frr.conf frr-running
    rm -f -- "${WORK:?}/etcd/maintenance" "${WORK:?}/etcd-down"
    wait_log 'maintenance off' 2
    bgp_lines
    printf '# on lo: %s\n\n' "$(paste -sd' ' lo)"
    kill -TERM "$RUN_PID"
    wait "$RUN_PID"
    printf '# run exited with %d; its log:\n' "$?"
    cat run.log
    printf '# vtysh:\n'
    cat vtysh.log
    kill "$RADIUS_PID"
    wait "$RADIUS_PID" 2>/dev/null
}

# The start of the pg_anycast scenarios: the test's users, Radiator's
# password and clause, and the check's key, enrolled and imported.
pg_anycast_setup() {
    make_fakes
    run -b pg -d "$PGDB" init-pg >/dev/null
    csv example.csv <"$ROOT/users.example.csv"
    run -b pg -d "$PGDB" import example.csv >/dev/null
    pgq postgres "ALTER ROLE ${PGT}_radiator PASSWORD 'test-only';"
    # Radiator's clause, as 'config' writes it, with Radiator's password.
    mkdir conf.d
    PGHOST=127.0.0.1 PGSSLMODE=disable PGCONNECT_TIMEOUT=2 "$SCRIPT" -b pg -d "$PGDB" config \
        | sed 's/^\( *\)DBAuth *$/\1DBAuth       test-only/' >conf.d/yubikey.conf
    conf 'ADDRESSES=192.0.2.153' 'SECRET=s3cret'
    anycast_env enroll >enroll.csv 2>/dev/null
    run_from enroll.csv -b pg -d "$PGDB" import --replace - >/dev/null
}

# The check's key renewed in PostgreSQL, with Radiator's login from
# Radiator's clause (anycast_renew): by hand with 'renew', after a lost
# answer, without the function, and in partition mode.
scenario_pg_anycast() {
    local priv
    pg_anycast_setup
    priv=$(sed -n 's/^private_id=//p' state/key)

    any -c anycast.conf renew | sed -E 's/vv[cbdefghijklnrtuv]{10}/vv<PUBLIC ID>/'
    anycast_row
    printf '# counter file: %s; new private ID: %s\n' "$(<state/counter)" \
        "$([[ $(sed -n 's/^private_id=//p' state/key) != "$priv" ]] && echo yes || echo no)"
    printf '# next renewal 365 days after the key was made: %s\n\n' \
        "$([[ $(anycast_env -c anycast.conf status | sed -n 's/^key: next renewal on //p') == $(date -u -d '+365 days' +%F) ]] \
           && echo yes || echo no)"

    # With the AES keys stored as hex.
    SECRET_ENCODING=hex run_from enroll.csv -b pg -d "$PGDB" import --replace - >/dev/null
    awk -F, 'NR == 2 { printf "user=%s\npin=%s\npublic_id=%s\nprivate_id=%s\naes_key=%s\n", $1, $5, $2, $3, $4 }' \
        enroll.csv >state/key
    any -c anycast.conf renew | sed -E 's/vv[cbdefghijklnrtuv]{10}/vv<PUBLIC ID>/'
    anycast_row

    # The database's answer is lost: the new key waits in key.next, and the
    # next try finishes the renewal with the same key.
    printf '#!/bin/sh\npsql "$@" >/dev/null 2>&1\necho "psql: error: server closed the connection unexpectedly" >&2\nexit 2\n' \
        >psql-lost
    chmod +x psql-lost
    priv=$(sed -n 's/^private_id=//p' state/key)
    PSQL=$WORK/psql-lost any -c anycast.conf renew
    printf '# key.next: %s; the database has its key: %s\n\n' "$(ls state/key.next 2>/dev/null)" \
        "$(pgq "$PGDB" "SELECT userId = '$(sed -n 's/^private_id=//p' state/key.next)' FROM yubikeys WHERE username LIKE 'anycast-%'")"
    printf '# check warns: %s\n\n' "$(anycast_env -c anycast.conf check 2>&1 >/dev/null)"
    any -c anycast.conf renew | sed -E 's/vv[cbdefghijklnrtuv]{10}/vv<PUBLIC ID>/'
    printf '# key.next: %s; new private ID: %s\n\n' "$(ls state/key.next 2>/dev/null)" \
        "$([[ $(sed -n 's/^private_id=//p' state/key) != "$priv" ]] && echo yes || echo no)"
    anycast_row

    # A database made before the function: init adds it.
    pgq "$PGDB" "DROP FUNCTION anycast_renew(text, text, text, text);"
    any -c anycast.conf renew
    run -b pg -d "$PGDB" init
    any -c anycast.conf renew | sed -E 's/vv[cbdefghijklnrtuv]{10}/vv<PUBLIC ID>/'

    # The key in the database was replaced by hand.
    pgq "$PGDB" "UPDATE yubikeys SET userId = 'abcdefabcdef' WHERE username LIKE 'anycast-%';"
    any -c anycast.conf renew | sed -E 's/vv[cbdefghijklnrtuv]{10}/vv<PUBLIC ID>/'
    pgq "$PGDB" "UPDATE yubikeys SET userId = '$(sed -n 's/^private_id=//p' state/key)' WHERE username LIKE 'anycast-%';"

    # Partition mode: yubikey.conf is a link to the copy's clause, and the
    # cluster's clause is yubikey-cluster.conf.
    mv conf.d/yubikey.conf conf.d/yubikey-cluster.conf
    ln -s yubikey-partition.conf conf.d/yubikey.conf
    any -c anycast.conf renew
    ln -sfn yubikey-cluster.conf conf.d/yubikey.conf
    any -c anycast.conf renew | sed -E 's/vv[cbdefghijklnrtuv]{10}/vv<PUBLIC ID>/'

    # Another password, a database that isn't PostgreSQL, no clause.
    sed -i 's/test-only/wrong/' conf.d/yubikey-cluster.conf
    any -c anycast.conf renew
    sed -i 's/wrong/test-only/' conf.d/yubikey-cluster.conf
    rm conf.d/yubikey.conf conf.d/yubikey-cluster.conf
    printf '<AuthBy SQLYUBIKEY>\n    DBSource  dbi:SQLite:dbname=/var/lib/yubikey/yubicred.db\n</AuthBy>\n' >conf.d/yubikey.conf
    any -c anycast.conf renew
    rm conf.d/yubikey.conf
    any -c anycast.conf renew

    # Radiator's role may renew only the keys of anycast-* users, and only
    # to a key of the right form.
    as_radiator "select anycast_renew('cbdefghijklr', '$(pgq "$PGDB" "SELECT userId FROM yubikeys WHERE tokenId = 'cbdefghijklr'")', 'abcdefabcdef', '00112233445566778899aabbccddeeff')"
    as_radiator "select anycast_renew('$(sed -n 's/^public_id=//p' state/key)', '$(sed -n 's/^private_id=//p' state/key)', 'xyz', '00')" \
        | sed -E 's/vv[cbdefghijklnrtuv]{10}/vv<PUBLIC ID>/; s/[0-9a-f]{12}/<PRIVATE ID>/'
    pgtable "SELECT username, counter FROM yubikeys WHERE tokenId = 'cbdefghijklr';"
    echo
}

# The running check renews the key in PostgreSQL when it is due, and
# finishes a renewal whose answer was lost.
scenario_pg_anycast_run() {
    local priv renewal_on
    pg_anycast_setup
    # The AES keys stored as hex: a renewal keeps that form.
    SECRET_ENCODING=hex run_from enroll.csv -b pg -d "$PGDB" import --replace - >/dev/null

    # The running check renews a key made more than RENEW_DAYS ago (here a
    # key file from before 1.10.0, without made=, written 400 days ago),
    # after a good check. The database's answer is lost; while the old key
    # works, the check waits an hour to try again, but once its logins fail
    # it tries again 6 s (6 * INTERVAL) after the last try, and finishes the
    # renewal.
    sed -i '/^made=/d' state/key
    touch -d '400 days ago' state/key
    any -c anycast.conf status
    start_radius s3cret
    listening "192.0.2.153:$PORT"
    conf 'ADDRESSES=192.0.2.153' 'SECRET=s3cret' "PORT=$PORT" 'INTERVAL=1' 'TIMEOUT=1'
    priv=$(sed -n 's/^private_id=//p' state/key)
    printf '#!/bin/sh
[ -e "%s/lose" ] || exec psql "$@"
psql "$@" >/dev/null 2>&1
echo "psql: error: server closed the connection unexpectedly" >&2
exit 2
' \
        "$WORK" >psql-maybe
    chmod +x psql-maybe
    touch lose
    PSQL=$WORK/psql-maybe start_run
    for _ in $(seq 100); do grep -q 'cannot renew' run.log && break; sleep 0.1; done
    rm lose
    sleep 3
    printf '# still the old key, while it works: %s\n' \
        "$([[ $(sed -n 's/^private_id=//p' state/key) == "$priv" && -f state/key.next ]] && echo yes || echo no)"
    echo reject >radius/mode
    for _ in $(seq 150); do grep -q 'renewed the key' run.log && break; sleep 0.1; done
    # At one check a second, the new key has OTPs for 97 days: it is renewed
    # when 30 days of them are left.
    renewal_on=$(date -u -d "@$(($(date +%s) + 8388351 - 30 * 86400))" +%F)
    for _ in $(seq 10); do
        [[ $(anycast_env -c anycast.conf status | sed -n 's/^key: next renewal on //p') == "$renewal_on" ]] && break
        sleep 0.1
    done
    printf '# status: the next renewal when 30 days of OTPs are left: %s\n' \
        "$([[ $(anycast_env -c anycast.conf status | sed -n 's/^key: next renewal on //p') == "$renewal_on" ]] \
           && echo yes || echo no)"
    echo accept >radius/mode
    : >radius/log
    for _ in $(seq 100); do
        awk '/renewed the key/ { r = 1 } r && /check: ACCEPT/ { f = 1 } END { exit !f }' run.log && break
        sleep 0.1
    done
    kill -TERM "$RUN_PID"
    wait "$RUN_PID"
    printf '# run exited with %d; its log:\n' "$?"
    # (Without the lines about advertising, whose timing varies here.)
    sed -E 's/vv[cbdefghijklnrtuv]{10}/vv<PUBLIC ID>/; s/[0-9]+ OTPs left \([0-9]+ days\)/<N> OTPs left (<N> days)/' run.log \
        | grep -v -e '^advertising ' -e '^withdrawing '

    printf '\n# new private ID: %s\n' "$([[ $(sed -n 's/^private_id=//p' state/key) != "$priv" ]] && echo yes || echo no)"
    printf '# the server accepts the new key: %s\n' "$(grep -q accepted radius/log && echo yes || echo no)"
    anycast_row
    kill "$RADIUS_PID"
    wait "$RADIUS_PID" 2>/dev/null
}

# The check's row in PostgreSQL, compared with its key file.
anycast_row() {
    pgtable "SELECT username LIKE 'anycast-%' AS anycast_user, tokenId = '$(sed -n 's/^public_id=//p' state/key)' AS same_public_id,
                    userId = '$(sed -n 's/^private_id=//p' state/key)' AS key_file_private_id,
                    secret IN ('$(sed -n 's/^aes_key=//p' state/key)',
                               encode(decode('$(sed -n 's/^aes_key=//p' state/key)', 'hex'), 'base64')) AS key_file_aes_key,
                    CASE WHEN secret ~ '^[0-9a-f]{32}$' THEN 'hex' ELSE 'base64' END AS stored_as,
                    password LIKE '{crypt}%' AS pin_kept, counter, low, high
               FROM yubikeys WHERE username LIKE 'anycast-%';"
    echo
}

# --------------------------------------------------------------------------
# yubikey-partition.sh, with the test's PostgreSQL as both this server's own
# database and the primary, a stand-in for systemctl, and a peer that is a
# port on this machine, listening or not.
# --------------------------------------------------------------------------

# Run yubikey-partition.sh with the test's directories and stand-ins.
partition_env() {
    env TZ=UTC PARTITION_STATE_DIR="$WORK/state" PARTITION_RUN_DIR="$WORK/run" PARTITION_CONF_D="$WORK/conf.d" \
        PARTITION_LOCAL_DB="$PGDB" PARTITION_OWNER='' PARTITION_ANYCAST_KEY="$WORK/anycast.key" SYSTEMCTL="$WORK/systemctl" YUBIKEY_DB_SH="$SCRIPT" \
        "$PARTITION" -c partition.conf "$@"
}

# Run it, with no standard input, and record it: part ARGS...
part() {
    local out rc=0
    out=$(partition_env "$@" </dev/null 2>&1) || rc=$?
    printf '$ yubikey-partition.sh %s\n%s%s[exit %d]\n\n' "$*" "$out" "${out:+$'\n'}" "$rc"
}

# The copy's rows, without the secrets.
copy_rows() {
    printf '# the copy:\n'
    sqlite3 -batch -header -separator ' | ' "$WORK/state/keys.db" \
        "SELECT username, tokenId, active, counter, low FROM yubikeys ORDER BY username, tokenId"
}

# The copy's service accounts and what Radiator's group check finds there.
copy_groups() {
    printf '# the copy'"'"'s service accounts and access:\n'
    sqlite3 -batch -header -separator ' | ' "$WORK/state/keys.db" \
        "SELECT username, active FROM service_accounts ORDER BY username;
         SELECT username, user_group, device_group, priv_lvl, tacacs_reply FROM access_replies ORDER BY 1, 2, 3"
}

# The primary's counters.
primary_rows() {
    printf '# the primary:\n'
    pgq "$PGDB" "SELECT username || ' | ' || tokenId || ' | ' || coalesce(counter::text, '') || ' | ' || coalesce(low::text, '')
                 || ' | ' || CASE WHEN accessed IS NULL THEN '' ELSE 'accessed' END
                   FROM yubikeys ORDER BY username COLLATE \"C\", tokenId COLLATE \"C\""
}

# peer_up / peer_down: the peer (a port on this machine) listens, or not.
# peer_up returns once the port answers, as the service tries it.
PEER_PID=''
peer_up() {
    perl -MIO::Socket::INET -e '$s = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => $ARGV[0],
        Listen => 5, ReuseAddr => 1) or die; while (my $c = $s->accept) { close $c }' "$PEER_PORT" &
    PEER_PID=$!
    for _ in $(seq 500); do
        (exec 3<>"/dev/tcp/127.0.0.1/$PEER_PORT") 2>/dev/null && return
        sleep 0.02
    done
    echo "# timed out waiting for the peer to listen"
}
peer_down() {
    if [[ -n $PEER_PID ]]; then kill "$PEER_PID"; wait "$PEER_PID" 2>/dev/null; PEER_PID=''; fi
}

# wait_mode MODE: wait up to 15 s for the running service to be in MODE.
wait_mode() {
    for _ in $(seq 150); do
        [[ $(readlink "$WORK/conf.d/yubikey.conf") == "yubikey-$1.conf" ]] && return
        sleep 0.1
    done
    echo "# timed out waiting for $1 mode"
}

# wait_copy USER COUNTER: wait up to 15 s for the copy to hold COUNTER for
# USER, once the running service has read this server's PostgreSQL.
wait_copy() {
    for _ in $(seq 150); do
        [[ $(sqlite3 -cmd '.timeout 10000' "$WORK/state/keys.db" "SELECT counter FROM yubikeys WHERE username = '$1'") == "$2" ]] && return
        sleep 0.1
    done
    echo "# timed out waiting for counter $2 of $1 in the copy"
}

scenario_pg_partition() {
    run -b pg -d "$PGDB" init-pg >/dev/null
    csv example.csv <"$ROOT/users.example.csv"
    run -b pg -d "$PGDB" import example.csv >/dev/null
    pgq postgres "ALTER ROLE ${PGT}_radiator PASSWORD 'test-only';"
    printf '#!/bin/sh\necho "systemctl $*" >>"%s/systemctl.log"\n' "$WORK" >systemctl
    chmod +x systemctl
    PEER_PORT=$(perl -MIO::Socket::INET -e 'print IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1")->sockport')
    printf 'PEERS=127.0.0.1\nPORTS=%s\nINTERVAL=1\nENTER=2\nLEAVE=1\nSYNC=3600\n' "$PEER_PORT" >partition.conf
    # psql, except that this server's own PostgreSQL (no host=) doesn't
    # answer while local-down exists, as when Patroni stops it.
    cat >psql-local <<EOF
#!/bin/sh
if [ -e "$WORK/local-down" ]; then
    case "\$*" in *host=*) ;; *) echo "psql: error: FATAL:  the database system is shutting down" >&2; exit 2 ;; esac
fi
exec psql "\$@"
EOF
    chmod +x psql-local

    # Radiator's clause for the cluster, as 'config' writes it, with
    # Radiator's password.
    mkdir conf.d
    PGHOST=127.0.0.1 PGSSLMODE=disable PGCONNECT_TIMEOUT=2 "$SCRIPT" -b pg -d "$PGDB" config \
        | sed 's/^\( *\)DBAuth *$/\1DBAuth       test-only/' >conf.d/yubikey.conf
    part status
    part setup
    printf '# yubikey.conf -> %s\n' "$(readlink conf.d/yubikey.conf)"
    grep -E 'DBSource|Identifier' conf.d/yubikey-partition.conf | sed "s|$WORK|<WORK>|"
    copy_rows
    echo

    # Changes in the database reach the copy: a login elsewhere (counters
    # forward), a disabled user, new users, a deleted one, and a YubiKey
    # programmed with a new key (its counters start again).
    pgq "$PGDB" "UPDATE yubikeys SET counter = 9, low = 1 WHERE username = 'test.user'"
    run -b pg -d "$PGDB" disable test.user2 >/dev/null
    run_lines 'carol,vvccccdddddd,0a0b0c0d0e0f,00112233445566778899aabbccddeeff,pin1' \
              'dave,vvcccceeeeee,0a0b0c0d0e10,00112233445566778899aabbccddeef0,pin2' -- -b pg -d "$PGDB" import - >/dev/null
    pgq "$PGDB" "UPDATE yubikeys SET counter = 30, low = 0 WHERE username = 'carol'"
    part sync
    copy_rows
    run -b pg -d "$PGDB" delete dave >/dev/null
    run_lines 'carol,vvccccdddddd,aabbccddeeff,0f1e2d3c4b5a69788796a5b4c3d2e1f0,newpin' -- -b pg -d "$PGDB" import --replace - >/dev/null
    part sync
    copy_rows
    echo

    # Service accounts and groups reach the copy too, replaced whole each
    # time; a copy made before they existed gets their tables.
    run_lines 'backup-password-1' -- -b pg -d "$PGDB" service add svc.backup >/dev/null
    run -b pg -d "$PGDB" group add netadmins >/dev/null
    run -b pg -d "$PGDB" member add netadmins carol svc.backup >/dev/null
    run -b pg -d "$PGDB" access set netadmins core 15 >/dev/null
    run -b pg -d "$PGDB" rule add netadmins core 'deny service=shell cmd=reload' >/dev/null
    part sync
    copy_groups
    run -b pg -d "$PGDB" member delete netadmins carol >/dev/null
    run -b pg -d "$PGDB" service disable svc.backup >/dev/null
    sqlite3 state/keys.db "DROP VIEW access_replies; DROP VIEW role_replies; DROP TABLE group_rules; DROP TABLE group_access;
                           DROP TABLE group_members; DROP TABLE user_groups; DROP TABLE service_accounts;"
    part sync
    copy_groups
    # A copy made by 2.2.0 gets the roles; each role's own rule goes with it,
    # and a platform turned off.
    old_log_db state/keys.db
    run -b pg -d "$PGDB" service enable svc.backup >/dev/null
    run -b pg -d "$PGDB" rule delete netadmins core 10 >/dev/null
    run -b pg -d "$PGDB" access set netadmins core read-only >/dev/null
    run -b pg -d "$PGDB" role name read-only junos NOC >/dev/null
    run -b pg -d "$PGDB" platform off panos >/dev/null
    part sync
    copy_groups
    sqlite3 -batch -separator ' | ' state/keys.db "SELECT role, radius_reply FROM access_replies;
        SELECT count(*) || ' lines in the copy''s change log' FROM change_log"
    # Text with a backslash, a quote or both reaches the copy as it is.
    run -b pg -d "$PGDB" role set ops 5 -c 'permit service=shell cmd=show cmd-arg=ip\s*' >/dev/null
    run -b pg -d "$PGDB" access set netadmins edge 15 -r 'cisco-avpair="shell:roles=\"network-admin\"",Reply-Message="it'"'"'s"' >/dev/null
    run -b pg -d "$PGDB" rule add netadmins edge 'deny service=shell cmd=re\w+' >/dev/null
    part sync
    sqlite3 -batch -separator ' | ' state/keys.db "SELECT rule FROM roles WHERE name = 'ops'; SELECT radius_reply FROM group_access WHERE device_group = 'edge';
        SELECT rule FROM group_rules WHERE device_group = 'edge'"
    run -b pg -d "$PGDB" access delete netadmins edge >/dev/null
    # So does a platform of the site's own. A copy made by 2.3.0 gets its
    # columns, and a database of 2.3.0, on a server that is ahead of it, is
    # copied as it is.
    old_own_db state/keys.db
    run -b pg -d "$PGDB" platform add acme -r 'Acme-Note="it'"'"'s 50%% \"<role>\" c:\dir"' -t 'permit service=acme {role=<role>}' >/dev/null
    run -b pg -d "$PGDB" role name read-only acme viewer >/dev/null
    part sync
    sqlite3 -batch -separator ' | ' state/keys.db "SELECT * FROM platforms WHERE name IN ('acme', 'panos') ORDER BY name;
        SELECT radius_reply FROM role_replies WHERE role = 'read-only' AND platform = 'acme'; SELECT tacacs_reply FROM access_replies"
    run -b pg -d "$PGDB" platform delete acme >/dev/null
    old_own_pg
    part sync
    sqlite3 -batch -separator ' | ' state/keys.db "SELECT name, send FROM platforms WHERE name IN ('acme', 'panos')"
    run -b pg -d "$PGDB" init
    # Radiator's clause for the copy, as 2.2.0 wrote it and an admin changed
    # it (an OTP alone logs in): the sync replaces its group check only.
    cp conf.d/yubikey-partition.conf clause
    perl -0777 -pi -e 's/ SELECT CASE WHEN .*? LIMIT 1\n/ the query of 2.2.0\n/; s/^ *AuthSelectParam *%\{Client:NasType\}\n//m; s/^ *Require2Factor\n//m' conf.d/yubikey-partition.conf
    part sync
    diff clause conf.d/yubikey-partition.conf
    # A database of 2.2.0, on a server that is ahead of it.
    old_log_pg
    part sync
    run -b pg -d "$PGDB" init >/dev/null
    part sync
    echo

    # The copy is ahead (logins here while cut off): its counters stay.
    sqlite3 -cmd '.timeout 10000' state/keys.db "UPDATE yubikeys SET counter = 12, low = 4, accessed = '2026-10-13 12:00:00' WHERE username = 'test.user'"
    part sync
    copy_rows
    echo
    part leave

    # The service: partition mode after 2 checks without the peer, back
    # after 1 check with the peer and the primary; the counters saved in the
    # copy go to the primary, only forward. The copy is updated when the
    # service starts and when partition mode begins (SYNC is an hour). The
    # service checks about every 0.1 s (fake_sleep).
    peer_up
    fake_sleep
    env TZ=UTC PATH="$WORK/fakes:$PATH" PARTITION_STATE_DIR="$WORK/state" PARTITION_RUN_DIR="$WORK/run" \
        PARTITION_CONF_D="$WORK/conf.d" PARTITION_LOCAL_DB="$PGDB" PARTITION_ANYCAST_KEY="$WORK/anycast.key" \
        SYSTEMCTL="$WORK/systemctl" PSQL="$WORK/psql-local" \
        "$PARTITION" -c partition.conf run >run.log 2>&1 &
    pid=$!
    # The status file is written after the first check, once the copy is
    # updated.
    for _ in $(seq 150); do [[ -e run/status ]] && break; sleep 0.1; done
    # A login at another site just before the cut.
    pgq "$PGDB" "UPDATE yubikeys SET counter = 4, low = 0 WHERE username = 'carol'"
    peer_down
    wait_mode partition
    part status | sed -E 's/since .* UTC/since <TIME>/; s/updated [0-9:]+/updated <TIME>/'
    copy_rows
    # Logins here (in the copy), and at another site (in the primary).
    sqlite3 -cmd '.timeout 10000' state/keys.db "UPDATE yubikeys SET counter = 13, low = 0, accessed = '2026-10-13 12:05:00' WHERE username = 'test.user'"
    sqlite3 -cmd '.timeout 10000' state/keys.db "UPDATE yubikeys SET counter = 6, low = 2, accessed = '2026-10-13 12:06:00' WHERE username = 'carol'"
    pgq "$PGDB" "UPDATE yubikeys SET counter = 5, low = 0 WHERE username = 'carol'"
    pgq "$PGDB" "UPDATE yubikeys SET counter = 14, low = 0 WHERE username = 'test.user'"
    sqlite3 -cmd '.timeout 10000' state/keys.db "UPDATE yubikeys SET counter = 7, low = 7, accessed = '2026-10-13 12:07:00' WHERE username = 'test.user2'"
    peer_up
    wait_mode cluster
    # Back in normal mode, the service updates the copy.
    wait_copy test.user 14
    primary_rows
    echo

    # Again, with this server's PostgreSQL not answering when partition mode
    # begins (a former primary, which Patroni is stopping): the copy is the
    # last one until PostgreSQL answers again.
    touch local-down
    pgq "$PGDB" "UPDATE yubikeys SET counter = 8, low = 0 WHERE username = 'test.user2'"
    peer_down
    wait_mode partition
    copy_rows
    # status says why the copy isn't updated.
    for _ in $(seq 30); do grep -q '^failed=.' run/status 2>/dev/null && break; sleep 0.1; done
    part status | sed -E 's/since .* UTC/since <TIME>/; s/updated [0-9:]+/updated <TIME>/'
    rm local-down
    wait_copy test.user2 8
    copy_rows
    peer_up
    wait_mode cluster
    # Stop the service once it has logged its return to normal mode, and
    # before the peer goes.
    for _ in $(seq 150); do [[ $(grep -c '^normal mode:' run.log) == 2 ]] && break; sleep 0.1; done
    kill "$pid"
    wait "$pid"
    printf '# the service exited with %d; its log:\n' "$?"
    peer_down
    sed -E 's/updated [0-9:]+/updated <TIME>/' run.log
    printf '# systemctl:\n'
    cat systemctl.log
    primary_rows
    printf '# merge-pending: %s\n\n' "$([[ -e state/merge-pending ]] && echo yes || echo no)"

    # leave, with the primary out of reach: nothing changes.
    sed -i 's/port=5432/port=1/' conf.d/yubikey-cluster.conf
    ln -sfn yubikey-partition.conf conf.d/yubikey.conf
    part leave | sed -E 's/(error: cannot copy the counters to the primary:).*/\1 <ERROR>/'
    printf '# yubikey.conf -> %s\n' "$(readlink conf.d/yubikey.conf)"

    # leave while a writer (Radiator saving a counter, or the sync) holds
    # the copy's lock, here for 1 s from when leave starts: the reads of the
    # copy wait for it.
    sed -i 's/port=1/port=5432/' conf.d/yubikey-cluster.conf
    sqlite3 -cmd '.timeout 10000' state/keys.db "UPDATE yubikeys SET counter = 20, low = 0 WHERE username = 'test.user'"
    printf 'BEGIN EXCLUSIVE;\n.shell touch locked\n.shell sleep 1\nCOMMIT;\n' | sqlite3 state/keys.db &
    lock=$!
    for _ in $(seq 500); do [[ -e locked ]] && break; sleep 0.02; done
    [[ -e locked ]] || echo "# timed out waiting for the copy's lock"
    part leave
    wait "$lock"
    printf '# yubikey.conf -> %s\n' "$(readlink conf.d/yubikey.conf)"
    primary_rows
}

# The keys of scenario_pg_partition_key: N's private ID and AES key.
key_priv() { printf '0c0d0e0f10%02d' "$1"; }
key_aes() { printf '00112233445566778899aabbccddee%02d' "$1"; }

# key_file N / key_row N: give the anycast check's key file, or its row in the
# database, key N, as a renewal does (yubikey-anycast.sh renames the file into
# place too).
key_file() {
    printf '%s\n' user=anycast-west pin=TestOnlyPin1 public_id=vvccccffffff "private_id=$(key_priv "$1")" \
        "aes_key=$(key_aes "$1")" made=1790000000 >anycast.key.new
    mv -f anycast.key.new anycast.key
}
key_row() {
    pgq "$PGDB" "SELECT anycast_renew(tokenId, userId, '$(key_priv "$1")', '$(key_aes "$1")')
                 FROM yubikeys WHERE username = 'anycast-west'" >/dev/null
}

# key_copied: the number of the key that the copy has.
key_copied() {
    local id
    id=$(sqlite3 -cmd '.timeout 10000' state/keys.db "SELECT userId FROM yubikeys WHERE username = 'anycast-west'")
    echo $((10#${id: -2}))
}

# pulls: how many times the service has read the keys from PostgreSQL.
pulls() { grep -c 'INSERT INTO src' psql.log; }

# wait_until WHAT COMMAND...: wait up to 15 s for COMMAND to succeed.
wait_until() {
    local what=$1
    shift
    for _ in $(seq 300); do "$@" && return; sleep 0.05; done
    echo "# timed out waiting for $what"
}
copy_has() { [[ $(key_copied) == "$1" ]]; }
pulled() { (($(pulls) >= $1)); }
checked() { (($(wc -l <checks) >= $1)); }
# more_checks N: wait for N more checks of the service.
more_checks() { wait_until "$1 checks" checked $(($(wc -l <checks) + $1)); }

# A new key of the anycast check reaches the copy long before SYNC (an hour).
scenario_pg_partition_key() {
    local before pid n
    run -b pg -d "$PGDB" init-pg >/dev/null
    run_lines "anycast-west,vvccccffffff,$(key_priv 1),$(key_aes 1),TestOnlyPin1" -- -b pg -d "$PGDB" import - >/dev/null
    pgq postgres "ALTER ROLE ${PGT}_radiator PASSWORD 'test-only';"
    printf '#!/bin/sh\n' >systemctl
    # psql and sqlite3, which log their arguments; psql doesn't answer while
    # local-down exists. sleep logs each check of the service.
    printf '#!/bin/sh\necho "$*" >>"%s/psql.log"\n[ ! -e "%s/local-down" ] || { echo "psql: error: no answer" >&2; exit 2; }\nexec psql "$@"\n' \
        "$WORK" "$WORK" >psql-log
    printf '#!/bin/sh\necho "$*" >>"%s/sqlite3.log"\nexec sqlite3 "$@"\n' "$WORK" >sqlite3-log
    fake_sleep
    sed -i "1a echo >>'$WORK/checks'" fakes/sleep
    chmod +x systemctl psql-log sqlite3-log
    : >checks
    PEER_PORT=$(perl -MIO::Socket::INET -e 'print IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1")->sockport')
    printf 'PEERS=127.0.0.1\nPORTS=%s\nINTERVAL=1\nENTER=2\nLEAVE=1\nSYNC=3600\n' "$PEER_PORT" >partition.conf
    mkdir conf.d
    PGHOST=127.0.0.1 PGSSLMODE=disable PGCONNECT_TIMEOUT=2 "$SCRIPT" -b pg -d "$PGDB" config \
        | sed 's/^\( *\)DBAuth *$/\1DBAuth       test-only/' >conf.d/yubikey.conf
    partition_env setup >/dev/null

    peer_up
    env TZ=UTC PATH="$WORK/fakes:$PATH" PARTITION_STATE_DIR="$WORK/state" PARTITION_RUN_DIR="$WORK/run" \
        PARTITION_CONF_D="$WORK/conf.d" PARTITION_LOCAL_DB="$PGDB" PARTITION_ANYCAST_KEY="$WORK/anycast.key" \
        SYSTEMCTL="$WORK/systemctl" PSQL="$WORK/psql-log" SQLITE3="$WORK/sqlite3-log" \
        "$PARTITION" -c partition.conf run >run.log 2>&1 &
    pid=$!
    more_checks 5
    printf '# no key file: %d update of the copy\n' "$(pulls)"
    key_file 1
    more_checks 5
    printf '# a key that the copy has: %d update\n' "$(pulls)"
    before=$(cat psql.log sqlite3.log | wc -l)
    more_checks 5
    printf '# nothing new: %d reads of the databases in 5 checks\n' $(($(cat psql.log sqlite3.log | wc -l) - before))

    # A renewal: the database first, then the key file.
    key_row 2
    more_checks 5
    printf '# the database has key 2: %d update, the copy has key %d\n' "$(pulls)" "$(key_copied)"
    key_file 2
    wait_until "key 2 in the copy" copy_has 2
    more_checks 5
    printf '# the key file too: %d updates, the copy has key %d\n' "$(pulls)" "$(key_copied)"

    # A standby that lags: the row comes after the key file.
    before=$(pulls)
    key_file 3
    wait_until "3 updates" pulled $((before + 3))
    printf '# key 3, not on the standby yet: the copy has key %d\n' "$(key_copied)"
    key_row 3
    wait_until "key 3 in the copy" copy_has 3
    more_checks 2
    before=$(pulls)
    more_checks 5
    printf '# key 3 on the standby: the copy has key %d; %d updates after that\n' "$(key_copied)" $(($(pulls) - before))

    # PostgreSQL doesn't answer for longer than the 12 updates take: those
    # that fail don't count.
    touch local-down
    key_row 4
    key_file 4
    more_checks 15
    rm local-down
    wait_until "key 4 in the copy" copy_has 4
    printf '# key 4, once PostgreSQL answers again: the copy has key %d\n' "$(key_copied)"
    more_checks 2

    # A key that nobody loads into the database.
    before=$(pulls)
    key_file 5
    wait_until "the end of the updates" grep -q "isn't in this server's PostgreSQL" run.log
    more_checks 5
    printf '# key 5, never in the database: %d updates, the copy has key %d\n' $(($(pulls) - before)) "$(key_copied)"
    # The next key is tried again.
    key_row 6
    key_file 6
    wait_until "key 6 in the copy" copy_has 6
    printf '# key 6: the copy has key %d\n' "$(key_copied)"

    # In partition mode a new key file changes nothing.
    peer_down
    wait_mode partition
    more_checks 2
    before=$(pulls)
    key_file 7
    more_checks 5
    printf '# key 7, in partition mode: %d updates\n' $(($(pulls) - before))
    # The status file goes when the service stops: keep it for the search below.
    cp run/status status.last
    kill "$pid"
    wait "$pid"
    printf '# the service exited with %d; its log:\n' "$?"
    sed -E 's/updated [0-9:]+/updated <TIME>/' run.log
    for n in 1 2 3 4 5 6 7; do key_priv "$n"; echo; key_aes "$n"; echo; done >secrets
    echo TestOnlyPin1 >>secrets
    printf '# keys and PINs in the log, the status file and the command lines: %d\n' \
        "$(cat run.log status.last psql.log sqlite3.log | grep -c -F -f secrets)"
}

# --------------------------------------------------------------------------
# Service accounts and groups
# --------------------------------------------------------------------------

# The service-account and group tables of a SQLite database.
dump_groups() {
    printf '# service accounts and groups in %s\n' "${1##*/}"
    sqlite3 -batch -header -separator ' | ' "$1" "
        SELECT username, password, active, label FROM service_accounts ORDER BY username;
        SELECT name, label FROM user_groups ORDER BY name;
        SELECT user_group, username FROM group_members ORDER BY user_group, username;
        SELECT user_group, device_group, priv_lvl, radius_reply FROM group_access ORDER BY user_group, device_group;
        SELECT user_group, device_group, seq, rule FROM group_rules ORDER BY user_group, device_group, seq;"
    echo
}

# Radiator's GroupAccess query from 'config' (run with the options in
# CONFIG_OPTS), with its parameters filled in: access_query VIA USER
# DEVICE_GROUP [NASTYPE]. VIA is tacacs for a TACACS+ request, empty for
# RADIUS. NASTYPE is the device's platform: "unknown", Radiator's default, for
# none.
CONFIG_OPTS=()
access_query() {
    local q v
    q=$("$SCRIPT" "${CONFIG_OPTS[@]}" config | sed -n '/Identifier *GroupAccess/,/<\/AuthBy>/s/^ *AuthSelect[[:space:]]\{1,\}//p')
    for v in "$1" "$1" "${4:-unknown}" "$2" "$3"; do q=${q/\?/"'$v'"}; done
    printf '%s' "$q"
}

# The query, on a SQLite database ($1): radiator_access_sqlite DB VIA USER
# DEVICE_GROUP [NASTYPE]
radiator_access_sqlite() {
    local q out rc=0
    q=$(CONFIG_OPTS=(-d "$1"); access_query "$2" "$3" "$4" "${5-}")
    out=$(sqlite3 -batch -separator ' | ' "$1" "$q" 2>&1) || rc=$?
    printf '$ radiator> GroupAccess via=%s user=%s device_group=%s%s\n%s%s[exit %d]\n\n' \
        "${2:-radius}" "$3" "$4" "${5:+ NasType=$5}" "$out" "${out:+$'\n'}" "$rc"
}

# A service account's stored password checked against PASSWORD:
# check_crypt_svc DB USER PASSWORD (SQLite), check_crypt_svc_pg USER PASSWORD
check_crypt_svc() {
    verify_crypt "$2" "$3" "$(sqlite3 -batch "$1" "SELECT password FROM service_accounts WHERE username = '$2';")"
}
check_crypt_svc_pg() {
    verify_crypt "$1" "$2" "$(pgq "$PGDB" "SELECT password FROM service_accounts WHERE username = '$1';")"
}

# service add NAME --generate: the transcript hides the password, which is
# then checked against the stored hash. A warning would show in the
# transcript. $1 = an environment assignment or '', $2 = NAME, the rest =
# the global options.
generate_one() {
    local env=$1 name=$2 out rc=0 pw
    shift 2
    out=$(env ${env:+"$env"} "$SCRIPT" "$@" service add "$name" --generate </dev/null 2>&1) || rc=$?
    printf '$ %syubikey-db.sh %s service add %s --generate\n%s\n[exit %d]\n\n' "${env:+$env }" "$*" "$name" \
        "$(sed -E 's/(shown only now:) .*/\1 <PASSWORD>/' <<<"$out")" "$rc"
    pw=${out##*shown only now: }
    printf '# generated password: %s\n' "$([[ $pw =~ ^[A-Za-z0-9]{32}$ ]] && echo '32 letters and digits' || echo "UNEXPECTED: $pw")"
    if [[ $1 == -b ]]; then check_crypt_svc_pg "$name" "$pw"; else check_crypt_svc "$2" "$name" "$pw"; fi
}

# service add --generate, then the same with PERL_UNICODE=SDA, which changes
# nothing: no warning, and 32 letters and digits. The second account is
# deleted again. $@ = the global options.
service_generate() {
    generate_one '' svc.gen "$@"
    generate_one PERL_UNICODE=SDA svc.sda "$@"
    "$SCRIPT" "$@" service delete svc.sda >/dev/null
}

# Service accounts, groups, members, access and rules on SQLite, with what
# Radiator's GroupAccess query finds. A database made before 1.10.0 gets the
# tables from init.
scenario_groups() {
    local db=$WORK/groups.db
    old_sqlite_db "$db"
    run -d "$db" group list
    run -d "$db" init
    run -d "$db" add -u alice -P vvccccbbcdeg -p 4a6f8e2d1c3c -k 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d -w s3cr3t

    # Service accounts: the password from standard input, at least 12
    # characters, stored as a {crypt} hash; or generated.
    run_lines 'backup-password-1' -- -d "$db" service add svc.backup -l 'nightly backup'
    check_crypt_svc "$db" svc.backup backup-password-1
    run_lines 'backup-password-1' -- -d "$db" service add svc.backup
    run_lines 'too-short' -- -d "$db" service add svc.short
    run -d "$db" service add svc.nopassword
    run -d "$db" service add backup
    run -d "$db" service add 'svc.bad name'
    run -d "$db" service add svc.x --bogus
    service_generate -d "$db"
    run_lines 'another-password-2' -- -d "$db" service password svc.backup
    check_crypt_svc "$db" svc.backup another-password-2
    run -d "$db" service password svc.missing --generate
    run -d "$db" service disable svc.backup
    run -d "$db" service label svc.gen 'made by --generate'
    run -d "$db" service list
    run -d "$db" service enable svc.backup
    run -d "$db" service enable svc.missing
    run -d "$db" service bogus

    # Groups and members. A member need not have a YubiKey or an account yet.
    run -d "$db" group add netadmins -l 'network team'
    run -d "$db" group add helpdesk
    run -d "$db" group add netadmins
    run -d "$db" group add 'bad/name'
    run -d "$db" member add netadmins alice svc.backup ghost
    run -d "$db" member add netadmins alice
    run -d "$db" member add nogroup alice
    run -d "$db" member add helpdesk alice svc.gen
    run -d "$db" member add helpdesk 'bad user'
    run -d "$db" member list helpdesk

    # Access: privilege level and RADIUS reply per device group, or *.
    run -d "$db" access set netadmins core 14 -r 'cisco-avpair="shell:priv-lvl=15", Service-Type=Administrative-User'
    run -d "$db" access set netadmins core 15
    run -d "$db" access set netadmins '*' 1
    run -d "$db" access set helpdesk access 5 -r 'cisco-avpair="shell:priv-lvl=5"'
    run -d "$db" access set helpdesk core 7
    run -d "$db" access set helpdesk access 5 -r ''
    run -d "$db" access set netadmins core 16
    run -d "$db" access set netadmins 'core switches' 1
    run -d "$db" access set netadmins core 15 -r 'not an attribute'
    run -d "$db" access set netadmins core 15 -r 'Reply-Message="unterminated'
    run -d "$db" access set nogroup core 1

    # Rules, tried in order; the first that matches decides.
    run -d "$db" rule add netadmins core 'deny service=shell cmd=reload'
    run -d "$db" rule add netadmins core 'permit service=shell'
    run -d "$db" rule add netadmins core 'permit service=shell cmd=show cmd-arg=running-config' --seq 5
    run -d "$db" rule add netadmins core 'permit service=shell' --seq 5
    run -d "$db" rule add netadmins core 'permit service=shell' --seq 0
    run -d "$db" rule add netadmins edge 'permit service=shell'
    run -d "$db" rule add netadmins core 'allow service=shell'
    run -d "$db" rule add netadmins core 'permit cmd=('
    run -d "$db" rule add netadmins core 'permit cmd="show"'
    run -d "$db" rule add netadmins core 'permit cmd=\101'
    run -d "$db" rule add netadmins core "permit cmd=show \\"
    run -d "$db" rule add netadmins core 'permit service=shell {priv-lvl}'
    run -d "$db" rule add netadmins core 'permit'
    run -d "$db" rule add helpdesk core 'permitreplace service=shell cmd=show {cmd-arg=version}'
    run -d "$db" rule add helpdesk core 'deny .*'
    run -d "$db" rule list netadmins core
    run -d "$db" rule delete netadmins core 20
    run -d "$db" rule delete netadmins core 20
    run -d "$db" rule list netadmins edge
    run -d "$db" group list
    run -d "$db" access list
    run -d "$db" access list helpdesk

    # What an account gets on a device group: the most privileged of its
    # groups allowed there, a named device group before *, then by name.
    run -d "$db" access check alice core
    # PERL_UNICODE changes nothing: a rule such as cmd=café shows as written.
    run -d "$db" rule add netadmins core 'deny service=shell cmd=café' --seq 30
    run_env PERL_UNICODE=SDA -- -d "$db" access check alice core
    run -d "$db" rule delete netadmins core 30
    run -d "$db" access check alice edge
    run -d "$db" access check alice access
    run -d "$db" access check svc.gen core
    run -d "$db" access check svc.gen edge
    run -d "$db" access check bob core
    # Only accounts that can log in count: a disabled YubiKey user or
    # service account, or a member with neither, gets nothing.
    run -d "$db" disable alice
    run -d "$db" access check alice core
    run -d "$db" enable alice
    run -d "$db" service disable svc.gen
    run -d "$db" access check svc.gen core
    run -d "$db" service enable svc.gen
    run -d "$db" access check ghost edge
    radiator_access_sqlite "$db" tacacs alice core
    radiator_access_sqlite "$db" '' alice core
    radiator_access_sqlite "$db" tacacs svc.gen access
    radiator_access_sqlite "$db" '' svc.gen access
    radiator_access_sqlite "$db" tacacs bob core

    # Taking things away.
    run -d "$db" member delete helpdesk svc.gen
    run -d "$db" member delete helpdesk svc.gen
    run -d "$db" service delete svc.backup
    run -d "$db" service delete svc.backup
    run -d "$db" access delete netadmins core
    run -d "$db" access delete netadmins core
    dump_groups "$db"
    run -d "$db" group delete helpdesk
    run -d "$db" group delete helpdesk
    dump_groups "$db"
}

# The same on PostgreSQL, where Radiator's role may only read what its
# clauses need. A database made before 1.10.0 gets the tables from init.
scenario_pg_groups() {
    local -a P=(-b pg -d "$PGDB")
    run "${P[@]}" init-pg >/dev/null
    pgq postgres "ALTER ROLE ${PGT}_radiator PASSWORD 'test-only';"
    pgq "$PGDB" "SET ROLE ${PGT}_admin; DROP VIEW access_replies;
                 DROP TABLE group_rules, group_access, group_members, user_groups, service_accounts;"
    run "${P[@]}" group list
    run "${P[@]}" init
    run "${P[@]}" init
    run "${P[@]}" add -u alice -P vvccccbbcdeg -p 4a6f8e2d1c3c -k 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d -w s3cr3t

    run_lines 'backup-password-1' -- "${P[@]}" service add svc.backup -l 'nightly backup'
    check_crypt_svc_pg svc.backup backup-password-1
    service_generate "${P[@]}"
    run "${P[@]}" service disable svc.gen
    run "${P[@]}" service list
    run "${P[@]}" group add netadmins -l 'network team'
    run "${P[@]}" group add helpdesk
    run "${P[@]}" member add netadmins alice svc.backup
    run "${P[@]}" member add helpdesk alice svc.gen
    run "${P[@]}" access set netadmins core 15 -r 'cisco-avpair="shell:priv-lvl=15"'
    run "${P[@]}" access set netadmins '*' 1
    run "${P[@]}" access set helpdesk access 5
    run "${P[@]}" rule add netadmins core 'deny service=shell cmd=reload'
    run "${P[@]}" rule add netadmins core 'permit service=shell'
    run "${P[@]}" group list
    run "${P[@]}" access list
    run "${P[@]}" rule list netadmins core
    run "${P[@]}" access check alice core
    run "${P[@]}" access check alice access
    run "${P[@]}" access check bob core

    # Radiator's queries, as Radiator's role.
    CONFIG_OPTS=("${P[@]}")
    as_radiator "$(access_query tacacs alice core)"
    as_radiator "$(access_query '' alice core)"
    as_radiator "$(access_query tacacs alice edge)"
    as_radiator "$(access_query tacacs bob core)"
    as_radiator "SELECT password FROM service_accounts WHERE username = 'svc.backup' AND active = 1"
    as_radiator "SELECT password FROM service_accounts WHERE username = 'svc.gen' AND active = 1"
    # It can read nothing else, and change nothing.
    as_radiator "select label from service_accounts"
    as_radiator "update service_accounts set active = 1"
    as_radiator "insert into group_members values ('netadmins', 'mallory')"
    as_radiator "update group_access set priv_lvl = 15"
    as_radiator "delete from group_rules"
    as_radiator "insert into user_groups values ('x', '')"
    pgtable "SELECT table_name, privilege_type, string_agg(column_name, ', ' ORDER BY column_name) AS columns
               FROM information_schema.column_privileges
              WHERE grantee = '${PGT}_radiator' AND table_name <> 'yubikeys'
              GROUP BY table_name, privilege_type ORDER BY 1, 2;"
    echo
    # The script refuses to change them as Radiator's role.
    run_env PGHOST=127.0.0.1 PGUSER="${PGT}_radiator" PGPASSWORD=test-only -- "${P[@]}" group add x

    run "${P[@]}" service delete svc.backup
    run "${P[@]}" access delete netadmins core
    run "${P[@]}" group delete netadmins
    pgtable "SELECT user_group, username FROM group_members ORDER BY user_group COLLATE \"C\", username COLLATE \"C\";"
    pgtable "SELECT count(*) AS rules FROM group_rules;"
    echo
}

# snapshot, which prints one JSON object: as it is, then indented with its
# names sorted. $@ = the global options. The transcript must not hold a secret:
# the start of the AES key (base64 and hex) and of the private IDs, the PIN,
# the password, or a {crypt} hash.
show_snapshot() {
    local out rc=0 secret
    out=$("$SCRIPT" "$@" snapshot </dev/null 2>&1) || rc=$?
    printf '$ yubikey-db.sh %s snapshot\n' "$*"
    perl -MJSON::PP -e 'local $/; my $j = JSON::PP->new->utf8; my $v = eval { $j->decode(<STDIN>) } or die "not JSON: $@";
        print $j->canonical->pretty->encode($v)' <<<"$out" 2>&1 | sed "s/: \"${VERSION//./\\.}\"/: \"<VERSION>\"/"
    printf '[exit %d]\n\n' "$rc"
    for secret in ax8KnSx+ 6b1f0a9d 4a6f8e2d1c s3cr3t backup-password crypt; do
        [[ $out != *"$secret"* ]] || printf 'A SECRET IS IN THE SNAPSHOT: %s\n' "$secret"
    done
}

# What both snapshot scenarios set up: a user with two YubiKeys, one without
# a PIN; a disabled one, with a label to quote; a service account; groups with
# access and rules, one of them empty, and a member with no account yet. $@ =
# the global options.
snapshot_data() {
    local key=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
    run "$@" add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k "$key" -w s3cr3t -l 'primary, slot 2'
    run "$@" add -u alice -P vvccccbbcdeb -p 4a6f8e2d1c3c -k "$key" --no-password
    run "$@" add -u Bob -P vvccccbbcdeg -p 4a6f8e2d1c3d -k "$key" -w s3cr3t --inactive -l 'a "quoted" \ é'
    run_lines 'backup-password-1' -- "$@" service add svc.backup -l 'nightly backup' --inactive
    run "$@" group add netadmins -l 'network team'
    run "$@" group add helpdesk
    run "$@" group add Empty
    run "$@" member add netadmins alice svc.backup ghost
    run "$@" member add helpdesk alice
    run "$@" access set netadmins core 15 -r 'cisco-avpair="shell:priv-lvl=15"'
    run "$@" access set netadmins '*' 1
    run "$@" access set helpdesk core read-only
    run "$@" rule add netadmins core 'deny service=shell cmd=reload'
    run "$@" rule add netadmins core 'permit service=shell'
} >/dev/null

# snapshot on SQLite: an empty database, then one with everything. active and
# the times in the forms that only SQLite can hold.
scenario_snapshot() {
    local db=$WORK/snapshot.db
    run -d "$db" snapshot
    run -d "$db" init >/dev/null
    show_snapshot -d "$db"
    snapshot_data -d "$db"
    show_snapshot -d "$db"
    run -d "$db" snapshot extra
    sqlite3 -batch "$db" "UPDATE yubikeys SET active = 'false', accessed = '2026-10-01 12:00:00', counter = 7 WHERE username = 'Bob';
                          UPDATE yubikeys SET active = '' WHERE tokenId = 'vvccccbbcdef';
                          UPDATE yubikeys SET active = NULL WHERE tokenId = 'vvccccbbcdeb';"
    printf '# active: false (text), empty, NULL\n'
    "$SCRIPT" -d "$db" snapshot | perl -MJSON::PP -e 'local $/; for my $a (@{decode_json(<STDIN>)->{accounts}}) {
        for (@{$a->{keys}}) { printf "%s %s active=%s accessed=%s counter=%s\n", $a->{username}, $_->{public_id},
            $_->{active} ? "true" : "false", $_->{accessed} ? "set" : "null", $_->{counter} } }'
}

# snapshot on PostgreSQL gives the same as on SQLite, but for "backend".
scenario_pg_snapshot() {
    local -a P=(-b pg -d "$PGDB")
    run "${P[@]}" init-pg >/dev/null
    show_snapshot "${P[@]}"
    snapshot_data "${P[@]}"
    show_snapshot "${P[@]}" >pg.txt
    cat pg.txt
    run -d lite.db init >/dev/null
    snapshot_data -d lite.db
    show_snapshot -d lite.db >lite.txt
    printf '# the same data in SQLite:\n'
    diff <(tail -n +2 pg.txt | normalize) <(tail -n +2 lite.txt | normalize)
}

# Roles and platforms, in a database that 2.2.0 made. $1 = old_log_db FILE or
# old_log_pg, the rest = the global options. Radiator's query then gives each
# account what its platform needs.
roles_commands() {
    local old=$1 key=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d g
    shift
    run_lines "alice,vvccccbbcdef,4a6f8e2d1c3b,$key,s3cr3t" "dan,vvccccbbcdeg,4a6f8e2d1c3c,$key,s3cr3t" \
        "carol,vvccccbbcdeh,4a6f8e2d1c3d,$key,s3cr3t" "num,vvccccbbcdei,4a6f8e2d1c3e,$key,s3cr3t" -- "$@" import - >/dev/null
    for g in admins readers numbers; do run "$@" group add $g >/dev/null; done
    run "$@" member add admins alice carol >/dev/null
    run "$@" member add readers dan carol >/dev/null
    run "$@" member add numbers num >/dev/null
    run "$@" access set numbers core 15 -r 'cisco-avpair="shell:priv-lvl=15"' >/dev/null
    $old
    run "$@" access list
    run "$@" role set noc 5
    run "$@" init
    run "$@" access list
    run "$@" role list
    run "$@" platform list
    run "$@" platform list read-only
    run "$@" platform list nobody

    # Access with a role, and what it says of platforms with no name for it.
    run "$@" access set admins core admin
    run "$@" access set readers core read-only
    run "$@" access set readers edge 3 -r 'Reply-Message="level 3"'
    run "$@" access set readers edge read-only
    run "$@" access set admins core admin -r 'Reply-Message="x"'
    run "$@" access set admins core nobody
    run "$@" access set admins core 'bad role'
    run "$@" access set admins core 16
    run "$@" access list
    run "$@" group list
    run "$@" access check alice core
    run "$@" access check alice core ios
    run "$@" access check alice core junos
    run "$@" access check alice core linux
    run "$@" access check alice core vax
    run "$@" access check num core junos

    # Names. The level decides for the platforms with none.
    run "$@" role name read-only junos NOC
    run "$@" role name read-only junos NOC-VIEW
    run "$@" role name admin ios x
    run "$@" role name admin linux x
    run "$@" role name admin vax x
    run "$@" role name admin junos 'NET ADMIN'
    run "$@" role name nobody junos x
    run "$@" role name admin infoblox x
    run "$@" role name admin infoblox ''
    run "$@" role name admin infoblox ''
    # carol is in both groups: at a Junos device, only the lesser role counts.
    run "$@" access check carol core
    run "$@" access check carol core junos
}

# Roles of one's own, and the switches. An access's own rules go before the
# role's.
roles_changes() {
    run "$@" role set noc 7 -c 'permit service=shell cmd=(show|ping)' -l 'night shift'
    run "$@" role set noc 5
    run "$@" role set 9lives 5
    run "$@" role set noc 16
    run "$@" role set noc
    run "$@" role set noc 5 -c 'allow everything'
    run "$@" role set noc 5 -c "permit service=shell cmd=show\\"
    run "$@" role bogus
    run "$@" access set readers core noc
    run "$@" access check dan core wti
    run "$@" rule add readers core 'permit service=shell cmd=ping'
    run "$@" access set readers core noc
    run "$@" role set noc 10
    run "$@" access list readers
    run "$@" access check dan core wti
    run "$@" role delete noc
    run "$@" access set readers core 4
    run "$@" access check dan core
    run "$@" role delete noc
    run "$@" role delete noc

    run "$@" platform off aoscx
    run "$@" platform off aoscx
    run "$@" platform on asa
    run "$@" platform off linux
    run "$@" platform off vax
    run "$@" platform off
    run "$@" platform
    run "$@" platform list
    run "$@" access check alice core
    run "$@" access check alice core aoscx
    # What was changed or deleted stays so when init runs again.
    run "$@" access set readers edge 1
    run "$@" role delete read-only
    run "$@" init
    run "$@" role list
    run "$@" platform list
}

PLATFORMS='unknown ios nxos asa junos aoscx panos infoblox wti linux Cisco'
scenario_roles() {
    local db=$WORK/roles.db p
    run -d "$db" init >/dev/null
    roles_commands "old_log_db $db" -d "$db"
    for p in $PLATFORMS; do radiator_access_sqlite "$db" '' alice core "$p"; done
    for p in unknown junos wti; do radiator_access_sqlite "$db" '' dan core "$p"; radiator_access_sqlite "$db" tacacs dan core "$p"; done
    radiator_access_sqlite "$db" tacacs alice core junos
    radiator_access_sqlite "$db" '' num core junos
    roles_changes -d "$db"
    # A role deleted by hand, with its access still there: no access, rather
    # than every command. And a switch while another program holds the file.
    sqlite3 -batch "$db" "DELETE FROM roles WHERE name = 'admin'"
    run -d "$db" access check alice core
    radiator_access_sqlite "$db" tacacs alice core
    { printf 'BEGIN EXCLUSIVE;\n.shell touch locked\n'; sleep 6; echo 'COMMIT;'; } | sqlite3 "$db" &
    wait_until "the lock" test -e locked
    run -d "$db" platform on aoscx
    wait $!
}

scenario_pg_roles() {
    local -a P=(-b pg -d "$PGDB")
    local p via
    run "${P[@]}" init-pg >/dev/null
    pgq postgres "ALTER ROLE ${PGT}_radiator PASSWORD 'test-only';"
    roles_commands old_log_pg "${P[@]}"
    # Radiator's query, as Radiator's role, gives the same as on SQLite.
    run -d lite.db init >/dev/null
    roles_commands 'old_log_db lite.db' -d lite.db >/dev/null
    CONFIG_OPTS=("${P[@]}")
    for p in $PLATFORMS; do
        for via in '' tacacs; do
            for user in alice dan carol num; do
                as_radiator "$(access_query "$via" "$user" core "$p")" | sed -n '3,/^\[exit/p' >>pg.txt
                radiator_access_sqlite lite.db "$via" "$user" core "$p" | sed -n '2,/^\[exit/p' >>lite.txt
            done
        done
    done
    printf '# %d answers; what differs from SQLite:\n' "$(grep -c '^\[exit 0\]' pg.txt)"
    diff pg.txt lite.txt
    as_radiator "select * from roles"
    as_radiator "select * from change_log"
    as_radiator "update platforms set send = 1"
    roles_changes "${P[@]}"
}

# Platforms of the site's own, in a database that 2.3.0 made, where an admin
# changed a switch and a name. $1 = old_own_db FILE or old_own_pg, the rest =
# the global options.
own_commands() {
    local old=$1 g v
    shift
    for v in ada ron; do run_lines 'a-password-12' -- "$@" service add svc.$v >/dev/null; done
    for g in admins readers; do run "$@" group add $g >/dev/null; done
    run "$@" member add admins svc.ada >/dev/null
    run "$@" member add readers svc.ron >/dev/null
    run "$@" access set admins core admin >/dev/null
    run "$@" access set readers core read-only >/dev/null
    run "$@" platform off aoscx >/dev/null
    run "$@" role name read-only junos NOC >/dev/null
    $old
    run "$@" platform list
    run "$@" init
    run "$@" init
    run "$@" platform list read-only

    # A name is needed for <role>.
    run "$@" platform add acme -r 'Acme-Admin-Role="<role>"' -t 'permit service=acme {role=<role> level=<level>}'
    run "$@" platform add acme -r 'Acme-Admin-Role="x"'
    run "$@" role name admin acme superuser
    run "$@" access check svc.ada core acme
    run "$@" access check svc.ron core acme
    run "$@" access set readers core read-only
    # A name that is a number, for a brand with a scale of its own; the level
    # alone; and a text with all that SQL or Radiator could trip over.
    run "$@" platform add box --tacacs-rule 'permit service=box_1 {priv-lvl=<level>}'
    run "$@" role name admin box x
    run "$@" platform off box
    run "$@" platform add scale --radius-reply 'Scale-Role=<role>,Scale-Level=<level>'
    run "$@" role name admin scale 3
    run "$@" role name read-only scale 1
    run "$@" platform add odd -r 'Odd-Note="it'"'"'s 50%%, \"<level>\" c:\dir",Odd-Role="shell:roles=x"'
    run "$@" platform list
    run "$@" access check svc.ron core odd
    run "$@" access check svc.ron core

    # Off at the start, with Service-Type: another brand may refuse that.
    run "$@" platform add strict -r 'Strict-Note=",Service-Type=x", Service-Type=Administrative-User'
    run "$@" platform add mild -r 'Mild-Note=",Service-Type=x"'
    run "$@" platform add --update mild -r 'User-Service=Login-User'
    run "$@" platform off mild
    run "$@" platform add --update mild -r 'Service-Type=Login-User'
    run "$@" platform list
    run "$@" platform on strict

    # Changes: what is given. The names stay. --update adds one that isn't there.
    run "$@" platform add --update acme -t 'permit service=acme {level=<level>}'
    run "$@" platform add --update acme -r ''
    run "$@" role name admin acme boss
    run "$@" access check svc.ron core acme
    run "$@" platform add --update acme -t ''
    run "$@" platform add --update acme -r 'Acme-Admin-Role="<role>"'
    run "$@" platform add --update new -t 'permit service=new {a*b=c}'
    run "$@" platform delete new
    show_platforms "$@"
}

# The platforms in the snapshot, one line to each that has texts.
show_platforms() {
    "$SCRIPT" "$@" snapshot | perl -MJSON::PP -e 'local $/; my $j = JSON::PP->new->canonical;
        print $j->encode($_), "\n" for grep { $_->{radius_reply} . $_->{tacacs_rule} ne "" } @{decode_json(<STDIN>)->{platforms}}'
    echo
}

# A long run of x, as x...
short() { sed -E 's/x{9,}/x.../g'; }

# What is refused.
own_errors() {
    local v x
    run "$@" platform add
    run "$@" platform add acme2
    run "$@" platform add acme2 -r ' ' -t ''
    run "$@" platform add acme2 acme3 -r X=1
    run "$@" platform add acme2 -x X=1
    for v in ios linux unknown Acme 2acme acme_2 acmé abcdefghijklmnopqrstuvwxyz1234567; do run "$@" platform add $v -r X=1; done
    for v in X 'X=1,,' 'X="1' 'X="1\"' 'X="1\",Y="2"' $'X="1\n"' 'X=<name>' 'X=<Role>' 'X=",", Exec-Program="id"'; do run "$@" platform add acme2 -r "$v"; done
    # A rule that could answer for another service, or for a command; and what
    # Radiator would change, or not understand.
    for v in 'permit .*' 'permit service=.* {a=b}' 'permit service=shel. {a=b}' 'permit service=(x|shell) {a=b}' 'permit service=shell {a=b}' \
             'permit service=junos-exec {a=b}' 'permit service=PaloAlto {a=b}' 'permit service=infoblox {a=b}' 'permit service=wti {a=b}' \
             'permit service=x cmd=show {a=b}' 'permit service=x' 'permit service=x {}' 'permit service=x {a}' 'permit service=x {a=}' \
             'permit service=x {a=b} {c=d}' 'permit service=x {a=b} permit .*' 'permit service=x {a="b"}' 'permit service=x {a=\101}' \
             'permit service=x {a=%u}' 'permit service=x {a=é}' $'permit service=x {a=b}\n' 'deny service=x {a=b}' 'permitreplace service=x {a=b}' \
             'permit service=x {a=<name>}'; do
        run "$@" platform add acme2 -t "$v"
    done
    run "$@" platform add acme2 -t 'permit service=box_1 {a=b}'
    # What Radiator can't send, which would stop the logins from every device
    # with no platform; and the longest that it can, 247 bytes in RADIUS and
    # 255 in TACACS+, where \", <role> and <level> are 1, 64 and 2.
    for v in 'X="café"' 'X="€"' 'X="\777"' 'X="\<level>0"'; do run "$@" platform add acme2 -r "$v"; done
    x=$(printf 'x%.0s' {1..181})
    run "$@" platform add acme2 -r 'X=1, Y="<role><level>\"'"$x"'"' | short
    run "$@" platform add acme2 -r "X=$x$x" | short
    run "$@" platform add acme2 -t "permit service=x {a=<role>xxxxxxx$x<level> b=1}" | short
    run "$@" platform add acme2 -r 'X=1, Y="<role><level>\"'"${x%x}"'"' -t "permit service=x {a=<role>xxxxxx$x<level> b=1}" | short
    run "$@" platform delete acme2
    run "$@" access set admins core 15 -r 'Exec-Program="id"'
    run "$@" platform delete
    run "$@" platform delete acme2
    run "$@" platform delete ios
    run "$@" platform delete linux
    run "$@" role name admin acme2 x
}

# A later release has a built-in platform with the name of one of the site's
# own: the texts of the site's own win, and are in the reply once. Without
# them, the built-in one is back. WTI plays that part here. $1 = a function
# that runs SQL, the rest = the global options.
own_wins() {
    local sql=$1
    shift
    $sql "UPDATE platforms SET radius_reply = 'Own-Role=<level>', tacacs_rule = 'permit service=wti {own=<level>}' WHERE name = 'wti'"
    run "$@" platform list
    run "$@" access check svc.ada core
    run "$@" access check svc.ada core wti
    run "$@" role name admin wti x
    run "$@" platform add wti -r X=1
    run "$@" platform add --update wti -r Own-Role=7
    run "$@" platform delete wti
    run "$@" access check svc.ada core wti
}

# The lists of platforms and of their services are the same in both programs,
# and the services are those of the view. (Each release must keep them so.)
own_lists() {
    local v
    for v in PLATFORMS SERVICES; do
        printf '# %s: ' $v
        if diff <(sed -n "s/^$v=(\(.*\))\$/\1/p" "$SCRIPT" | tr ' ' '\n') \
                <(sed -n "s/^$v = (\(.*\))\$/\1/p" "$TURNKEY" | tr -d ' "' | tr ',' '\n'); then echo "the same in both programs"; fi
    done
    sqlite3 -batch "$1" "SELECT sql FROM sqlite_master WHERE name = 'role_replies'" | grep -o 'permit service=[A-Za-z0-9_-]*' \
        | cut -d= -f2 | paste -sd' '
    echo
}

scenario_platforms() {
    local db=$WORK/platforms.db p
    run -d "$db" init >/dev/null
    own_commands "old_own_db $db" -d "$db"
    for p in unknown acme box scale odd strict ios; do
        radiator_access_sqlite "$db" '' svc.ada core "$p"
        radiator_access_sqlite "$db" tacacs svc.ron core "$p"
    done
    own_errors -d "$db"
    own_wins "sqlite3 -batch $db" -d "$db"
    run -d "$db" platform delete acme
    run -d "$db" role list
    log_lines -d "$db" | grep -E '^[a-z]+ platform |acme' | short
    own_lists "$db"
}

scenario_pg_platforms() {
    local -a P=(-b pg -d "$PGDB")
    local p via user
    run "${P[@]}" init-pg >/dev/null
    pgq postgres "ALTER ROLE ${PGT}_radiator PASSWORD 'test-only';"
    own_commands old_own_pg "${P[@]}"
    # Radiator's query, as Radiator's role, gives the same as on SQLite.
    run -d lite.db init >/dev/null
    own_commands 'old_own_db lite.db' -d lite.db >/dev/null
    CONFIG_OPTS=("${P[@]}")
    for p in unknown acme box scale odd strict mild ios; do
        for via in '' tacacs; do
            for user in svc.ada svc.ron; do
                as_radiator "$(access_query "$via" "$user" core "$p")" | sed -n '3,/^\[exit/p' >>pg.txt
                radiator_access_sqlite lite.db "$via" "$user" core "$p" | sed -n '2,/^\[exit/p' >>lite.txt
            done
        done
    done
    printf '# %d answers; what differs from SQLite:\n' "$(grep -c '^\[exit 0\]' pg.txt)"
    diff pg.txt lite.txt
    as_radiator "select * from platforms"
    diff <(own_errors "${P[@]}" | sed 's/-b pg -d [^ ]*/DB/') <(own_errors -d lite.db | sed 's/-d lite.db/DB/') && printf '# the same errors as on SQLite\n\n'
    own_wins "pgq $PGDB" "${P[@]}"
    run "${P[@]}" platform delete acme
    log_lines "${P[@]}" | grep -E '^[a-z]+ platform |acme' | short
}

# Every kind of change, for the log. $@ = the global options.
log_changes() {
    local key=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d
    run "$@" add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $key -w s3cr3t -l 'primary, slot 2'
    run "$@" add -u alice -P vvccccbbcdeb -p 4a6f8e2d1c3c -k $key --no-password --inactive
    # A new PIN is one line. So is a change of the user. Nothing changed: none.
    run "$@" add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k $key -w other-pin --update
    run "$@" add -u bob -P vvccccbbcdeb -p 4a6f8e2d1c3c -k $key --no-password --inactive --update
    run "$@" add -u bob -P vvccccbbcdeb -p 4a6f8e2d1c3c -k $key --no-password --inactive --update
    run "$@" -e hex add -u bob -P vvccccbbcdeb -p 4a6f8e2d1c3c -k $key --no-password --inactive --update
    # A new key in the same YubiKey: deleted, and added.
    run "$@" add -u bob -P vvccccbbcdeb -p 4a6f8e2d1c3d -k $key --no-password --update
    run "$@" disable bob
    run "$@" disable bob
    run "$@" enable bob
    run "$@" label alice vvccccbbcdef 'it'"'"'s é'
    run "$@" label alice vvccccbbcdef ''
    run_lines 'dave,vvccccbbcdek,4a6f8e2d1c3e,00112233445566778899aabbccddeeff,s3cr3t' \
              'erin,vvccccbbcdel,4a6f8e2d1c3f,00112233445566778899aabbccddeef0,,0,spare' -- "$@" import -
    run_lines 'dave,vvccccbbcdek,4a6f8e2d1c3e,00112233445566778899aabbccddeeff,s3cr3t' \
              'fail,vvccccbbcdem,bad,00112233445566778899aabbccddeef0,' -- "$@" import --update -
    run "$@" delete erin
    run_lines 'backup-password-1' -- "$@" service add svc.backup -l 'nightly backup'
    run_lines 'backup-password-2' -- "$@" service password svc.backup
    run "$@" service disable svc.backup
    run "$@" service label svc.backup ''
    run "$@" group add netadmins -l 'network team'
    run "$@" group label netadmins 'the network team'
    run "$@" member add netadmins alice svc.backup
    run "$@" member delete netadmins alice
    run "$@" access set netadmins core 15 -r 'cisco-avpair="shell:priv-lvl=15"'
    run "$@" access set netadmins core 15
    run "$@" access set netadmins core 14
    run "$@" access set netadmins core admin
    run "$@" rule add netadmins core 'deny service=shell cmd=reload'
    run "$@" role set noc 5 -c 'permit service=shell cmd=show' -l night
    run "$@" role name noc junos NOC
    run "$@" role name noc junos NOC2
    run "$@" role name noc junos ''
    run "$@" role name noc junos NOC
    run "$@" role set noc 6 -c 'permit service=shell' -l ''
    run "$@" role delete noc
    run "$@" platform off aoscx
    run "$@" platform off aoscx
    run "$@" platform add acme -r 'Acme-Role="<role>, it'"'"'s"' -t 'permit service=acme {role=<role>}'
    run "$@" role name admin acme superuser
    run "$@" platform add --update acme -r 'Acme-Role="<role>, it'"'"'s"'
    run "$@" platform add --update acme -r 'Acme-Role="a\"b\\c"' -t ''
    run "$@" platform delete acme
    run "$@" service delete svc.backup
    run "$@" group delete netadmins
} >/dev/null


# No secret is in the log: the start of the AES keys (base64 and hex), of the
# private IDs, the PINs, the passwords, or a {crypt} hash.
log_secrets() {
    local secret
    for secret in ax8KnSx+ 6b1f0a9d 00112233 ABEiM0RV 4a6f8e2d1c s3cr3t other-pin backup-password crypt; do
        [[ $1 != *"$secret"* ]] || printf 'A SECRET IS IN THE LOG: %s\n' "$secret"
    done
}

scenario_log() {
    local db=$WORK/log.db
    printf '#!/bin/sh\necho me\n' >id     # the log names the user
    chmod +x id
    PATH=$WORK:$PATH
    run -d "$db" log
    run -d "$db" init >/dev/null
    run -d "$db" log
    run -d "$db" log --json
    log_changes -d "$db"
    run -d "$db" log -n all
    run -d "$db" log -n 2
    run -d "$db" log -n 2 --json
    log_secrets "$("$SCRIPT" -d "$db" log -n all --json)"
    # Radiator's save of a counter, and sqlite3 by hand, make no line.
    sqlite3 -batch "$db" "UPDATE yubikeys SET counter = 9, accessed = '2026-10-01 12:00:00' WHERE username = 'alice'; UPDATE yubikeys SET active = 0;"
    run_env SUDO_USER=ops -- -d "$db" enable alice
    run -d "$db" log -n 1
    run -d "$db" log -n 0
    run -d "$db" log bogus
    run -d "$db" log clear
    run -d "$db" log clear now
    run_env SUDO_USER="o'hara" -- -d "$db" log clear --yes
    run -d "$db" log
    run -d "$db" disable alice
    run -d "$db" log --json
}

# The log on PostgreSQL: the same lines as on SQLite. Changes made with psql
# are in it, and the key that the anycast check renews with Radiator's login.
scenario_pg_log() {
    local -a P=(-b pg -d "$PGDB")
    local me
    me=$(id -un)
    run "${P[@]}" init-pg --admin "${PGT}_op" >/dev/null
    pgq postgres "ALTER ROLE ${PGT}_radiator PASSWORD 'test-only';"
    run "${P[@]}" log --json | sed -E "s/$me/<USER>/; s/\"id\" : [0-9]+/\"id\" : <N>/"
    log_lines "${P[@]}" >before.txt
    log_changes "${P[@]}"
    run -d lite.db init >/dev/null
    log_changes -d lite.db
    printf '# %d lines; what differs from SQLite:\n' "$(log_lines "${P[@]}" | wc -l)"
    diff <(log_lines "${P[@]}" | tail -n +$(($(wc -l <before.txt) + 1)) | sed 's/ by .*//') <(log_lines -d lite.db | sed 's/ by .*//')
    log_secrets "$("$SCRIPT" "${P[@]}" log -n all --json)"
    run "${P[@]}" log -n 1 | sed -E "s/$me/<USER>/; s/ +/ /g; s/-{3,}/---/g"

    # With sudo -u postgres, the one who ran it. Then by hand, and Radiator.
    run_lines 'anycast-a,vvcccccccccb,0a0b0c0d0e01,00112233445566778899aabbccddeeff,checkpin1,1' -- "${P[@]}" import - >/dev/null
    run_env SUDO_USER="o'hara" -- "${P[@]}" disable alice >/dev/null
    pgq "$PGDB" "UPDATE yubikeys SET active = 1, label = 'by hand' WHERE username = 'alice'; INSERT INTO group_members SELECT 'x', 'y' WHERE false;
                 UPDATE yubikeys SET userid = 'bbbbbbbbbbbb', tokenid = 'vvcccccccccd', username = 'al' WHERE username = 'alice';
                 UPDATE yubikeys SET label = label;"
    as_radiator "update yubikeys set counter = 5, accessed = now() where username = 'al'"
    as_radiator "select anycast_renew('vvcccccccccb', '0a0b0c0d0e01', 'aaaaaaaaaaaa', '0123456789abcdef0123456789abcdef')"
    as_radiator "select anycast_renew('vvcccccccccb', '0a0b0c0d0e01', 'cccccccccccc', '0123456789abcdef0123456789abcdef')"
    as_radiator "delete from change_log"
    # Every row of a table at once.
    pgq "$PGDB" "TRUNCATE group_rules"
    run "${P[@]}" admin add "${PGT}_jane.doe" >/dev/null
    run "${P[@]}" admin remove "${PGT}_jane.doe" >/dev/null
    log_lines "${P[@]}" | tail -n 8
    echo
    # Clearing it is for a superuser, which this user is not.
    run "${P[@]}" log clear --yes
    run -d lite.db -b pg -d "${PGT}_none" log | sed 's/FATAL: .*/FATAL: .../'
}

# The scripts sort names by their bytes, whatever the database's collation
# (decision D-17 in docs/DECISIONS.md). This database sorts by ICU's rules for
# English, which need no locale on the host. Each pair of names below sorts
# one way by bytes and the other way by those rules: a capital against a
# small letter, or two of _ - @ + and a digit. The names go into the database
# in its own order, so a missing sort fails too.
scenario_pg_collation() {
    local -a P=(-b pg -d "$PGDB")
    local k=6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d name
    # init-pg keeps a database that exists, so make it first, with its owner.
    pgq postgres "CREATE ROLE ${PGT}_admin NOLOGIN; GRANT ${PGT}_admin TO CURRENT_USER;"
    pgq postgres "CREATE DATABASE $PGDB OWNER ${PGT}_admin TEMPLATE template0 LOCALE_PROVIDER icu ICU_LOCALE 'en';"
    run "${P[@]}" init-pg >/dev/null
    pgq postgres "ALTER ROLE ${PGT}_radiator PASSWORD 'test-only';"
    printf '# the database collation, and each pair of names in both orders\n'
    pgtable "SELECT datlocprovider AS provider, datlocale AS locale FROM pg_database WHERE datname = current_database();"
    pgtable "SELECT a || ' ' || b AS \"byte order\",
                    CASE WHEN a < b THEN a || ' ' || b ELSE b || ' ' || a END AS \"database order\"
               FROM (VALUES ('Bob', 'alice'), ('carol+lab', 'carol@lab'), ('dave2', 'dave_ops'),
                            ('svc.Backup', 'svc.alerts'), ('svc.mon-a', 'svc.mon_a'), ('Ops', 'admins'),
                            ('noc1', 'noc_2'), ('Edge', 'core'), ('dc1', 'dc_2')) AS p(a, b);"
    echo

    run_lines "alice,vvccccbbcdef,4a6f8e2d1c31,$k" "Bob,vvccccbbcdeg,4a6f8e2d1c32,$k" \
              "carol@lab,vvccccbbcdeh,4a6f8e2d1c33,$k" "carol+lab,vvccccbbcdei,4a6f8e2d1c34,$k" \
              "dave_ops,vvccccbbcdej,4a6f8e2d1c35,$k" "dave2,vvccccbbcdek,4a6f8e2d1c36,$k" \
              -- "${P[@]}" import -
    for name in svc.alerts svc.Backup svc.mon_a svc.mon-a; do
        run_lines 'service-password-1' -- "${P[@]}" service add "$name"
    done
    for name in admins noc_2 noc1 Ops; do run "${P[@]}" group add "$name"; done
    run "${P[@]}" member add admins alice Bob
    run "${P[@]}" member add noc_2 dave2
    run "${P[@]}" member add noc1 dave2
    run "${P[@]}" member add Ops alice Bob carol@lab carol+lab dave_ops dave2 \
        svc.alerts svc.Backup svc.mon_a svc.mon-a
    run "${P[@]}" access set admins core 15 -r 'Reply-Message="admins"'
    run "${P[@]}" access set noc_2 Edge 5 -r 'Reply-Message="noc_2"'
    run "${P[@]}" access set noc1 Edge 5 -r 'Reply-Message="noc1"'
    run "${P[@]}" access set Ops core 15 -r 'Reply-Message="Ops"'
    run "${P[@]}" access set Ops dc_2 3
    run "${P[@]}" access set Ops dc1 3
    run "${P[@]}" access set Ops Edge 1

    run "${P[@]}" list
    run "${P[@]}" export -
    run "${P[@]}" service list
    run "${P[@]}" group list
    run "${P[@]}" access list

    # Two groups give the same privilege level on the same device group: the
    # group first in byte order wins, in the script and in Radiator.
    run "${P[@]}" access check alice core
    run "${P[@]}" access check dave2 Edge
    CONFIG_OPTS=("${P[@]}")
    as_radiator "$(access_query tacacs alice core)"
    as_radiator "$(access_query '' alice core)"
    as_radiator "$(access_query tacacs dave2 Edge)"
    as_radiator "$(access_query '' dave2 Edge)"
}

# --------------------------------------------------------------------------
# install.sh, with stand-ins for apt-get, dpkg-query, getent and Perl, Radiator
# in $WORK/root, and small packages made with dpkg-deb.
# --------------------------------------------------------------------------

# The stand-ins, in $WORK/bin. $WORK/installed lists the installed packages
# ("NAME VERSION"), $WORK/modules the Perl modules that load, $WORK/inc the
# stand-in Perl's @INC, and $WORK/users the users. apt-get logs its arguments
# to $WORK/apt.log, and adds what it installs to $WORK/installed (and the
# Perl modules in it to $WORK/modules).
make_install_fakes() {
    mkdir -p "$WORK/bin" "$WORK/root"
    : >"$WORK/installed"; : >"$WORK/modules"; : >"$WORK/inc"; : >"$WORK/users"; : >"$WORK/apt.log"
    # dpkg-query -W -f=FORMAT NAME: "installed VERSION"; for a pattern
    # (postgresql-client-[0-9]*), "installed NAME" for each package it matches.
    cat >"$WORK/bin/dpkg-query" <<'EOF'
#!/bin/bash
if [[ ${!#} == *'*'* ]]; then
    while read -r n _; do [[ $n == ${!#} ]] && echo "installed $n"; done <"$FAKE_DIR/installed"
    exit 0
fi
v=$(awk -v p="${!#}" '$1 == p {v = $2} END {print v}' "$FAKE_DIR/installed")
[[ -n $v ]] || { echo "dpkg-query: no packages found matching ${!#}" >&2; exit 1; }
echo "installed $v"
EOF
    cat >"$WORK/bin/apt-get" <<'EOF'
#!/bin/bash
echo "apt-get $*" >>"$FAKE_DIR/apt.log"
[[ $1 == install ]] || exit 0
for a in "${@:2}"; do
    case $a in
        -*)    ;;
        *.deb) echo "$(dpkg-deb -f "$a" Package) $(dpkg-deb -f "$a" Version)" >>"$FAKE_DIR/installed" ;;
        *)     echo "$a 1.0" >>"$FAKE_DIR/installed"
               case $a in
                   libauth-yubikey-decrypter-perl) echo Auth::Yubikey_Decrypter ;;
                   libcrypt-rijndael-perl)         echo Crypt::Rijndael ;;
                   libcache-fastmmap-perl)         echo Cache::FastMmap ;;
                   libdbd-sqlite3-perl)            echo DBD::SQLite ;;
                   libdbd-pg-perl)                 echo DBD::Pg ;;
               esac >>"$FAKE_DIR/modules" ;;
    esac
done
EOF
    cat >"$WORK/bin/getent" <<'EOF'
#!/bin/bash
[[ $1 == passwd ]] && grep -qxF "$2" "$FAKE_DIR/users"
EOF
    # perl -IDIR -MMODULE -e 1: Radiator's Radius::AuthSQLYUBIKEY loads when
    # it is in DIR and Auth::Yubikey_Decrypter loads; other modules when they
    # are in $WORK/modules. perl -e CODE: the first directory of $WORK/inc
    # with Radius/Util.pm in it (what install.sh asks Perl for).
    cat >"$WORK/bin/perl" <<'EOF'
#!/bin/bash
inc='' module=''
for a in "$@"; do
    case $a in
        -I*) inc=${a#-I} ;;
        -M*) module=${a#-M} ;;
    esac
done
if [[ -z $module ]]; then
    while read -r d; do [[ -f $d/Radius/Util.pm ]] && { echo "$d"; exit 0; }; done <"$FAKE_DIR/inc"
    exit 0
fi
if [[ $module == Radius::* ]]; then
    [[ -f $inc/${module//:://}.pm ]] && grep -qxF Auth::Yubikey_Decrypter "$FAKE_DIR/modules"
else
    grep -qxF "$module" "$FAKE_DIR/modules"
fi
EOF
    chmod +x "$WORK/bin/"*
}

# fake_radiator DIR [#!LINE]: a stand-in radiusd in DIR (run by the stand-in
# Perl, or the given #! line), and Radiator 4.31's Perl modules in DIR, or
# in $WORK/root/usr/local/share/perl when DIR is $WORK/root/usr/local/bin.
fake_radiator() {
    local lib=$1
    if [[ $1 == "$WORK/root/usr/local/bin" ]]; then
        lib=$WORK/root/usr/local/share/perl
        echo "$lib" >>"$WORK/inc"
    fi
    mkdir -p "$1" "$lib/Radius"
    printf '%s\n# radiusd\n' "${2:-#!/usr/bin/env perl}" >"$1/radiusd"
    printf "package Radius::Util;\n\$main::VERSION = '4.31';\n" >"$lib/Radius/Util.pm"
    : >"$lib/Radius/AuthSQLYUBIKEY.pm"
}

# fake_deb NAME VERSION FILE: a package with nothing in it.
fake_deb() {
    rm -rf "$WORK/debroot"
    mkdir -p "$WORK/debroot/DEBIAN"
    printf 'Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: Test <test@example.com>\nDescription: test\n' \
        "$1" "$2" >"$WORK/debroot/DEBIAN/control"
    dpkg-deb --root-owner-group -b "$WORK/debroot" "$3" >/dev/null
}

# Run install.sh (or $INSTALL) with the stand-ins and no standard input, and
# record it: inst ARGS... With INST_APT_GET set to nothing, install.sh runs
# without the apt-get stand-in, and so needs root.
inst() {
    local out rc=0
    out=$(env PATH="$WORK/bin:$PATH" FAKE_DIR="$WORK" APT_GET="${INST_APT_GET-$WORK/bin/apt-get}" DPKG_QUERY="$WORK/bin/dpkg-query" \
              GETENT="$WORK/bin/getent" APT_PERL="$WORK/bin/perl" SYSROOT="$WORK/root" \
              RADIUSD_PATHS="$WORK/root/opt/radiator/radiator/radiusd $WORK/root/usr/local/bin/radiusd" \
              "${INSTALL:-$ROOT/install.sh}" "$@" </dev/null 2>&1) || rc=$?
    printf '$ install.sh%s\n%s%s[exit %d]\n\n' "${*:+ $*}" "$out" "${out:+$'\n'}" "$rc"
}

# What apt-get was asked to do since the last call, and forget it.
apt_log() {
    if [[ -s $WORK/apt.log ]]; then sed -e 's/^/# /' -e 's|/tmp/yubikey-update\.[A-Za-z0-9]*|<TMP>|' "$WORK/apt.log"; else echo "# apt-get: not run"; fi
    echo
    : >"$WORK/apt.log"
}

scenario_install() {
    make_install_fakes
    fake_deb radiator-yubikey 1.9.0 "$WORK/radiator-yubikey_1.9.0_all.deb"
    fake_deb something-else 1.0 "$WORK/other.deb"
    inst -V
    inst --help
    inst --bogus
    inst a.deb b.deb
    inst --radiusd
    inst missing.deb
    inst other.deb

    # Without the apt-get stand-in, install.sh needs root (and run-tests.sh
    # doesn't run as root). The hint repeats the arguments, quoted to paste.
    INST_APT_GET='' inst
    INST_APT_GET='' inst --yes --radiusd "$WORK/Radiator 4.31/radiusd" radiator-yubikey_1.9.0_all.deb

    # No Radiator: a stop, without a terminal to ask on, and nothing installed;
    # then --check, and --yes.
    inst radiator-yubikey_1.9.0_all.deb
    apt_log
    inst --check
    inst --yes radiator-yubikey_1.9.0_all.deb
    apt_log

    # Radiator Software's packages, which put radiusd in /opt/radiator/radiator;
    # the Perl modules not installed yet.
    : >"$WORK/installed"; : >"$WORK/modules"
    printf 'radiator 4.31-1\nradiator-radius-utilxs 2.4-4\n' >>"$WORK/installed"
    fake_radiator "$WORK/root/opt/radiator/radiator"
    inst --check
    inst radiator-yubikey_1.9.0_all.deb
    apt_log
    inst --check
    # A client of one major version, as from PostgreSQL's own repository,
    # does for postgresql-client, which apt-get then leaves out.
    sed -i "s/^postgresql-client .*/postgresql-client-$PG_MAJOR 1.0/" "$WORK/installed"
    inst --check | grep -E '^(\$ |  [a-z]+ +postgresql|\[exit)'
    echo
    inst radiator-yubikey_1.9.0_all.deb | grep -E '^(\$ |\[exit)'
    echo
    apt_log
    sed -i "s/^postgresql-client-$PG_MAJOR .*/postgresql-client 1.0/" "$WORK/installed"
    # The same Radiator run by another Perl than the one apt-get installs
    # modules for: a note only while modules are missing.
    cp "$WORK/bin/perl" "$WORK/bin/other-perl"
    fake_radiator "$WORK/root/opt/radiator/radiator" "#!$WORK/bin/other-perl -w"
    inst --check
    sed -i '/^DBD::Pg$/d' "$WORK/modules"
    inst --check
    echo DBD::Pg >>"$WORK/modules"

    # A package of the same name that is not Radiator Software's, with no
    # radiusd.
    rm -rf "$WORK/root/opt/radiator"
    inst --check

    # Radiator's source in /opt/radiator/radiator: no user radiator and no
    # radiator.service at first.
    sed -i '/^radiator /d; /^radiator-radius-utilxs /d' "$WORK/installed"
    fake_radiator "$WORK/root/opt/radiator/radiator"
    inst --check
    echo radiator >"$WORK/users"
    mkdir -p "$WORK/root/etc/systemd/system"
    : >"$WORK/root/etc/systemd/system/radiator.service"
    inst --check
    rm -rf "$WORK/root/opt/radiator" "$WORK/root/etc"

    # After 'make install': radiusd in /usr/local/bin, the modules in Perl's @INC.
    mkdir -p "$WORK/root/usr/lib/systemd/system"
    : >"$WORK/root/usr/lib/systemd/system/radiator.service"
    fake_radiator "$WORK/root/usr/local/bin"
    inst --check
    rm -rf "$WORK/root/usr/local"

    # --radiusd: one that is not Radiator's, and one elsewhere.
    mkdir -p "$WORK/elsewhere"
    printf '#!/usr/bin/perl\n' >"$WORK/elsewhere/radiusd"
    inst --check --radiusd "$WORK/elsewhere/radiusd"
    fake_radiator "$WORK/elsewhere"
    inst --check --radiusd "$WORK/elsewhere/radiusd"

    # Units and scripts installed by hand, as the guide said before the
    # package: one enabled, one not, and a masked one, which is fine.
    mkdir -p "$WORK/root/etc/systemd/system/multi-user.target.wants" "$WORK/root/usr/local/sbin"
    : >"$WORK/root/etc/systemd/system/yubikey-anycast.service"
    ln -s ../yubikey-anycast.service "$WORK/root/etc/systemd/system/multi-user.target.wants/yubikey-anycast.service"
    : >"$WORK/root/etc/systemd/system/yubikey-partition.service"
    : >"$WORK/root/usr/local/sbin/yubikey-db.sh"
    : >"$WORK/root/usr/local/sbin/yubikey-partition.sh"
    inst --check --radiusd "$WORK/elsewhere/radiusd"
    rm "$WORK/root/etc/systemd/system/yubikey-partition.service"
    ln -s /dev/null "$WORK/root/etc/systemd/system/yubikey-partition.service"
    rm -r "$WORK/root/usr/local/sbin" "$WORK/root/etc/systemd/system/yubikey-anycast.service" \
        "$WORK/root/etc/systemd/system/multi-user.target.wants"
    inst --check --radiusd "$WORK/elsewhere/radiusd"

    # A git clone where the package would go.
    mkdir -p "$WORK/root/opt/radiator-yubikey/.git"
    inst --yes radiator-yubikey_1.9.0_all.deb
    apt_log
    rm -r "$WORK/root/opt/radiator-yubikey"

    # The newest package next to install.sh, by default. (This install.sh,
    # with no VERSION file next to it, doesn't know its version.)
    mkdir -p "$WORK/inst"
    cp "$ROOT/install.sh" "$WORK/inst/"
    fake_deb radiator-yubikey 1.9.0 "$WORK/inst/radiator-yubikey_1.9.0_all.deb"
    fake_deb radiator-yubikey 1.10.0 "$WORK/inst/radiator-yubikey_1.10.0_all.deb"
    INSTALL=$WORK/inst/install.sh inst --yes --radiusd "$WORK/elsewhere/radiusd"
    apt_log

    # The newest by version, not by file name: sort -V puts 1.13.0_all.deb
    # after 1.13.0.1_all.deb, and 1.14_all.deb after 1.14.1_all.deb.
    fake_deb radiator-yubikey 1.13.0 "$WORK/inst/radiator-yubikey_1.13.0_all.deb"
    fake_deb radiator-yubikey 1.13.0.1 "$WORK/inst/radiator-yubikey_1.13.0.1_all.deb"
    inst_newest
    fake_deb radiator-yubikey 1.14 "$WORK/inst/radiator-yubikey_1.14_all.deb"
    fake_deb radiator-yubikey 1.14.1 "$WORK/inst/radiator-yubikey_1.14.1_all.deb"
    inst_newest
}

# Run $WORK/inst/install.sh, which takes the newest package next to it, and
# record only the lines that name the package, and what apt-get was asked to
# do.
inst_newest() {
    INSTALL=$WORK/inst/install.sh inst --yes --radiusd "$WORK/elsewhere/radiusd" | grep -E '^(\$ |Package:|\[exit)'
    echo
    apt_log
}

# --------------------------------------------------------------------------
# yubikey-record.pl
# --------------------------------------------------------------------------

# Radiator's hook for its records, with a made-up request in place of
# Radiator's (tests/radiator/groups.sh and e2e.sh run it in Radiator). Each
# line must be JSON of 8000 bytes at most, with the fields in their order:
# check.py reads the lines with Python's own json, and shows them, or only
# their number.
scenario_records() {
    cat >"$WORK/hook.pl" <<'EOF'
use strict;
use warnings;
$SIG{__WARN__} = sub { print "WARNING: $_[0]" };
our ($hostname, $ACCEPT, $REJECT) = ('west', 0, 1);
sub Radius::Util::inet_ntop { $_[0] }
# A request: its attributes, in pairs, as Radiator keeps them.
package Request;
sub new { my ($class, %r) = @_; bless {Client => {Identifier => 'core'}, RecvFromAddress => '192.0.2.10', %r}, $class }
sub getOriginalUserName { $_[0]{OriginalUserName} }
sub get_attr {
    my ($self, $name) = @_;
    my @v = map { $_->[0] eq $name ? $_->[1] : () } @{$self->{Attributes}};
    return wantarray ? @v : $v[0];
}
package main;
# The hook, read and compiled as Radiator does.
my $code = do { local (@ARGV, $/) = shift; <> };
$code =~ s/\\(\d{3})/chr(oct($1))/ge;
my $hook = eval $code or die $@;
sub request {
    my ($user, @attrs) = @_;
    my @pairs = (['User-Name', $user]);
    while (my ($n, $v) = splice @attrs, 0, 2) { push @pairs, [$n, $v] }
    return Request->new(OriginalUserName => $user, Attributes => \@pairs);
}
my @from = ('Calling-Station-Id' => '192.0.2.50');
my @tacacs = ('YubiKey-Via' => 'tacacs', @from);
my %acct = (start => 'Start', stop => 'Stop', update => 'Alive');
sub login { my ($result, $reason, @r) = @_; print $hook->($result, $reason, request(@r), '0123abcd'), "\n" }
sub acct { my ($event, $user, @r) = @_; print $hook->(request($user, 'Acct-Status-Type' => $acct{$event} // $event, 'Acct-Session-Id' => 77, @r)), "\n" }
sub av { map { ('cisco-avpair' => $_) } @_ }

if ($ARGV[0] eq 'records') {
    login($ACCEPT, undef, 'alice', @from, 'User-Password' => 's3cr3t:vvccccbbcdef');
    login($REJECT, 'Bad static password', 'alice', @tacacs);
    login($REJECT, undef, 'alice');
    acct('start', 'alice', @tacacs, av('task_id=7', 'service=shell'));
    acct('stop', 'alice', @tacacs, av('task_id=8', 'cmd=show', 'cmd-arg=ip', 'cmd-arg=arp', 'cmd-arg=<cr>'));
    acct('stop', 'alice', @tacacs, av('task_id=9', 'cmd=show ip arp <cr>'));
    acct('update', 'alice', @tacacs, av('task_id=7', 'cmd='));
    acct('start', 'svc.backup', @from);
    # A session's time and bytes: under 4 GB, over it, none, and no numbers.
    acct('stop', 'svc.backup', @from, 'Acct-Session-Time' => 3725, 'Acct-Input-Octets' => 20000, 'Acct-Output-Octets' => 0);
    acct('update', 'svc.backup', @from, 'Acct-Session-Time' => 4294967295, 'Acct-Input-Octets' => 5, 'Acct-Input-Gigawords' => 2,
         'Acct-Output-Octets' => 4294967295, 'Acct-Output-Gigawords' => 1000000);
    acct('stop', 'svc.backup', @from, 'Acct-Session-Time' => '', 'Acct-Input-Octets' => '-1', 'Acct-Output-Gigawords' => 3);
    acct('Accounting-On', undef);
    # Quotes, a line break, UTF-8, and bytes that are no UTF-8; two names.
    login($REJECT, 'Bad Password', "j\xfcrg \"q\" \\\n{\"user\":\"root\"}", 'User-Name' => 'second');
    login($ACCEPT, '', "j\xc3\xbcrg");
    print $hook->(Request->new), "\n";
} elsif ($ARGV[0] eq 'long') {
    # One byte more than the longest line there is; then texts of every kind.
    my $line = length($hook->(request('a', @tacacs, 'Acct-Status-Type' => 'Stop', 'Acct-Session-Id' => 77, av('cmd=' . 'x' x 100)))) - 200;
    my $x = (7999 - $line) / 2;
    for my $n (int $x, int($x) + 1) { acct('stop', 'a', @tacacs, av('cmd=' . 'x' x $n)) }
    acct('stop', 'a', @tacacs, av('cmd=' . 'x' x 20_000));
    acct('stop', 'a', @tacacs, av('cmd=' . "\x01\xff\"\xc3\xbc" x 4_000));
    acct('stop', 'a' x 30_000, 'Calling-Station-Id' => "\x01" x 30_000, av('cmd=' . 'x' x 29_000));
} else {
    # Random bytes in every field.
    srand 1;
    my $r = sub { join '', map { chr int rand 256 } 1 .. rand shift };
    for (1 .. 3000) {
        my $long = rand() < 0.1 ? 9000 : 200;
        rand() < 0.5 ? login(int rand 2, $r->(100), $r->($long), 'Calling-Station-Id' => $r->(100))
                     : acct($r->(9), $r->(200), @tacacs, av(map { rand() < 0.5 ? 'cmd' . ('=', '-arg=')[rand 2] . $r->($long) : $r->(200) } 1 .. rand 20));
    }
}
EOF
    cat >"$WORK/check.py" <<'EOF'
import json, sys
order = ("time server type protocol event user reason command device device_group from session session_time bytes_in bytes_out avpairs cut").split()
show, n, longest = sys.argv[1], 0, 0
for line in sys.stdin.buffer.read().split(b"\n")[:-1]:
    d = json.loads(line.decode("utf-8", "strict"))
    if list(d) != [k for k in order if k in d] or len(line) > 7999:
        print("BAD", line)
    n, longest = n + 1, max(longest, len(line) + 1)
    if show == "lines":
        print(line.decode())
    elif show == "lengths":
        print(len(line) + 1, "bytes, cut:", d.get("cut"), "; avpairs:", "avpairs" in d, "; characters:",
              {k: len(d[k]) for k in ("user", "command", "from") if k in d})
if show == "count":
    print(n, "lines, the longest 7990 to 8000 bytes:", 7990 <= longest <= 8000)
EOF
    local part
    for part in 'records lines' 'long lengths' 'random count'; do
        printf '# %s\n' "${part% *}"
        perl "$WORK/hook.pl" "$ROOT/yubikey-record.pl" "${part% *}" | python3 "$WORK/check.py" "${part#* }" \
            | sed -E 's/"time":"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{6}Z"/"time":"<TIME>"/'
        echo
    done
}

# --------------------------------------------------------------------------
# yubikey-update
# --------------------------------------------------------------------------

# A stand-in GitHub, in $WORK/hub: a folder for each release, and the file
# latest, which names the newest. Each release is signed for real, with a key
# made here. The stand-in curl gives its files: 22, as curl does, for one that
# isn't there.
make_hub() {
    mkdir -p "$WORK/hub" "$WORK/bin"
    ssh-keygen -q -t ed25519 -N '' -C test -f "$WORK/key"
    ssh-keygen -q -t ed25519 -N '' -C other -f "$WORK/other-key"
    signers "$WORK/key" >"$WORK/release-signers"
    cat >"$WORK/bin/curl" <<'EOF'
#!/bin/bash
url=${!#} out=''
while [[ $# -gt 1 ]]; do [[ $1 == -o ]] && out=$2; shift; done
[[ -e $FAKE_DIR/hub/latest ]] || { echo "curl: (6) Could not resolve host: hub.example.com" >&2; exit 6; }
case $url in
    */releases/latest) printf '%s' "${url%/latest}/tag/v$(cat "$FAKE_DIR/hub/latest")" ;;
    */releases/download/v*)
        f=$FAKE_DIR/hub/${url#*/releases/download/v}
        [[ -f $f ]] || { echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; }
        cp "$f" "$out" ;;
esac
EOF
    chmod +x "$WORK/bin/curl"
}

# signers KEY...: release-signers with these keys.
signers() {
    local k
    echo "# The test's keys."
    for k in "$@"; do printf 'radiator-yubikey-release namespaces="radiator-yubikey-release" %s\n' "$(cut -d' ' -f1,2 "$k.pub")"; done
}

# sign FOLDER [KEY]: SHA256SUMS of the release in FOLDER, and its signature.
sign() {
    (cd "$1" && sha256sum radiator-yubikey_*_all.deb install.sh >SHA256SUMS && rm -f SHA256SUMS.sig)
    ssh-keygen -q -Y sign -f "${2:-$WORK/key}" -n radiator-yubikey-release "$1/SHA256SUMS" 2>/dev/null
}

# release VERSION: a release in the hub: a package with the scripts as they
# are, as VERSION, and a changelog of its own.
release() {
    local d=$WORK/pkg f
    rm -rf "$WORK/pkg"
    mkdir -p "$d/DEBIAN" "$d/opt/radiator-yubikey" "$WORK/hub/$1"
    for f in yubikey-update yubikey-turnkey yubikey-turnkey-setup.sh radiator-groups.example.conf radiator-yubikey.logrotate versions.env; do
        cp -p "$ROOT/$f" "$d/opt/radiator-yubikey/"
    done
    cp "$WORK/release-signers" "$d/opt/radiator-yubikey/"
    echo "$1" >"$d/opt/radiator-yubikey/VERSION"
    printf '# Changelog\n\n' >"$d/opt/radiator-yubikey/CHANGELOG.md"
    for f in 9.2.0 9.1.0 9.0.0; do
        newer_than "$f" "$1" || printf '## %s - 2030-01-01\n\nWhat %s is for.\n\n### Added\n\n- A detail of %s.\n\n' "$f" "$f" "$f" >>"$d/opt/radiator-yubikey/CHANGELOG.md"
    done
    printf 'Package: radiator-yubikey\nVersion: %s\nArchitecture: all\nMaintainer: Test <test@example.com>\nDescription: test\n' "$1" >"$d/DEBIAN/control"
    dpkg-deb --root-owner-group -b "$d" "$WORK/hub/$1/radiator-yubikey_$1_all.deb" >/dev/null
    cp "$ROOT/install.sh" "$WORK/hub/$1/"
    sign "$WORK/hub/$1"
}
newer_than() { dpkg --compare-versions "$1" gt "$2"; }

# up ARGS...: yubikey-update, as the version $WORK/here holds, with the
# stand-ins and no terminal.
up() {
    local out rc=0
    out=$(cd "$WORK" && env PATH="$WORK/bin:$PATH" FAKE_DIR="$WORK" CURL="$WORK/bin/curl" SSH="$WORK/bin/ssh" UPDATE_URL=https://hub.example.com \
              UPDATE_WAIT=3 APT_GET="${UP_APT_GET-$WORK/bin/apt-get}" DPKG_QUERY="$WORK/bin/dpkg-query" GETENT="$WORK/bin/getent" \
              APT_PERL="$WORK/bin/perl" SYSROOT="$WORK/root" RADIUSD_PATHS="$WORK/root/radiusd" \
              "${UP:-$WORK/here/yubikey-update}" "$@" </dev/null 2>&1) || rc=$?
    printf '$ yubikey-update%s\n%s%s[exit %d]\n\n' "${*:+ $*}" "$out" "${out:+$'\n'}" "$rc" | sed -e "s|$WORK|<WORK>|g" -e 's|/tmp/yubikey-update\.[A-Za-z0-9]*|<TMP>|g'
}

scenario_self_update() {
    local f
    make_install_fakes
    make_hub
    mkdir -p "$WORK/here"
    cp "$ROOT/yubikey-update" "$WORK/release-signers" "$WORK/here/"
    echo 9.0.0 >"$WORK/here/VERSION"
    up --version
    up --help
    up --bogus
    up --from
    up -p packages
    echo "# No package here; then GitHub doesn't answer."
    up --check
    echo 'radiator-yubikey 9.0.0' >>"$WORK/installed"
    up --check
    release 9.0.0
    echo 9.0.0 >"$WORK/hub/latest"
    up
    release 9.1.0
    release 9.2.0
    echo 9.2.0 >"$WORK/hub/latest"
    echo "# Two newer releases are out."
    up --check
    up
    UP_APT_GET='' up --yes
    apt_log
    echo "# A version that the changelog doesn't name: only the releases after it."
    echo 'radiator-yubikey 9.1.0.1' >>"$WORK/installed"
    up --check
    echo 'radiator-yubikey 9.0.0' >>"$WORK/installed"
    echo "# A server of a turn-key setup: --check only."
    mkdir -p "$WORK/root/etc/yubikey-turnkey"
    : >"$WORK/root/etc/yubikey-turnkey/server.env"
    up --check | tail -n 2
    up --yes
    rm -r "$WORK/root/etc/yubikey-turnkey"

    echo "# What must not be installed: signed by another key, signed for another"
    echo "# purpose, not signed, files that were changed, and an old release under a"
    echo "# new name."
    cp -R "$WORK/hub/9.2.0" "$WORK/good"
    sign "$WORK/hub/9.2.0" "$WORK/other-key"
    up --yes
    rm "$WORK/hub/9.2.0/SHA256SUMS.sig"
    ssh-keygen -q -Y sign -f "$WORK/key" -n another-release "$WORK/hub/9.2.0/SHA256SUMS" 2>/dev/null
    up --yes
    rm "$WORK/hub/9.2.0/SHA256SUMS.sig"
    up --yes
    for f in radiator-yubikey_9.2.0_all.deb install.sh SHA256SUMS; do
        cp "$WORK"/good/* "$WORK/hub/9.2.0/"
        echo '#' >>"$WORK/hub/9.2.0/$f"
        up --yes
    done
    cp "$WORK/hub/9.1.0/radiator-yubikey_9.1.0_all.deb" "$WORK/hub/9.2.0/radiator-yubikey_9.2.0_all.deb"
    cp "$WORK"/hub/9.1.0/SHA256SUMS* "$WORK/hub/9.2.0/"
    up --yes
    cp "$WORK"/good/* "$WORK/hub/9.2.0/"
    echo "# This copy has no key."
    echo "# none" >"$WORK/here/release-signers"
    up --yes
    apt_log
    cp "$WORK/release-signers" "$WORK/here/"

    echo "# From a folder; then from GitHub. Afterwards there is nothing newer."
    up --from "$WORK" --yes
    up --from "$WORK/hub/9.1.0" --yes
    apt_log
    up --yes | grep -vE '^  (ok|new)  '
    apt_log
    up --yes
    up --from "$WORK/hub/9.1.0" --yes
}

# The three servers, each a folder in $WORK/srv with what it says of itself.
# The stand-in ssh runs nothing: it knows yubikey-update's commands, and logs
# what would change a server.
make_servers() {
    local n
    for n in east1 east2 west; do
        mkdir -p "$WORK/srv/$n/turnkey"
        echo "$1" >"$WORK/srv/$n/version"; echo "$1" >"$WORK/srv/$n/finished"
        echo "0 $n: OK" >"$WORK/srv/$n/status"; echo "0 $n: OK - all 15 checks pass" >"$WORK/srv/$n/health"
        : >"$WORK/srv/$n/turnkey/radiator-yubikey_$1_all.deb"
    done
    : >"$WORK/srv/east1/primary"
    cat >"$WORK/bin/ssh" <<'EOF'
#!/bin/bash
while [[ $1 == -* ]]; do if [[ $1 == -o ]]; then shift 2; elif [[ $1 == -O ]]; then exit 0; else shift; fi; done
n=${1%%.*} n=${n#*@} d=$FAKE_DIR/srv/${n}
log() { echo "$n: $*" >>"$FAKE_DIR/ssh.log"; }
[[ -d $d && ! -e $d/off ]] || { echo "ssh: connect to host $1 port 22: Connection timed out" >&2; exit 255; }
case $2 in
    'id -u') echo 1000 ;;
    'sudo -n bash -c '*pg_is_in_recovery*)
        echo "host $n"; echo "version $(cat "$d/version")"
        [[ -e $d/primary ]] && echo "primary yes"
        echo "status $(cat "$d/status")"; echo "finished $(cat "$d/finished")"; echo "health $(cat "$d/health")" ;;
    'sudo -n bash -c '*'tar -C /root/turnkey'*)
        rm -f "$d"/turnkey/radiator-yubikey_*_all.deb
        tar -C "$d/turnkey" -xpf - && log "folder copied: $(cd "$d/turnkey" && ls radiator-yubikey_*) $(sed -n 's/^NAME=//p' "$d/turnkey/server.env")" ;;
    "sudo -n bash -c '/root/turnkey/setup.sh'")
        v=$(cd "$d/turnkey" && ls radiator-yubikey_*_all.deb) v=${v#radiator-yubikey_} v=${v%_all.deb}
        log "setup.sh of $v"
        echo "== packages"; echo "$v" >"$d/version"
        [[ ! -e $d/broken ]] || { echo "setup.sh: error: $(cat "$d/broken")"; exit 1; }
        echo "$v" >"$d/finished"; [[ ! -e $d/after ]] || cat "$d/after" >"$d/status"
        echo "$n is set up." ;;
    'sudo -n bash -c '*yubikey-backup.timer*) log "backup"; cat "$FAKE_DIR/backup" ;;
    *) echo "ssh: not in this test: $2" >&2; exit 99 ;;
esac
EOF
    chmod +x "$WORK/bin/ssh"
    echo "the newest backup is 0 min old" >"$WORK/backup"
    : >"$WORK/ssh.log"
}
ssh_log() { if [[ -s $WORK/ssh.log ]]; then sed 's/^/# /' "$WORK/ssh.log"; else echo "# the servers: nothing changed"; fi; echo; : >"$WORK/ssh.log"; }

scenario_self_update_cluster() {
    make_install_fakes
    make_hub
    release 9.0.0; release 9.1.0; release 9.2.0
    # The admins' folder, with what 9.0.0 made for the servers.
    mkdir -p "$WORK/site/packages"
    cp "$ROOT/site.example.toml" "$WORK/site/site.toml"
    cp "$TESTS_DIR/turnkey/backup.crt" "$WORK/site/"
    install -m 0600 "$TESTS_DIR/turnkey/example-secrets.toml" "$WORK/site/secrets.toml"
    fake_deb radiator 4.31-1 "$WORK/site/packages/radiator_4.31-1_all.deb"
    fake_deb radiator-radius-utilxs 2.4-4 "$WORK/site/packages/radiator-radius-utilxs_2.4-4_amd64.deb"
    cp "$WORK"/hub/9.0.0/{radiator-yubikey_9.0.0_all.deb,install.sh} "$WORK/site/packages/"
    cp -R "$WORK/hub/9.0.0" "$WORK/site/release-9.0.0"
    dpkg-deb -x "$WORK/hub/9.0.0/radiator-yubikey_9.0.0_all.deb" "$WORK/files"
    mv "$WORK/files/opt/radiator-yubikey" "$WORK/site/release-9.0.0/tools"
    ln -s release-9.0.0/tools "$WORK/site/tools"
    "$WORK/site/tools/yubikey-turnkey" -p "$WORK/site/packages" "$WORK/site/site.toml" >/dev/null 2>&1
    make_servers 9.0.0
    UP=$WORK/site/tools/yubikey-update

    echo 9.0.0 >"$WORK/hub/latest"
    up --cluster site/site.toml
    up --cluster site/none.toml
    up --cluster site/site.toml -p nowhere
    echo 9.1.0 >"$WORK/hub/latest"
    up --cluster site/site.toml --check
    up --cluster site/site.toml
    ssh_log
    echo "# A server that doesn't answer; one with a failure; one with a warning."
    : >"$WORK/srv/west/off"
    up --cluster site/site.toml --yes | tail -n 5
    rm "$WORK/srv/west/off"
    echo "2 west: CRITICAL - etcd: no quorum" >"$WORK/srv/west/status"
    up --cluster site/site.toml --yes | tail -n 5
    echo "1 west: WARNING - clock: not synchronized" >"$WORK/srv/west/status"
    up --cluster site/site.toml --yes | tail -n 5
    echo "0 west: OK" >"$WORK/srv/west/status"
    echo "# The backup fails."
    echo "the last backup failed" >"$WORK/backup"
    up --cluster site/site.toml --yes | tail -n 5
    echo "the newest backup is 0 min old" >"$WORK/backup"
    ssh_log

    echo "# setup.sh fails on the second server; repaired, it goes on from there."
    echo "no quorum" >"$WORK/srv/east2/broken"
    up --cluster site/site.toml --yes
    ssh_log
    readlink "$WORK/site/tools"
    rm "$WORK/srv/east2/broken"
    UP=$WORK/site/tools/yubikey-update
    up --cluster site/site.toml --yes
    ssh_log
    ls "$WORK/site" "$WORK/site/logs"
    echo

    echo "# The next release, with the primary on east2 now, ssh set for a server, a"
    echo "# change of site.toml that no folder has, and a server that isn't well after."
    echo 9.2.0 >"$WORK/hub/latest"
    mv "$WORK/srv/east1/primary" "$WORK/srv/east2/primary"
    sed -i -e 's/^#ssh = .*/ssh = "admin@east1"/' -e 's/^keep = 7 .*/keep = 9/' "$WORK/site/site.toml"
    echo "2 west: CRITICAL - Radiator: not listening" >"$WORK/srv/west/after"
    up --cluster site/site.toml --yes
    ssh_log
    echo "# Its first use, for servers of a version before it: no link tools, and the new"
    echo "# package unpacked in a folder of its own."
    rm -r "$WORK/srv" "$WORK/site/tools" "$WORK/site/release-9.2.0"
    make_servers 9.0.0
    dpkg-deb -x "$WORK/hub/9.2.0/radiator-yubikey_9.2.0_all.deb" "$WORK/new"
    UP=$WORK/new/opt/radiator-yubikey/yubikey-update
    up --cluster site/site.toml --yes | grep -E '^(==|  ok|The three|\[exit)'
    ssh_log
    readlink "$WORK/site/tools"
    echo "# A name that ssh could take for an option."
    sed -i 's/^ssh = .*/ssh = "-oProxyCommand=x"/' "$WORK/site/site.toml"
    up --cluster site/site.toml --check
}

# --------------------------------------------------------------------------
# yubikey-turnkey
# --------------------------------------------------------------------------

TURNKEY=$ROOT/yubikey-turnkey

# Run yubikey-turnkey in WORK, and record the command, its output and its
# exit code, with its version as <VERSION>: tk ARGS...
tk() {
    local out rc=0
    out=$(cd "$WORK" && "$TURNKEY" "$@" </dev/null 2>&1) || rc=$?
    printf '$ yubikey-turnkey %s\n%s%s[exit %d]\n\n' "$*" "$out" "${out:+$'\n'}" "$rc" | tk_version
}

# Only the version itself: not inside a longer number or address, such as the
# made-up subnet 10.2.0.0/22 when VERSION is 2.0.0.
tk_version() { V=$VERSION perl -pe 's/(?<![0-9.])\Q$ENV{V}\E(?![0-9]|\.[0-9])/<VERSION>/g'; }

# setup_sh ARG...: run east1's setup.sh (from yubikey-turnkey's output), and
# record the command, its output and its exit status.
setup_sh() {
    local out rc=0
    out=$("$WORK/out/east1/setup.sh" "$@" </dev/null 2>&1) || rc=$?
    printf '$ setup.sh %s\n%s%s[exit %d]\n\n' "$*" "$out" "${out:+$'\n'}" "$rc" | sed "s|$WORK/|<WORK>/|g"
}

# show FILE...: each file of WORK, with its mode.
show() {
    local f
    for f in "$@"; do
        printf -- '--- %s (%s)\n' "$f" "$(stat -c %a "$WORK/$f")"
        tk_version <"$WORK/$f"
        echo
    done
}

# tree DIR [DEPTH]: the files under WORK/DIR (DEPTH levels down), with their
# modes.
tree() {
    printf -- '--- the files in %s\n' "$1"
    (cd "$WORK/$1" && find . -mindepth 1 -maxdepth "${2:-99}" -printf '%m %P\n' | LC_ALL=C sort -k2)
    echo
}

# A valid site.toml, small: the base for the input checks.
mini_site() {
    cat <<'EOF'
[site]
name = "Mini"
[[server]]
name = "a"
fqdn = "a.example.com"
ipv4 = "192.0.2.1"
ipv6 = "2001:db8::1"
[[server.router]]
ipv4 = "192.0.2.254"
ipv6 = "2001:db8::fe"
asn = 64500
[[server]]
name = "b"
fqdn = "b.example.com"
ipv4 = "192.0.2.2"
ipv6 = "2001:db8::2"
[[server.router]]
ipv4 = "192.0.2.254"
ipv6 = "2001:db8::fe"
asn = 64500
[[server]]
name = "c"
fqdn = "c.example.com"
ipv4 = "198.51.100.3"
ipv6 = "2001:db8:1::3"
last_resort = true
[[server.router]]
ipv4 = "198.51.100.254"
ipv6 = "2001:db8:1::fe"
asn = 64500
[anycast]
ipv4 = "192.0.2.153"
ipv6 = "2001:db8:153::153"
asn = 65053
[admin]
logins = ["opsadmin"]
subnets = ["10.9.0.0/24"]
[[device]]
address = "10.1.0.1"
group = "core"
EOF
}

# bad DESCRIPTION SED-SCRIPT [MORE-TOML]: the small site.toml changed by
# SED-SCRIPT, with MORE-TOML at the end, and what yubikey-turnkey says.
bad() {
    printf '# %s\n' "$1"
    { mini_site | sed -e "$2"; printf '%s\n' "${3-}"; } >"$WORK/site.toml"
    tk site.toml
}

# secrets.toml.cms: secrets.toml, encrypted to the test's certificate, and
# each server's copy of it.
secrets_copy() {
    local f
    rm -f "$WORK/secrets.dec"
    BACKUP_STATE_DIR="$WORK/state" "$ROOT/yubikey-backup.sh" decrypt --key "$TESTS_DIR/turnkey/backup.key" \
        --passin pass:test-only "$WORK/out/secrets.toml.cms" "$WORK/secrets.dec" >/dev/null \
        && cmp -s "$WORK/secrets.dec" "$WORK/secrets.toml" && echo "secrets.toml.cms: secrets.toml, encrypted"
    for f in "$WORK"/out/*/files/var/backups/yubikey-turnkey-secrets.toml.cms; do
        cmp -s "$f" "$WORK/out/secrets.toml.cms" || echo "BAD: ${f#"$WORK/"} differs"
    done
    echo
}

# The example input, with fixed secrets (certificates for 100 years): the
# output, again (up to date), and changed.
scenario_turnkey() {
    cp "$ROOT/site.example.toml" "$WORK/site.toml"
    install -m 0600 "$TESTS_DIR/turnkey/example-secrets.toml" "$WORK/secrets.toml"
    tk -V
    tk
    tk site.toml
    cp "$TESTS_DIR/turnkey/backup.crt" "$WORK/backup.crt"
    tk site.toml
    secrets_copy
    tree out 2
    tree out/east1
    cmp -s "$TESTS_DIR/turnkey/example-secrets.toml" "$WORK/secrets.toml" && echo "secrets.toml: unchanged"
    cmp -s "$ROOT/yubikey-turnkey-setup.sh" "$WORK/out/east1/setup.sh" && echo "setup.sh: yubikey-turnkey-setup.sh"
    cmp -s "$WORK/out/east1/files/etc/radiator/pg-ca.crt" "$WORK/out/admin/ca.crt" && echo "the servers' CA is admin/ca.crt"
    openssl verify -CAfile "$WORK/out/admin/ca.crt" "$WORK"/out/*/files/etc/patroni/tls/server.crt | sed "s|$WORK/||"
    openssl x509 -noout -subject -ext subjectAltName -in "$WORK/out/west/files/etc/etcd/tls/server.crt"
    echo
    tk site.toml
    tk --check site.toml
    cmp -s "$WORK/out/secrets.toml.cms" "$WORK/out/east2/files/var/backups/yubikey-turnkey-secrets.toml.cms" \
        && echo "secrets.toml.cms: the same file, made once"
    # setup.sh --status: as root only (tests/radiator/turnkey.sh runs it on
    # servers), and alone.
    setup_sh --status
    setup_sh --status --check
    setup_sh --help
    # --alone: as root only, and with --yes at most (turnkey2.sh runs it).
    setup_sh --alone
    setup_sh --alone --check
    setup_sh --yes

    show out/east1/server.env out/east1/secrets.env out/east1/hosts out/east1/files.list \
         out/east1/db/anycast.csv out/east1/db/services out/east1/db/groups
    show out/west/server.env out/west/secrets.env
    diff "$WORK/out/east1/files.list" "$WORK/out/west/files.list"
    echo
    show out/east1/files/etc/default/etcd out/east1/files/etc/patroni/yubikey.yml \
         out/west/files/etc/frr/frr.conf out/west/files/etc/iptables/rules.v4 out/west/files/etc/iptables/rules.v6 \
         out/west/files/etc/radiator/dictionary.local \
         out/west/files/etc/radiator/clients.d/core.conf out/west/files/etc/radiator/clients.d/access.conf \
         out/west/files/etc/radiator/clients.d/catch-all.conf out/west/files/etc/radiator/anycast.conf \
         out/west/files/etc/radiator/partition.conf out/west/files/etc/radiator/backup.conf \
         out/west/files/var/lib/yubikey-anycast/key \
         out/west/files/var/lib/yubikey-anycast/tacacs out/west/files/var/lib/yubikey-anycast/counter \
         out/west/files/etc/sysctl.d/60-radiator-anycast.conf \
         out/west/files/etc/apt/apt.conf.d/52radiator-yubikey \
         out/{east1,east2,west}/files/etc/systemd/system/apt-daily-upgrade.timer.d/radiator-yubikey.conf \
         'out/west/files/etc/systemd/system/patroni@yubikey.service.d/restart.conf' \
         out/west/files/etc/radiator/health.conf \
         out/west/files/etc/systemd/system/yubikey-health.socket.d/radiator-yubikey.conf
    echo "--- radiator.conf against radiator-groups.example.conf"
    diff "$ROOT/radiator-groups.example.conf" "$WORK/out/west/files/etc/radiator/radiator.conf" | tk_version
    echo
    show out/admin/pg.env out/admin/pgpass out/runbook.md out/routers.md out/devices.md out/monitoring.md

    # West's second router shut down, and new servers in maintenance; then
    # back as before.
    cp "$WORK/out/west/files/etc/frr/frr.conf" "$WORK/frr.before"
    cp "$WORK/out/routers.md" "$WORK/routers.before"
    cp "$WORK/out/runbook.md" "$WORK/runbook.before"
    perl -0pi -e 's/^(name = "west-rtr2"\n)/$1shutdown = true\n/m; s/^(\[anycast\]\n)/$1start_in_maintenance = true\n/m' "$WORK/site.toml"
    tk site.toml
    diff "$WORK/frr.before" "$WORK/out/west/files/etc/frr/frr.conf"
    grep MAINTENANCE "$WORK/out/west/server.env"
    diff "$WORK/routers.before" "$WORK/out/routers.md"
    diff "$WORK/runbook.before" "$WORK/out/runbook.md"
    perl -0pi -e 's/^shutdown = true\n//m; s/^start_in_maintenance = true\n//m' "$WORK/site.toml"
    tk site.toml

    # West's second router without BFD; then back as before.
    cp "$WORK/out/west/files/etc/iptables/rules.v4" "$WORK/rules.before"
    perl -0pi -e 's/^(name = "west-rtr2"\n)/$1bfd = false\n/m' "$WORK/site.toml"
    tk site.toml
    diff "$WORK/frr.before" "$WORK/out/west/files/etc/frr/frr.conf"
    diff "$WORK/rules.before" "$WORK/out/west/files/etc/iptables/rules.v4"
    diff "$WORK/routers.before" "$WORK/out/routers.md"
    perl -0pi -e 's/^bfd = false\n//m' "$WORK/site.toml"
    tk site.toml

    # The records kept for 24 months; then back to 12, the package's own file.
    perl -0pi -e 's/^#(keep_months = )12\n/${1}24\n/m' "$WORK/site.toml"
    tk site.toml
    diff "$ROOT/radiator-yubikey.logrotate" "$WORK/out/west/files/etc/logrotate.d/radiator-yubikey"
    perl -0pi -e 's/^keep_months = 24\n/#keep_months = 12\n/m' "$WORK/site.toml"
    tk site.toml
    cmp "$ROOT/radiator-yubikey.logrotate" "$WORK/out/west/files/etc/logrotate.d/radiator-yubikey" \
        && printf 'logrotate.d/radiator-yubikey: the package'"'"'s own file\n\n'

    # A device removed and one added (a new secret), partition mode and the
    # firewall off, no catch-all: --check first, which changes nothing.
    perl -0pi -e 's/\[\[device\]\]\naddress = "10\.1\.0\.2"\n[^[]*//; s/^enabled = true/enabled = false/mg' "$WORK/site.toml"
    printf '\n[[device]]\naddress = "2001:db8:a::/48"\ngroup = "v6only"\n' >>"$WORK/site.toml"
    tk --check site.toml
    cmp -s "$TESTS_DIR/turnkey/example-secrets.toml" "$WORK/secrets.toml" && echo "secrets.toml: unchanged"
    tk site.toml
    grep -c '^\[device\.' "$WORK/secrets.toml"
    secrets_copy
    tk site.toml
    # (The new device's secret and key are new each time.)
    show out/west/files/etc/radiator/clients.d/core.conf out/west/files/etc/radiator/clients.d/v6only.conf \
         out/west/files/etc/iptables/rules.v4 out/west/files/etc/iptables/rules.v6 out/west/server.env \
        | sed -E '/^<Client 2001:db8:a::\/48>$/,/^<\/Client>$/s/^( +(Secret|TACACSPLUSKey) +)[A-Za-z0-9]{32}$/\1<NEW>/' 
    grep partition "$WORK/out/west/files.list"
    tree out/west
    # (The firewall is the admin's: the sheet has the monitoring hosts' rules.)
    show out/monitoring.md

    # Platforms of the site's own: the one in the example, without its #, and
    # one with no RADIUS reply; a device and the catch-all with them.
    cp "$WORK/site.toml" "$WORK/site.before"
    sed -i '/^#\[\[platform\]\]/,/^#"""$/s/^#//; s/^#*platform = "ios" .*/platform = "acme"/; s/^enabled = false/enabled = true/' "$WORK/site.toml"
    printf '\n[[platform]]\nname = "box"\ntacacs_rule = "permit service=box {priv-lvl=<level>}"\n' >>"$WORK/site.toml"
    tk site.toml
    show out/east1/db/groups out/west/files/etc/radiator/dictionary.local
    grep -c '^    NasType        acme$' "$WORK/out/west/files/etc/radiator/clients.d/core.conf" "$WORK/out/west/files/etc/radiator/clients.d/catch-all.conf" \
        | sed "s|$WORK/||"
    cp "$WORK/site.before" "$WORK/site.toml"
    tk site.toml

    # New certificates for the servers; the CA stays.
    tk --renew-certs site.toml
    cmp -s "$WORK/out/admin/ca.crt" "$WORK/out/west/files/etc/radiator/pg-ca.crt" && echo "the same CA"
    openssl verify -CAfile "$WORK/out/admin/ca.crt" "$WORK/out/west/files/etc/patroni/tls/server.crt" | sed "s|$WORK/||"

    # A new certificate for the backups: secrets.toml.cms is made again, for
    # it. Without [backup], the backups' files go.
    openssl req -x509 -newkey rsa:3072 -nodes -keyout "$WORK/new.key" -subj /CN=new -days 1 \
        -out "$WORK/backup.crt" 2>/dev/null
    tk site.toml
    rm -f "$WORK/secrets.dec"
    "$ROOT/yubikey-backup.sh" decrypt --key "$WORK/new.key" "$WORK/out/secrets.toml.cms" "$WORK/secrets.dec" >/dev/null \
        && cmp -s "$WORK/secrets.dec" "$WORK/secrets.toml" && echo "secrets.toml.cms: for the new certificate"
    cmp -s "$WORK/backup.crt" "$WORK/out/west/files/etc/radiator/backup.crt" && echo "backup.crt: the new one"
    perl -0pi -e 's/\n\[backup\]\n[^[]*/\n/' "$WORK/site.toml"
    tk site.toml
    grep -c backup "$WORK/out/west/files.list"
    grep BACKUP "$WORK/out/west/server.env"
    ls -A "$WORK/out"
    # Without [monitoring]: the health checks for the server itself only,
    # and no sheet.
    perl -0pi -e 's/\n\[monitoring\]\nhosts = [^\n]*\n#port[^\n]*\n//' "$WORK/site.toml"
    tk site.toml
    grep '^ALLOW=' "$WORK/out/west/files/etc/radiator/health.conf"
    show out/west/files/etc/systemd/system/yubikey-health.socket.d/radiator-yubikey.conf
    grep MONITORING "$WORK/out/west/server.env"
    ls -A "$WORK/out"

    # secrets.toml readable by others, or not TOML.
    chmod 0640 "$WORK/secrets.toml"
    tk site.toml
    chmod 0600 "$WORK/secrets.toml"
    echo 'x = ' >>"$WORK/secrets.toml"
    tk site.toml
}

# The input checks: every error at once, nothing written.
scenario_turnkey_errors() {
    printf 'not toml [\n' >"$WORK/site.toml"
    tk site.toml
    tk missing.toml
    tk --check --renew-certs site.toml
    : >"$WORK/site.toml"
    tk site.toml
    printf '# two servers\n'
    mini_site | awk '/^\[\[server\]\]$/ { n++ } /^\[anycast\]$/ { n = 0 } n != 3' >"$WORK/site.toml"
    tk site.toml
    bad "the same name, address and router twice; a router with two AS numbers" \
        's/^name = "b"/name = "a"/; s/^ipv4 = "192.0.2.2"/ipv4 = "192.0.2.1"/; 0,/^asn = 64500/s//asn = 64501/'
    bad "addresses that aren't, or can't be" \
        's/^ipv4 = "192.0.2.1"$/ipv4 = "192.0.2.300"/; s/^ipv6 = "2001:db8::2"/ipv6 = "192.0.2.9"/; s/^ipv4 = "198.51.100.3"/ipv4 = "127.0.0.1"/'
    bad "the anycast addresses a server's, the servers' AS a router's" \
        's/^ipv4 = "192.0.2.153"/ipv4 = "192.0.2.1"/; s/^asn = 65053/asn = 64500/'
    bad "the first server the last resort; two last resorts" 's/^fqdn = "a.example.com"/&\nlast_resort = true/'
    printf '# no router for a; three for c\n'
    mini_site | awk '/^\[\[server.router\]\]$/ && !done { done = 1; skip = 4 } skip { skip--; next } { print }' \
        | sed '/^\[anycast\]/i [[server.router]]\nipv4 = "198.51.100.252"\nipv6 = "2001:db8:1::fc"\nasn = 64500\n[[server.router]]\nipv4 = "198.51.100.253"\nipv6 = "2001:db8:1::fd"\nasn = 64500' \
        >"$WORK/site.toml"
    tk site.toml
    bad "names and settings" 's/^name = "c"/name = "C_1"/; s/^fqdn = "b.example.com"/fqdn = "b"/; s/^\[site\]/&\ncolour = "blue"/' \
        $'[cluster]\nwal_keep = "8 GB"\n[partition]\nenabled = "yes"'
    bad "a value where a table belongs" '1i cluster = 1'
    bad "maintenance and BFD settings" 's/^asn = 65053/&\nstart_in_maintenance = "yes"/; 0,/^asn = 64500/s//&\nshutdown = 1\nbfd = "no"/'
    bad "admins" 's/^logins = .*/logins = ["postgres", "ops-admin", "jane..doe", ".jane", "a", "a"]/; s|^subnets = .*|subnets = ["10.9.0.1/24", "0.0.0.0/0", "x"]|'
    bad "devices" 's/^group = "core"/group = "localhost"/' \
        $'[[device]]\naddress = "10.1.0.1"\ngroup = "core"\n[[device]]\naddress = "10.2.0.1/24"\ngroup = "unlisted"\n[[device]]\naddress = "127.0.0.1"\ngroup = "x"\n[[device]]\naddress = "::/0"\ngroup = "x"\n[[device]]\naddress = "10.3.0.0/16"\ngroup = "bad group"'
    bad "platforms" 's/^group = "core"/group = "core"\nplatform = "cisco"/' $'[catch_all]\nplatform = 3'
    bad "platforms of the site's own" 's/^group = "core"/group = "core"\nplatform = "acme2"/' "$(cat <<'EOF'
[[platform]]
name = "Acme"
[[platform]]
name = "ios"
radius_reply = "X"
[[platform]]
name = "unknown"
radius_reply = 'X="1\",Y="2"'
[[platform]]
name = "acme"
radius_reply = 'X="<name>"'
tacacs_rule = "permit .*"
roles = { admin = "super user", read-only = 1, noc = "x" }
[[platform]]
name = "acme"
tacacs_rule = "permit service=shell {a=b}"
roles = { admin = "x" }
[[platform]]
name = "box"
tacacs_rule = "permit service=box {role=<role>}"
dictionary = """
# a comment
VENDOR Box 32473   # another
VENDORATTR 32473 Box-Role 0x1 string
VALUE Box-Role Admin 1
ATTRIBUTE Box-Own 95170099 integer
include /etc/passwd
BEGIN-VENDOR Box
ATTRIBUTE Box-Role 1 string
VENDORATTR 32473 Box-Role
"""
[[platform]]
name = "box2"
radius_reply = 'X=",", Exec-Program="id"'
tacacs_rule = "permit service=box {role=<role>}"
colour = "blue"
[[platform]]
name = "box3"
radius_reply = 'X="é"'
[[platform]]
name = "box4"
radius_reply = 'X="\<level>0"'
EOF
)"
    x=$(printf 'x%.0s' {1..181})
    bad "a platform's texts one byte too long, and the longest" '' "$(cat <<EOF
[[platform]]
name = "box"
radius_reply = 'X=1, Y="<role><level>\"$x"'
tacacs_rule = "permit service=box {a=<role>xxxxxxx$x<level> b=1}"
[[platform]]
name = "box2"
radius_reply = 'X=1, Y="<role><level>\"${x%x}"'
tacacs_rule = "permit service=box2 {a=<role>xxxxxx$x<level> b=1}"
EOF
)"
    bad "a platform that isn't a table" '1i platform = 3'
    bad "roles" '' $'[[group]]\nname = "ops"\naccess = [ { devices = "core", role = "noc" }, { devices = "unlisted", role = "admin", level = 15 }, { devices = "*" } ]'
    # shellcheck disable=SC2016  # a sed address
    bad "no devices and no catch-all" '/^\[\[device\]\]/,$d' $'[catch_all]\nenabled = false'
    printf 'not a certificate\n' >"$WORK/text.crt"
    cat "$TESTS_DIR/turnkey/backup.crt" "$TESTS_DIR/turnkey/backup.key" >"$WORK/with-key.crt"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout /dev/null -subj /CN=ec \
        -days 1 -out "$WORK/ec.crt" 2>/dev/null
    openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -subj /CN=small -days 1 -out "$WORK/small.crt" 2>/dev/null
    cat "$TESTS_DIR/turnkey/backup.crt" "$TESTS_DIR/turnkey/backup.crt" >"$WORK/two.crt"
    bad "backups: no certificate, keep out of range, an unknown setting" '' $'[backup]\nkeep = 0\nretain = 7'
    bad "monitoring: hosts that aren't, a port of the stack, an unknown setting" '' \
        $'[monitoring]\nhosts = ["10.9.0.10", "0.0.0.0/0", "10.9.0.1/24", "x"]\nport = 5432\nsource = "10.9.0.1"'
    bad "logs: no whole number, an unknown setting" '' $'[logs]\nkeep_months = "12"\ndays = 7'
    bad "logs: too many months" '' $'[logs]\nkeep_months = 121'
    bad "monitoring: no hosts, a port below 1024" '' $'[monitoring]\nport = 80'
    for c in missing.crt text.crt with-key.crt ec.crt small.crt two.crt; do
        bad "backups: $c" '' $'[backup]\ncertificate = "'"$c"'"'
    done
    bad "groups" '' $'[[group]]\nname = "anycast-check"\n[[group]]\nname = "ops"\naccess = [ { devices = "core", level = 16 }, { devices = "nowhere", level = 1 }, { devices = "core", level = 1, rules = ["allow everything", "permit cmd=\\"x\\"", "permit cmd=show \\\\"] } ]\n[[group]]\nname = "ops"'
    bad "a group's RADIUS replies, as access set refuses them" '' "$(cat <<'EOF'
[[group]]
name = "ops"
access = [ { devices = "core", level = 1, reply = 'Exec-Program="id"' }, { devices = "unlisted", level = 1, reply = 'X="1\"' }, { devices = "*", level = 1, reply = "not an attribute" } ]
EOF
)"
    ls "$WORK"
}

# [syslog]: the example's own lines, without their #: rsyslog's file, and the
# setting for setup.sh and the health checks. Then the other methods, text
# that could end a string in rsyslog's file, and the input checks.
# (tests/radiator/syslog.sh runs rsyslog with these files.)
scenario_turnkey_syslog() {
    local conf=etc/rsyslog.d/60-radiator-yubikey.conf old e
    install -m 0600 "$TESTS_DIR/turnkey/example-secrets.toml" "$WORK/secrets.toml"
    cp "$TESTS_DIR/turnkey/backup.crt" "$WORK/backup.crt"
    cp "$TESTS_DIR/turnkey/backup.crt" "$WORK/syslog-ca.crt"
    cp "$ROOT/site.example.toml" "$WORK/site.toml"
    tk site.toml >/dev/null
    grep -c syslog "$WORK/out/east1/files.list"
    grep -rh '^SYSLOG=' "$WORK/out/east1"
    sed -i '/^#\[syslog\]/,/^#logins = true/{s/^#\([^ ]\)/\1/; /^framing = /d}' "$WORK/site.toml"
    sed -n '/^\[syslog\]/,/^logins = true/p' "$WORK/site.toml" | grep -v '^#'
    tk site.toml
    show out/east1/files/$conf out/east1/files/etc/logrotate.d/radiator-yubikey-syslog
    grep syslog "$WORK/out/east1/files.list"
    grep -rh '^SYSLOG=' "$WORK/out/east1"
    cmp -s "$WORK/syslog-ca.crt" "$WORK/out/west/files/etc/rsyslog.d/radiator-yubikey/ca.crt" && echo "ca.crt: the file that ca names"
    cmp -s "$WORK"/out/west/files/etc/{etcd/tls,rsyslog.d/radiator-yubikey}/server.key && echo "server.key: the server's own"
    cmp -s "$WORK/out/west/files/$conf" "$WORK/out/east1/files/$conf" && echo "the same file on each server"
    echo

    # The other methods, each against the one before. (The server's name goes
    # in lower case.)
    for e in '/^ca = /d; s/^server = .*/server = "Syslog.Example.COM"/' 's/^protocol = .*/protocol = "tls"\nca = "syslog-ca.crt"/' \
             's/^protocol = .*/protocol = "tcp"\nframing = "octet-count"/; /^ca = /d' \
             's/^protocol = .*/protocol = "udp"/; /^framing = /d; s/^server = .*/server = "2001:DB8::514"/' \
             '/^\[\[syslog\.quiet\]\]/,/^logins = true/d'; do
        old=$(cat "$WORK/out/east1/files/$conf")
        sed -i "$e" "$WORK/site.toml"
        printf '# %s\n' "$(grep '^protocol = ' "$WORK/site.toml")"
        tk site.toml
        diff <(echo "$old") "$WORK/out/east1/files/$conf"
        grep '^SYSLOG=' "$WORK/out/east1/server.env"
        echo
    done

    # Text that could end a string, start a variable or an escape, or look
    # like a pattern.
    cat >>"$WORK/site.toml" <<'EOF'
[[syslog.quiet]]
account = '"; stop } # \$!r $/x %msg%'
from = ["2001:DB8:0::50"]
commands = ['show "a" \n \\ .* [a-z]', "it's $x", 'show * brief', 'a" or 1 == 1 or "$!r *']
EOF
    tk site.toml
    grep -n -A3 -e ' & \$/yubikey_left_1;' -e '^  if \$\.ok' "$WORK/out/east1/files/$conf"
    echo

    bad "syslog: nothing but the table" '' '[syslog]'
    bad "syslog: an unknown protocol, port and framing" '' \
        $'[syslog]\nserver = "syslog_1"\nport = 0\nprotocol = "http"\nframing = "crlf"\nhost = "x"\n[syslog.ports]\nlogins = 65536\nmail = 25'
    bad "syslog: tls without ca" '' $'[syslog]\nserver = "192.0.2.300"\nport = 514\nprotocol = "tls"'
    bad "syslog: framing for relp" '' $'[syslog]\nserver = "192.0.2.5"\nport = 514\nprotocol = "relp"\nframing = "newline"'
    bad "syslog: udp with ca and framing" '' \
        $'[syslog]\nserver = "192.0.2.5"\nport = 514\nprotocol = "udp"\nca = "syslog-ca.crt"\nframing = "newline"'
    bad "syslog: an address with ca" '' $'[syslog]\nserver = "192.0.2.5"\nport = 514\nprotocol = "relp"\nca = "syslog-ca.crt"'
    bad "syslog: a line break in the server's name" '' $'[syslog]\nserver = "syslog.example.com\\n"\nport = 514\nprotocol = "tcp"'
    bad "syslog: an address with a zone" '' $'[syslog]\nserver = "2001:db8::1%a b"\nport = 514\nprotocol = "tcp"
[[syslog.quiet]]\naccount = "svc.a"\nfrom = ["2001:db8::1%x"]\nlogins = true'
    printf 'not a certificate\n' >"$WORK/text.crt"
    cat "$TESTS_DIR/turnkey/backup.crt" "$TESTS_DIR/turnkey/backup.key" >"$WORK/with-key.crt"
    for e in missing.crt text.crt with-key.crt; do
        bad "syslog: $e" '' $'[syslog]\nserver = "syslog.example.com"\nport = 6514\nprotocol = "tls"\nca = "'"$e"'"'
    done
    bad "syslog: what not to send" '' $'[syslog]\nserver = "syslog.example.com"\nport = 514\nprotocol = "tcp"
[[syslog.quiet]]
[[syslog.quiet]]\naccount = "a\\u0007"\nfrom = []\ncommands = "show ip arp"\nlogins = 1
[[syslog.quiet]]\naccount = "svc.a"\nfrom = ["192.0.2.0/24", "x"]\ncommands = ["show*", "*", "", "show \\n", " show", "show *"]
[[syslog.quiet]]\naccount = "svc.b"\nfrom = ["192.0.2.9"]\nlogins = false\nuser = "x"'
    bad "syslog: quiet is no list" '' $'[syslog]\nserver = "syslog.example.com"\nport = 514\nprotocol = "tcp"\nquiet = 1\nports = 2'
}

# Secrets made from nothing: their forms, the certificates, and changes by
# hand.
scenario_turnkey_secrets() {
    mini_site >"$WORK/site.toml"
    tk --check site.toml
    tk site.toml | sed -E 's/(secrets\.toml: [0-9]+ new): .*/\1: .../'
    stat -c '%a %n' "$WORK/secrets.toml"
    python3 - "$WORK/secrets.toml" <<'EOF'
import base64, hashlib, hmac, re, sys, tomllib
s = tomllib.load(open(sys.argv[1], "rb"))
def ok(what, cond):
    print(("ok  " if cond else "BAD ") + what)
pw = re.compile(r"^[A-Za-z0-9]{32}$")
ok("cluster passwords: 32 letters and digits", all(pw.match(s["cluster"][k]) for k in ("radiator", "patroni_api", "replication", "rewind")))
ok("all different", len({s["cluster"][k] for k in ("radiator", "patroni_api", "replication", "rewind")}) == 4)
def scram(v, p):
    m = re.match(r"^SCRAM-SHA-256\$4096:([^$]+)\$([^:]+):(.+)$", v)
    salted = hashlib.pbkdf2_hmac("sha256", p.encode(), base64.b64decode(m[1]), 4096)
    ck = hmac.new(salted, b"Client Key", "sha256").digest()
    return base64.b64decode(m[2]) == hashlib.sha256(ck).digest() and \
        base64.b64decode(m[3]) == hmac.new(salted, b"Server Key", "sha256").digest()
ok("radiator's SCRAM verifier matches its password", scram(s["cluster"]["radiator_scram"], s["cluster"]["radiator"]))
ok("opsadmin's too", scram(s["admin"]["opsadmin"]["scram"], s["admin"]["opsadmin"]["password"]))
for n in ("a", "b", "c"):
    k = s["anycast"][n]
    ok(f"anycast key of {n}", re.match(r"^vv[cbdefghijklnrtuv]{10}$", k["public_id"]) and re.match(r"^[0-9a-f]{12}$", k["private_id"])
       and re.match(r"^[0-9a-f]{32}$", k["aes_key"]) and re.match(r"^[A-Za-z0-9]{20}$", k["pin"]) and pw.match(k["tacacs_password"])
       and isinstance(k["made"], int))
ok("device, localhost and catch-all secrets", all(pw.match(v) for d in (s["device"]["10.1.0.1"], s["localhost"], s["catch_all"]) for v in d.values()))
ok("certificates: the SAN of each", [s["pki"][n]["san"] for n in ("a", "b", "c")] ==
   ["DNS:a.example.com,IP:192.0.2.1", "DNS:b.example.com,IP:192.0.2.2", "DNS:c.example.com,IP:198.51.100.3"])
EOF
    for n in a b c; do
        openssl verify -CAfile "$WORK/out/admin/ca.crt" "$WORK/out/$n/files/etc/etcd/tls/server.crt" | sed "s|$WORK/||"
    done
    openssl x509 -noout -subject -ext subjectAltName,keyUsage,extendedKeyUsage -in "$WORK/out/c/files/etc/patroni/tls/server.crt"
    openssl x509 -noout -subject -ext basicConstraints,keyUsage -in "$WORK/out/admin/ca.crt"
    echo "server certificate: $(( ($(date -d "$(openssl x509 -noout -enddate -in "$WORK/out/a/files/etc/etcd/tls/server.crt" | cut -d= -f2)" +%s) - $(date +%s) + 43200) / 86400 )) days"
    echo "CA certificate: $(( ($(date -d "$(openssl x509 -noout -enddate -in "$WORK/out/admin/ca.crt" | cut -d= -f2)" +%s) - $(date +%s) + 43200) / 86400 )) days"
    openssl pkey -in "$WORK/out/a/files/etc/etcd/tls/server.key" -noout -text | head -1

    # By hand: a device's existing secret; a bad one; an admin's password (a
    # new verifier follows); a server's new address (a new certificate).
    sed -i '/^\[device\."10\.1\.0\.1"\]/,/^$/s/^secret = .*/secret = "Old-Device-Secret!"/' "$WORK/secrets.toml"
    tk site.toml
    grep -h 'Secret ' "$WORK/out/a/files/etc/radiator/clients.d/core.conf"
    grep -c 'Old-Device-Secret!' "$WORK/out/devices.md"
    sed -i 's/^secret = "Old-Device-Secret!"/secret = "has space"/' "$WORK/secrets.toml"
    tk site.toml
    sed -i 's/^secret = "has space"/secret = "Old-Device-Secret!"/' "$WORK/secrets.toml"
    # A device gone from site.toml: its secret and key stay, checked as a
    # listed device's are; its other values (a decimal, a list, a date) go.
    cp "$WORK/secrets.toml" "$WORK/before.toml"
    printf '\n[device."10.9.0.1"]\nsecret = "Gone-Device-Secret1"\ntacacs_key = "Gone-Device-Key-01"\nport = 1.5\nhosts = ["x"]\nsince = 2026-12-08\n' \
        >>"$WORK/secrets.toml"
    tk site.toml
    sed -n '/^\[device\."10\.9\.0\.1"\]/,/^$/p' "$WORK/secrets.toml"
    sed -i '/^\[device\."10\.9\.0\.1"\]/,/^$/s/^secret = .*/secret = 1.5/' "$WORK/secrets.toml"
    tk site.toml
    # A value in place of a table (a device's too, listed or not): an error
    # that names it, and nothing written.
    local e sums
    sums=$(cd "$WORK" && find out -type f -exec md5sum {} + | sort)
    for e in 's/^\[cluster\]\n[^[]*//m; s/\n\[/\ncluster = 5\n\n[/' \
             's/^\[anycast\.[^\n]*\n[^[]*//mg; s/\n\[/\nanycast = ["q"]\n\n[/' \
             's/\n\[device\.[^\n]*\n[^[]*//; s/\n\[/\ndevice = 5\n\n[/' \
             's/^\[device\."10\.1\.0\.1"\]\n[^[]*/[device]\n"10.1.0.1" = 5\n\n/m' \
             's/\z/\n[device]\n"10.9.0.2" = 5\n/'; do
        cp "$WORK/before.toml" "$WORK/secrets.toml"
        perl -0pi -e "$e" "$WORK/secrets.toml"
        tk site.toml
    done
    [[ $(cd "$WORK" && find out -type f -exec md5sum {} + | sort) == "$sums" ]] && echo "out/: unchanged"
    cp "$WORK/before.toml" "$WORK/secrets.toml"
    old=$(sed -n '/^\[admin\.opsadmin\]/,/^$/s/^scram = //p' "$WORK/secrets.toml")
    sed -i '/^\[admin\.opsadmin\]/,/^$/s/^password = .*/password = "MyOwnAdminPassword2026"/' "$WORK/secrets.toml"
    tk site.toml
    new=$(sed -n '/^\[admin\.opsadmin\]/,/^$/s/^scram = //p' "$WORK/secrets.toml")
    [[ $old != "$new" ]] && echo "a new SCRAM verifier"
    grep -c MyOwnAdminPassword2026 "$WORK/out/admin/pgpass"
    sed -i 's/^ipv4 = "198.51.100.3"/ipv4 = "198.51.100.4"/' "$WORK/site.toml"
    tk site.toml
    openssl x509 -noout -ext subjectAltName -in "$WORK/out/c/files/etc/etcd/tls/server.crt"
    # c replaced by d: its keys and certificate go; d's are made.
    sed -i 's/^name = "c"/name = "d"/; s/^fqdn = "c.example.com"/fqdn = "d.example.com"/' "$WORK/site.toml"
    tk site.toml
    grep -c '^\[anycast\.c\]\|^\[pki\.c\]' "$WORK/secrets.toml"
    grep -c '^\[anycast\.d\]\|^\[pki\.d\]' "$WORK/secrets.toml"
    grep -o 'anycast-[a-z]*' "$WORK/out/a/db/anycast.csv" | paste -sd' '

    # --packages: Radiator's, and radiator-yubikey's with install.sh.
    mkdir "$WORK/pkgs"
    : >"$WORK/pkgs/radiator_4.31-1_all.deb"
    : >"$WORK/pkgs/radiator-radius-utilxs_2.4-4.resolute_amd64.deb"
    tk -p pkgs site.toml
    : >"$WORK/pkgs/radiator-yubikey_${VERSION}_all.deb"
    printf '#!/bin/bash\n' >"$WORK/pkgs/install.sh"
    tk -p pkgs site.toml
    (cd "$WORK/out/b" && find . -maxdepth 1 -type f -printf '%m %P\n' | LC_ALL=C sort -k2) | tk_version
    # Without them again: the copies go (they were the generator's).
    tk site.toml
    ls "$WORK/out/b"
}

# changed_secrets OLD NEW: the values that differ between two secrets.toml.
changed_secrets() {
    python3 - "$1" "$2" <<'EOF'
import sys, tomllib
def flat(d, path=()):
    for k, v in d.items():
        if isinstance(v, dict):
            yield from flat(v, path + (k,))
        else:
            yield ".".join(path + (k,)), v
a, b = (dict(flat(tomllib.load(open(f, "rb")))) for f in sys.argv[1:3])
print("changed: " + (" ".join(k for k in sorted(set(a) | set(b)) if a.get(k) != b.get(k)) or "nothing"))
EOF
}

# --rotate: new values for what it names, and nothing else, and what to do
# next. From a secrets.toml of 1.11.0, without the SCRAM verifiers of
# replicator's and rewinder's passwords: the first run makes them.
scenario_turnkey_rotate() {
    cp "$ROOT/site.example.toml" "$WORK/site.toml"
    cp "$TESTS_DIR/turnkey/backup.crt" "$WORK/backup.crt"
    tk --rotate radiator site.toml
    grep -v '^\(replication\|rewind\)_scram = ' "$TESTS_DIR/turnkey/example-secrets.toml" >"$WORK/secrets.toml"
    chmod 600 "$WORK/secrets.toml"
    tk site.toml
    changed_secrets "$TESTS_DIR/turnkey/example-secrets.toml" "$WORK/secrets.toml"
    grep -c '^RE\(PLICATION\|WIND\)_\(PASSWORD\|SCRAM\)=' "$WORK/out/west/secrets.env"
    local what sums
    for what in radiator patroni admins admin:opsadmin localhost catch-all devices device:10.2.0.0/22 \
                "device:10.1.0.1,localhost --rotate radiator"; do
        cp "$WORK/secrets.toml" "$WORK/before.toml"
        sums=$(cd "$WORK" && find out -type f -exec md5sum {} + | sort -k2)
        # shellcheck disable=SC2086  # the second --rotate
        tk --rotate $what site.toml
        changed_secrets "$WORK/before.toml" "$WORK/secrets.toml"
        # The files that change on the servers, by name, as more than ten
        # files written show only their count.
        if [[ $what == localhost ]]; then
            diff <(echo "$sums") <(cd "$WORK" && find out -type f -exec md5sum {} + | sort -k2) \
                | sed -n 's,^> [0-9a-f]*  \(out/[a-z0-9]*/files/.*\),changed: \1,p'
        fi
    done
    # The new password is in admin/pgpass, and its verifier in secrets.env.
    grep -c "$(sed -n '/^\[admin\.opsadmin\]/,/^$/s/^password = "\(.*\)"/\1/p' "$WORK/secrets.toml")" "$WORK/out/admin/pgpass"
    grep -c "$(sed -n '/^\[admin\.opsadmin\]/,/^$/s/^scram = "\(.*\)"/\1/p' "$WORK/secrets.toml")" "$WORK/out/east2/secrets.env"
    # Another admin, whose login has a dot.
    sed -i 's/^logins = .*/logins = ["opsadmin", "jane.doe"]/' "$WORK/site.toml"
    cp "$WORK/secrets.toml" "$WORK/before.toml"
    tk site.toml
    changed_secrets "$WORK/before.toml" "$WORK/secrets.toml"
    tk --rotate admin:jane.doe site.toml
    grep -c '^ADMIN_SCRAM_jane\.doe="SCRAM-SHA-256' "$WORK/out/east2/secrets.env"
    grep '^ADMINS=' "$WORK/out/east2/server.env"
    cut -d: -f1-4 "$WORK/out/admin/pgpass"
    grep -c ' yubikey     jane\.doe .* scram-sha-256$' "$WORK/out/east2/files/etc/patroni/yubikey.yml"
    cp "$WORK/secrets.toml" "$WORK/before.toml"
    tk --rotate nothing site.toml
    tk --rotate admin:nobody site.toml
    tk --rotate device:10.9.9.9 site.toml
    tk --rotate device:10.2.0.1/22 site.toml
    tk --rotate , site.toml
    tk --check --rotate radiator site.toml
    perl -0pi -e 's/(\[catch_all\]\nenabled = )true/${1}false/' "$WORK/site.toml"
    tk --rotate catch-all site.toml
    changed_secrets "$WORK/before.toml" "$WORK/secrets.toml"
}

# --------------------------------------------------------------------------
# yubikey-backup.sh
# --------------------------------------------------------------------------

BACKUP=$ROOT/yubikey-backup.sh

# Run yubikey-backup.sh with the settings backup.conf, its state in state/,
# and no standard input, and record it: bk ARGS... (The sizes of the files
# vary a little.) The waits are short: none before a run's second try, and
# 2 s at most for a lock (10 s each for real use).
bk() {
    local out rc=0
    out=$(cd "$WORK" && BACKUP_STATE_DIR="$WORK/state" BACKUP_GROUP='' BACKUP_RETRY_WAIT=0 BACKUP_LOCK_WAIT="${BACKUP_LOCK_WAIT:-2}" \
          "$BACKUP" -c backup.conf "$@" </dev/null 2>&1) || rc=$?
    printf '$ yubikey-backup.sh %s\n%s%s[exit %d]\n\n' "$*" "$out" "${out:+$'\n'}" "$rc" | sed -E 's/\b[0-9]+ KB\b/<N> KB/g'
}

# The test's key pair: the certificate, and its key (passphrase test-only).
backup_keys() {
    cp "$TESTS_DIR/turnkey/backup.crt" "$WORK/backup.crt"
    install -m 0600 "$TESTS_DIR/turnkey/backup.key" "$WORK/backup.key"
}

# backup_conf KEEP [DATABASE]: the settings.
backup_conf() {
    printf 'CERT=%s/backup.crt\nKEEP=%s\nDIR=%s/bk\nDATABASE=%s\n' "$WORK" "$1" "$WORK" "${2:-$PGDB}" >"$WORK/backup.conf"
}

# Its settings, status and decrypt, without a database.
scenario_backup() {
    backup_keys
    mkdir "$WORK/bk" "$WORK/state"
    bk -V
    bk
    bk frobnicate
    bk status
    for bad in 'KEEP=0' 'KEEP=367' 'KEEP=seven' 'DIR=backups' 'DATABASE=my-db' 'COLOR=blue' 'nonsense'; do
        backup_conf 3 yubikey
        printf '%s\n' "$bad" >>"$WORK/backup.conf"
        bk status
    done
    backup_conf 3 yubikey
    bk status extra
    bk status
    # The backups' times: the newest 2 hours old, then 30.
    touch -d '-2 hours' "$WORK/bk/yubikey-db.cms.0"
    touch -d '-1 day' "$WORK/bk/yubikey-db.cms.1"
    touch -d '-2 days' "$WORK/bk/yubikey-db.cms.2"
    touch "$WORK/bk/yubikey-db.cms.new" "$WORK/bk/yubikey-db.cms.x"
    bk status
    touch -d '-30 hours' "$WORK/bk/yubikey-db.cms.0"
    bk status
    # The last run failed.
    printf 'time=%s\nresult=failed\ntext=pg_dump: error: connection failed\n' "$(date -d '-1 hour' +%s)" >"$WORK/state/last"
    bk status
    # A certificate that isn't one.
    echo 'not a certificate' >"$WORK/bad.crt"
    sed -i "s|^CERT=.*|CERT=$WORK/bad.crt|" "$WORK/backup.conf"
    bk status
    bk run
    sed -i "s|^CERT=.*|CERT=$WORK/missing.crt|" "$WORK/backup.conf"
    bk run
    backup_conf 3 yubikey
    sed -i "s|^DIR=.*|DIR=$WORK/nowhere|" "$WORK/backup.conf"
    bk run

    # decrypt: only a whole file, unchanged, with the right key and passphrase.
    printf 'line one\nline two\n' >"$WORK/plain.txt"
    openssl cms -encrypt -binary -aes-256-gcm -recip "$WORK/backup.crt" -keyopt rsa_padding_mode:oaep \
        -keyopt rsa_oaep_md:sha256 -outform DER -in "$WORK/plain.txt" -out "$WORK/plain.cms"
    bk decrypt plain.cms out.txt
    bk decrypt --key backup.key plain.cms
    bk decrypt --key backup.key --yes plain.cms out.txt
    bk decrypt --key backup.key --passin pass:test-only plain.cms out.txt
    stat -c '%a %n' "$WORK/out.txt"
    cmp "$WORK/plain.txt" "$WORK/out.txt" && echo "out.txt: as encrypted"
    bk decrypt --key backup.key --passin pass:test-only plain.cms out.txt
    bk decrypt --key backup.key --passin pass:wrong plain.cms out2.txt
    bk decrypt --key nokey --passin pass:test-only plain.cms out2.txt
    bk decrypt --key backup.key --passin pass:test-only plain.txt out2.txt
    bk decrypt --key backup.key --passin pass:test-only plain.cms nodir/out2.txt
    # A changed byte, and a file cut short: openssl writes what it decrypted,
    # but nothing stays.
    cp "$WORK/plain.cms" "$WORK/changed.cms"
    printf '\x01' | dd of="$WORK/changed.cms" bs=1 seek=$(( $(stat -c %s "$WORK/plain.cms") - 30 )) conv=notrunc 2>/dev/null
    bk decrypt --key backup.key --passin pass:test-only changed.cms out2.txt
    head -c $(( $(stat -c %s "$WORK/plain.cms") - 10 )) "$WORK/plain.cms" >"$WORK/short.cms"
    bk decrypt --key backup.key --passin pass:test-only short.cms out2.txt
    ls "$WORK"
}

# The start of the pg_backup scenarios: the test's key pair, and a database
# with users, an anycast check's key, a service account, and a group with a
# member, access and a rule.
pg_backup_setup() {
    backup_keys
    mkdir "$WORK/bk" "$WORK/state"
    run -b pg -d "$PGDB" init-pg >/dev/null
    csv example.csv <"$ROOT/users.example.csv"
    run -b pg -d "$PGDB" import example.csv >/dev/null
    run_lines 'anycast-a,vvcccccccccb,0a0b0c0d0e01,00112233445566778899aabbccddeeff,checkpin1,1' -- -b pg -d "$PGDB" import - >/dev/null
    run_lines 'svc-password-1' -- -b pg -d "$PGDB" service add svc.backup >/dev/null
    run -b pg -d "$PGDB" group add netadmins >/dev/null
    run -b pg -d "$PGDB" member add netadmins test.user svc.backup >/dev/null
    run -b pg -d "$PGDB" access set netadmins core 15 >/dev/null
    run -b pg -d "$PGDB" rule add netadmins core 'permit service=shell cmd=show' >/dev/null
}

# Backups of a database, and restores.
scenario_pg_backup() {
    pg_backup_setup

    # Four runs keep three; then two.
    backup_conf 3
    bk status
    for _ in 1 2 3 4; do bk run; done
    (cd "$WORK/bk" && find . -type f -printf '%m %P\n' | LC_ALL=C sort -k2)
    bk status
    backup_conf 2
    bk run
    (cd "$WORK/bk" && find . -type f -printf '%m %P\n' | LC_ALL=C sort -k2)
    cat "$WORK/state/last" | sed -E 's/^time=[0-9]+$/time=<TIME>/'
    echo

    # check: anywhere, with the key; it changes nothing.
    bk check bk/yubikey-db.cms.0
    bk check --key backup.key --passin pass:test-only bk/yubikey-db.cms.0
    bk check --key backup.key --passin pass:test-only bk/yubikey-db.cms.0 bk/yubikey-db.cms.1
    pg_dump -Fc -d postgres >"$WORK/other.dump"
    bk check other.dump
    bk check backup.conf

    # After the backup: a login (counters forward), the anycast check's
    # renewed key, a disabled YubiKey, a new one, a group deleted and one
    # added, a service account's new password.
    pgq "$PGDB" "UPDATE yubikeys SET counter = 9, low = 1 WHERE username = 'test.user'"
    pgq "$PGDB" "SELECT anycast_renew('vvcccccccccb', '0a0b0c0d0e01', 'aaaaaaaaaaaa', '0123456789abcdef0123456789abcdef')" >/dev/null
    run -b pg -d "$PGDB" disable test.user2 >/dev/null
    run_lines 'carol,vvccccdddddd,0a0b0c0d0e0f,00112233445566778899aabbccddeeff,pin1' -- -b pg -d "$PGDB" import - >/dev/null
    run -b pg -d "$PGDB" group delete netadmins >/dev/null
    run -b pg -d "$PGDB" group add helpdesk >/dev/null
    run_lines 'svc-password-2' -- -b pg -d "$PGDB" service password svc.backup >/dev/null
    # It asks first, on a terminal.
    bk restore --key backup.key --passin pass:test-only bk/yubikey-db.cms.0
    bk restore --yes --key backup.key --passin pass:test-only bk/yubikey-db.cms.0
    pgtable "SELECT username, tokenid, userid, active, counter, low FROM yubikeys ORDER BY username COLLATE \"C\""
    pgtable "SELECT g.name, m.username FROM user_groups g LEFT JOIN group_members m ON m.user_group = g.name
              ORDER BY g.name COLLATE \"C\", m.username COLLATE \"C\""
    pgtable "SELECT user_group, device_group, seq, rule FROM group_rules"
    echo
    # Radiator's role can read the keys and save the counters, as before.
    pgtable "SELECT has_column_privilege('${PGT}_radiator', 'yubikeys', 'secret', 'SELECT') AS read,
                    has_column_privilege('${PGT}_radiator', 'yubikeys', 'counter', 'UPDATE') AS save,
                    has_function_privilege('${PGT}_radiator', 'anycast_renew(text, text, text, text)', 'EXECUTE') AS renew"
    pgq "$PGDB" "UPDATE yubikeys SET counter = 9, low = 1 WHERE username = 'test.user'" 2>&1 | sed 's/^/# /'
    echo

    # A file changed, a wrong passphrase, a dump cut short: nothing restored.
    cp "$WORK/bk/yubikey-db.cms.1" "$WORK/changed.cms"
    printf '\x01' | dd of="$WORK/changed.cms" bs=1 seek=2000 conv=notrunc 2>/dev/null
    bk restore --yes --key backup.key --passin pass:test-only changed.cms
    bk restore --yes --key backup.key --passin pass:wrong bk/yubikey-db.cms.1
    bk decrypt --key backup.key --passin pass:test-only bk/yubikey-db.cms.1 plain.dump
    head -c 3000 "$WORK/plain.dump" >"$WORK/short.dump"
    bk restore --yes short.dump
    pgtable "SELECT username, active, counter, low FROM yubikeys ORDER BY username COLLATE \"C\""
    echo

    # A run that fails: its status says why.
    backup_conf 2 "${PGT}_none"
    bk run
    bk status
    (cd "$WORK/bk" && find . -type f -printf '%m %P\n' | LC_ALL=C sort -k2)
}

# Restores of a decrypted dump: while a session holds a lock, into the
# database, and into a new one.
scenario_pg_backup_restore() {
    pg_backup_setup
    # A backup, decrypted. Then what changed since, as in pg_backup before
    # its restores: a login (counters forward) and the anycast check's
    # renewed key.
    backup_conf 2
    bk run >/dev/null
    bk decrypt --key backup.key --passin pass:test-only bk/yubikey-db.cms.0 plain.dump >/dev/null
    pgq "$PGDB" "UPDATE yubikeys SET counter = 9, low = 1 WHERE username = 'test.user'"
    pgq "$PGDB" "SELECT anycast_renew('vvcccccccccb', '0a0b0c0d0e01', 'aaaaaaaaaaaa', '0123456789abcdef0123456789abcdef')" >/dev/null

    # A session that holds a lock for long: the restore gives up after 2 s
    # (BACKUP_LOCK_WAIT), and changes nothing, instead of holding up logins
    # behind it. The session takes the lock before the restore starts, and
    # lets it go after the restore has given up.
    coproc LOCKER { psql -X -q -tA -d "$PGDB" 2>&1; }
    local lock_in=${LOCKER[1]} lock_out=${LOCKER[0]} lock_pid=$LOCKER_PID line=''
    echo "BEGIN; LOCK TABLE group_rules IN ACCESS SHARE MODE; SELECT 'locked';" >&"$lock_in"
    read -r -t 10 line <&"$lock_out"
    [[ $line == locked ]] || echo "# the session did not take the lock: $line"
    bk restore --yes plain.dump
    echo 'COMMIT;' >&"$lock_in"
    exec {lock_in}>&-
    wait "$lock_pid"
    # A login and a change that come while the restore waits for a lock: both
    # wait for it, and neither is lost.
    { echo "BEGIN; LOCK TABLE group_rules IN ACCESS SHARE MODE;"; wait_until "the release" test -e release; echo 'COMMIT;'; } \
        | psql -X -q -d "$PGDB" &
    # shellcheck disable=SC2329  # wait_until runs them
    waiting() { [[ $(pgq "$PGDB" "SELECT count(*) FROM pg_locks WHERE NOT granted AND database = (SELECT oid FROM pg_database WHERE datname = '$PGDB')") -ge $1 ]]; }
    # shellcheck disable=SC2329
    held() { [[ $(pgq "$PGDB" "SELECT count(*) FROM pg_locks WHERE relation = 'group_rules'::regclass AND mode = 'AccessShareLock'") == 1 ]]; }
    wait_until "the session's lock" held
    BACKUP_LOCK_WAIT=10 bk restore --yes plain.dump >restored.txt &
    wait_until "the restore to wait" waiting 1
    pgq "$PGDB" "UPDATE yubikeys SET counter = 50, low = 0 WHERE username = 'test.user'" &
    run -b pg -d "$PGDB" disable test.user2 >disabled.txt &
    wait_until "the login and the change to wait" waiting 3
    touch release
    wait
    tail -n 3 restored.txt
    cat disabled.txt
    pgtable "SELECT username, active, counter FROM yubikeys WHERE username LIKE 'test.%' ORDER BY username COLLATE \"C\""
    log_lines -b pg -d "$PGDB" | tail -n 2
    echo
    # A decrypted dump; then into a database without the tables (a new one).
    bk restore --yes plain.dump
    psql -X -q -d postgres -c "CREATE DATABASE ${PGT}_empty OWNER ${PGT}_admin"
    backup_conf 2 "${PGT}_empty"
    bk restore --yes plain.dump
    psql -X -q --no-align --field-separator ' | ' --pset footer=off -d "${PGT}_empty" \
        -c "SELECT username, tokenid, active, counter FROM yubikeys ORDER BY username COLLATE \"C\"" \
        -c "SELECT name FROM user_groups"
    echo
    # The new database has the backup's change log, and the restore's line.
    log_lines -b pg -d "${PGT}_empty" | tail -n 3
    echo

    # A backup of 2.2.0, into this version: its tables are brought up to date,
    # and the change log stays, with one line for the restore.
    old_log_pg
    pg_dump -Fc -d "$PGDB" >old.dump
    run -b pg -d "$PGDB" init
    run -b pg -d "$PGDB" access set netadmins core admin >/dev/null
    run -b pg -d "$PGDB" role name admin junos NET-ADMIN >/dev/null
    run -b pg -d "$PGDB" platform off aoscx >/dev/null
    backup_conf 2
    SUDO_USER="o'hara" bk restore --yes old.dump
    run -b pg -d "$PGDB" access list
    log_lines -b pg -d "$PGDB"
    echo
    run -b pg -d "$PGDB" label test.user cbdefghijkln 'after the restore'
    # One of this version: the roles are as in the backup again.
    pg_dump -Fc -d "$PGDB" >new.dump
    run -b pg -d "$PGDB" role name admin junos '' >/dev/null
    run -b pg -d "$PGDB" role set admin 14 -c 'permit service=shell cmd=show' >/dev/null
    run -b pg -d "$PGDB" role set noc 5 >/dev/null
    run -b pg -d "$PGDB" platform on aoscx >/dev/null
    bk restore --yes new.dump
    run -b pg -d "$PGDB" role list
    log_lines -b pg -d "$PGDB" | tail -n 8
    echo
    # A platform of the site's own: gone with a backup of 2.3.0, which has none;
    # changed or deleted, and as in the backup again.
    old_own_pg
    pg_dump -Fc -d "$PGDB" >old.dump
    run -b pg -d "$PGDB" init
    run -b pg -d "$PGDB" platform add acme -r 'Acme-Note="it'"'"'s \"<role>\" c:\dir"' -t 'permit service=acme {role=<role>}' >/dev/null
    run -b pg -d "$PGDB" role name admin acme superuser >/dev/null
    pg_dump -Fc -d "$PGDB" >new.dump
    bk restore --yes old.dump
    run -b pg -d "$PGDB" platform list
    bk restore --yes new.dump
    show_platforms -b pg -d "$PGDB"
    run -b pg -d "$PGDB" platform add --update acme -r 'Acme-Note=x' -t 'permit service=acme {role=x}' >/dev/null
    run -b pg -d "$PGDB" platform off acme >/dev/null
    bk restore --yes new.dump
    show_platforms -b pg -d "$PGDB"
    bk restore --yes new.dump
    # Lines that 'log clear' deleted don't come back with a backup.
    pgq "$PGDB" "DELETE FROM change_log; INSERT INTO change_log (action, object, name) VALUES ('clear', 'log', 'the change log')"
    bk restore --yes new.dump >/dev/null
    log_lines -b pg -d "$PGDB"
}

# --------------------------------------------------------------------------
# yubikey-health.sh, against stand-ins: a RADIUS server that checks a
# password (PAP) and answers Status-Server, the TACACS+ server of the
# anycast scenarios, stand-ins for the commands it runs (in $WORK/fakes and
# $WORK/scripts) and the files it reads (under $WORK/root, its SYSROOT),
# set up as on East1 of a turn-key setup.
# --------------------------------------------------------------------------

# Start the stand-in RADIUS server, with the shared secret SECRET, for the
# service account in $WORK/state/tacacs. It reads what to do with each
# request from $WORK/radius/mode: accept (check the password), reject, slow
# (check it after 0.3 s) or silent (no answer). Sets PAP_PORT.
start_pap() {
    mkdir -p "$WORK/radius"
    rm -f -- "${WORK:?}/radius/port"
    echo accept >"$WORK/radius/mode"
    cat >"$WORK/radius/pap.pl" <<'EOF'
use strict;
use warnings;
use Socket qw(PF_INET SOCK_DGRAM INADDR_LOOPBACK pack_sockaddr_in unpack_sockaddr_in);
use Digest::MD5 qw(md5);

my ($dir, $file, $secret) = @ARGV;
socket(my $s, PF_INET, SOCK_DGRAM, 0) or die "socket: $!";
bind($s, pack_sockaddr_in(0, INADDR_LOOPBACK)) or die "bind: $!";
my ($port) = unpack_sockaddr_in(getsockname($s));
open my $fh, ">", "$dir/port.tmp" or die;
print $fh "$port\n";
close $fh;
rename "$dir/port.tmp", "$dir/port" or die;

sub hmac_md5 {
    my ($k, $m) = @_;
    $k = md5($k) if length $k > 64;
    $k .= "\0" x (64 - length $k);
    md5(($k ^ ("\x5c" x 64)) . md5(($k ^ ("\x36" x 64)) . $m));
}
sub slurp { open my $f, "<", $_[0] or return ""; local $/; my $c = <$f> // ""; $c =~ s/\s+\z//; $c }
sub note { open my $f, ">>", "$dir/log" or die; print $f "$_[0]\n"; close $f }

while (1) {
    my $from = recv($s, my $req, 4096, 0);
    next unless defined $from && length $req >= 20;
    my $mode = slurp("$dir/mode");
    next if $mode eq "silent";
    select(undef, undef, undef, 0.3) if $mode eq "slow";
    my ($code, $id, $len) = unpack "C C n", $req;
    my $auth = substr($req, 4, 16);
    my (%attr, $ma_at);
    for (my $i = 20; $i + 2 <= $len; ) {
        my ($t, $l) = unpack "C C", substr($req, $i, 2);
        last if $l < 2;
        $attr{$t} = substr($req, $i + 2, $l - 2);
        $ma_at = $i + 2 if $t == 80;
        $i += $l;
    }
    # Radiator drops a request without a correct Message-Authenticator.
    my $zeroed = $req;
    substr($zeroed, $ma_at, 16) = "\0" x 16 if defined $ma_at;
    if (!defined $ma_at || hmac_md5($secret, $zeroed) ne $attr{80}) { note("wrong Message-Authenticator: dropped"); next }
    my ($result, $reason) = (2, "");
    if ($code == 12) {
        note("Status-Server from " . ($attr{32} // "?") . ": accepted");
    } else {
        my ($pw, $prev, $hidden) = ("", $auth, $attr{2} // "");
        for (my $i = 0; $i < length $hidden; $i += 16) {
            my $c = substr($hidden, $i, 16);
            $pw .= $c ^ md5($secret . $prev);
            $prev = $c;
        }
        $pw =~ s/\0+\z//;
        my %k = map { /^(\w+)=(.*)$/ ? ($1, $2) : () } split /\n/, slurp($file);
        my $user = $attr{1} // "";
        if ($mode eq "reject" || $user ne ($k{user} // "") || $pw ne ($k{password} // "")) {
            ($result, $reason) = (3, "Bad Password");
        }
        note("$user from " . ($attr{32} // "?") . ": " . ($result == 2 ? "accepted" : "rejected"));
    }
    my $attrs = $result == 3 ? pack("C C", 18, 2 + length $reason) . $reason : "";
    my $rep = pack("C C n", $result, $id, 20 + length $attrs) . $auth . $attrs;
    substr($rep, 4, 16) = md5($rep . $secret);
    send($s, $rep, 0, $from);
}
EOF
    perl "$WORK/radius/pap.pl" "$WORK/radius" "$WORK/state/tacacs" "$1" &
    for _ in $(seq 50); do [[ -s $WORK/radius/port ]] && break; sleep 0.1; done
    PAP_PORT=$(<"$WORK/radius/port")
}

# make_health_fakes: East1 of a turn-key setup, as yubikey-health.sh finds
# it, everything working: the stand-ins, and the files under $WORK/root.
# Each stand-in reads what to say from a file in $WORK (FAKE_DIR), which a
# test changes.
# shellcheck disable=SC2016  # the stand-ins' code, not this shell's
make_health_fakes() {
    local r=$WORK/root
    # PostgreSQL's version, as the server gives it.
    PGV="$PG_MAJOR.1 (Ubuntu $PG_MAJOR.1-1.pgdg$UBUNTU+1)"
    make_fakes
    mkdir -p "$r/etc/radiator" "$r/etc/frr" "$r/etc/patroni" "$r/etc/default" "$r/etc/yubikey-turnkey" \
        "$r/run/systemd/system" "$r/var/lib" "$r/proc" "$WORK/state" "$WORK/scripts"
    ln -s "$WORK/state" "$r/var/lib/yubikey-anycast"
    printf '%s\n' 'user=svc.anycast-abc' 'password=health-test-password-1' >"$WORK/state/tacacs"
    start_pap health-test-secret
    start_tacacs health-test-key
    printf '%s\n' 'ADDRESSES="192.0.2.153 2001:db8:153::153"' 'SECRET="health-test-secret"' \
        'TACACS_KEY="health-test-key"' "PORT=$PAP_PORT" "TACACS_PORT=$TPORT" 'INTERVAL=5' >"$r/etc/radiator/anycast.conf"
    : >"$r/etc/radiator/partition.conf"
    : >"$r/etc/radiator/backup.conf"
    printf 'zebra=yes\nbgpd=yes\n' >"$r/etc/frr/daemons"
    printf '%s\n' 'scope: yubikey' 'restapi:' '  listen: 192.0.2.31:8008' '  connect_address: east1.example.com:8008' \
        '  certfile: /etc/patroni/tls/server.crt' '  cafile: /etc/patroni/tls/ca.crt' 'ctl:' '  cacert: /elsewhere.crt' \
        >"$r/etc/patroni/yubikey.yml"
    printf '%s\n' 'ETCD_NAME=east1' \
        'ETCD_INITIAL_CLUSTER=east1=https://192.0.2.31:2380,east2=https://198.51.100.32:2380,west=https://203.0.113.33:2380' \
        'ETCD_TRUSTED_CA_FILE=/etc/etcd/tls/ca.crt' 'ETCD_CERT_FILE=/etc/etcd/tls/server.crt' \
        'ETCD_KEY_FILE=/etc/etcd/tls/server.key' >"$r/etc/default/etcd"
    printf '%s\n' 'NAME="east1"' 'FIRST="east1"' 'SERVERS="east1 east2 west"' >"$r/etc/yubikey-turnkey/server.env"
    printf '0.47 0.40 0.53 1/234 5678\n' >"$r/proc/loadavg"
    printf '%s\n' 'MemTotal:        8000000 kB' 'MemFree:          500000 kB' 'MemAvailable:    6800000 kB' \
        'SwapTotal:       2097152 kB' 'SwapFree:        2097152 kB' >"$r/proc/meminfo"
    printf '725000.12 2800000.00\n' >"$r/proc/uptime"
    # (And 127.0.0.1:1812, for a user who can't read anycast.conf.)
    listening "127.0.0.1:$PAP_PORT" 127.0.0.1:1813 "192.0.2.153:$PAP_PORT" 192.0.2.153:1813 \
        "[2001:db8:153::153]:$PAP_PORT" "[2001:db8:153::153]:1813" 127.0.0.1:1812
    listening_tcp "127.0.0.1:$TPORT" "192.0.2.153:$TPORT" "[2001:db8:153::153]:$TPORT"

    # The answers.
    printf '%s\n' radiator yubikey-backup.timer >"$WORK/active"
    bgp_json Established Established
    echo yes >"$WORK/ntp"
    printf '%s main 5432 online postgres /var/lib/postgresql/%s/main /var/log/postgresql/postgresql-%s-main.log\n' \
        "$PG_MAJOR" "$PG_MAJOR" "$PG_MAJOR" >"$WORK/clusters"
    echo "f|$PGV|7|100|||east2 streaming 0,west streaming 0|" >"$WORK/psql.out"
    cluster_json leader:running:0 quorum_standby:streaming:0 quorum_standby:streaming:0
    echo '{"state": "running", "role": "primary", "server_version": '$((PG_MAJOR * 10000 + 1))', "timeline": 5,
           "replication": [{"application_name": "east2", "state": "streaming"}, {"application_name": "west", "state": "streaming"}],
           "patroni": {"version": "4.1.6", "scope": "yubikey", "name": "east1"}}' >"$WORK/patroni.json"
    etcd_out https://192.0.2.31:2379 https://198.51.100.32:2379 https://203.0.113.33:2379
    printf '%s\n' 'advertised since 2026-10-16 13:46:05 UTC' 'last check: ACCEPT in 32 ms; TACACS+ PASS in 18 ms, 2 s ago' \
        'on lo: 192.0.2.153 2001:db8:153::153' 'OTPs left: 8388095 (485 days at one check every 5 s)' \
        'key: next renewal on 2099-10-16' >"$WORK/anycast.status"
    echo 0 >"$WORK/anycast.rc"
    printf '%s\n' 'normal mode since 2026-10-16 13:46:12 UTC' 'peers answering: east2.example.com' \
        'copy: 4 YubiKeys, updated 13:51:12' 'Radiator uses: yubikey-cluster.conf' >"$WORK/partition.status"
    echo 0 >"$WORK/partition.rc"
    printf '%s\n' 'the newest backup is 5 h old' 'kept: 7 of 7, the oldest yubikey-db.cms.6 of 2026-10-10 02:00:00 UTC' \
        >"$WORK/backup.status"
    echo 0 >"$WORK/backup.rc"
    df_used 35%

    # The stand-ins. Each command logs its arguments to $WORK/commands.
    local f
    for f in systemctl vtysh curl pg_lsclusters pg_isready runuser etcdctl timedatectl df nproc; do
        printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" | head -1 >>"$FAKE_DIR/commands"\n' "$f" >"$WORK/fakes/$f"
    done
    cat >>"$WORK/fakes/systemctl" <<'EOF'
[[ $1 == -q ]] && shift
[[ $1 == is-active ]] && grep -qxF "$2" "$FAKE_DIR/active"
EOF
    cat >>"$WORK/fakes/vtysh" <<'EOF'
[[ -f $FAKE_DIR/bgp.json ]] || { echo "bgpd is not running"; exit 1; }
cat "$FAKE_DIR/bgp.json"
EOF
    cat >>"$WORK/fakes/curl" <<'EOF'
case ${*: -1} in
    */cluster) f=cluster.json ;;
    */patroni) f=patroni.json ;;
esac
[[ -f $FAKE_DIR/$f ]] || exit 7
cat "$FAKE_DIR/$f"
EOF
    echo 'cat "$FAKE_DIR/clusters" 2>/dev/null' >>"$WORK/fakes/pg_lsclusters"
    cat >>"$WORK/fakes/pg_isready" <<'EOF'
if [[ -f $FAKE_DIR/pg-down ]]; then echo "/var/run/postgresql:5432 - no response"; exit 2; fi
echo "/var/run/postgresql:5432 - accepting connections"
EOF
    echo 'cat "$FAKE_DIR/psql.out"' >>"$WORK/fakes/runuser"
    echo 'cat "$FAKE_DIR/etcd.out"' >>"$WORK/fakes/etcdctl"
    echo 'cat "$FAKE_DIR/ntp"' >>"$WORK/fakes/timedatectl"
    echo 'cat "$FAKE_DIR/df.out"' >>"$WORK/fakes/df"
    echo 'echo 4' >>"$WORK/fakes/nproc"
    cat >"$WORK/scripts/yubikey-anycast.sh" <<'EOF'
#!/bin/bash
case "$*" in
    -h) echo "Commands: enroll check run status withdraw"
        if [[ -f $FAKE_DIR/maint ]]; then echo "  maintenance on|off|status"; fi ;;
    status) cat "$FAKE_DIR/anycast.status"; exit "$(cat "$FAKE_DIR/anycast.rc")" ;;
    "maintenance status") cat "$FAKE_DIR/maint" ;;
    *) exit 3 ;;
esac
EOF
    for f in partition backup; do
        printf '#!/bin/bash\n[[ $1 == status ]] || exit 3\ncat "$FAKE_DIR/%s.status"\nexit "$(cat "$FAKE_DIR/%s.rc")"\n' "$f" "$f" \
            >"$WORK/scripts/yubikey-$f.sh"
    done
    chmod +x "$WORK"/fakes/* "$WORK"/scripts/*
}

# bgp_json STATE...: FRR's sessions, to 192.0.2.1, 2001:db8:31::2 and so on,
# each in a STATE ("Established", "Active", "Idle (Admin)").
bgp_json() {
    local i=0 s v4='' v6='' p
    for s in "$@"; do
        i=$((i + 1))
        p="{\"state\": \"$s\", \"peerState\": \"$([[ $s == 'Idle (Admin)' ]] && echo Admin || echo OK)\"}"
        if ((i % 2)); then v4+="${v4:+, }\"192.0.2.$i\": $p"; else v6+="${v6:+, }\"2001:db8:31::$i\": $p"; fi
    done
    echo "{\"ipv4Unicast\": {\"peers\": {$v4}}, \"ipv6Unicast\": {\"peers\": {$v6}}}" >"$WORK/bgp.json"
}

# cluster_json ROLE:STATE:LAG-MB...: Patroni's /cluster, with east1, east2
# and west (- for none) in these roles and states, on timeline 5.
cluster_json() {
    local names=(east1 east2 west) i m role state lag members=''
    for i in "${!names[@]}"; do
        m=${*:i+1:1}
        [[ -n $m && $m != - ]] || continue
        IFS=: read -r role state lag <<<"$m"
        members+="${members:+, }{\"name\": \"${names[i]}\", \"role\": \"$role\", \"state\": \"$state\", \"timeline\": 5"
        [[ $role == leader ]] || members+=", \"receive_lag\": $((lag * 1048576)), \"replay_lag\": $((lag * 1048576)), \"lag\": $((lag * 1048576))"
        members+="}"
    done
    echo "{\"members\": [$members], \"scope\": \"yubikey\"}" >"$WORK/cluster.json"
}

# etcd_out URL...: etcdctl's answer: these members healthy, the others
# (of the three) not.
etcd_out() {
    local u
    : >"$WORK/etcd.out"
    for u in https://192.0.2.31:2379 https://198.51.100.32:2379 https://203.0.113.33:2379; do
        if [[ " $* " == *" $u "* ]]; then
            echo "$u is healthy: successfully committed proposal: took = 2.1ms" >>"$WORK/etcd.out"
        else
            echo "$u is unhealthy: failed to commit proposal: context deadline exceeded" >>"$WORK/etcd.out"
        fi
    done
}

# df_used PERCENT: df's answer, for / only (PostgreSQL's data folder is on
# it too).
df_used() {
    printf '%s\n' 'Filesystem     1024-blocks     Used Available Capacity Mounted on' \
        "/dev/vda1        104857600 36700160  68157440      $1 /" >"$WORK/df.out"
}

# health [VAR=value... --] ARGS...: run yubikey-health.sh as root (unless
# HEALTH_EUID= is given), with the stand-ins, and record it, with the times
# and the stand-ins' ports masked.
health() {
    local -a envs=()
    if [[ " $* " == *" -- "* ]]; then
        while [[ $1 != -- ]]; do envs+=("$1"); shift; done
        shift
    fi
    local out rc=0
    out=$(env TZ=UTC PATH="$WORK/fakes:$PATH" SYSROOT="$WORK/root" HEALTH_EUID=0 HEALTH_SCRIPTS="$WORK/scripts" \
              SS="$WORK/ss" FAKE_DIR="$WORK" "${envs[@]}" "$HEALTH" "$@" </dev/null 2>&1) || rc=$?
    out=$(health_mask <<<"$out")
    printf '$ %syubikey-health.sh %s\n%s%s[exit %d]\n\n' "${envs[*]:+${envs[*]} }" "$*" "$out" "${out:+$'\n'}" "$rc"
}

# health_mask: yubikey-health.sh's output, with the times, the stand-ins'
# ports and PostgreSQL's version masked.
health_mask() {
    perl -pe '
        s/\b(radius|tacacs)=\d+/$1=<N>/g;
        s/(?<![(\d])\d+ ms:/<N> ms:/g;
        s/(?<![(\d])(\d+ ms)( {2,})/"<N> ms" . (" " x (length($1) + length($2) > 7 ? length($1) + length($2) - 6 : 1))/ge;
        s/(:|UDP |TCP )$ENV{PAP_PORT}\b/$1<PORT>/g;
        s/(:|UDP |TCP )$ENV{TPORT}\b/$1<TPORT>/g;
        s/\bversion $ENV{PG_MAJOR}\b/version <POSTGRESQL>/g;'
}

# hconf LINE...: write the settings file health.conf.
hconf() { printf '%s\n' "$@" >"$WORK/health.conf"; }

scenario_health() {
    make_health_fakes
    export PAP_PORT TPORT PG_MAJOR
    health -V
    health -h

    # The options and the settings.
    health -f xml
    health -f nagios -x
    for bad in 'COLOR=blue' 'TIMEOUT=0' 'LOGIN_WARN=900' 'LOAD_WARN=many' 'LOAD_WARN=5' 'DISK_CRIT=101' \
               'SKIP="disk mood"' 'ACCOUNT=svc.monitor' 'PATRONI_URL=east1.example.com' 'LOGIN_ADDRESS=localhost' \
               'nonsense'; do
        hconf 'LOGIN_CRIT=800' "$bad"
        health -c health.conf -f nagios
    done
    health -c nowhere.conf
    health -f checkmk -c nowhere.conf

    # Everything works: each format.
    health
    health -f nagios
    health -f checkmk
    echo "# the commands it ran, as root:"
    sort -u "$WORK/commands" | sed 's/^/#   /'
    echo "# the stand-in RADIUS server's log:"
    sed 's/^/#   /' "$WORK/radius/log"
    echo

    # As another user: what needs root says so. Then with the settings it
    # needs in its own file.
    : >"$WORK/commands"
    chmod 000 "$WORK/root/etc/radiator/anycast.conf" "$WORK/root/etc/patroni/yubikey.yml"
    health HEALTH_EUID= --
    # The default settings file, which only root may read: the check goes
    # on without it.
    install -m 0000 /dev/null "$WORK/root/etc/radiator/health.conf"
    health HEALTH_EUID= -- -f nagios
    rm -f -- "${WORK:?}/root/etc/radiator/health.conf"
    hconf 'SECRET="health-test-secret"' 'TACACS_KEY="health-test-key"' 'ACCOUNT=svc.anycast-abc' \
        'PASSWORD="health-test-password-1"' "PORT=$PAP_PORT" "TACACS_PORT=$TPORT" \
        'ADDRESSES="192.0.2.153 2001:db8:153::153"' 'PATRONI_URL=https://east1.example.com:8008' \
        'PATRONI_CA=/etc/radiator/pg-ca.crt' 'SKIP="BGP anycast etcd partition backups"'
    health HEALTH_EUID= -- -c health.conf -f nagios
    echo "# the commands it ran, as another user:"
    sort -u "$WORK/commands" | sed 's/^/#   /'
    echo
    chmod 600 "$WORK/root/etc/radiator/anycast.conf" "$WORK/root/etc/patroni/yubikey.yml"

    # The logins: refused, slow, no answer, a wrong key; without an account,
    # Status-Server.
    hconf 'SKIP="BGP anycast Patroni PostgreSQL etcd partition backups disk load memory clock uptime"' \
        'TIMEOUT=1' 'LOGIN_WARN=100' 'LOGIN_CRIT=1000'
    echo reject >"$WORK/radius/mode"
    echo fail >"$WORK/tacacs/mode"
    health -c health.conf -f nagios
    echo slow >"$WORK/radius/mode"
    echo accept >"$WORK/tacacs/mode"
    health -c health.conf -f nagios
    sed -i 's/^LOGIN_CRIT=.*/LOGIN_CRIT=200/' "$WORK/health.conf"
    health -c health.conf -f nagios
    echo silent >"$WORK/radius/mode"
    echo badkey >"$WORK/tacacs/mode"
    health -c health.conf -f nagios
    echo accept >"$WORK/radius/mode"
    echo accept >"$WORK/tacacs/mode"
    mv "$WORK/state/tacacs" "$WORK/state/tacacs.off"
    health -c health.conf
    printf '%s\n' 'SKIP="TACACS+ BGP anycast Patroni PostgreSQL etcd partition backups disk load memory clock uptime"' \
        >>"$WORK/health.conf"
    health -c health.conf -f checkmk
    mv "$WORK/state/tacacs.off" "$WORK/state/tacacs"
    echo "# the stand-in RADIUS server's log, the last line:"
    tail -1 "$WORK/radius/log" | sed 's/^/#   /'
    echo

    # Radiator: stopped; not listening on an anycast address.
    hconf 'SKIP="RADIUS TACACS+ BGP anycast Patroni PostgreSQL etcd partition backups disk load memory clock uptime"'
    echo yubikey-backup.timer >"$WORK/active"
    health -c health.conf -f nagios
    echo radiator >>"$WORK/active"
    listening "127.0.0.1:$PAP_PORT" 127.0.0.1:1813 "192.0.2.153:$PAP_PORT" 192.0.2.153:1813
    health -c health.conf -f nagios
    # Sockets on every address count, as without BindAddress.
    listening "0.0.0.0:$PAP_PORT" "0.0.0.0:1813" "*:$PAP_PORT" "*:1813"
    listening_tcp "0.0.0.0:$TPORT" "[::]:$TPORT"
    health -c health.conf -f nagios

    # BGP and the anycast check: a session down, all down, one shut down on
    # purpose, FRR not answering; then maintenance mode, the addresses
    # withdrawn, an old last check, a key running out, a renewal overdue.
    hconf 'SKIP="RADIUS TACACS+ Radiator Patroni PostgreSQL etcd partition backups disk load memory clock uptime"'
    bgp_json Established Active
    health -c health.conf -f nagios
    bgp_json Active Connect
    health -c health.conf -f nagios
    bgp_json Established 'Idle (Admin)'
    health -c health.conf -f nagios
    bgp_json 'Idle (Admin)' 'Idle (Admin)'
    health -c health.conf -f nagios
    rm -f -- "${WORK:?}/bgp.json"
    health -c health.conf -f nagios
    bgp_json 'Idle (Admin)' 'Idle (Admin)'
    echo 'on: this server since 2026-12-21 10:00:00 UTC' >"$WORK/maint"
    health -c health.conf -f nagios
    # (Sessions down in maintenance: a warning, as FRR may not mark them.)
    bgp_json Active Connect
    health -c health.conf -f nagios
    bgp_json 'Idle (Admin)' 'Idle (Admin)'
    printf '%s\n' 'withdrawn since 2026-12-21 10:00:01 UTC' 'last check: ACCEPT in 30 ms; TACACS+ PASS in 15 ms, 1 s ago' \
        'on lo: none' >"$WORK/anycast.status"
    echo 1 >"$WORK/anycast.rc"
    health -c health.conf -f nagios
    echo 'off' >"$WORK/maint"
    health -c health.conf -f nagios
    echo "off (etcd: context deadline exceeded; the cluster's flag as last read)" >"$WORK/maint"
    health -c health.conf -f nagios
    echo 'yubikey-anycast.sh: error: cannot read /etc/radiator/anycast.conf' >"$WORK/maint"
    health -c health.conf -f nagios
    rm -f -- "${WORK:?}/maint"
    printf '%s\n' 'advertised since 2026-10-16 13:46:05 UTC' 'last check: ACCEPT in 32 ms; TACACS+ PASS in 18 ms, 75 s ago' \
        'OTPs left: 1000 (5 days at one check every 5 s)' 'key: next renewal on 2020-01-01' >"$WORK/anycast.status"
    echo 0 >"$WORK/anycast.rc"
    health -c health.conf -f nagios
    printf '%s\n' 'not running' 'on lo: none' >"$WORK/anycast.status"
    echo 1 >"$WORK/anycast.rc"
    health -c health.conf -f nagios

    # Patroni: after a failover, the usual primary ready or not; a member
    # missing; this server not streaming; a standby behind; a restart
    # pending; Patroni paused; no answer.
    hconf 'SKIP="RADIUS TACACS+ Radiator BGP anycast etcd partition backups disk load memory clock uptime"'
    cluster_json quorum_standby:streaming:0 leader:running:0 quorum_standby:streaming:0
    echo "t|$PGV|3|100|streaming|0||" >"$WORK/psql.out"
    health -c health.conf -f nagios
    cluster_json replica:streaming:0 leader:running:0 quorum_standby:streaming:0
    health -c health.conf -f nagios
    cluster_json quorum_standby:streaming:3 leader:running:0 -
    health -c health.conf -f nagios
    cluster_json replica:starting:0 leader:running:0 quorum_standby:streaming:0
    echo "t|$PGV|3|100|stopping|0||" >"$WORK/psql.out"
    health -c health.conf -f nagios
    cluster_json leader:running:0 quorum_standby:streaming:40 quorum_standby:streaming:2000
    sed -i 's/"name": "west", /&"pending_restart": true, "pending_restart_reason": {"max_connections": {"old_value": "100", "new_value": "200"}}, /' \
        "$WORK/cluster.json"
    sed -i 's/"scope"/"pause": true, &/' "$WORK/cluster.json"
    echo "f|$PGV|7|100|||east2 streaming 41943040,west catchup 2097152000|" >"$WORK/psql.out"
    health -c health.conf -f nagios
    rm -f -- "${WORK:?}/cluster.json"
    health -c health.conf -f nagios

    # PostgreSQL: many connections; down; without Patroni (two servers), a
    # standby not streaming, a primary with a slot no standby uses.
    cluster_json leader:running:0 quorum_standby:streaming:0 quorum_standby:streaming:0
    echo "f|$PGV|85|100|||east2 streaming 0,west streaming 0|" >"$WORK/psql.out"
    health -c health.conf -f nagios
    touch "$WORK/pg-down"
    health -c health.conf -f nagios
    rm -f -- "${WORK:?}/pg-down" "${WORK:?}/root/etc/patroni/yubikey.yml"
    echo "t|$PGV|3|100|none|0||" >"$WORK/psql.out"
    health -c health.conf -f nagios
    echo "f|$PGV|5|100||||db2" >"$WORK/psql.out"
    health -c health.conf -f nagios
    health HEALTH_EUID= -- -c health.conf -f nagios

    # etcd, partition mode, the backups.
    hconf 'SKIP="RADIUS TACACS+ Radiator BGP anycast Patroni PostgreSQL disk load memory clock uptime"'
    etcd_out https://192.0.2.31:2379 https://203.0.113.33:2379
    printf '%s\n' 'partition mode since 2026-12-21 10:00:00 UTC' 'peers answering: none' \
        'copy: 4 YubiKeys, updated 10:00:00' >"$WORK/partition.status"
    echo 1 >"$WORK/partition.rc"
    printf '%s\n' 'the last backup failed, 3 h ago: pg_dump: error: connection failed' >"$WORK/backup.status"
    echo 1 >"$WORK/backup.rc"
    health -c health.conf -f nagios
    etcd_out https://192.0.2.31:2379
    printf '%s\n' 'normal mode; the service is not running' 'Radiator uses: yubikey-cluster.conf' >"$WORK/partition.status"
    echo 0 >"$WORK/partition.rc"
    : >"$WORK/active"
    health -c health.conf -f nagios

    # The system: disk, load, memory, clock.
    hconf 'SKIP="RADIUS TACACS+ Radiator BGP anycast Patroni PostgreSQL etcd partition backups uptime"' 'LOAD_WARN=1.5'
    df_used 85%
    printf '7.00 6.50 6.00 9/234 5678\n' >"$WORK/root/proc/loadavg"
    sed -i 's/^MemAvailable: .*/MemAvailable:     700000 kB/' "$WORK/root/proc/meminfo"
    echo no >"$WORK/ntp"
    health -c health.conf -f nagios
    df_used 95%
    printf '17.00 16.50 16.00 9/234 5678\n' >"$WORK/root/proc/loadavg"
    sed -i 's/^MemAvailable: .*/MemAvailable:     100000 kB/; /^Swap/d' "$WORK/root/proc/meminfo"
    : >"$WORK/ntp"
    health -c health.conf
}

# --------------------------------------------------------------------------
# yubikey-health.sh's syslog row, with the stand-ins of the health scenario,
# made-up counters of rsyslog, and stand-ins for ss and getent; and the disk
# row with /var/log on a file system of its own.
# --------------------------------------------------------------------------

# counters TAKEN:MEMORY:DISK:THROWN[@SECONDS]...: rsyslog's counters, a
# minute for each argument, the oldest first, and the newest AGO (10)
# seconds old: the TACACS+ records that rsyslog took, those waiting in
# memory and on disk, and those thrown away, a third of them by the queue on
# disk. Nothing waits of the others. SECONDS: the clock was so far ahead.
# RESUMED (0): how often rsyslog connected again for them, each minute.
counters() {
    local now t k n r spec taken memory disk thrown ahead resumed=0 left=$#
    now=$(($(date +%s) - ${AGO:-10}))
    for spec; do
        left=$((left - 1))
        IFS=:@ read -r taken memory disk thrown ahead <<<"$spec"
        t=$(date -u -d "@$((now - left * 60 + ${ahead:-0}))" +%FT%T.110978+00:00)
        for k in "logins:4:0" "tacacs:$taken:$resumed" "radius:0:0"; do
            IFS=: read -r k n r <<<"$k"
            printf '%s { "name": "yubikey-%s", "origin": "core.action", "processed": %d, "failed": 0, "suspended": 0, "suspended.duration": 0, "resumed": %d }\n' \
                "$t" "$k" "$n" "$r"
        done
        resumed=$((resumed + ${RESUMED:-0}))
        for k in "logins queue[DA]:0:0:0" "logins queue:0:4:0" "tacacs queue[DA]:$disk:$disk:$((thrown / 3))" \
                 "tacacs queue:$memory:$taken:$((thrown - thrown / 3))" "radius queue[DA]:0:0:0" "radius queue:0:0:0" "records:0:$((taken + 4)):0"; do
            IFS=: read -r k memory disk thrown <<<"$k"
            printf '%s { "name": "yubikey-%s", "origin": "core.queue", "size": %d, "enqueued": %d, "full": 0, "discarded.full": %d, "discarded.nf": 0, "maxqsize": 9 }\n' \
                "$t" "$k" "$memory" "$disk" "$thrown"
        done
    done >"$STATS"
}

# connected PEER[,RETRIES]...: the TCP connections that ss lists, to each
# PEER (ADDRESS:PORT), where TCP has sent the same data again RETRIES times.
connected() {
    local a
    printf '%s\n' 'LAST-ACK 0 1 192.0.2.31:40000 192.0.2.99:10514 timer:(on,1.2sec,2)' \
        'ESTAB 0 0 192.0.2.31:49 192.0.2.61:10514' >"$WORK/connected"
    for a; do
        printf 'ESTAB 0 0 192.0.2.31:40000 %s%s\n' "${a%,*}" "$([[ $a != *,* ]] || echo " timer:(on,1min2sec,${a#*,})")"
    done >>"$WORK/connected"
}

# syslog_conf SYSLOG: health.conf with this setting, and that check only.
syslog_conf() {
    hconf 'SKIP="RADIUS TACACS+ Radiator BGP anycast Patroni PostgreSQL etcd partition backups disk load memory clock uptime"' \
        "SYSLOG=\"$1\"" 'ALLOW="127.0.0.1"'
}

scenario_health_syslog() {
    make_health_fakes
    export PAP_PORT TPORT PG_MAJOR
    STATS=$WORK/root/var/log/yubikey-syslog.stats
    mkdir -p "$WORK/root/var/log"
    # The server has three addresses. Another name has none.
    cat >"$WORK/fakes/getent" <<'EOF'
#!/bin/bash
[[ $* == "-A ahosts syslog.example.com" ]] || exit 2
printf '%-15s %s\n' 192.0.2.99 'STREAM syslog.example.com' 192.0.2.99 DGRAM 198.51.100.99 STREAM 2001:db8:99::1 STREAM
EOF
    chmod +x "$WORK/fakes/getent"
    connected

    # The setting.
    for bad in 'relp syslog.example.com 10514' 'smtp syslog.example.com 25 25 25' 'udp syslog.example.com 514 514 70000' \
               'udp syslog.example.com 0 0 0'; do
        syslog_conf "$bad"
        health -c health.conf -f nagios
    done

    # No counters yet. Then no record yet, and no connection.
    syslog_conf 'relp syslog.example.com 10514 10514 10514'
    health -c health.conf
    health -c health.conf -f checkmk
    counters 0:0:0:0
    sed -i 's/"processed": 4/"processed": 0/' "$STATS"
    health -c health.conf

    # Records sent, each format, and the service. The connection: to any of
    # the server's addresses, an IPv4 address in IPv6's form too.
    counters 7:0:0:0 9:0:0:0
    health -c health.conf
    connected 198.51.100.99:10514
    health -c health.conf
    health -c health.conf -f nagios
    health -c health.conf -f checkmk
    serve 'checkmk\n'
    connected '[::ffff:192.0.2.99]:10514'
    health -c health.conf -f checkmk
    connected '[2001:db8:99::1]:10514'
    health -c health.conf -f checkmk
    connected 192.0.2.99:10515
    health -c health.conf -f checkmk
    # A port for each kind of record; an IPv6 address as the server; a name
    # that cannot be looked up; UDP.
    syslog_conf 'tls syslog.example.com 10514 10515 10516'
    health -c health.conf -f checkmk
    syslog_conf 'tcp nowhere.example.com 10514 10514 10514'
    health -c health.conf -f checkmk
    syslog_conf 'udp 2001:db8:99::1 514 514 514'
    health -c health.conf -f checkmk

    # The server away: records wait, in memory and on disk, for 4 minutes,
    # and for 5. Then one of them has left.
    syslog_conf 'relp syslog.example.com 10514 10514 10514'
    connected
    counters 7:0:0:0 9:2:0:0 9:2:0:0 20:13:0:0 1200:300:893:0 1300:330:963:0
    health -c health.conf
    counters 7:0:0:0 9:2:0:0 9:2:0:0 20:13:0:0 1200:300:893:0 1300:330:963:0 1300:330:963:0
    health -c health.conf
    health -c health.conf -f nagios
    health -c health.conf -f checkmk
    serve 'nagios\n'
    counters 9:2:0:0 9:2:0:0 20:13:0:0 1200:300:893:0 1300:330:963:0 1300:330:962:0 1300:330:962:0
    health -c health.conf -f nagios
    # While rsyslog moves records to the disk, some count twice: none left.
    counters 9:2:0:0 9:2:0:0 20:13:0:0 1200:400:893:0 1300:330:963:0 1300:330:963:0
    health -c health.conf -f nagios
    # A RELP server that hangs: rsyslog connects again 5 times a minute, and
    # counts one record as sent each time.
    RESUMED=5 counters 1300:10:160:0 1310:10:165:0 1320:10:170:0 1330:10:175:0 1340:10:180:0 1350:10:185:0 1360:10:190:0
    health -c health.conf -f nagios

    # rsyslog started again 2 minutes ago: its counters are at 0, and it
    # lost a record, but none left. Then one has left.
    counters 20:13:0:0 20:13:0:0 20:13:0:0 20:13:0:0 0:0:12:0 2:2:12:0
    health -c health.conf -f nagios
    counters 20:13:0:0 20:13:0:0 20:13:0:0 20:13:0:0 0:0:12:0 2:2:11:0
    health -c health.conf -f nagios

    # The counters just rotated: the earlier ones are in the other file.
    counters 9:2:0:0 9:2:0:0 9:2:0:0 9:2:0:0 9:2:0:0 9:2:0:0
    mv "$STATS" "$STATS.1"
    : >"$STATS"
    health -c health.conf -f nagios
    AGO=70 counters 9:2:0:0 9:2:0:0 9:2:0:0 9:2:0:0 9:2:0:0
    mv "$STATS" "$STATS.1"
    counters 9:2:0:0
    health -c health.conf -f nagios
    rm -f -- "${WORK:?}/root/var/log/yubikey-syslog.stats.1"
    # The newest minute half written, and the start of the file cut off.
    counters 7:0:0:0 9:2:0:0 9:2:0:0 9:2:0:0 9:2:0:0 9:2:0:0 9:2:0:0 9:0:0:0
    head -c -1100 "$STATS" | tail -c +50 >"$STATS.new"
    mv "$STATS.new" "$STATS"
    health -c health.conf -f nagios

    # The clock: set back an hour, 2 minutes ago, and set forward; then set
    # back with no new counters since.
    counters 9:2:0:0@3600 9:2:0:0@3600 9:2:0:0@3600 9:2:0:0@3600 9:2:0:0 9:2:0:0 9:2:0:0
    health -c health.conf -f nagios
    counters 9:2:0:0@-86400 9:2:0:0@-86400 9:2:0:0
    health -c health.conf -f nagios
    counters 9:2:0:0@3600
    health -c health.conf -f nagios

    # rsyslog stopped: the newest counters under 3 minutes old, and over.
    AGO=170 counters 9:0:0:0
    health -c health.conf -f nagios
    AGO=200 counters 9:0:0:0
    health -c health.conf -f nagios
    health -c health.conf -f checkmk

    # Records thrown away: a queue was full.
    counters 1300:330:963:7 1300:330:963:7
    sed -i 's/\("yubikey-records".*"discarded.full": \)0/\12/' "$STATS"
    health -c health.conf -f nagios
    # The same with the server still away: a record thrown away is not sent.
    counters 1300:330:963:0 1310:330:963:10 1320:330:963:20 1330:330:963:30 1340:330:963:40 1350:330:963:50 1360:330:963:60
    health -c health.conf -f nagios
    # The server gone without a word: TCP sends the same data again and
    # again, and rsyslog counts it as sent.
    counters 9:0:0:0
    connected 192.0.2.99:10514,10
    health -c health.conf -f nagios
    connected 192.0.2.99:10514 192.0.2.99:10514,11
    health -c health.conf -f nagios
    syslog_conf 'relp syslog.example.com 10514 10515 10514'
    health -c health.conf -f nagios

    # A file that this user cannot read.
    chmod 000 "$STATS"
    health -c health.conf
    chmod 644 "$STATS"

    # The disk: /var/log on a file system of its own; then on PostgreSQL's.
    hconf 'SKIP="RADIUS TACACS+ Radiator BGP anycast Patroni PostgreSQL etcd partition backups load memory clock uptime"'
    df_used 35%
    echo '/dev/vdb1         52428800 46137344   6291456      88% /var/log' >>"$WORK/df.out"
    health -c health.conf -f nagios
    df_used 35%
    printf '%s\n' '/dev/vdc1        104857600 20971520  83886080      20% /var/lib/postgresql' \
        '/dev/vdb1         52428800 46137344   6291456      88% /var' >>"$WORK/df.out"
    health -c health.conf
    df_used 35%
    printf '%s\n' '/dev/vdb1         52428800 46137344   6291456      88% /var' '/dev/vdb1         52428800 46137344   6291456      88% /var' \
        >>"$WORK/df.out"
    health -c health.conf
    # PostgreSQL's data folder behind a link: still told from /var/log.
    mkdir -p "$WORK/srv/pg"
    ln -s "$WORK/srv/pg" "$WORK/pg-link"
    printf '%s\n' "$PG_MAJOR main 5432 online postgres $WORK/pg-link /var/log/postgresql/main.log" >"$WORK/clusters"
    df_used 35%
    printf '%s\n' "/dev/vdc1        104857600 89128960  15728640      85% $WORK/srv" \
        '/dev/vdb1         52428800 10485760  41943040      20% /var/log' >>"$WORK/df.out"
    health -c health.conf -f nagios
}

# --------------------------------------------------------------------------
# yubikey-health.sh's service for monitoring, on East1 of a turn-key setup,
# with the stand-ins of the health scenario: --serve as the user
# yubikey-health runs it for each connection (not as root), with a
# stand-in for sudo; --root; and --poll, against a listener that runs
# --serve for each connection, as systemd's socket does.
# --------------------------------------------------------------------------

# serve REQUEST [VAR=value...]: yubikey-health.sh --serve, not as root, with
# the settings in health.conf, and REQUEST (printf's %b) on its standard
# input, from a client at 127.0.0.1 (REMOTE_ADDR, unless given). Record its
# answer, what it logs (on standard error: the journal) and its exit status.
serve() {
    local req=$1 out rc=0
    shift
    out=$(printf '%b' "$req" | env TZ=UTC PATH="$WORK/fakes:$PATH" SYSROOT="$WORK/root" HEALTH_EUID=1000 \
              HEALTH_SCRIPTS="$WORK/scripts" SS="$WORK/ss" FAKE_DIR="$WORK" SUDO="$WORK/fakes/sudo" \
              HEALTH_CONF="$WORK/health.conf" REMOTE_ADDR=127.0.0.1 "$@" "$HEALTH" --serve 2>"$WORK/serve.log") || rc=$?
    printf "$ printf '%s' | %syubikey-health.sh --serve\n" "$req" "${*:+$* }"
    if [[ -n $out ]]; then health_mask <<<"$out"; fi
    sed 's/^/[journal] /' "$WORK/serve.log"
    printf '[exit %d]\n\n' "$rc"
}

# start_listener: a listener at 127.0.0.1 that runs yubikey-health.sh
# --serve for each connection, as systemd's socket does (Accept=yes): with
# the connection on its standard input and output, and the client's
# address in REMOTE_ADDR. Sets LPORT.
start_listener() {
    mkdir -p "$WORK/listener"
    cat >"$WORK/listener/listen.pl" <<'EOF'
use strict;
use warnings;
use IO::Socket::IP;

my ($dir, @cmd) = @ARGV;
my $l = IO::Socket::IP->new(LocalHost => "127.0.0.1", LocalPort => 0, Listen => 5, ReuseAddr => 1)
    or die "listen: $!";
open my $fh, ">", "$dir/port.tmp" or die;
print $fh $l->sockport, "\n";
close $fh;
rename "$dir/port.tmp", "$dir/port" or die;
$SIG{CHLD} = "IGNORE";
while (1) {
    my $c = $l->accept or next;
    my $pid = fork;
    if (defined $pid && $pid == 0) {
        $ENV{REMOTE_ADDR} = $c->peerhost;
        open STDIN, "<&", $c or die;
        open STDOUT, ">&", $c or die;
        exec @cmd or die "exec: $!";
    }
    close $c;
}
EOF
    env TZ=UTC PATH="$WORK/fakes:$PATH" SYSROOT="$WORK/root" HEALTH_EUID=1000 HEALTH_SCRIPTS="$WORK/scripts" \
        SS="$WORK/ss" FAKE_DIR="$WORK" SUDO="$WORK/fakes/sudo" HEALTH_CONF="$WORK/health.conf" \
        perl "$WORK/listener/listen.pl" "$WORK/listener" "$HEALTH" --serve 2>>"$WORK/listener/log" &
    for _ in $(seq 50); do [[ -s $WORK/listener/port ]] && break; sleep 0.1; done
    LPORT=$(<"$WORK/listener/port")
}

# hpoll ARGS...: yubikey-health.sh --poll ARGS..., as on a monitoring host,
# recorded with the listener's port as <LPORT>.
hpoll() {
    local out rc=0
    out=$("$HEALTH" --poll "$@" </dev/null 2>&1) || rc=$?
    printf '$ yubikey-health.sh --poll %s\n%s%s[exit %d]\n\n' "$*" "$out" "${out:+$'\n'}" "$rc" \
        | health_mask | LPORT=$LPORT perl -pe 's/\b$ENV{LPORT}\b/<LPORT>/g'
}

# serve_conf [LINE...]: health.conf as the turn-key setup writes it, with
# LINE... after it.
serve_conf() {
    hconf 'SECRET="health-test-secret"' 'TACACS_KEY="health-test-key"' 'ACCOUNT=svc.anycast-abc' \
        'PASSWORD="health-test-password-1"' "PORT=$PAP_PORT" "TACACS_PORT=$TPORT" \
        'ADDRESSES="192.0.2.153 2001:db8:153::153"' 'PATRONI_URL=https://east1.example.com:8008' \
        'PATRONI_CA=/etc/radiator/pg-ca.crt' 'PATRONI_MEMBERS="east1 east2 west"' 'USUAL_PRIMARY=east1' \
        'ALLOW="127.0.0.1 ::1 192.0.2.50 2001:db8:9::/64"' "$@"
}

scenario_health_serve() {
    make_health_fakes
    export PAP_PORT TPORT PG_MAJOR
    # The stand-in for sudo: it runs the command as root (HEALTH_EUID=0), or
    # refuses, as without the sudo rule.
    cat >"$WORK/fakes/sudo" <<'EOF'
#!/bin/bash
printf '%s\n' "sudo $*" >>"$FAKE_DIR/commands"
if [[ -f $FAKE_DIR/sudo-no ]]; then echo "sudo: a password is required" >&2; exit 1; fi
[[ $1 == -n ]] && shift
[[ $1 == -- ]] && shift
HEALTH_EUID=0 exec "$@"
EOF
    chmod +x "$WORK/fakes/sudo"
    # What only root reads: the service has what it needs in health.conf.
    chmod 000 "$WORK/root/etc/radiator/anycast.conf" "$WORK/root/etc/patroni/yubikey.yml" \
        "$WORK/root/etc/yubikey-turnkey/server.env"
    serve_conf

    # Everything works: each format. One sudo call, for the commands that
    # need root; PostgreSQL's connections, which need a database login,
    # are left out.
    : >"$WORK/commands"
    serve 'nagios\n'
    echo "# the commands it ran (the stand-ins of root's through sudo):"
    sed "s|$HEALTH|yubikey-health.sh|" "$WORK/commands" | sort | sed 's/^/#   /'
    echo
    serve 'table\n'
    serve 'checkmk\r\n'

    # The request: an empty line, none, or no line break, as clients send
    # it; a wrong one gets an UNKNOWN answer, without the request in it.
    serve_conf 'SKIP="RADIUS TACACS+ Radiator BGP anycast Patroni PostgreSQL etcd partition backups disk load memory clock"'
    serve '\n'
    serve ''
    serve 'nagios'
    serve 'xml\n'
    serve 'checkmk; rm -rf /\n'
    serve 'nagiosnagiosnagiosnagios\n'

    # Who gets an answer: ALLOW, by address and by subnet, an IPv4 address
    # in IPv6's form too. The others get none, and the journal says so.
    serve 'nagios\n' REMOTE_ADDR=192.0.2.50
    serve 'nagios\n' REMOTE_ADDR=::ffff:192.0.2.50
    serve 'nagios\n' REMOTE_ADDR=2001:db8:9::77
    serve 'nagios\n' REMOTE_ADDR=::1
    serve 'nagios\n' REMOTE_ADDR=192.0.2.99
    serve 'nagios\n' REMOTE_ADDR=2001:db8:8::1
    serve 'nagios\n' REMOTE_ADDR=
    # A wrong ALLOW: no answer, and the error in the journal.
    serve_conf 'ALLOW="127.0.0.1 192.0.2.0/33 example.com"'
    serve 'nagios\n'

    # Without the sudo rule: what needs root says so, and the journal has
    # sudo's answer. With those checks left out, no sudo call.
    serve_conf 'SKIP="RADIUS TACACS+ Radiator Patroni PostgreSQL disk load memory clock uptime"'
    touch "$WORK/sudo-no"
    serve 'nagios\n'
    rm -f -- "${WORK:?}/sudo-no"
    : >"$WORK/commands"
    serve_conf 'SKIP="BGP anycast etcd partition backups disk load memory clock uptime"'
    serve 'nagios\n'
    echo "# sudo calls: $(grep -c '^sudo' "$WORK/commands")"
    echo
    # Patroni lets only postgres read PostgreSQL's settings, and
    # pg_lsclusters fails: the cluster in /etc/postgresql, on port 5432.
    mv "$WORK/clusters" "$WORK/clusters.off"
    mkdir -p "$WORK/root/etc/postgresql/$PG_MAJOR/main"
    serve_conf 'SKIP="RADIUS TACACS+ Radiator BGP anycast etcd partition backups load memory clock uptime"'
    : >"$WORK/commands"
    serve 'table\n'
    grep -h '^pg_isready\|^df' "$WORK/commands" | sort | sed "s/$PG_MAJOR/<POSTGRESQL>/g; s|$WORK/|<WORK>/|"
    echo
    mv "$WORK/clusters.off" "$WORK/clusters"

    # FRR without bgpd, as root sees it: no BGP row.
    serve_conf 'SKIP="RADIUS TACACS+ Radiator anycast Patroni PostgreSQL etcd partition backups disk load memory clock"'
    sed -i 's/^bgpd=yes/bgpd=no/' "$WORK/root/etc/frr/daemons"
    serve 'nagios\n'
    sed -i 's/^bgpd=no/bgpd=yes/' "$WORK/root/etc/frr/daemons"

    # --root: what the service's sudo call prints, as root; as another
    # user, it refuses.
    chmod 600 "$WORK/root/etc/radiator/anycast.conf"
    health --root
    health HEALTH_EUID= -- --root
    chmod 000 "$WORK/root/etc/radiator/anycast.conf"

    # --poll, against the listener: each format, a warning, an IPv4 address
    # in brackets; a client that sends nothing gets the table after 2 s.
    serve_conf
    start_listener
    hpoll "127.0.0.1:$LPORT" -f nagios
    hpoll "127.0.0.1:$LPORT" -f checkmk
    hpoll "[127.0.0.1]:$LPORT"
    bgp_json Established Active
    hpoll "127.0.0.1:$LPORT" -f nagios
    bgp_json Established Established
    # shellcheck disable=SC2016  # the inner shell's arguments
    timeout 10 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"; head -1 <&3' _ "$LPORT"
    echo
    # No answer: a client not in ALLOW; a port where nothing listens.
    serve_conf 'ALLOW="::1"'
    hpoll "127.0.0.1:$LPORT" -f nagios
    echo "# the listener's journal: $(sort -u "$WORK/listener/log")"
    echo
    hpoll 127.0.0.1:1 -f nagios
    hpoll 127.0.0.1:1 -f checkmk
    hpoll 127.0.0.1:1
    # The options.
    health --poll
    health --poll 'a/b'
    health --poll 127.0.0.1:99999
    health --poll 127.0.0.1 --serve
    health --poll 127.0.0.1 -f xml
}

# --------------------------------------------------------------------------
# Runner
# --------------------------------------------------------------------------

ALL=(help init import import_formats import_errors add encodings modify permissions tools config
     export restore restore_errors update counters verify wrapper labels
     pg_offline pg_init pg_admin pg_import pg_add pg_encodings pg_modify pg_radiator pg_export pg_restore
     pg_update pg_verify pg_labels
     migrate_offline migrate_new migrate_sync migrate_invalid migrate_errors
     anycast anycast_run anycast_restart anycast_maintenance pg_anycast pg_anycast_run pg_partition pg_partition_key groups pg_groups roles pg_roles platforms pg_platforms
     log pg_log records snapshot pg_snapshot pg_collation install self_update self_update_cluster
     turnkey turnkey_errors turnkey_syslog turnkey_secrets turnkey_rotate backup pg_backup pg_backup_restore health health_syslog health_serve)

# Scenarios that need a PostgreSQL server, or openssl and Crypt::Rijndael.
needs_pg() { [[ ($1 == pg_* || $1 == migrate_*) && $1 != *_offline ]]; }
needs_icu() { [[ $1 == pg_collation ]]; }
needs_otp() { [[ $1 == verify || $1 == pg_verify || $1 == *anycast* ]]; }
needs_dpkg() { [[ $1 == install ]]; }
needs_turnkey() { [[ $1 == turnkey* || $1 == *backup* || $1 == records ]]; }

# The slowest scenarios, with their seconds when run alone. With JOBS above 1
# they start first, so the run does not end waiting on one of them.
declare -A SLOW=([pg_anycast_run]=7 [pg_partition]=7 [pg_partition_key]=7 [anycast]=7 [pg_backup_restore]=6 [pg_backup]=5
                 [health]=6 [health_serve]=6 [health_syslog]=4 [pg_groups]=4 [pg_collation]=4 [anycast_maintenance]=4
                 [pg_anycast]=3 [anycast_run]=3 [groups]=3)

# stop_jobs: stop the background jobs of this shell that still run.
stop_jobs() {
    local pids
    pids=$(jobs -p)
    # shellcheck disable=SC2086  # one PID to a word
    if [[ -n $pids ]]; then kill $pids 2>/dev/null; fi
}

# run_one I: run the I-th selected scenario, with its own scratch directory
# and PostgreSQL names, and write its lines (with the diff when it fails) to
# TMPROOT/I.result. It runs in the background: let Ctrl-C stop it, as before.
run_one() {
    local name=${SELECTED[$1]} actual=$TMPROOT/$1.out
    trap - INT QUIT
    # A name as long as "work": the install transcript wraps lines that hold
    # the path.
    printf -v WORK '%s/w%03d' "$TMPROOT" "$1"
    DB=$WORK/yubicred.db
    PGT=${PGT}_$1
    PGDB=${PGT}_db
    mkdir -p "$WORK"
    {
        if needs_pg "$name"; then pg_cleanup; fi
        (
            cd "$WORK" || exit
            # The stand-in servers and the services that a scenario runs in
            # the background ignore Ctrl-C: stop them when it stops.
            trap stop_jobs EXIT
            if needs_pg "$name"; then
                export PG_ADMIN_ROLE=${PGT}_admin PG_RADIATOR_ROLE=${PGT}_radiator
            fi
            "scenario_$name"
        ) 2>&1 | normalize >"$actual"
        if needs_pg "$name"; then pg_cleanup; fi

        if [[ $UPDATE == 1 ]]; then
            mv -- "$actual" "$EXPECTED/$name.out"
            echo "updated  $name"
        elif diff -u --label "expected/$name.out" --label "actual/$name.out" \
                "$EXPECTED/$name.out" "$actual"; then
            echo "PASS     $name"
        else
            echo "FAIL     $name"
        fi
    } >"$TMPROOT/$1.part" 2>&1
    rm -rf -- "${WORK:?}" "$actual"
    mv -- "$TMPROOT/$1.part" "$TMPROOT/$1.result"
}

# Show the results that are ready, in the order of SELECTED, and count them.
print_ready() {
    while [[ -e $TMPROOT/$next.result ]]; do
        cat -- "$TMPROOT/$next.result"
        case $(tail -n 1 -- "$TMPROOT/$next.result") in
            PASS*) pass=$((pass + 1)) ;;
            FAIL*) fail=$((fail + 1)) ;;
        esac
        next=$((next + 1))
    done
}

if [[ ${1-} == --update ]]; then UPDATE=1; shift; fi
if [[ $# -gt 0 ]]; then SELECTED=("$@"); else SELECTED=("${ALL[@]}"); fi
# By default, two scenarios at once for each processor, since most of them
# spend much of their time waiting: at least 4, and at most 16, past which
# the slowest scenario alone sets the time.
if [[ -z ${JOBS-} ]]; then
    cpus=$(nproc 2>/dev/null) || cpus=2
    JOBS=$((cpus * 2))
    if ((JOBS < 4)); then JOBS=4; fi
    if ((JOBS > 16)); then JOBS=16; fi
fi

if [[ $EUID -eq 0 ]]; then
    echo "run-tests.sh: run as a normal user, not root" >&2
    exit 2
fi
if [[ ! $JOBS =~ ^[1-9][0-9]*$ ]]; then
    echo "run-tests.sh: JOBS must be a whole number, 1 or more" >&2
    exit 2
fi
for tool in sqlite3 perl; do
    command -v "$tool" >/dev/null || { echo "run-tests.sh: $tool is required" >&2; exit 2; }
done

TMPROOT=$(mktemp -d)
mkdir -p "$EXPECTED"
pass=0 fail=0 skip=0

# Scenarios pick their own databases, so ignore any set in the environment.
unset PGDATABASE PGSERVICE
if command -v psql >/dev/null; then
    pg_version=$(psql -X -d postgres -tAc 'SHOW server_version_num' 2>/dev/null)
    if [[ $pg_version =~ ^[0-9]+$ ]]; then
        if (( pg_version >= PG_MAJOR * 10000 )); then PG_OK=1; else PG_SKIP_REASON="needs PostgreSQL $PG_MAJOR or later"; fi
    fi
fi
if [[ $PG_OK == 1 && $(psql -X -d postgres -tAc "SELECT EXISTS (SELECT FROM pg_collation WHERE collprovider = 'i')" 2>/dev/null) == t ]]; then
    ICU_OK=1
fi

if command -v openssl >/dev/null && perl -MCrypt::Rijndael -e 1 2>/dev/null; then OTP_OK=1; fi
TURNKEY_OK=0
if command -v openssl >/dev/null && python3 -c 'import tomllib' 2>/dev/null; then TURNKEY_OK=1; fi

# Check every name first. A skipped scenario's line is its result; the
# others go in the queue, in the order they start.
queue=()
for i in "${!SELECTED[@]}"; do
    name=${SELECTED[i]}
    declare -F "scenario_$name" >/dev/null || { echo "unknown scenario: $name" >&2; exit 2; }
    result=$TMPROOT/$i.result
    if needs_otp "$name" && [[ $OTP_OK == 0 ]]; then
        echo "SKIP     $name (needs openssl and the Perl module Crypt::Rijndael)" >"$result"; skip=$((skip + 1)); continue
    fi
    if needs_dpkg "$name" && ! command -v dpkg-deb >/dev/null; then
        echo "SKIP     $name (needs dpkg-deb)" >"$result"; skip=$((skip + 1)); continue
    fi
    if needs_turnkey "$name" && [[ $TURNKEY_OK == 0 ]]; then
        echo "SKIP     $name (needs Python $PYTHON or later and openssl)" >"$result"; skip=$((skip + 1)); continue
    fi
    if needs_pg "$name" && [[ $PG_OK == 0 ]]; then
        echo "SKIP     $name ($PG_SKIP_REASON)" >"$result"; skip=$((skip + 1)); continue
    fi
    if needs_icu "$name" && [[ $ICU_OK == 0 ]]; then
        echo "SKIP     $name (needs a PostgreSQL server built with ICU)" >"$result"; skip=$((skip + 1)); continue
    fi
    queue+=("$i")
done
if ((JOBS > 1)); then
    mapfile -t queue < <(for i in "${queue[@]}"; do echo "${SLOW[${SELECTED[i]}]:-0} $i"; done |
                         sort -s -k1,1nr | cut -d' ' -f2)
fi

# Run JOBS scenarios at once. Show each result as soon as those before it
# are shown. Only the scenarios' own jobs count, by their PIDs: bash's
# 'wait -n' can also return for a process substitution, and a count of
# returns would then end the loop while a scenario still runs.
next=0
declare -A running=()
reap() {
    local pid=''
    wait -n -p pid
    if [[ $? == 127 ]]; then running=(); fi   # no child is left
    if [[ -n $pid ]]; then unset 'running[$pid]'; fi
    print_ready
}
for i in "${queue[@]}"; do
    while ((${#running[@]} >= JOBS)); do reap; done
    run_one "$i" &
    running[$!]=1
done
while ((${#running[@]} > 0)); do reap; done
wait
print_ready
# A scenario that stopped without a result counts as failed.
for i in "${queue[@]}"; do
    [[ -e $TMPROOT/$i.result ]] || echo "FAIL     ${SELECTED[i]} (it stopped without a result)" >"$TMPROOT/$i.result"
done
print_ready

if [[ $UPDATE == 0 ]]; then
    echo "$pass passed, $fail failed, $skip skipped"
    [[ $fail -eq 0 ]]
fi
