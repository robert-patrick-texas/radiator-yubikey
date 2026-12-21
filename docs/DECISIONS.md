# Decisions

The choices that shape radiator-yubikey, each with the date it was made. The guide,
[`guide.md`](guide.md), describes the result; [`ROADMAP.md`](ROADMAP.md) says what is
still to do.

- **Decided** is fixed: change it only by a new decision that says so.
- **Proposed** is the working answer: build it, and keep it easy to change.
- **Open** is not to be settled in code.

A new decision gets the next free ID, and a change to an old one names the decision it
replaces.

## Decided

| ID | Decision |
|---|---|
| D-01 | **Support:** Ubuntu 26.04 LTS, PostgreSQL 18 or later, and Radiator 4.30 (2026-10-12; Ubuntu 24.04 and PostgreSQL 16 were dropped). |
| D-02 | **One management script,** `yubikey-db.sh`, with a SQLite and a PostgreSQL backend (`-b sqlite\|pg`). A separate one-off script, `yubikey-db-migrate.sh`, moves SQLite to PostgreSQL. SQLite stays supported (2026-10-06). |
| D-03 | **PostgreSQL connections go through libpq** (a service, or `PGHOST` and the like). Passwords come only from `~/.pgpass` or peer authentication, never from a command line. Radiator's role may read the lookup columns and update only the counters and the access time (2026-10-06). |
| D-04 | **Radiator servers share one PostgreSQL database** rather than a SQLite file each, so an OTP used on one server can't be replayed on another (2026-10-06). |
| D-05 | **Counters only move forward:** a trigger refuses an older counter, so an OTP is accepted once even when two servers or processes check it at the same moment. A migration copies the counters, because resetting them would allow replay (1.2.1, 2026-10-13). |
| D-06 | **Radiator runs as a farm** of 4 processes with a shared duplicate cache (1.2.1, 2026-10-13). |
| D-07 | **Three sites, West, East1 and East2,** each run PostgreSQL 18 under Patroni with an etcd member, Radiator and a BGP speaker. Replication is quorum-synchronous with one synchronous standby. West becomes primary only as a last resort, and one server is down at a time for maintenance (2026-10-13). |
| D-08 | **Partition mode:** a server that reaches neither a primary nor another site logs users in from its own copy of the keys, and merges the counters forward when the network returns. The accepted risks are an OTP replayed across the partition, and a disable that doesn't reach the cut-off side until then. The copy is pulled every 300 s, and again when partition mode starts (2026-10-13). |
| D-09 | **Anycast:** one IPv4 and one IPv6 address for RADIUS (UDP 1812 and 1813) and TACACS+ (TCP 49), advertised with BGP only while a real login check passes on the server. Any failed check withdraws it, and the check's own key renews itself before it runs out (2026-10-15). |
| D-10 | **Accounts by username:** people log in with YubiKeys, and service accounts (`svc.*`) with a password. User groups may use device groups, and the devices are defined in Radiator include files (2026-10-15). |
| D-11 | **A label for each YubiKey,** the seventh CSV field. An empty label on an update keeps the old one (1.8.0, 2026-10-15). |
| D-12 | **A Debian package** installs the scripts in `/opt/radiator-yubikey`. Radiator is not a dependency, since sites install it from Radiator Software's packages or from source; `install.sh` installs the rest and tells the operator if Radiator is missing. The license is MIT (1.6.0, 2026-10-13). |
| D-13 | **Backups are encrypted to a certificate** (CMS, AES-256-GCM, RSA-OAEP), and 7 are kept by default. The private key file is protected with 600,000 rounds of PBKDF2; OpenSSL refuses GCM for key files, so the file itself stays CBC (1.12.0 and 1.12.2, 2026-10-16 and 2026-11-01). |
| D-14 | **The version lives only in `VERSION`** (1.8.0). From 1.1.0, each release is a GitHub release with the tarball, the package and a stamped `install.sh`; 1.0 and 1.0.1 are not published as releases (2026-10-12). |
| D-15 | **Testing:** every change runs the scenarios and shellcheck, a change runs the labs that use what it changed, and a release runs all seven. Each lab has a time limit, so a hang fails fast (2026-10-17). |
| D-16 | **The sites are called West, East1 and East2** in every document, test, commit and release note, never by their locations (2026-10-13). |
| D-17 | **The scripts set the order of what they list,** not the server's locale: a PostgreSQL query that sorts text says `COLLATE "C"`, the order of the bytes, which is SQLite's order too. No script may need a system locale or a cluster collation to be set (the owner, 2026-12-03). First in `list`, `export` and `service list` (1.13.0); then in the sorts that both backends share, `group list`, `access list`, `access check` and Radiator's group query, which add `COLLATE "C"` on PostgreSQL only (2026-12-06). |
| D-18 | **PostgreSQL stays at 18, as Ubuntu 26.04 packages it.** PostgreSQL 19 and a package repository other than Ubuntu's are not taken up now; the move to the next major version stays on the roadmap (the owner, 2026-12-03). Changed by D-23: PostgreSQL 18 and Patroni now come from PostgreSQL's apt repository. Changed by D-25: PostgreSQL 19, for new setups only. |
| D-19 | **Radiator 4.31** replaces 4.30 in D-01: the tests, the guide and the examples use 4.31-1. Radiator 4.31 changes none of the modules that the logins, the groups and the database hooks use, so a server on 4.30 keeps working unchanged (the owner, 2026-12-05). |
| D-20 | **The labs run at the same time** (`make labs`), each with its own containers, networks, volume and lock, so the longest lab sets the length of a run. The turn-key tests are two labs, `turnkey` and `turnkey2`, and `upgrade` has a lab of its own. This changes D-15: a release runs all eight labs (the owner, 2026-12-06). Changed by D-24: eleven labs. |
| D-21 | **A new standby's copy starts at once.** Patroni copies the primary with the package's `yubikey-pg-clone.sh`: Debian's `pg_clonecluster_patroni` with `pg_basebackup --checkpoint=fast`. Debian's script passes no option to `pg_basebackup`, so the copy waited up to 4.5 minutes for a checkpoint. Patroni's own `basebackup` method was not taken: it skips Debian's `pg_createcluster`, which makes the cluster's files in `/etc/postgresql` (the owner, 2026-12-06). |
| D-22 | **Every change also lints `yubikey-turnkey`** with ruff and ty, for Python 3.11 (the oldest it supports) and 3.14 (Ubuntu 26.04's). `make check` runs the lint beside the scenarios and shellcheck, and `uvx` fetches the versions that the `Makefile` names. This changes D-15 (the owner, 2026-12-08). |
| D-23 | **PostgreSQL 18 and Patroni come from PostgreSQL's own apt repository** (`apt.postgresql.org`), which `setup.sh` adds with the script and key that Ubuntu's `postgresql-common` ships; etcd, FRR and the rest stay Ubuntu's. The repository has each 18.x release within days, and Patroni 4.1.6 where Ubuntu has 4.1.0. PostgreSQL stays at major version 18: the packages are named (`postgresql-18`), because the repository's `postgresql` brings 19. This changes D-18 (Ubuntu's packages only); the move to 19 stays on the roadmap (the owner, 2026-12-20, once all labs passed with these packages). Changed by D-25: PostgreSQL 19, for new setups only, at the major version in `versions.env`. |
| D-24 | **A long lab is split into labs that run at once, and a lab does at once what its test does not need in order:** `geo` and `geo2` for three sites, `turnkey` to `turnkey4` for the turn-key setup, each with its own names, subnets and lock. Each check is in exactly one lab; only the setup checks repeat. Eleven labs pass in about 10 minutes at once, not 14. This changes D-20: a release runs all eleven labs (the owner, 2026-12-20). Changed by D-26: `turnkey3` split in two. |
| D-25 | **PostgreSQL 19 for new setups only, and one place for versions.** 2.0.0 sets up new servers with PostgreSQL 19. It does not upgrade a server that 1.x set up (PostgreSQL 18): `setup.sh` stops on one before it changes anything, and the move is the operator's. `versions.env` is the one place for the versions of Ubuntu, Radiator, PostgreSQL, Patroni, etcd, FRR, the oldest Python and the linters. The code, the tests, the labs, the guide and the release notes read it, so a new PostgreSQL or Patroni needs a change there only. The Patroni instance is named `yubikey` (`/etc/patroni/yubikey.yml`, `patroni@yubikey`), with no version in it. Unattended upgrades also take PostgreSQL's repository, each server at its own hour: one hour apart from 06:00 UTC, the first server last, so two servers never restart Patroni at once. A new PostgreSQL major version doesn't come that way: it is another package. `make check` runs the scenarios in a container, with PostgreSQL at the version in `versions.env`. This changes D-18 and D-23 (the owner, 2026-12-20). A later change of `POSTGRESQL` in `versions.env` is the same: a new major version of radiator-yubikey, which sets up new servers and stops on a cluster of another major version. |
| D-26 | **The labs take less time.** The longest lab sets the time of `make labs`, so `turnkey3` is split into `turnkey3` and `turnkey5`, as D-24 split the others. The servers' image of the turn-key labs keeps the packages that `setup.sh` downloads, so a lab doesn't download them again. Its package lists stay empty, so `setup.sh` still runs its own apt steps, and the labs test them. A release runs all the labs, whatever their number. This changes D-24 (the owner, 2026-12-20). |

## Proposed

None.

## Open

None recorded.
