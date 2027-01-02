# YubiKey OTP on Radiator with SQLite or PostgreSQL

A how-to guide for offline YubiKey one-time-password (OTP) logins on
[Radiator](https://radiatorsoftware.com/) RADIUS, with the YubiKeys kept in a
local SQLite database or a shared PostgreSQL database, managed with the scripts
in this repository. It covers a lab you can build in a container, a server
installation, adding accounts, checking credentials, day-to-day maintenance,
moving from SQLite to PostgreSQL, a second PostgreSQL server that takes over
when the first fails, three sites with automatic failover, logins at a site
that is cut off, one anycast address for all of them, and a tool that sets
up all of that from one input file.

The scripts, this guide and the releases are on GitHub, under the
[MIT license](https://github.com/robert-patrick-texas/radiator-yubikey/blob/main/LICENSE):
<https://github.com/robert-patrick-texas/radiator-yubikey>.

Every procedure in this guide was run as written with the versions in
[Versions](#versions), and `tests/radiator/run.sh` repeats the checks (see
[Testing](#testing)).

<!-- toc -->
## Contents

1. [How it works](#how-it-works)
2. [What you need](#what-you-need)
3. [Try it in a lab container](#try-it-in-a-lab-container)
4. [Install on the servers](#install-on-the-servers)
5. [Program the YubiKeys](#program-the-yubikeys)
6. [Create the database](#create-the-database)
7. [Configure and start Radiator](#configure-and-start-radiator)
8. [Add accounts](#add-accounts)
9. [Verify credentials](#verify-credentials)
10. [Maintain accounts](#maintain-accounts)
11. [Move from SQLite to PostgreSQL](#move-from-sqlite-to-postgresql)
12. [Two database servers](#two-database-servers)
13. [Three sites](#three-sites)
14. [Partition mode](#partition-mode)
15. [Anycast](#anycast)
16. [Groups and TACACS+](#groups-and-tacacs)
17. [Turn-key setup](#turn-key-setup)
18. [Health checks](#health-checks)
19. [Security](#security)
20. [Troubleshooting](#troubleshooting)
21. [Reference](#reference)
22. [Testing](#testing)
23. [References](#references)
<!-- /toc -->

## How it works

Each time someone touches a YubiKey, it types a 44-character OTP. The first 12
characters are the YubiKey's **public ID**. The other 32 are a token
encrypted with an **AES key** stored in the YubiKey. The token holds the
YubiKey's **private ID** and two counters that go up with every OTP.

Radiator's `<AuthBy SQLYUBIKEY>` checks a login like this:

1. It splits what the user typed into the static password (PIN), the public
   ID and the token. Both `1234:vvccccbbcdef...` and `1234vvccccbbcdef...` work.
2. It looks up the row for that **username and public ID** in the database.
3. It decrypts the token with the AES key from that row and checks its CRC.
4. It checks that the private ID in the token matches the row
   (`CheckSecretId`).
5. It rejects the OTP unless its counters are ahead of the ones saved in the
   row, so a captured OTP can't be used twice, and then saves the new
   counters. The database refuses to save counters that don't move forward,
   so even the same OTP sent to two Radiator servers at the same moment is
   accepted only once.

Nothing is sent to Yubico. The catch is that Radiator must know each
YubiKey's AES key, and Yubico keeps the factory key secret, so **every YubiKey
is reprogrammed with an AES key you generate**, and that key is loaded into
the database.

### The scripts

| File | What it does |
|---|---|
| `yubikey-db.sh` | Creates the database, adds, updates, labels, lists, disables and deletes users and YubiKeys, checks a password and OTP (`verify`), exports and restores, manages service accounts, groups and the PostgreSQL admins, prints it all as JSON for other programs (`snapshot`), and prints the Radiator configuration. SQLite by default, PostgreSQL with `-b pg`. |
| `install.sh` | Installs the `radiator-yubikey` package, which puts all of these in `/opt/radiator-yubikey`, with the packages that it and Radiator's YubiKey support need, after checking that Radiator is installed (see [The radiator-yubikey package](#the-radiator-yubikey-package)). |
| `yubikey-db-migrate.sh` | Copies every YubiKey from the SQLite database into PostgreSQL, verified row by row, and keeps counters in step during a cutover. |
| `yubikey-db-user.example.sh` | An example wrapper that adds or updates one test account from variables at the top of the file. |
| `radiator.example.conf` | A Radiator configuration for YubiKey logins, to replace the package's sample. |
| `radiator-groups.example.conf`, `dictionary.yubikey` | A Radiator configuration for RADIUS and TACACS+ logins, by YubiKey or service account, checked against groups (see [Groups and TACACS+](#groups-and-tacacs)), and the dictionary entries it needs. |
| `yubikey-record.pl`, `radiator-yubikey.logrotate` | The hook with which both configurations write each login and each accounting record as one line of JSON (see [Records](#records)), and the daily rotation of those files. |
| `yubikey-partition.sh` | Keeps a copy of the keys on each server of the three sites, and makes Radiator use it while the server can reach no other site (see [Partition mode](#partition-mode)); with `yubikey-partition.service` and `yubikey-partition.example.conf`. |
| `yubikey-anycast.sh` | Puts the anycast addresses on the loopback interface, for FRR to advertise, only while the local Radiator accepts logins (see [Anycast](#anycast)); with `yubikey-anycast.service` and `yubikey-anycast.example.conf`. |
| `yubikey-backup.sh` | Backs up the PostgreSQL database every day, encrypted for a certificate whose key is kept elsewhere, checks and decrypts the backups, and restores one (see [Automatic backups](#automatic-backups)); with `yubikey-backup.service`, `yubikey-backup.timer` and `yubikey-backup.example.conf`. |
| `yubikey-health.sh` | Checks a running server and its cluster in a few seconds: the RADIUS and TACACS+ logins and their times, Radiator, BGP, the anycast check, Patroni, PostgreSQL, etcd, partition mode, the backups, the records on their way to a central syslog server, the disk, the load and the memory. It prints a table, or a monitoring plug-in's output for Nagios or Checkmk (see [Health checks](#health-checks)); with `yubikey-health.example.conf`. Its service for monitoring (`yubikey-health.socket`, with `yubikey-health@.service` and the sudo rule `yubikey-health.sudoers`) answers polls over the network. |
| `yubikey-pg-clone.sh` | Makes a new standby of the three sites: Patroni runs it to copy the primary (see [Set up the three servers](#set-up-the-three-servers)). |
| `yubikey-update`, `packaging/release-signers` | Installs the newest release from GitHub, on one machine or on the three servers of a turn-key setup, after checking its signature against the keys in `release-signers` (see [Update from GitHub](#update-from-github)). |
| `yubikey-turnkey`, `yubikey-turnkey-setup.sh`, `site.example.toml` | Make and run the setup of three sites from one input file (see [Turn-key setup](#turn-key-setup)). |
| `users.example.csv` | A sample bulk-import file (test values only). |
| `VERSION` | The scripts' version: each script reads it from this file, next to it, and shows it with `-V`. |
| `versions.env` | The version of each part that this release sets up and was tested with (see [Versions](#versions)). The scripts read the PostgreSQL version from it, next to them. |
| `tests/make-otp.sh` | Makes the OTP a YubiKey with given values would type, for tests without a YubiKey. |
| `tests/radiator/` | Builds a container with Radiator and runs real logins against both databases. |
| `packaging/` | Builds the `radiator-yubikey` package (`packaging/build-deb.sh`). |

### SQLite or PostgreSQL?

| | SQLite | PostgreSQL |
|---|---|---|
| Where the keys are | One file on the Radiator server | A database that several Radiator servers can share |
| Several Radiator servers | Each has its own file and its own counters, so an OTP used on one server is still accepted on another | One set of counters, so an OTP works only once anywhere |
| Who can change what | Anyone who can write the file | Radiator's login can read keys and update only counters; admins are members of an admin role |
| To run | Nothing more | A PostgreSQL server, on the Radiator server or elsewhere (over TLS) |
| If the database server fails | — | A second server can take over (see [Two database servers](#two-database-servers)), or with three sites, Patroni moves the primary by itself (see [Three sites](#three-sites)) |

Start with SQLite for one Radiator server. Use PostgreSQL when more than one
Radiator server checks the same YubiKeys. You can move later (see
[Move from SQLite to PostgreSQL](#move-from-sqlite-to-postgresql)).

## What you need

- **Radiator from Radiator Software**: their packages for Ubuntu, or
  their source. This guide uses the packages `radiator` and
  `radiator-radius-utilxs`, as `.deb` files. The `radiator` package
  needs no license file; a `radiator-locked` package needs
  `/etc/radiator/license.conf` from Radiator Software.
- **The `radiator-yubikey` package and `install.sh`**, from this
  repository's [releases](https://github.com/robert-patrick-texas/radiator-yubikey/releases).
- **Ubuntu Server** for the Radiator server and, for PostgreSQL, a
  **PostgreSQL** server, from PostgreSQL's apt repository (see
  [PostgreSQL server](#postgresql-server)).
- **YubiKeys** with a free OTP slot, and
  [YubiKey Manager](https://www.yubico.com/support/download/yubikey-manager/)
  (`ykman`) on a trusted workstation to program them.
- For the lab and the automated test: **Docker**, usable without `sudo`
  (membership of the `docker` group).

| Machine | Packages |
|---|---|
| Radiator server | Radiator; `libauth-yubikey-decrypter-perl`, `libcrypt-rijndael-perl`, `libcache-fastmmap-perl`, `libdbd-sqlite3-perl` + `sqlite3` (SQLite) and `libdbd-pg-perl` + `postgresql-client` (PostgreSQL), which `install.sh` installs |
| Where you run the scripts (usually the Radiator server) | The `radiator-yubikey` package (with `perl`, and `sqlite3` or `postgresql-client`); `libcrypt-rijndael-perl` for `verify`; `libjson-xs-perl`, which the package recommends, for a faster `export` |
| PostgreSQL server (if separate) | `postgresql-` and the major version, from PostgreSQL's apt repository |
| Each server, for partition mode | `sqlite3`, `libdbd-sqlite3-perl` |
| Each server, for anycast | `frr` |
| Workstation that programs keys | `ykman` |

### Versions

This release sets up these versions, and was tested with them. They come
from `versions.env` in the repository.

<!-- versions -->
| Component | Version | From |
|---|---|---|
| Ubuntu Server | 26.04 LTS | Canonical |
| Radiator | 4.31 | Radiator Software |
| PostgreSQL | 19, its newest minor release | PostgreSQL's apt repository |
| Patroni, for three sites | 5.0.0 | PostgreSQL's apt repository |
| etcd, for three sites | 3.5.16 | Ubuntu |
| FRR, for anycast | 10.5.1 | Ubuntu |
| Python, for `yubikey-turnkey` | 3.11 or later | Ubuntu, or any other source |

apt installs the newest Patroni, etcd and FRR. The labs of this release ran with the versions shown.
<!-- /versions -->

## Try it in a lab container

A lab shows the whole setup working before you touch a server, and needs no
YubiKey: `tests/make-otp.sh` makes OTPs for test keys. The container is
Ubuntu with Radiator, SQLite and PostgreSQL (and Patroni and etcd,
which only the [three-site test](#the-automated-test) uses), at the
versions in [Versions](#versions).

### Build the lab image

Put the two Radiator packages in a directory of their own, then build the
image from the repository's `tests/radiator/Dockerfile`, with the versions
of Ubuntu and PostgreSQL from `versions.env`:

```bash
git clone https://github.com/robert-patrick-texas/radiator-yubikey.git
cd radiator-yubikey
mkdir -p ~/radiator-packages        # copy radiator_*.deb and radiator-radius-utilxs_*.deb here
. ./versions.env                    # UBUNTU, POSTGRESQL and the others
docker build -t radiator-yubikey-lab --build-arg UBUNTU="$UBUNTU" --build-arg POSTGRESQL="$POSTGRESQL" \
    -f tests/radiator/Dockerfile ~/radiator-packages
```

Start a container with the repository mounted read-only at
`/opt/radiator-yubikey`, where the package puts the scripts on a server, and
PostgreSQL's major version in `PG`. You work as root inside it, so the
commands below have no `sudo`:

```bash
docker run -it --rm --name yk-lab -e PG="$POSTGRESQL" -v "$PWD:/opt/radiator-yubikey:ro" -w /opt/radiator-yubikey radiator-yubikey-lab bash
```

### SQLite in the lab

Create the database, add a test user, and install the Radiator configuration
(sections 6 to 8 explain each step):

```bash
./yubikey-db.sh init --owner radiator:radiator
./yubikey-db.sh add -u alice -P vvccccbbcdef -p 4a6f8e2d1c3b -k 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d -w 1234
./yubikey-db.sh config > /etc/radiator/conf.d/yubikey.conf
install -m 0640 -o root -g radiator radiator.example.conf /etc/radiator/radiator.conf
install -m 0644 yubikey-record.pl /etc/radiator/yubikey-record.pl
install -d -m 2750 -o radiator -g adm /var/log/radiator/records
```

Start Radiator as the `radiator` user, the way its systemd unit does:

```bash
sudo -u radiator /opt/radiator/radiator/radiusd -foreground -no_pid_file -config_file /etc/radiator/radiator.conf &
sleep 2
```

Log in with an OTP for alice's test key (counter 1), then try the same OTP
again:

```bash
OTP=$(tests/make-otp.sh vvccccbbcdef 4a6f8e2d1c3b 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d 1)
/opt/radiator/radiator/radpwtst -s 127.0.0.1 -secret local-test-secret -auth_port 1812 -noacct -user alice -password "1234:$OTP"
/opt/radiator/radiator/radpwtst -s 127.0.0.1 -secret local-test-secret -auth_port 1812 -noacct -user alice -password "1234:$OTP"
tail -n 2 /var/log/radiator/records/logins.log
```

The first login prints `OK`; the second prints `Rejected: Request Denied`,
and the log gives the reason, `Replay attack detected`. Check the next OTP
without Radiator, and look at the saved counters:

```bash
printf '%s\n' 1234 "$(tests/make-otp.sh vvccccbbcdef 4a6f8e2d1c3b 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d 2)" | ./yubikey-db.sh verify -u alice
./yubikey-db.sh list
```

### PostgreSQL in the lab

Start PostgreSQL, create its roles and database (root is the lab's admin),
copy alice over from SQLite, and point Radiator at PostgreSQL:

```bash
pg_ctlcluster "$PG" main start
sudo -u postgres ./yubikey-db.sh -b pg init-pg --admin root
./yubikey-db-migrate.sh /etc/radiator/db/yubicred.db
./yubikey-db.sh -b pg config > /etc/radiator/conf.d/yubikey.conf
pkill -f radiusd; sleep 1
sudo -u radiator /opt/radiator/radiator/radiusd -foreground -no_pid_file -config_file /etc/radiator/radiator.conf &
sleep 2
```

The counters came along, so the OTP that `verify` used (counter 2) is
rejected, and the next one is accepted:

```bash
for n in 2 3; do
    /opt/radiator/radiator/radpwtst -s 127.0.0.1 -secret local-test-secret -auth_port 1812 -noacct -user alice \
        -password "1234:$(tests/make-otp.sh vvccccbbcdef 4a6f8e2d1c3b 6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d $n)"
done
./yubikey-db.sh -b pg list
```

### With a real YubiKey

Program a spare YubiKey as in [Program the YubiKeys](#program-the-yubikeys),
add it (the script asks for the private ID, AES key and PIN), then touch the
YubiKey when asked:

```bash
./yubikey-db.sh -b pg add -u you -P <public ID from ykman>
./yubikey-db.sh -b pg verify -u you
```

For a login through Radiator, read the OTP into a variable first, because the
YubiKey presses Enter after the OTP:

```bash
read -rsp 'PIN: ' PIN; echo; read -rp 'Touch the YubiKey: ' OTP
/opt/radiator/radiator/radpwtst -s 127.0.0.1 -secret local-test-secret -auth_port 1812 -noacct -user you -password "$PIN:$OTP"
```

Leave the container with `exit`; `--rm` deletes it.

### The automated test

`tests/radiator/run.sh` builds the same image, with Patroni, etcd and FRR
(and debhelper and lintian, to build and check the package) added, and runs
these tests of real Radiator logins:

- `e2e.sh`, 161 checks in a throwaway container: SQLite with and without
  `Require2Factor`, PostgreSQL over the local socket and over TLS, the example
  wrapper, a user with two YubiKeys (each with its own counters, PIN and
  `active`; another user's YubiKey refused), a cutover from SQLite to
  PostgreSQL while Radiator runs, the same OTP sent twice at the same
  moment to two of Radiator's farm processes (accepted twice without the
  trigger, once with it), and a counter save on PostgreSQL whose answer is
  lost (its session ended while it waits for a standby: not answered with
  1.8.1's `UpdateQuery`, accepted with this one's), and a YubiKey stored for
  the username `DEFAULT`, which logs in no one else, and the anycast check
  renewing its key with Radiator's login over TLS, then logging in with the
  new key (Radiator refuses the old one). An admin is added, works with no
  password from the Linux login of the same name, and is removed while a
  session is open, which ends. For each login it checks
  Radiator's answer and the reason it logs, that `verify` agrees, and that
  `logins.log` has Radiator's answer, with none of the anycast check's logins.
- `groups.sh`, 285 checks in a throwaway container, with
  `radiator-groups.example.conf` and devices at addresses in 127.0.0.0/8:
  logins over TACACS+ (with a small client on Radiator's own modules, and
  with Radiator's `tacacsplustest`) and RADIUS, by YubiKey and by service
  account, from devices in three device groups and from an unlisted one,
  on SQLite and then PostgreSQL. It checks each login, privilege level,
  command authorization and RADIUS reply against the groups; a login
  followed by eight authorizations at once, which several of Radiator's
  processes answer; `enable`; accounting over TACACS+ and RADIUS, each in
  its own log; the [records](#records) (each field, an IPv6 device, a user
  name that isn't UTF-8, one login refused 5 times, a command of 19 KB, and
  120 records at once from Radiator's four processes, with no PIN, password or
  OTP in any of the run); a [platform of its own](#a-platform-of-your-own); what Junos, PAN-OS, Infoblox and NX-OS ask for, and a RADIUS
  reply with the attributes of every type of device; that a change in the groups, or a
  disabled account, applies to a session already open; that logins wait
  and pass while PostgreSQL restarts; and that nothing is allowed while it
  is stopped. It also runs the anycast check's
  `check` over RADIUS and TACACS+, set up as in
  [Set up anycast on each server](#set-up-anycast-on-each-server), step 5,
  with its service account disabled, its group's access taken away,
  another password in the database, a wrong key, a wrong port and an
  address Radiator doesn't listen on; and that its accounts can't log in
  from a device. Last, on PostgreSQL, `yubikey-health.sh` logs in with the
  check's service account over RADIUS and TACACS+, in each format, then
  with a wrong password, without the account (Radiator answers its
  Status-Server request), and as another user.
- `syslog.sh`, 63 checks in a throwaway container with Radiator, rsyslog with
  Ubuntu's own `/etc/rsyslog.conf` and the files that `yubikey-turnkey` makes,
  and a second rsyslog as the [syslog server](#central-syslog-server): RELP over
  TLS, and syslog over TLS, TCP and UDP, each with a port for each type of
  record, and one record of 8,000 bytes. The syslog server goes away and comes
  back, with a file rotated in between, and with a restart of rsyslog. A
  certificate with another name gets nothing, on either side. It checks what the
  filter leaves out and what it sends, with quotes, backslashes, dollar signs and
  a byte 0 in the texts; its line once an hour; 20,000 records at once; and 12
  refused logins at once. Then the step of `setup.sh` with a fault in rsyslog's
  configuration, and without `[syslog]`. The folders above the records are closed
  to rsyslog, as Ubuntu's AppArmor profile closes them. (A container has no
  AppArmor profile. For 2.4.0, the lab also ran once by hand with that profile
  in force: 63 passed.)
- `ha.sh`, 63 checks with four containers: two PostgreSQL servers (primary
  and streaming standby, over TLS) and two Radiator servers, through a dead
  primary, a hung primary, failovers, an old primary coming back, a
  planned switchover (a login held until the standby is promoted, and one
  held for 5 s, then rejected, when none is), the replay window (see
  [Two database servers](#two-database-servers)), and the same OTP sent to
  both Radiator servers at the same moment.
- `geo.sh`, 112 checks with three containers, one per site, each running
  systemd with etcd, PostgreSQL under Patroni, Radiator, FRR and
  `yubikey-anycast.sh` from the package, set up as in
  [Three sites](#three-sites) and [Anycast](#anycast), with traffic control adding the WAN delays (55 ms
  between West and East, 4 ms between the East sites). A fourth container
  stands in for West's router (FRR), and a fifth, behind it, is a RADIUS
  client that logs in at the anycast addresses, over IPv4 and IPv6. It
  measures login times, switches the primary over twice while four users at
  each site log in at the same time, then stops West's Radiator and West's
  check, reboots each server in turn, cuts West's and then the primary's
  power, kills Patroni on the primary, and cuts the primary's site off.
  Each time it checks which logins are accepted, which OTPs are replays,
  that the cluster recovers, which servers the router has anycast routes
  from, and which server answers the client. The containers have the
  `SYS_ADMIN` capability (for systemd) and `NET_ADMIN` (for traffic
  control and addresses in their own network), but aren't privileged.
  Docker sets the two kernel settings of
  [Set up anycast on each server](#set-up-anycast-on-each-server), step 2,
  in the containers (`--sysctl`); the step's commands themselves were run in
  a container whose kernel settings it could change for its own network
  only.
- `geo2.sh`, 116 checks in a lab like `geo.sh`'s, its own, so the two
  run at the same time. It sets up the three sites as `geo.sh` does, with
  the same 11 checks. Then it cuts West off, breaks the link between the
  East sites, copies a standby again, and takes two servers down at once.
  Then it sets up [partition mode](#partition-mode), has West's check renew
  its key under systemd (and West's copy get it), and cuts West off, cuts
  the primary's site off, takes two servers down at once, and breaks the
  link between the East sites again. Each time it checks what `geo.sh`
  checks. Last, it sets up the [automatic backups](#automatic-backups) with
  the guide's steps (the key pair made on the client, as the admins'
  machine), checks and decrypts one there, and restores it on the primary,
  at its prompt, after a login: the OTP stays used, and the sites go on
  logging users in and advertising.
- `package.sh`, 61 checks of the package and `install.sh`: the
  package builds the same twice, lintian finds nothing in it, and it puts
  nothing outside `/opt/radiator-yubikey` but its units and its logrotate
  file, which rotates the records. Then, on fresh
  Ubuntu containers (`apt-get` in them needs network access):
  without Radiator, where `install.sh` stops, or goes on with `--yes`; with
  Radiator Software's packages; with Radiator's source unpacked in
  `/opt/radiator/radiator`; and with it installed with `make install`
  (taken from the `radiator` package, which holds Radiator's source
  distribution). Each Radiator then accepts a login and rejects the same
  OTP again. Last, under systemd: units installed by hand as this guide
  said before the package, replaced with `install.sh`'s commands; the
  package's units (and the backups' timer) neither enabled nor started by
  the install, and found sound by `systemd-analyze verify`, restarted by
  an upgrade only while they run, stopped by a removal, and gone after a
  purge, with their state folders (which a removal keeps). Before the
  removal, the [service for monitoring](#the-service-for-monitoring), set
  up by hand as this guide says, answers a poll, with the classic sudo.
- `turnkey.sh`, 235 checks of [the turn-key setup](#turn-key-setup):
  `yubikey-turnkey` makes the folders from a `site.toml` with two routers
  at West's site, and `setup.sh` runs on three fresh Ubuntu
  containers (systemd and `iproute2` only, and no `policy-rc.d`, so package
  scripts start services as on a server) at the same time, installing
  everything with `apt-get` (it needs network access). Two more containers
  are the routers (FRR), and one behind them is a device, and the admins'
  machine. It checks the tool's output, `--check` on a fresh server, the
  cluster, the anycast checks, both routers' routes and BFD sessions;
  logins at the anycast addresses over RADIUS and TACACS+, IPv4 and IPv6,
  by YubiKey and by service account, refused for a group without access to
  the device's group and from an unlisted device (the catch-all) until its
  group has access; West withdrawn from both of its routers when only its
  TACACS+ login fails, and when its check stops, but its addresses on
  `lo` all along when its check restarts; `setup.sh --status` (OK
  on all three, also without the folder; and what it says with etcd
  stopped on one server, a router down, the primary moved and East1 ready
  to take it back, West withdrawn, and a folder copied but not set up); the
  [service for monitoring](#the-service-for-monitoring), polled from the
  admins' machine over IPv4 and IPv6 (the whole stack, each format, the
  logins' times, the checks that need root through the sudo rule, no
  answer to an address not in its list, the firewall, and the poll's state
  with etcd stopped, a router down and West's TACACS+ login refused); the
  [backups](#turn-key-backups) (the first, made by `setup.sh`, more on a
  standby, how many it keeps, `--status` with one 30 hours old and with
  the timer stopped; one checked and decrypted on the admins' machine,
  with a key pair made as this guide says, and restored on the primary
  after a login, a deleted YubiKey, a group change and a renewed anycast
  key: what it undoes, the counters and keys it keeps, logins right after,
  and no restore on a standby); the firewall (PostgreSQL
  closed to a machine outside the admin subnets, Patroni's REST API open
  to the admins); `setup.sh` run again (nothing installed or restarted); a
  reboot; a new device and a platform of the site's own, added in
  `site.toml`; a [central syslog server](#central-syslog-server) over RELP with
  TLS (the records of the three servers, what the filter leaves out, the server
  away and back, the health checks' row, and `[syslog]` taken out again at the
  end); new certificates, one server at a time (etcd, Patroni and PostgreSQL
  present them, and the syslog server takes them); and new passwords
  and keys (`--rotate`: a standby run first waits for the primary, logins
  every second all along, replication with the new password, a
  switchover, the admin's old and new passwords and their own kept, a
  device's new TACACS+ key), with another admin added, whose login has a dot.
- `turnkey2.sh`, 68 checks in a lab like `turnkey.sh`'s, its own, so the
  labs run at the same time: three fresh servers set up as in
  `turnkey.sh`, with a YubiKey user and a service account; then two
  servers lost (East1 and East2: logins through West from its copy,
  `setup.sh --alone` on West, the two set up again at the same time, the
  OTP used on West alone refused after); `--reset` on all three, then
  `setup.sh` again, and the last backup restored into the new cluster;
  and East2 started over in place with `--reset`.
- `turnkey3.sh`, 48 checks in a lab of its own, set up as
  `turnkey2.sh`'s: servers rebuilt with the same names and addresses
  (West, whose check renewed its key, and East1, lost while it was the
  primary, on new containers, with logins going on meanwhile, the
  database's key and counter for the check, and the primary moved back
  once `--status` says East1 is ready, with patronictl's answer).
- `turnkey4.sh`, 53 checks in a lab of its own, set up as
  `turnkey2.sh`'s: servers replaced (West moved to new addresses, its
  `--check` warning before the other two knew it, and East1, lost while it
  was the primary, replaced by a server of a new name and addresses, which
  then becomes the primary once its `--status` says it is ready).
- `turnkey5.sh`, 85 checks in a lab of its own, set up as
  `turnkey2.sh`'s. First [maintenance](#turn-key-maintenance): West in
  maintenance (its routes gone from both routers, logins through East1,
  `--status`, kept through a restart of FRR and through `setup.sh`);
  West's second router shut down in `site.toml` and opened again (FRR
  reloaded, the first router's sessions kept up), then without BFD
  (`bfd = false`; its sessions hold); and the cluster's
  maintenance, set on East1 and ended on West (every server's routes
  gone, then back). In each, the [health checks](#health-checks) and their
  service report the server's BGP: a warning in maintenance, and OK with
  the router shut down. Then West started over with `--reset`, twice, in
  maintenance from the start (`start_in_maintenance`); the second time,
  its own maintenance, turned on before, stays through `--reset`. Its
  `setup.sh` stops at etcd while East2's etcd is stopped. When all three's
  etcd is stopped, it waits, and joins once the other two start.

- `upgrade.sh`, 108 checks of [upgrades](#upgrade-a-turn-key-setup), in a
  lab like `turnkey.sh`'s, its own: three servers set up with an older
  release (`OLD` in `upgrade.sh`: its `yubikey-turnkey` and package,
  from its git tag or its release tarball; while `OLD` is empty, this
  version), then upgraded to this version
  (built from the git clone or unpacked tarball that holds `upgrade.sh`,
  as `OLD.1` if `VERSION` is still `OLD`), the primary first, with
  `--status` OK after, and the anycast check and partition mode running
  the new scripts, each started once (twice for new settings), with no
  anycast address off `lo`; FRR not
  restarted (new settings for it go in with `frr-reload.py`); Radiator
  not restarted, Patroni not reloaded and the firewall not loaded again
  (each once for new settings); a newer Radiator (the same
  packages again, with `+lab1` added to their version, and a changed
  sample `radiator.conf`: the server's stays) on each; and the updates.
  For these, the servers start with the second-newest builds of
  PostgreSQL and Patroni in the repository's index (`apt-cache madison`).
  Then `unattended-upgrade` runs on each server in turn, and the lab
  checks that both moved to the newest build, that `needrestart`
  restarted Patroni, and that the cluster recovered. Where the index
  holds one build only, that check prints `SKIP` with the reason, and
  the lab goes on. A TACACS+ login every second all along.
  Last, `yubikey-update --cluster` on the admins' machine (see
  [Update from GitHub](#update-from-github)): it gets one more release from an
  HTTPS server in place of GitHub, refuses it while its package is changed, and
  then upgrades the three over SSH, in order, with a login every second. Then
  `yubikey-update` updates that machine itself.

```bash
tests/radiator/run.sh ~/radiator-packages                            # all at once, about 10 minutes
tests/radiator/run.sh ~/radiator-packages ha                         # only ha.sh (or another lab above, without .sh)
tests/radiator/run.sh ~/radiator-packages turnkey turnkey2 upgrade   # these three, at once
```

Each prints one `PASS` or `FAIL` line per check and ends with a count:
`154 passed, 0 failed` after the Radiator version (and `172 passed` for `groups.sh`),
`Two database servers: 63 passed, 0 failed`,
`Three sites: 112 passed, 0 failed`, `Three sites 2: 116 passed, 0 failed`,
`Package: 59 passed, 0 failed`, `Turnkey: 204 passed, 0 failed`,
`Turnkey 2: 67 passed, 0 failed`, `Turnkey 3: 48 passed, 0 failed`,
`Turnkey 4: 53 passed, 0 failed`, `Turnkey 5: 85 passed, 0 failed` and `Upgrade: 73 passed, 0 failed`. Run them again with each new
Radiator version. `KEEP=1 tests/radiator/ha.sh IMAGE` (or
`geo.sh` or `geo2.sh`) leaves the containers running afterwards, to look around.
`IMAGE` is the image that `run.sh` built: `docker images yk-radiator-test`
lists it, tagged with Radiator's version.
One lab alone prints its checks as it goes. Two or more run at the same
time: each writes to a log file, in a new folder `yk-labs.*` in `$TMPDIR`
(`/tmp` by default). `run.sh` shows when each lab starts and ends. For a lab
that fails, it shows the failed checks and the log file. Ctrl-C stops every
lab, and each removes its containers.
`run.sh` stops a lab after about twice its usual time (20 minutes for
the turn-key labs, 15 for `geo.sh` and `geo2.sh`) and says so; the lab removes its
containers as it stops, and the others go on. Each lab has its own
containers, networks and volume, so labs can also run from two shells. A
second run of the same lab stops at once, with exit status 2, and leaves the
first alone. Labs that run together share the CPU, so a timing check may
fail: check `uptime` first. The labs take only
`radiator_*_all.deb` and `radiator-radius-utilxs_*.deb` from the packages
folder. In the turn-key labs and `upgrade.sh`,
`setup.sh` waits at most 5 minutes for the other servers
(`TURNKEY_WAIT=300`), not 30, so one that hangs fails within minutes.

`geo.sh` and `geo2.sh` take their names and subnets from `LAB` and `NET`
where these are set, so a geo lab can also run beside itself. `LAB` names
the containers, the networks, the volume and the lock (`yk-LAB-*`). The
sites' subnets are `172.16.NET.0/24` and `fd53:NET::/64`, the client's the
next ones. With `GEO_REPEAT=N`, `geo.sh` sets up the three sites, then
only cuts the primary's site off and moves the primary back to East1, N
times. Each time, it shows whether that switchover worked at the first try,
with patronictl's answer and the members before the try. It ends with a
count, such as `Switchback: 9 of 10 at the first try`. It stops early if
East1 does not become the primary again. `run.sh` clears `LAB`, `NET`
and `GEO_REPEAT`: it runs each geo lab in full, with its own names. For
example, beside a full run:

```bash
LAB=geo3 NET=107 GEO_REPEAT=10 tests/radiator/geo.sh IMAGE
```

`upgrade.sh` takes the older release, `OLD`, from its git tag `vOLD`.
Where the tag is missing, as in a folder unpacked from a release tarball,
set `OLD_TARBALL` to that release's tarball, `radiator-yubikey-OLD.tar.gz`
from the
[releases](https://github.com/robert-patrick-texas/radiator-yubikey/releases):

```bash
OLD_TARBALL=~/radiator-yubikey-OLD.tar.gz tests/radiator/run.sh ~/radiator-packages upgrade
```

With neither the tag nor `OLD_TARBALL`, it stops at once. While `OLD` is
empty, as until 2.0.0 is released, `upgrade.sh` sets up this version from
this folder, and upgrades it to the same files as `VERSION.1`. Outside a
git clone, it builds this version from every file of the folder but
`dist/`.

Docker keeps the image's packages from the week it built them. `run.sh`
builds them again in each new week (by `date +%G-W%V`, such as
`2026-W51`), so the labs test what a new server gets. To build them again
now, give `WEEK` a new value:

```bash
WEEK=$(date +%s) tests/radiator/run.sh ~/radiator-packages ha
```

The turn-key labs start their servers from `yk-turnkey-base:UBUNTU`, built
from `tests/radiator/turnkey-base.Dockerfile`: a fresh Ubuntu server with
systemd, whose apt cache holds the packages that `setup.sh` and
`install.sh` install, so `apt-get` takes them from the cache instead of
downloading them. The image has no package lists and no PostgreSQL
repository: `setup.sh` still runs `apt-get update` and adds the
repository, as on a real server. The build reads the package names from
`setup.sh`'s packages step and from `install.sh`, and downloads the newest
packages again in each new week, as above. `run.sh` builds the image once,
before the labs start; each lab builds it again from Docker's cache, so a
lab also runs alone.

The labs' Docker networks use 172.16.N.0/24 and fd53:N::/64, with N from
96 to 116. Docker's default address pools leave out
172.16.0.0/16. Check that no other network on the host uses these subnets
(`ip route`, `docker network inspect`).

Each run gives the images it builds a tag of its own, beside the shared
one, with `-run4242` or `-tk-4242` added (4242 is the process ID), such
as `yk-radiator-test:RADIATOR-run4242` (`RADIATOR`: the Radiator
package's version). The labs start their containers from that tag. A
build in another run moves the shared tag, and Docker may then delete the
old image: the own tag keeps it. The run removes its tag at the end. A run
killed before its end (by `kill -9`, or when the host stops) leaves its
tag. `KEEP=1` keeps it with the containers it keeps. List the tags with
`docker images yk-radiator-test` and `docker images yk-turnkey-base`, and
remove one by name, as `docker images` shows it.
The turn-key labs remove theirs at their next run.

## Install on the servers

### Radiator server

Install Radiator first. It comes from Radiator Software, as packages or as
source, and the scripts work with either.

**Radiator Software's packages**, as this guide uses, in the current folder:

```bash
sudo apt install ./radiator_*_all.deb ./radiator-radius-utilxs_*_amd64.deb
```

The package creates the `radiator` user, installs Radiator in
`/opt/radiator/radiator` (its tools, such as `radpwtst`, aren't on the
`PATH`), and adds the `radiator.service` systemd unit, which runs Radiator as
`radiator` with `/etc/radiator/radiator.conf`.

**Radiator's source**: unpacked in `/opt/radiator/radiator`, where the
systemd unit in its `goodies` directory runs it, or installed with
`perl Makefile.PL && make && sudo make install` (as its `Makefile.PL`
says), which puts `radiusd` and `radpwtst` in `/usr/local/bin`. Then make
what the package would have made: the `radiator` user, Radiator's
directories, and the systemd unit (for a `make install`, with its
`/opt/radiator/radiator` paths changed to where `radiusd` is):

```bash
sudo groupadd -r radiator
sudo useradd -r -g radiator -d /var/lib/radiator -s /usr/sbin/nologin radiator
sudo install -d /etc/radiator/conf.d
sudo install -d -o radiator -g radiator /var/log/radiator /var/lib/radiator
sudo install -m 0644 goodies/radiator.service /etc/systemd/system/   # in the source directory
```

Where this guide runs `/opt/radiator/radiator/radiusd` or `radpwtst`, run
yours. After a `make install`, give `radpwtst` the source's dictionary
(`-dictionary /usr/src/radiator/dictionary`, for example), and in
[Install the configuration](#install-the-configuration), set
`DictionaryFile` to it too.

### The radiator-yubikey package

The scripts come as a package, `radiator-yubikey`, which puts them in
`/opt/radiator-yubikey`, and `install.sh`, which installs the package with
the packages that it and Radiator's YubiKey support need. Download both from
a [release](https://github.com/robert-patrick-texas/radiator-yubikey/releases)
into one directory, and run `install.sh` there:

```bash
rel=https://github.com/robert-patrick-texas/radiator-yubikey/releases
v=$(curl -fsSLI -o /dev/null -w '%{url_effective}' $rel/latest); v=${v##*/v}   # the latest version
curl -fLO $rel/download/v$v/radiator-yubikey_${v}_all.deb
curl -fLO $rel/download/v$v/install.sh
sudo bash install.sh
```

The second line finds the latest release's version, such as `1.8.0`; for
another release, set `v` to its version instead.

`install.sh`:

1. Looks for Radiator: Radiator Software's `radiator` (or `radiator-locked`)
   package, or a `radiusd` from their source with Radiator's Perl modules, in
   `/opt/radiator/radiator` or on the `PATH` (give another one with
   `--radiusd FILE`). Radiator isn't a dependency of the package, so that
   either kind works. When it finds neither, it says how to install
   Radiator, and asks whether to go on without it; with no terminal to ask
   on, it stops (exit status 3), unless you give `--yes`. Without Radiator,
   the scripts still manage a database, for example on a server that only
   holds the database.
2. Installs with `apt-get`: `libauth-yubikey-decrypter-perl` and
   `libcrypt-rijndael-perl` (Radiator's YubiKey support),
   `libcache-fastmmap-perl` (for `DupCache shared` in
   `radiator.example.conf`), `libdbd-sqlite3-perl`, `sqlite3`,
   `libdbd-pg-perl`, `postgresql-client`, and the package. A client of one
   major version (`postgresql-client-` and the version) does instead of
   `postgresql-client`, and stays as it is: from PostgreSQL's apt
   repository, `postgresql-client` would add the newest major version. A
   package of the version that is installed already is left as it is.
3. Checks that Radiator's Perl loads Radiator's SQLYUBIKEY module and the
   modules it needs, and lists what is left to do: for Radiator from source,
   a missing `radiator` user or `radiator.service`; for units installed by
   an earlier version of this guide, how to use the package's instead (see
   [After upgrading the scripts](#after-upgrading-the-scripts)).

`sudo /opt/radiator-yubikey/install.sh --check` changes nothing, shows what
is installed, and exits 0 only when nothing is missing or left to do:

```text
install.sh 2.5.0
Radiator:  4.31-1, Radiator Software's package radiator (with radiator-radius-utilxs 2.4-4): /opt/radiator/radiator/radiusd
Package:   radiator-yubikey 2.5.0, installed

Packages:
  ok       libauth-yubikey-decrypter-perl 0.07-2.1
  ok       libcrypt-rijndael-perl 1.16-1build6
  ok       libcache-fastmmap-perl 1.60-1
  ok       libdbd-sqlite3-perl 1.78-1
  ok       sqlite3 3.46.1-9ubuntu0.3
  ok       libdbd-pg-perl 3.18.0-4

Radiator's Perl (/usr/bin/perl) loads:
  ok       Radius::AuthSQLYUBIKEY   (Radiator)
  ok       Auth::Yubikey_Decrypter  (libauth-yubikey-decrypter-perl)
  ok       Crypt::Rijndael          (libcrypt-rijndael-perl)
  ok       Cache::FastMmap          (libcache-fastmmap-perl)
  ok       DBD::SQLite              (libdbd-sqlite3-perl)
  ok       DBD::Pg                  (libdbd-pg-perl)

Nothing is missing.
```

The package puts the scripts, their examples, `tests/make-otp.sh`, this
guide (`yubikey-db-guide.html`), the README, the changelog and
`versions.env` in `/opt/radiator-yubikey`. It also installs the systemd units
`yubikey-partition.service` and `yubikey-anycast.service`, for
[Partition mode](#partition-mode) and [Anycast](#anycast), and
`yubikey-backup.service` with `yubikey-backup.timer`, for
[Automatic backups](#automatic-backups), and `yubikey-health.socket` with
`yubikey-health@.service`, for [the service for
monitoring](#the-service-for-monitoring), but enables and starts none of
them. `/etc/logrotate.d/radiator-yubikey` rotates the
[records](#records) every day.

The examples in this guide run from `/opt/radiator-yubikey`
(`cd /opt/radiator-yubikey`). With SQLite, run the scripts with `sudo`,
because the database belongs to `radiator`. With PostgreSQL, run them as
yourself, as a member of the admin role (set up in
[Create the database](#create-the-database)); `export DB_BACKEND=pg` in your
`~/.profile` saves typing `-b pg` every time.

**To upgrade**, run `yubikey-update` (see
[Update from GitHub](#update-from-github)), or the new release's `install.sh`
with its package, the same way as the first time. Then see
[After upgrading the scripts](#after-upgrading-the-scripts).
The services that run (`yubikey-partition`, `yubikey-anycast`) restart with
the new scripts; one that you stopped stays stopped. A backup that runs
during the upgrade finishes with the old script; the timer starts the new
one next time. The server's anycast addresses stay on `lo` while
`yubikey-anycast` restarts, unless its first check fails (see
[How anycast works](#how-anycast-works)). An upgrade from 2.1.2 or older
can still take them off once, for 5 to 10 s, because the old script
handles that stop. The routers then send RADIUS to another site.

If you changed `/etc/logrotate.d/radiator-yubikey` on the server,
`install.sh --yes` keeps your file, and puts the package's beside it, as
`radiator-yubikey.dpkg-dist`. Without `--yes`, on a terminal, `apt-get` asks
you. In a turn-key setup, `setup.sh` then writes the file from `site.toml`. On
a server set up by hand, a file kept from 2.3.0 doesn't rotate the
[records](#records): they grow for ever. Put your changes into the package's
file, then put it in place:

```bash
sudoedit /etc/logrotate.d/radiator-yubikey.dpkg-dist
sudo mv /etc/logrotate.d/radiator-yubikey.dpkg-dist /etc/logrotate.d/radiator-yubikey
```

**To remove** the scripts, `sudo apt remove radiator-yubikey`: it stops the
services, the backup timer and the health checks' socket, and removes `/opt/radiator-yubikey` and the
units. The database, and Radiator's configuration and the settings in
`/etc/radiator`, stay. `sudo apt purge radiator-yubikey` also forgets which
units you enabled, and deletes the state folders `/var/lib/yubikey-partition`
(a copy of every YubiKey's AES key), `/var/lib/yubikey-anycast` (the check's
key) and `/var/lib/yubikey-backup` (the last backup's result; the backups
stay). A removal keeps them.

**Without the package**, clone the repository to the same place; its
`install.sh` then installs the other packages only:

```bash
sudo git clone https://github.com/robert-patrick-texas/radiator-yubikey.git /opt/radiator-yubikey
cd /opt/radiator-yubikey
sudo ./install.sh
```

For partition mode, anycast, the backups and the health checks' service,
install their units yourself:
`sudo install -m 0644 yubikey-partition.service yubikey-anycast.service yubikey-backup.service yubikey-backup.timer yubikey-health.socket yubikey-health@.service /etc/systemd/system/`,
then `sudo systemctl daemon-reload`. For the rotation of the [records](#records):
`sudo install -m 0644 radiator-yubikey.logrotate /etc/logrotate.d/radiator-yubikey`.
To build the package from a clone, see
[`packaging/build-deb.sh`](#packagingbuild-debsh).

### Update from GitHub

`yubikey-update` installs the newest release from GitHub, after it has checked
the release's signature. It runs only when you start it. It is in the package
since 2.5.0. To upgrade an older version with it, get it from the newest
package: `dpkg-deb -x radiator-yubikey_VERSION_all.deb new` unpacks that in
`new/opt/radiator-yubikey`. Check the package first, as its release notes say.
Or upgrade by hand, as in
[The radiator-yubikey package](#the-radiator-yubikey-package).

**On one machine,** such as a server set up by hand:

```bash
/opt/radiator-yubikey/yubikey-update --check     # is there a newer release, and what is new?
sudo /opt/radiator-yubikey/yubikey-update        # install it, after asking
```

```text
  ..    getting radiator-yubikey 2.6.0 from https://github.com/robert-patrick-texas/radiator-yubikey
radiator-yubikey 2.5.0 is installed: 2.6.0 is out, and its signature is good
```

Then it shows the opening text of each newer release, asks, and runs the new
`install.sh`. Afterwards, run `init` once where the database is, as in
[After upgrading the scripts](#after-upgrading-the-scripts).

**The three servers of a turn-key setup,** from the admins' machine, as the user
who runs `yubikey-turnkey` there:

```bash
yubikey-update --cluster site.toml --check
yubikey-update --cluster site.toml
```

1. It puts the release in `release-VERSION/` next to `site.toml`, and goes on with
   the new version of itself.
2. It looks at the three servers over SSH. One that doesn't answer, or has a
   failure, stops it. It asks about a warning.
3. It shows what is new, and asks.
4. It makes the servers' folders again with the new `yubikey-turnkey`, and a backup
   on the primary.
5. It upgrades the primary first, then the others, the last resort last. For each, it
   copies the folder, runs `setup.sh`, and waits until `setup.sh --status` and
   the [health checks](#health-checks) are no worse than before.

It stops at the first server where something fails: the servers after it stay as
they were, and go on logging users in. Repair that one, and run the command again. It
goes on with the servers that aren't done. Each server's output is in
`logs/setup-SERVER-VERSION.log`, next to `site.toml`.

- **What it needs next to `site.toml`:** `secrets.toml`, `out/`, and Radiator's
  packages in `packages/` (`-p` names another folder).
- **SSH** with a key, to each server's `fqdn`, as root or as a user with `sudo`
  without a password. Where that isn't the right name or user, say it in the
  `[[server]]`: `ssh = "admin@east1"`, or a `Host` of your `~/.ssh/config`.
- **`tools`,** a link next to `site.toml`, names the scripts of the version that the
  folders are from. Use `tools/yubikey-turnkey` when you change `site.toml` later,
  and `tools/yubikey-update` for the next update.
- **Changes of `site.toml`** that no server has yet go out too. It warns about them.
- **The servers need no way to GitHub.** Only the admins' machine does.

**Without a way to GitHub,** download `radiator-yubikey_VERSION_all.deb`, `install.sh`,
`SHA256SUMS` and `SHA256SUMS.sig` of the release on another machine, into one
folder. Copy it, and add `--from FOLDER`. The files are checked the same way.

**What it checks.** `SHA256SUMS` must carry a signature from a key in
`/opt/radiator-yubikey/release-signers`, which came with the package that you
have. The package and `install.sh` must match their lines in it. And the release must be newer
than the one installed. Otherwise it installs nothing. The checksums alone
wouldn't do: whoever could change the package on GitHub could change them too.
The release key's fingerprint is
`SHA256:r6Z152PnfNb1UKNXCPGhNZctNrVkdaO9SAJj4AnJpSs`.

**Going back** to an older version is not part of it: an older version may not fit the
newer database. The backup on the primary is from just before the update.

### PostgreSQL server

On the server that will hold the database (the Radiator server itself, or a
separate one), add PostgreSQL's apt repository, then install PostgreSQL.
Set `PG` to its major version, from [Versions](#versions), first: the
commands in this guide use it, so set it again in each new shell.

```bash
PG=19
sudo apt install postgresql-common
sudo /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y
sudo apt install postgresql-$PG
sudo apt-mark manual postgresql-client-$PG
sudo apt remove postgresql postgresql-client
```

The repository, `apt.postgresql.org`, is PostgreSQL's own: it has their
builds of each PostgreSQL update, and a newer Patroni than Ubuntu's (for
[Three sites](#three-sites)). Its script comes with Ubuntu's
`postgresql-common`: it adds the repository with its signing key, and runs
`apt update`. The repository's `libpq5`, PostgreSQL's client library, is
that of the newest major version, and works with older servers too.

Install `postgresql-$PG` by name. The packages `postgresql` and
`postgresql-client` are empty: they pull in the newest major version. From
the repository, an upgrade after PostgreSQL's next major release would
install it beside this one. So the last two lines keep this version's
client, and remove `postgresql` and `postgresql-client` where they are
installed (`install.sh` installs `postgresql-client` when no client of
one major version is there).

`unattended-upgrades` installs nothing from this repository unless you
add it, as the turn-key setup does (see the updates in
[Upgrade a turn-key setup](#upgrade-a-turn-key-setup)).

## Program the YubiKeys

Do this once for each YubiKey, on a trusted workstation. The command
overwrites OTP slot 2, which types an OTP on a long touch (slot 1 is the short
touch).

> [!WARNING]
> Slot 1's factory configuration can't be restored. After you reprogram it,
> the key no longer works with services that check OTPs through YubiCloud.
> Use slot 2 unless you're sure.

```bash
ykman otp yubico 2 --serial-public-id --generate-private-id --generate-key
```

`ykman` shows three values. Record them for this user:

| ykman output | `yubikey-db.sh` option | CSV column | Format |
|---|---|---|---|
| Public ID | `-P` | `public_id` | 12 modhex characters (only `cbdefghijklnrtuv`) |
| Private ID | `-p` | `private_id` | 12 hex characters |
| Secret key | `-k` | `aes_key` | 32 hex characters |

If a user gets more than one YubiKey, also note which is which, and the
slot, for example `primary, slot 2` and `spare, slot 2`: store that as the
YubiKey's label (`-l`, or the CSV column `label`), which `list` shows.

> [!CAUTION]
> Do **not** add `--upload`: it sends the key to Yubico.

To choose the public ID yourself, replace `--serial-public-id` with
`--public-id <12 modhex characters>`. Radiator accepts only 12-character
public IDs.

## Create the database

### SQLite

```bash
sudo ./yubikey-db.sh init --owner radiator:radiator
```

This creates `/etc/radiator/db/yubicred.db` (use `-d FILE` for another path).
Radiator writes to the database after every login, and SQLite writes a
journal file next to it, so `--owner` gives the `radiator` user the file
**and** its folder. `init` is safe to run again.

### PostgreSQL on the Radiator server

Create the roles and the database as the `postgres` superuser, and make
yourself an admin:

```bash
sudo -u postgres ./yubikey-db.sh -b pg init-pg --admin "$USER"
```

This creates:

- the database `yubikey` (`-d NAME` for another name), with the `yubikeys`
  table;
- the role `yubikey_admin`, which owns them; `--admin LOGIN` makes a login a
  member, and you can repeat it;
- the role `radiator`, Radiator's login. It can read the lookup columns and
  update only the counters and the access time.

Radiator connects over the local socket, where PostgreSQL's package
sets up peer authentication: the `radiator` OS user logs in as the
`radiator` role with no password. Admins log in the same way as themselves.
To list, add or remove admins later, see [Admins](#admins).

### PostgreSQL on a separate server

Radiator then connects over the network, with TLS and a password. Below, the
database server is `db.example.com`, the Radiator server `192.0.2.21`, and the
admin `opsadmin` works on the Radiator server.

**On the database server,** with `PG` set as in
[PostgreSQL server](#postgresql-server):

1. Install a TLS certificate for the name Radiator connects to. Use your own
   CA if you have one. For a lab, make a CA and a certificate:

   ```bash
   openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=YubiKey DB CA" -keyout ca.key -out ca.crt
   openssl req -newkey rsa:3072 -nodes -subj "/CN=db.example.com" -addext "subjectAltName=DNS:db.example.com" \
           -keyout server.key -out server.csr
   openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 825 -copy_extensions copy -out server.crt
   sudo install -m 0644 -o postgres -g postgres server.crt /etc/postgresql/$PG/main/server.crt
   sudo install -m 0600 -o postgres -g postgres server.key /etc/postgresql/$PG/main/server.key
   ```

   Keep `ca.key` offline. Radiator's server needs only `ca.crt`.

2. Make PostgreSQL listen on the network with that certificate:

   ```bash
   sudo tee /etc/postgresql/$PG/main/conf.d/yubikey.conf >/dev/null <<EOF
   listen_addresses = '*'
   ssl = on
   ssl_cert_file = '/etc/postgresql/$PG/main/server.crt'
   ssl_key_file = '/etc/postgresql/$PG/main/server.key'
   EOF
   ```

3. Allow `radiator` and `opsadmin` from the Radiator server, over TLS only.
   Add these lines to `/etc/postgresql/$PG/main/pg_hba.conf` **above** the
   first line that starts with `host`:

   ```text
   hostssl  yubikey  radiator  192.0.2.21/32  scram-sha-256
   hostssl  yubikey  opsadmin  192.0.2.21/32  scram-sha-256
   ```

   Then `sudo systemctl restart postgresql`, and open TCP port 5432 to
   `192.0.2.21` in any firewall.

4. Create the roles and the database, set Radiator's password (it asks for
   it), and give the admin a password:

   ```bash
   sudo -u postgres ./yubikey-db.sh -b pg init-pg --admin opsadmin --set-password
   sudo -u postgres psql -c '\password opsadmin'
   ```

   This needs the scripts on the database server too, only for this step.

**On the Radiator server**, as `opsadmin`:

1. Install the CA certificate where Radiator and the admins can read it:

   ```bash
   sudo install -m 0644 ca.crt /etc/radiator/pg-ca.crt
   ```

2. Tell `psql` and the scripts where the database is, and store the password
   (`~/.pgpass` must be mode `0600`):

   ```bash
   cat >> ~/.profile <<'EOF'
   export PGHOST=db.example.com PGUSER=opsadmin PGSSLMODE=verify-full PGSSLROOTCERT=/etc/radiator/pg-ca.crt
   export DB_BACKEND=pg
   EOF
   (umask 077; echo 'db.example.com:5432:yubikey:opsadmin:YOUR-PASSWORD' >> ~/.pgpass)
   . ~/.profile
   ./yubikey-db.sh list
   ```

   `list` shows an empty table when everything works. `verify-full` checks
   that the server's certificate is for `db.example.com` and signed by your
   CA.

With these settings, `./yubikey-db.sh config` writes the same connection into
Radiator's configuration: `host`, `port`, `sslmode=verify-full` and
`sslrootcert`, and `connect_timeout=2`. You add Radiator's password in the
next section. For a second database server that takes over when this one
fails, see [Two database servers](#two-database-servers).

## Configure and start Radiator

### Install the configuration

The Radiator package's sample `/etc/radiator/radiator.conf` is for a first
test only.

> [!CAUTION]
> The sample `radiator.conf` **accepts every login from 127.0.0.1** without a
> password check, and accepts requests from **any** client that uses the
> secret `mysecret`. If you add the YubiKey clause to it, a test with
> `radpwtst` on the server succeeds without ever reaching the database.
> Replace it.

Install `radiator.example.conf` in its place, then set your RADIUS clients:

```bash
sudo cp -p /etc/radiator/radiator.conf /etc/radiator/radiator.conf.orig
sudo install -m 0640 -o root -g radiator radiator.example.conf /etc/radiator/radiator.conf
sudo install -m 0644 yubikey-record.pl /etc/radiator/yubikey-record.pl
sudo install -d -m 2750 -o radiator -g adm /var/log/radiator/records
sudoedit /etc/radiator/radiator.conf
```

Radiator writes each login with `yubikey-record.pl`, in the folder `records`:
see [Records](#records).

In the editor, change the `Secret` of `<Client 127.0.0.1>` (used for tests on
the server), and replace the `<Client 192.0.2.10>` example with one block per
RADIUS client (VPN gateway, switch, wireless controller), each with its own
long random secret.

`radiator.example.conf` runs four Radiator processes (`FarmSize 4`). Each
answers one request at a time, so one slow database query, for example
while a database server fails over, no longer holds up every other login.
`DupCache shared` lets the processes recognize a request that a RADIUS
client sent again to another process; it needs `libcache-fastmmap-perl`
(installed above) and keeps a file of about 290 MB at
`/var/lib/radiator/dupcache` while Radiator runs.

Write the YubiKey clause from `yubikey-db.sh config` to
`/etc/radiator/conf.d/yubikey.conf`, which `radiator.conf` includes. Create
the file first, so it is readable only by root and `radiator`; `tee` keeps
that owner and mode:

```bash
sudo touch /etc/radiator/conf.d/yubikey.conf
sudo chown root:radiator /etc/radiator/conf.d/yubikey.conf
sudo chmod 0640 /etc/radiator/conf.d/yubikey.conf
./yubikey-db.sh config | sudo tee /etc/radiator/conf.d/yubikey.conf >/dev/null          # SQLite
./yubikey-db.sh -b pg config | sudo tee /etc/radiator/conf.d/yubikey.conf >/dev/null    # PostgreSQL
```

For PostgreSQL on a separate server, also put Radiator's password on the
`DBAuth` lines (`sudoedit /etc/radiator/conf.d/yubikey.conf`): one in each
clause, `YubiKeySQL`, `ServiceAccounts` and `GroupAccess`. This is why the
file must not be readable by other users.

The clause it writes, for SQLite:

```apache
<AuthBy SQLYUBIKEY>
    Identifier   YubiKeyLocal
    DBSource     dbi:SQLite:dbname=/etc/radiator/db/yubicred.db
    DBUsername
    DBAuth
    AuthSelect   select secret, active, userId, counter, low, high, password from yubikeys where username=%0 and tokenId=%3
    UpdateQuery  update yubikeys set accessed=datetime(%5,'unixepoch'), counter=%0, low=%1, high=%2 where username=%3 and tokenId=%7
    Require2Factor
    CheckSecretId
    NoDefault
</AuthBy>
```

- `AuthSelect` finds the row by both the username and the public ID, so a
  user can have several YubiKeys and one user's YubiKey can't log in as
  another user.
- `UpdateQuery` saves the counters after each login. For PostgreSQL it uses
  `to_timestamp(%5)`, because Radiator's default `current_timestamp()` isn't
  valid there, and it names the login with `set_config`, so that the same
  login may save the same counters again (see
  [Database layout](#database-layout)).
- `CheckSecretId` checks the private ID inside the OTP against the database.
- `NoDefault`: never fall back to a user called `DEFAULT`, as some Radiator
  clauses do for a user they don't find. Radiator's YubiKey clauses already
  don't, by default; the line keeps it so.
- `Require2Factor`: see below.
- For PostgreSQL, `config` also writes `Timeout 2`, `ConnectTimeout` and
  `FailureBackoffTime 2`, so Radiator gives up quickly on a database server
  that doesn't answer and tries again after 2 s, not 600 s, and hooks that
  hold a login for a few seconds while the primary changes (see
  [Configure Radiator for two servers](#configure-radiator-for-two-servers)).
  The YubiKey clause is then `YubiKeySQL`, and `YubiKeyLocal`, the name the
  Handlers use, is a group of two clauses: `YubiKeyConnect`, which connects
  to the database first, then `YubiKeySQL`. The clauses for service
  accounts and groups, `ServiceAccounts` and `GroupAccess`, get the same
  settings and hooks.

### Choose: PIN and OTP, or OTP only

| `Require2Factor` | Users with a PIN | Users without a PIN |
|---|---|---|
| Set (as `config` writes it) | Must type `PIN:OTP` or `PINOTP` | **Always rejected** |
| Removed | May type just the OTP: the PIN is checked only if they type one | Type just the OTP |

Keep `Require2Factor` and give every user a PIN, unless you've decided on
OTP-only logins for everyone. Without it, the PIN is **optional** even for
users who have one. If you remove it, also use `verify --no-require2factor`
(and `require2factor=no` in the example wrapper), so their checks match
Radiator.

### Check and start

Check the configuration as the `radiator` user, then look at the end of the
log:

```bash
sudo -u radiator /opt/radiator/radiator/radiusd -c -foreground -no_pid_file -config_file /etc/radiator/radiator.conf
sudo tail -n 5 /var/log/radiator/radiator.log
```

Fix anything reported as `ERR` or `WARNING`; `radiusd -c` exits with 0 even
then.

> [!IMPORTANT]
> Run `radiusd` checks as `radiator`, never as root. Run as root, it creates
> `/var/log/radiator/radiator.log` owned by root, and the service can then no
> longer write its log (`Log could not append ... Permission denied`). If
> that happened, `sudo chown radiator:radiator /var/log/radiator/*`.

Start Radiator now and at every boot, and check it's running:

```bash
sudo systemctl enable --now radiator
systemctl status radiator
```

After each change to the configuration, `sudo systemctl restart radiator`. If
a firewall runs on the server, allow RADIUS from each client, for example
`sudo ufw allow from 192.0.2.10 to any port 1812 proto udp`.

Radiator logs to `/var/log/radiator/radiator.log`. It writes each login, with
the reason for a reject, to `/var/log/radiator/records/logins.log` (see
[Records](#records)). Use `sudo` to read both. Members of the group `adm` can
read the records without it.

### Records

Radiator writes one line of JSON for each login and for each accounting record, to three files in
`/var/log/radiator/records`:

| File | Holds |
|---|---|
| `logins.log` | Each login, accepted or refused, over RADIUS and TACACS+ |
| `tacacs.log` | TACACS+ accounting: the start and stop of each session, and each command if the device sends it |
| `radius.log` | RADIUS accounting: the start, the stop and the updates of each session |

With `radiator.example.conf` alone, there is only `logins.log`.

```text
{"time":"2027-01-02T03:05:19.028566Z","server":"west","type":"login","protocol":"tacacs","event":"refused","user":"alice","reason":"Replay attack detected","device":"192.0.2.10","device_group":"core","from":"10.9.0.15"}
{"time":"2027-01-02T03:05:19.357882Z","server":"west","type":"accounting","protocol":"tacacs","event":"stop","user":"alice","command":"show ip arp","device":"192.0.2.10","device_group":"core","from":"10.9.0.15","session":"77","avpairs":["task_id=42","timezone=UTC","service=shell","priv-lvl=15","cmd=show ip arp <cr>"]}
{"time":"2027-01-02T03:07:41.112034Z","server":"west","type":"accounting","protocol":"radius","event":"stop","user":"alice","device":"192.0.2.20","device_group":"vpn","from":"203.0.113.77","session":"0A1B2C","session_time":3725,"bytes_in":8589934597,"bytes_out":30000}
```

The fields, always in this order:

| Field | What it holds |
|---|---|
| `time` | When Radiator wrote the line, in UTC, with six digits of microseconds |
| `server` | The RADIUS server's host name |
| `type` | `login` or `accounting` |
| `protocol` | `radius` or `tacacs` |
| `event` | A login: `accepted` or `refused`. Accounting: `start`, `stop` or `update` |
| `user` | The account, as the device sent it |
| `reason` | Why a login was refused |
| `command` | The command with its arguments (TACACS+) |
| `device` | The address that the request came from |
| `device_group` | The device group: the `Identifier` of the device's `<Client>` clause |
| `from` | The person's address, as the device sent it. Empty when it sent none |
| `session` | The session's ID (accounting) |
| `session_time` | How long the session has lasted, in seconds (RADIUS accounting, at a stop or an update) |
| `bytes_in`, `bytes_out` | The bytes that the device got from the person in the session, and those that it sent them (as `session_time`). They count on past 4 GB |
| `avpairs` | The `cisco-avpair` attributes as the device sent them (accounting) |
| `cut` | `true` when something was left out |

To find an account's refused logins, in the compressed files too, as a member of the group `adm` (Ubuntu's first user
is one):

```bash
zgrep -h '"event":"refused","user":"alice"' /var/log/radiator/records/logins.log*
```

- **The microseconds keep the lines of two equal events apart,** such as one account refused twice in a second.
  `rsyslog`, as Ubuntu sets it up, passes on only the first of several equal lines.
- **Each server records only what it took itself.** With several servers, look on each.
- **The anycast check's own logins are not in it.**
- **A RADIUS device that restarts** may send `accounting-on` or `accounting-off`, with no user: `event` then has that text.
- **No line holds the password, the PIN or the OTP of a login.** A command is there as the device sent it. So a
  password that somebody typed in a command is there too, and so is an OTP typed in place of the user name. Only
  root, `radiator` and the group `adm` can read the files.
- **A line has 8,000 bytes at most.** A longer record first loses its `avpairs`, then the end of its longest text,
  and has `"cut":true`.
- **A byte that isn't UTF-8** shows as `\xHH`, such as `j\\xFCrg` in the file. The line is always valid JSON.
- **The files rotate every day.** The file of 1 January is then `logins.log-20270101`, and gets compressed a day later.
  The package keeps 372 days: 12 months of 31 days. For another time, change `rotate` and `maxage` in
  `/etc/logrotate.d/radiator-yubikey`; in a turn-key setup, set `[logs] keep_months` in `site.toml`.

## Add accounts

A row in the database is one YubiKey of one user. A user can have several
YubiKeys: Radiator finds the right one by the public ID at the start of the
OTP, and a **label** such as `primary, slot 1` or `spare, slot 2` tells them
apart for you (Radiator never reads it). Each command below is for SQLite;
add `-b pg` (or set `DB_BACKEND=pg`) for PostgreSQL, and leave out `sudo`
there.

### One account

`add` asks for each value you leave out; the private ID, AES key and PIN
aren't shown as you type. Press Enter at the label prompt for none:

```bash
sudo ./yubikey-db.sh add                              # asks for everything
sudo ./yubikey-db.sh add -u alice -P vvccccbbcdef     # asks for the private ID, key, PIN and label
sudo ./yubikey-db.sh add -u alice -P vvccccbbcdeg -l 'spare, slot 2'
sudo ./yubikey-db.sh add -u kiosk -P vvccccbbcdeh --no-password -l ''
```

PINs are stored as salted SHA-512 `{crypt}` hashes. Options `-k` (AES key)
and `-w` (PIN) also exist, but other users can see them in `ps` and they stay
in your shell history, so let the script ask instead.

If the YubiKey may already be in the database, add `--update` (see
[Update and replace](#update-and-replace)).

### Many accounts from a CSV file

```csv
username,public_id,private_id,aes_key,password,active,label
alice,vvccccbbcdef,4a6f8e2d1c3b,6b1f0a9d2c7e4f3a8b5d0c1e9f2a7b6d,1234,1,primary slot 1
alice,vvccccbbcdeg,1b2c3d4e5f60,8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d,1234,1,spare slot 2
bob,vvccccbbcdeh,9e8d7c6b5a41,0f1e2d3c4b5a69788796a5b4c3d2e1f0,5678,yes
```

| Column | Required | Format |
|---|---|---|
| `username` | Yes | The RADIUS login name: letters, digits and `. _ @ + -` |
| `public_id` | Yes | 12 modhex characters |
| `private_id` | Yes | 12 hex characters (12 modhex characters are converted to hex) |
| `aes_key` | Yes | 32 hex characters; spaces and colons are removed |
| `password` | No | The PIN; empty for none |
| `active` | No | `1`/`0`, `true`/`false`, `yes`/`no`; default `1` |
| `label` | No | A description of the YubiKey, up to 255 characters; empty for none |

The header row is optional; blank lines and lines starting with `#` are
skipped; Windows line endings are accepted; spaces and double quotes around
a field are removed; **fields can't contain commas** (use the `label`
command for a label with a comma). Files without the `label` column, as
earlier versions wrote them, still load.

```bash
chmod 600 users.csv                                  # it holds AES keys
sudo ./yubikey-db.sh import --dry-run users.csv      # check every row; changes nothing
sudo ./yubikey-db.sh import users.csv
shred -u users.csv
```

Every row is checked first, and if any is invalid, nothing is imported
(`--skip-invalid` loads the valid rows). Valid rows are loaded in one
transaction: all of them or none. Use `-` to read the CSV from standard
input, for example from an encrypted file:
`gpg -d users.csv.gpg | sudo ./yubikey-db.sh import -`.

### A test account from a script

`yubikey-db-user.example.sh` adds or updates one account from variables at the
top of a copy of it, which suits test accounts you set up again and again. It
sends the values to `import --update -` through a pipe, so they never appear
in `ps` or a temporary file, shows the account, and then asks you to touch the
YubiKey to run `verify`.

```bash
install -m 0700 yubikey-db-user.example.sh ~/yk-user.sh   # your copy will hold an AES key
nano ~/yk-user.sh       # set cred_username, cred_password, cred_publicid, cred_privateid, cred_secret,
                        # cred_label if you want one, and db_backend, db_name and require2factor
                        # if not the defaults
sudo ~/yk-user.sh       # SQLite; for PostgreSQL run it as yourself
shred -u ~/yk-user.sh   # when done
```

The YubiKey's public ID decides which record is meant; other YubiKeys of the
user are left alone. The PIN can't contain a comma, start or end with a space,
or be in double quotes, and the label can't contain a comma. An empty
`cred_label` keeps the label the YubiKey already has.

## Verify credentials

### Check the database: `verify`

`verify` asks for a username, PIN and OTP and checks them the way Radiator
does, without Radiator, so it separates "the database is wrong" from
"Radiator is misconfigured":

```bash
sudo ./yubikey-db.sh verify
```

```text
Username: alice
Static password/PIN (Enter for none):
YubiKey OTP (touch the YubiKey): vvccccbbcdefvbvkiggllhvureilrdbnvklrcfivibet
Checking alice with YubiKey vvccccbbcdef in /etc/radiator/db/yubicred.db (Require2Factor on):
  active:           yes
  static password:  matches
  OTP:              decrypts with the stored AES key
  private ID:       matches
  replay check:     passed (OTP counter 3, session 1; stored counter 0, session 0)
Accepted. The OTP's counters were saved, so it cannot be used again.
```

Each line is one check, so a failure says what to fix: a `WRONG` PIN, an OTP
that doesn't decrypt (the database has a different AES key from the
YubiKey), a private ID that doesn't match, or a replayed OTP. It never shows
the AES key or private ID. When the YubiKey has a label, a first line
`label:` shows it, so you can see which of the user's YubiKeys was used. An
accepted OTP's counters are saved, as Radiator saves them.

- `-u USER` gives the username. `--no-require2factor` matches a Radiator
  without `Require2Factor`.
- Without a terminal, it reads the username (unless `-u` is given), the PIN
  and the OTP from standard input, one per line:
  `printf '%s\n' "$pin" "$otp" | ./yubikey-db.sh verify -u alice`.
- It exits with 0 if Radiator would accept the login, 1 if not.

### Check the whole path: `radpwtst`

`radpwtst` sends a real RADIUS request, so it also tests Radiator's
configuration. On the Radiator server, with the secret of
`<Client 127.0.0.1>`:

```bash
read -rsp 'PIN: ' PIN; echo; read -rp 'Touch the YubiKey: ' OTP
/opt/radiator/radiator/radpwtst -s 127.0.0.1 -secret local-test-secret -auth_port 1812 -noacct -user alice -password "$PIN:$OTP"
sudo tail -n 1 /var/log/radiator/records/logins.log
```

It prints `OK`, or `Rejected: Request Denied` with the reason in the log.
Send the same OTP again: it must be rejected with `Replay attack detected`.
Without a YubiKey, make the OTP of a test key with `tests/make-otp.sh` (see
the lab). `-auth_port 1812` matters: `radpwtst` uses port 1645 by default.

Finally, log in through a real RADIUS client: users type their PIN and then
touch the YubiKey, in the password field.

## Maintain accounts

Add `-b pg` for PostgreSQL. `list` never shows AES keys or PINs; it shows
each YubiKey's public ID, `active`, times, counter and label.

| Task | Command |
|---|---|
| List all users and YubiKeys | `sudo ./yubikey-db.sh list` |
| Show one user | `sudo ./yubikey-db.sh list alice` |
| Check a user's PIN and OTP | `sudo ./yubikey-db.sh verify -u alice` |
| Change a PIN (counters kept) | `sudo ./yubikey-db.sh add --update -u alice -P vvccccbbcdef` |
| Give a user another YubiKey | `sudo ./yubikey-db.sh add -u alice -P vvccccbbcdeg -l 'spare, slot 2'` |
| Label a YubiKey, or change its label | `sudo ./yubikey-db.sh label alice vvccccbbcdeg 'spare, slot 2'` |
| Remove a YubiKey's label | `sudo ./yubikey-db.sh label alice vvccccbbcdeg ''` |
| Suspend a user (all their YubiKeys) | `sudo ./yubikey-db.sh disable alice` |
| Suspend one lost YubiKey | `sudo ./yubikey-db.sh disable alice vvccccbbcdef` |
| Turn a user back on | `sudo ./yubikey-db.sh enable alice` |
| Remove one YubiKey | `sudo ./yubikey-db.sh delete alice vvccccbbcdef` |
| Remove a user | `sudo ./yubikey-db.sh delete alice` |
| Back up every YubiKey, encrypted | `sudo ./yubikey-db.sh export - \| gpg -e -r backup@example.com > yubikeys.csv.gpg` |
| Restore a backup | `gpg -d yubikeys.csv.gpg \| sudo ./yubikey-db.sh import --from-export -` |

### Update and replace

`add` and `import` refuse a YubiKey that is already in the database. Two
options change that:

| | `--update` | `--replace` |
|---|---|---|
| Same YubiKey (same public ID, private ID and AES key) | Username, PIN and `active` updated; **counters and times kept** | Replaced; counters reset to 0 |
| Reprogrammed YubiKey (same public ID, new private ID or AES key) | Replaced; counters reset to 0 | Replaced; counters reset to 0 |
| New YubiKey | Added | Added |
| Label | The one given; without one, the YubiKey's label is kept | The one given; without one, the YubiKey's label is kept |

Use `--update` to change a PIN or move a YubiKey to another user: resetting
the counters would let OTPs that were already used be accepted again. Use
`--replace` only after programming the **same** values into a YubiKey again
(for example into a replacement YubiKey), because the YubiKey's own counters
then start again from 0. Each updated or replaced row is reported.

### A lost or stolen YubiKey

1. Disable it at once: `sudo ./yubikey-db.sh disable alice vvccccbbcdef`.
   Logins are checked only against this database, so nothing needs revoking
   at Yubico.
2. When it won't come back, delete it:
   `sudo ./yubikey-db.sh delete alice vvccccbbcdef`.
3. Program a new YubiKey and add it.

### Admins

With PostgreSQL, an admin is a login that is a member of the role
`yubikey_admin`. **Each admin can change every account and read every AES
key.** Manage the admins as the `postgres` superuser, on the primary:

| Task | Command |
|---|---|
| List the admins | `sudo -u postgres ./yubikey-db.sh -b pg admin list` |
| Add one | `sudo -u postgres ./yubikey-db.sh -b pg admin add jane.doe` |
| Give one a password | `sudo -u postgres psql -c '\password jane.doe'` |
| Remove one | `sudo -u postgres ./yubikey-db.sh -b pg admin remove jane.doe` |

```text
  login   | password | connected
----------+----------+-----------
 jane.doe | no       | yes
 opsadmin | yes      | no
```

- **`password`:** an admin without a password works only on the database
  server, from the Linux login of the same name. To connect from another
  host, the admin needs a password. Only a superuser can see this column:
  anyone else gets `?`.
- **`connected`:** the admin has a session open on this server now.
- **`remove`** deletes the login from PostgreSQL and ends its sessions on this
  server. A session that is open on a standby may go on reading until it
  ends. The Linux login stays: remove it too when the person leaves.
- `remove` refuses the only admin. It also refuses a login with other rights
  in PostgreSQL, such as a superuser, and prints the command that takes
  away its rights here only.

In a turn-key setup, `site.toml` names the admins: change it too (see
[Change a turn-key setup](#change-a-turn-key-setup)).

### The accounts as JSON

`snapshot` prints the accounts, the service accounts, the groups with their
access and rules, and the roles, as one JSON object for other programs:

```bash
sudo ./yubikey-db.sh snapshot | python3 -m json.tool
```

```text
{
    "version": "2.5.0",
    "backend": "sqlite",
    "time": "2027-01-01 15:04:05",
    "accounts": [
        {
            "username": "alice",
            "groups": ["netadmins"],
            "keys": [
                {
                    "public_id": "vvccccbbcdef",
                    "label": "primary, slot 2",
                    "has_pin": true,
                    "active": true,
                    "created": "2026-10-05 09:12:44",
                    "accessed": "2026-12-30 18:20:31",
                    "counter": 41
                }
            ]
        }
    ],
    "services": [
        {
            "username": "svc.backup",
            "label": "nightly config backup",
            "active": true,
            "created": "2026-10-16 08:00:00",
            "changed": "2026-10-16 08:00:00",
            "groups": ["backup"]
        }
    ],
    "groups": [
        {
            "name": "netadmins",
            "label": "network team",
            "members": ["alice"],
            "access": [
                {
                    "device_group": "core",
                    "role": "admin",
                    "priv_lvl": 15,
                    "radius_reply": "",
                    "rules": [{"seq": 10, "rule": "permit service=shell"}]
                }
            ]
        }
    ],
    "roles": [
        {
            "name": "admin",
            "label": "",
            "priv_lvl": 15,
            "rule": "permit service=shell",
            "names": [{"platform": "nxos", "name": "network-admin"}]
        }
    ],
    "platforms": [
        {
            "name": "acme",
            "send": true,
            "radius_reply": "Acme-Admin-Role=\"<role>\"",
            "tacacs_rule": "permit service=acme {role=<role> level=<level>}"
        },
        {"name": "ios", "send": true, "radius_reply": "", "tacacs_rule": ""}
    ]
}
```

(The sample has some lists on one line, to save space.) It holds no AES key,
private ID, PIN or password. `has_pin` says only whether the YubiKey has a
PIN: each YubiKey has its own. `active` is true where Radiator lets the
YubiKey or the account log in. Times are in UTC; `accessed` is `null` until
the first login. `role` is `null` for an access with a level of its own.
`radius_reply` and `tacacs_rule` of a platform are empty for a built-in one. All
of it is of one moment, and the lists are in the order of their bytes.

### The change log

The database keeps a log of every change to the accounts, groups, members,
access, rules, roles and platforms: when, by whom, and what.

```bash
sudo ./yubikey-db.sh log              # the last 20 lines, the newest at the end
sudo ./yubikey-db.sh log -n 100
sudo ./yubikey-db.sh log -n all --json
```

```text
time (UTC)           by                 action  object   name                detail
-------------------  -----------------  ------  -------  ------------------  ----------------------------
2027-01-02 14:03:11  opsadmin           add     yubikey  alice vvccccbbcdef  active, with a PIN
2027-01-02 14:05:40  opsadmin           change  yubikey  alice vvccccbbcdef  PIN set
2027-01-02 14:06:02  opsadmin           add     member   alice in netadmins
2027-01-02 14:09:27  postgres (jane)    change  access   netadmins on core   role admin (was level 15)
```

- **It never holds a secret:** no PIN, password, AES key or private ID, and no
  hash of one. Logins are not in it: see Radiator's [records](#records).
- **`by`** is the database login. For a command run with `sudo -u postgres`, the
  name in brackets is the user who ran `sudo`. With SQLite, it is the user, or
  the one who ran `sudo`.
- **With PostgreSQL,** the database writes the log itself, so a change made
  with `psql` is in it too. On a standby, you can read it.
- **With SQLite,** only changes made with `yubikey-db.sh` are in it.
- `add --replace`, and a YubiKey with a new AES key, show as two lines: deleted
  and added. Deleting a group writes a line for each member, access and rule
  that goes with it.
- **It is a record, not proof.** An admin owns the tables, and can change the
  log with `psql`.

Lines are kept for ever. To delete them all:

```bash
sudo ./yubikey-db.sh log clear                          # SQLite
sudo -u postgres ./yubikey-db.sh -b pg log clear        # PostgreSQL, on the primary
```

It asks first, and then writes one line: when the log was cleared, by whom,
and how many lines it had. With PostgreSQL, an admin without `sudo` to
`postgres` can't do it.

### Backups

`export` writes every row and field to CSV, with AES keys as 32 hex
characters, and `import --from-export` loads it into either database.

```bash
sudo ./yubikey-db.sh export - | gpg -e -r backup@example.com > yubikeys-$(date +%F).csv.gpg
gpg -d yubikeys-2026-10-12.csv.gpg | sudo ./yubikey-db.sh import --from-export --dry-run -
gpg -d yubikeys-2026-10-12.csv.gpg | sudo ./yubikey-db.sh import --from-export --replace -
```

A restore brings back PINs (as stored), times and counters. With `--replace`
it overwrites existing rows but **never moves counters backward**, so an old
backup can't make used OTPs valid again. `export FILE` writes a file with
mode `0600` instead, and refuses to overwrite one unless you add `--force`.

You can also back up the database itself: for SQLite,
`sudo sqlite3 /etc/radiator/db/yubicred.db ".backup '/root/yubicred-backup.db'"`
takes a consistent copy while Radiator runs; for PostgreSQL,
`yubikey-backup.sh` makes one every day (see
[Automatic backups](#automatic-backups)). Only such a backup holds the
[service accounts, groups and roles](#groups-and-tacacs) and the
[change log](#the-change-log) too. Every backup holds every AES key: keep it
encrypted.

### Automatic backups

For PostgreSQL, `yubikey-backup.sh` backs up the whole database every day
on each database server: the YubiKeys, the service accounts and the
groups.

- **From the server's own PostgreSQL.** `pg_dump` reads the local
  database, a standby's too, so each server of two or three keeps its own
  backups.
- **Encrypted for a key that isn't on the servers.** The dump goes
  straight into `openssl cms`: AES-256-GCM, with a new key for each file,
  wrapped with RSA-OAEP for a certificate whose private key you keep
  elsewhere. It is never on disk in clear, and a copy of a backup is of no
  use without the key.
- **Kept on the server.** `/var/backups/yubikey-db.cms.0` is the newest:
  each run moves the others up one (`.0` to `.1`, `.1` to `.2`, ...), and
  keeps 7 (`.0` to `.6`; `KEEP` sets how many). They are mode `0640`,
  group `adm`, so an admin in that group can fetch them.
- **Checked and restored with the same script.** `check` decrypts a
  backup and reads it back whole, and `decrypt` writes the dump, on any
  machine with `openssl` and `pg_restore`, and only when the file is whole
  and unchanged (`openssl` alone writes out what it decrypted even then).
  `restore`, on the primary, says what it would undo and asks first.

**1. Make the key pair** on an admin's machine, not on a server:

```bash
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 \
    | openssl pkcs8 -topk8 -v2 aes-256-cbc -iter 600000 -out backup.key
openssl req -new -x509 -key backup.key -days 7300 -subj "/CN=yubikey-backups" -out backup.crt
```

`openssl` asks for a passphrase for the key (twice), and for it again to
sign the certificate. `genpkey` makes the key and hands it to `pkcs8`,
so it is never on disk in clear. `pkcs8` encrypts it with AES-256-CBC,
with a key made from the passphrase by 600,000 rounds of PBKDF2
(HMAC-SHA256): each guess at the passphrase is slow (`genpkey`'s own
`-aes-256-cbc` uses 2,048). OpenSSL can't encrypt a key file with
AES-GCM ("AEAD ciphers not supported"); the backups themselves are
AES-256-GCM. Keep `backup.key` in two places, apart from each
other and from the servers (two USB drives in two safes, say), and the
passphrase on its own (a password manager): whoever has both can read
every AES key in every backup. Test that you can decrypt (step 4) before
you rely on it. `backup.crt` isn't secret. It lasts 20 years, but the
backups decrypt after it expires too. When you make a new pair, keep the
old key as long as you keep backups made for it.

**2. On each database server,** the certificate, the settings and the
timer, and a first backup now:

```bash
sudo install -D -m 0644 backup.crt /etc/radiator/backup.crt
sudo install -D -m 0644 /opt/radiator-yubikey/yubikey-backup.example.conf /etc/radiator/backup.conf
sudo systemctl enable --now yubikey-backup.timer
sudo systemctl start yubikey-backup.service
sudo /opt/radiator-yubikey/yubikey-backup.sh status
```

```text
the newest backup is 0 min old
newest: /var/backups/yubikey-db.cms.0, 2026-10-16 22:53:42 UTC, 20 KB
kept: 1 of 7, the oldest yubikey-db.cms.0 of 2026-10-16 22:53:42 UTC
last run: 2026-10-16 22:53:42 UTC, ok
encrypted to: CN = yubikey-backups (SHA-256 06:9E:AE:5E:EA:1C:1E:C0:E8:55:CC:E1:85:A9:7A:14:CE:F8:99:19:DC:B3:A2:4C:87:8D:B9:02:2B:CF:6B:F5), until 2046-10-11
```

The timer starts it every day at about 03:00 (the server's time), or at
the next boot when the server was off then. `status` exits with 0 when
the newest backup is less than 26 hours old and the last run worked, and
1 otherwise, so monitoring can run it; `journalctl -u yubikey-backup` has
each run.

**3. Fetch them** to where you keep backups, as a member of the group
`adm` on the server (`sudo usermod -aG adm alice`):

```bash
scp db1.example.com:/var/backups/yubikey-db.cms.0 db1-$(date +%F).cms
```

**4. Check one now and then,** on your machine (with `postgresql-client`
and `openssl`). It changes nothing:

```bash
./yubikey-backup.sh check --key backup.key db1-2026-10-16.cms
```

```text
Enter pass phrase for backup.key:
db1-2026-10-16.cms: a whole backup of the YubiKey database, made 2026-10-16 22:53:41 UTC
  it holds 5 YubiKeys (of 5 users), 4 service accounts, 4 groups
```

**5. To restore one,** decrypt it on your machine (the key stays there),
copy the dump to the primary, restore it there, and remove the dump from
both, since it holds every AES key in clear:

```bash
./yubikey-backup.sh decrypt --key backup.key db1-2026-10-16.cms yubikey-db.dump
scp yubikey-db.dump db1.example.com:
ssh -t db1.example.com sudo /opt/radiator-yubikey/yubikey-backup.sh restore yubikey-db.dump
ssh db1.example.com shred -u yubikey-db.dump && shred -u yubikey-db.dump
```

```text
Enter pass phrase for backup.key:
decrypted db1-2026-10-16.cms to yubikey-db.dump (20 KB, mode 0600)
The backup, made 2026-10-16 22:53:41 UTC: 5 YubiKeys (of 5 users), 4 service accounts, 4 groups.
The database yubikey now: 6 YubiKeys (of 6 users), 4 service accounts, 4 groups.
The restore puts the backup's tables back, and so undoes what changed since:
  YubiKeys added since the backup, which go: carol vvccccbbcdeh
  YubiKeys changed since the backup, which are put back as they were: bob vvccccbbcdeg (enabled again)
Counters that are ahead now stay, and so do the anycast checks' keys and the change log.
Restore it into yubikey? Type yes: yes
Restored the backup of 2026-10-16 22:53:41 UTC into yubikey: 5 YubiKeys, 4 service accounts, 4 groups.
Kept the counters of 1 YubiKey(s) that were ahead, and the keys of 3 anycast check(s).
```

In this example, alice logged in after the backup, bob's YubiKey was
disabled and carol's added. The restore replaces every table of the
database with the backup's, in one transaction (logins wait for it: a
tenth of a second in the test), and so undoes what changed since the
backup, which it lists first. Three things stay as they
are:

- **Counters that are ahead now**, so an OTP used since the backup stays
  used. A YubiKey deleted since the backup comes back with the backup's
  counters, and when the database is gone (a new one), every YubiKey has
  them: an OTP used after the backup could then be used once more, until
  the YubiKey's next login.
- **The anycast checks' keys** (`anycast-*`), which renew themselves: the
  checks go on logging in.
- **The [change log](#the-change-log).** It gets one line for the restore. On a
  new database, it also gets the backup's lines back. Lines from before the
  last `log clear` stay away.

**A backup made by an older version** of radiator-yubikey can be restored too:
the restore brings its tables up to date in the same transaction. What the
older version didn't have is then as it is now, such as the roles. An access
in the backup has the level that it had then.

A YubiKey or account the list says is `enabled again` was disabled after
the backup: disable it again. It runs only on the primary (on a standby it
says so), and takes the backup decrypted already, or encrypted with
`--key`.

### After upgrading the scripts

From scripts installed by hand, as this guide said before version 1.6.0
(a clone in `/opt/yubikey-db`, and for three sites, copies in
`/usr/local/sbin` and units in `/etc/systemd/system`), install the package
as in [The radiator-yubikey package](#the-radiator-yubikey-package). A unit
in `/etc/systemd/system` hides the package's, which runs the script in
`/opt/radiator-yubikey`; `sudo /opt/radiator-yubikey/install.sh --check`
lists each one with the commands that replace it, for example:

```text
To do:
  - /etc/systemd/system/yubikey-anycast.service, installed by hand, hides the
    package's unit (which runs /opt/radiator-yubikey/yubikey-anycast.sh). To
    use the package's:
      sudo systemctl disable yubikey-anycast.service
      sudo rm /etc/systemd/system/yubikey-anycast.service
      sudo systemctl daemon-reload
      sudo systemctl enable yubikey-anycast.service
      sudo systemctl try-restart yubikey-anycast.service
```

Then remove the copies in `/usr/local/sbin` and the old clone.

After every upgrade, run `init` again (`sudo ./yubikey-db.sh init --owner radiator:radiator`, or
`./yubikey-db.sh -b pg init` as an admin). It adds what a newer version needs
to an existing database and changes nothing else. With PostgreSQL, version 2
needs the PostgreSQL version in [Versions](#versions) or later: on an older
server, `init` and the other commands stop with
`PostgreSQL N or later is required (this server runs M)`. Version 1.2.1 adds the
trigger that stops the same OTP being accepted twice at the same moment (see
[Database layout](#database-layout)). Version 1.8.0 adds the `label`
column: `init` prints `Added the label column to the yubikeys table`, and
until you run it, the other commands stop with
`... was made by an older version of yubikey-db.sh; run 'yubikey-db.sh init' to bring it up to date`.
Radiator doesn't need the column, so it keeps working before and after.
Version 1.9.0 adds the `login_id` column to PostgreSQL's table, and changes
the trigger to use it: `init` prints
`Added the login_id column to the yubikeys table`. Then write Radiator's
clause again with `config` on each Radiator server (as in
[Install the configuration](#install-the-configuration); with partition
mode, as `yubikey-cluster.conf`), put Radiator's password back on the
`DBAuth` lines, and restart Radiator. Either can come first: until both are
done, Radiator works as before, and once both are, a login whose counters
were saved just as the primary stopped is answered (see
[Database layout](#database-layout)).
Version 1.10.0 adds the service-account and group tables (`init` prints
`Added the service-account and group tables`), and in PostgreSQL the
function with which the anycast check renews its key (`init` prints
`Added the function anycast_renew, with which the anycast check renews its key`);
until then, the check logs that it can't renew its key, and works as
before.
Version 2.3.0 adds the [change log](#the-change-log), and the
[roles and platforms](#roles-and-platforms) (`init` prints
`Added the change log, the roles and the platforms`). Until you run it, the
commands that change something stop, and so do those for groups. Access that
you gave before stays as it is. To use roles, also install
`dictionary.yubikey` again and write Radiator's clause again with `config`, as
for 1.9.0 above, then restart Radiator. Partition mode brings the group check
in its own clause, `yubikey-partition.conf`, up to date by itself.
With two database servers or three sites, run `init` once, against the
primary; the standbys get the change by replication. **Use roles only once
every server runs 2.3.0:** partition mode on an older one copies a role's
level, but not its command rule.

Version 2.4.0 adds two columns for [platforms of your own](#a-platform-of-your-own) (`init` prints
`Added the columns for platforms of your own`). Your switches (`platform on` and `off`) and names stay. Until you run `init`, the commands for service accounts,
groups, roles and platforms stop, and so do `snapshot` and `log`. Radiator's clause has the same query as in 2.3.0, so this change needs no new clause.
With two database servers or three sites, run `init` once, against the primary. Don't run `init` of an older version after that:
it puts the older view back, and your platforms stop working until 2.4.0's `init` runs again.

To use `dictionary.local`, add it to the `DictionaryFile` line of your `radiator.conf`:

```apache
DictionaryFile  /opt/radiator/radiator/dictionary, %D/dictionary.yubikey, %D/dictionary.local
```

**Version 2.4.0** writes the logins and the accounting as [records](#records), one line of JSON each, in
`/var/log/radiator/records`. `authentication.log`, `tacacs-accounting.log` and `radius-accounting.log` had other formats: a
tool that reads them needs a change.
Your `radiator.conf` stays as it is at an upgrade, and goes on writing the old files. To have the records, install
`yubikey-record.pl` and make the folder, as in [Install the configuration](#install-the-configuration). Then take
over the `<AuthLog FILE>` clause from the new example file, and the two accounting Handlers of
`radiator-groups.example.conf`. Then restart Radiator. In a turn-key setup, `setup.sh` does all of this.
Check that the server has the new rotation: `grep records/ /etc/logrotate.d/radiator-yubikey` must show three files. If it
shows none, you had changed that file, and nothing rotates the records. Put the package's file in place, as
in [The radiator-yubikey package](#the-radiator-yubikey-package).
The RADIUS records don't hold every attribute that `radius-accounting.log` had, such as the device's port and the
packets. They have the session's time and bytes.

Nothing deletes the old files. When you no longer need them:

```bash
sudo rm /var/log/radiator/authentication.log* /var/log/radiator/*-accounting.log*
```

Your `radiator.conf` stays as it is at an upgrade. One made from an older
`radiator-groups.example.conf` doesn't record RADIUS accounting: add the
Handler `radius-accounting` from the new file, right after
`tacacs-accounting`. Install `dictionary.yubikey` again too, as in
[Set up groups and TACACS+](#set-up-groups-and-tacacs), then restart
Radiator. In a turn-key setup, `setup.sh` does all of this.

If your own tools add rows with `INSERT INTO yubikeys VALUES (...)`, without
naming the columns, as the old example commands did, they fail once the
table has the `label` column: name the columns, or use `add` or `import`.

### A database from the old example commands

The example statements that circulated before these scripts stored
`created` as the text `current_timestamp`, and `active` as the text `true` or
`false`. Radiator treats **both** texts as active, so a YubiKey set to
`false` was never disabled. Fix those rows:

```bash
sudo sqlite3 /etc/radiator/db/yubicred.db <<'SQL'
UPDATE yubikeys SET active = 1 WHERE active = 'true';
UPDATE yubikeys SET active = 0 WHERE active = 'false';
UPDATE yubikeys SET created = CURRENT_TIMESTAMP WHERE created = 'current_timestamp';
SQL
```

They also stored AES keys as hex, private IDs as modhex, and PINs in plain
text. Radiator reads hex keys and plain-text PINs, but with `CheckSecretId`
it rejects every login of a YubiKey whose private ID is stored as modhex.
`export` and then `import --from-export --replace` rewrite every row in the
format these scripts use (a modhex private ID becomes hex) and keep the
counters; so does a move to PostgreSQL, which also reports each change.

## Move from SQLite to PostgreSQL

`yubikey-db-migrate.sh` copies every user and YubiKey, **with their counters**
and labels, from the SQLite database into an empty PostgreSQL database, in one
transaction. It reads a consistent snapshot, so Radiator keeps running on
SQLite meanwhile, and commits only after checking every copied row against an
independent SHA-256 fingerprint of the snapshot. Rows from the old example
commands are normalized and each change is reported (for example, an
`active` of `false` becomes 0, and the report warns that those YubiKeys could
log in before).

It copies only the YubiKeys. [Service accounts and groups](#groups-and-tacacs)
aren't copied: it warns when the SQLite database has any, and you add them
again with `yubikey-db.sh -b pg`.

The account that runs it must be a member of `yubikey_admin` and able to read
the SQLite file, for example by joining the `radiator` group
(`sudo usermod -aG radiator "$USER"`, then log in again).

1. Create the PostgreSQL database (see
   [Create the database](#create-the-database)):
   `sudo -u postgres ./yubikey-db.sh -b pg init-pg --admin "$USER"`. For a
   database made by an older version, run `./yubikey-db.sh -b pg init`
   instead, which brings it up to date.
2. Rehearse: `./yubikey-db-migrate.sh --dry-run /etc/radiator/db/yubicred.db`.
   It does everything, then rolls back.
3. Copy: `./yubikey-db-migrate.sh /etc/radiator/db/yubicred.db`.
4. Point Radiator at PostgreSQL:
   `./yubikey-db.sh -b pg config | sudo tee /etc/radiator/conf.d/yubikey.conf >/dev/null`,
   then `sudo systemctl restart radiator`.
5. Straight away, catch up with the logins made on SQLite since step 3:
   `./yubikey-db-migrate.sh --mode sync /etc/radiator/db/yubicred.db`.
   It moves counters forward where SQLite is ahead and adds YubiKeys added
   meanwhile. It never moves a counter backward, never deletes, and lists
   (without changing) rows that differ in username, PIN, `active`, key or
   label.

Without step 5, an OTP used on SQLite after the copy could be used once more
on PostgreSQL. Keep the SQLite file afterwards, unchanged, for a rollback.

**To roll back** to SQLite, first copy PostgreSQL's counters (and any users
added there) into SQLite, then switch:

```bash
./yubikey-db.sh -b pg export - | sudo ./yubikey-db.sh import --from-export --replace -
./yubikey-db.sh config | sudo tee /etc/radiator/conf.d/yubikey.conf >/dev/null
sudo systemctl restart radiator
```

## Two database servers

With one PostgreSQL server, logins stop when it does. A second server, kept
up to date by PostgreSQL's built-in streaming replication, can take over.
`tests/radiator/ha.sh` runs everything in this section with two database
servers and two Radiator servers (see [Testing](#testing)).

### How it works

- **One primary, one standby.** The primary accepts reads and writes. The
  standby receives each change from the primary as it happens (in the test,
  about 6 ms later) and accepts only reads.
- **Every Radiator server lists both servers** in one `DBSource`, with
  `target_session_attrs=read-write`. PostgreSQL's client library tries them in
  order and connects only to the one that accepts writes. So every Radiator
  server uses the primary, whichever server it lists first, and they all
  share one set of counters: an OTP used on one Radiator server is rejected on
  the others.
- **A failover is a promotion.** When the primary fails, you promote the
  standby with one command. It starts accepting writes, and every Radiator
  server connects to it within 10 seconds, with no change to its
  configuration. The failed server then comes back as the new standby.

Designs that look simpler but allow replays:

- **Two independent databases**, one per Radiator server, or two `DBSource`
  lines that point to separate databases: each keeps its own counters, so an
  OTP used on one is accepted on the other.
- **Two writable servers that replicate to each other** (PostgreSQL logical
  replication both ways): an OTP used on one server is accepted on the other
  until the change arrives, during normal operation, not only during
  failures. And when both servers update the same row, the change that
  arrives last wins, which can move a counter backward.

### The replay window

Replication is **asynchronous**: the primary saves a login's counters and
answers Radiator without waiting for the standby. If the primary dies in
that moment, the promoted standby doesn't have the newest counters, and those
OTPs can be used once more. Only OTPs used in the last fraction of a second
before the failure are affected, and only until the user's next login moves
the counter past them. In normal operation there is no window, because every
Radiator server writes to the same primary. The test shows the window by
stopping replication before a failover.

Synchronous replication (`synchronous_standby_names`) closes the window, but
with only two servers every login then stops whenever the standby is down.
This guide uses asynchronous replication.

### What users see during a failover

Measured by the test, with the settings `yubikey-db.sh config` writes:

| Situation | What Radiator does |
|---|---|
| The primary died or hangs, and the standby isn't promoted yet | It **rejects** every login with `Yubikey secret not found in database`. The first login after the failure takes 2 to 5 s (up to 2 s waiting for a query, plus up to 2 s for each server that doesn't answer), and so may the first one in each of Radiator's four farm processes. A process that has seen the failure rejects at once for the next 2 s (`FailureBackoffTime`) without trying, then tries again. |
| The primary was stopped cleanly, or is restarting, and the standby answers but isn't promoted yet | It **holds** each login and tries again every 0.5 s, for up to 5 s: a login held until the standby is promoted is accepted, only later. After 5 s it rejects, as above. Each of the four farm processes holds one login at a time. |
| The standby has been promoted | Logins work again within 2 to 3 s. |
| A Radiator server's connection to the old primary ended, and a writable server exists | It reconnects and answers the same login: nothing is rejected. That includes a login whose counters the old primary saved just before it stopped: Radiator saves them again on the new one. |
| An OTP used before the failure | Still rejected as a replay, unless it was used in the replay window. |

Radiator rejects logins while no server accepts writes, after holding them
for up to 5 s if every server answers; it doesn't stay silent. Without the
hooks that `config` writes, its log says `Request is ignored`, but the
YubiKey check returns a reject. Network devices that try their local accounts only when no RADIUS
server answers won't fall back to them, so keep your usual break-glass
procedure for a long outage.

### Set up the two servers

Below, the database servers are `db1.example.com` (`192.0.2.11`, the first
primary) and `db2.example.com` (`192.0.2.12`), and the Radiator servers are
`192.0.2.21` and `192.0.2.22`. The admin `opsadmin` works on `192.0.2.21`.

**On both database servers,** with `PG` set as in
[PostgreSQL server](#postgresql-server):

1. Install PostgreSQL (see [PostgreSQL server](#postgresql-server)) and a
   certificate for **that server's own name**, made as in
   [PostgreSQL on a separate server](#postgresql-on-a-separate-server)
   (step 1) and signed by the same CA: `CN=db1.example.com` and
   `subjectAltName=DNS:db1.example.com` on db1, and the same with `db2` on
   db2.

2. Make PostgreSQL listen with TLS and keep recent changes for the standby:

   ```bash
   sudo tee /etc/postgresql/$PG/main/conf.d/yubikey.conf >/dev/null <<EOF
   listen_addresses = '*'
   ssl = on
   ssl_cert_file = '/etc/postgresql/$PG/main/server.crt'
   ssl_key_file = '/etc/postgresql/$PG/main/server.key'
   wal_keep_size = '1GB'
   EOF
   ```

   `wal_keep_size` keeps the last 1 GB of changes on the primary, so a standby
   that was offline for a while can catch up. A login adds at most about 8 KB
   of changes, so that covers well over 100,000 logins.

3. Add the same lines on both servers, since either can be the primary, to
   `/etc/postgresql/$PG/main/pg_hba.conf`, **above** the first line that
   starts with `host`:

   ```text
   hostssl  yubikey      radiator    192.0.2.21/32  scram-sha-256
   hostssl  yubikey      radiator    192.0.2.22/32  scram-sha-256
   hostssl  yubikey      opsadmin    192.0.2.21/32  scram-sha-256
   hostssl  replication  replicator  192.0.2.11/32  scram-sha-256
   hostssl  replication  replicator  192.0.2.12/32  scram-sha-256
   ```

   Open TCP port 5432 to these addresses in any firewall.

4. Give the `postgres` user the CA certificate and the replication password,
   for when this server is the standby. Choose the replication password now;
   you set it on the primary in the next part:

   ```bash
   sudo install -d -m 0700 -o postgres -g postgres /var/lib/postgresql/.postgresql
   sudo install -m 0644 -o postgres -g postgres ca.crt /var/lib/postgresql/.postgresql/root.crt
   sudo touch /var/lib/postgresql/.pgpass
   sudo chown postgres:postgres /var/lib/postgresql/.pgpass
   sudo chmod 0600 /var/lib/postgresql/.pgpass
   echo '*:5432:replication:replicator:REPLICATION-PASSWORD' | sudo tee /var/lib/postgresql/.pgpass >/dev/null
   ```

5. Stop PostgreSQL from starting by itself when the server boots:

   ```bash
   echo manual | sudo tee /etc/postgresql/$PG/main/start.conf >/dev/null
   ```

   > [!WARNING]
   > A primary that restarts by itself after a failover is a second primary,
   > with old counters. A Radiator server that connects to it, for example
   > after a restart, accepts OTPs already used on the new primary. The test
   > shows this. With `manual`, PostgreSQL starts only when someone runs
   > `sudo systemctl start postgresql@$PG-main`: always on a standby, and on
   > the old primary only if no failover happened while it was down.

6. `sudo systemctl restart postgresql@$PG-main`.

**On db1, the first primary:** create the roles and the database as in
[PostgreSQL on a separate server](#postgresql-on-a-separate-server) (step 4),
then the replication role, with the password from step 4 above:

```bash
sudo -u postgres ./yubikey-db.sh -b pg init-pg --admin opsadmin --set-password
sudo -u postgres psql -c '\password opsadmin'
sudo -u postgres psql -c 'CREATE ROLE replicator REPLICATION LOGIN'
sudo -u postgres psql -c '\password replicator'
```

**On db2, make it the standby.** This replaces db2's database files with a
copy of db1's; the old ones are moved aside:

```bash
sudo systemctl stop postgresql@$PG-main
sudo mv /var/lib/postgresql/$PG/main /var/lib/postgresql/$PG/main.$(date +%Y%m%d-%H%M%S)
sudo -u postgres pg_basebackup -h db1.example.com -U replicator -D /var/lib/postgresql/$PG/main \
     -R -X stream -c fast -d 'sslmode=verify-full application_name=db2'
sudo systemctl start postgresql@$PG-main
```

`-R` makes it a standby that follows db1. Check on **db1**:

```bash
sudo -u postgres psql -c 'SELECT application_name, client_addr, state, sync_state, replay_lag FROM pg_stat_replication'
```

```text
 application_name | client_addr |   state   | sync_state |   replay_lag
------------------+-------------+-----------+------------+-----------------
 db2              | 192.0.2.12  | streaming | async      | 00:00:00.006296
(1 row)
```

Once it's streaming, delete the moved-aside folder on db2
(`sudo rm -rf /var/lib/postgresql/${PG:?}/main.2*`).

### Configure Radiator for two servers

On each Radiator server, install the CA certificate as in
[PostgreSQL on a separate server](#postgresql-on-a-separate-server), list
both database servers in `PGHOST`, and write Radiator's configuration (see
[Install the configuration](#install-the-configuration)):

```bash
export PGHOST=db1.example.com,db2.example.com PGUSER=opsadmin PGSSLMODE=verify-full PGSSLROOTCERT=/etc/radiator/pg-ca.crt
./yubikey-db.sh -b pg config | sudo tee /etc/radiator/conf.d/yubikey.conf >/dev/null
sudoedit /etc/radiator/conf.d/yubikey.conf     # put Radiator's password on each DBAuth line
sudo systemctl restart radiator
```

`config` writes:

```apache
    DBSource     dbi:Pg:dbname=yubikey;host=db1.example.com,db2.example.com;port=5432;sslmode=verify-full;sslrootcert=/etc/radiator/pg-ca.crt;connect_timeout=2;target_session_attrs=read-write
    DBUsername   radiator
    DBAuth       RADIATOR-PASSWORD

    Timeout             2
    ConnectTimeout      5
    FailureBackoffTime  2
```

with two hooks, `ConnectionHook` and `NoConnectionsHook`, and two more
clauses, `YubiKeyConnect` and the group `YubiKeyLocal` (see below).

- `target_session_attrs=read-write` skips the standby, which only accepts
  reads. A server that doesn't answer is skipped too.
- `connect_timeout=2` gives up on a server that doesn't answer after 2 s.
  `ConnectTimeout` (Radiator's limit for the whole connection attempt) must
  be longer than that times the number of servers.
- `Timeout 2` gives up on a query after 2 s. Radiator's default is 60 s, and
  Radiator answers nothing else while it waits. The hooks below allow 6 s
  for 10 s after each new connection.
- `FailureBackoffTime 2`: when no server accepts writes, each of Radiator's
  processes rejects logins without trying for 2 s, then tries again, so
  logins work again within about 2 s of a promotion. Its default is 600 s,
  which would leave logins failing for 10 minutes after the standby is
  promoted. A longer time keeps rejecting after the promotion: with 10 s
  (and without the hooks below), a planned switchover on three sites
  rejected logins for about 10 s instead of 2 to 5 s. A shorter one tries
  more often while there is no primary, and each try waits up to 2 s for
  each server that doesn't answer, so more rejects take that long: in the
  lab, with the primary powered off, about 16% of rejects took about 3 s
  (5% with 10 s), and at a site cut off from the other two, about 14% took
  about 4 s (3% with 10 s).
- `ConnectionHook` and `NoConnectionsHook`, a few lines of Perl: when no
  server accepts writes but every listed server answers (the primary
  refuses connections or is shutting down, the others are standbys), as
  while you switch over, Radiator holds the login and tries again every
  0.5 s, for up to 5 s, instead of rejecting it. When a server doesn't
  answer at all (`timeout expired` or `No route to host` in the log), it
  doesn't hold: that server may be down for a while, and each held login
  keeps one of Radiator's processes busy. Radiator builds the query for a
  login before it runs it, and needs a connection to build it, so a
  process with no connection must connect first: the group `YubiKeyLocal`
  that the Handlers use runs `YubiKeyConnect` (it connects, holding the
  login the same way, then lets the login go on), then `YubiKeySQL`. And
  for 10 s after each new
  connection (Radiator reconnects only after a failure), a query may take
  6 s instead of 2: a primary just promoted saves a change only once a
  standby streams from it, 1.5 to 3 s in the lab. The hooks change
  Radiator's `SQLRetries`, `FailureBackoffTime` and `Timeout` while it
  runs, as Radiator's SQL module allows; the tests check them, so run
  them again with each new Radiator version.
- `ServiceAccounts` and `GroupAccess`, the clauses for
  [service accounts and groups](#groups-and-tacacs), have the same two
  hooks. They only read, from any server, so they hold a login while no
  server takes a connection, as while the old primary shuts down in a
  switchover. A query keeps `Timeout` after a new connection. Without the
  hooks, such a login was refused (`No such user`).
- `YubiKeyConnect` also gives each login a random ID, which `UpdateQuery`
  passes to the database with the counters. When the primary stops while a
  login's counters wait for the standby to confirm them, as in a
  switchover, they are saved, but Radiator only sees its connection drop.
  It saves them again on the new primary, and the database accepts that
  second save as the same login's, instead of refusing it as a replay.
  Without the ID, such a login got no answer: on three sites, with four
  logins at a time at each site, 6 of 24 planned switchovers left 1 to 3
  logins unanswered (10 of 9,180 in all).

For the admins, put both servers in `PGHOST` in `~/.profile`, as above. One
`~/.pgpass` line with `*` as the host covers both:
`*:5432:yubikey:opsadmin:YOUR-PASSWORD`. With two servers in `PGHOST`, the
scripts connect to the one that accepts writes. If you also use `psql`
directly, add `PGTARGETSESSIONATTRS=read-write` to the `export` line.

### Check replication

On the primary, the query above should show the standby as `streaming`. If
it returns no row, the standby isn't receiving changes: look at the
standby's log (`/var/log/postgresql/postgresql-$PG-main.log`). On the standby:

```bash
sudo -u postgres psql -c 'SELECT status, sender_host, latest_end_time FROM pg_stat_wal_receiver'
```

shows `streaming` and the primary's name. Check this from your monitoring:
a standby that stopped receiving changes is noticed only at the next
failover, when it lacks every login since then.

### Fail over

When the primary is down:

1. **Make sure it stays down.** Power it off, or if you can still reach it,
   `sudo systemctl stop postgresql@$PG-main`. A primary that only hangs, or is
   cut off from you but not from a Radiator server, can come back and keep
   accepting logins from a Radiator server still connected to it.
2. Promote the standby, on the standby:

   ```bash
   sudo pg_ctlcluster $PG main promote
   sudo -u postgres psql -Atc 'SELECT pg_is_in_recovery()'     # f: it accepts writes now
   ```

3. Within 10 s every Radiator server uses it. Nothing changes on the Radiator
   servers or for the admins.

### Bring the old primary back as the standby

Don't start PostgreSQL on the old primary as it was. Make it a standby of the
new primary, with the commands from [Set up the two servers](#set-up-the-two-servers)
("On db2, make it the standby"), with the names swapped. For example, on db1
after db2 was promoted:

```bash
sudo systemctl stop postgresql@$PG-main
sudo mv /var/lib/postgresql/$PG/main /var/lib/postgresql/$PG/main.$(date +%Y%m%d-%H%M%S)
sudo -u postgres pg_basebackup -h db2.example.com -U replicator -D /var/lib/postgresql/$PG/main \
     -R -X stream -c fast -d 'sslmode=verify-full application_name=db1'
sudo systemctl start postgresql@$PG-main
```

Then check on db2 that db1 is `streaming`. The copy takes seconds for a
database of this size. Radiator servers keep using db2, even those that list
db1 first.

### Switch over for maintenance

To move the primary to the other server without losing any counter, for
example before patching the primary:

1. On the primary: `sudo systemctl stop postgresql@$PG-main`. A clean stop
   sends every change to the standby first.
2. On the standby: `sudo pg_ctlcluster $PG main promote`.
3. Make the old primary a standby, as above.

Run step 2 within a few seconds of step 1. For 5 s after step 1, Radiator
holds logins and accepts them once the standby is promoted; after that it
rejects them until step 2, and for up to `FailureBackoffTime` (2 s) after
it.

### Automatic failover

The failover in this section is done by a person, who confirms that the
primary is down before promoting the standby. A tool that does it
automatically must also stop the old primary from coming back as a primary,
which needs a third member to tell a dead server from a broken network
between two live ones. [Three sites](#three-sites) does this with Patroni
and etcd on three servers. Ubuntu also packages pg_auto_failover (with
a separate monitor) and repmgr (with a witness), which aren't covered here.
Radiator's configuration is the same with any of them, since it follows
whichever server accepts writes.

## Three sites

With Radiator servers on three sites, each site's server can also hold a
copy of the database, and **Patroni** moves the primary to another site by
itself when the primary fails. The example below has three sites, West,
East1 and East2, with a 55 ms round trip between West and the East sites and
4 ms between East1 and East2.
`tests/radiator/geo.sh` and `geo2.sh` run everything in this section on
three servers with those delays (see [Testing](#testing)). To set up three
sites with partition mode, anycast, groups and TACACS+ from one input file
instead of step by step, see [Turn-key setup](#turn-key-setup).

### How three sites work

- **Each site's server runs the same three services:** etcd, PostgreSQL
  under Patroni, and Radiator.
- **etcd** is a small key-value store that the three servers keep
  identical: a change counts only when two of the three agree. Patroni keeps
  the name of the primary in it as a **lease** that the primary renews every
  10 s and that expires 30 s after the last renewal.
- **Patroni** starts and stops PostgreSQL. The server holding the lease is
  the primary; the other two stream every change from it. When the lease
  expires, the most up-to-date standby takes it and is promoted. A server
  that can't reach either of the others can't renew or take the lease, and
  its Patroni stops its PostgreSQL before the lease runs out. Nobody
  promotes anything by hand.
- **Quorum commit** (`synchronous_mode: quorum`): the primary confirms a
  change only after one of the two standbys has saved it. Every login that
  Radiator accepted is on two sites, so a failover loses no OTP: the
  [replay window](#the-replay-window) of two servers is closed. East2,
  4 ms away, usually confirms first; while East2 is down, West does. And a
  primary that the standbys no longer follow can't confirm any login.
- **West becomes the primary only as a last resort:** its
  `failover_priority` is 1, the East sites' is 2. When East2 and West are
  equally up to date, East2 is promoted.
- **Every Radiator server lists all three servers** (`PGHOST=east1,east2,west`)
  and uses whichever is the primary, as with
  [two servers](#configure-radiator-for-two-servers). Nothing changes on the
  Radiator servers when the primary moves.
- **A former primary rejoins by itself.** If it has changes that no standby
  confirmed (counter updates for logins it never answered), Patroni removes
  them with `pg_rewind` and makes it a standby.

The cost is distance: every login at West goes to the primary in the East.

### What users see on three sites

Measured by the test:

| Situation | Logins |
|---|---|
| Normal | East1 about 15 ms, East2 about 25 ms, West about 125 ms: two round trips to East1 more. In the test, the East times are mostly disk writes on the primary and on East2. The first login handled by each of Radiator's four processes also opens its connection to PostgreSQL: about 0.5 s at West. |
| West or East2 reboots | No login fails. While East2 is down, West confirms the primary's commits, so logins at the East sites take about 70 ms. |
| East1 (the primary) reboots | Nothing is rejected: while Patroni stops PostgreSQL and East2 takes over, Radiator holds the logins for a few seconds. No OTP is lost. |
| A planned switchover | Nothing is rejected or left unanswered: Radiator holds the logins until East2 is promoted, so the slowest take 3 to 6 s (measured with four logins at a time at each site). No OTP is lost. |
| East1 loses power | Rejected for about 35 s, until the lease expires and East2 is promoted. No OTP is lost. |
| Patroni crashes on the primary | Nothing: systemd starts it again, and it keeps the lease. |
| West is cut off from both East sites | No change at the East sites. At West, every login is rejected (`Yubikey secret not found in database`) after 4 to 6 s, until the network is back; after 10 s when the cut comes within 10 s of a new connection, whose query may take 6 s (see `ConnectionHook` above). West stays a standby and catches up within a minute afterwards. |
| East1's site is cut off from the others | At East1: no answer at first, then rejected. Elsewhere: rejected for about 45 s, then East2 is the primary. |
| The link between East1 and East2 fails | Logins at East1 and West work; East1's take about 85 ms, because West now confirms them. At East2 they are rejected until the link is back. |
| East2 and West down at once | East1 alone has no majority and stops being the primary: every login is rejected until one of them is back. |

As with two servers, Radiator rejects logins while it can't reach a primary;
network devices that try their local accounts only when no RADIUS server
answers won't fall back to them. (With [anycast](#anycast), a site that
can't log anyone in stops answering instead.) To log users in at a site
that can reach no primary, such as West when it is cut off, add
[partition mode](#partition-mode).

### Before you start

- **Names and addresses.** Below: `east1.example.com` (`192.0.2.31`),
  `east2.example.com` (`198.51.100.32`) and `west.example.com`
  (`203.0.113.33`). Each name must resolve on all three servers, including
  while the others are down: put them in `/etc/hosts` if your DNS lives on
  one site.
- **Firewall.** Between the three servers: TCP 2379 and 2380 (etcd), 5432
  (PostgreSQL) and 8008 (Patroni). From the admins' machines: 5432.
- **Maintenance one server at a time.** Two servers down at once leave no
  primary.

### Set up the three servers

**1. On all three servers**, install the packages, in addition to Radiator
and its modules from [Install on the servers](#install-on-the-servers).
PostgreSQL and Patroni come from PostgreSQL's apt repository, with `PG` set
as in [PostgreSQL server](#postgresql-server); etcd from Ubuntu:

```bash
sudo apt install postgresql-common
sudo /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y
sudo apt install postgresql-$PG postgresql-client-$PG libdbd-pg-perl \
                 etcd-server etcd-client patroni python3-etcd
sudo apt remove postgresql-client
```

Patroni needs `python3-etcd` to use etcd. The last line removes the
package `postgresql-client`, which `install.sh` installed: from the
repository, it would add the client of PostgreSQL's next major version at
an upgrade.

**2. Make a CA and one certificate per server.** etcd, Patroni and PostgreSQL
use them for TLS in both directions, so each certificate has the server's
name and address, and is valid for servers and clients. On an admin machine:

```bash
openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=YubiKey DB cluster CA" \
        -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -keyout ca.key -out ca.crt
mkcert() {   # mkcert NAME ADDRESS
    openssl req -newkey rsa:3072 -nodes -subj "/CN=$1" \
            -addext "subjectAltName=DNS:$1,IP:$2" \
            -addext "keyUsage=critical,digitalSignature,keyEncipherment" \
            -addext "extendedKeyUsage=serverAuth,clientAuth" -keyout "${1%%.*}.key" -out "${1%%.*}.csr"
    openssl x509 -req -in "${1%%.*}.csr" -CA ca.crt -CAkey ca.key -CAcreateserial -days 825 \
            -copy_extensions copy -out "${1%%.*}.crt"
}
mkcert east1.example.com 192.0.2.31
mkcert east2.example.com 198.51.100.32
mkcert west.example.com 203.0.113.33
```

Copy `ca.crt` and each server's own `.crt` and `.key` to it, and keep
`ca.key` offline. Any certificate this CA signs can change the cluster's
state in etcd, so use this CA only for these three servers. Patroni refuses
a CA certificate without the `keyUsage` line (Python 3.13 and later).

**3. etcd, on each server.** The package started a single-server etcd; stop
it, remove its data, and configure this server's member. On east1 (on the
others, change `ETCD_NAME`, the four addresses, and the file names):

```bash
sudo systemctl stop etcd
sudo rm -rf /var/lib/etcd/default
sudo install -d -m 0750 -o root -g etcd /etc/etcd/tls
sudo install -m 0644 ca.crt /etc/etcd/tls/ca.crt
sudo install -m 0644 east1.crt /etc/etcd/tls/server.crt
sudo install -m 0640 -o root -g etcd east1.key /etc/etcd/tls/server.key
sudo tee /etc/default/etcd >/dev/null <<'EOF'
ETCD_NAME=east1
ETCD_DATA_DIR=/var/lib/etcd/default
ETCD_LISTEN_PEER_URLS=https://192.0.2.31:2380
ETCD_LISTEN_CLIENT_URLS=https://192.0.2.31:2379
ETCD_INITIAL_ADVERTISE_PEER_URLS=https://192.0.2.31:2380
ETCD_ADVERTISE_CLIENT_URLS=https://192.0.2.31:2379
ETCD_INITIAL_CLUSTER=east1=https://192.0.2.31:2380,east2=https://198.51.100.32:2380,west=https://203.0.113.33:2380
ETCD_INITIAL_CLUSTER_STATE=new
ETCD_INITIAL_CLUSTER_TOKEN=yubikey-db
ETCD_CERT_FILE=/etc/etcd/tls/server.crt
ETCD_KEY_FILE=/etc/etcd/tls/server.key
ETCD_TRUSTED_CA_FILE=/etc/etcd/tls/ca.crt
ETCD_CLIENT_CERT_AUTH=true
ETCD_PEER_CERT_FILE=/etc/etcd/tls/server.crt
ETCD_PEER_KEY_FILE=/etc/etcd/tls/server.key
ETCD_PEER_TRUSTED_CA_FILE=/etc/etcd/tls/ca.crt
ETCD_PEER_CLIENT_CERT_AUTH=true
EOF
```

Then run `sudo systemctl start etcd` on all three at about the same time:
it waits until two members have started. Check from any of them:

```bash
sudo etcdctl --cacert /etc/etcd/tls/ca.crt --cert /etc/etcd/tls/server.crt --key /etc/etcd/tls/server.key \
     --endpoints https://192.0.2.31:2379 endpoint health --cluster
```

```text
https://192.0.2.31:2379 is healthy: successfully committed proposal: took = 34.243943ms
https://198.51.100.32:2379 is healthy: successfully committed proposal: took = 39.014402ms
https://203.0.113.33:2379 is healthy: successfully committed proposal: took = 294.70611ms
```

**4. Patroni, on each server.** Patroni creates and runs PostgreSQL from now
on, so remove the cluster that PostgreSQL's package created (it holds no
data yet), and give Patroni the certificate:

```bash
sudo pg_dropcluster --stop $PG main
sudo install -d -m 0750 -o root -g postgres /etc/patroni/tls
sudo install -m 0644 ca.crt /etc/patroni/tls/ca.crt
sudo install -m 0644 east1.crt /etc/patroni/tls/server.crt
sudo install -m 0640 -o root -g postgres east1.key /etc/patroni/tls/server.key
sudo install -m 0640 -o root -g postgres /dev/null /etc/patroni/yubikey.yml
```

Next, Patroni's settings for the instance `yubikey`. The command below
writes them for east1, with PostgreSQL's folders for `$PG`, and opens them
in an editor. There, put in three passwords (the REST API's, the
replication role's and the rewind role's), the same ones on all three
servers. On the others, also change `name`, the address and name under
`restapi` and `connect_address`, and, on West only,
`failover_priority: 1`:

```bash
sudo tee /etc/patroni/yubikey.yml >/dev/null <<EOF
scope: yubikey
namespace: /postgresql-common/
name: east1

restapi:
  listen: 192.0.2.31:8008
  connect_address: east1.example.com:8008
  certfile: /etc/patroni/tls/server.crt
  keyfile: /etc/patroni/tls/server.key
  cafile: /etc/patroni/tls/ca.crt
  authentication:
    username: patroni
    password: REST-API-PASSWORD

ctl:
  cacert: /etc/patroni/tls/ca.crt
  certfile: /etc/patroni/tls/server.crt
  keyfile: /etc/patroni/tls/server.key

etcd3:
  hosts: 192.0.2.31:2379,198.51.100.32:2379,203.0.113.33:2379
  protocol: https
  cacert: /etc/patroni/tls/ca.crt
  cert: /etc/patroni/tls/server.crt
  key: /etc/patroni/tls/server.key

bootstrap:
  # pg_createcluster makes the cluster $PG/main, with its files in
  # /etc/postgresql/$PG/main.
  method: pg_createcluster
  pg_createcluster:
    command: pg_createcluster --start-conf=manual $PG main
    no_params: true
  dcs:
    ttl: 30
    loop_wait: 10
    retry_timeout: 10
    synchronous_mode: quorum
    synchronous_node_count: 1
    postgresql:
      use_pg_rewind: true
      use_slots: true
      parameters:
        ssl: 'on'
        ssl_cert_file: /etc/patroni/tls/server.crt
        ssl_key_file: /etc/patroni/tls/server.key
        max_slot_wal_keep_size: 8GB

postgresql:
  create_replica_method:
    - pg_clonecluster
  pg_clonecluster:
    command: /opt/radiator-yubikey/yubikey-pg-clone.sh
  listen: '*:5432'
  connect_address: east1.example.com:5432
  # Patroni's own connections to this server use its socket: TLS with
  # verify-full fails for "localhost".
  use_unix_socket: true
  use_unix_socket_repl: true
  data_dir: /var/lib/postgresql/$PG/main
  bin_dir: /usr/lib/postgresql/$PG/bin
  config_dir: /etc/postgresql/$PG/main
  pgpass: /var/lib/postgresql/yubikey.pgpass
  authentication:
    superuser:
      username: postgres
    replication:
      username: replicator
      password: REPLICATION-PASSWORD
      sslmode: verify-full
      sslrootcert: /etc/patroni/tls/ca.crt
    rewind:
      username: rewinder
      password: REWIND-PASSWORD
      sslmode: verify-full
      sslrootcert: /etc/patroni/tls/ca.crt
  parameters:
    unix_socket_directories: /var/run/postgresql
    logging_collector: 'on'
    log_directory: /var/log/postgresql
    log_filename: postgresql-yubikey.log
  pg_hba:
    - local   all         all                     peer
    - local   replication replicator              scram-sha-256
    - hostssl replication replicator 192.0.2.31/32 scram-sha-256
    - hostssl postgres    rewinder   192.0.2.31/32 scram-sha-256
    - hostssl yubikey     radiator   192.0.2.31/32 scram-sha-256
    - hostssl yubikey     opsadmin   192.0.2.31/32 scram-sha-256
    - hostssl replication replicator 198.51.100.32/32 scram-sha-256
    - hostssl postgres    rewinder   198.51.100.32/32 scram-sha-256
    - hostssl yubikey     radiator   198.51.100.32/32 scram-sha-256
    - hostssl yubikey     opsadmin   198.51.100.32/32 scram-sha-256
    - hostssl replication replicator 203.0.113.33/32 scram-sha-256
    - hostssl postgres    rewinder   203.0.113.33/32 scram-sha-256
    - hostssl yubikey     radiator   203.0.113.33/32 scram-sha-256
    - hostssl yubikey     opsadmin   203.0.113.33/32 scram-sha-256

watchdog:
  mode: off

tags:
  failover_priority: 2
EOF
sudoedit /etc/patroni/yubikey.yml
```

What the settings do:

- `ttl`, `loop_wait`, `retry_timeout` are Patroni's defaults: the lease
  lasts 30 s, the primary renews it every 10 s, and stops being the primary
  if it can't reach etcd for 10 s. Shorter values fail over sooner after a
  power loss but risk failovers on a slow network.
- `synchronous_mode: quorum` with `synchronous_node_count: 1`: one of the
  two standbys confirms every commit (see [How three sites work](#how-three-sites-work)).
- `use_slots` and `max_slot_wal_keep_size`: the primary keeps the changes
  a standby hasn't received yet, up to 8 GB, so a standby that was down for
  days catches up. Make sure the disk has room for it.
- `use_pg_rewind`: a former primary is rewound, not copied again.
- `pg_createcluster`: the first server makes its cluster with Debian's
  `pg_createcluster`, which also writes its files in `/etc/postgresql`.
  Patroni's `no_params` keeps it from adding its own options. (Debian's
  `pg_createcluster_patroni` takes the version and the cluster from
  `scope`, and `yubikey` names neither.)
- `pg_clonecluster`: a new standby copies the primary with
  `yubikey-pg-clone.sh`, from the radiator-yubikey package. It is Debian's
  `pg_clonecluster_patroni` with two changes: the copy starts at once, and
  it takes the version and the cluster from `data_dir`. With Debian's
  script, the copy waits for a checkpoint on the primary, which can take up
  to 4.5 minutes.
- The `pg_hba` lines replace `pg_hba.conf` on every server: replication and
  rewind between the three servers, and `radiator` and `opsadmin` from the
  Radiator servers. Add a `hostssl yubikey opsadmin` line for each other
  machine the admins work from.
- `watchdog: mode: off`. Quorum commit already stops a server that lost the
  lease from confirming anything; a watchdog device would also restart a
  server whose Patroni hangs. It isn't covered here.

The repository's `patroni@` unit restarts Patroni if it crashes. Ubuntu's
leaves it stopped, with PostgreSQL still running unattended. So that
systemd restarts it with either unit, add this file, and enable the unit:

```bash
sudo mkdir -p /etc/systemd/system/patroni@yubikey.service.d
printf '[Service]\nRestart=on-failure\n' | sudo tee /etc/systemd/system/patroni@yubikey.service.d/restart.conf >/dev/null
sudo systemctl daemon-reload
sudo systemctl enable patroni@yubikey
```

**5. Start Patroni**, first on east1, which creates the database:
`sudo systemctl start patroni@yubikey`. When `patronictl` (below) shows
east1 as `Leader`, start it on east2 and west too. Each copies the database
from east1 and starts streaming:

```bash
sudo patronictl -c /etc/patroni/yubikey.yml list
```

```text
+ Cluster: yubikey (7696030870670149068) -----------------+----+-------------+-----+------------+-----+----------------------+
| Member | Host              | Role           | State     | TL | Receive LSN | Lag | Replay LSN | Lag | Tags                 |
+--------+-------------------+----------------+-----------+----+-------------+-----+------------+-----+----------------------+
| east1  | east1.example.com | Leader         | running   |  1 |             |     |            |     | failover_priority: 2 |
| east2  | east2.example.com | Quorum Standby | streaming |  1 |   0/5000060 |   0 |  0/5000060 |   0 | failover_priority: 2 |
| west   | west.example.com  | Quorum Standby | streaming |  1 |   0/5000060 |   0 |  0/5000060 |   0 | failover_priority: 1 |
+--------+-------------------+----------------+-----------+----+-------------+-----+------------+-----+----------------------+
```

`Quorum Standby` means it can confirm the primary's commits. Patroni has
created the `replicator` and `rewinder` roles itself.

**6. The yubikey database, on the primary (east1).** Create the roles and
the database, set Radiator's password, and give the admin a password, as in
[PostgreSQL on a separate server](#postgresql-on-a-separate-server)
(step 4):

```bash
sudo -u postgres ./yubikey-db.sh -b pg init-pg --admin opsadmin --set-password
sudo -u postgres psql -c '\password opsadmin'
```

The standbys receive all of it.

**7. Radiator, on each server.** Install the CA certificate, list all three
servers, and write Radiator's configuration, as in
[Configure Radiator for two servers](#configure-radiator-for-two-servers):

```bash
sudo install -m 0644 ca.crt /etc/radiator/pg-ca.crt
export PGHOST=east1.example.com,east2.example.com,west.example.com PGUSER=opsadmin \
       PGSSLMODE=verify-full PGSSLROOTCERT=/etc/radiator/pg-ca.crt
./yubikey-db.sh -b pg config | sudo tee /etc/radiator/conf.d/yubikey.conf >/dev/null
sudoedit /etc/radiator/conf.d/yubikey.conf     # put Radiator's password on each DBAuth line
sudo systemctl enable --now radiator
```

`config` writes `host=east1.example.com,east2.example.com,west.example.com`
with `target_session_attrs=read-write`, `connect_timeout=2` and
`ConnectTimeout 7`. List the servers in the same order everywhere, the
usual primary first: West's Radiator then connects straight to East1. Put
the same `PGHOST` in the admins' `~/.profile`, with a `~/.pgpass` line
`*:5432:yubikey:opsadmin:YOUR-PASSWORD`.

### Run the three sites

- **Check the cluster** with `sudo patronictl -c /etc/patroni/yubikey.yml list`
  on any server: one `Leader`, two `Quorum Standby` members `streaming`, with
  a lag near 0. Monitor the same from outside with Patroni's REST API:
  `https://SERVER:8008/primary` answers 200 only on the primary,
  `/replica` only on a streaming standby, and `/health` on any server whose
  PostgreSQL runs. For example:
  `curl -s -o /dev/null -w '%{http_code}\n' --cacert ca.crt https://east1.example.com:8008/primary`.
- **Reboot one server at a time**, and check the cluster in between. A
  standby can simply be rebooted. Rebooting the primary hands the lease to
  East2 while Patroni shuts down.
- **Move the primary** with a planned switchover, which loses nothing and
  rejects logins for a few seconds:

  ```bash
  sudo patronictl -c /etc/patroni/yubikey.yml switchover --candidate east2 --force
  ```

  After a failover, move it back to East1 once East1 is ready: see
  [Move the primary back](#move-the-primary-back). Until then East1 is a
  standby, and if East2 fails too, West becomes the primary.
- **Don't start PostgreSQL yourself** (`pg_ctlcluster` or
  `postgresql@$PG-main`) on these servers. Patroni does, as a primary or a
  standby, and stops it when it must.
- **Copy a standby again** from the primary, if it can't catch up (it was
  down for longer than 8 GB of changes, about a million logins) or its disk
  was replaced:

  ```bash
  sudo patronictl -c /etc/patroni/yubikey.yml reinit yubikey west --force --wait
  ```

### When a site is cut off

- **West cut off from both East sites:** East1 keeps the lease and East2
  confirms its commits; nothing changes at the East sites. West can't reach
  a primary: its logins are rejected. Its PostgreSQL stays a standby, so
  there is no second primary. When the network is back, it catches up by
  itself.
- **East1 (the primary) cut off from both others:** its Patroni can't renew
  the lease and stops PostgreSQL within about 10 s. A login on East1 in that
  moment gets no answer, because no standby confirms its commit. When the
  lease expires, East2 is promoted, and logins work again everywhere except
  at East1. When the network is back, East1 is rewound and rejoins as a
  standby; [move the primary back](#move-the-primary-back) to it.
- **The link between East1 and East2 fails, both still reaching West:**
  East1 keeps the lease (etcd still has a majority through West), and West
  confirms its commits, so logins at East1 take a WAN round trip longer.
  East2 can't reach the primary: its logins are rejected until the link is
  back.

With [partition mode](#partition-mode), a site that reaches neither of the
others logs users in from a copy of the keys instead.

### Move the primary back

After a failover, East1 rejoins as a standby, and the primary stays where
it is. Move it back to East1 with a planned switchover, once East1 is
ready. Logins wait a few seconds while it moves.

1. **Check that East1 is ready.** On a turn-key server, `setup.sh --status`
   says so in its `Patroni` warning:

   ```text
     WARN  Patroni: the primary is east2, not east1; east1 is ready (patronictl switchover --candidate east1) (east1 Quorum Standby, lag 0 MB; east2 Leader; west Quorum Standby, lag 0 MB)
   ```

   Until then it says why not, such as `east1 is not ready: lag 2 MB`
   (see [Check a turn-key server](#check-a-turn-key-server)). On servers set
   up by hand, `sudo patronictl -c /etc/patroni/yubikey.yml list` must show
   East1 as a `Quorum Standby`, `streaming`, on the Leader's `TL`, with 0
   in both `Lag` columns. If it isn't ready, wait, and check again.
2. **Move the primary:**

   ```bash
   sudo patronictl -c /etc/patroni/yubikey.yml switchover --candidate east1 --force
   ```

   It must answer `Successfully switched over to "east1"`. If it answers
   `Switchover failed`, the primary stays where it is: Patroni found East1
   not ready, or East1 didn't take over in time. (The list that step 1
   reads can be up to 10 s old.) Wait about 30 s, go back to step 1, and
   run it again. Any other answer, such
   as `Switched over to "west" instead of "east1"`, also means: go back to
   step 1. `patronictl` exits with 0 even when the switchover fails, so a
   script must read its answer.
3. **Check the result:** `setup.sh --status` no longer warns about the
   primary (`patronictl list` shows East1 as the `Leader`).

## Partition mode

With [three sites](#three-sites), a site that can reach no other site can't
reach a primary either, so it rejects every login until the network is back.
**Partition mode** lets that site log users in from a copy of the keys on
its own server while it is cut off, and copies the counters back to the
primary when the network returns. It is optional: `yubikey-partition.sh`
runs it, on each of the three servers. `tests/radiator/geo2.sh` tests it
(see [Testing](#testing)).

### How partition mode works

- **A copy of the keys on each server.** Every 5 minutes,
  `yubikey-partition.sh` updates a SQLite copy of the `yubikeys` table,
  `/var/lib/yubikey-partition/keys.db`, from the server's own PostgreSQL (a
  standby or the primary), through the local socket. New, changed, disabled
  and deleted YubiKeys follow; counters only move forward. When the
  server's [anycast](#anycast) check has a new key, the script updates the
  copy at its next check.
- **Cut off: Radiator uses the copy.** Every 5 s, the script checks whether
  the other two servers answer, on PostgreSQL's port or Patroni's. When
  neither has for 3 checks in a row, the server is cut off. The script
  updates the copy once more: a standby that is cut off still answers
  reads, with every change up to the cut. Then it points Radiator's
  `/etc/radiator/conf.d/yubikey.conf`, which is a link, at
  `yubikey-partition.conf` (Radiator's clause for the copy) instead of
  `yubikey-cluster.conf`, and restarts Radiator. Logins at that site work
  again, and their counters are saved in the copy.
- **If PostgreSQL doesn't answer at that moment, the last copy.** When the
  primary is cut off, Patroni stops its PostgreSQL, which then refuses
  connections for about a minute before it starts again as a standby. If
  partition mode begins during that minute, the copy is the one from the
  last 5-minute update, and it is updated as soon as PostgreSQL answers. (In
  the test, East1's PostgreSQL still answered when partition mode began.)
- **Back: the counters go to the primary.** When another server answers and
  the primary can be reached, twice in a row, the script copies to the
  primary the counters that moved forward in the copy (only forward, with
  Radiator's own database login), points the link back at the cluster,
  restarts Radiator, and copies once more, for logins in between.
- **Only when no other site answers.** A site that still reaches another
  site doesn't use its copy: East2 while only its link to East1 is down, or
  every site while Patroni replaces a primary. They reject, as before.

**The risks you accept with partition mode:**

- While a site is cut off, an OTP that a user typed at another site can be
  used once more at the cut-off site, which can't know about it. On a former
  primary whose PostgreSQL didn't answer when partition mode began, so can
  an OTP typed anywhere in the last 5 minutes before the cut, until it
  answers. And an OTP used at the cut-off site
  can be used once more at another site, until the network is back and its
  counters have reached the primary.
- A user disabled, a PIN changed or a YubiKey deleted elsewhere while a site
  is cut off still works at that site until the network is back.
- Each server keeps every AES key in a second place, the copy.

### What users see with partition mode

Measured by the test:

| Situation | Logins |
|---|---|
| West is cut off | At West, rejected until West enters partition mode, 13 to 15 s after the cut; logins from its copy work from 20 to 22 s (Radiator restarts in between), and an OTP used at another site just before the cut is a replay there too. At the East sites, nothing changes. 6 to 8 s after the network is back, West uses the primary again, and the OTPs used at West are replays everywhere. |
| East1 (the primary) is cut off | At East1, no answer at first, then rejected, then logins from its copy from 20 to 23 s. Elsewhere, as without partition mode: East2 takes over, and West and East2 stay in normal mode, as they reach each other. 7 to 10 s after the network is back, East1's counters are in the new primary. |
| East2 and West down at once | East1 logs users in from its copy from about 20 s, instead of rejecting until one of them is back. |
| The link between East1 and East2 fails | No change: East2 still reaches West, so it rejects until the link is back. |

With [anycast](#anycast), a cut-off site withdraws while its logins fail,
and advertises again once it logs users in from its copy.

### Set up partition mode

On each of the three servers, after
[Set up the three servers](#set-up-the-three-servers):

**1. The settings.** The package installed the script and its unit, and
`install.sh` the packages for the copy (`sqlite3` and
`libdbd-sqlite3-perl`):

```bash
cd /opt/radiator-yubikey
sudo install -m 0644 yubikey-partition.example.conf /etc/radiator/partition.conf
sudoedit /etc/radiator/partition.conf      # PEERS: the other two servers
```

On west, `PEERS="east1.example.com east2.example.com"`.

**2. Make the copy** and Radiator's two clauses:

```text
$ sudo ./yubikey-partition.sh setup
moved yubikey.conf to yubikey-cluster.conf (in /etc/radiator/conf.d)
the copy: /var/lib/yubikey-partition/keys.db, 4 YubiKeys
Radiator's clause: yubikey.conf -> yubikey-cluster.conf; in partition mode -> yubikey-partition.conf
```

`setup` moves the clause from step 7 of the three-site setup to
`yubikey-cluster.conf`, makes the copy (owned by `radiator`, which writes
the counters in partition mode), writes `yubikey-partition.conf`, and makes
`yubikey.conf` a link to `yubikey-cluster.conf`. From now on, change
Radiator's clause for PostgreSQL in `yubikey-cluster.conf`, never through
the link.

**3. Start it:**

```bash
sudo systemctl enable --now yubikey-partition
sudo ./yubikey-partition.sh status
```

```text
normal mode since 2026-10-13 14:08:21 UTC
peers answering: east1.example.com east2.example.com
copy: 4 YubiKeys, updated 14:08:31
Radiator uses: yubikey-cluster.conf
```

### Run partition mode

- **See the mode:** `sudo ./yubikey-partition.sh status` exits 0 in normal mode
  and 1 in partition mode, for monitoring. `journalctl -u yubikey-partition`
  logs each change:

  ```text
  started in normal mode: partition mode after 3 checks (15 s) in which none of east1.example.com east2.example.com answers; the copy is updated every 300 s
  copy: 4 YubiKeys, updated 15:33:34
  partition mode: none of east1.example.com east2.example.com answered in 3 checks; Radiator uses this server's copy of the keys (4 YubiKeys, updated just now)
  normal mode: Radiator uses the cluster again; counters moved forward in the primary for 2 YubiKeys
  ```

  If the server's PostgreSQL doesn't answer when partition mode begins, the
  `partition mode` line gives the time of the copy and ends with
  `cannot read this server's PostgreSQL: ...`, and
  `copy: updated from this server's PostgreSQL again` follows once it
  answers. While the copy can't be updated, `status` says why, in a line
  `copy not updated: ...`.

- **Maintenance stays one server at a time.** With two servers down, the
  third logs users in from its copy, with the risks above, until one of them
  is back.
- **Stopping the service leaves the mode as it is.** To return to the
  cluster by hand, `sudo ./yubikey-partition.sh leave`: it copies the counters
  to the primary first, and changes nothing if it can't.

## Anycast

With anycast, every Radiator server has the same IPv4 and IPv6 address on
its loopback interface, and **FRR** advertises it to the site's router with
BGP. The network devices are given that one address as their RADIUS server
(and TACACS+ server) and reach their own site's server. When a server can't
log anyone in, it stops advertising the address, and its site's devices
reach another site.

`yubikey-anycast.sh` decides: every 5 s it logs in to the local Radiator,
with a key of its own that works like a YubiKey's, and, with
[TACACS+](#groups-and-tacacs), over TACACS+ too. The example below adds
anycast to the three sites of the previous section. `tests/radiator/geo.sh` runs it with an FRR
router in front of the three servers (see [Testing](#testing)).

### How anycast works

- **One address for all servers:** `192.0.2.153` and `2001:db8:153::153`
  below, in none of your networks. Each server's FRR advertises them to its
  site's router, as `/32` and `/128`, while they are on the server's `lo`.
  Each router prefers its own server, so devices use their own site.
- **The check puts them on `lo` and takes them off.** Every 5 s it logs in
  to Radiator through 127.0.0.1 as `anycast-` and the server's name (for
  example `anycast-west`), with a PIN and an OTP made from its own key, and
  checks that Radiator listens on the anycast addresses. A login succeeds
  only if Radiator works, reaches the primary, and the primary saved the
  OTP's counter. After 2 good checks in a row the addresses go on `lo`, and
  FRR advertises them. After 3 failed checks they come off, and FRR
  withdraws them.
- **With TACACS+, a check is two logins.** With `TACACS_KEY` in its
  settings, each check also logs in over TACACS+, at the same time, as the
  service account `svc.anycast-` and the server's name, with a password of
  its own; asks for the session's authorization, as a device does; and
  checks that Radiator listens on TCP port 49 on the anycast addresses. The
  check fails if either login fails, so a server whose TACACS+ is broken is
  withdrawn like one whose RADIUS is. The TACACS+ login goes through the
  same password and group checks as anyone's, and uses no OTPs.
- **The check renews its key every year.** Like a YubiKey's, its OTPs have
  counters that only go up, so a key runs out: after about 485 days at one
  check every 5 s. Every 365 days, after a good check, the running check
  gives its key a new private ID and AES key, in the database and in its
  key file, and its counters start again. It writes with Radiator's own
  login, through a function in the database that can change only the keys
  of `anycast-*` users. Never in partition mode.
- **Nothing is advertised unless the check says so.** The addresses aren't
  in the server's network configuration, and FRR advertises what is on
  `lo`, even after it restarts. A server that reboots, or whose check stops
  or crashes, advertises nothing until its check has passed twice again.
  Stopping the check (`systemctl stop yubikey-anycast`) withdraws the
  addresses at once.
- **A restart of the check keeps the addresses.** With
  `systemctl restart yubikey-anycast`, or an upgrade of the package, they
  stay on `lo`, and the routers see no change. The new check logs in at
  once. If that first check fails, the addresses come off at once, not
  after 3 failed checks. An address that you took out of `ADDRESSES` comes
  off when the new check starts. If the new check can't start, because its
  settings are bad, for example, the addresses come off at once. If no new
  check starts at all, the kernel removes them 20 s and `TIMEOUT` after
  the stop (about 25 s by default). If Radiator or FRR restarts in the
  same command, or systemd doesn't answer, they come off as at a stop.
- **Maintenance shuts BGP down on purpose.** `yubikey-anycast.sh
  maintenance on` closes every BGP session of the server (FRR's
  `bgp shutdown`, with a Cease notice to each router), and the routers
  withdraw its routes. Radiator and the check go on, so you can still check
  the server itself. It stays so through a restart of FRR or a reboot,
  until `maintenance off`. With etcd (three sites), `--cluster` does the
  same on every server.
- **BFD** tells the router that a server is gone within a second, instead
  of after BGP's hold time (minutes, by default).
- **Radiator listens on the anycast addresses even while they aren't on
  `lo`.** Two kernel settings (`ip_nonlocal_bind`) allow that, so a Radiator
  that starts while its server is withdrawn answers as soon as the addresses
  are back. Its `BindAddress` lists them, so the reply to a request sent to
  an anycast address comes from that address: network devices drop a reply
  from any other address.
- **The check's users work nowhere else.** Radiator accepts `anycast-*`
  users (and `svc.anycast-*` service accounts) only from 127.0.0.1, and
  doesn't write their logins to `logins.log`.

The check withdraws a server whenever its logins fail, whatever the reason.
While no server can log anyone in, for example while Patroni replaces a
primary that lost power, every server withdraws after 3 checks, and devices
get **no answer** instead of a reject until a server's check passes again.
A network device that falls back to its local accounts when no RADIUS
server answers will do so during that time. With
[partition mode](#partition-mode), a site that reaches no other site logs
users in from its copy, so its check passes and it keeps advertising.

### What devices see with anycast

Measured by the test, with the router preferring West, then East1, then
East2:

| Situation | Logins at the anycast address |
|---|---|
| Normal | Answered by West, from the anycast address, over IPv4 and IPv6. |
| West's Radiator stops | No answer for about 13 s (3 failed checks), then East1 answers. West is back 8 or 9 s after Radiator starts again. |
| West's check is stopped | East1 answers at once. |
| West in maintenance (`yubikey-anycast.sh maintenance on`) | East1 answers: West closes its BGP sessions, and the router withdraws West's routes. |
| West reboots | East1 answers while West is down: West's check stops first, and its BGP session closes. West is back once its check passes twice. |
| West loses power | The router drops West within a second (BFD); East1 answers. |
| West can't reach the primary (cut off from the East sites) | Rejected for about 15 s, then East1 answers, if the devices can still reach it. West is back two checks after it can log in again. |
| The primary (East1) loses power | Rejected at first; West and East2 withdraw 10 to 17 s after the power loss (3 failed checks), and there is no answer until they advertise again, 35 to 45 s after it. |
| East2 and West down at once | East1 withdraws too: no answer until one of them is back. |

### Before you start

- **The anycast addresses:** one IPv4 and one IPv6 address for RADIUS, the
  same on every server, in none of your networks: `192.0.2.153` and
  `2001:db8:153::153` below.
- **Each server's own IPv6 address**, for its BGP session over IPv6:
  `2001:db8:31::31` (east1), `2001:db8:32::32` (east2) and `2001:db8:33::33`
  (west) below. Their routers are `192.0.2.1` and `2001:db8:31::1`,
  `198.51.100.1` and `2001:db8:32::1`, and `203.0.113.1` and
  `2001:db8:33::1`.
- **The cluster stays on IPv4.** The three servers' names in `/etc/hosts`
  have IPv4 addresses only; etcd, Patroni and PostgreSQL keep using those.
  If a name also resolves to an IPv6 address, PostgreSQL may refuse the
  connection (`no pg_hba.conf entry for host "2001:..."`).
- **AS numbers:** the servers use one private AS, `65053` below, the same on
  all three; the routers use yours, `64500` below.
- **Firewall:** between each server and its router, TCP 179 (BGP) and UDP
  3784 (BFD). From the devices to the anycast addresses, UDP 1812, and TCP
  49 for TACACS+.
- **The devices** get the anycast addresses as their RADIUS server (and
  TACACS+ server). Each server still needs a `<Client>` for each device,
  with the same secret (and TACACS+ key) on every server.

### Set up anycast on each server

**1. Install FRR** and the settings (the package installed the script and
its unit):

```bash
sudo apt install frr
cd /opt/radiator-yubikey
sudo install -m 0600 yubikey-anycast.example.conf /etc/radiator/anycast.conf
```

**2. Let Radiator listen on the anycast addresses** while they aren't on
`lo`:

```bash
printf 'net.ipv4.ip_nonlocal_bind = 1\nnet.ipv6.ip_nonlocal_bind = 1\n' \
    | sudo tee /etc/sysctl.d/60-radiator-anycast.conf
sudo sysctl -p /etc/sysctl.d/60-radiator-anycast.conf
```

**3. Radiator.** `radiator.example.conf` has the two `<Handler>` clauses
for the check's users, before the one for everyone else; copy them into an
older `radiator.conf`. (`radiator-groups.example.conf` has them, and a
third, for the check's TACACS+ login.) Then set `BindAddress` (commented
out in the example) to 127.0.0.1, the server's own addresses and the
anycast addresses. On west:

```apache
BindAddress     127.0.0.1, 203.0.113.33, ipv6:2001:db8:33::33, 192.0.2.153, ipv6:2001:db8:153::153
```

```bash
sudo systemctl restart radiator
ss -Hlun 'sport = :1812'
```

`ss` lists one socket for each of the five addresses (and so does
`ss -Hltn 'sport = :49'`, with TACACS+). Without `BindAddress`, Radiator
listens on all addresses, and its replies to requests sent to an anycast
address come from the server's own address.

**4. FRR.** Turn on its BGP and BFD daemons:

```bash
sudo sed -i 's/^bgpd=no/bgpd=yes/; s/^bfdd=no/bfdd=yes/' /etc/frr/daemons
sudoedit /etc/frr/frr.conf
```

`/etc/frr/frr.conf`, on west (on the others, change the name, the
`router-id` and the router's addresses):

```text
frr defaults traditional
hostname west
log syslog informational
!
ip prefix-list RADIUS-ANYCAST seq 10 permit 192.0.2.153/32
ipv6 prefix-list RADIUS-ANYCAST seq 10 permit 2001:db8:153::153/128
!
route-map RADIUS-ANYCAST permit 10
 match ip address prefix-list RADIUS-ANYCAST
exit
route-map RADIUS-ANYCAST permit 20
 match ipv6 address prefix-list RADIUS-ANYCAST
exit
route-map NOTHING deny 10
exit
!
router bgp 65053
 bgp router-id 203.0.113.33
 no bgp default ipv4-unicast
 neighbor 203.0.113.1 remote-as 64500
 neighbor 203.0.113.1 bfd
 neighbor 2001:db8:33::1 remote-as 64500
 neighbor 2001:db8:33::1 bfd
 !
 address-family ipv4 unicast
  network 192.0.2.153/32
  neighbor 203.0.113.1 activate
  neighbor 203.0.113.1 route-map NOTHING in
  neighbor 203.0.113.1 route-map RADIUS-ANYCAST out
 exit-address-family
 !
 address-family ipv6 unicast
  network 2001:db8:153::153/128
  neighbor 2001:db8:33::1 activate
  neighbor 2001:db8:33::1 route-map NOTHING in
  neighbor 2001:db8:33::1 route-map RADIUS-ANYCAST out
 exit-address-family
exit
```

- FRR advertises a `network` only while the server has a route for it: here,
  while the address is on `lo`. (That is FRR's `bgp network import-check`,
  on by default.)
- The server sends its router the two anycast routes and nothing else
  (`RADIUS-ANYCAST out`), and takes none from it (`NOTHING in`). FRR ignores
  an eBGP neighbor without these route maps.
- One session per address family (`no bgp default ipv4-unicast`): IPv4 routes
  over the IPv4 session, IPv6 routes over the IPv6 one.

```bash
sudo chown frr:frr /etc/frr/frr.conf
sudo chmod 0640 /etc/frr/frr.conf
sudo systemctl restart frr
sudo vtysh -c 'show bgp summary' -c 'show bfd peers brief'
```

Both sessions should be up (a time under `Up/Down`) and both BFD peers
`up`, with 0 routes sent (`PfxSnt`) until the check runs.

**5. The check.** Put the anycast addresses and the secret of
`<Client 127.0.0.1>` in `/etc/radiator/anycast.conf`
(`sudoedit /etc/radiator/anycast.conf`), and with TACACS+, its
`TACACSPLUSKey` as `TACACS_KEY`. Then give the check its key, in the
database, as the admin (with the `PGHOST` and `~/.pgpass` from
[Set up the three servers](#set-up-the-three-servers), step 7):

```bash
sudo ./yubikey-anycast.sh enroll | ./yubikey-db.sh -b pg import --replace -
```

`enroll` makes a key, a PIN and the user `anycast-west`, keeps them in
`/var/lib/yubikey-anycast/key` (mode `0600`), and prints them as one CSV
line for `import`, through the pipe, never on a command line.

With TACACS+, also give the check its service account, in a group that may
log in to the server itself (device group `localhost`). The group and its
access are made once, on the first server:

```bash
sudo ./yubikey-anycast.sh enroll-tacacs | ./yubikey-db.sh -b pg service add "svc.anycast-$(hostname -s)" -l 'anycast check'
./yubikey-db.sh -b pg group add anycast-check -l 'yubikey-anycast.sh over TACACS+'   # first server only
./yubikey-db.sh -b pg access set anycast-check localhost 1                           # first server only
./yubikey-db.sh -b pg member add anycast-check "svc.anycast-$(hostname -s)"
```

`enroll-tacacs` makes a password of 32 letters and digits for
`svc.anycast-west`, keeps it in `/var/lib/yubikey-anycast/tacacs` (mode
`0600`), and prints it for `service add`, through the pipe. Then try the
check, and start it:

```bash
sudo ./yubikey-anycast.sh check
sudo systemctl enable --now yubikey-anycast
```

`check` prints `ACCEPT in 148 ms` (at West); with TACACS+, it adds
`; TACACS+ PASS` and that login's time. About 10 s after the start, the
addresses are on `lo`, and the router has the routes:

```text
$ sudo ./yubikey-anycast.sh status
advertised since 2026-10-13 12:26:43 UTC
last check: ACCEPT in 127 ms, 1 s ago
on lo: 192.0.2.153 2001:db8:153::153
OTPs left: 8386814 (485 days at one check every 5 s)
key: next renewal on 2027-10-13
```

On the server, `sudo vtysh -c 'show bgp summary'` now shows 1 route sent
(`PfxSnt`) on each session.

### The routers

Each site's router needs:

- **A BGP session with its server over IPv4 and over IPv6**, with BFD, in
  the server's AS (`65053`).
- **A filter:** accept only `192.0.2.153/32` and `2001:db8:153::153/128` from
  the server, at most one route per session, and send it nothing (it would
  ignore anything anyway).
- **The anycast routes passed on to the other sites' routers**, like your
  other routes, so that each router has all three servers' routes and
  prefers its own: a route from a router's own eBGP neighbor already wins
  over the same route learned from another router; or set a local
  preference.
- **No default route for the anycast addresses:** when no server advertises
  them, a static route with a high distance can reject them, rather than
  send them to the internet.

In the test, one FRR router stands in for West's and peers with all three
servers. For west, its configuration is:

```text
ip prefix-list RADIUS-ANYCAST seq 10 permit 192.0.2.153/32
ipv6 prefix-list RADIUS-ANYCAST seq 10 permit 2001:db8:153::153/128
!
ip route 192.0.2.153/32 reject 250
ipv6 route 2001:db8:153::153/128 reject 250
!
route-map FROM-WEST permit 10
 match ip address prefix-list RADIUS-ANYCAST
 set local-preference 300
exit
route-map FROM-WEST permit 20
 match ipv6 address prefix-list RADIUS-ANYCAST
 set local-preference 300
exit
route-map NOTHING deny 10
exit
!
router bgp 64500
 no bgp default ipv4-unicast
 neighbor 203.0.113.33 remote-as 65053
 neighbor 203.0.113.33 bfd
 neighbor 2001:db8:33::33 remote-as 65053
 neighbor 2001:db8:33::33 bfd
 address-family ipv4 unicast
  neighbor 203.0.113.33 activate
  neighbor 203.0.113.33 route-map FROM-WEST in
  neighbor 203.0.113.33 route-map NOTHING out
  neighbor 203.0.113.33 maximum-prefix 1
 exit-address-family
 address-family ipv6 unicast
  neighbor 2001:db8:33::33 activate
  neighbor 2001:db8:33::33 route-map FROM-WEST in
  neighbor 2001:db8:33::33 route-map NOTHING out
  neighbor 2001:db8:33::33 maximum-prefix 1
 exit-address-family
exit
```

East1's and East2's servers have the same lines, with local preferences 200
and 100.

### Run anycast

- **See what a server advertises:** `sudo ./yubikey-anycast.sh status` (it
  exits 0 only while the addresses are on `lo`, for monitoring), and
  `journalctl -u yubikey-anycast`, which logs each change and each new kind
  of check result:

  ```text
  started: anycast-west logs in every 5 s; 192.0.2.153 2001:db8:153::153 on lo after 2 good checks, off after 3 failed; 8388095 OTPs left (485 days); key made 2026-10-13, next renewal on 2027-10-13
  check: ACCEPT in 580 ms
  advertising 192.0.2.153 2001:db8:153::153: 2 good checks
  check: NO REPLY: Connection refused
  withdrawing 192.0.2.153 2001:db8:153::153: 3 failed checks
  ```

  (The first login of each of Radiator's processes at West takes about
  0.5 s, while it connects to the primary. Radiator was stopped before the
  fourth line.) With TACACS+, each `check:` line also has the result of
  the TACACS+ login, for example
  `check: ACCEPT in 31 ms; TACACS+ FAIL in 12 ms: No such user` (see
  [Troubleshooting](#troubleshooting)).

  On a router, `show bgp ipv4 unicast 192.0.2.153/32` lists the servers
  that advertise it.
- **Before maintenance on a server, shut its BGP down:**
  `sudo ./yubikey-anycast.sh maintenance on`. FRR closes each BGP session
  with a Cease notice (Administrative Shutdown), and the router withdraws
  the server's routes: its site's devices move to another site at once.
  Radiator and the check go on, so `check` and `status` still work on the
  server. The line ` bgp shutdown` goes in `/etc/frr/frr.conf`, right
  after `router bgp`, so a restart of FRR or a reboot keeps it; nothing
  else in the file changes. `sudo ./yubikey-anycast.sh maintenance off`
  opens BGP again. `maintenance status` prints `off`, or `on:` and why,
  with since when:

  ```text
  on: this server since 2026-12-21 10:15:02 UTC
  ```

  Stopping the check (`sudo systemctl stop yubikey-anycast`) also
  withdraws the server at once, and a reboot does that by itself: the
  check stops before Radiator and FRR do. The server is back two good
  checks after the check starts again. `systemctl restart yubikey-anycast`
  does not withdraw the server while Radiator works: to withdraw it, stop
  the check.
- **Maintenance on all three servers at once** needs the cluster's etcd
  in `/etc/radiator/anycast.conf`: `ETCD_ENDPOINTS` (this server's member,
  `https://192.0.2.31:2379` on east1) and the TLS files, as in
  `yubikey-anycast.example.conf`. Then
  `sudo ./yubikey-anycast.sh maintenance on --cluster`, on any server, sets
  the key `/radiator-yubikey/maintenance` in etcd. Each server's running
  check reads it about every 30 s and shuts its BGP down. No server then
  advertises the anycast addresses, and devices get no answer.
  `maintenance off --cluster` opens them again, except on a server whose
  own maintenance is on. A change needs two of the three etcd members.
  While its etcd doesn't answer, a server keeps what it last read.
- **Use these commands, not `bgp shutdown` in vtysh:** the running check
  keeps BGP as the two flags say. About every 30 s it checks FRR, and
  opens BGP that was shut down by hand. `neighbor ADDRESS shutdown`, for
  one router, stays as it is. The check's unit, `yubikey-anycast.service`,
  lets it run `vtysh` and change `/etc/frr/frr.conf`.
- **The check renews its key by itself,** 365 days after the key was made
  (`RENEW_DAYS` in `/etc/radiator/anycast.conf`), or sooner if only 30 days
  of OTPs are left, after a good check. The log says so:

  ```text
  renewing the key (made 2026-10-16)
  renewed the key of anycast-west (public ID vvcbdefhijkl): a new private ID and AES key; next renewal on 2028-10-15
  ```

  `status` ends with the date of the next renewal
  (`key: next renewal on 2027-10-16`). To renew the key now, stop the
  check, run `sudo ./yubikey-anycast.sh renew`, and start it.
- **Renewing needs PostgreSQL:** the function `anycast_renew`, which
  `yubikey-db.sh -b pg init` adds; `psql`; and Radiator's login, with its
  password on the `DBAuth` line, as in the three-site setup. The check
  reads it from `yubikey-cluster.conf`, or from `yubikey.conf` without
  partition mode. If a renewal fails, the check tries again an hour later,
  or after 6 times `INTERVAL` (30 s by default) if its logins with the old
  key fail (the database may have the new one). Without these (SQLite, or
  a database from before 1.10.0 that `init` hasn't updated), replace the
  key by hand: stop the check, run the `enroll` and `check` lines of step 5
  again, and start it.
  `enroll` keeps the public ID, so `import --replace` replaces the old key.
- **With partition mode,** a renewal waits while the server is in partition
  mode. After a renewal, `yubikey-partition.sh` sees the new key file at
  its next check (`INTERVAL`, 5 s by default) and updates the copy. A
  standby can get the key a little later, so the script updates the copy at
  each check until it has the key. Its log then says
  `copy: has the anycast check's new key`. After 12 updates without the
  key, the script logs that once and goes back to an update every `SYNC`
  seconds (300 by default). If nobody has loaded a key that `enroll` made,
  load it, then run `sudo ./yubikey-partition.sh sync`. A server that
  enters partition mode before its copy has the key withdraws, as its
  check's logins fail, until a later update brings the key to the copy or
  the server leaves partition mode.
- **Taking a server away for good:**
  `sudo systemctl disable --now yubikey-anycast`, then remove its check's
  user: `./yubikey-db.sh -b pg delete anycast-west`, and with TACACS+, its
  service account: `./yubikey-db.sh -b pg service delete svc.anycast-west`.

## Groups and TACACS+

With `radiator-groups.example.conf` instead of `radiator.example.conf`,
Radiator also takes logins over **TACACS+** (TCP port 49), and checks every
login, RADIUS or TACACS+, against **groups** in the same database: which
accounts may log in to which devices, at which TACACS+ privilege level, with
which commands, and with which RADIUS reply attributes. It also takes
**service accounts**: accounts that log in with a password instead of a
YubiKey, for scripts and tools, named `svc.NAME`.

### How groups work

- A **device group** is the `Identifier` of the devices' `<Client>`
  clauses in Radiator, for example `core` for the core switches. Several
  devices or subnets can share one. A `<Client DEFAULT>` clause takes every
  device that isn't listed, in a device group of its own.
- A **group** holds accounts: YubiKey users and service accounts.
- **Access** lets a group log in to the devices of a device group (or to
  every device, `*`) with a **role**, such as `admin` or `read-only`. The
  role gives each type of device what it needs, over TACACS+ and RADIUS
  (see [Roles and platforms](#roles-and-platforms)). In place of a role, you
  can give a TACACS+ privilege level from 0 to 15 and the RADIUS reply
  attributes yourself. Either can have TACACS+ command rules.
- At each login, after the YubiKey or password check, Radiator looks for
  the most privileged of the account's groups that may use the device's
  group (a named device group before `*`). If there is none, the login is
  rejected. On a tie, the group whose name comes first in byte order wins
  (`Ops` before `admin`). An account counts only while it can log in: it
  has an active YubiKey, or it is an active service account.
- Over TACACS+, the device then asks Radiator to authorize the session
  (exec), and, if it is set up to, each command. Radiator answers with the
  group's privilege level and command rules. Each of these requests asks
  the database again, so a change applies within 2 seconds, even to
  sessions already open: taking a group's access away, or disabling an
  account, stops its commands.
- Command rules are tried in order, and the first that matches decides. A
  command no rule matches is denied. With no rules, the role's own rule
  applies, or without a role, every command is allowed.
- `enable` on a device is a second login, which takes a new OTP. With the
  privilege level from the group, users don't need it.
- The groups are in the database: a change applies on every server at
  once, with no Radiator restart. The devices are in Radiator's
  configuration: adding one takes `sudo systemctl restart radiator`, which
  also closes the TACACS+ connections that are open (devices open new ones).

Radiator's TACACS+ has no TLS. Its packets are protected only by the
device's key (RFC 8907's MD5-based obfuscation): give each device a long
random key, and keep TACACS+ on your management network.

### What devices see

| Situation | TACACS+ | RADIUS |
|---|---|---|
| Login, and a group may use the device | Pass; the session gets the group's privilege level | `Access-Accept`, with the group's reply attributes |
| Login, and none of the account's groups may use the device | Fail | `Access-Reject` |
| A command the rules deny | Authorization fails | |
| A command, after the account was disabled or its group's access taken away | Authorization fails (within 2 s) | |
| A database server restarts, or the primary changes in a planned switchover | The login waits while Radiator tries again every 0.5 s, for up to 5 s, then passes | The same |
| No database server takes a connection for more than 5 s (PostgreSQL stopped, or no server answers) | Refused at first (by each of Radiator's processes, for up to a second), then no answer (an error), so the device may try another server. When the servers refuse connections, the first refusal comes after 5 s. Nothing is allowed. | As for any login (see [What users see during a failover](#what-users-see-during-a-failover)) |

### Set up groups and TACACS+

These steps were run as written by `tests/radiator/groups.sh` (see
[The automated test](#the-automated-test)), for SQLite and PostgreSQL. Add
`-b pg` to every `yubikey-db.sh` command for PostgreSQL. From the package's
folder:

```bash
cd /opt/radiator-yubikey
```

1. Bring the database up to date. `init` is safe to re-run, and says what it
   adds:

   ```bash
   sudo ./yubikey-db.sh init         # SQLite
   ./yubikey-db.sh -b pg init        # PostgreSQL, as a member of yubikey_admin
   ```

2. Install the dictionary and the configuration, in place of
   `radiator.example.conf`, and make the folder for the devices:

   ```bash
   sudo install -m 0644 dictionary.yubikey /etc/radiator/dictionary.yubikey
   sudo touch /etc/radiator/dictionary.local
   sudo install -m 0644 yubikey-record.pl /etc/radiator/yubikey-record.pl
   sudo install -d -m 2750 -o radiator -g adm /var/log/radiator/records
   sudo install -m 0640 -o root -g radiator radiator-groups.example.conf /etc/radiator/radiator.conf
   sudo install -d -m 0750 -o root -g radiator /etc/radiator/clients.d
   sudoedit /etc/radiator/radiator.conf
   ```

   In the editor, change the `Secret` and `TACACSPLUSKey` of
   `<Client 127.0.0.1>`, and set `BindAddress` as for
   [anycast](#set-up-anycast-on-each-server) if you use it (step 5 there
   lets the anycast check log in over TACACS+ too).

   `dictionary.local` is yours, for a
   [platform of your own](#a-platform-of-your-own). It can stay empty. Without
   the file, Radiator starts, and logs
   `Could not open RADIUS dictionary file`.

3. Write the clauses again, as in
   [Install the configuration](#install-the-configuration): `config` now
   also writes `ServiceAccounts` and `GroupAccess`.

   ```bash
   ./yubikey-db.sh config | sudo tee /etc/radiator/conf.d/yubikey.conf >/dev/null          # SQLite
   ./yubikey-db.sh -b pg config | sudo tee /etc/radiator/conf.d/yubikey.conf >/dev/null    # PostgreSQL
   ```

4. Put the devices in files in `/etc/radiator/clients.d` (mode `0640`,
   owner `root:radiator`, since they hold the secrets and keys), one
   `<Client>` per device or subnet, for example
   `sudoedit /etc/radiator/clients.d/core.conf`:

   ```apache
   <Client 192.0.2.10>
       Identifier     core
       Secret         a-long-random-secret-for-radius
       TACACSPLUSKey  another-long-random-key-for-tacacs
       NasType        ios
   </Client>
   <Client 198.51.100.0/24>
       Identifier     access
       Secret         a-long-random-secret-for-radius
       TACACSPLUSKey  another-long-random-key-for-tacacs
   </Client>
   ```

   `openssl rand -base64 32` makes a good secret or key. `NasType` is the
   device's [platform](#roles-and-platforms). It is optional.

5. Make the groups, put accounts in them, and give them access:

   ```bash
   sudo ./yubikey-db.sh group add netadmins -l 'network team'
   sudo ./yubikey-db.sh member add netadmins alice carol
   sudo ./yubikey-db.sh access set netadmins core admin
   sudo ./yubikey-db.sh access set netadmins access admin
   sudo ./yubikey-db.sh group add helpdesk
   sudo ./yubikey-db.sh member add helpdesk bob
   sudo ./yubikey-db.sh access set helpdesk access read-only
   ```

   Helpdesk may now only run `show` commands on the access switches, and
   log in nowhere else. Check what an account gets on a device group, here on
   an IOS device in it:

   ```bash
   sudo ./yubikey-db.sh access check bob access ios
   ```

   ```text
   bob may log in to ios devices in access, as a member of helpdesk (access to access), with the role read-only, at privilege level 1
   TACACS+ rules, the first that matches decides:
     permit service=shell cmd[*=] {priv-lvl=1 shell:roles*network-operator}
     permit service=PaloAlto {PaloAlto-Admin-Role=superreader}
     permit service=wti {priv-lvl=1}
     permit service=shell cmd=show
   RADIUS reply: cisco-avpair="shell:priv-lvl=1"
   ```

   The rules before the last are for the login itself, one for each type of
   device. A device asks only for its own.

6. Check the configuration and restart Radiator, as in
   [Check and start](#check-and-start), and allow TCP port 49 from the
   devices in the firewall, as well as RADIUS.

7. Test from the server: the RADIUS login with `radpwtst` as in
   [Check the whole path](#check-the-whole-path-radpwtst), and a TACACS+
   login with Radiator's own client, with the key of `<Client 127.0.0.1>`
   (the server itself is device group `localhost`, so give a test group
   access to it first):

   ```bash
   sudo ./yubikey-db.sh access set netadmins localhost 1
   read -rsp 'PIN:OTP: ' pw; echo
   perl /opt/radiator/radiator/goodies/tacacsplustest -s 127.0.0.1 -key local-test-key \
       -user alice -password "$pw" -noacct -notrace; echo $?
   sudo ./yubikey-db.sh access delete netadmins localhost
   ```

   Type alice's PIN, a colon, and touch her YubiKey. `tacacsplustest`
   prints `OK` for the login and `OK` for its authorization (of
   `telnet host1`, which a group with no rules may run), and exits with 0.

### Roles and platforms

A **role** is what a group may do on every type of device. Two are there from
the start, and you can add your own:

| Role | Privilege level | Commands over TACACS+ |
|---|---|---|
| `admin` | 15 | Every command |
| `read-only` | 1 | `show` |

A **platform** is a type of device. Each one needs something else for the same
role, and Radiator sends it:

| Platform | Devices | The role is | RADIUS attributes for `admin` |
|---|---|---|---|
| `ios` | Cisco IOS, IOS XE, Catalyst 9800 | The level | `cisco-avpair="shell:priv-lvl=15"` |
| `nxos` | Cisco Nexus | `network-admin` | `cisco-avpair="shell:roles=\"network-admin\""` |
| `asa` | Cisco ASA | The level | `Service-Type=Administrative-User`, `Cisco-VPN-Privilege-Level=15` |
| `junos` | Juniper Junos | An account on the device | `Juniper-Local-User-Name` |
| `aoscx` | HPE Aruba AOS-CX | `administrators` | `Aruba-Admin-Role=administrators` |
| `panos` | Palo Alto PAN-OS | `superuser` | `PaloAlto-Admin-Role=superuser` |
| `infoblox` | Infoblox NIOS | An admin group | `Infoblox-Group-Info` |
| `wti` | WTI console servers and power units | The level | `WTI-Super=3` |
| `linux` | Linux, with pam_radius | | None: the host decides what a user may do |

**Names.** Junos and Infoblox take the name of an account or a group that you
made on the device, so the tool can't know it. Give it once for each role:

```bash
sudo ./yubikey-db.sh role name admin junos NET-ADMIN
sudo ./yubikey-db.sh role name admin infoblox netadmins
sudo ./yubikey-db.sh role list
```

Until then, those devices refuse the role. Change the names for Nexus, AOS-CX
and PAN-OS in the same way, for example to a role that you made yourself.

**A role of your own** has a level and, if you want, a command rule (see
[Command rules](#command-rules)). Then give it its names:

```bash
sudo ./yubikey-db.sh role set noc 7 -c 'permit service=shell cmd=(show|ping|traceroute)' -l 'night shift'
sudo ./yubikey-db.sh role name noc nxos network-operator
```

On a WTI unit, levels 0 to 4 are View Only, 5 to 9 User, 10 to 14 SuperUser
and 15 Administrator. On an ASA over RADIUS, every level but 15 has limited
access (`NAS-Prompt-User`).

**Do you need to give the platform?** Over TACACS+, no: a request shows what
the device is, so every type gets the right answer. Over RADIUS, it does not.
So a device gets:

- **with a platform** (`NasType` in its `<Client>`, or `platform` in
  `site.toml`), only the attributes for its own type;
- **without one,** the attributes of every type at once, each with its
  vendor's number. A device should ignore those of other vendors.

`platform list` shows what a device with no platform gets, one line for each
type. Turn a line off if it causes trouble, or on:

```bash
sudo ./yubikey-db.sh platform list
sudo ./yubikey-db.sh platform off aoscx
sudo ./yubikey-db.sh platform on asa
```

```text
platform  send  the role admin
--------  ----  -------------------------------------------------------------
aoscx     on    Aruba-Admin-Role="administrators"
asa       off   Service-Type=Administrative-User,Cisco-VPN-Privilege-Level=15
infoblox  on    Infoblox-Group-Info="netadmins"
ios       on    cisco-avpair="shell:priv-lvl=15"
junos     on    Juniper-Local-User-Name="NET-ADMIN"
nxos      on    cisco-avpair="shell:roles*\"network-admin\""
panos     on    PaloAlto-Admin-Role="superuser"
wti       on    WTI-Super=3
```

- A change works from the next login, for every device with no platform. A
  device with a platform still gets its own attributes.
- **`asa` is off at the start.** Its `Service-Type` belongs to no vendor, and a
  device that doesn't support the value must refuse the login (RFC 2865). An
  ASA that uses RADIUS needs the platform `asa`, or this line on.
- In the line for Nexus, the `*` makes the role optional: IOS reads the same
  attribute, and would refuse a role that it must understand.

**A type of device that isn't in the table** has four ways:

1. Give it the platform that fits, such as `ios` if it takes Cisco's privilege
   level, or `linux` for no attributes at all.
2. Turn off the line that it doesn't like.
3. Add a [platform of your own](#a-platform-of-your-own). Every role then works
   on it.
4. Give it a device group of its own, and a level with exact attributes:
   `access set netadmins modelx 15 -r 'Vendor-Attribute="value"'`. Radiator
   sends only attributes that are in its dictionary.

An access keeps its level when you don't give it a role, and works as before.
`access set` changes one into the other. Command rules that the access has
stay, and then replace the role's rule.

### A platform of your own

Add a platform for a brand that the tool doesn't know. Say what its devices get for a role: RADIUS attributes, a TACACS+ rule, or
both. Every role and every group can then use it.

The examples use a made-up brand, Acme, with the vendor number 32473.

**1. Find two facts in the brand's manual.**

- **Over RADIUS:** the attribute that carries the user's role, and the vendor's number.
- **Over TACACS+:** the service that the device asks for, and the attribute that carries the role.

**2. Tell Radiator's dictionary about the attribute,** if it doesn't know it. Look for its name:

```bash
grep -i acme /opt/radiator/radiator/dictionary
```

Nothing found? Add two lines to `/etc/radiator/dictionary.local`, on each Radiator server, and restart Radiator. In a turn-key
setup, `site.toml` has these lines (see [Change a turn-key setup](#change-a-turn-key-setup)).

```text
VENDOR      Acme   32473
VENDORATTR  32473  Acme-Admin-Role  1  string
```

- Use `VENDORATTR` for a vendor's attribute. An `ATTRIBUTE` line with a number below 192 replaces a standard attribute. With
  number 1, the user's name, Radiator refused every login.
- Without these lines, Radiator leaves the attribute out of its reply. The login still passes, and the device gets no role.
  Radiator's log then has `No such attribute Acme-Admin-Role`.

**3. Add the platform,** and give it the brand's name for each role:

```bash
sudo ./yubikey-db.sh platform add acme -r 'Acme-Admin-Role="<role>"' -t 'permit service=acme {role=<role> level=<level>}'
sudo ./yubikey-db.sh role name admin acme superuser
sudo ./yubikey-db.sh role name read-only acme viewer
```

```text
Added platform acme
Radiator leaves out an attribute that its dictionary doesn't have: add it to /etc/radiator/dictionary.local, and restart Radiator
It refuses these roles until they have a name on it ('yubikey-db.sh role name ROLE acme NAME'): admin, read-only
The role admin is superuser on acme
The role read-only is viewer on acme
```

The texts have two marks:

- `<role>` is the brand's name for the role. A name can also be a number, for a brand with a scale of its own. With `<role>` in
  either text, the platform refuses a role that has no name there, over RADIUS and over TACACS+.
- `<level>` is the role's privilege level, 0 to 15. A platform with `<level>` only needs no names.

**4. Give the device its platform:** `NasType acme` in its `<Client>`, or `platform = "acme"` in `site.toml`. Restart Radiator.

**5. Check it:**

```bash
sudo ./yubikey-db.sh access check svc.backup core acme
```

```text
svc.backup may log in to acme devices in core, as a member of netadmins (access to core), with the role admin, at privilege level 15
TACACS+ rules, the first that matches decides:
  permit service=shell cmd[*=] {priv-lvl=15 shell:roles*network-admin}
  permit service=acme {role=superuser level=15}
  permit service=junos-exec {local-user-name=NET-ADMIN}
  permit service=PaloAlto {PaloAlto-Admin-Role=superuser}
  permit service=infoblox {infoblox-admin-group=netadmins}
  permit service=wti {priv-lvl=15}
  permit service=shell
RADIUS reply: Acme-Admin-Role="superuser"
```

**What the RADIUS reply can have.** `NAME=VALUE` or `NAME="VALUE"`, with commas between them.

- In quotes, write `\"` for a quote.
- Write `%%` for a percent sign. Radiator puts other text in place of `%u` and the like: `%u` is the username.
- A value has at most 247 bytes, the limit for a vendor's attribute. `<role>` counts as 64 and `<level>` as 2. Radiator sends no answer
  at all for a longer one.
- Only ASCII characters are allowed, and no backslash before three digits: Radiator reads `\101` as one character, `A`.
- `Exec-Program` is refused, here and in `access set -r`. Radiator would run its value as a command on the server.

**What the TACACS+ rule can have.** One service, by its plain name, and what the device gets for it:
`permit service=NAME {ATTRIBUTE=VALUE ...}`.

- Put `*` in place of `=` for an optional attribute. The device gets it only when it asks for it.
- The rule can't have a double quote, a backslash or a percent sign, and only ASCII characters are allowed.
- One `ATTRIBUTE=VALUE` has at most 255 bytes, TACACS+'s limit. `<role>` counts as 64 and `<level>` as 2.
- It can't name a service of a built-in platform (`shell`, `junos-exec`, `PaloAlto`, `infoblox`, `wti`), or a service of another
  platform of yours. The first rule that matches a request decides. So a rule for `shell` would give a read-only role every command.
- The rule answers every request for that service. If the brand asks for each command under its own service, use a device group of
  its own with [command rules](#command-rules), and an access with a privilege level.

**Devices with no platform** get the RADIUS attributes of your platform too, whatever their brand, after those of the built-in ones.
So write `<level>`, not a fixed level: `cisco-avpair="shell:priv-lvl=15"` would go to a read-only role on a Cisco device too. Or turn
the platform off: `platform off acme` stops it. Only a reply with `Service-Type` starts off, as `asa` does: another brand may refuse
the login for it. `platform list` shows your platforms with the others. One with a TACACS+ rule only has no line to turn off.

**Change or delete it.** `--update` changes only what you give, and the names stay. A login after the change gets the new texts,
with no restart.

```bash
sudo ./yubikey-db.sh platform add --update acme -t 'permit service=acme {role=<role>}'
sudo ./yubikey-db.sh platform delete acme
```

`platform delete` removes the roles' names on it too. Then take `NasType acme` out of each `<Client>`. Until you do, those devices
get what a device with no platform gets.

If a later release brings a built-in platform with the same name, yours stays in use. Delete yours to use the built-in one.

**On several servers, use a platform of your own only once all of them run 2.4.0.** In partition mode, an older server doesn't know it.

### Service accounts

A service account logs in with a password, at least 12 characters, stored
as a `{crypt}` SHA-512 hash like the PINs. Its name is `svc.` followed by
letters, digits and `. _ @ + -`, which is how Radiator tells it from a
YubiKey user. Like any account, it may log in only where its groups allow.

```bash
sudo ./yubikey-db.sh service add svc.backup -l 'nightly config backup'   # asks for the password twice
sudo ./yubikey-db.sh service add svc.monitor --generate                  # makes one, and shows it once
sudo ./yubikey-db.sh group add backup
sudo ./yubikey-db.sh member add backup svc.backup
sudo ./yubikey-db.sh access set backup core 15
sudo ./yubikey-db.sh rule add backup core 'permit service=shell cmd=show cmd-arg=running-config'
sudo ./yubikey-db.sh rule add backup core 'permit service=shell cmd=copy'
```

| Task | Command |
|---|---|
| List service accounts (no passwords) | `sudo ./yubikey-db.sh service list` |
| Change a password | `sudo ./yubikey-db.sh service password svc.backup` (or `--generate`) |
| Suspend one, or turn it back on | `sudo ./yubikey-db.sh service disable svc.backup`, `service enable svc.backup` |
| Remove one (and take it out of its groups) | `sudo ./yubikey-db.sh service delete svc.backup` |

Without a terminal, `service add` and `service password` read the password
from the first line of standard input.

### Command rules

A rule is `permit`, `permitreplace` or `deny`, then one pattern for each
argument of the TACACS+ request, in order, as Radiator's `AuthorizeGroup`
takes them. Each pattern is a Perl regular expression that must match the
whole argument. A device asks about `show running-config` as
`service=shell cmd=show cmd-arg=running-config cmd-arg=<cr>`; a rule with
fewer patterns than the request has arguments ignores the rest.

| Rule | Allows or denies |
|---|---|
| `permit service=shell cmd=show` | Every `show` command |
| `permit service=shell cmd=show cmd-arg=running-config` | Only `show running-config` |
| `deny service=shell cmd=reload` | `reload` |
| `permit service=shell` | Every command |
| `permit service=shell cmd=(show\|ping)` | `show` and `ping` |
| `deny .*` | Everything |

```bash
sudo ./yubikey-db.sh rule add netadmins core 'deny service=shell cmd=reload'
sudo ./yubikey-db.sh rule add netadmins core 'permit service=shell'
sudo ./yubikey-db.sh rule list netadmins core
sudo ./yubikey-db.sh rule delete netadmins core 10
sudo ./yubikey-db.sh rule add netadmins core 'permit service=shell cmd=show' --seq 5   # before the first
```

Rules are numbered 10, 20, 30 and so on; `--seq` puts one in between. Once
a group has rules on a device group, a command none of them matches is
denied, so the netadmins example above ends with `permit service=shell`. A
rule may not contain a double quote, or an octal escape such as `\101`, and
may not end with a backslash: Radiator would read on into the next rule.

| Task | Command |
|---|---|
| List groups, members and access | `sudo ./yubikey-db.sh group list` |
| List the access of every group | `sudo ./yubikey-db.sh access list` |
| Change a role | `sudo ./yubikey-db.sh access set helpdesk access admin` |
| Use a privilege level, with no role | `sudo ./yubikey-db.sh access set helpdesk access 5` |
| Change or remove its RADIUS reply attributes | `access set helpdesk access 5 -r 'Service-Type=Login-User'`, or `-r ''` |
| Take a group's access away (and its rules) | `sudo ./yubikey-db.sh access delete helpdesk access` |
| Take an account out of a group | `sudo ./yubikey-db.sh member delete helpdesk bob` |
| Delete a group (with its members, access and rules) | `sudo ./yubikey-db.sh group delete helpdesk` |

With [partition mode](#partition-mode), the copy on each server also holds
the service accounts, groups and roles; the next sync (`SYNC` seconds) brings a
change to it. A copy made by an older version gets their tables at the next
sync, if `yubikey-db.sh` is next to `yubikey-partition.sh` (as in the
package).

### Accounting

Radiator records what the devices report in `tacacs.log` and `radius.log`: see
[Records](#records).

### Settings for each type of device

**No real device has been tested yet.** The lab sends Radiator the requests
of Junos, PAN-OS, Infoblox, IOS and NX-OS, and checks the answers. The
devices' own settings below come from the vendors' documents, read in
January 2027. Try them on one device first, and keep a second session open
on it.

For every type:

- **Use PAP,** or ASCII over TACACS+. Radiator can't check an OTP or a
  service account with CHAP or MS-CHAP: every login fails. PAN-OS and
  Infoblox start with CHAP.
- **Set the timeout to 10 s.** Radiator can hold a login for about 6 s while
  the database's primary moves. A device that gives up too early may send
  the same OTP again, and an OTP works only once.
- **Keep a local account on each device,** for when no server answers.
- **Try each web interface.** A page that logs in a second time with the
  password it kept fails, because the OTP is used. The vendors' documents
  don't say which pages do.

In the examples, `192.0.2.153` is the RADIUS and TACACS+ server, and `KEY`
the device's key or secret. On the server, a [role](#roles-and-platforms) is
all that each type needs. The devices can be in one device group:

```bash
sudo ./yubikey-db.sh access set netadmins core admin
sudo ./yubikey-db.sh access set helpdesk core read-only
```

Over TACACS+, IOS, Nexus, the ASA and AOS-CX can ask Radiator about each
command. Over RADIUS no device can: the role then gives only the level or the
device's own role.

#### Cisco IOS, IOS XE and Catalyst 9800

TACACS+ is the better choice here: Radiator checks each command. IOS uses the
old RADIUS ports, 1645 and 1646, until you set 1812 and 1813.

```text
aaa new-model
tacacs server YUBI1
 address ipv4 192.0.2.153
 key KEY
 timeout 10
aaa group server tacacs+ YUBI
 server name YUBI1
aaa authentication login default group YUBI local
aaa authorization exec default group YUBI local if-authenticated
aaa authorization config-commands
aaa authorization commands 1 default group YUBI local if-authenticated
aaa authorization commands 15 default group YUBI local if-authenticated
aaa accounting exec default start-stop group YUBI
aaa accounting commands 1 default start-stop group YUBI
aaa accounting commands 15 default start-stop group YUBI
```

For the web interface of a Catalyst 9800, add these lines, then restart its
HTTP services:

```text
ip http authentication aaa login-authentication default
ip http authentication aaa exec-authorization default
```

There, levels 1 to 14 see only the Monitor tab. Level 15 can do everything,
and the command rules don't limit it.

#### Cisco Nexus (NX-OS)

A Nexus takes roles, not privilege levels. Without a role, the user gets
`network-operator`, which is read-only.

```text
feature tacacs+
tacacs-server host 192.0.2.153 key KEY timeout 10
aaa group server tacacs+ YUBI
  server 192.0.2.153
  use-vrf management
aaa authentication login default group YUBI
aaa accounting default group YUBI
```

To check each command too, add `aaa authorization commands default group YUBI
local` and the same line with `config-commands`. The switch then ignores its
own roles, for every user, so test it first.

Cisco's documents don't agree on one-time passwords over TACACS+. If logins
fail, use RADIUS:

```text
radius-server host 192.0.2.153 key KEY
radius-server host 192.0.2.153 timeout 10
aaa group server radius YUBI
  server 192.0.2.153
  use-vrf management
aaa authentication login default group YUBI
```

The switch uses its local accounts by itself when no server answers. A local
account with the same name as the user overrides the role from the server.

#### Cisco ASA

```text
aaa-server YUBI protocol tacacs+
aaa-server YUBI (inside) host 192.0.2.153
 key KEY
 timeout 10
aaa authentication ssh console YUBI LOCAL
aaa authentication http console YUBI LOCAL
aaa authorization exec authentication-server auto-enable
aaa accounting ssh console YUBI
aaa accounting command YUBI
```

- To check each command too, log in through TACACS+ first, then add
  `aaa authorization command YUBI LOCAL`. Save the configuration only after
  a test.
- The ASA doesn't record `show` commands.
- **Prefer TACACS+ to RADIUS.** From ASA 9.19.1, SSH with RADIUS and an OTP
  can fail (Cisco bug CSCwt57790). Cisco describes it for logins with a
  challenge, which these don't have. Over RADIUS, the ASA needs the platform
  `asa`, and the ports 1812 and 1813.
- ASDM makes two connections, and takes an OTP only in single, routed mode.
  Test it before you count on it.

#### Juniper Junos

The user gets the rights of an account on the device, a template. Give each
role the name of one:

```bash
sudo ./yubikey-db.sh role name admin junos NET-ADMIN
sudo ./yubikey-db.sh role name read-only junos NET-VIEW
```

```text
set system tacplus-server 192.0.2.153 secret KEY
set system tacplus-server 192.0.2.153 timeout 10
set system authentication-order tacplus
set system login user NET-ADMIN class super-user
set system login user NET-VIEW class read-only
set system accounting events [ login change-log interactive-commands ]
set system accounting destination tacplus
```

- Junos asks for the user's rights once, at login, and not for each command:
  the class of the template limits the commands.
- With `authentication-order tacplus` alone, local passwords work only when no
  server answers. With `[ tacplus password ]`, they also work after Radiator
  refuses a login.
- A user whose template is missing gets the account `remote`, if there is one.

#### HPE Aruba AOS-CX

**Check these lines in HPE's security guide for your release first.** They
come from summaries of that guide, not from the guide itself.

```text
tacacs-server host 192.0.2.153 key plaintext KEY timeout 10 auth-type pap vrf mgmt
aaa group server tacacs YUBI
    server 192.0.2.153 vrf mgmt
aaa authentication login default group YUBI local
aaa authorization commands default group YUBI local
aaa accounting all-mgmt default start-stop group YUBI
```

Over TACACS+, the switch gets the level: 15 is an administrator, and 1 an
operator. Over RADIUS, it gets the role's name, so there a role of your own
can also be `auditors`.

#### Palo Alto PAN-OS

`admin` is `superuser` on the firewall, and `read-only` is `superreader`. Other
roles there are `deviceadmin`, `devicereader` and your own (`role name`).

1. **Device > Server Profiles > TACACS+ > Add:** the timeout 10, the
   authentication protocol **PAP** (not CHAP or Auto), then the server, its
   secret and port 49.
2. **Device > Authentication Profile > Add:** the type TACACS+, that server
   profile, and the users in **Advanced > Allow List**.
3. **Device > Setup > Management > Authentication Settings:** that
   authentication profile. It is for users who have no account on the
   firewall.
4. For accounting, add a second TACACS+ server profile, and choose it in
   **Device > Setup > Management > Accounting Server Settings**. One profile
   can't do both.
5. Commit.

PAN-OS has no check of each command: the role limits the user. Its RADIUS
starts with PEAP-MSCHAPv2: choose PAP, and one try (**Retries** 1).

#### Infoblox NIOS

The user gets the rights of an admin group on the appliance. Give each role
the name of one, without spaces:

```bash
sudo ./yubikey-db.sh role name admin infoblox netadmins
```

1. **Administration > Authentication Server Groups > TACACS+ Services > Add:**
   the server, port 49, the authentication type **PAP**, the shared secret,
   **Enable Accounting**, and a timeout of 10 s.
2. Make an admin group with that name.
3. **Administration > Administrators > Authentication Policy:** add the
   TACACS+ service, then add the group to the list that maps remote groups to
   local ones.

NIOS always tries its local accounts first. An HA pair sends from the
addresses of its two nodes, not from the shared one: give Radiator a
`<Client>` for each.

#### WTI console servers and power units

These are the RSM, DSM, CPM and other units of Western Telematic (WTI). In the
unit's menus (`/N`):

- **For the web interface, use RADIUS, with OneTime Auth on.** Without it, each
  part of a page logs in again with the same OTP, and fails. WTI's guide shows
  no such setting for TACACS+.
- **For SSH, either works.** With TACACS+, set **Service Name** to `wti`. The
  unit uses PAP by default.
- **Default User Access: Off.** It is on by default, and gives a user whom the
  server sends no level the access `User`.
- **Fallback Local: On (Transport Failure).** Local accounts then work only when
  no server answers.
- **Fallback Timer: 10 seconds** for RADIUS, which starts with 3.

A View Only or User account may use no port and no plug by default, and a role
doesn't change that: set them on the unit. WTI wrote in 2020 that an
administrator over TACACS+ also needs a local account of the same name. Its
later guide uses the privilege level. Try your firmware first.

#### Linux, with pam_radius

RADIUS only: Radiator accepts or refuses the login, and the host decides the
rest. Each user needs an account of the same name on the host, or in its
directory service. Every role may log in: it says nothing to a Linux host.

On the host, `sudo apt install libpam-radius-auth`. Replace the sample servers
in `/etc/pam_radius_auth.conf` (owner root, mode `0600`) with this line, the
server, the secret and the timeout:

```text
192.0.2.153:1812    KEY    10
```

Then add this line to `/etc/pam.d/sshd`, above `@include common-auth`:

```text
auth  sufficient  pam_radius_auth.so require_message_authenticator
```

With `sufficient`, a user that Radiator refuses can still log in with a local
password. If `sshd` has `PasswordAuthentication no`, it needs
`KbdInteractiveAuthentication yes`.

## Turn-key setup

`yubikey-turnkey` does all of [Three sites](#three-sites),
[Partition mode](#partition-mode), [Anycast](#anycast) and
[Groups and TACACS+](#groups-and-tacacs) for you, from one input file:
you describe the three servers, their routers, the anycast addresses, the
devices and the groups in `site.toml`, and it makes a folder for each
server, with a `setup.sh` that installs and configures everything on it,
and the sheets to hand to whoever runs the routers and the devices.
`tests/radiator/turnkey.sh` runs it on three fresh servers (see
[Testing](#testing)).

### How the turn-key setup works

- **One input file, with no secrets in it.** `site.toml` lists the three
  servers (the usual primary first, and the one far from the others as the
  last resort), each one's router or two, the anycast addresses, the admins
  and their subnets, the devices with their device groups, and the groups
  to start with. `site.example.toml`, in the package, is an example with
  everything it assumes in its comments.
- **Every secret is made once.** The passwords, the RADIUS secrets and
  TACACS+ keys, the anycast checks' keys, and the cluster's CA and
  certificates are made the first time, in `secrets.toml` next to
  `site.toml` (mode `0600`), and taken from there on every later run: the
  same input always gives the same output, until `--rotate` makes new ones
  (see [Rotate passwords and keys](#rotate-passwords-and-keys)). Keep
  `secrets.toml`, and back it up.
- **A folder per server, made by the tool.** In `out/` next to
  `site.toml`: `east1/`, `east2/` and `west/`, each with `setup.sh`, the
  server's settings (`server.env`, `secrets.env`), every file it installs
  (`files/`, listed with their modes in `files.list`), and the database's
  contents (`db/`), which the primary's `setup.sh` applies. Next to them, `runbook.md`
  (the order to do things in), `routers.md`, `devices.md`, `admin/`
  (the files for the admins' machines), with `[monitoring]`,
  `monitoring.md` (for the monitoring hosts), and with `[backup]`,
  `secrets.toml.cms`.
- **`setup.sh` does the steps of the sections above,** in order: the
  packages (PostgreSQL and Patroni from PostgreSQL's apt repository,
  which it adds; etcd and FRR from Ubuntu; Radiator and radiator-yubikey
  from the packages next to it, and later ones over them: see
  [Upgrade a turn-key setup](#upgrade-a-turn-key-setup)), `/etc/hosts`, the
  kernel settings, the automatic updates and the rotation of the records, the
  cluster's TLS files, etcd,
  Patroni, the database, Radiator (`radiator-groups.example.conf` with the server's addresses and
  devices), partition mode, FRR and the anycast check, the backups, the
  records to a central syslog server, the health checks for monitoring, and the firewall. It ends with a report: the cluster, the anycast check, the
  BGP sessions.
- **The three run at the same time.** etcd starts only when two servers
  run it; the first server's Patroni creates the cluster, which the other
  two copy; the first server makes the database, and the others wait for
  it. Each says what it waits for.
- **It is safe to run again.** Each step changes only what differs from
  the folder, and restarts or reloads a service only when its settings
  changed: not for new comments alone. If `setup.sh` stops, fix the
  cause and run it again: it goes on where it stopped. It never removes an
  etcd cluster or a PostgreSQL cluster with databases that it didn't make;
  `--reset` starts a server over.
- **A lost server comes back from its folder.** On a new server with the
  same name and addresses, or after `--reset` on it alone, `setup.sh`
  joins the other two: it adds the server's etcd member again, Patroni
  copies the database, and the anycast check takes its key and counter
  from the database (see
  [Rebuild a turn-key server](#rebuild-a-turn-key-server)). With two lost,
  `--alone` makes the third the cluster alone first (see
  [Two servers lost](#two-servers-lost)).
- **One command says whether a server works:** `setup.sh --status` checks
  its services, the cluster, the anycast check, partition mode, BGP, the
  backups, the records sent to the syslog server, the health checks' socket,
  the firewall, the certificates, the disk and the clock, without
  changing anything, and sums it up in its first line, for you and for
  monitoring.
- **BGP shut down on purpose.** A router with `shutdown = true` in
  `site.toml` keeps its two sessions shut down, as for a router that isn't
  ready. With `start_in_maintenance = true` in `[anycast]`, a new server
  starts in maintenance: no BGP session comes up until you open it. One
  command shuts BGP down on a server, or on all three, and `setup.sh`
  keeps it so (see [Turn-key maintenance](#turn-key-maintenance)).
- **BFD without echo.** Each server tells its routers to send no BFD echo
  packets (UDP 3785), which it would not return. BFD itself (UDP 3784)
  works as before, and the routers need no setting for it.
- **BGP without BFD,** for a router where BFD doesn't work, such as a pair
  of Cisco Nexus switches with a vPC: `bfd = false` in its
  `[[server.router]]`. The server then asks that router for BGP timers of
  3 and 10 s. The router drops a server that stops within 10 s, not within
  a second. When only Radiator fails, the server still withdraws its
  routes itself, as with BFD.
- **Health checks for monitoring, over the network.** On each server,
  `setup.sh` sets up the [service for
  monitoring](#the-service-for-monitoring), `yubikey-health.socket` on TCP
  port 4812: the user `yubikey-health`, its sudo rule, and its settings in
  `/etc/radiator/health.conf` (the anycast check's login, Patroni's REST
  API, and who may poll). It answers the server itself, and the monitoring
  hosts or subnets that `[monitoring]` in `site.toml` lists (`hosts`;
  `port` for another port). `out/monitoring.md` tells the monitoring
  hosts' admins what to poll, and how, from Nagios or Checkmk. With your
  own firewall (`[firewall] enabled = false`), it also lists the rules
  that firewall needs.
- **Backups, encrypted for a key that isn't on the servers** (with
  `[backup]` in `site.toml`, as in the example): each server makes the
  [automatic backups](#automatic-backups), and `yubikey-turnkey` writes
  `secrets.toml` encrypted for the same certificate, which each server
  keeps too (see [Turn-key backups](#turn-key-backups)).
- **The records of the logins and the accounting** are on each server, in
  `/var/log/radiator/records`, for 12 months (see [Records](#records)).
  `keep_months` in `[logs]` of `site.toml` sets another time, from 1 to 120
  months.
- **The central syslog server** (with `[syslog]` in `site.toml`): each
  server's rsyslog sends it the records. See
  [Central syslog server](#central-syslog-server).
- **The database's contents, each once.** The primary's `setup.sh` (the
  first server's, unless it failed over) loads the three anycast checks'
  keys and TACACS+ service accounts, the group `anycast-check`, and the
  platforms and groups in `site.toml`, each only if it isn't there yet, and removes the
  anycast checks of servers no longer in `site.toml`. After that, change
  the groups with `yubikey-db.sh`: a later run doesn't undo it, and a key
  the check has renewed stays.
- **The devices are in the folders.** Radiator's `<Client>` clauses come
  from `site.toml`. To add a device, add it there, run `yubikey-turnkey`
  again, copy the folders and run `setup.sh` on each server, which restarts
  Radiator (and so closes the TACACS+ connections that are open).
- **The firewall** (when on, as by default): `setup.sh` turns ufw off and
  loads iptables rules for the whole server, kept by `iptables-persistent`
  (with the nft backend). Only these come in: from the devices to the
  anycast addresses, RADIUS and TACACS+ (from anyone, with the catch-all
  client); between the three servers, etcd, PostgreSQL and Patroni; from
  the admin subnets, SSH, PostgreSQL and Patroni's REST API; from the
  monitoring hosts, the health checks' port on the server's own addresses;
  from the server's routers, BGP and BFD; ICMP, and replies to the
  server's own connections. It refuses to load them while an SSH connection to the
  server comes from outside the admin subnets.

### Set up three sites with yubikey-turnkey

**1. On an admin's machine**, with the radiator-yubikey package (or the
release's tarball), Python (the version in [Versions](#versions) or later)
and `openssl`, make `site.toml` from the example, and the backups' key pair next to it (step 1 of
[Automatic backups](#automatic-backups) says how to keep the key):

```bash
cp /opt/radiator-yubikey/site.example.toml site.toml
editor site.toml
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 \
    | openssl pkcs8 -topk8 -v2 aes-256-cbc -iter 600000 -out backup.key
openssl req -new -x509 -key backup.key -days 7300 -subj "/CN=yubikey-backups" -out backup.crt
```

`site.toml` names only the certificate (`[backup] certificate =
"backup.crt"`); `yubikey-turnkey` refuses a file that holds a private key.

**2. Make the folders,** with the packages copied into each (`-p`): put
Radiator's packages from Radiator Software, and the release's
`radiator-yubikey_VERSION_all.deb` and `install.sh` (the same version as
`yubikey-turnkey`), in one folder first:

```bash
/opt/radiator-yubikey/yubikey-turnkey -p ~/packages site.toml
```

```text
made secrets.toml, with every password, key and certificate
out/admin/: 3 written
wrote out/devices.md
out/east1/: 40 written
out/east2/: 37 written
wrote out/monitoring.md
wrote out/routers.md
wrote out/runbook.md
wrote out/secrets.toml.cms
out/west/: 37 written
```

Run it again with no change and it says `out: up to date`. It checks the
whole input first, and lists every error it finds, for example
`site.toml: device[3].address: '10.2.0.1/24' is not an address or a subnet (with the host bits 0)`;
it writes nothing until there are none.

Read `out/runbook.md`: it has the steps below with your servers' names.

**3. Copy each server's folder to it,** readable by root only, and check
the server. `--check` changes nothing:

```bash
scp -r out/east1/ root@east1.example.com:/root/turnkey    # and east2, west
sudo /root/turnkey/setup.sh --check                        # on each server
```

```text
== preflight
  ok    Ubuntu <version>
  ok    host name east1
  ok    address 192.0.2.31/
  ok    address 2001:db8:31::31/
  ok    clock synchronized
  ok    Radiator's packages are here
  ok    radiator-yubikey 2.5.0's package and install.sh are here
  ok    ports
  ok    198.51.100.32 reachable
  ok    203.0.113.33 reachable
  ok    SSH connections from the admin subnets only

Nothing to fix.
```

Each `FAIL` line says what to fix; a `WARN` line (no NTP, little disk)
doesn't stop it.

**4. Run `setup.sh` on all three,** at about the same time (within 30
minutes):

```bash
sudo /root/turnkey/setup.sh
```

On east1, which finishes first (the others are still copying the
database):

```text
== packages
  ..    adding PostgreSQL's apt repository, apt.postgresql.org (apt-get's output is in /var/log/yubikey-turnkey.log)
...

== system
  ..    updated /etc/hosts
  ..    installed /etc/sysctl.d/60-radiator-anycast.conf /etc/apt/apt.conf.d/52radiator-yubikey /etc/systemd/system/apt-daily-upgrade.timer.d/radiator-yubikey.conf
  ..    installed /etc/yubikey-turnkey/server.env
  ..    installed /etc/yubikey-turnkey/secrets.env
  ok    /etc/hosts, kernel settings, unattended-upgrades

== etcd
  ..    installed /etc/etcd/tls/ca.crt /etc/etcd/tls/server.crt /etc/etcd/tls/server.key /etc/default/etcd
  ok    etcd: 3 members healthy

== patroni
  ..    installed /etc/patroni/tls/ca.crt /etc/patroni/tls/server.crt /etc/patroni/tls/server.key /etc/patroni/yubikey.yml /etc/systemd/system/patroni@yubikey.service.d/restart.conf
  ok    Patroni: east1=Leader/running west=Replica/stopped

== database
  ok    database yubikey; roles radiator and opsadmin, with their passwords
  ok    the anycast checks of east1 east2 west: keys, service accounts, group anycast-check
  ok    group netadmins
  ok    group helpdesk

== radiator
  ..    installed /etc/radiator/dictionary.yubikey
  ..    installed /etc/radiator/yubikey-record.pl
  ..    installed /etc/radiator/pg-ca.crt /etc/radiator/radiator.conf /etc/radiator/dictionary.local /etc/radiator/clients.d/core.conf /etc/radiator/clients.d/access.conf /etc/radiator/clients.d/catch-all.conf
  ..    installed /etc/radiator/conf.d/yubikey.conf
  ok    Radiator listens on UDP 1812 and TCP 49

== partition
  ..    installed /etc/radiator/partition.conf
  ..    moved yubikey.conf to yubikey-cluster.conf (in /etc/radiator/conf.d)
  ..    the copy: /var/lib/yubikey-partition/keys.db, 3 YubiKeys
  ..    Radiator's clause: yubikey.conf -> yubikey-cluster.conf; in partition mode -> yubikey-partition.conf
  ok    partition mode: yubikey-partition runs; Radiator uses yubikey-cluster.conf

== anycast
  ..    installed /etc/radiator/anycast.conf /var/lib/yubikey-anycast/key /var/lib/yubikey-anycast/counter /var/lib/yubikey-anycast/tacacs /etc/frr/frr.conf
  ok    the anycast check: ACCEPT in 46 ms; TACACS+ PASS in 50 ms

== backup
  ..    installed /etc/radiator/backup.crt /etc/radiator/backup.conf /var/backups/yubikey-turnkey-secrets.toml.cms
  ok    backups: every day at about 03:00, in /var/backups; the newest backup is 0 min old

== syslog
  ..    none (no [syslog] in site.toml)

== health
  ..    made the user yubikey-health
  ..    installed /etc/sudoers.d/yubikey-health
  ..    installed /etc/radiator/health.conf /etc/systemd/system/yubikey-health.socket.d/radiator-yubikey.conf
  ok    health checks: TCP port 4812, for this server and 10.9.0.10, 2001:db8:9::10

== firewall
  ..    installed /etc/iptables/rules.v4 /etc/iptables/rules.v6
  ok    firewall: 14 IPv4 and 11 IPv6 rules

== report
  Patroni:  east1=Leader/running east2=Replica/creating replica west=Replica/creating replica
  anycast:  advertised since 2026-10-16 13:46:05 UTC; last check: ACCEPT in 32 ms; TACACS+ PASS in 18 ms, 0 s ago
  BGP:      192.0.2.1 Established, 2001:db8:31::1 Established

east1 is set up.
```

In `== packages`, it also says what it installs, and its `packages` line
gives the version of each part. In `== patroni`, it first removes the
empty cluster that PostgreSQL's package made.

The other two wait for etcd, for east1's Patroni and for its database,
and say so (`waiting for east1 to create the database (its setup.sh) (40 s)`),
then do the same steps. In the test, the three took three and a half
minutes, most of it `apt-get`. Run it again, on any server, and every step says
`ok` without installing or restarting anything.

It logs to `/var/log/yubikey-turnkey.log`, keeps its state in
`/var/lib/yubikey-turnkey`, and keeps a copy of `server.env` and
`secrets.env` in `/etc/yubikey-turnkey`.

**5. The routers and the devices,** as `out/routers.md` and
`out/devices.md` say. Each server advertises the anycast addresses once
its BGP sessions are up and its check passes. With
`start_in_maintenance = true`, open each server's BGP when its routers are
ready: `sudo /opt/radiator-yubikey/yubikey-anycast.sh maintenance off` on
it. With `[monitoring]`, the monitoring hosts poll each server as
`out/monitoring.md` says.

**6. The admins' machines:** `out/admin/` has the cluster's CA
certificate, PostgreSQL settings for `yubikey-db.sh` (`pg.env`), and a
`~/.pgpass` line for each admin's login. Then add the YubiKeys and put
the accounts in the groups, as in
[Groups and TACACS+](#set-up-groups-and-tacacs):

```bash
cp out/admin/ca.crt ~/.yubikey-ca.crt
install -m 0600 out/admin/pgpass ~/.pgpass      # your own line only, if there are several
. out/admin/pg.env                              # PGHOST and the rest, and DB_BACKEND=pg
cd /opt/radiator-yubikey
./yubikey-db.sh import users.csv
./yubikey-db.sh member add netadmins alice
```

### Check a turn-key server

`setup.sh --status` checks the server it runs on, and changes nothing:

```bash
sudo /root/turnkey/setup.sh --status
```

```text
east1: OK

  ok    running: etcd patroni@yubikey radiator frr yubikey-anycast yubikey-partition
  ok    etcd: 3 members healthy
  ok    Patroni: east1 Leader; east2 Quorum Standby, lag 0 MB; west Quorum Standby, lag 0 MB
  ok    Radiator: listening on UDP 1812 and 1813 and TCP 49, at 127.0.0.1 and the anycast addresses
  ok    anycast: advertised since 2026-10-16 13:46:05 UTC; last check: ACCEPT in 32 ms; TACACS+ PASS in 18 ms, 2 s ago
  ok    the check's key: next renewal on 2027-10-16
  ok    normal mode since 2026-10-16 13:46:12 UTC; the copy for partition mode: 4 YubiKeys, updated 13:51:12
  ok    BGP: 192.0.2.1 Established, 2001:db8:31::1 Established
  ok    backups: the newest backup is 5 h old, 7 of 7 kept
  ok    syslog: 0 waiting; relp to syslog.example.com, port 10514: connected
  ok    health checks: listening on TCP port 4812, for this server and 10.9.0.10, 2001:db8:9::10
  ok    firewall: 14 IPv4 and 11 IPv6 rules
  ok    certificates: this server's until 2029-01-19, the CA's until 2036-10-14
  ok    disk: 41 GiB free in /var/lib
  ok    clock synchronized
  ok    setup.sh: finished 2026-10-16 13:46:20 UTC, radiator-yubikey 2.5.0
```

Each line is `ok`, `WARN` (it works, but something needs you) or `FAIL`
(this server doesn't do its part):

| Line | `WARN` | `FAIL` |
|---|---|---|
| `running` | | A service isn't running |
| `etcd` (each member, at its own address) | Two of the three are healthy | No quorum |
| `Patroni` | Another server isn't streaming, or is more than 16 MB behind; a server needs a restart; the primary isn't the first server (after a failover): it then says whether the first server can take it back (see below) | No primary; this server isn't streaming from it |
| `Radiator` | | Not listening on RADIUS (UDP 1812, 1813) or TACACS+ (TCP 49), at 127.0.0.1 or an anycast address |
| `anycast` | Its last check was more than a minute ago | The addresses aren't advertised |
| `the check's key` | A renewal is due and hasn't worked | Less than a week of OTPs left |
| partition mode | In partition mode; the copy isn't updated | The service isn't running |
| `BGP` | A session is down; the server is in maintenance, its own or the cluster's; every session is shut down in `site.toml` | None is up (those shut down in `site.toml` don't count) |
| `backups` | The newest is more than 26 hours old; the last one failed; the daily timer is off | |
| `syslog` (the records sent to the [syslog server](#the-syslog-check)) | Records wait and none was sent for 5 minutes; the server hasn't answered for 5 minutes; rsyslog doesn't run or doesn't send; records were thrown away | |
| `health checks` (the [service for monitoring](#the-service-for-monitoring)) | `yubikey-health.socket` isn't running; nothing listens on its port | |
| `firewall` | The rules aren't loaded | |
| `certificates` | This server's or the CA's expires within 60 days | This server's has expired |
| `disk`, `clock` | Less than 10 GiB free in `/var/lib`; the clock isn't synchronized | Less than 1 GiB free |
| `setup.sh` | It hasn't finished on this server; the folder changed since it last finished (copied, but not run); the folder is for another version of radiator-yubikey | |

Without `[syslog]` in `site.toml`, the line is
`ok    syslog: none (no [syslog] in site.toml)`. In the first minute after
`setup.sh` has set up rsyslog, and often after a reboot, it says `WARN`:
rsyslog writes its counters once a minute.

The first line is `east1: OK`, or `east1: WARNING - ` or
`east1: CRITICAL - ` followed by what's wrong, and it exits with 0, 1 or 2:
what monitoring tools such as Nagios, Icinga or Zabbix expect from a check
(3, `UNKNOWN`, when it can't check, such as not as root). Run it on each
server: each sees the cluster from where it is. It takes about a second.

When the primary isn't the first server, the `Patroni` warning says
whether the first server can take it back. It uses Patroni's checks of a
switchover candidate, and checks the timeline too. It adds
`east1 is ready (patronictl switchover --candidate east1)`, or
`east1 is not ready` and the first reason. For the steps, see
[Move the primary back](#move-the-primary-back).

| Reason | Meaning |
|---|---|
| None: another message about East1 says why | East1 is missing, isn't streaming, or is more than 16 MB behind |
| `a Replica, not a Quorum Standby` | Patroni moves the primary only to a `Quorum Standby`, a standby that confirms commits. East1 becomes one soon after it streams: wait |
| `tagged nofailover`, `tagged failover_priority 0` | A tag in East1's `/etc/patroni/yubikey.yml` forbids it to become the primary. Run `setup.sh` on East1 to put back the folder's tags |
| `lag 1 MB`, `lag unknown` | East1 is behind the primary: wait. Patroni allows 1 MB, and the list rounds to whole MB, so the lag must show 0 |
| `on timeline 4, the primary on 5` | East1 hasn't caught up with the last failover yet: wait |

Without the folder, the package's copy does the same, with the copy of
`server.env` that `setup.sh` keeps in `/etc/yubikey-turnkey`. For a
monitoring agent that runs as its own user (here `nagios`), allow it that
one command:

```bash
echo 'nagios ALL=(root) NOPASSWD: /opt/radiator-yubikey/yubikey-turnkey-setup.sh --status' \
    | sudo tee /etc/sudoers.d/yubikey-status >/dev/null
sudo chmod 0440 /etc/sudoers.d/yubikey-status
sudo -u nagios sudo -n /opt/radiator-yubikey/yubikey-turnkey-setup.sh --status
```

For the logins' times, the load and the memory, and output for Nagios or
Checkmk, see [Health checks](#health-checks): `yubikey-health.sh` checks
a turn-key server too, and the monitoring hosts can poll it over the
network.

### Turn-key maintenance

Shut BGP down on one server, or on all three, while you work on them or on
their routers. Radiator, the cluster and the anycast check go on; only the
routes go.

- **One server:** `sudo /opt/radiator-yubikey/yubikey-anycast.sh
  maintenance on` on it. Its BGP sessions close at once, and its routers
  send the devices to another site. It stays so through a reboot, a
  restart of FRR, `setup.sh` and `setup.sh --reset`, until
  `maintenance off` on it.
- **All three:** `sudo /opt/radiator-yubikey/yubikey-anycast.sh
  maintenance on --cluster`, on any server, sets a key in the cluster's
  etcd. Each server shuts its BGP down within about 30 s, and no server
  advertises the anycast addresses: devices get no answer.
  `maintenance off --cluster`, on any server, opens BGP again within about
  30 s, except on a server whose own maintenance is on. A change needs
  this server's etcd, and two of the three servers' etcd up. While this
  server's etcd is down, run it on another server. In two runs of the
  test, the routes of all three were gone 18 and 20 s after
  `maintenance on --cluster`, and back 27 and 28 s after `off --cluster`.
- **What it says:** `maintenance status` prints `off`, or `on:` and why,
  for example:

  ```text
  on: this server since 2026-12-21 10:15:02 UTC; the cluster since 2026-12-21 10:20:40 UTC (set on east1)
  ```

  `setup.sh --status` warns with `BGP: shut down for maintenance` and the
  same reason, and the report at the end of `setup.sh` says it too, with
  the command that opens BGP. The `BGP` row of the [health
  checks](#health-checks) warns too (`maintenance mode on: ...`), so a
  monitoring poll of the server says `WARNING`.
- **New servers in maintenance:** with `start_in_maintenance = true` in
  `[anycast]` of `site.toml`, `setup.sh` turns maintenance on for a new
  server, a rebuilt one, or one after `--reset`, before FRR first starts
  with BGP. It leaves the maintenance of a server it set up before as it
  is. Open each server when its routers are ready: `maintenance off` on
  it.
- **A router that isn't ready:** `shutdown = true` in its
  `[[server.router]]` keeps its two sessions shut down
  (`neighbor ADDRESS shutdown` in the server's `frr.conf`), and
  `routers.md` says so. To open them, take the line out, run
  `yubikey-turnkey`, copy the server's folder, and run `setup.sh` there.
  `--status` doesn't count these sessions as down, and warns when every
  session of the server is shut down so. So does the `BGP` row of the
  health checks.
- **New settings for FRR go in with `frr-reload.py`** (from
  `frr-pythontools`), which changes only what differs: a router shut down
  or opened leaves the other router's sessions up. If it fails, `setup.sh`
  restarts FRR, which drops every session for a few seconds. (Not
  `systemctl reload frr`: on Ubuntu, it restarts FRR.)

### Turn-key backups

With `[backup]` in `site.toml`, `setup.sh` installs the certificate and
`/etc/radiator/backup.conf`, starts the daily timer and makes the first
backup on each server: the [automatic backups](#automatic-backups), with
`keep` of them (7 by default: `/var/backups/yubikey-db.cms.0` to `.6`).

```toml
[backup]
certificate = "backup.crt"  # next to site.toml; its private key is kept elsewhere
keep = 7
```

- **Fetch them and check one now and then** as in steps 3 and 4 of
  [Automatic backups](#automatic-backups). `setup.sh --status` warns when
  the newest is more than 26 hours old, the last one failed, or the timer
  is off.
- **Restore one** on the primary (east1, unless it failed over), as in
  step 5. The anycast checks' keys stay, so all three servers go on
  advertising.
- **After losing the whole cluster:** set up servers with the same names
  and addresses, copy the folders and run `setup.sh` on all three, as on
  new servers, which makes the database anew with the anycast checks and
  the groups of `site.toml`, and then restore the last backup on east1.
  `tests/radiator/turnkey2.sh` does this after `--reset` on all three.
- **`secrets.toml`, encrypted:** `yubikey-turnkey` writes
  `out/secrets.toml.cms`, `secrets.toml` encrypted for the same
  certificate, and each server keeps a copy as
  `/var/backups/yubikey-turnkey-secrets.toml.cms`. It is made again only
  when `secrets.toml` or the certificate changes, so the output stays the
  same. If you lose `secrets.toml`, fetch a copy and decrypt it:

  ```bash
  ./yubikey-backup.sh decrypt --key backup.key yubikey-turnkey-secrets.toml.cms secrets.toml
  ```

- **A new key pair:** replace `backup.crt`, run `yubikey-turnkey`, copy
  the folders and run `setup.sh` on each server, which makes a backup for
  the new certificate at once. Keep the old key while you keep backups
  made for it.
- **Without `[backup]`**, the servers make no backups (`yubikey-turnkey`
  says so), and `setup.sh` turns the timer off where it was on; the
  backups already made stay.

### Central syslog server

With `[syslog]` in `site.toml`, each server sends its records to a central
syslog server: every login, accepted or refused, and the accounting over
TACACS+ and RADIUS. Ubuntu's rsyslog reads them from the files in
`/var/log/radiator/records` and sends them. Radiator doesn't talk to the syslog
server, so one that is down or slow never holds up a login. The files keep every
record, whatever becomes of the sending.

```toml
[syslog]
server = "syslog.example.com"
port = 10514
protocol = "relp"
ca = "syslog-ca.crt"        # next to site.toml
```

Run `yubikey-turnkey`, copy the folders, and run `setup.sh` on each server. It
installs the packages that the method needs, writes
`/etc/rsyslog.d/60-radiator-yubikey.conf`, and restarts rsyslog:

```
== syslog
  ..    installed /etc/rsyslog.d/60-radiator-yubikey.conf /etc/rsyslog.d/radiator-yubikey/ca.crt /etc/rsyslog.d/radiator-yubikey/server.crt /etc/rsyslog.d/radiator-yubikey/server.key /etc/logrotate.d/radiator-yubikey-syslog
  ok    syslog: the records go to syslog.example.com (relp)
```

The first time, rsyslog also sends the records of that day so far. rsyslog uses
GnuTLS: with OpenSSL, it crashed now and then at a start in the tests.

**What arrives.** Syslog as in RFC 5424, facility `local6`, severity `info`. The
message is the record, one line of JSON. The program's name says its type:

| Program | What it holds |
|---|---|
| `yubikey-logins` | The logins, accepted and refused |
| `yubikey-tacacs` | TACACS+ accounting: sessions and commands |
| `yubikey-radius` | RADIUS accounting |
| `yubikey-quiet` | Once an hour, how many records were left out (see below) |

```
<182>1 2027-01-02T03:13:39.628467+00:00 east1 yubikey-tacacs - - - {"time":"2027-01-02T03:13:39.626550Z","server":"east1","type":"accounting","protocol":"tacacs","event":"stop","user":"svc.admin","command":"configure terminal","device":"10.1.0.1","device_group":"core","from":"192.0.2.60","session":"431744634","avpairs":["task_id=7","service=shell","cmd=configure","cmd-arg=terminal"]}
```

Use the record's own `time`, not the time of the syslog header: the header has
the time when rsyslog read the record. Records that waited can arrive out of
order, and some can arrive twice. Two records never have the same `time` on one
server, so the syslog server can drop the second one.

**Choose the method.** RELP over TLS, if the syslog server takes it: rsyslog does
(its module `imrelp`), and so do some others. It is the only method that gets an
answer for each record.

| Method, and what it does when the syslog server is away |
|---|
| **`relp`** · RELP, with TLS when `ca` is there<br>Nothing is lost while the server is away, and a few records come twice. In the test, 46 of 46 arrived. The first record of a type after the server went away waits for the next one of its type, also when the server is back: with few logins, it comes late. |
| **`tls`** · syslog over TLS (RFC 5425)<br>Each time the connection ends, the record on its way is lost, one of each type: 43 of 46 arrived. If the network fails first, and the server then starts again, TCP had taken many more: 190 of 207 were lost. |
| **`tcp`** · syslog over TCP, in clear text<br>None was lost when the server stopped and started. When the network failed first, 190 of 207. |
| **`udp`** · syslog over UDP, in clear text<br>Everything sent while the server is away is lost, and nobody is told. |

`udp`, `tcp`, and `relp` without `ca` send the accounts and the commands in clear
text. A command can hold a password that somebody typed. `yubikey-turnkey` warns:

```
yubikey-turnkey: warning: [syslog]: tcp sends the logins and commands in clear text (use relp or tls, with ca, if the syslog server can)
```

**While the server is away,** the records wait on the RADIUS server, in
`/var/spool/rsyslog`: each type up to 1 GB, which is about 700,000 commands of
400 bytes. rsyslog tries the server every 10 seconds, and sends what waited once it is back.
Beyond 1 GB, records get thrown away on their way to the syslog server; the files
still have them. The [health check](#the-syslog-check) warns of that. When the
disk fills up first, rsyslog throws records away too, and its counters don't show
it: watch the `disk` check.

**Don't restart rsyslog while records wait,** if you can avoid it. Each restart
then loses the records on their way: up to 3 of each type in the tests. The
others wait on the disk, also through a reboot. Now and then a start goes wrong
over `relp` or `tls`, when records wait and more come in the same second: in
1 or 2 of 100 such starts for each type, 10 to 40 records never arrived.
rsyslog counts them as sent, so the health check doesn't show it. The files have
them all. `setup.sh` restarts rsyslog only for new settings.

**TLS and the certificates.** Each side checks the other's name:

- `ca` is the certificate of the CA that signed the syslog server's. The
  certificate must hold the name in `server`, as a DNS name. An address doesn't work
  with TLS: rsyslog doesn't check one. Nor does a wildcard certificate
  (`*.example.com`). Write the name in the certificate in lower case.
- The RADIUS servers show their own certificates, from the cluster's CA. Give the syslog
  server that CA's certificate, `out/admin/ca.crt`, and the three names
  (`fqdn` in `site.toml`) as the clients to take. For rsyslog as the syslog server:

  ```
  module(load="imrelp" tls.tlslib="gnutls")
  input(type="imrelp" port="10514" tls="on"
        tls.cacert="/etc/rsyslog.d/radius-ca.crt"
        tls.mycert="/etc/rsyslog.d/syslog.crt" tls.myprivkey="/etc/rsyslog.d/syslog.key"
        tls.authmode="name"
        tls.permittedpeer=["east1.example.com", "east2.example.com", "west.example.com"])
  ```

- **With `relp`, renew the syslog server's certificate in time.** When rsyslog
  refuses it (expired, another name, another CA), it stops sending that type of
  record until rsyslog starts again, and it doesn't keep what comes
  meanwhile. The health check `syslog` warns. Repair the certificate, then run
  `sudo systemctl restart rsyslog` on each RADIUS server. The records in
  between are only in the files. With `tls`, rsyslog keeps the records and goes
  on by itself.

**A port for each type.** One port takes everything. To keep the types apart, give
one or more of them a port of its own:

```toml
[syslog.ports]
logins = 10514
tacacs = 10515
radius = 10516
```

**How a record ends** (`framing`, for `tcp` and `tls`): with a line break
(`newline`, the default for `tcp`), or with its length in front (`octet-count`, the
default for `tls`, as RFC 5425 says). If the syslog server shows several records
as one, or a number in front of each, set the other one.

**Leave out a tool's routine work.** A network tool that runs the same
commands on every device can make tens of thousands of records an hour. Say what
not to send, for each of its accounts:

```toml
[[syslog.quiet]]
account = "svc.netmon"
from = ["10.9.0.20", "10.9.0.21"]                   # the tool's own addresses
commands = ["show ip arp", "show interfaces *"]
logins = true                                       # its accepted logins too
```

- All of it must match: the account, one of the addresses, and one of the
  commands. Anything else is sent: another command, the same account from another
  address, and every refused login.
- A command is word for word, without the `<cr>` that a device adds. With ` *`
  at the end, it takes every command that starts like that: `show interfaces *`
  takes `show interfaces status`, but not `show interfaces` alone.
- `from` is the address that the device reports for the person or the tool. Some
  devices report none: then nothing of the tool is left out.
- Give `commands`, `logins = true`, or both. The start and the stop of a session,
  which have no command, are always sent.
- The files on the servers keep these records too.
- Once an hour, one line says how many records of each account were left out.
  There is no line when there were none. A restart of rsyslog starts the count again.

  ```
  <182>1 2027-01-02T03:22:07.799565+00:00 east1 yubikey-quiet - - - {"type":"left-out","server":"east1","minutes":60,"accounts":{"svc.netmon":48000}}
  ```

In the test, rsyslog filtered an hour's work of a tool on 2,000 devices, 48,004
records, in less than a second. It sent the 4 that didn't match, and counted 48,000.

**Your own rsyslog settings stay.** `setup.sh` adds its own file and changes no
other. It checks the whole configuration first, and when rsyslog finds a fault,
it puts the file from before back:

```
        rsyslogd: module 'imfile' already in this config, cannot be added  [v8.2512.0 try https://www.rsyslog.com/e/2221 ]
  FAIL  rsyslogd finds a fault in rsyslog's configuration: see above. The settings from before are back, and rsyslog runs
```

This one means that another file in `/etc/rsyslog.d` loads the module `imfile`
too. rsyslog loads each module once: take the line out of the other file, and give
that file a name that sorts after `60-radiator-yubikey.conf`. The same goes for
`impstats` and `omrelp`.

**To stop sending,** take `[syslog]` out of `site.toml`, run `yubikey-turnkey`, copy
the folders and run `setup.sh`. It removes its files, and the records that still
waited. The files in `/var/log/radiator/records` stay:

```
== syslog
  ..    turned the sending of the records off (no [syslog] in site.toml); the records in /var/log/radiator/records stay
```

### Rebuild a turn-key server

When a server is lost (its disk, say, or Ubuntu installed anew), set it
up again with the same name and addresses while the other two run. In the
meantime the other two sites log users in, and the routers send the lost
site's devices to them; if it was the primary, Patroni has made East2 the
primary within about 30 s.

**1. A server with the same name and addresses:** Ubuntu Server, with
its host name and its IPv4 and IPv6 addresses as in `site.toml` (step 1
of the runbook). For a server whose disk is fine but whose etcd or
PostgreSQL is broken, start it over in place instead:
`sudo /root/turnkey/setup.sh --reset NAME`.

**2. Its folder,** as `yubikey-turnkey` last made it, with the packages:
copy it as in step 2 of the runbook.

**3. Run `setup.sh` on it alone:**

```bash
sudo /root/turnkey/setup.sh
```

It sets up the server as a new one, except:

- **etcd:** the cluster still has the server's member from before, without
  its data. `setup.sh` removes that member and adds it again, through
  the other two (both must run etcd), as a learner, which counts for no
  quorum until it has caught up; the server's etcd joins the cluster that
  runs, and `setup.sh` then makes it a voting member.
- **Patroni** copies the database from the primary, as a standby: the first
  server's too, which then isn't the primary (step 5).
- **The database** is left as it is: the first server loads nothing from
  `db/` again.
- **The anycast check** takes its key and its counter from the database,
  so it goes on with a key it renewed since (the folder has the one from
  before), and its first OTP is above the last one the database saw.

On West, whose check had renewed its key (in the lab):

```text
== etcd
  ..    installed /etc/etcd/tls/ca.crt /etc/etcd/tls/server.crt /etc/etcd/tls/server.key /etc/default/etcd
  ..    etcd: removed this server's member from before (512d880f0d6ebf0e), to add it again
  ..    etcd: added this server's member (9ac3382badfb3812), as a learner until it has caught up
  ..    etcd: promoted this server's member, which has caught up
  ok    etcd: joined the cluster; 3 members healthy

== patroni
  ..    installed /etc/patroni/tls/ca.crt /etc/patroni/tls/server.crt /etc/patroni/tls/server.key /etc/patroni/yubikey.yml /etc/systemd/system/patroni@yubikey.service.d/restart.conf
  ..    waiting for this server to copy the database and stream from the primary (11 s)
  ok    Patroni: east1=Leader/running east2=Quorum_Standby/streaming west=Replica/streaming

== database
  ok    the database has this server's anycast check
...
== anycast
  ..    installed /var/lib/yubikey-anycast/key
  ..    the anycast check's key from the database: renewed on 2026-10-17
  ..    installed /var/lib/yubikey-anycast/counter
  ..    installed /etc/radiator/anycast.conf /var/lib/yubikey-anycast/tacacs /etc/frr/frr.conf
  ok    the anycast check: ACCEPT in 73 ms; TACACS+ PASS in 54 ms
```

On the first server, Patroni says
`the cluster exists, with east2 as its primary: this server copies it, as a standby`,
and the database
`this server's PostgreSQL isn't the primary now: the database was made before; left as it is`.

**4. Check all three** with `setup.sh --status`: each says `OK`.

**5. The first server:** it is a standby now, and its `--status` warns
that the primary is East2. Move the primary back when it suits you
(logins are held for a few seconds), once that warning says
`east1 is ready`:

```bash
sudo patronictl -c /etc/patroni/yubikey.yml switchover --candidate east1 --force
```

It must answer `Successfully switched over to "east1"`. If not, see
[Move the primary back](#move-the-primary-back).

- **Two servers down at once:** etcd on the third has no quorum, so no
  member can be removed or added, and `setup.sh` stops at etcd, before
  starting it:

  ```text
  setup.sh: error: etcd: the cluster has this server's member from before, and fewer than two servers run etcd, which adding it again needs. Start etcd on the other two (see "Rebuild a turn-key server" in the guide)
  ```

  If the other server is only down, or its etcd stopped, start it and run
  `setup.sh` again. If it is lost too, see
  [Two servers lost](#two-servers-lost).
- **All three servers' etcd down** (a power cut at every site, say):
  nothing answers, so `setup.sh` starts etcd as in a new cluster, and waits;
  once the other two run etcd again, it joins them. A server rebuilt
  before, whose member was added again then, starts as the member it was
  at first, which the others removed: they refuse it, and `setup.sh` says
  `etcd: the others refused this server's etcd, started as in a new cluster: they have its member under another ID`,
  and adds its member again.
- **New names or addresses:** see
  [Replace a turn-key server](#replace-a-turn-key-server).
- `tests/radiator/turnkey3.sh` rebuilds West, whose check had renewed its
  key, and East1, lost while it was the primary, on new servers.
  `tests/radiator/turnkey5.sh` starts West over while East2's etcd is
  stopped, and while all three's is. `tests/radiator/turnkey2.sh` starts
  East2 over in place with `--reset`.

### Two servers lost

When two servers are lost at once, for good, the third goes on alone:
partition mode logs users in there from its copy (see
[What users see with partition mode](#what-users-see-with-partition-mode)),
and the routers send every device to it. (For the first seconds no login
is answered: the third's anycast check fails until partition mode is on,
and the third may withdraw its addresses until the check has passed
again.) But its etcd has no quorum, so
its PostgreSQL isn't the primary, and nothing in the database can change.
`setup.sh --alone` makes it the cluster alone; then you set up the other
two again.

**Only when both are lost for good.** If they still run, cut off from the
third, they are still a cluster, with a primary, and `--alone` makes a
second one: there are then logins and changes on both sides, which nothing
brings together again. `--alone` refuses while either answers on etcd's,
PostgreSQL's or Patroni's ports, but from the third a cut network looks
the same as a lost server: make sure at the sites.

**1. On the third server** (here West):

```bash
sudo /root/turnkey/setup.sh --alone
```

It asks, and then:

- **etcd** starts once with `--force-new-cluster`, which keeps its data and
  makes it the only member, and then as before.
- **Patroni** doesn't make its PostgreSQL the primary by itself: in quorum
  mode, without the other standby, it can't tell that this one has every
  transaction. Once the lost primary's leader key has expired (in up to
  30 s), `setup.sh` fails over to it. A transaction that only the other
  lost standby had confirmed is lost: an OTP of the last second or so may
  work once more.
- **Partition mode** stays on until one of the other two answers again.

```text
== alone: west
  ok    the other two answer on none of etcd's, PostgreSQL's and Patroni's ports
This makes west the cluster alone: its etcd forgets the other two servers, and its
PostgreSQL becomes the primary. Only when both are lost for good: if they still run, cut off
from here, they go on as a cluster of their own, and there are two primaries.
Make west the cluster alone? Type yes: yes
  ok    etcd: a cluster of one, west
  ..    waiting for the lost primary's leader key to expire (12 s)
  ok    Patroni: west's PostgreSQL is the primary
  ..    partition mode stays on until one of the other two answers again; then the counters of the logins in between go into the database
  ok    west is the cluster alone. Now set up the other two again: new servers with the same names and addresses, their folders, and setup.sh on both (see "Two servers lost" in the guide).
```

In the lab it took 47 s. `--yes` doesn't ask; run again, it
finds nothing to do.

**2. The other two:** set them up again as in steps 1 to 3 of
[Rebuild a turn-key server](#rebuild-a-turn-key-server), and run
`setup.sh` on both (at the same time is fine). Each adds its etcd member
as a learner, one after the other, and copies the database from the
third. Once their Patroni answers, the third leaves partition mode, and
moves the counters of the logins in between into the database, before
their anycast checks advertise.

**3. Check all three** with `setup.sh --status`, and
[move the primary back](#move-the-primary-back) to the first server.

- **While it is alone**, the third's `setup.sh --status` warns about etcd
  and Patroni, and its backups miss the counters of the logins in
  partition mode, which are only in its copy.
- `tests/radiator/turnkey2.sh` loses East1 and East2, logs in through
  West from its copy, runs `--alone` on West (refused while the two run,
  without a terminal and when not answered yes; then answered yes, and
  again with `--yes`), sets up the two again at the same time, and checks
  that the OTP used on West alone is refused after.

### Replace a turn-key server

To move a server to new addresses, or to replace it with one of a new
name (when a site moves, say), the other two take the new one in: the old
server's etcd member goes, and with a new name, its anycast check and
service account too; the new server joins as a rebuilt one does.

**1. The old server,** unless it is lost: if it is the primary, move the
primary to another server first, then start it over, which stops its
services, and switch it off:

```bash
sudo patronictl -c /etc/patroni/yubikey.yml switchover --candidate east2 --force   # if it is the primary
sudo /root/turnkey/setup.sh --reset NAME
```

**2. `site.toml`:** the server's new name and FQDN, or its new addresses
(and its routers, if they change), then run `yubikey-turnkey` again. It
makes the new server's certificate, and for a new name its anycast key,
and says why:

```text
yubikey-turnkey: west has new addresses, and so a new certificate (a server replaced: see the guide's "Replace a turn-key server")
```

For a new name it says that the old one's anycast key and certificate are
gone from `secrets.toml`. Give the routers' admins the new `routers.md`:
the server's routers peer with its new addresses.

**3. The two that stay:** copy their folders and run `setup.sh` on each.
Each lets the new server through its firewall, and updates `/etc/hosts`
and Patroni's settings (PostgreSQL's `pg_hba.conf`), and for a new name
Radiator's list of database servers and partition mode's peers (Radiator
restarts, so logins at that site wait a few seconds). Their etcd needs
only quorum now, and isn't restarted for the new member list:

```text
  ok    etcd: 2 of 3 members healthy (not west), with quorum
```

For a new name, the primary's `setup.sh` takes the old server's anycast
check out of the database and puts the new one's in:

```text
  ..    removed the anycast check of NAME, which isn't one of the servers now
  ..    removed the service account svc.anycast-NAME
```

**4. The new server:** steps 1 to 3 of the runbook, as for a rebuilt
one. Its `setup.sh` removes the old server's etcd member (it stops if
that one still answers: stop the old server first), and adds its own:

```text
== etcd
  ..    installed /etc/etcd/tls/ca.crt /etc/etcd/tls/server.crt /etc/etcd/tls/server.key /etc/default/etcd
  ..    etcd: removed the member of west (https://203.0.113.33:2380), which isn't one of the three servers now
  ..    etcd: added this server's member (5c25fbdaec985409), as a learner until it has caught up
  ..    etcd: promoted this server's member, which has caught up
  ok    etcd: joined the cluster; 3 members healthy
```

With a new name, its anycast check's key comes from the database, where
the primary put it in step 3.

**5. Check all three** with `setup.sh --status`. If the new server is the
first in `site.toml`, it is a standby: move the primary to it once its
`--status` says it is ready, as in
[Move the primary back](#move-the-primary-back).

- **Until the two that stay have run `setup.sh`**, their firewall drops
  the new server's connections, and its `setup.sh --check` warns:
  `no answer from ADDRESS on TCP 2380 within 3 s: the servers must reach each other on TCP 2379, 2380, 5432 and 8008`.
- `tests/radiator/turnkey4.sh` moves West to new addresses, after
  `--reset` on it, and replaces East1, lost while it was the primary, with
  a server of a new name and addresses, which then becomes the primary.

### Rotate passwords and keys

`yubikey-turnkey --rotate` makes new passwords, secrets and keys in
`secrets.toml`, and `setup.sh` puts them in place in an order that keeps
logins and replication working:

| `--rotate` | New | Used by |
|---|---|---|
| `radiator` | Radiator's database password | Radiator on each server, and the role `radiator` |
| `patroni` | Patroni's REST API password, and the passwords of the roles `replicator` and `rewinder` | Patroni on each server (`patronictl`, replication, `pg_rewind`) |
| `admins`, `admin:LOGIN` | The admins' database passwords | The admins' `~/.pgpass`, from `admin/pgpass` |
| `localhost` | The RADIUS secret and TACACS+ key of each server's own client, `127.0.0.1` | Radiator and the anycast check on each server |
| `catch-all`, `devices`, `device:ADDRESS` | The devices' RADIUS secrets and TACACS+ keys | Radiator, and the devices (`devices.md`) |

Name several with commas, or give `--rotate` again. Not rotated: the
anycast checks' PINs and TACACS+ passwords (Radiator takes their logins
from `127.0.0.1` only, and each check renews its key by itself, every
`RENEW_DAYS` days, or now with `yubikey-anycast.sh renew`), the servers'
certificates (`--renew-certs`, in
[Change a turn-key setup](#change-a-turn-key-setup)), and the CA.

**1. Make them:**

```bash
yubikey-turnkey --rotate radiator,patroni,admins site.toml
```

```text
secrets.toml: new radiator's password, Patroni's REST API password, replicator's password, rewinder's password, opsadmin's password
...
yubikey-turnkey: new database passwords (radiator, replicator, rewinder and opsadmin): copy the folders, and run setup.sh on the primary first, which gives them to the roles; on the other two, setup.sh waits until the primary has (see the runbook, and the guide's "Rotate passwords and keys")
yubikey-turnkey: give opsadmin the new line of admin/pgpass, for ~/.pgpass
```

**2. The primary first:** copy the folders, and run `setup.sh` on the
primary. It gives the database's roles their new passwords (Patroni sets
`replicator`'s and `rewinder`'s only when it makes the cluster, so
`setup.sh` does it):

```text
== database
  ..    set radiator's new password
  ..    set replicator's new password
  ..    set rewinder's new password
  ..    set opsadmin's new password
  ok    database yubikey; roles radiator and opsadmin, with their passwords
```

Connections made before keep working, so the other two's Radiator and
replication go on with the old passwords until they change.

**3. The other two:** run `setup.sh` on each. Before Patroni or Radiator
use a new password, it checks in its own copy of the database that the
primary has given it to the role. Run on one of them before the primary,
it waits, and goes on once the primary's `setup.sh` has run:

```text
== patroni
  ..    installed /etc/patroni/yubikey.yml
  ..    waiting for the primary, east1, to have the new passwords of replicator and rewinder (run setup.sh there first) (10 s)
  ok    Patroni: east1=Leader/running east2=Quorum_Standby/streaming west=Quorum_Standby/streaming
```

**4. The admins:** give each one their new line of `admin/pgpass`, for
`~/.pgpass`. `setup.sh` sets an admin's password only when `secrets.toml`
has a new one, so a password an admin changed (with `ALTER ROLE` or
psql's `\password`) stays until the next `--rotate admin:LOGIN`. The
role's comment names the one it set last.

**5. Devices:** `--rotate device:ADDRESS` (or `devices`, `catch-all`),
`setup.sh` on the three servers, in any order, then the new RADIUS secret
and TACACS+ key on the device, from `devices.md`. Radiator takes one
secret and one key per device, so the device's logins fail from the
moment its server has the new ones until the device has them too: do it
one device at a time, with the device's admin ready, or in a maintenance
window.

`localhost` needs no order either: Radiator and the anycast check on each
server change together. The check's logins fail from Radiator's restart
until the check starts again. If 3 checks fail before that, its server
withdraws the anycast addresses for a few seconds while the other two
answer.

- **Logins go on.** `tests/radiator/turnkey.sh` logs in over TACACS+ at
  the anycast address every second while it rotates `radiator`,
  `patroni`, `admins` and `localhost`, with West run first: no login
  failed, or one, 1 second, when Radiator restarted on the server the
  login went to. It cuts the standbys' replication connections after the
  change, which connect again with the new password; moves the primary
  with `patronictl` and back; and checks the admin's old password
  refused, the new one working, an admin's own password kept until
  `--rotate admin:LOGIN`, and a device's old TACACS+ key refused once the
  servers have the new one.

### Upgrade a turn-key setup

One server at a time, while the other two answer: `setup.sh` restarts
only what changed on the server it runs on.

**A new release of radiator-yubikey.** `yubikey-update --cluster site.toml`
does all of it from the admins' machine: see
[Update from GitHub](#update-from-github). The steps by hand follow. Read the
CHANGELOG first: new settings in `site.toml` stay off until you add them. On the
admins' machine, run the new release's `yubikey-turnkey` with the same
`site.toml` and `secrets.toml`, and its package in the packages folder
(`-p`, with Radiator's packages as before). It keeps every secret, and
makes what the new release needs, in a line like this one (1.11.0 to
1.12.0):

```text
secrets.toml: new replicator's SCRAM verifier, rewinder's SCRAM verifier
```

From 1.12.0, there is nothing new to make, and no such line.

Copy the folders, and run `setup.sh` on the primary first (its
`yubikey-db.sh init` brings the database up to date before the other
servers' Radiator needs it), then on the other two, one at a time. Each
installs the new package with its `install.sh`:

```text
== packages
  ..    installing radiator-yubikey 2.5.0 with its install.sh (its output is in /var/log/yubikey-turnkey.log)
```

The package restarts the anycast check and partition mode, so they run
the new scripts. The server's anycast addresses stay on `lo` while the
check restarts, unless its first check fails. An upgrade from 2.1.2 or
older can still take them off once, for 5 to 10 s, because the old script
handles that stop. The routers then send RADIUS and TACACS+ to another
site.

`setup.sh` installs each of its files again, since each names the new
version in its first line. It restarts or reloads a service only when its
files have new settings: a change in more than comments and blank lines.
An upgrade with no new settings leaves Radiator, Patroni and PostgreSQL,
etcd, FRR and the firewall as they are, so the TACACS+ connections that
are open stay open. The anycast check and partition mode restart a
second time only for new settings.

Then `setup.sh --status` on each.

**To 2.4.0**, the upgrade changes the files of the logins and the accounting,
their format and their folder: see
[After upgrading the scripts](#after-upgrading-the-scripts). The old files stay
until you delete them. It also adds the columns for
[platforms of your own](#a-platform-of-your-own) to the database, on the
primary, and the file `/etc/radiator/dictionary.local` on each server. Radiator
restarts once on each server. Use a platform of your own once all three servers
run 2.4.0. Nothing is sent to a syslog server until `site.toml` has
[`[syslog]`](#central-syslog-server).

**To 2.3.0**, the upgrade adds the [change log](#the-change-log) and the
[roles and platforms](#roles-and-platforms) to the database, on the primary,
and restarts Radiator once on each server, for its new query. Access that you
gave before stays as it is. Use roles once all three servers run 2.3.0: in
partition mode, an older one doesn't know a role's command rule.

**From 2.0.2 or older**, the upgrade also sets up the
[service for monitoring](#the-service-for-monitoring) on each server: the
user `yubikey-health`, its sudo rule (with `sudo-rs` where no sudo is
installed), `/etc/radiator/health.conf` and `yubikey-health.socket`. It
also adds etcd's settings to `anycast.conf`, for the cluster's
maintenance, so the anycast check restarts once more. Before the upgrade,
set `shutdown = true` in `site.toml` for each router whose sessions you
shut down by hand with vtysh: a new `frr.conf` would open them again
(see [Turn-key maintenance](#turn-key-maintenance)).

**A server set up by 1.x** runs PostgreSQL 18. This version does not
upgrade it: its `setup.sh` stops on such a server, before it changes
anything. Moving it to the PostgreSQL version in [Versions](#versions) is up
to you. The same holds for each later release that changes PostgreSQL's major
version: it sets up new servers only.

**A newer Radiator** (a new release from Radiator Software): its
packages instead of the old ones in the packages folder, `yubikey-turnkey
-p` again, copy the folders, and `setup.sh` on each server, one at a time.
It installs the newer packages over the old ones (never older ones), keeps
the server's `radiator.conf` (the package's new sample is beside it, as
`radiator.conf.dpkg-dist`), and restarts Radiator:

```text
  ..    radiator 4.31-1: replaced by the folder's 4.31-1+lab1
```

(That is the test's: the same Radiator again, with `+lab1` added to its
version.) A folder copied over the one before keeps the old packages too;
`setup.sh` takes the newest of each.

**Updates.** Ubuntu Server comes with `unattended-upgrades`, which
installs Ubuntu's security updates by itself every day, and with
`needrestart`, which after each `apt` run restarts the services that use
what it replaced. `setup.sh` leaves `needrestart` as Ubuntu has it, and
adds PostgreSQL's apt repository to what `unattended-upgrades` installs
(in `/etc/apt/apt.conf.d/52radiator-yubikey`). So each server also installs
the updates from that repository by itself: PostgreSQL's minor releases,
`libpq5` and Patroni, a new major version of Patroni too. PostgreSQL's next
major version does not come: it is a package of another name.

Each server installs them at its own hour, so two servers never restart
Patroni at the same time. `setup.sh` sets the time of
`apt-daily-upgrade.timer` on each server (in
`/etc/systemd/system/apt-daily-upgrade.timer.d/radiator-yubikey.conf`): one
hour apart from 06:00 UTC, the first server in `site.toml` last (08:00 UTC
with three), each up to 15 minutes later at random.

After an update of PostgreSQL or Patroni, or of a library they use
(OpenSSL, say, or Python), `needrestart` restarts Patroni, which restarts
PostgreSQL. On a standby, it streams again a few seconds later. On the
primary, Patroni stops PostgreSQL and another server takes over. The
primary is then not the first server (`setup.sh --status` warns) until you
[move it back](#move-the-primary-back). (`setup.sh`'s own `apt-get` runs
with `NEEDRESTART_MODE=l`, so that `needrestart` only lists: `setup.sh`
restarts what it installs.)

`needrestart` can miss an update of Patroni itself: it restarts a
program for new files only when they changed more than 2 seconds after the
program started. `unattended-upgrade` installs in steps, so Patroni's
update can come right after a restart for PostgreSQL's. `52radiator-yubikey`
therefore also restarts `patroni@yubikey` after each `apt` run in which
Patroni's package became as new as the running Patroni or newer. The
upgrade lab checks that each server then runs the new Patroni.

Planned updates stay, for a time you choose, and for a new kernel (which
needs a reboot): one server at a time, the primary last:

1. On each standby:

   ```bash
   sudo apt-get update && sudo apt-get upgrade --with-new-pkgs
   sudo /root/turnkey/setup.sh --status     # OK once it streams again
   ```

   `--with-new-pkgs` installs the packages that an upgrade newly needs,
   such as a new dependency of Patroni; without it, `apt-get` keeps that
   upgrade back. If `/run/reboot-required` exists, reboot it, and run
   `--status` again.
2. Move the primary to an updated standby:

   ```bash
   sudo patronictl -c /etc/patroni/yubikey.yml switchover --candidate east2 --force
   ```

3. Update the old primary as in step 1.
4. Move the primary back to the first server, once `--status` says it is
   ready (see [Move the primary back](#move-the-primary-back)).

Not covered yet: Ubuntu's next release, and a new CA.

- `tests/radiator/upgrade.sh` sets up three servers with an older release
  (from its git tag or its release tarball), upgrades them to this
  version, then to a newer Radiator, with a TACACS+ login every second: in
  fifteen runs up to 1.17.0, one missed or none in each upgrade
  (radiator-yubikey's, Radiator's), for a second or two while Radiator
  restarted. Now radiator-yubikey's upgrade leaves Radiator running when
  its files have no new settings: in two runs, none of 38 and 37 logins
  failed. The lab also checks that Patroni isn't reloaded, and the
  firewall isn't loaded again. Then it starts from the second-newest
  builds of PostgreSQL and Patroni, runs `unattended-upgrade` on each
  server in turn, and checks that both moved to the newest build, that
  `needrestart` restarted Patroni, and that the cluster recovered.

### Change a turn-key setup

- **Devices and their platforms, groups to start with, admin subnets,
  partition mode, the firewall:** change `site.toml`, run `yubikey-turnkey` again (it prints
  what it wrote, and `--check` what it would write), copy the folders
  again (`scp -r out/east1/. root@east1.example.com:/root/turnkey/`), and
  run `setup.sh` on each server. A device that is gone from `site.toml`
  keeps its secret in `secrets.toml`, in case it comes back.
- **A group's access:** with `yubikey-db.sh`, on one server, for all three.
  `setup.sh` makes each group of `site.toml` once, and then leaves it as it
  is. To give a group from an older version a role, for every device:
  `yubikey-db.sh -b pg access set netadmins '*' admin` (see
  [Roles and platforms](#roles-and-platforms)).
- **A platform of your own,** for a brand that isn't in the list: add it to `site.toml`, run `yubikey-turnkey` again, copy the folders, and run
  `setup.sh` on each server, the primary first.

  ```toml
  [[platform]]
  name = "acme"
  radius_reply = 'Acme-Admin-Role="<role>"'
  tacacs_rule = "permit service=acme {role=<role> level=<level>}"
  roles = { admin = "superuser", read-only = "viewer" }
  dictionary = """
  VENDOR      Acme   32473
  VENDORATTR  32473  Acme-Admin-Role  1  string
  """
  ```

  A `[[device]]` and `[catch_all]` then take `platform = "acme"`. `setup.sh` makes the platform once, and then leaves it as it is:
  change it with `yubikey-db.sh platform add --update`, on one server, for all three. The `dictionary` lines are different:
  `setup.sh` writes them to `/etc/radiator/dictionary.local` each time they change, and restarts Radiator.
  See [A platform of your own](#a-platform-of-your-own).
- **How long the servers keep the records:** `[logs] keep_months` in
  `site.toml`, then as above. `setup.sh` changes the logrotate file, and
  restarts nothing. With fewer months, the next rotation deletes the older
  files.
- **The central syslog server, its port, its method, or what not to send:**
  `[syslog]` in `site.toml`, then as above (see
  [Central syslog server](#central-syslog-server)). `setup.sh` restarts rsyslog.
- **Another admin:** add the login to `[admin] logins` in `site.toml`, then
  as above, on the primary first. The login has lower-case letters, digits
  and `_`, with single dots between them (`jane.doe`). Give the admin their
  line of `admin/pgpass`. With the same name as their Linux login on the
  servers, `yubikey-db.sh` needs no password there; only the primary can make
  changes that way.
- **One admin less:** take the login out of `[admin] logins`, then as above.
  This takes away the admin's access over the network, but not the database
  login. Remove that on the primary, after its `setup.sh`:
  `sudo -u postgres /opt/radiator-yubikey/yubikey-db.sh -b pg admin remove jane.doe`
  (see [Admins](#admins)). If `site.toml` still has the login, the next
  `setup.sh` adds it again.
- **A device's existing secret or key:** put it in `secrets.toml` (8 to
  128 printable characters, without spaces, quotes, `\`, `#`, `%`, `` ` ``
  or `|`), and run `yubikey-turnkey`. Remove a value to have a new one
  made. New passwords, secrets and keys: see
  [Rotate passwords and keys](#rotate-passwords-and-keys).
- **New certificates for the servers** (they last 825 days; the tool warns
  60 days before): `yubikey-turnkey --renew-certs site.toml`, then copy the
  folders and run `setup.sh` on each server, one at a time.
- **A router not ready, or ready again:** `shutdown = true` in its
  `[[server.router]]`, or the line taken out; then as above. `setup.sh`
  reloads FRR, which keeps the other router's sessions up (see
  [Turn-key maintenance](#turn-key-maintenance)).
- **BFD with a router, off or on again:** `bfd = false` in its
  `[[server.router]]`, or the line taken out; then as above. Sessions that
  are up get the new timers when they next start. A router that still has
  BFD can drop them once, within about 30 s, and they start again. If it
  doesn't, start them again yourself: `sudo vtysh -c 'clear bgp ADDRESS'`
  for each of the router's two addresses.
- **A server's name or addresses:** see
  [Replace a turn-key server](#replace-a-turn-key-server). A server lost
  or broken is set up again with the same ones: see
  [Rebuild a turn-key server](#rebuild-a-turn-key-server).
- **Start over:** `sudo /root/turnkey/setup.sh --reset NAME` (`NAME`: the
  server's host name) stops the services and removes the server's etcd
  data, PostgreSQL cluster, anycast key and `setup.sh`'s state (the
  backups in `/var/backups` stay, and so does the server's
  [maintenance](#turn-key-maintenance)). Then run `setup.sh`: on this
  server alone, while the other two run, it joins them again (see
  [Rebuild a turn-key server](#rebuild-a-turn-key-server)); after
  `--reset` on all three, `setup.sh` on all three makes the database
  anew, without the YubiKeys, which a backup can bring back.

## Health checks

`yubikey-health.sh` checks a running server and its cluster in a few
seconds, and changes nothing. It works on every setup in this guide: one
server, two database servers, three sites set up by hand, and the turn-key
setup. It checks what it finds on the server, and prints a table, or the
output of a monitoring plug-in: for Nagios (and the tools that run Nagios
plug-ins, such as Icinga), or for Checkmk. Its [service for
monitoring](#the-service-for-monitoring) answers a monitoring host's poll
over the network with the same checks, without root, and sends no secret.

### What it checks

Each check is a row: a state (`OK`, `WARNING`, `CRITICAL` or
`UNKNOWN`), a value and a detail. A check of something the server doesn't
have, such as Patroni or FRR, has no row. The checks run at the same time,
each with a time limit, so a run ends within about 8 seconds even when
something doesn't answer (within NRPE's default limit of 10). The
thresholds are settings (see
[`yubikey-health.sh`](#yubikey-healthsh)); their defaults are in
brackets.

| Check | `WARNING` | `CRITICAL` |
|---|---|---|
| `RADIUS`: a login at 127.0.0.1 with a service account's password, and its time | Slower than `LOGIN_WARN` (500 ms) | Refused, no answer, or slower than `LOGIN_CRIT` (2000 ms) |
| `TACACS+`: a login and the session's authorization, as a network device makes them, and their time | As `RADIUS` | As `RADIUS` |
| `Radiator`: the service runs, and listens on its ports at 127.0.0.1 and at the anycast addresses | | Not running, or not listening |
| `BGP`: FRR's sessions that are up, of those not shut down on purpose | A session is down; every session is shut down on purpose; maintenance mode is on | No session is up, out of maintenance mode; FRR doesn't answer |
| `anycast`: the anycast addresses advertised, the last check, the check's key | The last check was more than 60 s ago; a renewal of the key hasn't worked; the addresses are withdrawn in maintenance mode | The addresses are withdrawn; the check isn't running; less than a week of OTPs is left |
| `Patroni`: each member's role, state and lag, the primary, pending restarts | Another server isn't streaming, is missing, or is more than `LAG_WARN` (16 MB) behind; a restart is pending; Patroni is paused; on the turn-key setup, the primary isn't the first server (it then says whether the first server can take it back, as [`setup.sh --status`](#check-a-turn-key-server) does) | No primary; this server isn't running or streaming; a server is more than `LAG_CRIT` (1024 MB) behind; this server's Patroni doesn't answer |
| `PostgreSQL`: accepting connections; its role, its replication and its connections; its version | A standby isn't streaming, or is more than `LAG_WARN` behind; without Patroni, a replication slot that no standby uses; more than `CONN_WARN` (80%) of `max_connections` in use | Not accepting connections; more than `LAG_CRIT` behind; more than `CONN_CRIT` (90%) in use |
| `etcd`: the health of each member | A member is down | No quorum |
| `partition`: [partition mode](#partition-mode) | In partition mode; the copy isn't updated | The service isn't running |
| `backups`: the [automatic backups](#automatic-backups) | The newest is more than 26 hours old; the last one failed; the daily timer is off | |
| `syslog`: the records on their way to the [central syslog server](#the-syslog-check), with `SYSLOG` in the settings | Records wait, and none was sent in the last 5 minutes; the server hasn't answered for 5 minutes; rsyslog doesn't run or doesn't send; records were thrown away | Never: the logins don't need the syslog server |
| `disk`: the space used on `/`, where PostgreSQL keeps its data, and on `/var/log` when that is a file system of its own | More than `DISK_WARN` (80%) | More than `DISK_CRIT` (90%) |
| `load`: the 5-minute load average, for each processor | More than `LOAD_WARN` (2) | More than `LOAD_CRIT` (4) |
| `memory`: the memory in use (from `MemAvailable`), and the swap | More than `MEM_WARN` (90%) | More than `MEM_CRIT` (95%) |
| `clock` | Not synchronized (NTP) | |
| `uptime`: the time since the server started | | |

A row is `UNKNOWN` when the check can't tell, such as a check that needs
root, run as another user. The whole result is the worst row:
`CRITICAL`, then `WARNING`, then `UNKNOWN`.

### Run a health check

```bash
sudo /opt/radiator-yubikey/yubikey-health.sh
```

On East1 of a turn-key setup:

```text
east1: OK - all 15 checks pass

CHECK       STATE  VALUE           DETAIL
RADIUS      OK     14 ms           svc.anycast-east1 at 127.0.0.1:1812: ACCEPT
TACACS+     OK     21 ms           svc.anycast-east1 at 127.0.0.1:49: PASS
Radiator    OK     listening       on UDP 1812 and 1813, TCP 49, at 127.0.0.1, 192.0.2.153, 2001:db8:153::153
BGP         OK     2 of 2 up       192.0.2.1 Established, 2001:db8:31::1 Established
anycast     OK     advertised      advertised since 2026-10-16 13:46:05 UTC; last check: ACCEPT in 32 ms; TACACS+ PASS in 18 ms, 2 s ago
Patroni     OK     Leader          east1 Leader; east2 Quorum Standby, lag 0 MB; west Quorum Standby, lag 0 MB
PostgreSQL  OK     primary         accepting connections; standbys: east2 streaming 0 MB behind, west streaming 0 MB behind; 7 of 100 connections; ...
etcd        OK     3 of 3 healthy  east1 east2 west
partition   OK     normal mode     normal mode since 2026-10-16 13:46:12 UTC; the copy: 4 YubiKeys, updated 13:51:12
backups     OK     ok              the newest backup is 5 h old, 7 of 7 kept
disk        OK     35% used        / 35% used, 65 GiB free
load        OK     0.40            0.47, 0.40, 0.53 (1, 5 and 15 minutes), 4 processors
memory      OK     15% used        1.1 of 7.6 GiB in use; swap: 0.0 of 2.0 GiB in use
clock       OK     synchronized    by NTP
uptime      OK     8 days          up 8 days, 9 hours
```

The first line sums it up: `OK`, or the problems, the worst first, such
as `east1: WARNING - BGP: 192.0.2.1 Established, 2001:db8:31::1 Active`.
(The PostgreSQL row ends with PostgreSQL's version.) It exits with 0
(`OK`), 1 (`WARNING`), 2 (`CRITICAL`) or 3 (`UNKNOWN`), in every
format.

**The logins.** By default they use what the anycast check uses: the
secret and TACACS+ key of Radiator's `<Client 127.0.0.1>`, from
`/etc/radiator/anycast.conf`, and the check's service account
(`svc.anycast-` and the host name), with its password from
`/var/lib/yubikey-anycast/tacacs`. Over RADIUS, it logs in with that
password (PAP), which `radiator-groups.example.conf`'s Handler for
`svc.anycast-*` users from this server takes. The turn-key setup, and
[anycast](#set-up-anycast-on-each-server) with TACACS+, have all of this.
Elsewhere, such as on one server with SQLite, put the secret in the
settings, `/etc/radiator/health.conf`, and an account if you have one:

```bash
sudo install -m 0600 /opt/radiator-yubikey/yubikey-health.example.conf /etc/radiator/health.conf
sudoedit /etc/radiator/health.conf      # SECRET, and ACCOUNT and PASSWORD
```

An account of your own is a [service account](#service-accounts) in a
group with access to device group `localhost`. Unlike the anycast
check's, its logins go to `logins.log`.

```bash
sudo ./yubikey-db.sh service add svc.monitor --generate
sudo ./yubikey-db.sh group add monitor
sudo ./yubikey-db.sh member add monitor svc.monitor
sudo ./yubikey-db.sh access set monitor localhost 1
```

Without an account (with `radiator.example.conf` alone, for example), the
RADIUS check sends a Status-Server request (RFC 5997) instead, which
Radiator answers for each `<Client>` by default. It shows that Radiator
answers, but not that it reaches the database. With a TACACS+ key but no
account, the `TACACS+` row says `UNKNOWN`: set `ACCOUNT` and
`PASSWORD`, or add `TACACS+` to `SKIP`. The check never shows a
secret or a password.

### The syslog check

With `[syslog]` in `site.toml`, rsyslog sends each login and each
accounting record to your syslog server. This check says whether they
leave. It reads rsyslog's own counters in `/var/log/yubikey-syslog.stats`,
which rsyslog writes once a minute. It needs no root. It never sends
anything to the syslog server, so a poll leaves no line in its log.

```text
CHECK   STATE  VALUE      DETAIL
syslog  OK     0 waiting  relp to syslog.example.com, port 10514: connected
```

With the syslog server away for 5 minutes:

```text
CHECK   STATE    VALUE         DETAIL
syslog  WARNING  2996 waiting  2996 waiting, and none sent in the last 5 minutes (logins 1, tacacs 2995; systemctl status rsyslog); tcp to syslog.example.com, port 10514: no connection open
```

The records wait on this server, in memory and then on its disk. When the
server is back, rsyslog sends them, and the row is `OK` again within a
minute. The files in `/var/log/radiator/records` have every record, sent or
not.

What the row says, and what to do:

| Text and what to do |
|---|
| **`connected`, `no connection open`, `no connection yet`**<br>Whether a TCP connection to the server is open now. With nothing waiting, no connection is no fault: rsyslog connects when it has a record to send. With `relp`, one record of each type can still wait for the next one without showing here. |
| **`connected, but not to port 10516`**<br>With a port for each kind of record, one of them has no connection. It gets one with the first record of its kind. |
| **`cannot look up its address`**<br>This server finds no address for the syslog server's name. Check its DNS. |
| **`N waiting, and none sent in the last 5 minutes`** (`WARNING`)<br>The server is away, refuses the connection, or its certificate has another name. With `connected` after it, the server takes the connection but doesn't answer: look at its syslog service. `systemctl status rsyslog` shows rsyslog's last errors. In the brackets: how many records of each kind wait. |
| **`connected, but no answer for 5 minutes or more`** (`WARNING`)<br>The server, or the network to it, went away without closing the connection. rsyslog counts the records as sent. After about 15 minutes TCP gives up, and the row says `no connection open`. Then rsyslog connects again when it has the next record. RELP also sends the lost ones again. Over `tcp`, those since the break are lost at the server. |
| **`N thrown away since rsyslog started: a queue was full`** (`WARNING`)<br>The outage was so long that the queue on the disk was full. The records are in the files of `/var/log/radiator/records`, but the syslog server will not get them. N can be a few too high. The warning stays until rsyslog starts again: `sudo systemctl restart rsyslog`, once the server is back. |
| **`no counters in ...`, or `the newest counters in ... are N min old`** (`WARNING`)<br>rsyslog doesn't run, or doesn't send. It writes the first counters about a minute after it starts. So after a reboot, or a stop of more than 3 minutes, the row warns until they come, also when all is well. |
| **`nothing tells whether the records arrive`**<br>With `udp`. UDP has no answer, so the check sees only that rsyslog sent them. |

**What it can't see.** Over `tcp` and `tls`, the server never says that it
has a record: a server that takes the connection and drops the records
looks fine.

With `relp`, the server answers for each record. But rsyslog sends up to
about 300 records ahead of the answers, and counts them as sent. So a server
that hangs with its connection open looks fine at first. When more records
than that have come, they wait, and the row warns after 5 minutes. With few
records a minute it may not warn: about every 10 seconds rsyslog connects
again, and counts one more record as sent. If rsyslog restarts while the
server hangs, it doesn't send the unanswered records again. They are in the
files of `/var/log/radiator/records`.

### Monitor with Nagios or Icinga

`-f nagios` prints one line, as a Nagios plug-in does:

```text
YUBIKEY WARNING - BGP: 192.0.2.1 Established, 2001:db8:31::1 Active | radius=14ms;500;2000;0 tacacs=21ms;500;2000;0 bgp_up=1;;;0;2 ...
```

After the dash come the problems, the worst first (or `all 15 checks
pass`). After the `|` come the measurements, as performance data, each
with its thresholds: the logins' times, the BGP sessions up, the lag of each
standby, the connections, etcd's healthy members, the records that wait for
the syslog server (`syslog_waiting`), the disk, the load and the memory. The
disk has a third one, `disk_log`, when `/var/log` is a file system of its own.

Run it as root, through NRPE or SSH. **With NRPE** on the server, allow
its user, `nagios`, that one command, and add the command to NRPE:

```bash
echo 'nagios ALL=(root) NOPASSWD: /opt/radiator-yubikey/yubikey-health.sh -f nagios' \
    | sudo tee /etc/sudoers.d/yubikey-health-nrpe >/dev/null
sudo chmod 0440 /etc/sudoers.d/yubikey-health-nrpe
echo 'command[yubikey_health]=/usr/bin/sudo -n /opt/radiator-yubikey/yubikey-health.sh -f nagios' \
    | sudo tee /etc/nagios/nrpe.d/yubikey-health.cfg >/dev/null
sudo systemctl restart nagios-nrpe-server
```

On the Nagios server, the service's command is then
`check_nrpe -H east1.example.com -c yubikey_health`. **With SSH**, give
the user that Nagios logs in as the same sudo rule, and use
`check_by_ssh -H east1.example.com -C 'sudo -n /opt/radiator-yubikey/yubikey-health.sh -f nagios'`.

### Monitor with Checkmk

`-f checkmk` prints a line for each check, as a Checkmk *local check*:
its state (0 to 3), its service name in double quotes, its metrics (`-`
for none), and its text.

```text
0 "radiator-yubikey RADIUS" radius=14;500;2000;0 14 ms: svc.anycast-east1 at 127.0.0.1:1812: ACCEPT
1 "radiator-yubikey BGP" bgp_up=1;;;0;2 1 of 2 up: 192.0.2.1 Established, 2001:db8:31::1 Active
```

The Checkmk agent on Linux runs each program in
`/usr/lib/check_mk_agent/local/` (as root, by default), and Checkmk makes a
service of each line. A program in a subfolder named for a number of
seconds runs that often instead, and the agent keeps its output in between.
On each server:

```bash
sudo install -d /usr/lib/check_mk_agent/local/60
printf '#!/bin/sh\nexec /opt/radiator-yubikey/yubikey-health.sh -f checkmk\n' \
    | sudo tee /usr/lib/check_mk_agent/local/60/yubikey-health >/dev/null
sudo chmod 0755 /usr/lib/check_mk_agent/local/60/yubikey-health
```

Then let Checkmk discover the server's new services.

### Run it as another user

Some checks need root: BGP (`vtysh`), the anycast check, etcd (with
etcd's key), partition mode and the backups (their `status` commands), and
without Patroni, PostgreSQL's role and connections (as `postgres`). Run as
another user, each of these says `UNKNOWN` and `needs root`: leave them out
with `SKIP` in the settings, or run the check as root, through sudo, as
above. The logins then need the secret, the key and an account in a
settings file that this user can read (`-c FILE`), and on the turn-key
setup, Patroni's REST API needs `PATRONI_URL` and
`PATRONI_CA=/etc/radiator/pg-ca.crt`. A user who can't read
`/etc/radiator/health.conf` (on the turn-key setup, only root and the
service can) runs without it: the logins then say `needs root`. The
[service for monitoring](#the-service-for-monitoring) runs as another
user, with one sudo rule for these checks.

### The service for monitoring

A monitoring host can also poll each server over the network, on TCP
port 4812, with no agent, NRPE or SSH login on the server. One poll gives
the state of the server's whole stack, as `yubikey-health.sh` checks it,
in the format that the poll asks for.

- **No secret crosses the network.** The server makes the RADIUS and
  TACACS+ logins itself, at 127.0.0.1. The answer holds no secret,
  password or key.
- **Not as root.** For each poll, `yubikey-health.socket` starts
  `yubikey-health@.service`, which runs `yubikey-health.sh --serve` as
  the user `yubikey-health`, a system user without a shell or a home. It
  reads its settings in `/etc/radiator/health.conf` (mode `0640`, owner
  `root:yubikey-health`). For the checks that need root, it makes one
  `sudo` call, which `/etc/sudoers.d/yubikey-health` allows:
  `yubikey-health.sh --root` runs the read-only commands of the BGP,
  anycast, maintenance mode, etcd, partition and backups checks, and
  prints their results. `--root` reads no settings and nothing from the
  client.
- **Only the hosts you list.** The socket and the script each have a list
  of the addresses and subnets that may poll: the socket's
  `IPAddressAllow`, where systemd drops the others before they connect,
  and the script's `ALLOW`, which holds alone where systemd can't filter
  (in some containers). Both start with `127.0.0.1` and `::1`. Any
  other address gets no answer, and the journal says so
  (`journalctl -u 'yubikey-health@*'`).
- **A poll can't hold it.** The script reads one line of 16 characters at
  most, within 2 seconds, and never passes what the client sends to a
  command. A poll ends within 30 seconds. At most 4 run at once, 2 from one
  address.
- **What the answer leaves out.** The service makes no database login: the
  `PostgreSQL` row shows no connections (`its connections: needs root`),
  and without Patroni, no role. Without the sudo rule, the `BGP`,
  `anycast`, `etcd`, `partition` and `backups` rows say `UNKNOWN`
  (`needs root`): leave them out with `SKIP`, and the service makes no
  sudo call. sudo logs each call it makes.

A poll is one line: `table`, `nagios` or `checkmk`. An empty line, or
none within 2 seconds, gets the table. `--poll` sends it, prints the
answer, and exits with its state, as a Nagios plug-in does. Copy
`yubikey-health.sh` to the monitoring host: there it needs only bash and
coreutils, no settings and no root.

```bash
yubikey-health.sh --poll east1.example.com -f nagios
```

```text
YUBIKEY OK - all 15 checks pass | radius=14ms;500;2000;0 tacacs=21ms;500;2000;0 bgp_up=2;;;0;2 ...
```

With no answer (the service is off, the host isn't in the list, or a
firewall drops the poll), it says so, as `UNKNOWN`, with exit status 3.
`HOST:PORT` gives another port; an IPv6 address with a port goes in
brackets: `[2001:db8:31::31]:4812`. With `-f checkmk`, it prints the
header of a local section first (`<<<local:sep(0)>>>`), as a Checkmk
datasource program does.

**Nagios and Icinga:**

```text
define command {
    command_name  check_yubikey
    command_line  /usr/local/lib/nagios/plugins/yubikey-health.sh --poll $HOSTADDRESS$ -f nagios
}
```

**Checkmk:** a datasource program for each server (Setup > Agents >
Other integrations > Individual program call instead of agent access), with
this command line. Each check is then a service: `radiator-yubikey RADIUS`,
`radiator-yubikey BGP` and so on.

```text
/usr/local/bin/yubikey-health.sh --poll <IP> -f checkmk
```

**On the turn-key setup,** `setup.sh` sets the service up on each server,
and `[monitoring]` in `site.toml` lists the monitoring hosts (see
[How the turn-key setup works](#how-the-turn-key-setup-works)).
`out/monitoring.md` gives each server's addresses, and the lines for Nagios
and Checkmk.

**Set it up by hand** on each server (one server, two servers, or three
sites set up by hand), with the package installed:

1. The user, and the sudo rule. `visudo -c` checks it: while a file in
   `/etc/sudoers.d` is wrong, sudo refuses everyone.

   ```bash
   sudo useradd --system --user-group --no-create-home --home-dir /nonexistent \
       --shell /usr/sbin/nologin yubikey-health
   sudo install -m 0440 /opt/radiator-yubikey/yubikey-health.sudoers /etc/sudoers.d/yubikey-health
   sudo visudo -c
   ```

2. The settings, for the group `yubikey-health` (or the group and mode of
   the `health.conf` you have: `sudo chgrp yubikey-health` and
   `sudo chmod 0640`). That user can't read the anycast check's files:
   give it the logins (`SECRET`, `TACACS_KEY`, `ACCOUNT` and
   `PASSWORD`) and the anycast addresses (`ADDRESSES`), and on three
   sites, Patroni's REST API (`PATRONI_URL`, `PATRONI_CA`,
   `PATRONI_MEMBERS`, `USUAL_PRIMARY`). Add the monitoring hosts to
   `ALLOW`.

   ```bash
   sudo install -m 0640 -g yubikey-health /opt/radiator-yubikey/yubikey-health.example.conf /etc/radiator/health.conf
   sudoedit /etc/radiator/health.conf     # ALLOW="127.0.0.1 ::1 192.0.2.50", and the logins
   ```

3. The same hosts in the socket's list, in a drop-in, and another port if
   you need one (`ListenStream=`, then `ListenStream=PORT`). Then start
   the socket, and poll it on the server:

   ```bash
   sudo systemctl edit yubikey-health.socket       # [Socket], then IPAddressAllow=192.0.2.50
   sudo systemctl enable --now yubikey-health.socket
   /opt/radiator-yubikey/yubikey-health.sh --poll 127.0.0.1
   ```

4. Let the monitoring hosts through your firewall, to TCP port 4812 on the
   server's own addresses.

## Security

- **The database holds every user's AES key.** Anyone who can read it can
  copy the YubiKeys. The SQLite file is mode `0640`, readable by root and
  `radiator` only. In PostgreSQL, only `yubikey_admin` members (the
  [admins](#admins)) and the `radiator` role can read the table.
- **Exports, CSV files and backups hold every AES key in clear text.**
  Encrypt them (`export - | gpg -e ...`), keep CSV files at mode `0600`, never
  commit them or attach them to tickets, and delete them with `shred -u`. The
  script warns about a CSV file that all users can read.
- **A filled-in copy of `yubikey-db-user.example.sh` holds an AES key.** Keep
  it at mode `0700`, outside the repository, and `shred -u` it when done.
- **Replace the package's sample `radiator.conf`** (it accepts every login
  from 127.0.0.1) and give every RADIUS client its own long random secret.
- **`Trace 4` writes every user's AES key and PIN hash to Radiator's log**
  (the `AuthSQLYUBIKEY read:` lines). Use it only on a test server with test
  keys, and delete the log afterwards. `radiator.example.conf` uses `Trace 3`.
- **Keep `Require2Factor`** unless you mean OTP-only logins for everyone:
  without it, the PIN is optional.
- **`/etc/radiator/conf.d/yubikey.conf` holds Radiator's database password**
  for a remote PostgreSQL: mode `0640`, owner `root:radiator`. `~/.pgpass`
  must be mode `0600`.
- **Remote PostgreSQL**: `hostssl` lines for single addresses in
  `pg_hba.conf`, `scram-sha-256` passwords, and `sslmode=verify-full` on the
  clients, so a server without your CA's certificate is refused.
- **A standby holds every AES key too**, and the `replicator` role can copy
  the whole database: protect both database servers alike, and keep
  `~postgres/.pgpass` at mode `0600`.
- **Three sites:** each server holds every AES key, so protect all three
  alike. Any certificate signed by the cluster's CA can change which server
  is the primary, through etcd: use that CA only for these three servers and
  keep `ca.key` offline. `/etc/patroni/yubikey.yml` holds the replication,
  rewind and REST API passwords: mode `0640`, owner `root:postgres`.
  Patroni's REST API answers health checks without a password but takes
  commands, such as a switchover, only with it; open port 8008 only to the
  three servers and your monitoring.
- **Partition mode:** the copy, `/var/lib/yubikey-partition/keys.db`,
  holds every AES key, like the database: mode `0640`, owned by `radiator`.
  `yubikey-cluster.conf` holds Radiator's database password (mode `0640`,
  owner `root:radiator`); partition mode uses that login to copy counters
  back. See [the risks](#how-partition-mode-works) of using the copy.
- **Anycast:** `/var/lib/yubikey-anycast/key` holds a working login, the
  check's PIN and AES key, and `/var/lib/yubikey-anycast/tacacs` the
  password of its TACACS+ service account: mode `0600`, root only.
  Radiator accepts the check's users (`anycast-*`, and `svc.anycast-*` in
  `radiator-groups.example.conf`) only from 127.0.0.1, because of the
  `<Handler>` clauses for them; keep those before the ones for everyone
  else. `/etc/radiator/anycast.conf` holds the secret and TACACS+ key of
  `<Client 127.0.0.1>`: mode `0600`. Radiator's PostgreSQL role may run the
  function `anycast_renew`, which gives the key of an `anycast-*` user a new
  private ID and AES key (and nothing else); since that role can already
  read every AES key, it lets it do little more than log in as the check
  from a Radiator server. For maintenance, the check's service may run
  `vtysh` and change `/etc/frr/frr.conf`, and with `ETCD_ENDPOINTS` it
  reads etcd with the server's etcd certificate. Each router accepts only the two
  anycast routes from its server. If your routers require BGP passwords,
  FRR sets them with `neighbor ADDRESS password` (the test doesn't use
  them).
- **Groups and TACACS+:** the files in `/etc/radiator/clients.d` hold every
  device's RADIUS secret and TACACS+ key: mode `0640`, owner
  `root:radiator`. Radiator's TACACS+ has no TLS, only the key's
  obfuscation: long random keys, and TACACS+ only on your management
  network. Service accounts' passwords are salted SHA-512 `{crypt}` hashes;
  in PostgreSQL, Radiator's role can read only those hashes (with the names
  and `active`) and the view `access_replies`, and change nothing in the
  group tables. Keep the two `Authorize-Only` Handlers of
  `radiator-groups.example.conf` before the others: the first works around
  Radiator answering a refused TACACS+ authorization with a packet devices
  take for an error (which some then treat as allowed), the second refuses
  `Authorize-Only` from RADIUS clients, which would otherwise get an
  account's reply attributes without a password. A RADIUS client can't send
  `YubiKey-Via`, which marks TACACS+ requests (its number can't be carried
  in a RADIUS packet).
- **Turn-key setup:** `secrets.toml` holds every password and key of the
  deployment and the cluster's CA key, and `out/` copies of them: keep both
  where only you can read them (the tool makes them mode `0600` and `0700`),
  back up `secrets.toml`, and don't send `devices.md` (every device's
  secret and key) further than needed. Each server's folder holds only
  what that server needs; the first server's also holds the anycast
  checks' keys of all three, to load them. `setup.sh` keeps a copy of the
  server's settings and secrets in `/etc/yubikey-turnkey` (root only).
  The admins' passwords reach the servers only as SCRAM verifiers. Its
  firewall leaves outgoing traffic open.
- **Automatic backups** hold every AES key, encrypted for the backups'
  certificate: only its private key decrypts them, so keep it off the
  servers, in two places, with its passphrase apart from it. The servers
  keep them readable by the group `adm`, for the admins to fetch. A
  decrypted dump holds every AES key in clear: `shred -u` it after a
  restore. `restore` brings back what the backup had, also YubiKeys or
  accounts disabled since: it lists them (`enabled again`).
  `secrets.toml.cms` is encrypted for the same certificate.
- **The service for monitoring** (`yubikey-health.socket`) runs as the
  user `yubikey-health`, not as root. `/etc/radiator/health.conf` gives it
  the anycast check's RADIUS secret, TACACS+ key and service account
  password: mode `0640`, owner `root:yubikey-health`. That account logs
  in only from the server itself. The sudo rule lets that user run one
  command as root, `yubikey-health.sh --root`, which runs fixed,
  read-only commands, and reads no settings and no input. The answer holds
  no secret. Only the addresses in the socket's `IPAddressAllow` and the
  script's `ALLOW` get an answer: keep both lists to your monitoring
  hosts, and the port closed to others in the firewall.
- **The records** (`/var/log/radiator/records`) say who logged in where, and
  hold the commands as the devices sent them, with a password that somebody
  typed in one. The folder is `radiator:adm`, mode `2750`, and the files are
  mode `0640`.
- **The records on the network:** the logins and commands go to the
  [syslog server](#central-syslog-server) in clear text with `udp`, `tcp`, and
  `relp` without `ca`. Use TLS. Limit who may read them there too.
- rsyslog's user, `syslog`, is in the group `adm`, which may read the records.
  With TLS, it may also read the server's own key, in
  `/etc/rsyslog.d/radiator-yubikey`.
- **Updates are signed.** `yubikey-update` installs a release as root, so it takes
  only one that carries a signature from a key in
  `/opt/radiator-yubikey/release-signers`, a file that only root can change. The
  private key is the maintainer's, with a passphrase, and is not on GitHub.
- **A database admin can make Radiator run a program.** Radiator runs the
  reply attribute `Exec-Program` as a command on its server, as the user
  `radiator`. `access set` and `platform add` refuse it; 2.3.0 and older took
  it. But an admin of the database can still write it with `psql`. So make
  only those an admin who may also have that much on the servers. To look for
  one that is there already:
  `yubikey-db.sh access list | grep Exec-Program`.
- The scripts pass AES keys and PINs to `sqlite3` and `psql` through their
  input, never on a command line, and quote every value. PINs are stored as
  salted SHA-512 `{crypt}` hashes (`-H clear` stores plain text, if something
  else must read it).

## Troubleshooting

Start with `verify` for the user: if it accepts the login and Radiator
doesn't, the problem is in Radiator's configuration or the network.

| Symptom | Cause and fix |
|---|---|
| `radpwtst` prints `No reply` | Radiator isn't running (`systemctl status radiator`), the port is wrong (`radpwtst` defaults to 1645: add `-auth_port 1812`), the client's address isn't in a `<Client>` block, or the secret is wrong. A wrong secret is dropped without a log line. |
| Radiator logs `Replay attack detected` | That OTP, or a newer one from the YubiKey, was already used. Touch the YubiKey again. |
| Radiator logs `Bad static password` | Wrong PIN, no PIN typed with `Require2Factor` set, or the user has no stored PIN while `Require2Factor` is set (Radiator always rejects an empty stored PIN). |
| Radiator logs `Bad Yubikey password` | The OTP doesn't decrypt with the stored AES key. Check with `verify`, and load the key from the `ykman` output again with `add --update`. |
| Radiator logs `Bad Yubikey Secret-Id` | The stored private ID isn't the YubiKey's. Load it again with `add --update`. |
| Radiator logs `Yubikey is not active` | The YubiKey is disabled: `enable` it. |
| Radiator logs `Yubikey secret not found in database` | No row has that username and public ID, the public ID isn't 12 characters, or Radiator can't reach the database (look for `Could not connect` above it in `radiator.log`). |
| Radiator logs `Could not connect to SQL database` | Check `DBSource`, `DBAuth`, the network and `pg_hba.conf`. With the configuration from `config`, Radiator tries again after 2 seconds (`FailureBackoffTime`); a configuration without that line waits 600 seconds, so after fixing it, `sudo systemctl restart radiator`. |
| Radiator logs `Could not connect ... session is read-only` | That server is a standby. Normal for the standby when both servers are listed. If every server says so, no server is the primary: promote the standby (see [Fail over](#fail-over)). |
| Radiator logs `No database server accepts writes: trying again in 0.5 s` | No server accepts writes, but they all answer: the primary is being switched over or restarted. Radiator holds logins for up to 5 s. If it goes on, no server is the primary: promote the standby (see [Fail over](#fail-over)), or check Patroni (three sites). |
| Radiator logs `Could not connect to any SQL database` | No listed server accepts writes (for the YubiKey check), or takes a connection (for the service-account and group checks). Logins are rejected (not ignored) until one does; Radiator tries again every 2 s. A configuration without `config`'s hooks adds `Request is ignored`. |
| Radiator logs `counter violation` and `Access ignored ... Database update failed` | The same OTP arrived twice at the same moment (a retransmission, two Radiator servers, or a replay attempt). The first was accepted; the second gets no answer. If it happens without a reason, find where the second request came from. Right after a `do failed for 'update yubikeys ...` line about a lost connection (in a switchover, for example), the database refused Radiator's second save of the same login: write the clause again with `config` and run `init` (see [After upgrading the scripts](#after-upgrading-the-scripts)). |
| `journalctl -u yubikey-partition` shows `copy: cannot read this server's PostgreSQL` | Normal while Patroni stops or starts PostgreSQL, for example on a former primary that is cut off; the copy is updated again when it runs. Otherwise check `sudo -u postgres psql -d yubikey`. |
| Partition mode stays on after the network is back | The primary can't be reached with Radiator's login in `yubikey-cluster.conf` (its `DBSource`, `DBAuth`, `pg_hba.conf`). See `journalctl -u yubikey-partition`; `sudo ./yubikey-partition.sh leave` shows the error. |
| Radiator logs `attempt to write a readonly database` in partition mode | `radiator` must own the copy and its folder: `sudo chown -R radiator:radiator /var/lib/yubikey-partition`. |
| `yubikey-anycast.sh check` prints `ACCEPT ..., but Radiator does not listen on 192.0.2.153 ...` | `BindAddress` doesn't list the anycast addresses, or Radiator logged `Could not bind authentication socket: Cannot assign requested address` at its start (it then runs without them): set `ip_nonlocal_bind` ([Set up anycast on each server](#set-up-anycast-on-each-server), step 2) and restart Radiator. |
| `yubikey-anycast.sh check` prints `NO REPLY within 3 s` | The `SECRET` in `/etc/radiator/anycast.conf` isn't the one of `<Client 127.0.0.1>` (Radiator drops the request without a log line). |
| `yubikey-anycast.sh check` prints `NO REPLY: Connection refused` | Radiator isn't running, or `BindAddress` doesn't list 127.0.0.1. |
| `yubikey-anycast.sh check` prints `REJECT ...: Yubikey secret not found in database` | The check's key isn't in the database (run the `enroll` line of step 5 again), or Radiator can't reach the primary. |
| `yubikey-anycast.sh check` prints `REJECT ...: Replay attack detected` | The counter file is older than the database, for example restored from a backup. The running check skips ahead by itself after a few checks; or make a new key with `enroll`. |
| `yubikey-anycast.sh check` prints `...; TACACS+ FAIL ...: No such user` | The check's service account isn't in the database, or is disabled, or none of its groups may log in to device group `localhost`: `./yubikey-db.sh -b pg access check svc.anycast-west localhost` says which. |
| `yubikey-anycast.sh check` prints `...; TACACS+ FAIL ...: Bad Password` | The database has another password for the check's service account than `/var/lib/yubikey-anycast/tacacs`. Stop the check, then `sudo ./yubikey-anycast.sh enroll-tacacs \| ./yubikey-db.sh -b pg service password svc.anycast-west`. |
| `yubikey-anycast.sh check` prints `...; TACACS+ BAD REPLY ... (wrong TACACS_KEY?)` | `TACACS_KEY` in `/etc/radiator/anycast.conf` isn't the `TACACSPLUSKey` of `<Client 127.0.0.1>`. |
| `yubikey-anycast.sh check` prints `...; TACACS+ NO REPLY: Connection refused` | Radiator has no `<ServerTACACSPLUS>` (`radiator.example.conf` has none; `radiator-groups.example.conf` has), or `BindAddress` doesn't list 127.0.0.1. |
| The check logs `cannot renew the key: the database has no function anycast_renew` | Run `./yubikey-db.sh -b pg init` once, as an admin, against the primary. |
| The check logs `cannot renew the key: psql: error: ...` | It couldn't reach the primary with Radiator's login from `yubikey-cluster.conf` (or `yubikey.conf`): check that Radiator's password is on its first `DBAuth` line. It tries again an hour later. |
| The check logs `cannot renew the key: Radiator's database ... isn't PostgreSQL` | Renewing needs PostgreSQL: replace the key by hand with `enroll` (see [Run anycast](#run-anycast)). |
| `yubikey-anycast.sh check` says `a renewal of the key isn't finished` | A renewal's answer from the database was lost. Run `sudo ./yubikey-anycast.sh renew` (with the check stopped) or start the check: either finishes it with the same key. |
| `yubikey-anycast.sh: error: net.ipv4.ip_nonlocal_bind is not 1` | Step 2 of [Set up anycast on each server](#set-up-anycast-on-each-server). |
| A server that works has no BGP session up, and the router no route from it | `sudo ./yubikey-anycast.sh maintenance status`: in maintenance (its own or the cluster's), BGP stays shut down until `maintenance off` (`--cluster` for the cluster's). |
| The check says `advertised`, but the router has no route | On the server, `sudo vtysh -c 'show bgp summary'`: a session that isn't `Established` (firewall, AS numbers, addresses), or `(Policy)`, which means a route map is missing. |
| BGP over IPv4 comes up and drops again every few seconds, and the router says `Echo Function Failed` for BFD | The router uses BFD echo, as Cisco IOS does by default for IPv4, and the server doesn't return the packets. On a turn-key server, run `yubikey-turnkey` 2.1.2 or later and `setup.sh`. On a server set up by hand, add the lines `bfd`, ` profile RADIUS-NO-ECHO`, `  echo receive-interval disabled`, ` exit` and `exit` before `router bgp` in `/etc/frr/frr.conf`, and ` neighbor ADDRESS bfd profile RADIUS-NO-ECHO` after each ` neighbor ADDRESS bfd`. Then run `sudo /usr/lib/frr/frr-reload.py --reload /etc/frr/frr.conf` (from `frr-pythontools`). |
| BGP drops now and then, over IPv4 and IPv6, with one router or both of a pair, and `sudo vtysh -c 'show bfd peers'` says `control detection time expired` | BFD packets don't arrive. With a pair of Cisco Nexus switches and a vPC, one switch can get the packets meant for the other. Set `bfd = false` for both routers in `site.toml` (2.1.3 or later), then run `yubikey-turnkey` and `setup.sh`. |
| With groups, Radiator logs `Access rejected for alice: No such user` after her YubiKey or password was accepted | None of her groups may use the device's group, or her account isn't active: `sudo ./yubikey-db.sh access check alice DEVICE_GROUP`. Or no database server took the group check's connection: `Could not connect to any SQL database` comes just before. The device group is the `Identifier` of the `<Client>` the device matched. |
| `access check` says that a role `has no name on junos` (or another platform), and the device refuses the login | The devices of that platform have their own name for the role: `sudo ./yubikey-db.sh role name ROLE junos NAME` (see [Roles and platforms](#roles-and-platforms)). |
| A device with no platform refuses a RADIUS login that Radiator accepted | It may not take the attributes of another type of device. Give it its [platform](#roles-and-platforms), or find the line with `platform off`. |
| Radiator logs `Authorization denied for alice ..., group no-access` | A TACACS+ authorization for an account that none of whose groups may use the device (any more), or that isn't active. |
| Radiator logs `Authorization denied for alice, group netadmins. No matching AuthorizeGroup rule` | The group has rules on that device group, or its role has one, and none matches the command: add one (`rule add`), or end the rules with `permit service=shell`. |
| Radiator logs `Inconsistent lengths in Tacacs Authentication request from ADDRESS. Bad Key?` | The device's TACACS+ key isn't the `TACACSPLUSKey` of its `<Client>`. |
| Radiator logs `Could not find a Client for ADDRESS. Falling back to default Key` | That device isn't in a `<Client>` and there is no `<Client DEFAULT>`: add it to `/etc/radiator/clients.d` and `sudo systemctl restart radiator`. |
| Radiator logs `No files to include with '/etc/radiator/clients.d/*.conf'` | No device files yet: only `<Client 127.0.0.1>` is known. |
| `yubikey-db.sh: error: ... was made by an older version` | Run `init` (or `-b pg init`): it adds what this version needs. |
| `radiusd` fails with `Can't locate Cache/FastMmap.pm` | `DupCache shared` needs it: `sudo apt install libcache-fastmmap-perl`. |
| Patroni logs `CA cert does not include key usage extension` | The CA certificate has no `keyUsage`, which Python 3.13 and later require. Make the CA as in [Set up the three servers](#set-up-the-three-servers) (step 2). |
| Patroni stops with `Can not find suitable configuration of distributed configuration store` and `Available implementations: consul, kubernetes` | `python3-etcd` is missing: `sudo apt install python3-etcd`. |
| Patroni logs `Error: invalid version` when it creates the database | Debian's `pg_createcluster_patroni` takes the PostgreSQL version and cluster name from `scope`, and `yubikey` names neither: run `pg_createcluster` itself, as in [Set up the three servers](#set-up-the-three-servers) (step 4). |
| A former primary stays `running` instead of `streaming`, and Patroni logs `Can not fetch local timeline and lsn from replication connection` with `does not match host name "localhost"` | Patroni can't tell whether the server must be rewound, because its replication connection to itself uses TLS. Add `use_unix_socket_repl: true` and the `local replication replicator` line (step 4 of [Set up the three servers](#set-up-the-three-servers)). |
| The primary's `pg_stat_replication` shows no standby | The standby isn't receiving changes. Check its log, its `~postgres/.pgpass` and `pg_hba.conf`'s `replication` lines. If it was offline for longer than `wal_keep_size` covers, make it a standby again from scratch. |
| A disabled user can still log in, and `active` shows `false` | The row came from the old example commands; Radiator treats the text `false` as active. Run `disable`. |
| `Log could not append ... Permission denied` | `radiusd` was run as root once. `sudo chown radiator:radiator /var/log/radiator/*`. |
| Radiator logs `attempt to write a readonly database` | `radiator` can't write the SQLite file **or its folder**. Run `sudo ./yubikey-db.sh init --owner radiator:radiator` again. |
| The first OTP works, the next ones fail | Counters aren't being saved: check the folder permissions (SQLite) and the `UpdateQuery` line. |
| `UNIQUE constraint failed` or `duplicate key` | The YubiKey is already in the database: use `--update` (or `--replace` after reprogramming). |
| `import failed and was rolled back` | Nothing was loaded. Fix the cause shown above it and import again. |
| `nothing imported; fix the rows above` | Some CSV rows are invalid: fix them, or add `--skip-invalid`. |
| `public ID ... has N characters; Radiator accepts only 12` | Program the YubiKey with a 12-character public ID. |
| `database is locked` | Radiator was writing at that moment. The script waits 5 seconds; run it again. |
| `no write access to ... (run with sudo?)` | SQLite: run the script with `sudo`. |
| `no read access to the yubikeys table ... (is X a member of yubikey_admin?)` | PostgreSQL: run `init-pg --admin X` as `postgres`, or connect as an admin. |
| `server certificate ... does not match host name` | `PGHOST` (and Radiator's `host=`) must be the name in the certificate, not an IP address. |
| `no pg_hba.conf entry for host` | Add a `hostssl` line for that address and role, and restart PostgreSQL. |
| `password authentication failed for user "radiator"` | A `DBAuth` line doesn't match the password set with `init-pg --set-password` (`config` writes three: one for each clause). |
| `setup.sh` keeps `waiting for etcd on all three servers` | Run `setup.sh` on the other servers too. If it runs there, the servers can't reach each other on TCP 2379 and 2380: a firewall on the way, or a wrong address in `site.toml`. |
| `setup.sh` keeps `waiting for the primary, NAME, to add this server's anycast check` | A server replaced, with a new name: run `setup.sh` with the new folder on the primary (see [Replace a turn-key server](#replace-a-turn-key-server)). |
| `setup.sh` says `radiator X is newer than the folder's Y: left as it is` | The folder has older Radiator packages than the server: copy a folder made with the newer ones (`yubikey-turnkey -p`), or leave it so (see [Upgrade a turn-key setup](#upgrade-a-turn-key-setup)) |
| `setup.sh` keeps `waiting for the primary, NAME, to have the new passwords of replicator and rewinder` (or `radiator's new password`) | After `yubikey-turnkey --rotate`, `setup.sh` ran here before it ran on the primary: run it on the primary, and this one goes on (see [Rotate passwords and keys](#rotate-passwords-and-keys)) |
| `setup.sh: error: etcd: the cluster has the member of NAME (URL), which isn't one of the three servers in this folder, and it runs` | The server this one replaces still runs etcd: stop it first (`setup.sh --reset NAME` on it). |
| `setup.sh` keeps `waiting for east1 to create the database` | `setup.sh` on the first server hasn't got that far, or stopped: see its output, fix the cause, and run it again there. |
| `setup.sh: error: this server's PostgreSQL isn't the primary` | The first server found another primary before it had made the database (a failover during its first run): move the primary to it with `patronictl switchover --candidate NAME --force`, and run `setup.sh` again. (Once the database is made, a first server that isn't the primary, as when rebuilt, leaves it as it is.) |
| `setup.sh: error: --alone: the others answer (TCP ...)` | One of the other two still runs, so it isn't lost: `--alone` is only for when both are lost for good. For one lost server, see [Rebuild a turn-key server](#rebuild-a-turn-key-server). |
| `setup.sh: error: etcd: the cluster has this server's member from before, and fewer than two servers run etcd` | A rebuilt server, or one after `--reset`, while one of the other two doesn't run etcd: start it there (`sudo systemctl start etcd`), and run `setup.sh` again. See [Rebuild a turn-key server](#rebuild-a-turn-key-server). |
| `setup.sh: error: an SSH connection comes from ADDRESS, outside the admin subnets` | Loading the firewall would cut that connection: add its subnet to `[admin] subnets` in `site.toml` and run `yubikey-turnkey` again, or run `setup.sh --no-firewall`. |
| `setup.sh: error: etcd on this server holds data that setup.sh didn't make`, or `PostgreSQL's cluster N/main has databases` | `setup.sh` removes only the empty ones that the packages make. If this server may lose them, `setup.sh --reset NAME` starts it over. |
| `setup.sh`'s preflight fails with `/etc/patroni/M-main.yml is from radiator-yubikey 1.x` or `PostgreSQL's cluster M/main holds databases`, then `this version sets up PostgreSQL N; moving this server from M is up to the operator` | radiator-yubikey 1.x, or someone else, set up PostgreSQL M on this server. This version sets up new servers only, and doesn't upgrade it (see [Upgrade a turn-key setup](#upgrade-a-turn-key-setup)). |
| `setup.sh`'s preflight fails with `PostgreSQL's cluster M/main is empty: remove it first (pg_dropcluster --stop M main)` | A PostgreSQL M package left its empty cluster, which would hold the port that this version's PostgreSQL needs. Remove it as the message says, then run `setup.sh` again. |
| `yubikey-turnkey: error: ... secrets.toml is readable by others` | `chmod 600 secrets.toml`. |
| `setup.sh --status`: `Patroni: the primary is east2, not east1` | After a failover. Once it adds `east1 is ready`, [move the primary back](#move-the-primary-back). Until then it says why not (see [Check a turn-key server](#check-a-turn-key-server)). |
| `patronictl switchover` answers `Switchover failed, details: ...` | The primary stays where it is: Patroni found the candidate not ready, or the candidate didn't take over in time. `patronictl` still exits with 0. Wait about 30 s, check again, and run it again, as in [Move the primary back](#move-the-primary-back). After `Switchover status unknown`, check `patronictl list` first: the switchover may still happen. |
| `setup.sh --status`: `setup.sh: /root/turnkey has changed since setup.sh last finished` | A new folder was copied, but `setup.sh` hasn't run with it: run it. |
| `setup.sh --status`: `partition mode: the copy isn't updated: ...` | `yubikey-partition` can't read this server's PostgreSQL, for the reason given. Expected for a while on a primary that was cut off (Patroni stops its PostgreSQL). Otherwise see `journalctl -u yubikey-partition` and `patronictl list`. |
| `setup.sh --status`: `the check's key: the renewal of DATE hasn't worked yet` | `journalctl -u yubikey-anycast` says why; see [Run anycast](#run-anycast). The key works until `OTPs left` runs out, and it keeps trying every hour. |
| `yubikey-backup.sh status`: `the last backup failed, ...: pg_dump: error: ...` | `pg_dump` couldn't read this server's PostgreSQL, for the reason given: expected while it is down or being copied again (a standby). `sudo systemctl start yubikey-backup.service` tries again. |
| `yubikey-backup.sh status`: `the newest backup is 30 h old` (and `setup.sh --status` warns) | The timer isn't running (`systemctl status yubikey-backup.timer`; `systemctl enable --now yubikey-backup.timer`), or the runs fail (`journalctl -u yubikey-backup`). |
| `yubikey-backup.sh: FILE didn't decrypt: a wrong key, or the file isn't whole or was changed` | The file was made for another certificate (an older key pair), was cut short in a copy, or was changed. Nothing was written. Try the copy from another server. |
| `yubikey-backup.sh: cannot read the private key backup.key: a wrong passphrase` | Type the key's passphrase (the one for `backup.key`, not a server's). |
| `yubikey-backup.sh: error: this server's PostgreSQL is a standby: restore on the primary` | Run the restore on the primary (`patronictl list`, or the server whose `pg_is_in_recovery()` is false). |
| `yubikey-backup.sh: nothing restored: ... canceling statement due to lock timeout` | Another session held a lock on a table for more than 10 s (an admin's open transaction, say). Nothing changed: end it and restore again. |
| `yubikey-turnkey`: `backup.certificate: ... holds a private key` | Name the certificate (`backup.crt`) only, and keep the key off the servers and out of `out/`. |
| The records don't reach the syslog server | On the RADIUS server, `sudo grep rsyslogd: /var/log/syslog \| tail -20` names the reason. `Connection refused`, or `error opening connection to remote peer`: nothing listens on that port, or a firewall is in the way. `no permited name found` (`relp`) or `peer name not authorized` (`tls`): the syslog server's certificate has another name than `server` in `site.toml`. `DISABLING action`: with `relp`, rsyslog has stopped sending: repair the certificate, then `sudo systemctl restart rsyslog`. |
| How many records wait for the syslog server? | `grep queue /var/log/yubikey-syslog.stats \| tail -6`: `size` is the number that waits, in memory and (`[DA]`) on the disk. |
| `logins.log` has empty lines, and Radiator logs `Could not open file '/etc/radiator/yubikey-record.pl'` at its start | Install the hook: `sudo install -m 0644 yubikey-record.pl /etc/radiator/yubikey-record.pl`, then restart Radiator. |
| A login isn't in `logins.log` | Another server took it: look there. The anycast check's logins are never in the file. |
| A device with a platform of your own takes the login, but gives no rights, and Radiator logs `No such attribute` | Radiator's dictionary doesn't have the attribute. Add it to `/etc/radiator/dictionary.local` (`dictionary` in `site.toml`), and restart Radiator (see [A platform of your own](#a-platform-of-your-own)). |

## Reference

### `yubikey-db.sh`

```text
yubikey-db.sh [global options] <command> [command options]
```

| Global option | Environment | Default | Meaning |
|---|---|---|---|
| `-b, --backend` | `DB_BACKEND` | `sqlite` | `sqlite` or `pg` |
| `-d, --db` | `DB_FILE`, `PGDATABASE` | `/etc/radiator/db/yubicred.db`, `yubikey` | SQLite file, or PostgreSQL database name |
| `-e, --secret-encoding` | `SECRET_ENCODING` | `base64` | How AES keys are stored: `base64` or `hex` (Radiator reads both) |
| `-H, --password-hash` | `PASSWORD_HASH` | `crypt` | How PINs are stored: `crypt` (SHA-512) or `clear` |
| `-h`, `-V` | | | Help, version |

Global options go before the command. Other environment variables:
`PGHOST`, `PGPORT`, `PGUSER`, `PGSSLMODE`, `PGSSLROOTCERT`, `PGSERVICE`,
`PGCONNECT_TIMEOUT`, `PGTARGETSESSIONATTRS` (standard PostgreSQL settings;
for a server other than the local socket, `config` copies `PGHOST`, `PGPORT`,
`PGSSLMODE`, `PGSSLROOTCERT`, `PGCONNECT_TIMEOUT` (default 2) and
`PGTARGETSESSIONATTRS` into Radiator's `DBSource`; with several hosts in
`PGHOST`, `PGTARGETSESSIONATTRS` defaults to `read-write`),
`PG_ADMIN_ROLE` (default `yubikey_admin`), `PG_RADIATOR_ROLE` (default
`radiator`), `SQLITE3`, `PSQL`.

| Command | Options | What it does |
|---|---|---|
| `init` | `-o, --owner USER[:GROUP]` | SQLite: create the folder, file and table. PostgreSQL: create the table and grants in an existing database. Safe to re-run; it also brings a database made by an older version up to date. |
| `init-pg` | `-a, --admin LOGIN` (repeatable), `--set-password` | PostgreSQL, as `postgres`: create the roles and database, then `init`. |
| `admin list`, `add`, `remove` | `LOGIN` | PostgreSQL: list the [admins](#admins); as `postgres`, add one, or remove one and end its sessions. |
| `add` | `-u USER`, `-P PUBLIC_ID`, `-p PRIVATE_ID`, `-k AES_KEY`, `-w PIN`, `-l LABEL`, `--no-password`, `--inactive`, `--update` or `--replace` | Add one YubiKey; asks for missing values. |
| `import` | `--dry-run`, `--skip-invalid`, `--update` or `--replace`, `--from-export`, `FILE` or `-` | Load a CSV file, or restore an export. |
| `list` | `[USER]` | Show users and YubiKeys, without secrets. |
| `snapshot` | | Print the accounts, service accounts, groups and roles [as JSON](#the-accounts-as-json), without secrets. |
| `log` | `-n N` (default 20) or `-n all`, `--json` | Show the last lines of the [change log](#the-change-log). |
| `log clear` | `--yes` | Delete every line, and write one that says so; as `postgres` with PostgreSQL. |
| `verify` | `-u USER`, `--no-require2factor` | Check a PIN and OTP as Radiator would; save the counters if accepted. |
| `enable`, `disable`, `delete` | `USER [PUBLIC_ID]` | Set `active` to 1 or 0, or delete the user's rows (or one YubiKey). |
| `label` | `USER PUBLIC_ID LABEL` | Set the label of one of the user's YubiKeys: UTF-8 text, up to 255 characters, no control characters; `''` removes it. |
| `export` | `-f, --force`, `FILE` or `-` | Write every row and field to CSV (mode `0600`). |
| `config` | | Print the `<AuthBy SQLYUBIKEY>` clause (for PostgreSQL, also the clauses `YubiKeyConnect` and `YubiKeyLocal`), and the clauses `ServiceAccounts` and `GroupAccess` for [groups](#groups-and-tacacs). |
| `service add` | `NAME`, `-l LABEL`, `--inactive`, `--generate` | Add a service account (`svc.NAME`); the password is asked for twice, read from standard input, or generated. |
| `service password` | `NAME`, `--generate` | Change its password. |
| `service list`, `enable`, `disable`, `delete`, `label` | `NAME`, `LABEL` | List the accounts, turn one on or off, delete it (and take it out of its groups), or label it. |
| `group add`, `delete`, `list`, `label` | `NAME`, `-l LABEL` | Add a group, delete it (with its members, access and rules), list them, or label one. |
| `member add`, `delete` | `GROUP USER...` | Put accounts in a group, or take them out. |
| `access set` | `GROUP DEVICE_GROUP ROLE`, or `GROUP DEVICE_GROUP PRIV_LVL` with `-r RADIUS_REPLY` | Let the group log in to that device group (or `*`) with that [role](#roles-and-platforms), or at that privilege level with those RADIUS reply attributes; or change them. |
| `access delete`, `list`, `check` | `GROUP DEVICE_GROUP`, `[GROUP]`, `USER DEVICE_GROUP [PLATFORM]` | Take access away (with its rules), list it, or show what an account gets on a device group, on a device of that platform (exit 1: nothing). |
| `role list`, `set`, `name`, `delete` | `ROLE PRIV_LVL`, `-c RULE`, `-l LABEL`; `ROLE PLATFORM NAME`; `ROLE` | List the roles, add or change one, set what a platform calls it (`''` removes that), or delete one that no access uses. |
| `platform list`, `on`, `off` | `[ROLE]`; `PLATFORM` | Show what a device with no platform gets over RADIUS, one line for each platform, and turn a line on or off. |
| `platform add`, `delete` | `NAME`, `-r RADIUS_REPLY`, `-t TACACS_RULE`, `--update`; `NAME` | Add a [platform of your own](#a-platform-of-your-own), change it (`--update`), or delete it with the roles' names on it. |
| `rule add`, `delete`, `list` | `GROUP DEVICE_GROUP 'RULE'` (`--seq N`), `GROUP DEVICE_GROUP SEQ`, `GROUP DEVICE_GROUP` | TACACS+ command rules, in order. |

It exits with 0 on success and 1 on any error.

### `yubikey-db-migrate.sh`

```text
yubikey-db-migrate.sh [options] SQLITE_FILE
```

| Option | Meaning |
|---|---|
| `-d, --db NAME` | PostgreSQL database (default `yubikey`) |
| `-m, --mode new\|sync` | `new` (default): the PostgreSQL table must be empty. `sync`: add missing YubiKeys and move counters forward. |
| `-e, --secret-encoding` | How AES keys are stored in PostgreSQL (default `base64`) |
| `-n, --dry-run` | Do everything, then roll back |
| `--skip-invalid` | Copy the valid rows even if some are invalid (they are listed by user and public ID) |

### `yubikey-partition.sh`

```text
yubikey-partition.sh [-c FILE] COMMAND
```

| Command | What it does |
|---|---|
| `setup` | Make the copy, Radiator's clause for it (`yubikey-partition.conf`) and the link `yubikey.conf` -> `yubikey-cluster.conf`, moving an existing `yubikey.conf` to `yubikey-cluster.conf`. Safe to run again. |
| `run` | The service, as `yubikey-partition.service` runs it. |
| `status` | The mode and since when, the peers that answer, the copy, and where `yubikey.conf` points. Exits 0 in normal mode, 1 in partition mode. |
| `sync` | Update the copy from this server's PostgreSQL now. |
| `leave` | Leave partition mode now: copy the counters to the primary, point `yubikey.conf` back at the cluster, restart Radiator. Changes nothing if the primary can't be reached. |

`-c FILE` reads the settings from FILE instead of
`/etc/radiator/partition.conf`:

| Setting | Default | Meaning |
|---|---|---|
| `PEERS` | | The other two servers, separated by spaces |
| `PORTS` | `5432 8008` | A server answers when it accepts a connection on one of these |
| `INTERVAL` | `5` | Seconds between checks |
| `ENTER` | `3` | Checks in a row with no server answering before partition mode |
| `LEAVE` | `2` | Checks in a row with a server answering and the primary reachable before normal mode |
| `SYNC` | `300` | Seconds between updates of the copy (it is also updated when partition mode begins, and when the anycast check has a new key) |

It exits with 0 on success, 1 when a step fails, and 3 for a problem with
the settings or the setup.

### `yubikey-anycast.sh`

```text
yubikey-anycast.sh [-c FILE] COMMAND
```

| Command | What it does |
|---|---|
| `enroll` | Make a new key, PIN and user (`anycast-` and the host name) for the check, keep them in `/var/lib/yubikey-anycast/key`, and print them as CSV for `yubikey-db.sh import --replace -`. Keeps the public ID of an earlier key. Not while the check runs. |
| `enroll-tacacs` | Make a new password (32 letters and digits) for the check's TACACS+ service account (`svc.anycast-` and the host name), keep it in `/var/lib/yubikey-anycast/tacacs`, and print it for `yubikey-db.sh service add` (or `service password`), which reads it from standard input. Not while the check runs. |
| `check` | Log in once (and over TACACS+, with `TACACS_KEY`), and check that Radiator listens on the anycast addresses; exits 0 if all of it works. Not while the check runs. |
| `renew` | Give the key a new private ID and AES key, in the database (through `anycast_renew`, with Radiator's login) and in `/var/lib/yubikey-anycast/key`, as the running check does every `RENEW_DAYS` days. PostgreSQL only; not in partition mode, and not while the check runs. |
| `run` | The check, as `yubikey-anycast.service` runs it. |
| `status` | Whether the addresses are on `lo`, since when, the last check, the OTPs left, and the next renewal of the key. Exits 0 only while they are on `lo`. |
| `withdraw` | Take the addresses off `lo` (the service does this when it stops, but not for a restart). |
| `maintenance on` | Shut BGP down on this server, now (`vtysh`) and after a restart of FRR (` bgp shutdown` in `/etc/frr/frr.conf`), and keep it so until `maintenance off`. Radiator and the check go on. |
| `maintenance off` | End this server's maintenance, and open BGP again, unless the cluster's maintenance is on. |
| `maintenance on --cluster`, `maintenance off --cluster` | Set or remove the cluster's maintenance, the etcd key `/radiator-yubikey/maintenance` (needs `ETCD_ENDPOINTS`, and two of the three etcd members). Each server's running check follows within about 30 s; this server at once. |
| `maintenance status` | Print one line: `off`, or `on:` and why (this server, the cluster, or both), with since when. Exits 0, or 3 for a problem with the settings or the system. |

`-c FILE` reads the settings from FILE instead of
`/etc/radiator/anycast.conf`. Settings (`NAME=value` lines, never run as
shell code):

| Setting | Default | Meaning |
|---|---|---|
| `ADDRESSES` | | The anycast addresses, IPv4 and IPv6, separated by spaces |
| `SECRET` | | The secret of Radiator's `<Client 127.0.0.1>` |
| `PORT` | `1812` | Radiator's authentication port |
| `INTERVAL` | `5` | Seconds between checks |
| `TIMEOUT` | `3` | Seconds to wait for Radiator's answer (at most `INTERVAL`) |
| `FALL` | `3` | Failed checks in a row that take the addresses off `lo` |
| `RISE` | `2` | Good checks in a row that put them back |
| `TACACS_KEY` | | The `TACACSPLUSKey` of Radiator's `<Client 127.0.0.1>`. When set, each check also logs in over TACACS+, and must pass both logins. |
| `TACACS_PORT` | `49` | Radiator's TACACS+ port |
| `RENEW_DAYS` | `365` | Days after which the running check renews its key (sooner if only 30 days of OTPs are left); `0`: never |
| `ETCD_ENDPOINTS` | | The cluster's etcd, for its maintenance: this server's member's client URL (or several, separated by spaces). Without it, `maintenance` is for this server alone |
| `ETCD_CACERT`, `ETCD_CERT`, `ETCD_KEY` | | The TLS files to reach etcd with: its CA, and a client certificate and key (the server's own, in `/etc/etcd/tls`) |

It exits with 0 on success, 1 when a check fails (`check`) or the addresses
aren't on `lo` (`status`), and 3 for a problem with the settings, the key,
the TACACS+ account's file or the system, which the service then doesn't
restart on. `maintenance` also exits with 3 when etcd or FRR refused a
change.

### `yubikey-backup.sh`

```text
yubikey-backup.sh [-c FILE] COMMAND [OPTIONS]
```

| Command | What it does |
|---|---|
| `run` | Dump the database from this server's PostgreSQL (as `postgres`, through the local socket), encrypted for `CERT`, to `DIR/yubikey-db.cms.0`, moving the others up one and keeping `KEEP` of them. `yubikey-backup.service` runs it. |
| `status` | The newest backup and its age, how many are kept, the last run, and the certificate. Exits 0 when the newest is less than 26 hours old and the last run worked. |
| `decrypt --key KEY FILE OUT` | Decrypt `FILE` (a backup, or `secrets.toml.cms`) to `OUT` (mode `0600`), which it writes only when `FILE` is whole and unchanged, and refuses to overwrite. |
| `check [--key KEY] FILE` | Decrypt `FILE` (or take it as a dump already), read the dump back whole, and show when it was made and what it holds. Changes nothing; needs `pg_restore`, not a database. |
| `restore [--key KEY] [--yes] FILE` | On the primary: show what the restore would undo, ask (`--yes`: don't), and replace every table with the backup's in one transaction, keeping the counters that are ahead and the anycast checks' keys. |

`--key KEY` is the private key; `openssl` asks for its passphrase, or takes
it as `--passin ARG` says (`openssl`'s `-passin`: `pass:TEXT`, `env:VAR`,
`file:PATH`, `fd:N`). `-c FILE` reads the settings from FILE instead of
`/etc/radiator/backup.conf` (`restore` works without them, for the
database `yubikey`; `decrypt` and `check` don't read them):

| Setting | Default | Meaning |
|---|---|---|
| `CERT` | `/etc/radiator/backup.crt` | The certificate the backups are encrypted for (RSA) |
| `KEEP` | `7` | How many backups to keep, `.0` (the newest) to `.KEEP-1` (1 to 366) |
| `DIR` | `/var/backups` | Where |
| `DATABASE` | `yubikey` | The database |

It exits with 0 on success, 1 when a step fails (`status`: no recent
backup, or the last run failed), and 3 for a problem with the settings,
the options or the system.

### `yubikey-health.sh`

```text
yubikey-health.sh [-c FILE] [-f table|nagios|checkmk]
yubikey-health.sh --poll HOST[:PORT] [-f table|nagios|checkmk]
yubikey-health.sh --serve [-c FILE]
sudo yubikey-health.sh --root
```

Checks the server it runs on, and its cluster, and changes nothing (see
[Health checks](#health-checks)). `--poll` asks the [service for
monitoring](#the-service-for-monitoring) on `HOST` instead (port 4812 by
default; `[ADDRESS]:PORT` for an IPv6 address), prints its answer, and
exits with its state; it reads no settings. `--serve` answers one poll, on
standard input and output, as `yubikey-health@.service` runs it, and
`--root` prints the results of the commands that need root, for the
service's one sudo call; it reads no settings. `-f` chooses the output: `table` (the
default), `nagios` (one line, as a Nagios plug-in's) or `checkmk` (a line
for each check, as a Checkmk local check). `-c FILE` (or `HEALTH_CONF`)
reads the settings from FILE instead of `/etc/radiator/health.conf`, which
may be missing. Settings (`NAME=value` lines, never run as shell code):

| Setting | Default | Meaning |
|---|---|---|
| `SECRET` | `anycast.conf`'s | The secret of Radiator's `<Client>` for `LOGIN_ADDRESS` |
| `TACACS_KEY` | `anycast.conf`'s | Its `TACACSPLUSKey`. Without one, there is no TACACS+ login |
| `ACCOUNT`, `PASSWORD` | The anycast check's service account | The service account that the logins use. Without one, a Status-Server request over RADIUS, and the `TACACS+` row says `UNKNOWN` |
| `LOGIN_ADDRESS` | `127.0.0.1` | The address of this server that the logins go to |
| `PORT`, `ACCT_PORT`, `TACACS_PORT` | `1812`, `1813`, `49` (or `anycast.conf`'s) | Radiator's ports; `ACCT_PORT=0`: no accounting port to check |
| `ADDRESSES` | `anycast.conf`'s | The anycast addresses, where Radiator must listen too |
| `TIMEOUT` | `3` | Seconds to wait for each login (1 to 30) |
| `LOGIN_WARN`, `LOGIN_CRIT` | `500`, `2000` | A login that takes longer, in ms, is a warning, or critical |
| `DISK_WARN`, `DISK_CRIT` | `80`, `90` | The space used on a file system, in % |
| `LOAD_WARN`, `LOAD_CRIT` | `2`, `4` | The 5-minute load average, for each processor (`1.5` works too) |
| `MEM_WARN`, `MEM_CRIT` | `90`, `95` | The memory in use, in % |
| `LAG_WARN`, `LAG_CRIT` | `16`, `1024` | How far a PostgreSQL standby is behind, in MB |
| `CONN_WARN`, `CONN_CRIT` | `80`, `90` | PostgreSQL's connections, in % of `max_connections` |
| `PATRONI_URL`, `PATRONI_CA` | From `/etc/patroni/yubikey.yml` | Patroni's REST API (such as `https://east1.example.com:8008`), and the CA of its certificate |
| `PATRONI_MEMBERS`, `USUAL_PRIMARY` | From the turn-key setup's `/etc/yubikey-turnkey/server.env` | Patroni's members that must be there (such as `"east1 east2 west"`), and the usual primary: the `Patroni` check warns when one is missing, or another is the primary |
| `SYSLOG` | | Where rsyslog sends the records: `udp`, `tcp`, `tls` or `relp`, the server, and its ports for logins, TACACS+ and RADIUS accounting (such as `"relp syslog.example.com 10514 10514 10514"`). Without it, no `syslog` check. The turn-key setup sets it |
| `SKIP` | | The checks to leave out, by name (such as `"clock uptime"`) |
| `ALLOW` | `127.0.0.1 ::1` | The service: the addresses and subnets that may poll it, IPv4 and IPv6 (such as `"127.0.0.1 ::1 192.0.2.50 2001:db8:9::/64"`) |

`anycast.conf`'s values are those of `/etc/radiator/anycast.conf`, and the
anycast check's service account is in `/var/lib/yubikey-anycast/tacacs`:
only root can read them. It exits with 0 (`OK`), 1 (`WARNING`: a check
warns), 2 (`CRITICAL`: a check failed) or 3 (`UNKNOWN`: a check couldn't
tell, and none failed or warns; or a problem with the options or the
settings), in every format. `--poll` exits with the state of the answer,
and 3 when there is none.

### `yubikey-turnkey`

```text
yubikey-turnkey [-o DIR] [-s FILE] [-p DIR] [-n] [--renew-certs] [--rotate WHAT,...] SITE.toml
```

Checks `SITE.toml` (every error at once), makes the secrets it lacks, and
writes the folders (see [Turn-key setup](#turn-key-setup)). It removes
the files it wrote before and no longer writes; other files in the output
folder stay.

| Option | What it does |
|---|---|
| `-o DIR`, `--out DIR` | Write to `DIR` instead of `out/` next to `SITE.toml` |
| `-s FILE`, `--secrets FILE` | The secrets: `FILE` instead of `secrets.toml` next to `SITE.toml` |
| `-p DIR`, `--packages DIR` | Copy Radiator's packages (`radiator_*_all.deb` or `radiator-locked_*_all.deb`, and `radiator-radius-utilxs_*.deb`), and `radiator-yubikey_VERSION_all.deb` with `install.sh`, from `DIR` into each server's folder |
| `-n`, `--check` | Change nothing: check the input, and say what would be written or removed |
| `--renew-certs` | New certificates for the three servers; the CA stays |
| `--rotate WHAT,...` | New passwords, secrets or keys: `radiator`, `patroni`, `admins` or `admin:LOGIN`, `localhost`, `catch-all`, `devices` or `device:ADDRESS`, several with commas or `--rotate` again; then `setup.sh` on the primary first (see [Rotate passwords and keys](#rotate-passwords-and-keys)). Not with `--check` |

`SITE.toml`'s settings are in `site.example.toml`'s comments. It exits
with 0 on success (`--check`: everything is up to date), 1 when `--check`
finds something to write, and 2 for an error in the input or the options.
It needs Python (the version in [Versions](#versions) or later) and `openssl`.

### `setup.sh` (`yubikey-turnkey-setup.sh`)

```text
sudo ./setup.sh [--check] [--no-firewall]
sudo ./setup.sh --status
sudo ./setup.sh --reset NAME
sudo ./setup.sh --alone [--yes]
```

In each server's folder from `yubikey-turnkey` (the package's
`yubikey-turnkey-setup.sh`). It reads `server.env`, `secrets.env`,
`files.list` and `files/` next to it.

| Option | What it does |
|---|---|
| (none) | Every step, from where it stopped; each changes only what differs |
| `-n`, `--check` | Only the preflight checks: the Ubuntu version, the host name and addresses, the clock, the disk, the packages next to it, the ports, the other servers, and SSH connections from outside the admin subnets |
| `--no-firewall` | Leave the firewall alone this time |
| `--status` | Check this server, and change nothing (see [Check a turn-key server](#check-a-turn-key-server)); without the folder (as `/opt/radiator-yubikey/yubikey-turnkey-setup.sh`), with the copy of `server.env` in `/etc/yubikey-turnkey` |
| `--reset NAME` | Stop the services, and remove this server's etcd data, PostgreSQL cluster, anycast key and state (`NAME`: its host name); the backups in `/var/backups` stay, and so does this server's maintenance. Then `setup.sh` on this server alone joins the other two again; after `--reset` on all three, it makes a new cluster |
| `--alone` | Only when the other two servers are lost for good: make this server the cluster alone, its etcd a cluster of one with its data, and its PostgreSQL the primary (see [Two servers lost](#two-servers-lost)). It refuses while one of them answers, and asks first |
| `--yes` | With `--alone`: don't ask |

`TURNKEY_WAIT` sets how long it waits for the other servers (default 1800
seconds). It exits with 0 when the server is set up (`--check`: nothing to
fix), 1 when something failed (`--check`: something to fix), and 2 for a
usage error. `--status` exits with 0 (`OK`), 1 (`WARNING`), 2 (`CRITICAL`)
or 3 (`UNKNOWN`: not as root, or no `server.env`).

### `install.sh`

```text
sudo ./install.sh [OPTIONS] [PACKAGE.deb]
```

Checks that Radiator is installed, then installs PACKAGE.deb with the
packages that it and Radiator's YubiKey support need (see
[The radiator-yubikey package](#the-radiator-yubikey-package)).
PACKAGE.deb defaults to the newest `radiator-yubikey_*_all.deb` next to
`install.sh`; without one, it installs the other packages only.

| Option | Meaning |
|---|---|
| `-y, --yes` | Ask nothing: go on when Radiator is not found, and keep a file in `/etc` that was changed on this server |
| `-n, --check` | Change nothing: show what is installed, what is missing and what is left to do (needs no root) |
| `--radiusd FILE` | Radiator's `radiusd`, when it is not in `/opt/radiator/radiator` or on the `PATH` |

It exits with 0 when done (with `--check`, when nothing is missing or left
to do), 1 for an error (with `--check`, when something is missing or left to
do), 2 for a wrong option, and 3 when it stopped because Radiator is not
installed.

### `yubikey-update`

```text
yubikey-update [--check] [--yes] [--from DIR]
yubikey-update --cluster SITE.toml [-p DIR] [--check] [--yes] [--from DIR]
```

| Option | Meaning |
|---|---|
| `-n, --check` | Change nothing: say whether there is a newer release, and what is new in it |
| `-y, --yes` | Don't ask. With `--cluster`, a server's warning then stops it |
| `--from DIR` | Take the release's four files from `DIR`, not from GitHub |
| `--cluster SITE.toml` | The three servers of `site.toml`, one at a time |
| `-p DIR` | The folder with Radiator's packages (default: `packages/` next to `SITE.toml`) |

It exits with 0 when done, or when there is no newer release; 1 for an error; and
2 for a usage error. With `--check`: 0 when there is no newer release, 100 when
there is one, and 1 when it couldn't tell. See
[Update from GitHub](#update-from-github).

### `packaging/build-deb.sh`

```text
packaging/build-deb.sh [OUTDIR]
```

Builds the package, `radiator-yubikey_VERSION_all.deb`, in OUTDIR (default
`dist/`), from the files that `packaging/debian/radiator-yubikey.install`
names, and writes `install.sh` next to it, as a release has it. VERSION is
the one in the file `VERSION`, and the package's date is that of the version
in `CHANGELOG.md`, so the same files always build the same package, byte for
byte, whatever the files' times and your environment. OUTDIR can't be the
repository itself. The package's scripts, and that `install.sh`, have the version written
in, so that each also runs on its own; a script from the repository that has
no `VERSION` file next to it shows its version as `unknown`. The scripts
read the PostgreSQL version they need from `versions.env`, next to them in
the package too. It needs
`dpkg-dev` and `debhelper` (`sudo apt install dpkg-dev debhelper`).

### `tests/make-otp.sh`

```text
tests/make-otp.sh PUBLIC_ID PRIVATE_ID AES_KEY COUNTER [SESSION]
```

Prints the OTP a YubiKey with those values would type. Each OTP must have a
higher counter (or the same counter and a higher session) than the last one
used. It passes the AES key to `openssl` on its command line: test keys only.

### Database layout

The table is `yubikeys`, one row per YubiKey:

| Column | SQLite | PostgreSQL | Contents |
|---|---|---|---|
| `username` | `varchar(255)` | `varchar(255)` | The login name; indexed, not unique |
| `password` | `varchar(64)` | `text` | PIN: `{crypt}$6$...`, plain text, or empty |
| `active` | `boolean` | `smallint`, 0 or 1 | 1 allows logins; Radiator treats only 0 or empty as disabled |
| `created` | `datetime` | `timestamptz` | When the row was added (UTC) |
| `accessed` | `datetime` | `timestamptz` | Last successful login; empty until then |
| `tokenId` | `varchar(60)` | `varchar(60)` | Public ID (modhex); unique |
| `userId` | `varchar(60)` | `varchar(60)` | Private ID (hex); primary key |
| `secret` | `varchar(60)` | `varchar(60)` | AES key, base64 (or hex) |
| `counter`, `low`, `high` | `int` | `integer` | The replay counters (`low` is the session counter; Radiator sets `high` to 0) |
| `label` | `varchar(255)` | `varchar(255)` | Describes the YubiKey, for people; empty for none. Radiator doesn't read it. Added in 1.8.0. |
| `login_id` | | `varchar(64)` | PostgreSQL only: the ID of the Radiator login that last saved the counters, kept by the trigger; empty after a save by the scripts. Added in 1.9.0. |

PostgreSQL roles: `yubikey_admin` owns the database and table; its members
manage users. `radiator` can `SELECT` username, password, active, tokenId,
userId, secret and the counters, and `UPDATE` only accessed and the counters;
it can't read the labels, nor read or write `login_id`.

In both databases, the trigger `yubikeys_counters_forward` refuses an
`UPDATE` of `counter` or `low` that doesn't move them forward, with the error
`counter violation: ... already used this OTP or a later one`. To reset a
YubiKey's counters on purpose, replace its row (`add --replace`).

In PostgreSQL, the trigger lets one kind of such save through: the same
login saving the same counters again. Radiator does that when the answer to
its first save was lost, as when the primary stops while the save waits for
the standby (the save was made, but the connection dropped). Radiator's
`UpdateQuery` names the login, with the random ID `YubiKeyConnect` gives it
(`set_config('yubikey.login_id', ...)`, for that save only), and the trigger
keeps the ID in `login_id`. A save that names no login, from the scripts or
from a clause written by `config` before 1.9.0, empties `login_id`. Two
logins with the same OTP have different IDs, so the second is still refused.

In PostgreSQL, the function `anycast_renew(public ID, private ID, new
private ID, new AES key)` (added in 1.10.0) is how the
[anycast check](#run-anycast) renews its key with Radiator's login. It runs
with the rights of its owner, `yubikey_admin`, and `radiator` may run it.
It replaces only the row of an `anycast-*` user with that public ID and
private ID, by a row with the new private ID and AES key (stored as hex or
base64, as the row's was), the same username, PIN, public ID and label, and
counters at 0. It answers `true` when the row has the new key, also when
called again after the answer was lost, and `false` when there is no such
row.

The service accounts and groups (added in 1.10.0), the roles and the change
log (added in 2.3.0) are in nine more tables, the same in both databases but
for the types of times and `active`. `init` adds them to an older database:

| Table | Columns | Contents |
|---|---|---|
| `service_accounts` | `username` (key), `password`, `active`, `created`, `changed`, `label` | Service accounts: `svc.NAME`, a `{crypt}` hash, 1 or 0, when added and when the password was last set |
| `user_groups` | `name` (key), `label` | Groups |
| `group_members` | `user_group`, `username` | Who is in each group: YubiKey users and service accounts, by username |
| `group_access` | `user_group`, `device_group`, `priv_lvl`, `radius_reply`, `role` | The device groups each group may use (`*`: every one), with a role, or at privilege level 0 to 15 with RADIUS reply attributes (`role` is `NULL`). With a role, `priv_lvl` is the role's |
| `group_rules` | `user_group`, `device_group`, `seq`, `rule` | TACACS+ command rules for an access, tried in `seq` order |
| `roles` | `name` (key), `label`, `priv_lvl`, `rule` | Roles: the privilege level, and the TACACS+ command rule for an access with no rules of its own |
| `role_names` | `role`, `platform`, `name` | What the devices of a platform call a role |
| `platforms` | `name` (key), `send`, `radius_reply`, `tacacs_rule` | `send` is 1 when a device with no platform gets that platform's RADIUS attributes. The two texts are empty for a built-in platform: what it gets is in the view `role_replies`. A [platform of your own](#a-platform-of-your-own) has them here, with the marks `<role>` and `<level>` |
| `change_log` | `id` (key), `time`, `by_user`, `action`, `object`, `name`, `detail` | The [change log](#the-change-log), in `id` order. A restore numbers the lines again |

The view `access_replies` has one row for each active account, group it is
in and device group that group may use, with the RADIUS reply and the
TACACS+ rules Radiator returns (`OSC-Authorize-Group` attributes: the
privilege level first, then the rules, or the role's rule, or `permit
service=shell` when there are none). The view `role_replies` has the RADIUS
reply of each role on each platform, and `allowed`, which is 0 when the
platform needs a name for the role and has none. `GroupAccess` takes the row
with the highest privilege level for the user and the device's group (or
`*`), and the RADIUS reply for the device's platform. In PostgreSQL,
Radiator's role may read only the two views and the service accounts'
`username`, `password` and `active`.

In PostgreSQL, the triggers `log_TABLE` write the change log. They run with the
rights of their owner, `yubikey_admin`. In SQLite, `yubikey-db.sh` makes
temporary triggers for its own connection only.

### Export format

`export` writes the header
`username,public_id,private_id,aes_key,password,active,created,accessed,counter,low,high,label`
and one row per YubiKey: AES keys as 32 hex characters, PINs as stored, times
in UTC, and fields with a comma, quote or line break quoted. Only
`import --from-export` reads it. It also reads exports made before 1.8.0,
which have no `label` column; with `--replace`, the YubiKeys in them keep
the labels they have.
`export` doesn't include the service accounts and groups: back them up with
the database itself (see [Backups](#backups)).

### How Radiator checks a login

Read from Radiator's source (`Radius/AuthYUBIKEYGENERIC.pm`, of the
version in [Versions](#versions)) and
confirmed with real logins (`tests/radiator/run.sh`). `verify` follows the
same steps.

1. The login is `PIN:` (optional), a 12-character public ID, and the
   32-character token; `PIN` may also come right before the OTP without a
   colon. Any other public ID length is never found.
2. The row is found by username and public ID (`%0` and `%3` are quoted).
3. The YubiKey is rejected if `active` is 0 or empty. Any other value,
   including the texts `true` and `false`, and NULL, counts as active.
4. The PIN is checked if one was typed, or always with `Require2Factor`. An
   empty stored PIN never matches. `{crypt}`, `{SSHA}`, `$6$` and other common
   formats, and plain text, are accepted.
5. A `secret` of 32 hex characters is read as hex, anything else as base64.
   The token must decrypt with a valid CRC.
6. With `CheckSecretId`, the token's private ID must equal `userId` exactly
   (lowercase hex).
7. The top bit of the usage counter (set when the OTP was triggered from a
   keyboard key) is ignored. The OTP is a replay unless its counter is above
   the stored `counter`, or equal with a session counter above `low`. A NULL
   counter skips this check.
8. `UpdateQuery` saves the counter, the session counter (`low`), 0 (`high`)
   and the time. If the save fails, Radiator ignores the request (no
   answer) with `Database update failed`. That is what happens to the second
   of two logins with the same OTP at the same moment: both pass the check in
   step 7 before either saves, and the database refuses the second save.
   When a save fails because the connection dropped, Radiator connects
   again and repeats the same save; in PostgreSQL the trigger accepts the
   repeat if the first save was made.

## Testing

`tests/run-tests.sh` runs the scripts through 71 scenarios against throwaway
SQLite and PostgreSQL databases and compares each transcript (commands,
output, exit codes, and the final table) with `tests/expected/`, where the
scripts' version shows as `<VERSION>`, and the PostgreSQL version that a
backup names as `<PG>`. The two `anycast` scenarios run
`yubikey-anycast.sh` against a stand-in RADIUS server, which checks each
request the way Radiator does, a stand-in TACACS+ server, and stand-ins for
`ip`, `ss` and `hostname`. `anycast_restart` stops the running check with a
stand-in for `systemctl`: the addresses stay on `lo` for a restart, and the
next check's first login decides; they come off after a stop, a crash, a
start that fails, and when `systemctl` fails or hangs. `anycast_maintenance` runs `maintenance` and the
running check against stand-ins for `vtysh` and `etcdctl`: this server's and
the cluster's maintenance, etcd that doesn't answer, FRR stopped or
refusing, and the line in `frr.conf` added once and removed. `pg_anycast`
renews the check's key by hand in the test's
PostgreSQL, with Radiator's login, and `pg_anycast_run` lets the running check
renew it. `pg_partition` runs `yubikey-partition.sh` with the test's
PostgreSQL as both the local database and the primary, a stand-in for
`systemctl`, and a peer that is a port that listens or doesn't.
`pg_partition_key` gives the anycast check a new key and checks when the
copy gets it: at once, late, or never. In
`anycast_run`, `anycast_restart`, `anycast_maintenance`,
`pg_anycast_run`, `pg_partition` and
`pg_partition_key`, the service that runs in the
background finds a stand-in for `sleep` that waits a tenth of the time
asked, so it checks about ten times a second. `groups`
and `pg_groups` also run Radiator's `GroupAccess` query from `config` on
the database (on PostgreSQL, as Radiator's role). `pg_collation` runs the
lists and that query on a database that sorts by ICU's rules for English,
and checks that they still come out in byte order. `pg_admin` lists, adds and
removes admins. `snapshot` and `pg_snapshot` put the same accounts and
groups in SQLite and PostgreSQL, compare the two JSON objects, and look for
an AES key, a private ID, a PIN or a hash in them. `platforms` and
`pg_platforms` add platforms of a site's own to a database that 2.3.0 made, and
compare the answers of SQLite and PostgreSQL. `records` runs
`yubikey-record.pl` with made-up requests, 3,000 of them with random bytes, and
reads each line with Python's `json`. `install`
runs `install.sh` with stand-ins for `apt-get`, `dpkg-query` and Radiator,
installed in each of the ways it recognizes. `self_update` and
`self_update_cluster` run `yubikey-update` with stand-ins for GitHub and for SSH,
and with real signatures: releases that are signed by another key, not signed, or
changed, and three servers of which one doesn't answer, fails or is not well. `turnkey` runs
`yubikey-turnkey` on `site.example.toml` with fixed secrets
(`tests/turnkey/example-secrets.toml`) and shows everything it writes;
`turnkey_errors` its checks of the input, `turnkey_syslog` the file for rsyslog
and the input of `[syslog]`, `turnkey_secrets` the
secrets it makes, and changed by hand, and `turnkey_rotate` what each
`--rotate` makes anew (and nothing else). `backup` runs `yubikey-backup.sh`'s
settings, `status` and `decrypt` (of whole, changed and cut files), and
`pg_backup` and `pg_backup_restore` its backups, checks and restores in the test's PostgreSQL,
with the test key pair in `tests/turnkey/` (passphrase `test-only`).
`health` runs `yubikey-health.sh` as on a turn-key server, against a
stand-in RADIUS server that checks a password and answers Status-Server,
the stand-in TACACS+ server, and stand-ins for the commands it runs and
the files it reads (under `SYSROOT`): each format, each state, and the
checks that need root, run without it. `health_syslog` runs its `syslog` check
on made-up counters of rsyslog: the syslog server away for 4 and for 5 minutes,
rsyslog started again, stopped and its file just rotated, a RELP server that
hangs, a clock set back, records thrown away, and the connection over IPv4 and
IPv6. It also runs the `disk` check with `/var/log` on a file system of its own.
`health_serve` runs its service:
`--serve` not as root, with a stand-in for `sudo`, for each format and
request, for clients in `ALLOW` and not, and without the sudo rule;
`--root`; and `--poll`, against a listener that starts `--serve` for
each connection, as systemd's socket does.

`make check` and `make test` run the scenarios in a container
(`tests/in-docker.sh`): Ubuntu with PostgreSQL from PostgreSQL's apt
repository, at the versions in `versions.env`, and the tools the scenarios
need (`tests/check/Dockerfile`). So they need Docker, usable without
`sudo`, and no PostgreSQL on your machine. Each run builds the image (Docker
keeps it from the run before, and builds its packages again each week)
with a tag of its own, and removes that tag at the end, so runs in two
folders at once are fine.

```bash
make test                            # every scenario, 2 for each processor at once (4 to 16)
make test SCENARIOS="add verify"     # some scenarios
tests/in-docker.sh --update add      # accept a deliberate change in add; then review it with git diff
JOBS=8 make test                     # 8 at once; JOBS=1 one at a time
```

The results show in the usual order, each failure with its whole diff.

`tests/run-tests.sh` also runs on its own, with the same arguments, as a
normal user. It then needs `bash`, `sqlite3`, `perl`, and, for the
`verify` and `anycast` scenarios, `openssl` and `libcrypt-rijndael-perl`
(`dpkg-deb` for `install`, and Python, the version in
[Versions](#versions) or later, and `openssl` for the `turnkey` ones). Its
`pg_*` and `migrate_*` scenarios need a local PostgreSQL server of the
version in [Versions](#versions), which you can reach as a role with
`CREATEDB` and `CREATEROLE`
(`sudo -u postgres createuser --createdb --createrole "$USER"`); without one
they are skipped. `pg_collation` also needs a server built with ICU, as
Ubuntu's is; without it, it is skipped. They create and drop databases and
roles named `yk_test_<pid>_<N>_*`, one prefix for each scenario.

`tests/radiator/run.sh DIR` tests against Radiator itself, in containers
built from the Radiator packages in `DIR` (see
[The automated test](#the-automated-test)).

### Which tests a change needs

`make check` (the scenarios in the container, `shellcheck -x` on the
scripts, and `make lint`, at the same time: about 15 seconds with 64
processors) runs for every change. `make lint` checks `yubikey-turnkey`
with ruff and ty, for the oldest Python it supports (see
[Versions](#versions)) and for Ubuntu's. It also checks for type hints on
each function, and for a docstring in Google style on each one not inside
another function. It needs `uv`: `uvx` fetches the two tools, at the
versions in `versions.env`. The labs of `tests/radiator/run.sh` take about 10
minutes at once, the longest of them (see
[The automated test](#the-automated-test)), or about an hour one after
another.
So a change runs the labs that use what it changed, and a release, or a new
Radiator version, runs all of them. In the table, the turn-key labs are
`turnkey` to `turnkey5`:

| What changed | Labs |
|---|---|
| `yubikey-db.sh`'s commands, `yubikey-db-migrate.sh`, `yubikey-db-user.example.sh` | `e2e`; the turn-key labs too for the commands `setup.sh` runs (`init-pg`, `import`, `delete`, and those for groups, members, rules, access and service accounts) |
| `yubikey-db.sh config` (Radiator's clauses and hooks), `radiator.example.conf`, `dictionary.yubikey` | `e2e`, `groups`, `ha`, `geo`, `geo2`, the turn-key labs |
| The groups: `radiator-groups.example.conf`, and their queries in `config` | `groups`, the turn-key labs |
| The database's tables | all |
| `yubikey-anycast.sh` | `e2e`, `groups`, `geo`, `geo2`, the turn-key labs |
| `yubikey-partition.sh`, `yubikey-backup.sh` | `geo2`, the turn-key labs |
| `yubikey-health.sh` | `groups`; for its service (`--serve`, `--poll`, `--root`) and its `syslog` check, `turnkey`; for the service by hand, `package`; for maintenance, `turnkey5` |
| `yubikey-record.pl` | `e2e`, `groups`, `syslog`, `geo`, `package`, the turn-key labs |
| `radiator-yubikey.logrotate` | `package`, `turnkey` |
| `[syslog]` in `yubikey-turnkey` (rsyslog's file), and the step `syslog` in `yubikey-turnkey-setup.sh` | `syslog`, `turnkey` |
| `yubikey-pg-clone.sh` | `geo`, `geo2`, the turn-key labs |
| `install.sh` | `package`, the turn-key labs, `upgrade` |
| `packaging/`, the systemd units | `package`, `geo`, `geo2`, the turn-key labs, `upgrade` |
| `yubikey-turnkey`, `yubikey-turnkey-setup.sh` | the turn-key labs; `upgrade` too when it changes what `setup.sh` installs, or how a server is upgraded |
| A lab's script | that lab; `turnkey-lib.sh`, `turnkey-base.Dockerfile`: the turn-key labs and `upgrade`; `geo-lib.sh`, `geo-node.sh`: `geo` and `geo2`; `run.sh`, `Dockerfile`: all |
| `versions.env` | all, then `make docs` for the guide's table; for `PATRONI`, `ETCD` and `FRR` (what the labs ran) or the linters, only `make docs` and `make check` |
| Only this guide, `README.md` or `CHANGELOG.md` | none (rebuild `yubikey-db-guide.html`) |

For example, a change to how `setup.sh` installs packages:

```bash
make check
tests/radiator/run.sh ~/radiator-packages turnkey turnkey2 turnkey3 turnkey4 turnkey5 upgrade   # about 9 minutes, at once
```

## References

- [Radiator reference: `<AuthBy SQLYUBIKEY>`](https://files.radiatorsoftware.com/radiator/ref/AuthBySQLYUBIKEY.html)
- [Radiator reference: `AuthSelect` for SQLYUBIKEY](https://files.radiatorsoftware.com/radiator/ref/AuthSelect_AuthBySQLYUBIKEY.html)
- The Radiator distribution's `goodies/yubikey.cfg` and `goodies/yubikey.txt`
- [YubiKey Manager (`ykman`) documentation](https://docs.yubico.com/software/yubikey/tools/ykman/)
- [PostgreSQL: SSL support](https://www.postgresql.org/docs/current/ssl-tcp.html) and
  [the pg_hba.conf file](https://www.postgresql.org/docs/current/auth-pg-hba-conf.html)
- [PostgreSQL: log-shipping standby servers](https://www.postgresql.org/docs/current/warm-standby.html),
  [`pg_basebackup`](https://www.postgresql.org/docs/current/app-pgbasebackup.html) and
  [libpq connection strings with several hosts](https://www.postgresql.org/docs/current/libpq-connect.html#LIBPQ-MULTIPLE-HOSTS)
