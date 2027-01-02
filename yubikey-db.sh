#!/usr/bin/env bash
#
# yubikey-db.sh - Manage the SQLite or PostgreSQL YubiKey database used by
#                 Radiator RADIUS (<AuthBy SQLYUBIKEY>) for offline YubiKey
#                 OTP authentication with no YubiCloud dependency.
#
# VERSION
#   In the file VERSION, next to this script; -V shows it.
#
# HOW IT WORKS
#   Radiator's <AuthBy SQLYUBIKEY> decrypts each YubiKey OTP locally using the
#   AES key stored in this database, so no Yubico validation servers are
#   contacted. Every YubiKey must therefore be reprogrammed with an AES key you
#   control (the factory key in slot 1 is known only to Yubico), and that same
#   key must be loaded here.
#
#   Program a key (slot 2 shown; do NOT pass --upload, which sends it to Yubico):
#       ykman otp yubico 2 --serial-public-id --generate-private-id --generate-key
#   ykman prints the public ID (modhex), private ID (hex), and AES key (hex).
#   Record them, then load them with the 'add' or 'import' commands below.
#
# PREREQUISITES
#   Supported platform                : Ubuntu UBUNTU LTS; PostgreSQL
#                                       POSTGRESQL or later for the
#                                       PostgreSQL backend (versions.env)
#   On the host that runs this script : bash 4+, perl, and sqlite3 (SQLite)
#                                       or psql (PostgreSQL: postgresql-client)
#   On the Radiator host              : Perl modules Auth::Yubikey_Decrypter,
#                                       Crypt::Rijndael, and DBD::SQLite or
#                                       DBD::Pg (libdbd-pg-perl)
#   For 'verify'                      : Crypt::Rijndael (libcrypt-rijndael-perl)
#
# DATABASES
#   SQLite (the default) keeps everything in one file on the Radiator host.
#   PostgreSQL (-b pg) can be shared by several Radiator servers, so the OTP
#   counters that block replayed OTPs are shared too. With PostgreSQL:
#     sudo -u postgres ./yubikey-db.sh -b pg init-pg --admin "$USER"
#   creates the database "yubikey", an admin role that owns it (yubikey_admin;
#   --admin makes your login a member), and Radiator's login role (radiator),
#   which can read the keys but change only the counters and access time.
#
# COMMANDS
#   init      Create the database file and the yubikeys table (safe to re-run;
#             it also brings a database made by an older version up to date)
#   init-pg   PostgreSQL only: create the roles and database, then the table
#   admin     PostgreSQL only: the logins that may manage the database: list,
#             add, remove
#   add       Add one user/YubiKey (values from options, or prompted);
#             --update updates it instead if the YubiKey is already there
#   import    Bulk-load users/YubiKeys from a CSV file (or - for standard
#             input) in a single transaction (--from-export restores a file
#             written by 'export', with its passwords, times and counters)
#   list      Show users and keys (never shows AES keys or passwords)
#   snapshot  Print the accounts, service accounts and groups as JSON, for
#             other programs (never AES keys, passwords or PINs)
#   enable    Set active=1 for a user (optionally only one of their keys)
#   disable   Set active=0 for a user (optionally only one of their keys)
#   delete    Remove a user (optionally only one of their keys)
#   label     Set or remove the label of one of a user's keys, such as
#             "primary, slot 2", to tell their keys apart
#   export    Write every record and field to a CSV file, with AES keys and
#             private IDs in clear text (the file is created with mode 0600)
#   verify    Ask for a username, password and OTP, and check them against
#             the database the way Radiator does; saves the counters if
#             accepted
#   config    Print a sample Radiator <AuthBy SQLYUBIKEY> clause for this
#             database, and the clauses for service accounts and groups
#   service   Service accounts (svc.NAME), which log in with a password
#             instead of a YubiKey: add, password, list, enable, disable,
#             delete, label
#   group     Groups of accounts: add, delete, list, label
#   member    Put accounts in a group, or take them out: add, delete
#   access    Which device groups a group may log in to, with a role, or with
#             a TACACS+ privilege level and RADIUS reply: set, delete, list,
#             check
#   rule      TACACS+ command rules for a group on a device group: add,
#             delete, list
#   role      What a group may do on every type of device: set, name, delete,
#             list
#   platform  The types of device whose RADIUS attributes a device with no
#             platform gets: list, on, off; and those of your own: add, delete
#   log       The log of every change to the accounts, groups, access and
#             roles; log clear empties it
#   Run "yubikey-db.sh help" for every option.
#
# CSV FORMAT (for 'import')
#   username,public_id,private_id,aes_key,password,active,label
#   test.user,cbdefghijkln,456789abcdef,0123456789abcdef0123456789abcdef,abc123,1,primary slot 2
#
#   - The header row is optional. Blank lines and lines starting with '#' are skipped.
#   - public_id : YubiKey public ID: 12 modhex characters (Radiator's
#                 AuthBy SQLYUBIKEY accepts no other length)
#   - private_id: 12 hex characters (12 modhex characters are also accepted)
#   - aes_key   : 32 hex characters (spaces and colons are removed)
#   - password  : optional static password/PIN, used with Require2Factor
#   - active    : optional; 1/0, true/false, yes/no (default 1)
#   - label     : optional description of the key, up to 255 characters,
#                 shown by 'list'. Empty keeps the label an existing key
#                 already has (with --update or --replace).
#   - Fields cannot contain commas. Surrounding double quotes are removed.
#   - The CSV contains secret keys. Restrict its permissions, and delete it
#     securely (e.g. with 'shred -u') after importing.
#
# EXAMPLES
#   sudo ./yubikey-db.sh init --owner radiator:radiator
#   sudo ./yubikey-db.sh add -u test.user -P cbdefghijkln     # prompts for the rest
#   sudo ./yubikey-db.sh import --dry-run users.csv           # validate only
#   sudo ./yubikey-db.sh import users.csv
#   sudo ./yubikey-db.sh verify                               # test a password + OTP
#   sudo ./yubikey-db.sh -d /srv/radius/yubi.db list
#   sudo ./yubikey-db.sh disable test.user
#   sudo ./yubikey-db.sh label test.user cbdefghijkln 'spare, slot 2'
#   sudo -u postgres ./yubikey-db.sh -b pg init-pg --admin alice
#   ./yubikey-db.sh -b pg import users.csv                    # as alice
#   ./yubikey-db.sh -b pg config
#
# DIFFERENCES FROM THE ORIGINAL EXAMPLE STATEMENTS
#   - created is set with an unquoted CURRENT_TIMESTAMP. In SQLite,
#     "current_timestamp" in double quotes stores the literal text.
#   - active is stored as 1/0. Radiator disables a key only when active is
#     0 or empty: the text 'false' from the original example still lets the
#     key log in.
#   - The secret is stored base64-encoded, as the Radiator AuthSelect
#     documentation specifies for result field 0 (use --secret-encoding hex
#     to change this).
#   - The private ID (userId column) is stored in hex, which is how the decrypted
#     OTP reports it. This matters if you enable CheckSecretId.
#   - Static passwords are stored as {crypt} SHA-512 hashes by default, not
#     plaintext (use --password-hash clear to store plaintext).
#   - SQL is passed to sqlite3 or psql on stdin, not on the command line, so
#     AES keys are not visible in 'ps' output. All values are validated and
#     quoted.
#
# ENVIRONMENT
#   DB_BACKEND       sqlite (default) or pg
#   DB_FILE          SQLite database path (default /etc/radiator/db/yubicred.db)
#   SQLITE3          sqlite3 binary to use (default: sqlite3 on PATH)
#   PSQL             psql binary to use (default: psql on PATH)
#   PGDATABASE       PostgreSQL database name (default yubikey; -d overrides)
#   PGHOST, PGPORT, PGUSER, PGSSLMODE, PGSSLROOTCERT, PGSERVICE,
#   PGCONNECT_TIMEOUT, PGTARGETSESSIONATTRS
#                    Standard PostgreSQL connection settings, used by psql.
#                    Put passwords in ~/.pgpass, never on the command line.
#                    'config' copies them (except PGUSER and PGSERVICE)
#                    into Radiator's DBSource. With two servers
#                    (PGHOST=db1,db2), PGTARGETSESSIONATTRS defaults to
#                    read-write, so changes go to the primary.
#   PG_ADMIN_ROLE    PostgreSQL role that owns the table (default yubikey_admin)
#   PG_RADIATOR_ROLE PostgreSQL role Radiator logs in as (default radiator)
#   SECRET_ENCODING  base64 (default) or hex
#   PASSWORD_HASH    crypt (default) or clear
#
# REFERENCE
#   https://files.radiatorsoftware.com/radiator/ref/AuthBySQLYUBIKEY.html
#   https://files.radiatorsoftware.com/radiator/ref/AuthSelect_AuthBySQLYUBIKEY.html
#   Radiator distribution: goodies/yubikey.cfg and goodies/yubikey.txt

set -euo pipefail
umask 027   # new files/directories are not world-readable

PROG=${0##*/}
# The version is in the file VERSION, next to this script (the package has it
# written here instead).
VERSION=$(cat -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/VERSION" 2>/dev/null) || VERSION=unknown
# The lowest PostgreSQL major version: POSTGRESQL in versions.env, next to
# this script (the package has it there too).
VERSIONS_ENV=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/versions.env
PG_MIN=$(sed -n 's/^POSTGRESQL=//p' -- "$VERSIONS_ENV" 2>/dev/null) || PG_MIN=''
DB_BACKEND=${DB_BACKEND:-sqlite}   # all database access goes through the db_* functions
DB_FILE=${DB_FILE:-/etc/radiator/db/yubicred.db}
SQLITE3=${SQLITE3:-sqlite3}
PSQL=${PSQL:-psql}
PG_ADMIN_ROLE=${PG_ADMIN_ROLE:-yubikey_admin}
PG_RADIATOR_ROLE=${PG_RADIATOR_ROLE:-radiator}
SECRET_ENCODING=${SECRET_ENCODING:-base64}
PASSWORD_HASH=${PASSWORD_HASH:-crypt}
DB_OPT=       # -d value: the SQLite file or the PostgreSQL database name
DB_DESC=      # how messages name the database, set by the backend

# YubiKey "modhex" alphabet and the hex digits it maps to, position by position.
MODHEX=cbdefghijklnrtuv
HEXDIGITS=0123456789abcdef

REPLACE=0     # 1 = INSERT OR REPLACE (overwrite an existing YubiKey entry)
UPSERT=0      # 1 = --update: update a YubiKey already in the database, keeping
              # its counters unless its private ID or AES key changed
RESTORE=0     # 1 = import --from-export: restore passwords, times and counters
# Columns of an export file, in order (export writes them; import --from-export
# requires them as the header). Exports made before 1.8.0 have no label.
EXPORT_COLUMNS=username,public_id,private_id,aes_key,password,active,created,accessed,counter,low,high,label
OLD_EXPORT_COLUMNS=${EXPORT_COLUMNS%,label}
# The platforms: the types of device that a role knows (roles_sql). Those in
# NAMED_PLATFORMS need the name that the devices have for the role; the others
# go by its privilege level. Linux gets no attributes: RADIUS only accepts or
# refuses there. SERVICES are those that their TACACS+ rules answer. An admin
# adds others with 'platform add'.
PLATFORMS=(ios nxos asa junos aoscx panos infoblox wti linux)
NAMED_PLATFORMS=(nxos junos aoscx panos infoblox)
SERVICES=(shell junos-exec PaloAlto infoblox wti)
SQLITE_LOG=   # the temporary triggers that write the change log (sqlite_ensure_writable)
TMPFILE=      # temp SQL file used by 'import'; removed on exit
trap 'if [[ -n $TMPFILE ]]; then rm -f -- "$TMPFILE"; fi' EXIT

# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------

die()  { printf '%s: error: %s\n' "$PROG" "$*" >&2; exit 1; }
warn() { printf '%s: warning: %s\n' "$PROG" "$*" >&2; }
info() { printf '%s\n' "$*"; }

usage() {
    cat <<EOF
Usage: $PROG [global options] <command> [command options]

Global options:
  -b, --backend NAME            Database type: sqlite (default) | pg
  -d, --db NAME                 SQLite: database file (default: $DB_FILE)
                                PostgreSQL: database name (default: yubikey)
  -e, --secret-encoding ENC     How the AES key is stored: base64 (default) | hex
  -H, --password-hash MODE      How static passwords are stored: crypt (default) | clear
  -h, --help                    Show this help
  -V, --version                 Show the version

Commands:
  init [-o|--owner USER[:GROUP]]
        Create the database directory, file, and yubikeys table. --owner chowns
        the directory and file so Radiator can update counters (it needs write
        access to the directory too, for SQLite's journal file).
        PostgreSQL: create the table and Radiator's grants in an existing
        database (run as a member of the admin role). Safe to re-run: it also
        brings a database made by an older version up to date.

  init-pg [-a|--admin LOGIN]... [--set-password]          (PostgreSQL only)
        Create the admin role ($PG_ADMIN_ROLE), Radiator's login role
        ($PG_RADIATOR_ROLE) and the database, then run init. Run it as the
        postgres superuser. Each --admin LOGIN is created if needed and made a
        member of the admin role, so it can manage users. --set-password asks
        for Radiator's password (needed only when Radiator connects over TCP).

  admin list                                              (PostgreSQL only)
        List the admins, the logins that are members of the admin role:
        whether each has a password ("?" unless run as the postgres
        superuser), and whether it is connected to this server now.
  admin add LOGIN
        Create LOGIN if needed, and make it an admin, as init-pg --admin
        does. Each admin can change every account and read every AES key.
  admin remove LOGIN
        Delete the admin LOGIN and end its sessions. The only admin can't be
        removed. Run add and remove as the postgres superuser.

  add [-u USER] [-P PUBLIC_ID] [-p PRIVATE_ID] [-k AES_KEY] [-w PASSWORD]
      [-l LABEL] [--no-password] [--inactive] [--replace | --update]
        Add one user. Missing values are prompted for (the key and password
        are not echoed). Options -k and -w are visible to other users in
        'ps' and shell history, so prefer the prompts or 'import'. LABEL
        describes the YubiKey (e.g. "spare, slot 2"), up to 255 characters.

  import [--dry-run] [--skip-invalid] [--replace | --update] [--from-export]
         CSV_FILE|-
        Bulk-load from CSV (format:
        username,public_id,private_id,aes_key[,password[,active[,label]]]),
        or from standard input with -.
        Every row is validated first. If any row is invalid, nothing is
        imported unless you pass --skip-invalid. Valid rows are loaded in one
        transaction, so either all of them are loaded or none are.
        --from-export restores a file written by 'export' instead (all its
        columns, standard CSV quoting, its header required). Passwords are
        stored as they are (already hashed; -H does not apply), and created,
        accessed and the counters are restored. With --replace, counters
        never move backward: where the database is ahead, its counters stay.

  list [USER]                   List users/keys (no secrets shown)
  snapshot                      Print the accounts, service accounts and groups,
        with their access and rules, as one JSON object, for other programs.
        It has no AES key, private ID, password or PIN: has_pin says only
        whether a YubiKey has a PIN. active is true where Radiator lets the
        YubiKey or account log in. Times are in UTC.
  enable  USER [PUBLIC_ID]      Set active=1
  disable USER [PUBLIC_ID]      Set active=0
  delete  USER [PUBLIC_ID]      Delete the user's key(s)
  label   USER PUBLIC_ID LABEL  Set the label of one of the user's keys
                                ('' removes it)
  verify [-u USER] [--no-require2factor]
        Check a password and OTP against the database the way Radiator does
        with the configuration from 'config': the user must have the
        OTP's YubiKey (with a 12-character public ID), active must not be 0
        or empty, the static password must match a non-empty stored one, the
        OTP must decrypt to the stored private ID, and its counters must be
        ahead of the stored ones. With --no-require2factor (for a Radiator
        without Require2Factor), the password is checked only if one is
        entered. If accepted, the counters are saved, as Radiator would, so
        the OTP cannot be used again. Values are prompted for, or read one per
        line from standard input when it is not a terminal: the username
        (unless -u is given), the password, then the OTP.
  export [-f|--force] FILE|-    Write every record and field to a CSV file
        (mode 0600), or to standard output with -. Columns: username,
        public_id, private_id, aes_key, password, active, created, accessed,
        counter, low, high, label. AES keys are 32 hex characters and private
        IDs are in clear text; passwords are as stored ({crypt} hashes stay
        hashed). An existing FILE is replaced only with --force.
  config                        Print a sample Radiator AuthBy clause, and the
                                clauses ServiceAccounts and GroupAccess

Service accounts and groups (the tables are added by init):
  service add NAME [-l LABEL] [--inactive] [--generate]
        Add a service account. NAME is svc. followed by letters, digits and
        . _ @ + -. Its password (at least 12 characters) is asked for twice,
        read from standard input when it is not a terminal, or generated
        (--generate: 32 random characters, shown once). It is stored hashed
        like static passwords (-H).
  service password NAME [--generate]   Change the password
  service list                         List the accounts (no passwords shown)
  service enable|disable NAME          Let the account log in, or not
  service delete NAME                  Delete it, and take it out of its groups
  service label NAME LABEL             Set its label ('' removes it)
  group add NAME [-l LABEL]            Add a group (up to 64 letters, digits
                                       and . _ -)
  group delete NAME                    Delete it, with its members, access
                                       and rules
  group list                           List groups, members and access
  group label NAME LABEL               Set its label ('' removes it)
  member add|delete GROUP USER...      Put YubiKey users or service accounts
                                       in a group, or take them out
  access set GROUP DEVICE_GROUP ROLE
        Let GROUP log in to the devices in DEVICE_GROUP (the Identifier of
        their <Client> clauses in Radiator, or * for every device) with ROLE
        (admin, read-only, or one of your own), or change the role. Each type
        of device gets the attributes that it needs, over TACACS+ and RADIUS.
        An account in several groups gets the most privileged one allowed on
        the device.
  access set GROUP DEVICE_GROUP PRIV_LVL [-r RADIUS_REPLY]
        The same with no role: at TACACS+ privilege level PRIV_LVL (0-15),
        with the RADIUS reply attributes RADIUS_REPLY, such as
        'cisco-avpair="shell:priv-lvl=15"' ('' removes them).
  access delete GROUP DEVICE_GROUP     Take that access away, with its rules
  access list [GROUP]                  List the access of every group
  access check USER DEVICE_GROUP [PLATFORM]
        Show what Radiator finds for USER on a device in DEVICE_GROUP (of
        PLATFORM, if given): the group, role, privilege level, TACACS+ rules
        and RADIUS reply. Exits 1 when USER may not log in there.
  rule add GROUP DEVICE_GROUP 'RULE' [--seq N]
        Add a TACACS+ command rule, after the last one (or at N). RULE is
        permit|permitreplace|deny, then a Perl regular expression for each
        argument of the command, in order, each matched whole, e.g.
        'deny service=shell cmd=reload' or 'permit service=shell cmd=show'.
        The first rule that matches decides; a command no rule matches is
        denied. With no rules, the role's rule applies, or without a role,
        every command is allowed.
  rule delete GROUP DEVICE_GROUP SEQ   Delete a rule
  rule list GROUP DEVICE_GROUP         List the rules, in order
  role list                            List the roles
  role set ROLE PRIV_LVL [-c RULE] [-l LABEL]
        Add ROLE, or change it: its privilege level (0-15), and its TACACS+
        command rule (-c; a new role may run every command). Two are there
        from the start: admin (15, every command) and read-only (1, show).
  role name ROLE PLATFORM NAME
        Set what the devices of PLATFORM call the role: a role on nxos and
        panos, a user role on aoscx, a template account on junos, an admin
        group on infoblox ('' removes the name). Without a name, they refuse
        the role. ios, asa and wti go by the privilege level. linux takes
        every role. A platform of your own needs names if it has <role>.
  role delete ROLE                     Delete a role that no access uses
  platform list [ROLE]
        Show what each platform gets for ROLE (default admin) over RADIUS,
        and whether a device with no platform gets it too (on). A device's
        platform is the NasType of its <Client> clause in Radiator: then it
        gets only its own.
  platform on|off PLATFORM             Give a device with no platform that
                                       platform's attributes, or not
  platform add [--update] NAME [-r RADIUS_REPLY] [-t TACACS_RULE]
        Add a platform of your own, for a brand that isn't there: its RADIUS
        reply attributes, its TACACS+ rule, or both, such as
          -r 'Acme-Admin-Role="<role>"'
          -t 'permit service=acme {role=<role> level=<level>}'
        <role> stands for the role's name on it ('role name'), <level> for the
        role's privilege level. With <role>, it refuses a role that has no
        name. NAME is a letter, then up to 31 letters, digits and -, in lower
        case. Radiator leaves out an attribute that its dictionary doesn't
        have: put it in /etc/radiator/dictionary.local. --update changes one
        that is there: only what you give.
        A device with no platform gets the RADIUS attributes too, whatever its
        brand: write <level>, not a fixed level, or turn the platform off.
  platform delete NAME                 Delete a platform of your own, with the
                                       roles' names on it
  log [-n N|all] [--json]
        Show the last N changes (default 20), the newest at the end: when, by
        whom, and what. It covers the accounts, groups, access, rules, roles
        and platforms, but not logins, and has no password, PIN or key. With
        SQLite, it has only the changes made with this script.
  log clear [--yes]
        Delete every line, and write one that says so. Asks first. With
        PostgreSQL, run it as the postgres superuser.

--replace overwrites any existing row with the same public ID or private ID,
and resets its counters. Use it after reprogramming a YubiKey.
--update does the same, but keeps the counters (and the created and accessed
times) when the existing row has the same public ID, private ID and AES key,
so only the username, password and active flag change. Use it to change a
password, or when you are not sure whether a YubiKey is already loaded. If
the same values were programmed into a YubiKey again, use --replace.
With either, a YubiKey given no label keeps the label it has.

PostgreSQL connections use the standard PGHOST, PGPORT, PGUSER, PGSSLMODE and
PGSERVICE settings. Keep passwords in ~/.pgpass. With a primary and a standby,
list both (PGHOST=db1,db2): changes then go to the one that accepts writes.
EOF
}

require_tools() {
    db_require_tools
    command -v perl >/dev/null 2>&1 \
        || die "perl not found (needed for key encoding and password hashing)"
}

# Quote a value as an SQL string literal ('' escapes an embedded quote).
sql_quote() {
    local s=${1//\'/\'\'}
    printf "'%s'" "$s"
}

# The same, into the variable named $1: sql_quote_to VAR VALUE. It starts no
# subshell, so it is fast enough for 'import', which quotes several values for
# each row. The *_to functions below also set the variable named $1. Their own
# local variables start with __ (as in prompt_value): a local variable named
# VAR would get the value, not the caller's variable.
sql_quote_to() {
    printf -v "$1" "'%s'" "${2//\'/\'\'}"
}

# Perl code that converts AES keys, hashes passwords and checks labels. It
# reads requests, each an operation and a value ended by NUL bytes, and answers
# each with "+" and the result, or with "-" after it printed an error, ended by
# a NUL byte:
#   b64 HEX     HEX (32 hex characters) in base64
#   crypt PW    {crypt} and the SHA-512 crypt(3) hash of PW, with a random salt
#   label TEXT  ok, or why TEXT is not a valid label (see validate_label):
#               utf8, cntrl or long
# Keys and passwords go through pipes, so they do not appear in 'ps'. STDIN
# reads bytes, whatever PERL_UNICODE says, so passwords and labels arrive as
# given.
helper_perl() {
    perl -MMIME::Base64 -e '
        $| = 1;
        binmode STDIN;
        local $/ = "\0";
        my @c = ("a".."z", "A".."Z", 0..9, ".", "/");
        while (defined(my $op = <STDIN>)) {
            chomp $op;
            chomp(my $v = <STDIN> // "");
            my $out = eval {
                if ($op eq "b64") {
                    encode_base64(pack("H*", $v), "");
                } elsif ($op eq "label") {
                    require Encode;     # loaded only when needed: it takes about 10 ms
                    my $s = eval { Encode::decode("UTF-8", $v, Encode::FB_CROAK()) };
                    !defined $s ? "utf8" : $s =~ /[[:cntrl:]]/ ? "cntrl" : length $s > 255 ? "long" : "ok";
                } else {
                    open(my $r, "<:raw", "/dev/urandom") or die "cannot read /dev/urandom: $!\n";
                    read($r, my $bytes, 16) == 16 or die "short read from /dev/urandom\n";
                    my $salt = join "", map { $c[ord($_) % 64] } split //, $bytes;
                    my $h = crypt($v, "\$6\$$salt\$");
                    die "crypt() on this system does not support SHA-512 (\$6\$); use --password-hash clear\n"
                        unless defined $h && $h =~ /^\$6\$/;
                    "{crypt}$h";
                }
            };
            if (defined $out) { print "+$out\0" } else { print STDERR $@; print "-\0" }
        }'
}

# Start helper_perl as a coprocess, so that 'import' starts Perl once, not
# for each row. Only this shell can use it: a pipeline's subshells do not get
# its file descriptors. It ends at helper_stop, or when this script exits and
# its input closes.
helper_start() {
    coproc HELPER { helper_perl; }
}

# Close the coprocess's input, so that it ends.
helper_stop() {
    local fd=${HELPER[1]}
    exec {fd}>&-
    unset HELPER
}

# Ask helper_perl: helper_ask VAR OP VALUE sets VAR to the answer, or returns
# 1 after the helper printed why. It uses the coprocess if helper_start
# started one, and otherwise runs helper_perl for this one request.
helper_ask() {
    local __answer
    if [[ -n ${HELPER[1]-} ]]; then
        printf '%s\0%s\0' "$2" "$3" >&"${HELPER[1]}"
        IFS= read -r -d '' __answer <&"${HELPER[0]}" || return 1
    else
        IFS= read -r -d '' __answer < <(printf '%s\0%s\0' "$2" "$3" | helper_perl) || return 1
    fi
    [[ $__answer == +* ]] || return 1
    printf -v "$1" '%s' "${__answer#+}"
}

# Convert a 32-hex-character AES key into the stored format:
# encode_secret_to VAR KEY.
encode_secret_to() {
    case $SECRET_ENCODING in
        hex)    printf -v "$1" '%s' "$2" ;;
        base64) helper_ask "$1" b64 "$2" ;;
    esac
}

# Convert a static password into the stored format: hash_password_to VAR
# PASSWORD. With "crypt", Radiator verifies it with {crypt} (SHA-512 via the
# system crypt(3)). An empty password is stored as an empty string.
hash_password_to() {
    if [[ -z $2 ]]; then
        printf -v "$1" ''
    elif [[ $PASSWORD_HASH == clear ]]; then
        # A plaintext password that starts with "{" would be read as a hash
        # type, so Radiator's {clear} prefix is added to mark it as plaintext.
        if [[ $2 == \{* ]]; then printf -v "$1" '{clear}%s' "$2"; else printf -v "$1" '%s' "$2"; fi
    else
        helper_ask "$1" crypt "$2"
    fi
}

# Turn the JSON rows from db_export_json (stdin) into CSV on stdout, and write
# the number of rows to file descriptor 3. AES keys are converted to 32 hex
# characters, whichever encoding they are stored in. Fields with a comma,
# quote or line break are quoted, with quotes doubled.
csv_from_json() {
    perl -MJSON::PP -MMIME::Base64 -e '
        my ($prog, $header) = @ARGV;
        local $/;
        binmode STDIN;      # bytes, whatever PERL_UNICODE says: the JSON decoder reads UTF-8
        my $json = <STDIN>;
        # JSON::XS (libjson-xs-perl), when installed, reads a large export
        # many times faster than JSON::PP, which comes with Perl.
        my $codec = eval { require JSON::XS; JSON::XS->new } || JSON::PP->new;
        my $rows = defined $json && $json =~ /\S/ ? $codec->utf8->decode($json) : [];
        binmode STDOUT, ":encoding(UTF-8)";
        sub csv { my $v = shift // ""; $v = "$v"; $v =~ /[",\r\n]/ ? "\"" . ($v =~ s/"/""/gr) . "\"" : $v }
        print "$header\n";
        for my $r (@$rows) {
            (my $s = $r->{secret} // "") =~ s/^ +| +$//g;
            my $key = $s =~ /^[0-9A-Fa-f]{32}$/ ? lc $s
                    : $s =~ m{^[A-Za-z0-9+/]{22}==$} ? unpack("H*", decode_base64($s))
                    : do { warn "$prog: warning: the AES key of $r->{username} ($r->{tokenid}) is not hex or base64; exported as stored\n"; $r->{secret} };
            print join(",", map { csv($_) } $r->{username}, $r->{tokenid}, $r->{userid}, $key, $r->{password},
                       $r->{active}, $r->{created}, $r->{accessed}, $r->{counter}, $r->{low}, $r->{high},
                       $r->{label}), "\n";
        }
        open(my $count, ">&=", 3) or die "$prog: error: cannot report the row count\n";
        print $count scalar(@$rows), "\n";
    ' "$PROG" "$EXPORT_COLUMNS"
}

# Validate and normalize one user record. On success, sets the R_* globals.
# On failure, sets ERR and returns 1. Error messages never include the AES
# key or private ID.
#   $1 username  $2 public_id  $3 private_id  $4 aes_key  $5 password  $6 active
#   $7 label
validate_record() {
    local user=$1 pw=${5-}
    ERR=

    [[ $user =~ ^[A-Za-z0-9._@+-]{1,255}$ ]] \
        || { ERR="invalid username '$user' (allowed: letters, digits and . _ @ + -)"; return 1; }
    validate_key_fields "$user" "$2" "$3" "$4" "${6-}" || return 1
    # Radiator reads exactly 12 characters of public ID from a login.
    [[ ${#R_PUB} -eq 12 ]] \
        || { ERR="public ID '$2' for $user has ${#R_PUB} characters; Radiator accepts only 12"; return 1; }
    validate_label "$user" "${7-}" || return 1

    R_USER=$user
    # Explicit error checks: 'set -e' does not apply inside 'if validate_record'.
    hash_password_to R_PASSWORD "$pw" || { ERR="could not hash the password for $user"; return 1; }
}

# Validate one row of an export file (import --from-export). The password is
# kept as stored (it is already hashed), and created, accessed and the
# counters are restored. Usernames may be anything the database can hold. An
# invalid time is replaced, with a note in R_NOTE; an invalid counter makes the
# row invalid. Sets the R_* globals, or ERR and returns 1.
#   $1..$12 = the export columns, in EXPORT_COLUMNS order
validate_export_record() {
    local user=$1 pw=$5 created=$7 accessed=$8 counter=$9 low=${10} high=${11} label=${12-}
    local ts='^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01]) ([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]$'
    ERR=''
    R_NOTE=''

    if [[ -z $user || ${#user} -gt 255 || $user =~ [[:cntrl:]] ]]; then
        ERR="invalid username '${user//[[:cntrl:]]/?}' (must be 1-255 characters, with no control characters)"
        return 1
    fi
    validate_key_fields "$user" "$2" "$3" "$4" "$6" || return 1
    if [[ ! $counter =~ ^[0-9]{1,9}$ || ! $low =~ ^[0-9]{1,9}$ || ! $high =~ ^[0-9]{1,9}$ ]]; then
        ERR="invalid counter, low or high for $user (expected whole numbers)"; return 1
    fi
    validate_label "$user" "$label" || return 1
    if [[ -n $created && ! $created =~ $ts ]]; then
        R_NOTE="created '$created' for $user is not a UTC time; using the current time"
        created=
    fi
    if [[ -n $accessed && ! $accessed =~ $ts ]]; then
        R_NOTE+="${R_NOTE:+; }accessed '$accessed' for $user is not a UTC time; leaving it empty"
        accessed=
    fi

    R_USER=$user
    R_PASSWORD=$pw
    R_CREATED=$created
    R_ACCESSED=$accessed
    R_COUNTER=$((10#$counter))
    R_LOW=$((10#$low))
    R_HIGH=$((10#$high))
}

# Check and normalize the YubiKey fields that both import formats share. Sets
# R_PUB, R_PRIV, R_ACTIVE, R_SECRET and R_KEYHEX, or ERR and returns 1.
#   $1 username (for messages)  $2 public_id  $3 private_id  $4 aes_key  $5 active
validate_key_fields() {
    local user=$1 pub=${2,,} priv=${3,,} key=${4,,} active=${5-}
    active=${active,,}

    [[ $pub =~ ^([cbdefghijklnrtuv]{2}){1,16}$ ]] \
        || { ERR="invalid public ID '$2' for $user (expected modhex, normally 12 characters from '$MODHEX')"; return 1; }

    priv=${priv//[[:space:]:]/}
    if [[ $priv =~ ^[0-9a-f]{12}$ ]]; then
        :                                             # already hex
    elif [[ $priv =~ ^[cbdefghijklnrtuv]{12}$ ]]; then
        priv=$(tr "$MODHEX" "$HEXDIGITS" <<<"$priv")  # modhex -> hex
    else
        ERR="invalid private ID for $user (expected 12 hex or 12 modhex characters)"; return 1
    fi

    key=${key//[[:space:]:]/}
    [[ $key =~ ^[0-9a-f]{32}$ ]] \
        || { ERR="invalid AES key for $user (expected 32 hex characters)"; return 1; }

    case $active in
        ''|1|true|yes|y|on)  active=1 ;;
        0|false|no|n|off)    active=0 ;;
        *) ERR="invalid active value '$5' for $user (use 1/0, true/false, yes/no)"; return 1 ;;
    esac

    R_PUB=$pub
    R_PRIV=$priv
    R_ACTIVE=$active
    R_KEYHEX=$key
    encode_secret_to R_SECRET "$key" || { ERR="could not encode the AES key for $user"; return 1; }
}

# Check a YubiKey's label: UTF-8 text of at most 255 characters, with no
# control characters (it is shown by 'list'). Empty means no label. Sets
# R_LABEL, or ERR and returns 1. The message does not repeat the label.
#   $1 username (for messages)  $2 label
validate_label() {
    local answer=ok LC_ALL=C   # in C, [:print:] is printable ASCII, and ${#2} counts bytes
    R_LABEL=
    # Printable ASCII of at most 255 bytes passes every check, so only other
    # labels go to helper_perl: the coprocess in 'import', else a new Perl.
    if [[ ${#2} -gt 255 || $2 == *[![:print:]]* ]]; then
        helper_ask answer label "$2" || { ERR="could not check the label for $1"; return 1; }
    fi
    case $answer in
        ok)    R_LABEL=$2 ;;
        utf8)  ERR="invalid label for $1 (it is not UTF-8 text)"; return 1 ;;
        cntrl) ERR="invalid label for $1 (it contains control characters)"; return 1 ;;
        long)  ERR="invalid label for $1 (it is longer than 255 characters)"; return 1 ;;
        *)     ERR="could not check the label for $1"; return 1 ;;
    esac
}

# SQL for the label to store with the record in the R_* globals: its own, or
# when it has none and --update or --replace may replace a row, the label of
# the row with the same public ID (read before that row is replaced).
# label_sql_to VAR.
label_sql_to() {
    local __pub
    if [[ -n $R_LABEL ]]; then
        sql_quote_to "$1" "$R_LABEL"
    elif [[ $REPLACE == 1 || $UPSERT == 1 ]]; then
        sql_quote_to __pub "$R_PUB"
        printf -v "$1" "coalesce((SELECT label FROM yubikeys WHERE tokenId = %s), '')" "$__pub"
    else
        printf -v "$1" "''"
    fi
}

# SQL condition that is true for a row holding the same YubiKey as the record
# in the R_* globals: the same public ID, private ID and AES key, whether the
# key is stored as base64 or as hex. same_key_sql_to VAR.
same_key_sql_to() {
    local __b64=$R_SECRET __pub __priv __qb64 __qhex
    if [[ $SECRET_ENCODING != base64 ]]; then
        helper_ask __b64 b64 "$R_KEYHEX"
    fi
    sql_quote_to __pub "$R_PUB"; sql_quote_to __priv "$R_PRIV"
    sql_quote_to __qb64 "$__b64"; sql_quote_to __qhex "$R_KEYHEX"
    printf -v "$1" 'tokenId = %s AND userId = %s AND (trim(secret) = %s OR lower(trim(secret)) = %s)' \
        "$__pub" "$__priv" "$__qb64" "$__qhex"
}

# For --update: print SELECTs that report what the INSERT that follows will
# do, when it changes an existing row. A row with the same YubiKey is updated
# and keeps its counters; a row with its public or private ID but other key
# values is replaced, and the counters start again at 0. A new YubiKey prints
# nothing.
upsert_report_sql() {
    local same user pub priv updated kept replaced
    same_key_sql_to same; sql_quote_to user "$R_USER"
    sql_quote_to pub "$R_PUB"; sql_quote_to priv "$R_PRIV"
    sql_quote_to updated "Updated YubiKey $R_PUB for $R_USER (active=$R_ACTIVE"
    sql_quote_to kept "); counters kept, since its private ID and AES key are unchanged"
    sql_quote_to replaced "Replaced YubiKey $R_PUB for $R_USER (active=$R_ACTIVE); counters reset, since its private ID or AES key changed"
    printf "SELECT %s || CASE WHEN username <> %s THEN ', moved from ' || username ELSE '' END || %s\n  FROM yubikeys WHERE %s;\n" \
        "$updated" "$user" "$kept" "$same"
    printf 'SELECT %s\n WHERE NOT EXISTS (SELECT 1 FROM yubikeys WHERE %s)\n   AND EXISTS (SELECT 1 FROM yubikeys WHERE tokenId = %s OR userId = %s);\n' \
        "$replaced" "$same" "$pub" "$priv"
}

# Read an export file ($1) as standard CSV (quoted fields may hold commas,
# doubled quotes and line breaks) and print, NUL-separated, the number of
# columns its header has, then for each row: its line number, its number of
# fields, and its first 12 fields (padded). The first row must be the export
# header, or that of an export made before 1.8.0 (11 columns, no label).
# "@@end" follows the last row, so a reader can tell a complete parse from a
# failed one.
parse_export_csv() {
    perl -e '
        my ($prog, $file, $header, $old_header) = @ARGV;
        open(my $in, "<", $file) or die "$prog: error: cannot read $file: $!\n";
        binmode $in;
        binmode STDOUT;     # the fields go out as read, whatever PERL_UNICODE says
        my $data = do { local $/; <$in> };
        pos($data) = 0;
        my ($line, $have_header) = (1, 0);
        while (pos($data) < length $data) {
            my ($start, @f) = ($line);
            while (1) {
                if ($data =~ /\G"((?:[^"]|"")*)"/gc) {
                    my $v = $1;
                    $line += ($v =~ tr/\n//);
                    $v =~ s/""/"/g;
                    push @f, $v;
                } else {
                    $data =~ /\G([^",\r\n]*)/gc;
                    push @f, $1;
                }
                next if $data =~ /\G,/gc;
                if ($data =~ /\G\r?\n/gc) { $line++; last }
                last if pos($data) >= length $data;
                die "$prog: error: $file line $start: malformed CSV (a quote inside an unquoted field, or an unterminated quoted field)\n";
            }
            next if @f == 1 && $f[0] eq "";              # blank line
            if (!$have_header) {
                my $h = join(",", @f);
                $h eq $header || $h eq $old_header
                    or die "$prog: error: $file is not an export file; its first line must be:\n  $header\n";
                print scalar(@f), "\0";
                $have_header = 1;
                next;
            }
            my $n = @f;
            $#f = 11;
            print join("\0", $start, $n, map { $_ // "" } @f), "\0";
        }
        $have_header or die "$prog: error: $file is empty\n";
        print "\@\@end\0";
    ' "$PROG" "$1" "$EXPORT_COLUMNS" "$OLD_EXPORT_COLUMNS"
}

# Read a value from the terminal. $1 = variable name, $2 = prompt, $3 = "secret"
# to turn off echo.
prompt_value() {
    local __var=$1 __prompt=$2 __val
    [[ -t 0 ]] || die "missing value for: $__prompt (no terminal to prompt on; pass it as an option)"
    if [[ ${3-} == secret ]]; then
        read -rsp "$__prompt: " __val; echo >&2
    else
        read -rp "$__prompt: " __val
    fi
    printf -v "$__var" '%s' "$__val"
}

# Like prompt_value, but with no terminal the value is read as the next line
# of standard input, so a script can pipe values in.
read_value() {
    if [[ -t 0 ]]; then
        prompt_value "$@"
    else
        IFS= read -r "$1" || [[ -n ${!1} ]] || die "standard input ended before the value for: $2"
    fi
}

# Check a password and OTP against the user's row the way Radiator's
# AuthBy SQLYUBIKEY does (Radius::AuthYUBIKEYGENERIC::checkYubikey), with
# CheckSecretId set. Reads from stdin: the password, the OTP, then the rows
# from db_export_json for the user and the OTP's public ID. Prints one line
# per check, and writes the verdict to file descriptor 3: "accept COUNTER
# SESSION [unchecked]" or "reject REASONS". Never prints the AES key or the
# private ID.
#   $1 program name  $2 username  $3 the OTP's public ID
#   $4 1 if Radiator's configuration has Require2Factor, else 0
verify_otp() {
    perl -MJSON::PP -MMIME::Base64 -MDigest::SHA -MCrypt::Rijndael -e '
        # Bytes in and out, as add and import hash them, whatever PERL_UNICODE
        # or PERL5OPT say: undo -CA on the arguments, and -CS on the handles.
        utf8::encode($_) for grep { utf8::is_utf8($_) } @ARGV;
        binmode STDIN; binmode STDOUT;
        my ($prog, $user, $pub, $two_factor) = @ARGV;
        chomp(my $pw = <STDIN> // "");
        chomp(my $otp = <STDIN> // "");
        my $json = do { local $/; <STDIN> } // "";
        my $rows = $json =~ /\S/ ? JSON::PP->new->decode($json) : [];   # bytes, like $user and $pw
        open(my $res, ">&=", 3) or die "$prog: error: cannot report the result\n";
        binmode $res;
        sub show { printf "  %-17s %s\n", "$_[0]:", $_[1] }

        # Radiator checks a password against a stored one as check_plain_password
        # does. Returns undef for the formats this check does not implement.
        sub password_matches {
            my ($pw, $s) = @_;
            if ($s =~ /^\{SS?HA\}(.*)/si) {
                my ($hash, $salt) = unpack("a20a*", decode_base64($1));
                return $hash eq Digest::SHA::sha1($pw . $salt);
            }
            if ($s =~ /^\{SS?HA(256|384|512)\}(.*)/si) {
                my ($bits, $hash, $salt) = ($1, unpack("a" . $1 / 8 . "a*", decode_base64($2)));
                return $hash eq Digest::SHA->new($bits)->add($pw . $salt)->digest;
            }
            return crypt($pw, $1) eq $1 if $s =~ /^\{crypt\}(.*)/si;
            return undef if $s =~ /^\{(PBKDF2|mysql|mssql|nthash|dechpwd|MD5|NS-MTA-MD5|OSC-pw-hook|rcrypt)\}/i
                         || $s =~ /^(md5|sha1)\$[0-9a-f]{5}\$/i;
            return crypt($pw, $s) eq $s if $s =~ /^\$(1|[56]|2[axy])\$/;
            $s =~ s/^\{clear\}//;
            return $pw eq $s;
        }

        my ($r) = grep { $_->{username} eq $user && $_->{tokenid} eq $pub } @$rows;
        if (!$r) {
            my @keys = map { $_->{tokenid} } grep { $_->{username} eq $user } @$rows;
            my $other = grep { $_->{tokenid} eq $pub } @$rows;
            print $res "reject ", !@keys ? "$user is not in the database" . ($other ? "; YubiKey $pub belongs to another user" : "")
                : $other ? "YubiKey $pub belongs to another user; ${user}\x27s YubiKeys: @keys"
                : "$user has no YubiKey $pub; their YubiKeys: @keys", "\n";
            exit;
        }
        my (@fail, $unchecked, $ctr, $use);

        # The label only names the YubiKey; Radiator never reads it.
        show("label", $r->{label}) if length($r->{label} // "");

        # Radiator reads a 12-character public ID from the login, so no other
        # length is ever found in the database.
        if (length $pub != 12) {
            show("public ID", "NOT 12 characters (" . length($pub) . "); Radiator looks up only 12-character public IDs");
            push @fail, "public ID length";
        }

        # Radiator rejects the key only when active is 0 or empty; a missing
        # (NULL) value, or any other value such as "true" or "false", is active.
        my $active = $r->{active};
        if (defined $active && !$active) {
            show("active", "NO (active=$active)"); push @fail, "disabled";
        } elsif (defined $active && "$active" ne "1") {
            show("active", "yes, as Radiator treats active=$active as active (only 0 or empty disable a key)");
        } else {
            show("active", "yes");
        }

        # The static password is checked when one is entered, and always with
        # Require2Factor. An empty stored password never matches.
        my $stored = $r->{password} // "";
        if (!length $pw && !$two_factor) {
            show("static password", "not checked (none entered, and Require2Factor is off)");
        } elsif ($stored eq "" || $stored eq "{clear}") {
            show("static password", "WRONG (none is stored, and Radiator rejects an empty one)");
            push @fail, "static password";
        } else {
            my $ok = password_matches($pw, $stored);
            if (!defined $ok) {
                $unchecked = 1;
                show("static password", "not checked (stored in a format this check does not support)");
            } else {
                show("static password", $ok ? "matches" : "WRONG");
                push @fail, "static password" unless $ok;
            }
        }

        # A 32-hex-character key is hex; anything else is decoded as base64.
        my $s = $r->{secret} // "";
        my $key = $s =~ /^[0-9a-fA-F]{32}$/ ? pack("H*", $s) : decode_base64($s);
        if (length $key != 16) {
            show("OTP", "does NOT decrypt (the stored AES key is not 32 hex characters or base64 of 16 bytes)");
            push @fail, "stored AES key";
        } else {
            (my $hex = substr($otp, -32)) =~ tr/cbdefghijklnrtuv/0123456789abcdef/;
            my $plain = Crypt::Rijndael->new($key, Crypt::Rijndael::MODE_ECB())->decrypt(pack "H*", $hex);
            # CRC-16 (ISO 13239) over the whole token leaves 0xf0b8 when it is intact.
            my $crc = 0xffff;
            for my $b (unpack "C*", $plain) {
                $crc ^= $b;
                for (1 .. 8) { my $lsb = $crc & 1; $crc >>= 1; $crc ^= 0x8408 if $lsb }
            }
            my $uid;
            ($uid, $ctr, undef, undef, $use) = unpack "H12 v v C C", $plain;
            $ctr &= 0x7fff;    # the top bit only says how the OTP was triggered
            if ($crc != 0xf0b8) {
                show("OTP", "does NOT decrypt with the stored AES key (wrong key, or a mistyped OTP)");
                push @fail, "OTP";
            } else {
                show("OTP", "decrypts with the stored AES key");
                if ($uid eq ($r->{userid} // "")) {
                    show("private ID", "matches");
                } else {
                    show("private ID", "does NOT match the stored private ID"); push @fail, "private ID";
                }
                my ($dc, $dl) = ($r->{counter}, $r->{low} // 0);
                my $seen = "OTP counter $ctr, session $use; stored counter " . ($dc // "none") . ", session $dl";
                if (!defined $dc) {
                    show("replay check", "skipped, as Radiator does when no counter is stored ($seen)");
                } elsif ($ctr > $dc || ($ctr == $dc && $use > $dl)) {
                    show("replay check", "passed ($seen)");
                } else {
                    show("replay check", "FAILED, this OTP is not newer than the last one used ($seen)");
                    push @fail, "replayed OTP";
                }
            }
        }
        print $res @fail ? "reject " . join(", ", @fail) : "accept $ctr $use" . ($unchecked ? " unchecked" : ""), "\n";
    ' "$PROG" "$@"
}

# --------------------------------------------------------------------------
# Database backend interface
#
# Commands reach the database only through these db_* functions. Each one
# calls the function with the same name for $DB_BACKEND (db_run calls
# sqlite_run, and so on), so a new backend is one more set of <backend>_*
# functions:
#
#   db_require_tools     exit unless the backend's client program is installed
#   db_run               run SQL read from stdin, stopping at the first error
#   db_ensure_readable   exit unless the database exists, is up to date (see
#                        db_init) and can be read
#   db_ensure_writable   exit unless the database exists, is up to date and
#                        can be changed
#   db_init [OPTIONS]    create the yubikeys table, and for SQLite the database
#                        file, or bring a table made by an older version up
#                        to date (safe to re-run)
#   db_insert_sql        print SQL that inserts the record in the R_* globals,
#                        replacing clashing rows when REPLACE=1 or UPSERT=1
#                        (UPSERT=1 keeps the counters of a row with the same
#                        YubiKey, and first prints upsert_report_sql)
#   db_list [WHERE]      print users and keys, optionally filtered by WHERE
#   db_change SQL        run one UPDATE or DELETE and print how many rows it
#                        changed
#   db_change_sql SQL    print the SQL that db_change runs, to run it with
#                        other statements
#   db_export_json [WHERE]
#                        print every row, or those matching WHERE, as a JSON
#                        array of objects with the keys username, password,
#                        active, created, accessed (UTC text), tokenid,
#                        userid, secret, counter, low, high, label
#   db_config            print a sample Radiator <AuthBy SQLYUBIKEY> clause,
#                        and the clauses for service accounts and groups
#   db_table             run one SELECT read from stdin and print its rows as
#                        a table with a header
#   db_groups_ready read|write
#                        exit unless the database can be read (or changed)
#                        and has the service-account and group tables
#   db_service_list      print the service accounts (never their passwords)
# --------------------------------------------------------------------------

db_require_tools()   { "${DB_BACKEND}_require_tools"; }
db_run()             { "${DB_BACKEND}_run"; }
db_ensure_readable() { "${DB_BACKEND}_ensure_readable"; }
db_ensure_writable() { "${DB_BACKEND}_ensure_writable"; }
db_init()            { "${DB_BACKEND}_init" "$@"; }
db_insert_sql()      { if [[ $UPSERT == 1 ]]; then upsert_report_sql; fi; "${DB_BACKEND}_insert_sql"; }
db_list()            { "${DB_BACKEND}_list" "$@"; }
db_change()          { db_change_sql "$1" | db_run; }
db_change_sql()      { "${DB_BACKEND}_change_sql" "$1"; }
db_export_json()     { "${DB_BACKEND}_export_json" "$@"; }
db_config()          { "${DB_BACKEND}_config" "$@"; }
db_table()           { "${DB_BACKEND}_table"; }
db_groups_ready()    { "${DB_BACKEND}_groups_ready" "$@"; }
db_service_list()    { "${DB_BACKEND}_service_list"; }

# --------------------------------------------------------------------------
# SQLite backend
# --------------------------------------------------------------------------

sqlite_require_tools() {
    command -v "$SQLITE3" >/dev/null 2>&1 \
        || die "sqlite3 not found (install the sqlite3 package or set SQLITE3=/path/to/sqlite3)"
}

# Run SQL read from stdin against the database. SQL is fed on stdin, never on
# the command line, so AES keys and passwords do not appear in 'ps'. .bail
# stops at the first error, so a failed import leaves its transaction
# uncommitted and SQLite rolls it back.
# SQLITE_LOG is empty until sqlite_ensure_writable.
sqlite_run() {
    { printf '.bail on\n.timeout 5000\n%s' "$SQLITE_LOG"; cat; } | "$SQLITE3" -batch "$DB_FILE"
}

# Exit unless the database exists and this user can write to it and its
# directory (SQLite creates journal files next to the database). From then on,
# each sqlite_run writes its changes to the log. (A row that INSERT OR REPLACE
# replaces counts as deleted only with recursive_triggers.) The triggers are
# one line, as SQLite's errors name the line.
sqlite_ensure_writable() {
    [[ -f $DB_FILE ]] || die "database $DB_FILE does not exist; run '$PROG init' first"
    [[ -w $DB_FILE && -w $(dirname -- "$DB_FILE") ]] \
        || die "no write access to $DB_FILE or its directory (run with sudo?)"
    sqlite_check_table write
    SQLITE_LOG="PRAGMA recursive_triggers = ON; $(log_triggers)"
    SQLITE_LOG=${SQLITE_LOG//$'\n'/ }$'\n'
}

sqlite_ensure_readable() {
    [[ -f $DB_FILE ]] || die "database $DB_FILE does not exist; run '$PROG init' first"
    [[ -r $DB_FILE ]] || die "no read access to $DB_FILE (run with sudo?)"
    sqlite_check_table
}

# Exit unless the yubikeys table exists and has the label column (new in
# 1.8.0), and, to write, there is a change log (new in 2.3.0): 'init' adds
# them to a database made by an older version.
sqlite_check_table() {
    local state
    state=$(sqlite_run 2>&1 <<EOF
SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'yubikeys') THEN 'missing'
            WHEN NOT EXISTS (SELECT 1 FROM pragma_table_info('yubikeys') WHERE name = 'label') THEN 'old'
            WHEN '${1-}' = 'write' AND NOT EXISTS (SELECT 1 FROM sqlite_master WHERE name = 'change_log') THEN 'old'
            ELSE 'ok' END;
EOF
    ) || die "cannot read $DB_FILE: $state"
    case $state in
        ok)      ;;
        missing) die "$DB_FILE has no yubikeys table; run '$PROG init' first" ;;
        *)       die "$DB_FILE was made by an older version of $PROG; run '$PROG init' to bring it up to date" ;;
    esac
}

# The service-account and group tables, for both backends ($1 = the type for
# times, $2 = the type for the active flag). Radiator reads them through the
# view access_replies (and service_accounts for passwords); they replace
# nothing in yubikeys.
#   service_accounts  accounts that log in with a password instead of a
#                     YubiKey (svc.NAME), as {crypt} hashes
#   user_groups       groups of accounts (YubiKey users and service accounts)
#   group_members     who is in each group, by username
#   group_access      the device groups (the Identifier of the devices'
#                     <Client> clauses, or * for every device) each group
#                     may log in to, with the TACACS+ privilege level and
#                     the RADIUS reply attributes for those devices
#                     (role NULL), or with a role, whose level it then has
#   group_rules       TACACS+ command rules for a group on a device group,
#                     tried in seq order; none means every command, or the
#                     role's rule
#   roles             what a group may do on every type of device: the
#                     privilege level, and the TACACS+ command rule
#   role_names        what the devices of a platform call a role
#   platforms         whether a device with no platform gets each platform's
#                     RADIUS attributes (send); for one of the site's own, its
#                     RADIUS attributes and TACACS+ rule, with the marks
#                     <role> and <level> (both empty for a built-in one)
# The first init (no row in platforms yet) makes the roles admin and
# read-only. Later ones add only a platform that is new in this version, so
# what an admin changed stays.
groups_schema() {
    local time=$1 flag=$2 check=''
    [[ $flag == smallint ]] && check=' CHECK (active IN (0, 1))'
    cat <<EOF
CREATE TABLE IF NOT EXISTS service_accounts (
    username varchar(255) PRIMARY KEY,                  -- svc.NAME
    password text         NOT NULL,                     -- {crypt} hash
    active   $flag NOT NULL DEFAULT 1$check,
    created  $time NOT NULL DEFAULT CURRENT_TIMESTAMP,
    changed  $time NOT NULL DEFAULT CURRENT_TIMESTAMP,  -- password last set
    label    varchar(255) NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS user_groups (
    name  varchar(64)  PRIMARY KEY,
    label varchar(255) NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS group_members (
    user_group varchar(64)  NOT NULL REFERENCES user_groups (name) ON DELETE CASCADE,
    username   varchar(255) NOT NULL,
    PRIMARY KEY (user_group, username)
);
CREATE INDEX IF NOT EXISTS group_members_username ON group_members (username);
CREATE TABLE IF NOT EXISTS roles (
    name     varchar(64)  PRIMARY KEY,
    label    varchar(255) NOT NULL DEFAULT '',
    priv_lvl smallint     NOT NULL CHECK (priv_lvl BETWEEN 0 AND 15),
    rule     text         NOT NULL
);
CREATE TABLE IF NOT EXISTS role_names (
    role     varchar(64) NOT NULL REFERENCES roles (name) ON DELETE CASCADE,
    platform varchar(32) NOT NULL,
    name     varchar(64) NOT NULL,
    PRIMARY KEY (role, platform)
);
CREATE TABLE IF NOT EXISTS platforms (
    name         varchar(32) PRIMARY KEY,
    send         smallint    NOT NULL CHECK (send IN (0, 1)),
    radius_reply text        NOT NULL DEFAULT '',
    tacacs_rule  text        NOT NULL DEFAULT ''
);
INSERT INTO roles (name, priv_lvl, rule)
    SELECT * FROM (VALUES ('admin', 15, 'permit service=shell'),
                          ('read-only', 1, 'permit service=shell cmd=show')) AS v
     WHERE NOT EXISTS (SELECT 1 FROM platforms);
INSERT INTO role_names (role, platform, name)
    SELECT * FROM (VALUES ('admin', 'nxos', 'network-admin'), ('read-only', 'nxos', 'network-operator'),
                          ('admin', 'aoscx', 'administrators'), ('read-only', 'aoscx', 'operators'),
                          ('admin', 'panos', 'superuser'), ('read-only', 'panos', 'superreader')) AS v
     WHERE NOT EXISTS (SELECT 1 FROM platforms);
INSERT INTO platforms (name, send)
    VALUES ('ios', 1), ('nxos', 1), ('asa', 0), ('junos', 1), ('aoscx', 1), ('panos', 1), ('infoblox', 1), ('wti', 1)
    ON CONFLICT (name) DO NOTHING;
CREATE TABLE IF NOT EXISTS group_access (
    user_group   varchar(64) NOT NULL REFERENCES user_groups (name) ON DELETE CASCADE,
    device_group varchar(64) NOT NULL,
    priv_lvl     smallint    NOT NULL CHECK (priv_lvl BETWEEN 0 AND 15),
    radius_reply text        NOT NULL DEFAULT '',
    role         varchar(64) REFERENCES roles (name),
    PRIMARY KEY (user_group, device_group)
);
CREATE TABLE IF NOT EXISTS group_rules (
    user_group   varchar(64) NOT NULL,
    device_group varchar(64) NOT NULL,
    seq          integer     NOT NULL CHECK (seq > 0),
    rule         text        NOT NULL,
    PRIMARY KEY (user_group, device_group, seq),
    FOREIGN KEY (user_group, device_group) REFERENCES group_access (user_group, device_group) ON DELETE CASCADE
);
EOF
}

# The bodies of the two views that Radiator reads.
#
# role_replies has what each role gets on each platform: one row for each, and
# one with no platform (''), for a device whose platform Radiator doesn't
# know.
#   allowed       0 when the platform needs a name for the role and there is
#                 none: the role may not log in there
#   radius_reply  the platform's RADIUS attributes; with no platform, those of
#                 every platform that platforms.send has on
#   shared        the platform's part of that
#   tacacs_rules  only with no platform: the first TACACS+ rules, for a login's
#                 exec authorization. A request names its own service, and a
#                 Nexus asks for shell:roles*, so they answer every platform
#                 right, and TACACS+ needs no platform.
# A platform of the site's own is in own: its texts, with the role's level and
# name in place of the marks, or NULL when it needs a name and there is none.
# They win over those of a built-in platform with the same name, which a later
# release may bring: its rule comes first, and its reply is the only one.
# In a reply for every platform, the Nexus role is optional (*): IOS reads the
# same attribute, and refuses a login with a role it must understand.
# Service-Type belongs to no vendor, and a device must take a value that it
# doesn't support for a reject (RFC 2865, 5.6): so asa, which needs it, starts
# off.
role_replies_sql() {
    cat <<EOF
WITH named AS (
    SELECT r.name AS role, r.priv_lvl, r.rule,
           max(CASE WHEN n.platform = 'nxos' THEN n.name END) AS nxos,
           max(CASE WHEN n.platform = 'junos' THEN n.name END) AS junos,
           max(CASE WHEN n.platform = 'aoscx' THEN n.name END) AS aoscx,
           max(CASE WHEN n.platform = 'panos' THEN n.name END) AS panos,
           max(CASE WHEN n.platform = 'infoblox' THEN n.name END) AS infoblox
      FROM roles r LEFT JOIN role_names n ON n.role = r.name
     GROUP BY r.name, r.priv_lvl, r.rule),
own AS (
    SELECT role, platform, replace(replace(radius_reply, '<level>', level), '<role>', name) AS reply,
           replace(replace(tacacs_rule, '<level>', level), '<role>', name) AS rule
      FROM (SELECT r.name AS role, p.name AS platform, p.radius_reply, p.tacacs_rule, CAST(r.priv_lvl AS text) AS level,
                   coalesce(n.name, CASE WHEN p.radius_reply || p.tacacs_rule NOT LIKE '%<role>%' THEN '' END) AS name
              FROM roles r CROSS JOIN platforms p LEFT JOIN role_names n ON n.role = r.name AND n.platform = p.name
             WHERE p.radius_reply || p.tacacs_rule <> '') AS t),
replies AS (
    SELECT role, 1 AS seq, 'ios' AS platform, 'cisco-avpair="shell:priv-lvl=' || priv_lvl || '"' AS reply FROM named
    UNION ALL SELECT role, 2, 'nxos', 'cisco-avpair="shell:roles=\"' || nxos || '\""' FROM named
    UNION ALL SELECT role, 3, 'asa', 'Service-Type=' || CASE WHEN priv_lvl = 15 THEN 'Administrative-User' ELSE 'NAS-Prompt-User' END
                                     || ',Cisco-VPN-Privilege-Level=' || priv_lvl FROM named
    UNION ALL SELECT role, 4, 'junos', 'Juniper-Local-User-Name="' || junos || '"' FROM named
    UNION ALL SELECT role, 5, 'aoscx', 'Aruba-Admin-Role="' || aoscx || '"' FROM named
    UNION ALL SELECT role, 6, 'panos', 'PaloAlto-Admin-Role="' || panos || '"' FROM named
    UNION ALL SELECT role, 7, 'infoblox', 'Infoblox-Group-Info="' || infoblox || '"' FROM named
    UNION ALL SELECT role, 8, 'wti', 'WTI-Super=' || CASE WHEN priv_lvl = 15 THEN 3 WHEN priv_lvl >= 10 THEN 2
                                                          WHEN priv_lvl >= 5 THEN 1 ELSE 0 END FROM named
    UNION ALL SELECT role, 9, 'linux', '' FROM named
    UNION ALL SELECT role, 99, platform, reply FROM own),
shares AS (
    SELECT role, seq, platform, reply, replace(reply, 'shell:roles=', 'shell:roles*') AS shared FROM replies
     WHERE seq = 99 OR platform NOT IN (SELECT platform FROM own))
SELECT role, platform, CASE WHEN reply IS NULL THEN 0 ELSE 1 END AS allowed, reply AS radius_reply, shared,
       '' AS tacacs_rules
  FROM shares
UNION ALL
SELECT n.role, '', 1,
       coalesce((SELECT string_agg(s.shared, ',' ORDER BY s.seq, s.platform$SORT_C) FROM shares s JOIN platforms p ON p.name = s.platform
                  WHERE s.role = n.role AND p.send = 1 AND s.shared <> ''), ''), '',
       'OSC-Authorize-Group="permit service=shell cmd[*=] {priv-lvl=' || n.priv_lvl
       || coalesce(' shell:roles*' || n.nxos, '') || '}"'
       || coalesce((SELECT string_agg(',OSC-Authorize-Group="' || o.rule || '"', '' ORDER BY o.platform$SORT_C) FROM own o
                     WHERE o.role = n.role AND o.rule <> ''), '')
       || coalesce(',OSC-Authorize-Group="permit service=junos-exec {local-user-name=' || n.junos || '}"', '')
       || coalesce(',OSC-Authorize-Group="permit service=PaloAlto {PaloAlto-Admin-Role=' || n.panos || '}"', '')
       || coalesce(',OSC-Authorize-Group="permit service=infoblox {infoblox-admin-group=' || n.infoblox || '}"', '')
       || ',OSC-Authorize-Group="permit service=wti {priv-lvl=' || n.priv_lvl || '}"'
  FROM named n;
EOF
}

# access_replies: one row for each account that can log
# in (it has a YubiKey that Radiator counts as active, whose active is not 0
# or empty, or it is an active service account), group it is in, and device
# group that group may use, with what Radiator replies. So disabling an
# account also ends its TACACS+ authorizations, in sessions already open.
# tacacs_reply holds the rules Radiator's <ServerTACACSPLUS> applies
# (AuthorizeGroupAttr OSC-Authorize-Group): first the privilege level, for a
# login's exec authorization (cmd* or an empty cmd=), or the role's
# tacacs_rules, then the group's command rules, or when it has none, the
# role's rule, or a rule that allows every command. The first rule that
# matches decides, and a request no rule matches is denied. radius_reply is,
# with a role, the one for a device with no platform. An access whose role is
# gone gives nothing (SQLite doesn't check foreign keys).
access_replies_sql() {
    cat <<'EOF'
SELECT m.username, a.user_group, a.device_group, coalesce(o.priv_lvl, a.priv_lvl) AS priv_lvl,
       coalesce(r.radius_reply, a.radius_reply) AS radius_reply,
       coalesce(r.tacacs_rules, 'OSC-Authorize-Group="permit service=shell cmd[*=] {priv-lvl=' || a.priv_lvl || '}"')
       || coalesce((SELECT ',' || string_agg('OSC-Authorize-Group="' || g.rule || '"', ',' ORDER BY g.seq)
                      FROM group_rules g
                     WHERE g.user_group = a.user_group AND g.device_group = a.device_group),
                   ',OSC-Authorize-Group="' || coalesce(o.rule, 'permit service=shell') || '"') AS tacacs_reply,
       a.role
  FROM group_members m JOIN group_access a ON a.user_group = m.user_group
       LEFT JOIN roles o ON o.name = a.role
       LEFT JOIN role_replies r ON r.role = a.role AND r.platform = ''
 WHERE (a.role IS NULL OR o.name IS NOT NULL)
   AND (EXISTS (SELECT 1 FROM yubikeys y
                 WHERE y.username = m.username AND coalesce(CAST(y.active AS text), '1') NOT IN ('0', ''))
        OR EXISTS (SELECT 1 FROM service_accounts s WHERE s.username = m.username AND s.active = 1));
EOF
}

# --------------------------------------------------------------------------
# The change log: the table change_log has one line for each change of an
# account, a group, an access, a role or a platform: when, by whom, and what.
# It never has a PIN, a password, an AES key or a private ID, nor a hash of
# one. The counters and access times, which each login saves, are no change.
#
# Triggers write it, so a line is in the same transaction as its change. In
# PostgreSQL they are part of the schema, so a change made with psql is in
# the log too. In SQLite they are temporary, in this script's own connection
# (sqlite_ensure_writable): Radiator and partition mode, which write to the
# file too, make no lines, and nor does sqlite3 used by hand. log_triggers
# has both kinds, from one text for each table.
#
# An admin owns the tables in PostgreSQL, and can turn a trigger off: the log
# is a record, not proof.
# --------------------------------------------------------------------------

# change_log itself ($1 = the type for times, $2 = the definition of id,
# $3 = the default of by_user). Lines sort by id.
log_schema() {
    cat <<EOF
CREATE TABLE IF NOT EXISTS change_log (
    id      $2,
    time    $1 NOT NULL DEFAULT CURRENT_TIMESTAMP,
    by_user text NOT NULL$3,
    action  varchar(16) NOT NULL,   -- add, change, delete, clear or restore
    object  varchar(16) NOT NULL,   -- yubikey, service, group, member, access, rule, role, platform, admin, log or database
    name    text NOT NULL,
    detail  text NOT NULL DEFAULT ''
);
EOF
}

# Print the triggers of every table in the log. A text below is SQL for a
# part of a line, where @ stands for the row (NEW or OLD); each part of a
# detail starts with ', '.
log_triggers() {
    local on label was_label
    label="CASE WHEN @.label = '' THEN '' ELSE ', label: ' || @.label END"
    was_label="CASE WHEN NEW.label = OLD.label THEN '' WHEN NEW.label = '' THEN ', label removed' ELSE ', label: ' || NEW.label END"
    on="coalesce(CAST(@.active AS text), '1') NOT IN ('0', '')"     # as in access_replies
    log_trigger yubikeys yubikey "@.username || ' ' || @.tokenId" \
        "CASE WHEN $on THEN ', active' ELSE ', inactive' END || CASE WHEN @.password = '' THEN ', no PIN' ELSE ', with a PIN' END || $label" \
        "CASE WHEN NEW.userId <> OLD.userId OR (NEW.secret <> OLD.secret AND length(NEW.secret) = length(OLD.secret)) THEN ', key set'
              WHEN NEW.secret <> OLD.secret THEN ', key stored again, as ' || CASE length(NEW.secret) WHEN 32 THEN 'hex' ELSE 'base64' END
              ELSE '' END
         || CASE WHEN NEW.password = OLD.password THEN '' WHEN NEW.password = '' THEN ', PIN removed' ELSE ', PIN set' END
         || $(log_active "$on") || $was_label" \
        "username, password, active, tokenId, userId, secret, label"
    log_trigger service_accounts service "@.username" \
        "CASE WHEN $on THEN ', active' ELSE ', inactive' END || $label" \
        "CASE WHEN NEW.password <> OLD.password THEN ', password set' ELSE '' END || $(log_active "$on") || $was_label"
    log_trigger user_groups group "@.name" "$label" "$was_label"
    log_trigger group_members member "@.username || ' in ' || @.user_group" "''" "''"
    log_trigger group_access access "@.user_group || ' on ' || @.device_group" \
        "$(log_access @)" \
        "CASE WHEN $(log_access NEW) <> $(log_access OLD)
              THEN $(log_access NEW) || ' (was ' || substr($(log_access OLD), 3) || ')' ELSE '' END" \
        '' "$(log_access @)"
    log_trigger group_rules rule "@.user_group || ' on ' || @.device_group || ' ' || @.seq" "', ' || @.rule" \
        "CASE WHEN NEW.rule <> OLD.rule THEN ', ' || NEW.rule || ' (was ' || OLD.rule || ')' ELSE '' END" \
        '' "', ' || @.rule"
    log_trigger roles role "@.name" "', level ' || @.priv_lvl || ', ' || @.rule || $label" \
        "CASE WHEN NEW.priv_lvl <> OLD.priv_lvl THEN ', level ' || NEW.priv_lvl || ' (was ' || OLD.priv_lvl || ')' ELSE '' END
         || CASE WHEN NEW.rule <> OLD.rule THEN ', ' || NEW.rule || ' (was ' || OLD.rule || ')' ELSE '' END || $was_label"
    # A role's names are part of the role. They go with it: no line for each.
    LOG_ACTION=change LOG_ONLY_IF="EXISTS (SELECT 1 FROM roles r WHERE r.name = @.role)" \
        log_trigger role_names role "@.role" "', ' || @.platform || ' name: ' || @.name" \
        "CASE WHEN NEW.name <> OLD.name THEN ', ' || NEW.platform || ' name: ' || NEW.name || ' (was ' || OLD.name || ')' ELSE '' END" \
        '' "', ' || @.platform || ' name removed'"
    log_trigger platforms platform "@.name" "$(log_send @) || $(log_text @ radius_reply 'RADIUS reply') || $(log_text @ tacacs_rule 'TACACS+ rule')" \
        "CASE WHEN NEW.send <> OLD.send THEN $(log_send NEW) ELSE '' END
         || $(log_text_change radius_reply 'RADIUS reply') || $(log_text_change tacacs_rule 'TACACS+ rule')"
}

log_active() {
    printf "CASE WHEN (%s) = (%s) THEN '' WHEN %s THEN ', enabled' ELSE ', disabled' END" "${1//@/NEW}" "${1//@/OLD}" "${1//@/NEW}"
}
log_access() {
    printf "CASE WHEN %s.role IS NOT NULL THEN ', role ' || %s.role ELSE ', level ' || %s.priv_lvl || CASE WHEN %s.radius_reply = '' THEN '' ELSE ', RADIUS reply ' || %s.radius_reply END END" \
        "$1" "$1" "$1" "$1" "$1"
}
log_send() {
    printf "CASE WHEN %s.send = 1 THEN ', on' ELSE ', off' END" "$1"
}
# A text that may be empty: log_text ROW COLUMN WHAT, log_text_change COLUMN WHAT.
log_text() {
    printf "CASE WHEN %s.%s = '' THEN '' ELSE ', %s ' || %s.%s END" "$1" "$2" "$3" "$1" "$2"
}
log_text_change() {
    printf "CASE WHEN NEW.%s = OLD.%s THEN '' ELSE ', %s ' || CASE WHEN NEW.%s = '' THEN 'removed' ELSE NEW.%s END || CASE WHEN OLD.%s = '' THEN '' ELSE ' (was ' || OLD.%s || ')' END END" \
        "$1" "$1" "$2" "$1" "$1" "$1" "$1"
}

# log_trigger TABLE OBJECT NAME ADDED CHANGED [COLUMNS [DELETED]]: the
# triggers of one table: the texts of the line for a row that is added, changed
# (none when nothing in the text changed; only COLUMNS count, if given) or
# deleted. LOG_ACTION is the action to write, if not the real one, and
# LOG_ONLY_IF a condition for a line.
log_trigger() {
    local table=$1 object=$2 name=$3 added=$4 changed=$5 columns=${6-} deleted=${7-"''"} by_col='' by_val='' add change delete
    local if=${LOG_ONLY_IF:-1 = 1}
    if [[ $DB_BACKEND == sqlite ]]; then by_col='by_user, ' by_val="$(sql_quote "$(log_by)"), "; fi
    changed="CASE WHEN ${name//@/NEW} <> ${name//@/OLD} THEN ', was ' || ${name//@/OLD} ELSE '' END || $changed"
    printf -v add "INSERT INTO change_log (%saction, object, name, detail)\n    SELECT %s'%s', '%s', %s, substr(%s, 3) WHERE %s;" \
        "$by_col" "$by_val" "${LOG_ACTION:-add}" "$object" "${name//@/NEW}" "${added//@/NEW}" "${if//@/NEW}"
    printf -v delete "INSERT INTO change_log (%saction, object, name, detail)\n    SELECT %s'%s', '%s', %s, substr(%s, 3) WHERE %s;" \
        "$by_col" "$by_val" "${LOG_ACTION:-delete}" "$object" "${name//@/OLD}" "${deleted//@/OLD}" "${if//@/OLD}"
    printf -v change "INSERT INTO change_log (%saction, object, name, detail)\n    SELECT %s'change', '%s', %s, substr(c.detail, 3)\n      FROM (SELECT %s AS detail) AS c WHERE c.detail <> '';" \
        "$by_col" "$by_val" "$object" "${name//@/NEW}" "$changed"
    if [[ $DB_BACKEND == sqlite ]]; then
        printf 'CREATE TEMP TRIGGER log_%s_add AFTER INSERT ON main.%s BEGIN\n    %s\nEND;\n' "$table" "$table" "$add"
        printf 'CREATE TEMP TRIGGER log_%s_delete AFTER DELETE ON main.%s BEGIN\n    %s\nEND;\n' "$table" "$table" "$delete"
        printf 'CREATE TEMP TRIGGER log_%s_change AFTER UPDATE%s ON main.%s BEGIN\n    %s\nEND;\n' \
            "$table" "${columns:+ OF $columns}" "$table" "$change"
        return
    fi
    cat <<EOF
CREATE OR REPLACE FUNCTION log_$table() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path = :"yubikeys_schema", pg_temp AS \$\$
BEGIN
    IF current_setting('yubikey.log', true) = 'off' THEN RETURN NULL; END IF;
    IF TG_OP = 'TRUNCATE' THEN
    INSERT INTO change_log (action, object, name, detail) VALUES ('delete', '$object', 'all', 'every row of $table (TRUNCATE)');
    ELSIF TG_OP = 'INSERT' THEN
    $add
    ELSIF TG_OP = 'DELETE' THEN
    $delete
    ELSE
    $change
    END IF;
    RETURN NULL;
END
\$\$;
REVOKE ALL ON FUNCTION log_$table() FROM PUBLIC;
CREATE OR REPLACE TRIGGER log_$table AFTER INSERT OR UPDATE${columns:+ OF $columns} OR DELETE ON $table
    FOR EACH ROW EXECUTE FUNCTION log_$table();
CREATE OR REPLACE TRIGGER log_${table}_all AFTER TRUNCATE ON $table FOR EACH STATEMENT EXECUTE FUNCTION log_$table();
EOF
}

# Who makes the changes: for SQLite, the user, or the one who ran sudo. For
# PostgreSQL, it is the database login, and then, in brackets, the user who ran
# sudo, as sudo names it (pg_psql passes that on).
log_by() {
    if [[ -n ${SUDO_USER-} && $SUDO_USER != *[[:cntrl:]]* ]]; then printf '%s' "$SUDO_USER"; else id -un; fi
}

# Table definition from the original example, with a label column. The
# username index speeds up Radiator's lookups by user. The trigger is
# explained at pg_schema.
sqlite_schema() {
    cat <<'EOF'
CREATE TABLE IF NOT EXISTS yubikeys (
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
    label    varchar(255) not null default '',   -- describes the YubiKey; Radiator ignores it
    primary key (userId)
);
CREATE INDEX IF NOT EXISTS yubikeys_username ON yubikeys (username);
CREATE TRIGGER IF NOT EXISTS yubikeys_counters_forward
BEFORE UPDATE OF counter, low ON yubikeys
FOR EACH ROW WHEN NEW.counter < OLD.counter OR (NEW.counter = OLD.counter AND NEW.low <= OLD.low)
BEGIN
    SELECT RAISE(ABORT, 'counter violation: this YubiKey already used this OTP or a later one');
END;
EOF
    groups_schema datetime boolean
    log_schema datetime 'integer PRIMARY KEY AUTOINCREMENT' ''
    # The views are made again on every init, so older ones are replaced.
    printf 'DROP VIEW IF EXISTS access_replies;\nDROP VIEW IF EXISTS role_replies;\nCREATE VIEW role_replies AS\n'
    role_replies_sql
    printf 'CREATE VIEW access_replies AS\n'
    access_replies_sql
}

# 1 when the table platforms has the columns for the site's own (new in 2.4.0).
sqlite_has_own() {
    echo "SELECT count(*) FROM pragma_table_info('platforms') WHERE name = 'tacacs_rule';" | sqlite_run
}

# Create the database directory and file, then the table. Options: --owner.
sqlite_init() {
    local owner=
    while [[ $# -gt 0 ]]; do
        case $1 in
            -o|--owner) owner=${2:?--owner needs USER[:GROUP]}; shift 2 ;;
            *) die "init: unknown option '$1'" ;;
        esac
    done

    local dir created_file=0
    dir=$(dirname -- "$DB_FILE")
    if [[ ! -d $dir ]]; then
        { mkdir -p -- "$dir" && chmod 0750 -- "$dir"; } || die "cannot create $dir (run with sudo?)"
        info "Created directory $dir"
    fi
    [[ -w $dir ]] || die "no write access to $dir (run with sudo?)"
    [[ -e $DB_FILE ]] || created_file=1

    local had_groups=1 had_log=1
    if [[ $created_file == 0 ]]; then
        had_groups=$(echo "SELECT count(*) FROM sqlite_master WHERE name = 'service_accounts';" | sqlite_run)
        had_log=$(echo "SELECT count(*) FROM sqlite_master WHERE name = 'change_log';" | sqlite_run)
        # One made by 2.3.0 has no columns for platforms of the site's own.
        # They come first: the new view reads them at the next login.
        if [[ $had_log == 1 && $(sqlite_has_own) == 0 ]]; then
            printf "BEGIN;\nALTER TABLE platforms ADD COLUMN radius_reply text NOT NULL DEFAULT '';\nALTER TABLE platforms ADD COLUMN tacacs_rule text NOT NULL DEFAULT '';\nCOMMIT;\n" \
                | sqlite_run
            info "Added the columns for platforms of your own"
        fi
    fi
    sqlite_schema | sqlite_run
    if [[ $had_groups == 0 ]]; then info "Added the service-account and group tables"; fi
    if [[ $created_file == 1 ]]; then
        chmod 0640 -- "$DB_FILE"
    fi
    # A table made before 1.8.0 has no label column. SQLite has no ADD
    # COLUMN IF NOT EXISTS, and adds the column at the end, as CREATE does.
    if [[ $(echo "SELECT count(*) FROM pragma_table_info('yubikeys') WHERE name = 'label';" | sqlite_run) == 0 ]]; then
        echo "ALTER TABLE yubikeys ADD COLUMN label varchar(255) not null default '';" | sqlite_run
        info "Added the label column to the yubikeys table"
    fi
    # One made before 2.3.0 has no roles.
    if [[ $(echo "SELECT count(*) FROM pragma_table_info('group_access') WHERE name = 'role';" | sqlite_run) == 0 ]]; then
        echo "ALTER TABLE group_access ADD COLUMN role varchar(64) REFERENCES roles (name);" | sqlite_run
    fi
    if [[ $had_log == 0 ]]; then info "Added the change log, the roles and the platforms"; fi

    if [[ -n $owner ]]; then
        chown -- "$owner" "$dir" "$DB_FILE"
        info "Set owner of $dir and $DB_FILE to $owner"
    else
        warn "Radiator needs write access to $DB_FILE and its directory to update OTP counters;" \
             "re-run with --owner <radiator-user>[:group] if Radiator does not run as $(id -un)"
    fi
    info "Database ready: $DB_FILE"
}

# Print the INSERT statement for the record held in the R_* globals.
# tokenId = public ID (modhex), userId = private ID (hex). The accessed column
# starts empty and is filled in by Radiator's UpdateQuery. When restoring an
# export, created, accessed and the counters come from the export.
sqlite_insert_sql() {
    local verb=INSERT created=CURRENT_TIMESTAMP accessed="''" counter=0 low=0 high=0
    local user pw pub priv secret label same
    [[ $REPLACE == 1 ]] && verb="INSERT OR REPLACE"
    if [[ $RESTORE == 1 ]]; then
        [[ -z $R_CREATED ]] || sql_quote_to created "$R_CREATED"
        sql_quote_to accessed "$R_ACCESSED"
        counter=$R_COUNTER low=$R_LOW high=$R_HIGH
    fi
    sql_quote_to user "$R_USER"; sql_quote_to pw "$R_PASSWORD"
    sql_quote_to pub "$R_PUB"; sql_quote_to priv "$R_PRIV"; sql_quote_to secret "$R_SECRET"
    label_sql_to label

    if [[ $RESTORE == 1 && $REPLACE == 1 ]]; then
        # Restoring over existing rows: keep whichever counters are ahead, the
        # export's or those of a row being replaced, so a restore never lets
        # an already used OTP be accepted again.
        printf 'INSERT OR REPLACE INTO yubikeys (username, password, active, created, accessed, tokenId, userId, secret, counter, low, high, label)\n'
        printf 'SELECT %s, %s, %s, %s, m.accessed, %s, %s, %s, m.counter, m.low, m.high, %s FROM (\n' \
            "$user" "$pw" "$R_ACTIVE" "$created" "$pub" "$priv" "$secret" "$label"
        printf '    SELECT %s AS counter, %s AS low, %s AS high, %s AS accessed\n' "$counter" "$low" "$high" "$accessed"
        printf '    UNION ALL SELECT coalesce(counter, 0), coalesce(low, 0), coalesce(high, 0), accessed FROM yubikeys WHERE tokenId = %s OR userId = %s\n' "$pub" "$priv"
        printf '    ORDER BY counter DESC, low DESC, accessed DESC LIMIT 1) AS m;\n'
    elif [[ $UPSERT == 1 ]]; then
        # Update a row with the same YubiKey, which keeps its times and
        # counters. Rows that clash on the public or private ID are replaced,
        # counters reset.
        same_key_sql_to same
        printf 'UPDATE yubikeys SET username = %s, password = %s, active = %s, secret = %s, label = %s\n WHERE %s;\n' \
            "$user" "$pw" "$R_ACTIVE" "$secret" "$label" "$same"
        printf 'INSERT OR REPLACE INTO yubikeys (username, password, active, created, accessed, tokenId, userId, secret, counter, low, high, label)\n'
        printf "SELECT %s, %s, %s, CURRENT_TIMESTAMP, '', %s, %s, %s, 0, 0, 0, %s\n WHERE NOT EXISTS (SELECT 1 FROM yubikeys WHERE %s);\n" \
            "$user" "$pw" "$R_ACTIVE" "$pub" "$priv" "$secret" "$label" "$same"
    else
        printf "%s INTO yubikeys (username, password, active, created, accessed, tokenId, userId, secret, counter, low, high, label) VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s);\n" \
            "$verb" "$user" "$pw" "$R_ACTIVE" "$created" "$accessed" "$pub" "$priv" "$secret" "$counter" "$low" "$high" "$label"
    fi
}

# 'list' never selects the AES key or password.
sqlite_list() {
    {
        printf '.headers on\n.mode column\n'
        printf 'SELECT username, tokenId AS public_id, active, created, accessed, counter, label\n'
        printf '  FROM yubikeys %s ORDER BY username, tokenId;\n' "${1-}"
    } | sqlite_run
}

# Times are stored as UTC text and exported as they are.
sqlite_export_json() {
    {
        printf '.mode json\n'
        printf 'SELECT username, password, active, created, accessed, tokenId AS tokenid, userId AS userid,\n'
        printf '       secret, counter, low, high, label\n'
        printf '  FROM yubikeys %s ORDER BY username, tokenId;\n' "${1-}"
    } | sqlite_run
}

sqlite_change_sql() {
    printf '%s\nSELECT changes();\n' "$1"
}

sqlite_table() {
    { printf '.headers on\n.mode column --wrap 0\n'; cat; } | sqlite_run
}

sqlite_groups_ready() {
    if [[ $1 == write ]]; then sqlite_ensure_writable; else sqlite_ensure_readable; fi
    [[ $(echo "SELECT count(*) FROM sqlite_master WHERE name IN ('group_rules', 'access_replies', 'platforms', 'role_replies');" | sqlite_run) == 4 \
       && $(sqlite_has_own) == 1 ]] \
        || die "$DB_FILE was made by an older version of $PROG; run '$PROG init' to bring it up to date"
}

sqlite_service_list() {
    sqlite_table <<'EOF'
SELECT username, active, created, changed, label FROM service_accounts ORDER BY username;
EOF
}

# Print the clauses ServiceAccounts and GroupAccess, for the database in DSN
# ($1), as the login $2 (empty for SQLite), with the connection settings in
# $3 (lines, may be empty).
groups_config() {
    local dsn=$1 user=$2 settings=$3
    cat <<EOF

# Service accounts (svc.NAME) log in with a password from the table
# service_accounts ('$PROG service add'): the Handler for svc.* users
# uses this clause instead of the YubiKey one. NoDefault: never fall back to
# an account called DEFAULT.
<AuthBy SQL>
    Identifier       ServiceAccounts
    DBSource         $dsn
    DBUsername${user:+       $user}
    DBAuth
$settings    NoDefault
    AuthSelect       SELECT password FROM service_accounts WHERE username = ? AND active = 1
    AuthSelectParam  %0
    AuthColumnDef    0, User-Password, check
</AuthBy>

# The group check, after the YubiKey or password check of every login (with
# AuthByPolicy ContinueWhileAccept in the Handler): one of the account's
# groups must be allowed on the device's group ('$PROG access set'),
# which is the Identifier of the device's <Client> clause. The most
# privileged of those groups decides. A TACACS+ request (marked
# YubiKey-Via=tacacs by <ServerTACACSPLUS>) gets that group's name and
# command rules, for its GroupMemberAttr and AuthorizeGroupAttr; a RADIUS
# request gets the group's RADIUS reply attributes. With a role, those are the
# ones for the device's platform, the NasType of its <Client> clause (ios,
# nxos, ...), or those of every platform if it has none. No group: the login
# is rejected.
<AuthBy SQL>
    Identifier       GroupAccess
    DBSource         $dsn
    DBUsername${user:+       $user}
    DBAuth
$settings    NoCheckPassword
    NoDefault
    AuthSelect       SELECT CASE WHEN ? = 'tacacs' THEN a.user_group END, CASE WHEN ? = 'tacacs' THEN a.tacacs_reply ELSE coalesce(r.radius_reply, a.radius_reply) END FROM access_replies a LEFT JOIN role_replies r ON r.role = a.role AND r.platform = ? WHERE a.username = ? AND a.device_group IN (?, '*') AND coalesce(r.allowed, 1) = 1 ORDER BY a.priv_lvl DESC, a.device_group = '*', a.user_group$SORT_C LIMIT 1
    AuthSelectParam  %{YubiKey-Via}
    AuthSelectParam  %{YubiKey-Via}
    AuthSelectParam  %{Client:NasType}
    AuthSelectParam  %0
    AuthSelectParam  %{Client:Identifier}
    AuthColumnDef    0, OSC-Group-Identifier, reply
    AuthColumnDef    1, GENERIC, reply
</AuthBy>
EOF
}

sqlite_config() {
    cat <<EOF
# Sample Radiator <AuthBy SQLYUBIKEY> clause for $DB_FILE
# (secret stored as $SECRET_ENCODING; see the comments below)
<AuthBy SQLYUBIKEY>
    Identifier   YubiKeyLocal
    DBSource     dbi:SQLite:dbname=$DB_FILE
    DBUsername
    DBAuth

    # Columns must come back in this order: secret, active, userId,
    # counter, session_use (low), ignored (high), static_password.
    # %0 = quoted username, %3 = token (public) ID in modhex.
    AuthSelect   select secret, active, userId, counter, low, high, password from yubikeys where username=%0 and tokenId=%3

    # %0 = counter, %1 = session use, %2 = 0, %3 = quoted username,
    # %5 = Unix time, %7 = token ID in modhex. SQLite does not support
    # current_timestamp(), so %5 is used for the access time.
    UpdateQuery  update yubikeys set accessed=datetime(%5,'unixepoch'), counter=%0, low=%1, high=%2 where username=%3 and tokenId=%7

    # Require2Factor: every login is the static password/PIN followed by the
    # OTP ("1234:OTP", or "1234OTP"), and a user with no stored password is
    # always rejected. Without it the OTP alone is accepted, even for users
    # who have a password; a password is checked only if one is entered.
    Require2Factor

    # Also check that the private ID in the OTP matches userId.
    CheckSecretId

    # Never fall back to a user called DEFAULT. Radiator's YubiKey clauses
    # already don't (and look up the login's own username in any case); it
    # is written here so that it stays so.
    NoDefault
</AuthBy>
EOF
    groups_config "dbi:SQLite:dbname=$DB_FILE" '' ''
}

# --------------------------------------------------------------------------
# PostgreSQL backend
#
# psql uses the standard libpq connection settings: -d sets PGDATABASE, and
# PGHOST, PGPORT, PGUSER, PGSSLMODE and PGSERVICE are used as they are set;
# with several hosts in PGHOST, PGTARGETSESSIONATTRS defaults to read-write.
# Passwords come from ~/.pgpass, or are not needed with peer authentication
# on the local socket. This script never puts one on a command line.
#
# Roles (names set by PG_ADMIN_ROLE and PG_RADIATOR_ROLE):
#   admin role     owns the database and table. People who run this script
#                  are members of it (init-pg --admin LOGIN).
#   radiator role  Radiator's login. It can read the lookup columns and
#                  update only accessed and the counters.
# --------------------------------------------------------------------------

# Point psql at the database: -d wins, then PGDATABASE, then "yubikey". A
# libpq service (PGSERVICE) supplies its own dbname when neither is set.
pg_setup() {
    if [[ -n $DB_OPT ]]; then
        export PGDATABASE=$DB_OPT
    elif [[ -z ${PGDATABASE-} && -z ${PGSERVICE-} ]]; then
        export PGDATABASE=yubikey
    fi
    # With a primary and a standby (PGHOST=db1,db2), changes must go to
    # whichever server accepts writes.
    if [[ ${PGHOST-} == *,* && -z ${PGTARGETSESSIONATTRS-} ]]; then
        export PGTARGETSESSIONATTRS=read-write
    fi
    DB_DESC="PostgreSQL database ${PGDATABASE:-from service $PGSERVICE}"
    pg_check_name "admin role (PG_ADMIN_ROLE)" "$PG_ADMIN_ROLE"
    pg_check_name "Radiator role (PG_RADIATOR_ROLE)" "$PG_RADIATOR_ROLE"
}

# Role and database names are written into SQL as identifiers, so only
# plain lowercase names are accepted. $1 = what it is, $2 = the name.
pg_check_name() {
    [[ $2 =~ ^[a-z_][a-z0-9_]{0,62}$ ]] \
        || die "invalid $1 '$2' (use lowercase letters, digits and _, starting with a letter or _)"
}

# An admin's login may have dots too, as a Linux login such as jane.doe has:
# with peer authentication, the two must be the same.
pg_check_login() {
    [[ ${#2} -le 63 && $2 =~ ^[a-z_][a-z0-9_]*(\.[a-z0-9_]+)*$ ]] \
        || die "invalid $1 '$2' (use lowercase letters, digits and _, with single dots between them," \
               "starting with a letter or _)"
}

pg_require_tools() {
    command -v "$PSQL" >/dev/null 2>&1 \
        || die "psql not found (install the postgresql-client package or set PSQL=/path/to/psql)"
}

# Run psql on SQL read from stdin, stopping at the first error. Terse errors
# leave out PostgreSQL's DETAIL line, which would show the private ID on a
# duplicate key. The change log names the user who ran sudo, as for
# 'sudo -u postgres' (log_by). Arguments are passed to psql.
pg_psql() {
    {
        cat <<'EOF'
\set VERBOSITY terse
SET client_min_messages = warning;
SET standard_conforming_strings = on;
SET lock_timeout = '5s';
EOF
        if [[ -n ${SUDO_USER-} ]]; then printf 'SET yubikey.sudo_user = %s;\n' "$(sql_quote "$(log_by)")"; fi
        cat
    } | "$PSQL" -X -q -v ON_ERROR_STOP=1 "$@"
}

pg_run() {
    pg_psql --no-align --tuples-only
}

# Print "missing" if there is no yubikeys table, "denied" if the SQL
# condition $1 is false, "old" if the table has no label column (new in
# 1.8.0), or if the table $2 is missing ('init' adds both), and "ok"
# otherwise. Exits if psql cannot connect.
pg_table_access() {
    local out
    out=$(printf "SELECT CASE WHEN to_regclass('yubikeys') IS NULL THEN 'missing' WHEN NOT (%s) THEN 'denied'
    WHEN NOT EXISTS (SELECT FROM pg_attribute WHERE attrelid = to_regclass('yubikeys') AND attname = 'label' AND NOT attisdropped)
         OR to_regclass('%s') IS NULL THEN 'old'
    ELSE 'ok' END;\n" "$1" "${2:-yubikeys}" \
            | pg_run 2>&1) \
        || die "cannot use $DB_DESC: ${out#psql: error: }"
    printf '%s' "$out"
}

pg_old_table() {
    die "$DB_DESC was made by an older version of $PROG; run '$PROG -b pg init' to bring it up to date"
}

pg_ensure_readable() {
    local state
    state=$(pg_table_access "has_table_privilege('yubikeys', 'SELECT')") || exit 1
    case $state in
        ok)      ;;
        missing) die "$DB_DESC has no yubikeys table; run '$PROG -b pg init-pg' first" ;;
        old)     pg_old_table ;;
        *)       die "no read access to the yubikeys table in $DB_DESC (is ${PGUSER:-$(id -un)} a member of $PG_ADMIN_ROLE?)" ;;
    esac
}

pg_ensure_writable() {
    local state
    state=$(pg_table_access "has_table_privilege('yubikeys', 'INSERT')
        AND has_table_privilege('yubikeys', 'UPDATE') AND has_table_privilege('yubikeys', 'DELETE')" change_log) || exit 1
    case $state in
        ok)      ;;
        missing) die "$DB_DESC has no yubikeys table; run '$PROG -b pg init-pg' first" ;;
        old)     pg_old_table ;;
        *)       die "no write access to the yubikeys table in $DB_DESC (is ${PGUSER:-$(id -un)} a member of $PG_ADMIN_ROLE?)" ;;
    esac
}

# Table definition. It differs from the SQLite one where PostgreSQL is
# stricter: timestamps are real timestamps, accessed is NULL until the first
# login, active is a 0/1 smallint (a boolean column rejects 1), and the
# password column is text, because a {crypt} hash is longer than 64
# characters. Counters are NOT NULL because Radiator skips its replay check
# when the counter is NULL. The label describes the YubiKey for people:
# Radiator's role cannot read it. ADD COLUMN IF NOT EXISTS gives a table
# made before 1.8.0 the label column, and an older table the login_id
# column (below), without rewriting the table.
#
# The trigger refuses to save counters that do not move forward. Radiator
# reads the counters, checks the OTP, then saves them, so the same OTP sent
# to two Radiator servers (or two farm instances) at the same moment could
# pass both checks before either save. The second save now fails, and
# Radiator gives that login no answer ("Database update failed"). The
# message contains "violation" because Radiator then keeps its database
# connection instead of reconnecting. The scripts never move counters back
# with UPDATE ('--replace' deletes and inserts the row).
#
# The one save of the same counters that passes is the same login's again.
# A primary that stops (as in a switchover) while a save waits for a
# standby has saved it, but drops the connection, so Radiator saves again
# on the new primary, and without this would get no answer for a login it
# had saved. Radiator's UpdateQuery names the login with set_config
# (yubikey.login_id, a random ID from the YubiKeyConnect clause), and the
# trigger keeps that ID in login_id with the counters. Every other save,
# from the scripts or from an older Radiator clause, names none and empties
# it. Radiator's role cannot read or write login_id.
#
# Of the service-account and group tables (groups_schema), Radiator's role
# reads only the passwords of service accounts and the views access_replies
# and role_replies, which read the tables with their owner's rights.
#
# The anycast check (yubikey-anycast.sh) renews its own key every year with
# Radiator's login, through anycast_renew, which runs with its owner's
# rights. It replaces the private ID and AES key of one anycast-* row, given
# its public ID and the private ID it has now, keeping the username, PIN,
# public ID and label, and starts its counters again (deleting and
# inserting the row, as '--replace' does, so the trigger doesn't refuse
# that). It answers true when the row has the new key, also when called
# again after the answer to the first call was lost, and false when there is
# no such row. The AES key is stored as the row's was, hex or base64.
# Radiator's role can already read every AES key, so this lets it do little
# more: give the anycast check's users, which log in only from the Radiator
# servers themselves (radiator.example.conf), a key it knows. The log gets one
# line for it, not one for each of the two rows.
#
# yubikey-backup.sh runs this too, in the transaction of a restore ('schema'
# prints it), so a backup of an older version gets today's tables at once.
# There, yubikey.log is off: the log gets the restore's own line.
pg_schema() {
    cat <<EOF
-- An older database (with a yubikeys table) that has no service_accounts
-- table gets the service-account and group tables: say so.
SELECT to_regclass('service_accounts') IS NOT NULL OR to_regclass('yubikeys') IS NULL AS had_groups \\gset
SELECT to_regprocedure('anycast_renew(text, text, text, text)') IS NOT NULL OR to_regclass('yubikeys') IS NULL
    AS had_renew \\gset
SELECT to_regclass('change_log') IS NOT NULL OR to_regclass('yubikeys') IS NULL AS had_log \\gset
SELECT to_regclass('platforms') IS NULL OR EXISTS (SELECT FROM pg_attribute WHERE attrelid = to_regclass('platforms')
    AND attname = 'tacacs_rule' AND NOT attisdropped) AS had_own \\gset
CREATE TABLE IF NOT EXISTS yubikeys (
    username varchar(255) NOT NULL,
    password text         NOT NULL DEFAULT '',
    active   smallint     NOT NULL DEFAULT 1 CHECK (active IN (0, 1)),
    created  timestamptz  NOT NULL DEFAULT now(),
    accessed timestamptz,
    tokenId  varchar(60)  NOT NULL UNIQUE,   -- YubiKey public ID (modhex)
    userId   varchar(60)  PRIMARY KEY,       -- YubiKey private ID (hex)
    secret   varchar(60)  NOT NULL,          -- AES key (base64 or hex)
    counter  integer      NOT NULL DEFAULT 0,
    low      integer      NOT NULL DEFAULT 0,
    high     integer      NOT NULL DEFAULT 0,
    label    varchar(255) NOT NULL DEFAULT '',
    login_id varchar(64)  NOT NULL DEFAULT ''    -- the login that last saved the counters
);
SELECT EXISTS (SELECT FROM pg_attribute WHERE attrelid = 'yubikeys'::regclass AND attname = 'label'
               AND NOT attisdropped) AS had_label \\gset
SELECT EXISTS (SELECT FROM pg_attribute WHERE attrelid = 'yubikeys'::regclass AND attname = 'login_id'
               AND NOT attisdropped) AS had_login_id \\gset
ALTER TABLE yubikeys ADD COLUMN IF NOT EXISTS label varchar(255) NOT NULL DEFAULT '';
ALTER TABLE yubikeys ADD COLUMN IF NOT EXISTS login_id varchar(64) NOT NULL DEFAULT '';
CREATE INDEX IF NOT EXISTS yubikeys_username ON yubikeys (username);
REVOKE ALL ON yubikeys FROM PUBLIC;
GRANT SELECT (username, password, active, tokenId, userId, secret, counter, low, high)
    ON yubikeys TO $PG_RADIATOR_ROLE;
GRANT UPDATE (accessed, counter, low, high) ON yubikeys TO $PG_RADIATOR_ROLE;
CREATE OR REPLACE FUNCTION yubikeys_counters_forward() RETURNS trigger LANGUAGE plpgsql AS \$\$
DECLARE
    id text := coalesce(current_setting('yubikey.login_id', true), '');
BEGIN
    IF (NEW.counter, NEW.low) > (OLD.counter, OLD.low)
       OR ((NEW.counter, NEW.low) = (OLD.counter, OLD.low) AND id <> '' AND id = OLD.login_id) THEN
        NEW.login_id := id;
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'counter violation: YubiKey % already used this OTP or a later one', OLD.tokenId
        USING ERRCODE = 'check_violation';
END
\$\$;
CREATE OR REPLACE TRIGGER yubikeys_counters_forward
    BEFORE UPDATE OF counter, low ON yubikeys FOR EACH ROW
    EXECUTE FUNCTION yubikeys_counters_forward();
SELECT current_schema() AS yubikeys_schema \\gset
CREATE OR REPLACE FUNCTION anycast_renew(p_public_id text, p_private_id text, p_new_private_id text,
                                         p_new_aes_key text)
    RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = :"yubikeys_schema", pg_temp AS \$\$
DECLARE
    r yubikeys%ROWTYPE;
    log_was text := coalesce(current_setting('yubikey.log', true), '');
BEGIN
    IF p_new_private_id !~ '^[0-9a-f]{12}\$' OR p_new_aes_key !~ '^[0-9a-f]{32}\$' THEN
        RAISE EXCEPTION 'anycast_renew: the new private ID must be 12 hex digits, and the AES key 32';
    END IF;
    IF EXISTS (SELECT FROM yubikeys WHERE tokenId = p_public_id AND userId = p_new_private_id
               AND username LIKE 'anycast-%') THEN
        RETURN true;
    END IF;
    PERFORM set_config('yubikey.log', 'off', true);
    DELETE FROM yubikeys WHERE tokenId = p_public_id AND userId = p_private_id AND username LIKE 'anycast-%'
        RETURNING * INTO r;
    IF NOT FOUND THEN
        PERFORM set_config('yubikey.log', log_was, true);
        RETURN false;
    END IF;
    INSERT INTO yubikeys (username, password, active, created, accessed, tokenId, userId, secret, label)
        VALUES (r.username, r.password, r.active, now(), r.accessed, r.tokenId, p_new_private_id,
                CASE WHEN r.secret ~ '^[0-9a-fA-F]{32}\$' THEN p_new_aes_key
                     ELSE encode(decode(p_new_aes_key, 'hex'), 'base64') END,
                r.label);
    PERFORM set_config('yubikey.log', log_was, true);
    INSERT INTO change_log (action, object, name, detail)
        VALUES ('change', 'yubikey', r.username || ' ' || r.tokenId, 'key renewed by the anycast check');
    RETURN true;
END
\$\$;
REVOKE ALL ON FUNCTION anycast_renew(text, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION anycast_renew(text, text, text, text) TO $PG_RADIATOR_ROLE;
$(groups_schema timestamptz smallint)
ALTER TABLE group_access ADD COLUMN IF NOT EXISTS role varchar(64) REFERENCES roles (name);
ALTER TABLE platforms ADD COLUMN IF NOT EXISTS radius_reply text NOT NULL DEFAULT '',
    ADD COLUMN IF NOT EXISTS tacacs_rule text NOT NULL DEFAULT '';
CREATE OR REPLACE VIEW role_replies AS
$(role_replies_sql)
CREATE OR REPLACE VIEW access_replies AS
$(access_replies_sql)
$(log_schema timestamptz 'bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY' "
            DEFAULT session_user || coalesce(' (' || nullif(nullif(current_setting('yubikey.sudo_user', true), ''), session_user::text) || ')', '')")
$(log_triggers)
REVOKE ALL ON service_accounts, user_groups, group_members, group_access, group_rules, roles, role_names, platforms,
    change_log, role_replies, access_replies FROM PUBLIC;
GRANT SELECT (username, password, active) ON service_accounts TO $PG_RADIATOR_ROLE;
GRANT SELECT ON role_replies, access_replies TO $PG_RADIATOR_ROLE;
\\if :had_label
\\else
\\echo 'Added the label column to the yubikeys table'
\\endif
\\if :had_login_id
\\else
\\echo 'Added the login_id column to the yubikeys table'
\\endif
\\if :had_groups
\\else
\\echo 'Added the service-account and group tables'
\\endif
\\if :had_renew
\\else
\\echo 'Added the function anycast_renew, with which the anycast check renews its key'
\\endif
\\if :had_log
\\else
\\echo 'Added the change log, the roles and the platforms'
\\endif
\\if :had_own
\\else
\\echo 'Added the columns for platforms of your own'
\\endif
EOF
}

pg_init() {
    [[ $# -eq 0 ]] || die "init: unknown option '$1'"
    pg_require_version
    pg_create_table
}

# Exit unless the server runs PostgreSQL PG_MIN or later, the only versions
# this script supports. Arguments are passed to psql (init-pg uses -d
# postgres).
pg_require_version() {
    local out num ver
    [[ $PG_MIN =~ ^[0-9]+$ ]] || die "cannot read POSTGRESQL in $VERSIONS_ENV"
    out=$(echo "SELECT current_setting('server_version_num') || '|' || current_setting('server_version');" \
            | pg_psql --no-align --tuples-only "$@") \
        || die "cannot connect to PostgreSQL to check its version"
    IFS='|' read -r num ver <<<"$out"
    if ! [[ $num =~ ^[0-9]+$ ]] || (( num < PG_MIN * 10000 )); then
        die "PostgreSQL $PG_MIN or later is required (this server runs ${ver:-an unknown version})"
    fi
}

# Create the table and Radiator's grants in an existing database. Run as a
# member of the admin role (or a superuser). The table is created as the
# admin role, so that role owns it rather than whoever ran init.
pg_create_table() {
    if ! { printf 'SET ROLE %s;\n' "$PG_ADMIN_ROLE"; pg_schema; } | pg_run; then
        die "init failed; roles $PG_ADMIN_ROLE and $PG_RADIATOR_ROLE must exist and ${PGUSER:-$(id -un)} must be a member of $PG_ADMIN_ROLE (run init-pg first)"
    fi
    info "Database ready: $DB_DESC (owner $PG_ADMIN_ROLE, Radiator role $PG_RADIATOR_ROLE)"
}

# init-pg: create the roles and the database, then the table. Run as the
# postgres superuser, or a role with CREATEROLE and CREATEDB. Safe to re-run:
# existing roles and the database are kept.
pg_init_server() {
    local -a admins=()
    local set_password=0 db login
    while [[ $# -gt 0 ]]; do
        case $1 in
            -a|--admin)     admins+=("${2:?--admin needs a login role name}"); shift 2 ;;
            --set-password) set_password=1; shift ;;
            *) die "init-pg: unknown option '$1'" ;;
        esac
    done
    db=${PGDATABASE:-}
    [[ -n $db ]] || die "init-pg: name the database with -d (a service name alone is not enough)"
    pg_check_name "database name" "$db"
    for login in "${admins[@]}"; do pg_check_login "login role" "$login"; done
    if [[ $set_password == 1 && ! -t 0 ]]; then
        die "init-pg: --set-password needs a terminal to prompt on"
    fi
    pg_require_version -d postgres

    local a=$PG_ADMIN_ROLE r=$PG_RADIATOR_ROLE added
    added=$({
        printf "SELECT 'CREATE ROLE %s NOLOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '%s')\n\\\\gexec\n" "$a" "$a"
        printf "SELECT 'CREATE ROLE %s LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '%s')\n\\\\gexec\n" "$r" "$r"
        for login in "${admins[@]}"; do
            printf "SELECT '%s' WHERE NOT EXISTS (SELECT FROM (%s) a WHERE a.rolname = '%s');\n" "$login" "$(pg_admins_sql)" "$login"
            pg_admin_sql "$login"
        done
        # A non-superuser can only create a database owned by a role it can act as.
        printf "SELECT 'GRANT %s TO ' || quote_ident(current_user) FROM pg_roles WHERE rolname = current_user AND NOT rolsuper AND NOT pg_has_role(current_user, '%s', 'SET')\n\\\\gexec\n" "$a" "$a"
        printf "SELECT 'CREATE DATABASE %s OWNER %s' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '%s')\n\\\\gexec\n" "$db" "$a" "$db"
        printf 'REVOKE ALL ON DATABASE %s FROM PUBLIC;\n' "$db"
        printf 'GRANT CONNECT ON DATABASE %s TO %s;\n' "$db" "$r"
    } | pg_psql --no-align --tuples-only -d postgres) \
        || die "init-pg failed (run it as the postgres superuser, e.g. sudo -u postgres $PROG -b pg init-pg)"
    info "Roles ready: $a (owner) and $r (Radiator login)${admins[*]:+; members of $a: ${admins[*]}}"

    pg_create_table
    if [[ -n $added ]]; then
        for login in $added; do pg_log_sql add admin "$login"; done | pg_run || die "could not write the change log"
    fi

    if [[ $set_password == 1 ]]; then
        info "Set the password for $r (Radiator's DBAuth):"
        "$PSQL" -X -q -d postgres -c "\\password $r" || die "could not set the password for $r"
    fi
    cat <<EOF
Next steps:
  - Radiator on this host: with Ubuntu's default peer authentication on the
    local socket, Radiator must run as the OS user "$r" and needs no password.
  - Radiator on another host: add a line like this to pg_hba.conf, above the
    generic "host all all" lines, reload PostgreSQL, and give $r a password
    with: $PROG -b pg -d $db init-pg --set-password
        hostssl  $db  $r  <radiator-ip>/32  scram-sha-256
  - Print the Radiator configuration: $PROG -b pg -d $db config
EOF
}

# SQL for a line of the log that no trigger writes: pg_log_sql ACTION OBJECT
# NAME. A database without the tables has no log.
pg_log_sql() {
    printf "SELECT to_regclass('change_log') IS NOT NULL AS has_log \\\\gset\n\\\\if :has_log\nINSERT INTO change_log (action, object, name) VALUES ('%s', '%s', '%s');\n\\\\endif\n" "$@"
}

# SQL that creates the login role LOGIN ($1) if need be, and makes it an
# admin: a member of the admin role.
pg_admin_sql() {
    printf "SELECT 'CREATE ROLE \"%s\" LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '%s')\n\\\\gexec\n" "$1" "$1"
    printf 'GRANT %s TO "%s";\n' "$PG_ADMIN_ROLE" "$1"
}

# SQL for the admins: the login roles that are members of the admin role, and
# can use its rights (a role that creates another also becomes a member of
# it, but without them).
pg_admins_sql() {
    cat <<EOF
SELECT r.oid, r.rolname FROM pg_roles r
 WHERE r.rolcanlogin AND EXISTS (SELECT FROM pg_auth_members m
                                  WHERE m.member = r.oid AND m.roleid = to_regrole('$PG_ADMIN_ROLE')
                                    AND (m.inherit_option OR m.set_option))
EOF
}

pg_admin() {
    local sub=${1-}
    [[ $# -eq 0 ]] || shift
    case $sub in
        list)       [[ $# -eq 0 ]] || die "admin list: too many arguments"
                    pg_admin_list ;;
        add|remove) [[ $# -eq 1 ]] || die "admin $sub: usage: $PROG -b pg admin $sub LOGIN"
                    pg_check_login "login role" "$1"
                    "pg_admin_$sub" "$1" ;;
        *) die "admin: usage: $PROG -b pg admin list|add|remove ... (see '$PROG help')" ;;
    esac
}

# Only a superuser can see whether a role has a password: for anyone else, it
# shows as "?".
pg_admin_list() {
    pg_table <<EOF
SELECT CASE WHEN has_table_privilege('pg_authid', 'SELECT')
            THEN '(SELECT CASE WHEN p.rolpassword IS NULL THEN ''no'' ELSE ''yes'' END FROM pg_authid p WHERE p.oid = a.oid)'
            ELSE '''?''' END AS password \\gset
SELECT a.rolname AS login, :password AS password,
       CASE WHEN EXISTS (SELECT FROM pg_stat_activity s WHERE s.usesysid = a.oid) THEN 'yes' ELSE 'no' END AS connected
  FROM ($(pg_admins_sql)) a ORDER BY a.rolname COLLATE "C";
EOF
}

# pg_admin_state CASES COMMAND: print the first state that applies: standby,
# one from CASES (SQL: WHEN ... THEN ..., which can read the admins from the
# table admins), or ok.
pg_admin_state() {
    pg_run <<EOF || die "$2 failed"
WITH admins AS ($(pg_admins_sql))
SELECT CASE WHEN pg_is_in_recovery() THEN 'standby' $1 ELSE 'ok' END;
EOF
}

pg_admin_add() {
    local login=$1 state
    state=$(pg_admin_state "WHEN to_regrole('$PG_ADMIN_ROLE') IS NULL THEN 'no-role'
            WHEN '$login' IN ('$PG_ADMIN_ROLE', '$PG_RADIATOR_ROLE') THEN 'reserved'
            WHEN EXISTS (SELECT FROM admins WHERE rolname = '$login') THEN 'admin'
            WHEN EXISTS (SELECT FROM pg_roles WHERE rolname = '$login' AND NOT rolcanlogin) THEN 'no-login'" "admin add") || exit 1
    case $state in
        ok)       ;;
        standby)  die "admin add: this server is a standby; run it on the primary" ;;
        no-role)  die "admin add: there is no role $PG_ADMIN_ROLE; run '$PROG -b pg init-pg' first" ;;
        reserved) die "admin add: $login is a role of the database itself; use another name" ;;
        admin)    info "$login is already an admin"; return ;;
        *)        die "admin add: the role $login exists, and can't log in" ;;
    esac
    { echo 'BEGIN;'; pg_admin_sql "$login"; pg_log_sql add admin "$login"; echo 'COMMIT;'; } | pg_run \
        || die "admin add failed (run it as the postgres superuser, e.g. sudo -u postgres $PROG -b pg admin add $login)"
    info "Added admin $login, who can change every account and read every AES key"
    info "Without a password, it works from the Linux login $login on the database server. To set one:"
    info "  sudo -u postgres psql -c '\\password $login'"
}

# remove drops the role, which takes its rights away at once, and then ends
# its sessions: one that did SET ROLE to the admin role would keep them. It
# refuses a role that is more than an admin, such as a superuser's login, and
# PostgreSQL refuses one that owns something.
pg_admin_remove() {
    local login=$1 state oid n
    state=$(pg_admin_state "WHEN NOT EXISTS (SELECT FROM admins WHERE rolname = '$login') THEN 'none'
            WHEN (SELECT count(*) FROM admins) = 1 THEN 'last'
            WHEN EXISTS (SELECT FROM pg_roles r WHERE rolname = '$login'
                            AND (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls
                                 OR EXISTS (SELECT FROM pg_auth_members m WHERE m.member = r.oid
                                               AND m.roleid <> to_regrole('$PG_ADMIN_ROLE')))) THEN 'more'" "admin remove") || exit 1
    case $state in
        ok)      ;;
        standby) die "admin remove: this server is a standby; run it on the primary" ;;
        none)    die "admin remove: $login is not an admin" ;;
        last)    die "admin remove: $login is the only admin; add another first" ;;
        *)       die "admin remove: $login has other rights in PostgreSQL too, so it stays;" \
                     "to end only its rights here: REVOKE $PG_ADMIN_ROLE FROM \"$login\";" ;;
    esac
    oid=$({ printf "BEGIN;\nSELECT oid FROM pg_roles WHERE rolname = '%s';\nDROP ROLE \"%s\";\n" "$login" "$login"
            pg_log_sql delete admin "$login"; echo 'COMMIT;'; } | pg_run) \
        || die "admin remove failed (run it as the postgres superuser, e.g. sudo -u postgres $PROG -b pg admin remove $login)"
    n=$(db_value "SELECT count(*) FILTER (WHERE pg_terminate_backend(pid)) FROM pg_stat_activity WHERE usesysid = $oid;") \
        || die "admin remove: removed $login, but could not end its open sessions"
    info "Removed admin $login ($n open session(s) ended)"
    info "In a turn-key setup, take it out of [admin] logins in site.toml too, or the next setup.sh adds it again"
}

# Print the INSERT for the record held in the R_* globals. With --replace,
# rows that clash on the public ID or the private ID are deleted in the same
# statement (ON CONFLICT covers only one constraint), so the replacement is
# atomic. Referencing the DELETE makes it run before the INSERT.
pg_insert_sql() {
    local cols vals label created=CURRENT_TIMESTAMP accessed=NULL counter=0 low=0 high=0
    local user pw pub priv secret same
    label_sql_to label
    if [[ $RESTORE == 1 ]]; then              # export times are UTC
        [[ -z $R_CREATED ]] || sql_quote_to created "$R_CREATED+00"
        [[ -z $R_ACCESSED ]] || sql_quote_to accessed "$R_ACCESSED+00"
        counter=$R_COUNTER low=$R_LOW high=$R_HIGH
    fi
    sql_quote_to user "$R_USER"; sql_quote_to pw "$R_PASSWORD"
    sql_quote_to pub "$R_PUB"; sql_quote_to priv "$R_PRIV"; sql_quote_to secret "$R_SECRET"
    cols="username, password, active, created, accessed, tokenId, userId, secret, counter, low, high, label"
    vals="$user, $pw, $R_ACTIVE, $created, $accessed, $pub, $priv, $secret, $counter, $low, $high, $label"
    if [[ $RESTORE == 1 && $REPLACE == 1 ]]; then
        # Restoring over existing rows: keep whichever counters are ahead, the
        # export's or those of a row being replaced (read before the DELETE,
        # since all parts of one statement see the same snapshot).
        printf 'WITH old AS (SELECT counter, low, high, accessed FROM yubikeys WHERE tokenId = %s OR userId = %s),\n' "$pub" "$priv"
        printf '     best AS (SELECT * FROM (SELECT %s AS counter, %s AS low, %s AS high, %s::timestamptz AS accessed\n' \
            "$counter" "$low" "$high" "$accessed"
        printf '                            UNION ALL SELECT * FROM old) b\n'
        printf '               ORDER BY counter DESC, low DESC, accessed DESC NULLS LAST LIMIT 1),\n'
        printf '     replaced AS (DELETE FROM yubikeys WHERE tokenId = %s OR userId = %s RETURNING 1)\n' "$pub" "$priv"
        printf 'INSERT INTO yubikeys (%s)\nSELECT %s, %s, %s, %s, best.accessed, %s, %s, %s, best.counter, best.low, best.high, %s\n' \
            "$cols" "$user" "$pw" "$R_ACTIVE" "$created" "$pub" "$priv" "$secret" "$label"
        printf '  FROM best WHERE (SELECT count(*) FROM replaced) >= 0;\n'
    elif [[ $UPSERT == 1 ]]; then
        # Update a row with the same YubiKey, which keeps its times and
        # counters. Rows that clash on the public or private ID are replaced,
        # counters reset.
        same_key_sql_to same
        printf 'WITH updated AS (UPDATE yubikeys SET username = %s, password = %s, active = %s, secret = %s, label = %s\n' \
            "$user" "$pw" "$R_ACTIVE" "$secret" "$label"
        printf '                  WHERE %s RETURNING 1),\n' "$same"
        printf '     replaced AS (DELETE FROM yubikeys WHERE (tokenId = %s OR userId = %s) AND NOT (%s) RETURNING 1)\n' \
            "$pub" "$priv" "$same"
        printf 'INSERT INTO yubikeys (%s)\nSELECT %s\n' "$cols" "$vals"
        printf ' WHERE NOT EXISTS (SELECT 1 FROM updated) AND (SELECT count(*) FROM replaced) >= 0;\n'
    elif [[ $REPLACE == 1 ]]; then
        printf 'WITH replaced AS (DELETE FROM yubikeys WHERE tokenId = %s OR userId = %s RETURNING 1)\n' \
            "$pub" "$priv"
        printf 'INSERT INTO yubikeys (%s)\nSELECT %s WHERE (SELECT count(*) FROM replaced) >= 0;\n' "$cols" "$vals"
    else
        printf 'INSERT INTO yubikeys (%s) VALUES (%s);\n' "$cols" "$vals"
    fi
}

# Times are shown in UTC, in the same format as the SQLite backend.
pg_list() {
    cat <<EOF | pg_psql --pset=footer=off
SELECT username, tokenId AS public_id, active,
       to_char(created AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS created,
       to_char(accessed AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS accessed,
       counter, label
  FROM yubikeys ${1-} ORDER BY username COLLATE "C", tokenId COLLATE "C";
EOF
}

pg_export_json() {
    pg_run <<EOF
SELECT coalesce(json_agg(json_build_object(
           'username', username, 'password', password, 'active', active,
           'created', to_char(created AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
           'accessed', to_char(accessed AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
           'tokenid', tokenId, 'userid', userId, 'secret', secret,
           'counter', counter, 'low', low, 'high', high, 'label', label)
         ORDER BY username COLLATE "C", tokenId COLLATE "C"), '[]')
  FROM yubikeys ${1-};
EOF
}

pg_change_sql() {
    printf 'WITH changed AS (%s RETURNING 1) SELECT count(*) FROM changed;\n' "${1%;}"
}

pg_table() {
    pg_psql --pset=footer=off
}

# The tables exist, and this role may read them (or change them).
pg_groups_ready() {
    local priv=SELECT state t may=true
    if [[ $1 == write ]]; then pg_ensure_writable; priv=INSERT; else pg_ensure_readable; fi
    for t in service_accounts user_groups group_members group_access group_rules roles role_names platforms; do
        may+=" AND has_table_privilege('$t', '$priv')"
    done
    state=$(pg_run <<EOF 2>&1
SELECT CASE WHEN to_regclass('access_replies') IS NULL OR to_regclass('role_replies') IS NULL
                 OR NOT EXISTS (SELECT FROM pg_attribute WHERE attrelid = to_regclass('platforms')
                                AND attname = 'tacacs_rule' AND NOT attisdropped) THEN 'old'
            WHEN NOT ($may) THEN 'denied'
            ELSE 'ok' END;
EOF
    ) || die "cannot use $DB_DESC: ${state#psql: error: }"
    case $state in
        ok)  ;;
        old) pg_old_table ;;
        *)   die "no access to the service-account and group tables in $DB_DESC (is ${PGUSER:-$(id -un)} a member of $PG_ADMIN_ROLE?)" ;;
    esac
}

pg_service_list() {
    pg_table <<'EOF'
SELECT username, active,
       to_char(created AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS created,
       to_char(changed AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS') AS changed, label
  FROM service_accounts ORDER BY username COLLATE "C";
EOF
}

# no_connections_hook WHAT: a NoConnectionsHook that holds the login while
# WHAT (such as "No database server accepts writes") but every listed server
# answers, as the comment in YubiKeySQL says.
no_connections_hook() {
    local hook
    hook=$(cat <<'EOF'
    NoConnectionsHook sub { my ($self) = @_; \
        require Time::HiRes; my $now = Time::HiRes::time(); \
        $self->{yk_hold_until} = $now + 5 if $now - ($self->{yk_failed_at} || 0) > 30; \
        $self->{yk_failed_at} = $now; \
        if ($now < $self->{yk_hold_until} \
            && ($DBI::errstr // '') !~ /timeout|no route|unreachable|authentication|pg_hba/i) { \
            $self->log($main::LOG_WARNING, 'WHAT: trying again in 0.5 s'); \
            $self->{FailureBackoffTime} = 0; $self->{SQLRetries}++; \
            select(undef, undef, undef, 0.5); \
        } else { \
            $self->log($main::LOG_ERR, 'Could not connect to any SQL database. Backing off for 2 seconds'); \
            $self->{FailureBackoffTime} = 2; $self->{SQLRetries} = 2; \
        } }
EOF
    )
    printf '%s\n' "${hook/WHAT/$1}"
}

# read_hooks: the hooks of ServiceAccounts and GroupAccess. Without them, a
# login whose query the old primary cut off in a planned switchover was
# refused when no server took a new connection at once.
read_hooks() {
    cat <<'EOF'

    # While no server takes a connection but every listed server answers,
    # as during a planned switchover, hold the login and try again every
    # 0.5 s, for up to 5 s, as YubiKeySQL does. These clauses only read, so
    # a query keeps Timeout after a new connection.
    ConnectionHook sub { my ($self) = @_; \
        $self->{yk_failed_at} = 0; $self->{SQLRetries} = 2; }
EOF
    no_connections_hook 'No database server takes the connection'
}

pg_config() {
    local dsn hosts ct=${PGCONNECT_TIMEOUT:-2} connect_timeout=5
    [[ $ct =~ ^[1-9][0-9]{0,2}$ ]] || die "PGCONNECT_TIMEOUT must be 1 to 999 seconds (0 would wait for ever)"
    if [[ -z ${PGDATABASE-} ]]; then
        dsn="dbi:Pg:service=$PGSERVICE"
    else
        dsn="dbi:Pg:dbname=$PGDATABASE"
        if [[ -n ${PGHOST-} && $PGHOST != /* ]]; then
            dsn+=";host=$PGHOST;port=${PGPORT:-5432};sslmode=${PGSSLMODE:-verify-full}"
            if [[ -n ${PGSSLROOTCERT-} ]]; then dsn+=";sslrootcert=$PGSSLROOTCERT"; fi
            # libpq's connect_timeout applies to each server in turn, and
            # Radiator's ConnectTimeout to the whole attempt: allow for all.
            dsn+=";connect_timeout=$ct"
            hosts=$(($(tr -cd , <<<"$PGHOST" | wc -c) + 1))
            connect_timeout=$((hosts * ct + 1))
            if [[ -n ${PGTARGETSESSIONATTRS-} ]]; then
                dsn+=";target_session_attrs=$PGTARGETSESSIONATTRS"
            fi
        fi
    fi
    cat <<EOF
# Sample Radiator <AuthBy SQLYUBIKEY> clause for $DB_DESC
# (secret stored as $SECRET_ENCODING; see the comments below), and the
# clause YubiKeyLocal that the Handlers use (at the end)
<AuthBy SQLYUBIKEY>
    Identifier   YubiKeySQL

    # Radiator on the database host connects over the local socket
    # (dbi:Pg:dbname=NAME). With peer authentication, the Ubuntu default,
    # Radiator must run as the OS user "$PG_RADIATOR_ROLE" and DBAuth stays empty.
    # Radiator on another host connects over TLS, for example
    #   dbi:Pg:dbname=NAME;host=db.example.com;port=5432;sslmode=verify-full
    # with DBAuth set to the $PG_RADIATOR_ROLE role's password (init-pg --set-password).
    # With a primary and a standby server, list both in one DBSource:
    #   host=db1.example.com,db2.example.com;target_session_attrs=read-write
    # libpq then connects to whichever server accepts writes, so Radiator
    # follows a promoted standby. Never list two independent databases:
    # each would keep its own counters, and an OTP used on one would be
    # accepted by the other.
    DBSource     $dsn
    DBUsername   $PG_RADIATOR_ROLE
    DBAuth

    # Give up quickly on a database server that does not answer, and try
    # again soon. Radiator's defaults wait up to 60 s for each query, and
    # when no server can be reached they reject every login for 600 s.
    # ConnectTimeout must cover connect_timeout for each listed server.
    # After finding no server that accepts writes, each Radiator process
    # rejects logins without trying for FailureBackoffTime seconds: keep it
    # short, so logins work again soon after a standby is promoted.
    Timeout             2
    ConnectTimeout      $connect_timeout
    FailureBackoffTime  2
EOF
    # Quoted: the hooks are Perl, with \ continuing their lines.
    cat <<'EOF'

    # While no server accepts writes but every listed server answers, as
    # during a planned switchover, hold the login and try again every 0.5 s,
    # for up to 5 s from the first failure, instead of rejecting it at once
    # (YubiKeyConnect below does the same before the login is looked up).
    # Each of Radiator's processes holds one login at a time. When a server
    # doesn't answer at all (powered off, network cut), or after those 5 s,
    # back off as above. For 10 s after each new connection, which follows a
    # failure, a query may take 6 s, not Timeout: a primary just promoted
    # commits only once a standby streams from it, which can take 3 s, and
    # a counter update cut short by Timeout would be saved again, after
    # waiting for the first one. The hooks change SQLRetries (default
    # 2), FailureBackoffTime and Timeout while Radiator runs, which depends
    # on Radiator's SQL module: run tests/radiator/run.sh with each new
    # version.
    ConnectionHook sub { my ($self) = @_; \
        $self->{yk_failed_at} = 0; $self->{SQLRetries} = 2; \
        $self->{yk_timeout} ||= $self->{Timeout}; $self->{Timeout} = 6; \
        $self->{yk_slow_until} = time + 10; \
        Radius::Select::add_timeout(time + 10, sub { my $s = $_[1]; \
            $s->{Timeout} = $s->{yk_timeout} if time >= $s->{yk_slow_until}; }, $self); }
EOF
    no_connections_hook 'No database server accepts writes'
    cat <<'EOF'

    # Columns must come back in this order: secret, active, userId,
    # counter, session_use (low), ignored (high), static_password.
    # %0 = quoted username, %3 = token (public) ID in modhex.
    AuthSelect   select secret, active, userId, counter, low, high, password from yubikeys where username=%0 and tokenId=%3

    # %0 = counter, %1 = session use, %2 = 0, %3 = quoted username,
    # %5 = Unix time, %7 = token ID in modhex. Radiator's default
    # current_timestamp() is not valid in PostgreSQL, so %5 is used.
    # set_config (always true) names the login, with the random ID that
    # YubiKeyConnect below gives it, for this save only. When the answer to
    # a save is lost, as when the primary stops while the save waits for a
    # standby, Radiator saves again on the new primary; the database finds
    # the counters already saved by the same login and accepts the save,
    # instead of refusing it as a replay.
    UpdateQuery  update yubikeys set accessed=to_timestamp(%5), counter=%0, low=%1, high=%2 where username=%3 and tokenId=%7 and set_config('yubikey.login_id', '%{RequestVar:yk_login_id}', true) is not null

    # Require2Factor: every login is the static password/PIN followed by the
    # OTP ("1234:OTP", or "1234OTP"), and a user with no stored password is
    # always rejected. Without it the OTP alone is accepted, even for users
    # who have a password; a password is checked only if one is entered.
    Require2Factor

    # Also check that the private ID in the OTP matches userId.
    CheckSecretId

    # Never fall back to a user called DEFAULT. Radiator's YubiKey clauses
    # already don't (and look up the login's own username in any case); it
    # is written here so that it stays so.
    NoDefault
</AuthBy>

# Before the YubiKey check: a Radiator process with no database connection
# connects first, and holds the login as above while no server accepts
# writes. YubiKeySQL builds its query (it quotes the username with the
# connection) before it queries, so a query built without one would fail.
# It also gives the login its random ID, for UpdateQuery.
<AuthBy INTERNAL>
    Identifier   YubiKeyConnect
    RequestHook sub { my $id = ''; \
        if (open(my $r, '<:raw', '/dev/urandom')) { read($r, $id, 16); close($r); } \
        $_[0]->{internal_vars}{yk_login_id} = unpack('H*', $id); \
        my $sql = Radius::Configurable::find('AuthBy', 'YubiKeySQL'); \
        for (1 .. 20) { last if $sql->reconnect(); } \
        return ($main::IGNORE, 'database connection checked'); }
</AuthBy>

# The clause that the Handlers use: YubiKeyConnect, then YubiKeySQL.
<AuthBy GROUP>
    Identifier   YubiKeyLocal
    AuthBy       YubiKeyConnect
    AuthBy       YubiKeySQL
</AuthBy>
EOF
    # These two only read, so any server will do, the primary or a standby:
    # with several, the first one that answers.
    local read_dsn=${dsn/target_session_attrs=${PGTARGETSESSIONATTRS-}/target_session_attrs=any}
    groups_config "$read_dsn" "$PG_RADIATOR_ROLE" "    Timeout             2
    ConnectTimeout      $connect_timeout
    FailureBackoffTime  2
$(read_hooks)
"
}

# --------------------------------------------------------------------------
# Commands
# --------------------------------------------------------------------------

cmd_add() {
    local user='' pub='' priv='' key='' pw='' pw_set=0 active=1 label='' label_set=0
    while [[ $# -gt 0 ]]; do
        case $1 in
            -u|--user)        user=${2?}; shift 2 ;;
            -P|--public-id)   pub=${2?};  shift 2 ;;
            -p|--private-id)  priv=${2?}; shift 2 ;;
            -k|--key)         key=${2?};  shift 2 ;;
            -w|--password)    pw=${2?}; pw_set=1; shift 2 ;;
            -l|--label)       label=${2?}; label_set=1; shift 2 ;;
            --no-password)    pw=; pw_set=1; shift ;;
            --inactive)       active=0; shift ;;
            --replace)        REPLACE=1; shift ;;
            --update)         UPSERT=1; shift ;;
            *) die "add: unknown option '$1'" ;;
        esac
    done
    [[ $REPLACE == 0 || $UPSERT == 0 ]] || die "add: use either --replace or --update, not both"
    db_ensure_writable

    [[ -n $user ]] || prompt_value user "Username"
    [[ -n $pub  ]] || prompt_value pub  "YubiKey public ID (modhex)"
    [[ -n $priv ]] || prompt_value priv "YubiKey private ID (12 hex)" secret
    [[ -n $key  ]] || prompt_value key  "YubiKey AES key (32 hex)" secret
    if [[ $pw_set == 0 ]]; then
        if [[ -t 0 ]]; then
            local pw2
            prompt_value pw  "Static password/PIN (Enter for none)" secret
            if [[ -n $pw ]]; then
                prompt_value pw2 "Repeat password/PIN" secret
                [[ $pw == "$pw2" ]] || die "passwords do not match"
            fi
        fi
    fi
    if [[ $label_set == 0 && -t 0 ]]; then
        if [[ $REPLACE == 1 || $UPSERT == 1 ]]; then
            prompt_value label "Label for this YubiKey, e.g. spare, slot 2 (Enter keeps its label, if any)"
        else
            prompt_value label "Label for this YubiKey, e.g. spare, slot 2 (Enter for none)"
        fi
    fi

    validate_record "$user" "$pub" "$priv" "$key" "$pw" "$active" "$label" || die "$ERR"
    local out
    if ! out=$(db_insert_sql | db_run); then
        die "could not add $R_USER (if this YubiKey is already in the database, use --replace or --update)"
    fi
    info "${out:-Added $R_USER with YubiKey $R_PUB (active=$R_ACTIVE${R_LABEL:+, label: $R_LABEL})}"
}

# Append the INSERT for the validated record (R_* globals) to TMPFILE, unless
# its public or private ID was already used earlier in the file. Updates
# cmd_import's ok, bad, seen_pub and seen_priv. $1 = line number.
queue_record() {
    if [[ -n ${seen_pub[$R_PUB]-} ]]; then
        warn "line $1: public ID $R_PUB is already used on line ${seen_pub[$R_PUB]}"; bad=$((bad + 1)); return
    fi
    if [[ -n ${seen_priv[$R_PRIV]-} ]]; then
        warn "line $1: private ID for $R_USER is already used on line ${seen_priv[$R_PRIV]}"; bad=$((bad + 1)); return
    fi
    seen_pub[$R_PUB]=$1
    seen_priv[$R_PRIV]=$1
    db_insert_sql >>"$TMPFILE"
    ok=$((ok + 1))
}

cmd_import() {
    local file='' dry_run=0 skip_invalid=0
    while [[ $# -gt 0 ]]; do
        case $1 in
            --dry-run)      dry_run=1; shift ;;
            --skip-invalid) skip_invalid=1; shift ;;
            --replace)      REPLACE=1; shift ;;
            --update)       UPSERT=1; shift ;;
            --from-export)  RESTORE=1; shift ;;
            -?*)            die "import: unknown option '$1'" ;;
            *)              [[ -z $file ]] || die "import: only one CSV file allowed"; file=$1; shift ;;
        esac
    done
    [[ -n $file ]] || die "import: CSV file required (or - for standard input)"
    [[ $REPLACE == 0 || $UPSERT == 0 ]] || die "import: use either --replace or --update, not both"
    [[ $RESTORE == 0 || $UPSERT == 0 ]] \
        || die "import: --update does not apply to --from-export; use --replace, which never moves counters backward"
    if [[ $file == - ]]; then file=/dev/stdin; fi
    [[ -r $file ]] || die "cannot read $file"
    if [[ $dry_run == 0 ]]; then db_ensure_writable; fi

    # Warn if other users can read the CSV, since it contains AES keys.
    if [[ $file != /dev/stdin && -n $(find "$file" -maxdepth 0 -perm /o=r 2>/dev/null) ]]; then
        warn "$file is world-readable and contains AES keys; consider: chmod 600 '$file'"
    fi

    TMPFILE=$(mktemp)          # created mode 0600
    echo 'BEGIN;' >"$TMPFILE"
    helper_start               # converts the keys, hashes the passwords, checks the labels

    local line lineno=0 first_row=1 ok=0 bad=0 i columns
    local -a f items
    local -A seen_pub=() seen_priv=()
    if [[ $RESTORE == 1 ]]; then
        # The header's number of columns, the rows (14 items each), "@@end"
        mapfile -d '' -t items < <(parse_export_csv "$file")
        [[ ${#items[@]} -gt 1 && ${items[-1]} == '@@end' ]] \
            || die "nothing imported"
        unset 'items[-1]'
        columns=${items[0]}
        for (( i = 1; i < ${#items[@]}; i += 14 )); do
            lineno=${items[i]}
            f=("${items[@]:i+2:12}")
            if [[ ${items[i+1]} != "$columns" ]]; then
                warn "line $lineno: expected $columns fields, found ${items[i+1]}"; bad=$((bad + 1)); continue
            fi
            if ! validate_export_record "${f[@]}"; then
                warn "line $lineno: $ERR"; bad=$((bad + 1)); continue
            fi
            if [[ -n $R_NOTE ]]; then warn "line $lineno: $R_NOTE"; fi
            queue_record "$lineno"
        done
    fi
    while [[ $RESTORE == 0 ]] && { IFS= read -r line || [[ -n $line ]]; }; do
        lineno=$((lineno + 1))
        line=${line%$'\r'}                              # tolerate Windows line endings
        [[ $line =~ ^[[:space:]]*(#|$) ]] && continue   # skip comments and blank lines

        IFS=, read -r -a f <<<"$line"
        for i in "${!f[@]}"; do                         # trim spaces and surrounding quotes
            f[i]=${f[i]#"${f[i]%%[![:space:]]*}"}
            f[i]=${f[i]%"${f[i]##*[![:space:]]}"}
            [[ ${f[i]} == \"*\" ]] && f[i]=${f[i]:1:-1}
        done

        if [[ $first_row == 1 ]]; then                  # optional header row
            first_row=0
            [[ ${f[0],,} == username ]] && continue
        fi

        if (( ${#f[@]} < 4 || ${#f[@]} > 7 )); then
            warn "line $lineno: expected 4-7 fields, found ${#f[@]}"; bad=$((bad + 1)); continue
        fi
        if ! validate_record "${f[0]}" "${f[1]}" "${f[2]}" "${f[3]}" "${f[4]-}" "${f[5]-}" "${f[6]-}"; then
            warn "line $lineno: $ERR"; bad=$((bad + 1)); continue
        fi
        queue_record "$lineno"
    done <"$file"
    helper_stop
    echo 'COMMIT;' >>"$TMPFILE"

    info "Validated $file: $ok valid row(s), $bad invalid row(s)"
    if [[ $bad -gt 0 && $skip_invalid == 0 ]]; then
        die "nothing imported; fix the rows above or re-run with --skip-invalid"
    fi
    if [[ $ok == 0 ]]; then die "no valid rows to import"; fi
    if [[ $dry_run == 1 ]]; then info "Dry run: database not changed"; return; fi

    # --update reports each row it changes; print that only once committed.
    local out hint="--replace or --update"
    if [[ $RESTORE == 1 ]]; then hint=--replace; fi
    if ! out=$(db_run <"$TMPFILE"); then
        die "import failed and was rolled back; no rows imported (an existing YubiKey? use $hint)"
    fi
    if [[ -n $out ]]; then info "$out"; fi
    info "Imported $ok row(s) into $DB_DESC"
    if [[ $RESTORE == 1 && $REPLACE == 1 ]]; then
        info "Counters were kept from the database wherever it was ahead of the export."
    fi
}

# Check a username, static password and OTP the way Radiator's AuthBy
# SQLYUBIKEY does with the configuration from 'config' (see verify_otp). If
# they are accepted, save the OTP's counters and the access time, as the
# UpdateQuery from 'config' would, so the same OTP is not accepted again. The
# UPDATE only applies while the counters are still behind, so an OTP that
# Radiator accepts in the meantime still counts as a replay.
cmd_verify() {
    local user='' pw='' otp='' pub rows result counter session note n two_factor=1
    while [[ $# -gt 0 ]]; do
        case $1 in
            -u|--user)            user=${2?}; shift 2 ;;
            --no-require2factor)  two_factor=0; shift ;;
            *) die "verify: unknown option '$1'" ;;
        esac
    done
    perl -MCrypt::Rijndael -e 1 2>/dev/null \
        || die "verify needs the Perl module Crypt::Rijndael (install the libcrypt-rijndael-perl package)"
    db_ensure_writable

    [[ -n $user ]] || read_value user "Username"
    read_value pw "Static password/PIN (Enter for none)" secret
    read_value otp "YubiKey OTP (touch the YubiKey)"
    otp=${otp,,}
    otp=${otp//[[:space:]]/}
    # The OTP is the public ID (12 modhex characters; see verify_otp for other
    # lengths) and 32 characters of encrypted token. It is not printed: it may
    # be a password typed by mistake.
    [[ $otp =~ ^([cbdefghijklnrtuv]{2}){17,32}$ ]] \
        || die "verify: that is not a YubiKey OTP (expected 34 to 64 modhex characters, got ${#otp})"
    pub=${otp:0:${#otp}-32}

    rows=$(db_export_json "WHERE username = $(sql_quote "$user") OR tokenId = $(sql_quote "$pub")") \
        || die "verify: cannot read $DB_DESC"
    info "Checking $user with YubiKey $pub in $DB_DESC (Require2Factor $( ((two_factor)) && echo on || echo off)):"
    exec 4>&1
    result=$(printf '%s\n%s\n%s' "$pw" "$otp" "$rows" | verify_otp "$user" "$pub" "$two_factor" 3>&1 1>&4) \
        || die "verify: the check failed to run"
    [[ $result == accept\ * ]] || die "verify: rejected (${result#reject })"

    read -r _ counter session note <<<"$result"
    n=$(db_change "UPDATE yubikeys SET accessed = CURRENT_TIMESTAMP, counter = $counter, low = $session, high = 0
 WHERE username = $(sql_quote "$user") AND tokenId = $(sql_quote "$pub")
   AND (counter IS NULL OR counter < $counter OR (counter = $counter AND coalesce(low, 0) < $session));")
    [[ $n -gt 0 ]] || die "verify: rejected (replayed OTP: a newer one was used while this one was checked)"
    if [[ -n $note ]]; then warn "the static password was not checked"; fi
    info "Accepted. The OTP's counters were saved, so it cannot be used again."
}

cmd_list() {
    db_ensure_readable
    local where=''
    [[ $# -le 1 ]] || die "list: too many arguments"
    if [[ $# -eq 1 ]]; then where="WHERE username = $(sql_quote "$1")"; fi
    db_list "$where"
}

# snapshot: the accounts, service accounts and groups as one JSON object, for
# other programs. One statement reads them all, so they are of one moment.
# It never selects an AES key or a private ID, and of a PIN or password only
# whether there is one. active is true where Radiator lets the row log in
# (see access_replies_sql). A time is UTC text, as in 'list', or null. The
# two databases name two JSON functions differently, and store times
# differently; json() keeps SQLite from quoting a part that is JSON already.
cmd_snapshot() {
    [[ $# -eq 0 ]] || die "snapshot: too many arguments"
    local obj arr t u
    case $DB_BACKEND in
        sqlite) obj=json_object arr=json_group_array t='nullif(' u=", '')" ;;
        pg)     obj=json_build_object arr=json_agg t='to_char(' u=" AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')" ;;
    esac
    db_groups_ready read
    db_run <<EOF
SELECT $obj(
    'version', $(sql_quote "$VERSION"), 'backend', '$DB_BACKEND', 'time', ${t}CURRENT_TIMESTAMP$u,
    'accounts', json(coalesce((SELECT $arr($obj(
            'username', a.username,
            'groups', json(coalesce((SELECT $arr(m.user_group ORDER BY m.user_group$SORT_C)
                                       FROM group_members m WHERE m.username = a.username), '[]')),
            'keys', json((SELECT $arr($obj(
                    'public_id', y.tokenId, 'label', y.label,
                    'has_pin', json(CASE WHEN y.password <> '' THEN 'true' ELSE 'false' END),
                    'active', json(CASE WHEN coalesce(CAST(y.active AS text), '1') NOT IN ('0', '') THEN 'true' ELSE 'false' END),
                    'created', ${t}y.created$u, 'accessed', ${t}y.accessed$u, 'counter', y.counter)
                    ORDER BY y.tokenId$SORT_C) FROM yubikeys y WHERE y.username = a.username)))
            ORDER BY a.username$SORT_C) FROM (SELECT DISTINCT username FROM yubikeys) a), '[]')),
    'services', json(coalesce((SELECT $arr($obj(
            'username', s.username, 'label', s.label,
            'active', json(CASE WHEN s.active = 1 THEN 'true' ELSE 'false' END),
            'created', ${t}s.created$u, 'changed', ${t}s.changed$u,
            'groups', json(coalesce((SELECT $arr(m.user_group ORDER BY m.user_group$SORT_C)
                                       FROM group_members m WHERE m.username = s.username), '[]')))
            ORDER BY s.username$SORT_C) FROM service_accounts s), '[]')),
    'groups', json(coalesce((SELECT $arr($obj(
            'name', g.name, 'label', g.label,
            'members', json(coalesce((SELECT $arr(m.username ORDER BY m.username$SORT_C)
                                        FROM group_members m WHERE m.user_group = g.name), '[]')),
            'access', json(coalesce((SELECT $arr($obj(
                    'device_group', c.device_group, 'role', c.role, 'priv_lvl', c.priv_lvl, 'radius_reply', c.radius_reply,
                    'rules', json(coalesce((SELECT $arr($obj('seq', r.seq, 'rule', r.rule) ORDER BY r.seq)
                                              FROM group_rules r
                                             WHERE r.user_group = c.user_group AND r.device_group = c.device_group), '[]')))
                    ORDER BY c.device_group$SORT_C) FROM group_access c WHERE c.user_group = g.name), '[]')))
            ORDER BY g.name$SORT_C) FROM user_groups g), '[]')),
    'roles', json(coalesce((SELECT $arr($obj(
            'name', o.name, 'label', o.label, 'priv_lvl', o.priv_lvl, 'rule', o.rule,
            'names', json(coalesce((SELECT $arr($obj('platform', n.platform, 'name', n.name) ORDER BY n.platform$SORT_C)
                                      FROM role_names n WHERE n.role = o.name), '[]')))
            ORDER BY o.name$SORT_C) FROM roles o), '[]')),
    'platforms', json((SELECT $arr($obj('name', p.name, 'send', json(CASE WHEN p.send = 1 THEN 'true' ELSE 'false' END),
                                        'radius_reply', p.radius_reply, 'tacacs_rule', p.tacacs_rule)
            ORDER BY p.name$SORT_C) FROM platforms p)));
EOF
}

# Write every row to a CSV file created with mode 0600, or to stdout with "-".
# The file is written under a temporary name in the same directory and then
# renamed, so a failed export leaves no partial file behind.
cmd_export() {
    local file='' force=0
    while [[ $# -gt 0 ]]; do
        case $1 in
            -f|--force) force=1; shift ;;
            -?*)        die "export: unknown option '$1'" ;;
            *)          [[ -z $file ]] || die "export: only one output file allowed"; file=$1; shift ;;
        esac
    done
    [[ -n $file ]] || die "export: output file required (use - for standard output)"
    db_ensure_readable

    local count
    if [[ $file == - ]]; then
        exec 4>&1
        count=$(db_export_json | csv_from_json 3>&1 1>&4) || die "export failed"
        warn "exported $count row(s) to standard output, with every AES key and private ID in clear text"
        return
    fi

    [[ ! -d $file ]] || die "export: $file is a directory"
    if [[ $force == 0 && ( -e $file || -L $file ) ]]; then
        die "export: $file already exists (use --force to replace it)"
    fi
    local dir
    dir=$(dirname -- "$file")
    [[ -d $dir && -w $dir ]] || die "export: cannot write to the directory $dir"
    TMPFILE=$(mktemp "$dir/.yubikey-export.XXXXXX")    # mode 0600; removed on exit
    count=$(db_export_json | csv_from_json 3>&1 >"$TMPFILE") || die "export failed; $file was not written"
    if [[ $force == 1 ]]; then
        mv -f -- "$TMPFILE" "$file"
    else
        mv -n -- "$TMPFILE" "$file" 2>/dev/null || true
        [[ ! -e $TMPFILE ]] || die "export: $file already exists (use --force to replace it)"
    fi
    TMPFILE=
    info "Exported $count row(s) to $file (mode 0600)"
    warn "$file contains every AES key and private ID in clear text; keep it private and delete it with 'shred -u' when done"
}

# enable / disable / delete share the same USER [PUBLIC_ID] targeting.
cmd_modify() {
    local action=$1; shift
    [[ $# -ge 1 && $# -le 2 ]] || die "$action: usage: $PROG $action USER [PUBLIC_ID]"
    db_ensure_writable

    local where
    where="username = $(sql_quote "$1")"
    if [[ $# -eq 2 ]]; then where+=" AND tokenId = $(sql_quote "${2,,}")"; fi

    local stmt
    case $action in
        enable)  stmt="UPDATE yubikeys SET active = 1 WHERE $where;" ;;
        disable) stmt="UPDATE yubikeys SET active = 0 WHERE $where;" ;;
        delete)  stmt="DELETE FROM yubikeys WHERE $where;" ;;
    esac

    local n
    n=$(db_change "$stmt")
    [[ $n -gt 0 ]] || die "$action: no matching entry for '$*'"
    info "$action: $n row(s) changed"
}

# label USER PUBLIC_ID LABEL: set the label of one YubiKey, or remove it ('').
cmd_label() {
    [[ $# -eq 3 ]] || die "label: usage: $PROG label USER PUBLIC_ID LABEL ('' removes the label)"
    local user=$1 pub=${2,,} n
    validate_label "$user" "$3" || die "label: $ERR"
    db_ensure_writable
    n=$(db_change "UPDATE yubikeys SET label = $(sql_quote "$R_LABEL")
 WHERE username = $(sql_quote "$user") AND tokenId = $(sql_quote "$pub");")
    [[ $n -gt 0 ]] || die "label: $user has no YubiKey $pub"
    if [[ -n $R_LABEL ]]; then
        info "Labeled YubiKey $pub of $user: $R_LABEL"
    else
        info "Removed the label of YubiKey $pub of $user"
    fi
}

# --------------------------------------------------------------------------
# Service accounts and groups
#
# Service accounts (svc.NAME) log in with a password instead of a YubiKey.
# Groups say which device groups (the Identifier of the devices' <Client>
# clauses in Radiator, or * for every device) their members may log in to,
# with what TACACS+ privilege level and command rules, and what RADIUS reply
# attributes. Radiator reads them with the clauses ServiceAccounts and
# GroupAccess from 'config'.
# --------------------------------------------------------------------------

check_service_name() {
    [[ $1 =~ ^svc\.[A-Za-z0-9._@+-]{1,251}$ ]] \
        || die "$2: invalid service account '$1' (svc. followed by letters, digits and . _ @ + -)"
}
check_group_name() {
    [[ $1 =~ ^[A-Za-z0-9._-]{1,64}$ ]] \
        || die "$2: invalid group name '$1' (up to 64 letters, digits and . _ -)"
}
check_device_group() {
    [[ $1 == '*' || $1 =~ ^[A-Za-z0-9._-]{1,64}$ ]] \
        || die "$2: invalid device group '$1' (a <Client> Identifier: up to 64 letters, digits and . _ -; or * for every device)"
}
check_username() {
    [[ $1 =~ ^[A-Za-z0-9._@+-]{1,255}$ ]] \
        || die "$2: invalid username '$1' (allowed: letters, digits and . _ @ + -)"
}
check_priv_lvl() {
    [[ $1 =~ ^([0-9]|1[0-5])$ ]] || die "$2: invalid privilege level '$1' (0 to 15)"
}

# db_value SQL: print what a SELECT of one value returns.
db_value() {
    printf '%s\n' "$1" | db_run
}

# group_exists NAME COMMAND: exit unless the group exists.
group_exists() {
    [[ $(db_value "SELECT count(*) FROM user_groups WHERE name = $(sql_quote "$1");") == 1 ]] \
        || die "$2: no group '$1' (add it with '$PROG group add $1')"
}

# Read a service account's password into SVC_PW: generated (--generate),
# asked for twice on a terminal, or the next line of standard input.
# $1 = account, $2 = 1 to generate.
read_service_password() {
    local name=$1 pw='' again=''
    if [[ $2 == 1 ]]; then
        # 32 characters from 62, without modulo bias (bytes 248-255 skipped).
        pw=$(perl -e '
            open(my $r, "<:raw", "/dev/urandom") or die "cannot read /dev/urandom: $!\n";
            my @c = ("a".."z", "A".."Z", 0..9);
            my $pw = "";
            while (length $pw < 32) {
                read($r, my $b, 1) == 1 or die "short read from /dev/urandom\n";
                $pw .= $c[ord($b) % 62] if ord($b) < 248;
            }
            print $pw;') || die "could not generate a password"
    elif [[ -t 0 ]]; then
        prompt_value pw "Password for $name" secret
        prompt_value again "The same password again" secret
        [[ $pw == "$again" ]] || die "the two passwords differ"
    else
        IFS= read -r pw || [[ -n $pw ]] || die "standard input ended before the password for $name"
    fi
    [[ ${#pw} -ge 12 ]] || die "the password for $name is too short (at least 12 characters)"
    [[ ! $pw =~ [[:cntrl:]] ]] || die "the password for $name contains control characters"
    SVC_PW=$pw
}

cmd_service() {
    local sub=${1-}
    [[ $# -eq 0 ]] || shift
    case $sub in
        add)                   service_add "$@" ;;
        password)              service_password "$@" ;;
        list)                  [[ $# -eq 0 ]] || die "service list: too many arguments"
                               db_groups_ready read
                               db_service_list ;;
        enable|disable|delete) service_modify "$sub" "$@" ;;
        label)                 service_label "$@" ;;
        *) die "service: usage: $PROG service add|password|list|enable|disable|delete|label ... (see '$PROG help')" ;;
    esac
}

# service add NAME [-l LABEL] [--inactive] [--generate]
service_add() {
    local name='' label='' active=1 generate=0 hash
    while [[ $# -gt 0 ]]; do
        case $1 in
            -l|--label)  label=${2?--label needs a value}; shift 2 ;;
            --inactive)  active=0; shift ;;
            --generate)  generate=1; shift ;;
            -?*)         die "service add: unknown option '$1'" ;;
            *)           [[ -z $name ]] || die "service add: only one account at a time"; name=$1; shift ;;
        esac
    done
    [[ -n $name ]] || die "service add: usage: $PROG service add NAME [-l LABEL] [--inactive] [--generate]"
    check_service_name "$name" "service add"
    validate_label "$name" "$label" || die "service add: $ERR"
    db_groups_ready write
    [[ $(db_value "SELECT count(*) FROM service_accounts WHERE username = $(sql_quote "$name");") == 0 ]] \
        || die "service add: $name already exists (change its password with '$PROG service password $name')"
    read_service_password "$name" "$generate"
    hash_password_to hash "$SVC_PW" || die "could not hash the password for $name"
    printf 'INSERT INTO service_accounts (username, password, active, label) VALUES (%s, %s, %s, %s);\n' \
        "$(sql_quote "$name")" "$(sql_quote "$hash")" "$active" "$(sql_quote "$R_LABEL")" | db_run >/dev/null
    info "Added service account $name$( ((active)) || echo ' (inactive)')"
    if [[ $generate == 1 ]]; then info "Its password, shown only now: $SVC_PW"; fi
}

# service password NAME [--generate]
service_password() {
    local name='' generate=0 hash n
    while [[ $# -gt 0 ]]; do
        case $1 in
            --generate) generate=1; shift ;;
            -?*)        die "service password: unknown option '$1'" ;;
            *)          [[ -z $name ]] || die "service password: only one account at a time"; name=$1; shift ;;
        esac
    done
    [[ -n $name ]] || die "service password: usage: $PROG service password NAME [--generate]"
    check_service_name "$name" "service password"
    db_groups_ready write
    [[ $(db_value "SELECT count(*) FROM service_accounts WHERE username = $(sql_quote "$name");") == 1 ]] \
        || die "service password: no service account $name"
    read_service_password "$name" "$generate"
    hash_password_to hash "$SVC_PW" || die "could not hash the password for $name"
    n=$(db_change "UPDATE service_accounts SET password = $(sql_quote "$hash"), changed = CURRENT_TIMESTAMP
 WHERE username = $(sql_quote "$name");")
    [[ $n -gt 0 ]] || die "service password: no service account $name"
    info "Changed the password of $name"
    if [[ $generate == 1 ]]; then info "Its password, shown only now: $SVC_PW"; fi
}

# service enable|disable|delete NAME. Deleting an account also takes it out
# of its groups.
service_modify() {
    local action=$1 name=${2-} q n m=0
    [[ $# -eq 2 ]] || die "service $action: usage: $PROG service $action NAME"
    check_service_name "$name" "service $action"
    db_groups_ready write
    q=$(sql_quote "$name")
    case $action in
        enable)  n=$(db_change "UPDATE service_accounts SET active = 1 WHERE username = $q;") ;;
        disable) n=$(db_change "UPDATE service_accounts SET active = 0 WHERE username = $q;") ;;
        delete)  n=$(db_change "DELETE FROM service_accounts WHERE username = $q;")
                 if [[ $n -gt 0 ]]; then m=$(db_change "DELETE FROM group_members WHERE username = $q;"); fi ;;
    esac
    [[ $n -gt 0 ]] || die "service $action: no service account $name"
    case $action in
        enable)  info "Enabled $name" ;;
        disable) info "Disabled $name" ;;
        delete)  info "Deleted $name$( ((m)) && echo ", and took it out of $m group(s)")" ;;
    esac
}

# service label NAME LABEL ('' removes it)
service_label() {
    [[ $# -eq 2 ]] || die "service label: usage: $PROG service label NAME LABEL ('' removes the label)"
    local name=$1 n
    check_service_name "$name" "service label"
    validate_label "$name" "$2" || die "service label: $ERR"
    db_groups_ready write
    n=$(db_change "UPDATE service_accounts SET label = $(sql_quote "$R_LABEL") WHERE username = $(sql_quote "$name");")
    [[ $n -gt 0 ]] || die "service label: no service account $name"
    if [[ -n $R_LABEL ]]; then info "Labeled $name: $R_LABEL"; else info "Removed the label of $name"; fi
}

cmd_group() {
    local sub=${1-}
    [[ $# -eq 0 ]] || shift
    case $sub in
        add)    group_add "$@" ;;
        delete) group_delete "$@" ;;
        list)   [[ $# -eq 0 ]] || die "group list: too many arguments"
                db_groups_ready read
                db_table <<EOF
SELECT g.name AS "group",
       coalesce((SELECT string_agg(m.username, ' ' ORDER BY m.username$SORT_C)
                   FROM group_members m WHERE m.user_group = g.name), '') AS members,
       coalesce((SELECT string_agg(a.device_group || ':' || coalesce(a.role, CAST(a.priv_lvl AS text)), ' ' ORDER BY a.device_group$SORT_C)
                   FROM group_access a WHERE a.user_group = g.name), '') AS "device groups:access",
       g.label
  FROM user_groups g ORDER BY g.name$SORT_C;
EOF
                ;;
        label)  group_label "$@" ;;
        *) die "group: usage: $PROG group add|delete|list|label ... (see '$PROG help')" ;;
    esac
}

# group add NAME [-l LABEL]
group_add() {
    local name='' label=''
    while [[ $# -gt 0 ]]; do
        case $1 in
            -l|--label) label=${2?--label needs a value}; shift 2 ;;
            -?*)        die "group add: unknown option '$1'" ;;
            *)          [[ -z $name ]] || die "group add: only one group at a time"; name=$1; shift ;;
        esac
    done
    [[ -n $name ]] || die "group add: usage: $PROG group add NAME [-l LABEL]"
    check_group_name "$name" "group add"
    validate_label "$name" "$label" || die "group add: $ERR"
    db_groups_ready write
    [[ $(db_value "SELECT count(*) FROM user_groups WHERE name = $(sql_quote "$name");") == 0 ]] \
        || die "group add: group $name already exists"
    printf 'INSERT INTO user_groups (name, label) VALUES (%s, %s);\n' "$(sql_quote "$name")" "$(sql_quote "$R_LABEL")" \
        | db_run >/dev/null
    info "Added group $name"
}

# group delete NAME: with its members, access and rules, in one transaction.
group_delete() {
    [[ $# -eq 1 ]] || die "group delete: usage: $PROG group delete NAME"
    local q out
    check_group_name "$1" "group delete"
    db_groups_ready write
    group_exists "$1" "group delete"
    q=$(sql_quote "$1")
    out=$(db_run <<EOF
BEGIN;
SELECT (SELECT count(*) FROM group_members WHERE user_group = $q) || ' ' || (SELECT count(*) FROM group_access WHERE user_group = $q);
DELETE FROM group_rules WHERE user_group = $q;
DELETE FROM group_access WHERE user_group = $q;
DELETE FROM group_members WHERE user_group = $q;
DELETE FROM user_groups WHERE name = $q;
COMMIT;
EOF
    ) || die "group delete: could not delete $1"
    info "Deleted group $1, with its ${out%% *} member(s) and ${out##* } device group(s)"
}

# group label NAME LABEL ('' removes it)
group_label() {
    [[ $# -eq 2 ]] || die "group label: usage: $PROG group label NAME LABEL ('' removes the label)"
    local n
    check_group_name "$1" "group label"
    validate_label "$1" "$2" || die "group label: $ERR"
    db_groups_ready write
    n=$(db_change "UPDATE user_groups SET label = $(sql_quote "$R_LABEL") WHERE name = $(sql_quote "$1");")
    [[ $n -gt 0 ]] || die "group label: no group '$1'"
    if [[ -n $R_LABEL ]]; then info "Labeled group $1: $R_LABEL"; else info "Removed the label of group $1"; fi
}

# member add|delete GROUP USER...
cmd_member() {
    local sub=${1-} group user q added=0 n u known
    [[ $# -eq 0 ]] || shift
    [[ ($sub == add || $sub == delete) && $# -ge 2 ]] \
        || die "member: usage: $PROG member add|delete GROUP USER..."
    group=$1; shift
    check_group_name "$group" "member $sub"
    for user in "$@"; do check_username "$user" "member $sub"; done
    db_groups_ready write
    group_exists "$group" "member $sub"
    q=$(sql_quote "$group")
    if [[ $sub == add ]]; then
        # One transaction. For each user, in order, it prints how many rows
        # the INSERT added (0 if the user is already in the group), then how
        # many YubiKeys and service accounts the user has.
        local out i=0
        local -a res
        out=$(
            {
                echo 'BEGIN;'
                for user in "$@"; do
                    sql_quote_to u "$user"
                    db_change_sql "INSERT INTO group_members (user_group, username) VALUES ($q, $u)
 ON CONFLICT (user_group, username) DO NOTHING;"
                    printf 'SELECT (SELECT count(*) FROM yubikeys WHERE username = %s)\n     + (SELECT count(*) FROM service_accounts WHERE username = %s);\n' "$u" "$u"
                done
                echo 'COMMIT;'
            } | db_run
        )
        mapfile -t res <<<"$out"
        for user in "$@"; do
            n=${res[i]} known=${res[i + 1]}
            i=$((i + 2))
            if [[ $n == 0 ]]; then info "$user is already in $group"; continue; fi
            if [[ $known == 0 ]]; then
                warn "$user has no YubiKey and is not a service account (yet)"
            fi
            added=$((added + 1))
        done
        if [[ $added -gt 0 ]]; then info "Added $added member(s) to $group"; fi
    else
        # The users are taken out in order, and the first one that is not in
        # the group ends the command with an error; the ones before it stay
        # out. One statement does this: it deletes the listed users before the
        # first one that is not a member. A user named a second time is not a
        # member by then, so the list stops before that name.
        local values=''
        local -A seen=()
        for user in "$@"; do
            [[ -z ${seen[$user]-} ]] || break
            seen[$user]=1
            sql_quote_to u "$user"
            values+="${values:+, }(${#seen[@]}, $u)"
        done
        n=$(db_change "WITH args (n, username) AS (VALUES $values)
DELETE FROM group_members
 WHERE user_group = $q
   AND username IN (SELECT username FROM args
                     WHERE n < (SELECT coalesce(min(n), $((${#seen[@]} + 1))) FROM args
                                 WHERE username NOT IN (SELECT username FROM group_members WHERE user_group = $q)));")
        [[ $n -eq $# ]] || die "member delete: ${*:n+1:1} is not in $group"
        info "Took $n member(s) out of $group"
    fi
}

cmd_access() {
    local sub=${1-}
    [[ $# -eq 0 ]] || shift
    case $sub in
        set)    access_set "$@" ;;
        delete) access_delete "$@" ;;
        list)   access_list "$@" ;;
        check)  access_check "$@" ;;
        *) die "access: usage: $PROG access set|delete|list|check ... (see '$PROG help')" ;;
    esac
}

# access set GROUP DEVICE_GROUP ROLE|PRIV_LVL [-r RADIUS_REPLY]: add the
# access, or change its role or privilege level (and its RADIUS reply, if -r is
# given). group_access keeps a role's level too, for programs that know no
# roles.
access_set() {
    local -a args=()
    local reply='' reply_set=0 group dev access g d a update n
    while [[ $# -gt 0 ]]; do
        case $1 in
            -r|--radius-reply) reply=${2?--radius-reply needs a value}; reply_set=1; shift 2 ;;
            -?*)               die "access set: unknown option '$1'" ;;
            *)                 args+=("$1"); shift ;;
        esac
    done
    [[ ${#args[@]} -eq 3 ]] \
        || die "access set: usage: $PROG access set GROUP DEVICE_GROUP ROLE|PRIV_LVL [-r RADIUS_REPLY]"
    group=${args[0]} dev=${args[1]} access=${args[2]}
    check_group_name "$group" "access set"
    check_device_group "$dev" "access set"
    if [[ $access == [0-9]* ]]; then
        check_priv_lvl "$access" "access set"
        if [[ $reply_set == 1 ]]; then check_radius_reply "$reply" "access set"; fi
    else
        check_role_name "$access" "access set"
        [[ $reply_set == 0 ]] \
            || die "access set: -r goes with a privilege level; a role sends what each platform needs ('$PROG platform list $access')"
    fi
    db_groups_ready write
    group_exists "$group" "access set"
    g=$(sql_quote "$group") d=$(sql_quote "$dev") a=$(sql_quote "$access")
    if [[ $access == [0-9]* ]]; then
        update="priv_lvl = excluded.priv_lvl, role = NULL"
        if [[ $reply_set == 1 ]]; then update+=", radius_reply = excluded.radius_reply"; fi
        printf 'INSERT INTO group_access (user_group, device_group, priv_lvl, radius_reply) VALUES (%s, %s, %s, %s)\n ON CONFLICT (user_group, device_group) DO UPDATE SET %s;\n' \
            "$g" "$d" "$access" "$(sql_quote "$reply")" "$update" | db_run >/dev/null
        info "Group $group may use device group $dev, at privilege level $access"
        return
    fi
    role_exists "$access" "access set"
    printf 'INSERT INTO group_access (user_group, device_group, priv_lvl, role) SELECT %s, %s, priv_lvl, name FROM roles WHERE name = %s\n ON CONFLICT (user_group, device_group) DO UPDATE SET priv_lvl = excluded.priv_lvl, radius_reply = excluded.radius_reply, role = excluded.role;\n' \
        "$g" "$d" "$a" | db_run >/dev/null
    info "Group $group may use device group $dev, with the role $access"
    n=$(db_value "SELECT count(*) FROM group_rules WHERE user_group = $g AND device_group = $d;")
    if [[ $n -gt 0 ]]; then info "Its $n command rule(s) stay, in place of the role's"; fi
    role_unnamed "$access"
}

# access delete GROUP DEVICE_GROUP: with its rules.
access_delete() {
    [[ $# -eq 2 ]] || die "access delete: usage: $PROG access delete GROUP DEVICE_GROUP"
    local g d out
    check_group_name "$1" "access delete"
    check_device_group "$2" "access delete"
    db_groups_ready write
    g=$(sql_quote "$1") d=$(sql_quote "$2")
    out=$(db_run <<EOF
BEGIN;
SELECT (SELECT count(*) FROM group_access WHERE user_group = $g AND device_group = $d) || ' '
    || (SELECT count(*) FROM group_rules WHERE user_group = $g AND device_group = $d);
DELETE FROM group_rules WHERE user_group = $g AND device_group = $d;
DELETE FROM group_access WHERE user_group = $g AND device_group = $d;
COMMIT;
EOF
    ) || die "access delete: could not delete the access"
    [[ ${out%% *} -gt 0 ]] || die "access delete: group $1 has no access to device group $2"
    info "Group $1 may no longer use device group $2 (${out##* } rule(s) deleted)"
}

# access list [GROUP]
access_list() {
    [[ $# -le 1 ]] || die "access list: usage: $PROG access list [GROUP]"
    local where=''
    if [[ $# -eq 1 ]]; then
        check_group_name "$1" "access list"
        where="WHERE a.user_group = $(sql_quote "$1")"
    fi
    db_groups_ready read
    db_table <<EOF
SELECT a.user_group AS "group", a.device_group AS "device group", coalesce(a.role, '') AS role, a.priv_lvl AS "priv-lvl",
       CASE (SELECT count(*) FROM group_rules r WHERE r.user_group = a.user_group AND r.device_group = a.device_group)
            WHEN 0 THEN CASE WHEN o.rule <> 'permit service=shell' THEN o.rule ELSE 'every command' END
            ELSE (SELECT count(*) FROM group_rules r WHERE r.user_group = a.user_group AND r.device_group = a.device_group) || ' rule(s)'
       END AS "TACACS+ commands",
       CASE WHEN a.role IS NULL THEN a.radius_reply ELSE 'for each platform' END AS "RADIUS reply"
  FROM group_access a LEFT JOIN roles o ON o.name = a.role $where ORDER BY a.user_group$SORT_C, a.device_group$SORT_C;
EOF
}

# access check USER DEVICE_GROUP [PLATFORM]: what Radiator's GroupAccess clause
# finds for USER on a device in DEVICE_GROUP (of PLATFORM, or with none), with
# the same query. Exits 1 when USER may not log in there.
access_check() {
    [[ $# -eq 2 || $# -eq 3 ]] || die "access check: usage: $PROG access check USER DEVICE_GROUP [PLATFORM]"
    local user=$1 dev=$2 platform=${3-} from row rules reply g p d o q n
    check_username "$user" "access check"
    check_device_group "$dev" "access check"
    db_groups_ready read
    if [[ -n $platform ]]; then check_platform "$platform" "access check"; fi
    from="FROM access_replies a LEFT JOIN role_replies r ON r.role = a.role AND r.platform = '$platform'
 WHERE a.username = $(sql_quote "$user") AND a.device_group IN ($(sql_quote "$dev"), '*')"
    row=$(db_value "SELECT a.user_group || ' ' || a.priv_lvl || ' ' || a.device_group || ' ' || coalesce(a.role, '') $from
 AND coalesce(r.allowed, 1) = 1
 ORDER BY a.priv_lvl DESC, a.device_group = '*', a.user_group$SORT_C LIMIT 1;")
    n=$(db_value "SELECT count(*) $from;")
    if [[ -z $row && $n != 0 ]]; then
        info "$user may not log in to $platform devices in $dev: their role has no name on $platform (add it with '$PROG role name ROLE $platform NAME')"
        exit 1
    fi
    if [[ -z $row ]]; then
        q=$(sql_quote "$user")
        if [[ $(db_value "SELECT (SELECT count(*) FROM yubikeys WHERE username = $q
                                  AND coalesce(CAST(active AS text), '1') NOT IN ('0', ''))
                              + (SELECT count(*) FROM service_accounts WHERE username = $q AND active = 1);") == 0 ]]; then
            info "$user may not log in to devices in $dev: they have no active YubiKey and are no active service account"
        else
            info "$user may not log in to devices in $dev: none of their groups may use it"
        fi
        exit 1
    fi
    read -r g p d o <<<"$row"
    from+=" AND a.user_group = $(sql_quote "$g") AND a.device_group = $(sql_quote "$d")"
    rules=$(db_value "SELECT a.tacacs_reply $from;")
    reply=$(db_value "SELECT coalesce(r.radius_reply, a.radius_reply) $from;")
    info "$user may log in to ${platform:+$platform }devices in $dev, as a member of $g (access to $d), ${o:+with the role $o, }at privilege level $p"
    info "TACACS+ rules, the first that matches decides:"
    RULES=$rules perl -e 'binmode STDOUT; print map { "  $_\n" } $ENV{RULES} =~ /OSC-Authorize-Group="([^"]*)"/g'
    info "RADIUS reply: ${reply:-(none)}"
}

# rule add|delete|list GROUP DEVICE_GROUP ...
cmd_rule() {
    local sub=${1-}
    [[ $# -eq 0 ]] || shift
    case $sub in
        add)    rule_add "$@" ;;
        delete) rule_delete "$@" ;;
        list)   rule_list "$@" ;;
        *) die "rule: usage: $PROG rule add|delete|list GROUP DEVICE_GROUP ... (see '$PROG help')" ;;
    esac
}

# access_exists GROUP DEVICE_GROUP COMMAND
access_exists() {
    [[ $(db_value "SELECT count(*) FROM group_access WHERE user_group = $(sql_quote "$1") AND device_group = $(sql_quote "$2");") == 1 ]] \
        || die "$3: group $1 has no access to device group $2 (add it with '$PROG access set $1 $2 ROLE')"
}

# rule add GROUP DEVICE_GROUP RULE [--seq N]: by default after the last rule.
rule_add() {
    local -a args=()
    local seq='' g d n
    while [[ $# -gt 0 ]]; do
        case $1 in
            --seq) seq=${2?--seq needs a number}; shift 2 ;;
            -?*)   die "rule add: unknown option '$1'" ;;
            *)     args+=("$1"); shift ;;
        esac
    done
    [[ ${#args[@]} -eq 3 ]] || die "rule add: usage: $PROG rule add GROUP DEVICE_GROUP 'RULE' [--seq N]"
    check_group_name "${args[0]}" "rule add"
    check_device_group "${args[1]}" "rule add"
    [[ -z $seq || $seq =~ ^[1-9][0-9]{0,8}$ ]] || die "rule add: invalid --seq '$seq' (a whole number from 1)"
    check_rule "${args[2]}" "rule add"
    db_groups_ready write
    access_exists "${args[0]}" "${args[1]}" "rule add"
    g=$(sql_quote "${args[0]}") d=$(sql_quote "${args[1]}")
    if [[ -z $seq ]]; then
        seq=$(db_value "SELECT coalesce(max(seq), 0) + 10 FROM group_rules WHERE user_group = $g AND device_group = $d;")
    elif [[ $(db_value "SELECT count(*) FROM group_rules WHERE user_group = $g AND device_group = $d AND seq = $seq;") != 0 ]]; then
        die "rule add: there is already a rule $seq for group ${args[0]} on device group ${args[1]}"
    fi
    printf 'INSERT INTO group_rules (user_group, device_group, seq, rule) VALUES (%s, %s, %s, %s);\n' \
        "$g" "$d" "$seq" "$(sql_quote "$RULE")" | db_run >/dev/null
    n=$(db_value "SELECT count(*) FROM group_rules WHERE user_group = $g AND device_group = $d;")
    info "Added rule $seq for group ${args[0]} on device group ${args[1]} ($n rule(s); a command no rule matches is denied)"
}

# rule delete GROUP DEVICE_GROUP SEQ
rule_delete() {
    [[ $# -eq 3 ]] || die "rule delete: usage: $PROG rule delete GROUP DEVICE_GROUP SEQ"
    local n
    check_group_name "$1" "rule delete"
    check_device_group "$2" "rule delete"
    [[ $3 =~ ^[1-9][0-9]{0,8}$ ]] || die "rule delete: invalid SEQ '$3'"
    db_groups_ready write
    n=$(db_change "DELETE FROM group_rules WHERE user_group = $(sql_quote "$1") AND device_group = $(sql_quote "$2") AND seq = $3;")
    [[ $n -gt 0 ]] || die "rule delete: group $1 has no rule $3 on device group $2"
    info "Deleted rule $3 for group $1 on device group $2"
}

# rule list GROUP DEVICE_GROUP
rule_list() {
    [[ $# -eq 2 ]] || die "rule list: usage: $PROG rule list GROUP DEVICE_GROUP"
    check_group_name "$1" "rule list"
    check_device_group "$2" "rule list"
    db_groups_ready read
    access_exists "$1" "$2" "rule list"
    db_table <<EOF
SELECT seq, rule FROM group_rules
 WHERE user_group = $(sql_quote "$1") AND device_group = $(sql_quote "$2") ORDER BY seq;
EOF
}

# --------------------------------------------------------------------------
# Roles and platforms
#
# A role is what a group may do on every type of device: a privilege level, a
# TACACS+ command rule, and the name that the devices of each platform in
# NAMED_PLATFORMS have for it. role_replies_sql turns it into what each
# platform needs. A platform of the site's own has that in the table platforms,
# as texts with the marks <role> and <level>.
# --------------------------------------------------------------------------

# A role's name starts with a letter, so 'access set' can tell it from a
# privilege level.
check_role_name() {
    [[ $1 =~ ^[A-Za-z][A-Za-z0-9._-]{0,63}$ ]] \
        || die "$2: invalid role '$1' (a letter, then up to 63 letters, digits and . _ -)"
}

# check_platform_name NAME COMMAND: the name of a new one. (In another locale
# than C, [a-z] takes letters such as é too.)
check_platform_name() {
    local LC_ALL=C
    [[ $1 =~ ^[a-z][a-z0-9-]{0,31}$ ]] \
        || die "$2: invalid name '$1' (a lower-case letter, then up to 31 lower-case letters, digits and -)"
    [[ $1 != unknown ]] || die "$2: unknown is Radiator's word for a device with no platform; use another name"
}

# check_platform NAME COMMAND: exit unless NAME is a platform, a built-in one
# or the site's own. It reads the database: run it after db_groups_ready.
check_platform() {
    local names
    names=$(db_value "SELECT string_agg(name, ' ' ORDER BY name$SORT_C) FROM platforms WHERE radius_reply || tacacs_rule <> '';")
    names="${PLATFORMS[*]}${names:+ $names}"
    [[ " $names " == *" $1 "* && $1 != *' '* && -n $1 ]] || die "$2: no platform '$1' (one of: $names)"
}

# platform_kind NAME: own for a platform of the site's own, built-in for
# another, or nothing when there is none.
platform_kind() {
    if [[ " ${PLATFORMS[*]} " == *" $1 "* ]]; then
        db_value "SELECT CASE WHEN count(*) = 0 THEN 'built-in' ELSE 'own' END FROM platforms WHERE name = $(sql_quote "$1") AND radius_reply || tacacs_rule <> '';"
    else
        db_value "SELECT CASE WHEN radius_reply || tacacs_rule = '' THEN 'built-in' ELSE 'own' END FROM platforms WHERE name = $(sql_quote "$1");"
    fi
}

# Check the TACACS+ rule of a platform of the site's own: one service, by its
# plain name, and in braces what the device gets. The rule comes before the
# group's command rules, and the first one that matches decides. Radiator
# takes each word of a rule as a regular expression for one argument of the
# request, matched whole: so this form matches no command and no other service.
# It reads \NNN as one character, puts other text in place of %u and the like,
# and takes a second {...} for a condition: all are refused. So is an item over
# 255 bytes: TACACS+ has one byte for its length. Sets SERVICE.
check_platform_rule() {
    local LC_ALL=C long=${1//<level>/00} form='^permit service=([A-Za-z0-9_-]{1,64}) \{[^ {}=*]+[=*][^ {}]+( [^ {}=*]+[=*][^ {}]+)*\}$'
    if [[ $1 == *[![:print:]]* || $1 == *[\"\\%]* ]]; then
        die "$2: the TACACS+ rule may have only ASCII characters, with no double quote, backslash or percent sign"
    fi
    [[ ${#1} -le 1000 ]] || die "$2: the TACACS+ rule is longer than 1000 characters"
    [[ $1 =~ $form ]] \
        || die "$2: invalid TACACS+ rule '$1' (only 'permit service=NAME {ATTRIBUTE=VALUE ...}', with letters, digits, _ and - in NAME)"
    SERVICE=${BASH_REMATCH[1]}
    [[ " ${SERVICES[*]} " != *" $SERVICE "* ]] \
        || die "$2: the service $SERVICE is built in: a rule for it could open what a role doesn't allow"
    [[ ! ${long//<role>/$(printf '0%.0s' {1..64})} =~ [^\ {}]{256} ]] \
        || die "$2: an ATTRIBUTE=VALUE in the TACACS+ rule is longer than 255 bytes (<role> counts as 64, <level> as 2)"
}

# Check the RADIUS reply of a platform of the site's own. A device with no
# platform gets it for every role, so a value that Radiator can't send would
# stop all their logins. It sends no answer for a value over 247 bytes (the
# limit for a vendor's attribute), and its process ends at a character over
# 255: \777, or the euro sign from PostgreSQL.
check_platform_reply() {
    local rc=0
    check_radius_reply "$1" "$2"
    REPLY_TEXT=$1 perl -e '
        (my $s = $ENV{REPLY_TEXT}) =~ s/<level>/00/g;
        $s =~ s/<role>/"0" x 64/ge;
        exit 2 if $s =~ /[^ -~]|\\\d{3}/;
        while ($s =~ /= *(?:"((?:\\"|[^"])*)"|([^,"]*))/g) {
            (my $value = $1 // $2) =~ s/\\"/"/g;
            exit 3 if length $value > 247;
        }' || rc=$?
    case $rc in
        0) ;;
        2) die "$2: the RADIUS reply may have only ASCII characters, with no octal escape (\\NNN)" ;;
        3) die "$2: a value in the RADIUS reply is longer than 247 bytes (<role> counts as 64, <level> as 2)" ;;
        *) die "$2: could not check the RADIUS reply" ;;
    esac
}

# check_marks TEXT COMMAND: <role> and <level> are the only marks.
check_marks() {
    local rest=${1//<role>/} mark='<[A-Za-z_-]+>'
    [[ ! ${rest//<level>/} =~ $mark ]] || die "$2: unknown mark ${BASH_REMATCH[0]} (there are <role> and <level>)"
}

# has_service_type RADIUS_REPLY: whether it has the attribute Service-Type
# (User-Service is another name for it in Radiator's dictionary).
has_service_type() {
    REPLY_TEXT=$1 perl -e '
        (my $s = $ENV{REPLY_TEXT}) =~ s/"(?:\\"|[^"])*"/""/g;
        exit($s =~ /(?:^|,)\s*(?:Service-Type|User-Service)\s*=/ ? 0 : 1)'
}

# role_exists NAME COMMAND: exit unless the role exists.
role_exists() {
    [[ $(db_value "SELECT count(*) FROM roles WHERE name = $(sql_quote "$1");") == 1 ]] \
        || die "$2: no role '$1' (add it with '$PROG role set $1 PRIV_LVL')"
}

# role_unnamed ROLE: say which platforms refuse the role, for want of a name.
role_unnamed() {
    local names
    names=$(db_value "SELECT string_agg(platform, ', ' ORDER BY platform$SORT_C) FROM role_replies WHERE role = $(sql_quote "$1") AND allowed = 0;")
    if [[ -n $names ]]; then
        info "These platforms refuse it until they have a name for it ('$PROG role name $1 PLATFORM NAME'): $names"
    fi
}

cmd_role() {
    local sub=${1-}
    [[ $# -eq 0 ]] || shift
    case $sub in
        list)   [[ $# -eq 0 ]] || die "role list: too many arguments"
                db_groups_ready read
                db_table <<EOF
SELECT o.name AS role, o.priv_lvl AS "priv-lvl",
       CASE WHEN o.rule = 'permit service=shell' THEN 'every command' ELSE o.rule END AS "TACACS+ commands",
       coalesce((SELECT string_agg(n.platform || ':' || n.name, ' ' ORDER BY n.platform$SORT_C)
                   FROM role_names n WHERE n.role = o.name), '') AS "platforms:name",
       o.label
  FROM roles o ORDER BY o.name$SORT_C;
EOF
                ;;
        set)    role_set "$@" ;;
        name)   role_name "$@" ;;
        delete) role_delete "$@" ;;
        *) die "role: usage: $PROG role list|set|name|delete ... (see '$PROG help')" ;;
    esac
}

# role set ROLE PRIV_LVL [-c RULE] [-l LABEL]: add the role, or change what is
# given. Access with the role gets the new level too.
role_set() {
    local -a args=()
    local rule='' label='' rule_set=0 label_set=0 name priv q update out
    while [[ $# -gt 0 ]]; do
        case $1 in
            -c|--commands) rule=${2?--commands needs a rule}; rule_set=1; shift 2 ;;
            -l|--label)    label=${2?--label needs a value}; label_set=1; shift 2 ;;
            -?*)           die "role set: unknown option '$1'" ;;
            *)             args+=("$1"); shift ;;
        esac
    done
    [[ ${#args[@]} -eq 2 ]] || die "role set: usage: $PROG role set ROLE PRIV_LVL [-c RULE] [-l LABEL]"
    name=${args[0]} priv=${args[1]}
    check_role_name "$name" "role set"
    check_priv_lvl "$priv" "role set"
    RULE='permit service=shell'
    if [[ $rule_set == 1 ]]; then check_rule "$rule" "role set"; fi
    validate_label "$name" "$label" || die "role set: $ERR"
    db_groups_ready write
    q=$(sql_quote "$name")
    update="priv_lvl = excluded.priv_lvl"
    if [[ $rule_set == 1 ]]; then update+=", rule = excluded.rule"; fi
    if [[ $label_set == 1 ]]; then update+=", label = excluded.label"; fi
    out=$(db_run <<EOF
BEGIN;
SELECT count(*) FROM roles WHERE name = $q;
INSERT INTO roles (name, label, priv_lvl, rule) VALUES ($q, $(sql_quote "$R_LABEL"), $priv, $(sql_quote "$RULE"))
    ON CONFLICT (name) DO UPDATE SET $update;
UPDATE group_access SET priv_lvl = $priv WHERE role = $q;
COMMIT;
EOF
    ) || die "role set: could not set $name"
    if [[ $out == 0 ]]; then info "Added role $name, at privilege level $priv"; else info "Changed role $name, at privilege level $priv"; fi
    role_unnamed "$name"
}

# role name ROLE PLATFORM NAME ('' removes it). No spaces: Radiator splits a
# TACACS+ rule at them.
role_name() {
    [[ $# -eq 3 ]] || die "role name: usage: $PROG role name ROLE PLATFORM NAME ('' removes the name)"
    local name=$1 platform=$2 q n
    check_role_name "$name" "role name"
    [[ -z $3 || $3 =~ ^[A-Za-z0-9._@+-]{1,64}$ ]] \
        || die "role name: invalid name '$3' (up to 64 letters, digits and . _ @ + -)"
    db_groups_ready write
    check_platform "$platform" "role name"
    if [[ $(platform_kind "$platform") == own ]]; then
        [[ $(db_value "SELECT radius_reply || tacacs_rule FROM platforms WHERE name = '$platform';") == *'<role>'* ]] \
            || die "role name: $platform needs no names for roles: there is no <role> in its texts"
    else
        [[ " ${NAMED_PLATFORMS[*]} " == *" $platform "* ]] \
            || die "role name: $platform has no names for roles$([[ $platform == linux ]] || echo ': it goes by the privilege level')"
    fi
    role_exists "$name" "role name"
    q=$(sql_quote "$name")
    if [[ -z $3 ]]; then
        n=$(db_change "DELETE FROM role_names WHERE role = $q AND platform = '$platform';")
        [[ $n -gt 0 ]] || die "role name: $platform has no name for the role $name"
        info "Removed the name of the role $name on $platform: these devices refuse it now"
        return
    fi
    printf "INSERT INTO role_names (role, platform, name) VALUES (%s, '%s', %s)\n ON CONFLICT (role, platform) DO UPDATE SET name = excluded.name;\n" \
        "$q" "$platform" "$(sql_quote "$3")" | db_run >/dev/null
    info "The role $name is $3 on $platform"
}

# role delete ROLE: only one that no access uses. (SQLite doesn't delete the
# names with the role.)
role_delete() {
    [[ $# -eq 1 ]] || die "role delete: usage: $PROG role delete ROLE"
    local q used
    check_role_name "$1" "role delete"
    db_groups_ready write
    role_exists "$1" "role delete"
    q=$(sql_quote "$1")
    used=$(db_value "SELECT string_agg(user_group || ' on ' || device_group, ', ' ORDER BY user_group$SORT_C, device_group$SORT_C) FROM group_access WHERE role = $q;")
    [[ -z $used ]] || die "role delete: $1 is in use: $used"
    printf 'BEGIN;\nDELETE FROM roles WHERE name = %s;\nDELETE FROM role_names WHERE role = %s;\nCOMMIT;\n' "$q" "$q" \
        | db_run >/dev/null || die "role delete: could not delete $1"
    info "Deleted role $1"
}

# platform list [ROLE], platform on|off PLATFORM: what a device with no
# platform gets over RADIUS, one line for each platform. platform add and
# delete: those of the site's own.
cmd_platform() {
    local sub=${1-} role=${2-} q send n
    case $sub in
        list)
            [[ $# -le 2 ]] || die "platform list: usage: $PROG platform list [ROLE]"
            if [[ -n $role ]]; then check_role_name "$role" "platform list"; fi
            db_groups_ready read
            if [[ -n $role ]]; then
                role_exists "$role" "platform list"
            else
                role=$(db_value "SELECT name FROM roles ORDER BY name <> 'admin', priv_lvl DESC, name$SORT_C LIMIT 1;")
                [[ -n $role ]] || die "platform list: there are no roles (add one with '$PROG role set ROLE PRIV_LVL')"
            fi
            q=$(sql_quote "$role")
            db_table <<EOF
SELECT p.name AS platform, CASE WHEN p.send = 1 THEN 'on' ELSE 'off' END AS send,
       CASE WHEN r.shared = '' THEN '(TACACS+ only)'
            ELSE coalesce(r.shared, '(no name for the role: role name $role ' || p.name || ' NAME)') END AS "the role $role"
  FROM platforms p JOIN role_replies r ON r.platform = p.name AND r.role = $q ORDER BY p.name$SORT_C;
EOF
            ;;
        on|off)
            [[ $# -eq 2 ]] || die "platform $sub: usage: $PROG platform $sub PLATFORM"
            db_groups_ready write
            check_platform "$2" "platform $sub"
            [[ $2 != linux && $(db_value "SELECT count(*) FROM platforms WHERE name = '$2' AND radius_reply = '' AND tacacs_rule <> '';") == 0 ]] \
                || die "platform $sub: $2 gets no RADIUS attributes, so there is nothing to turn on or off"
            send=$([[ $sub == on ]] && echo 1 || echo 0)
            n=$(db_change "UPDATE platforms SET send = $send WHERE name = '$2' AND send <> $send;") \
                || die "platform $sub: could not change $2"
            if [[ $n == 0 ]]; then
                info "$2 is already $sub"
            elif [[ $sub == on ]]; then
                info "A device with no platform gets the attributes for $2 too"
            else
                info "A device with no platform no longer gets the attributes for $2"
            fi ;;
        add)    shift; platform_add "$@" ;;
        delete) shift; platform_delete "$@" ;;
        *) die "platform: usage: $PROG platform list|on|off|add|delete ... (see '$PROG help')" ;;
    esac
}

# platform add [--update] NAME [-r RADIUS_REPLY] [-t TACACS_RULE]. With
# --update, one that is there gets what is given, and keeps the rest.
platform_add() {
    local -a args=()
    local reply='' rule='' reply_set=0 rule_set=0 update=0 name q kind other send=1 set='' roles
    while [[ $# -gt 0 ]]; do
        case $1 in
            -r|--radius-reply) reply=${2?--radius-reply needs a value}; reply_set=1; shift 2 ;;
            -t|--tacacs-rule)  rule=${2?--tacacs-rule needs a value}; rule_set=1; shift 2 ;;
            --update)          update=1; shift ;;
            -?*)               die "platform add: unknown option '$1'" ;;
            *)                 args+=("$1"); shift ;;
        esac
    done
    [[ ${#args[@]} -eq 1 && $reply_set$rule_set != 00 ]] \
        || die "platform add: usage: $PROG platform add [--update] NAME [-r RADIUS_REPLY] [-t TACACS_RULE] (one of the two, or both)"
    name=${args[0]}
    check_platform_name "$name" "platform add"
    [[ -n ${reply// /} ]] || reply=''
    check_platform_reply "$reply" "platform add"
    SERVICE=''
    if [[ -n $rule ]]; then check_platform_rule "$rule" "platform add"; fi
    check_marks "$reply $rule" "platform add"
    db_groups_ready write
    q=$(sql_quote "$name")
    kind=$(platform_kind "$name")
    [[ $kind != built-in ]] || die "platform add: $name is a built-in platform; use another name"
    [[ -z $kind || $update == 1 ]] || die "platform add: $name is there already (change it with --update)"
    if [[ -n $SERVICE ]]; then
        # Over TACACS+, the first rule for a service decides, whatever the device.
        other="permit service=$SERVICE {"
        other=$(db_value "SELECT name FROM platforms WHERE name <> $q AND substr(tacacs_rule, 1, ${#other}) = '$other';")
        [[ -z $other ]] || die "platform add: the service $SERVICE is in the rule of $other already"
    fi
    if [[ $kind == own ]]; then
        if [[ $reply_set == 1 ]]; then set="radius_reply = $(sql_quote "$reply")"; else reply=$(db_value "SELECT radius_reply FROM platforms WHERE name = $q;"); fi
        if [[ $rule_set == 1 ]]; then set+="${set:+, }tacacs_rule = $(sql_quote "$rule")"; else rule=$(db_value "SELECT tacacs_rule FROM platforms WHERE name = $q;"); fi
    fi
    [[ -n $reply$rule ]] || die "platform add: $name needs a RADIUS reply or a TACACS+ rule$([[ -z $kind ]] || echo " (delete it with '$PROG platform delete $name')")"
    if [[ $kind == own ]]; then
        db_change "UPDATE platforms SET $set WHERE name = $q;" >/dev/null || die "platform add: could not change $name"
        info "Changed platform $name"
        send=$(db_value "SELECT send FROM platforms WHERE name = $q;")
        if [[ $reply_set$send == 11 ]] && has_service_type "$reply"; then
            warn "its RADIUS reply has Service-Type, for which another brand may refuse a login: turn it off with '$PROG platform off $name'"
        fi
    else
        if has_service_type "$reply"; then send=0; fi
        printf 'INSERT INTO platforms (name, send, radius_reply, tacacs_rule) VALUES (%s, %s, %s, %s);\n' \
            "$q" "$send" "$(sql_quote "$reply")" "$(sql_quote "$rule")" | db_run >/dev/null || die "platform add: could not add $name"
        info "Added platform $name"
        if [[ $send == 0 ]]; then
            info "A device with no platform doesn't get its attributes: they have Service-Type, for which another brand may refuse a login ('$PROG platform on $name' turns them on)"
        fi
    fi
    if [[ $reply_set == 1 && -n $reply ]]; then
        info "Radiator leaves out an attribute that its dictionary doesn't have: add it to /etc/radiator/dictionary.local, and restart Radiator"
    fi
    roles=$(db_value "SELECT string_agg(role, ', ' ORDER BY role$SORT_C) FROM role_replies WHERE platform = $q AND allowed = 0;")
    if [[ -n $roles ]]; then info "It refuses these roles until they have a name on it ('$PROG role name ROLE $name NAME'): $roles"; fi
}

# platform delete NAME: one of the site's own, with the roles' names on it. Where
# a built-in one has the same name, that one is back.
platform_delete() {
    [[ $# -eq 1 ]] || die "platform delete: usage: $PROG platform delete NAME"
    local q n delete="DELETE FROM platforms"
    db_groups_ready write
    check_platform "$1" "platform delete"
    [[ $(platform_kind "$1") == own ]] || die "platform delete: $1 is a built-in platform"
    if [[ " ${PLATFORMS[*]} " == *" $1 "* ]]; then delete="UPDATE platforms SET radius_reply = '', tacacs_rule = ''"; fi
    q=$(sql_quote "$1")
    n=$(db_run <<EOF
BEGIN;
SELECT count(*) FROM role_names WHERE platform = $q;
DELETE FROM role_names WHERE platform = $q;
$delete WHERE name = $q;
COMMIT;
EOF
    ) || die "platform delete: could not delete $1"
    info "Deleted platform $1, with $n role name(s)"
    if [[ $delete == UPDATE* ]]; then
        info "The built-in platform $1 takes its place"
    else
        info "A device that still has it (NasType in its <Client>) now gets the attributes of every platform that is on"
    fi
}

# --------------------------------------------------------------------------
# The change log (log_triggers writes it)
# --------------------------------------------------------------------------

# log [-n N|all] [--json]: the last N lines, the newest at the end.
# log clear [--yes]
cmd_log() {
    local n=20 json=0 limit
    if [[ ${1-} == clear ]]; then shift; log_clear "$@"; return; fi
    while [[ $# -gt 0 ]]; do
        case $1 in
            -n)     n=${2?-n needs a number, or all}; shift 2 ;;
            --json) json=1; shift ;;
            *)      die "log: usage: $PROG log [-n N|all] [--json], or $PROG log clear [--yes]" ;;
        esac
    done
    [[ $n == all || $n =~ ^[1-9][0-9]{0,8}$ ]] || die "log: invalid -n '$n' (a whole number from 1, or all)"
    limit=''
    if [[ $n != all ]]; then limit=" LIMIT $n"; fi
    db_groups_ready read
    if [[ $json == 1 ]]; then
        case $DB_BACKEND in
            sqlite) db_run <<<"SELECT coalesce(json_group_array(json_object('id', id, 'time', time, 'by', by_user, 'action', action,
    'object', object, 'name', name, 'detail', detail) ORDER BY id), '[]') FROM (SELECT * FROM change_log ORDER BY id DESC$limit) AS l;" ;;
            pg)     db_run <<<"SELECT coalesce(json_agg(json_build_object('id', id, 'time', to_char(time AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS'),
    'by', by_user, 'action', action, 'object', object, 'name', name, 'detail', detail) ORDER BY id), '[]')
    FROM (SELECT * FROM change_log ORDER BY id DESC$limit) AS l;" ;;
        esac
        return
    fi
    local time=time
    if [[ $DB_BACKEND == pg ]]; then time="to_char(time AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')"; fi
    db_table <<<"SELECT $time AS \"time (UTC)\", by_user AS by, action, object, name, detail
  FROM (SELECT * FROM change_log ORDER BY id DESC$limit) AS l ORDER BY id;"
}

# log clear: delete every line, and write one that says so, in one
# transaction. In PostgreSQL, only a superuser may, as the log is for what the
# admins do (an admin owns the table, so this guards against a slip only).
log_clear() {
    local yes=0 state n answer by='' lock=''
    while [[ $# -gt 0 ]]; do
        case $1 in
            --yes) yes=1; shift ;;
            *)     die "log clear: usage: $PROG log clear [--yes]" ;;
        esac
    done
    if [[ $DB_BACKEND == pg ]]; then
        state=$(db_value "SELECT CASE WHEN current_setting('is_superuser') = 'off' THEN 'user' WHEN pg_is_in_recovery() THEN 'standby' ELSE 'ok' END;") \
            || die "log clear: cannot use $DB_DESC"
        case $state in
            user)    die "log clear: only the postgres superuser may clear the log (sudo -u postgres $PROG -b pg log clear)" ;;
            standby) die "log clear: this server is a standby; run it on the primary" ;;
        esac
        lock='LOCK TABLE change_log IN SHARE ROW EXCLUSIVE MODE;'
    fi
    db_groups_ready write
    n=$(db_value "SELECT count(*) FROM change_log;")
    if [[ $yes == 0 ]]; then
        [[ -t 0 ]] || die "log clear: answer on a terminal, or add --yes"
        read -r -p "Delete all $n line(s) of the change log? Type yes: " answer
        [[ $answer == yes ]] || die "log clear: nothing deleted"
    fi
    if [[ $DB_BACKEND == sqlite ]]; then by=$(sql_quote "$(log_by)"); fi
    db_run <<EOF || die "log clear: could not clear the log"
BEGIN;
$lock
INSERT INTO change_log (${by:+by_user, }action, object, name, detail)
    SELECT ${by:+$by, }'clear', 'log', 'the change log', count(*) || ' line(s) deleted' FROM change_log;
DELETE FROM change_log WHERE id < (SELECT max(id) FROM change_log);
COMMIT;
EOF
    info "Cleared the change log"
}

# Check a TACACS+ command rule as Radiator's <ServerTACACSPLUS> parses it
# (AuthorizeGroup syntax without the group name):
#   permit|permitreplace|deny PATTERN... [{REPLY...}] [{CHECK...}]
# Each PATTERN is a Perl regular expression for one argument of the request,
# in order (service=shell, cmd=show, cmd-arg=version, ...), matched whole.
# Double quotes are refused (the rule is stored inside a quoted attribute),
# and so are a backslash at the end, which would take the closing quote into
# the rule, and the next rule's text out of its quotes, and octal escapes like
# \101, which Radiator would turn into characters. Sets RULE.
check_rule() {
    local rc=0
    RULE_TEXT=$1 perl -e '
        my $s = $ENV{RULE_TEXT};
        exit 2 if $s =~ /["[:cntrl:]]/;
        exit 3 if $s =~ /\\[0-7]{3}/;
        exit 4 if length $s > 1000;
        exit 8 if $s =~ /\\$/;
        $s =~ /^(permit|permitreplace|deny)\s+([^{]*?)\s*(?:\{([^}]*)\})?\s*(?:\{([^}]*)\})?$/ or exit 5;
        my ($m, $reply, $check) = ($2, $3, $4);
        my @p = grep { length } split /\s+/, $m;
        exit 5 unless @p;
        for (@p) { eval { qr/^$_$/ } or exit 6 }
        for (grep { length } split(/\s+/, $reply // ""), split(/\s+/, $check // "")) {
            /^\S+?[=*]\S*$/ or exit 7;
        }' || rc=$?
    case $rc in
        0) RULE=$1 ;;
        2) die "$2: the rule contains a double quote or a control character" ;;
        3) die "$2: the rule contains an octal escape (\\NNN), which Radiator would change" ;;
        4) die "$2: the rule is longer than 1000 characters" ;;
        5) die "$2: invalid rule '$1' (permit|permitreplace|deny, then the patterns, e.g. 'permit service=shell cmd=show')" ;;
        6) die "$2: invalid rule '$1': a pattern is not a valid regular expression" ;;
        7) die "$2: invalid rule '$1': items in braces must be like priv-lvl=15" ;;
        8) die "$2: the rule ends with a backslash: Radiator would read on into the next rule" ;;
        *) die "$2: could not check the rule" ;;
    esac
}

# Check RADIUS reply attributes as Radiator reads them from the database:
# NAME=VALUE or NAME="VALUE", separated by commas. In quotes, \" is always a
# quote in the value: Radiator reads on past it, into the next attribute.
check_radius_reply() {
    local rc=0
    [[ -n $1 ]] || return 0
    REPLY_TEXT=$1 perl -e '
        my $s = $ENV{REPLY_TEXT};
        exit 2 if $s =~ /[[:cntrl:]]/;
        exit 4 if length $s > 2000;
        while ($s =~ /\S/) {
            $s =~ s/^[\s,]*//;
            exit 3 if $s =~ /^Exec-Program *=/;
            next if $s =~ s/^[A-Za-z0-9][A-Za-z0-9:._-]* *= *"(?:\\"|\\(?!")|[^"\\])*"\s*(?:,|$)//;
            next if $s =~ s/^[A-Za-z0-9][A-Za-z0-9:._-]* *= *[^,"]*(?:,|$)//;
            exit 5;
        }' || rc=$?
    case $rc in
        0) ;;
        2) die "$2: the RADIUS reply contains a control character" ;;
        3) die "$2: no Exec-Program in the RADIUS reply: Radiator would run it as a command on its server" ;;
        4) die "$2: the RADIUS reply is longer than 2000 characters" ;;
        *) die "$2: invalid RADIUS reply '$1' (NAME=VALUE or NAME=\"VALUE\", separated by commas)" ;;
    esac
}

# --------------------------------------------------------------------------
# Main: global options, then dispatch the command
# --------------------------------------------------------------------------

while [[ $# -gt 0 ]]; do
    case $1 in
        -b|--backend)         DB_BACKEND=${2:?--backend needs sqlite or pg}; shift 2 ;;
        -d|--db)              DB_OPT=${2:?--db needs a file or database name}; shift 2 ;;
        -e|--secret-encoding) SECRET_ENCODING=${2:?}; shift 2 ;;
        -H|--password-hash)   PASSWORD_HASH=${2:?}; shift 2 ;;
        -h|--help|help)       usage; exit 0 ;;
        -V|--version|version) printf '%s %s\n' "$PROG" "$VERSION"; exit 0 ;;
        -*)                   die "unknown option '$1' (see '$PROG help')" ;;
        *)                    break ;;
    esac
done

[[ $SECRET_ENCODING == base64 || $SECRET_ENCODING == hex ]] \
    || die "--secret-encoding must be base64 or hex"
[[ $PASSWORD_HASH == crypt || $PASSWORD_HASH == clear ]] \
    || die "--password-hash must be crypt or clear"
# SORT_C follows each sort of text in the SQL that both backends run, so the
# order is that of the bytes, whatever the database's collation (D-17).
# SQLite's own order (BINARY) is already that, and SQLite has no collation
# "C"; PostgreSQL needs COLLATE "C".
case $DB_BACKEND in
    sqlite) DB_FILE=${DB_OPT:-$DB_FILE}; DB_DESC=$DB_FILE; SORT_C='' ;;
    pg)     pg_setup; SORT_C=' COLLATE "C"' ;;
    *)      die "--backend must be sqlite or pg" ;;
esac
[[ $# -gt 0 ]] || { usage >&2; exit 1; }

cmd=$1; shift
case $cmd in
    config) db_config "$@"; exit ;;    # needs no tools or database
    schema) [[ $DB_BACKEND == pg && $# -eq 0 ]] || die "schema is for PostgreSQL, and takes no arguments"
            pg_schema; exit ;;         # for yubikey-backup.sh: what init runs
esac
require_tools
case $cmd in
    init)                   db_init "$@" ;;
    init-pg)                [[ $DB_BACKEND == pg ]] || die "init-pg is for PostgreSQL; add -b pg"
                            pg_init_server "$@" ;;
    admin)                  [[ $DB_BACKEND == pg ]] || die "admin is for PostgreSQL; add -b pg"
                            pg_admin "$@" ;;
    add)                    cmd_add "$@" ;;
    import)                 cmd_import "$@" ;;
    list)                   cmd_list "$@" ;;
    snapshot)               cmd_snapshot "$@" ;;
    enable|disable|delete)  cmd_modify "$cmd" "$@" ;;
    label)                  cmd_label "$@" ;;
    export)                 cmd_export "$@" ;;
    verify)                 cmd_verify "$@" ;;
    service)                cmd_service "$@" ;;
    group)                  cmd_group "$@" ;;
    member)                 cmd_member "$@" ;;
    access)                 cmd_access "$@" ;;
    rule)                   cmd_rule "$@" ;;
    role)                   cmd_role "$@" ;;
    platform)               cmd_platform "$@" ;;
    log)                    cmd_log "$@" ;;
    *)                      die "unknown command '$cmd' (see '$PROG help')" ;;
esac
