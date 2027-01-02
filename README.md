# Radiator YubiKey Database Tools

[Latest release](https://github.com/robert-patrick-texas/radiator-yubikey/releases/latest) · [Guide](docs/guide.md) ([web version](https://robert-patrick-texas.github.io/radiator-yubikey/)) · [Changelog](CHANGELOG.md) · [MIT license](LICENSE)

Offline YubiKey one-time-password (OTP) logins for
[Radiator](https://radiatorsoftware.com/) RADIUS, with the YubiKeys in a local
**SQLite** database or a shared **PostgreSQL** database. Radiator checks each
OTP itself with Yubico's AES scheme, so no login depends on Yubico's cloud.

These scripts:

- create the database: one SQLite file, or a PostgreSQL database with an admin
  role and a Radiator role that can only update counters
- add users and YubiKeys one at a time or from a CSV file, and update them
  without resetting the counters that block replayed OTPs
- give each YubiKey a label, such as `primary, slot 1` or `spare, slot 2`,
  to tell a user's YubiKeys apart
- check a user's PIN and OTP exactly as Radiator does (`verify`)
- list, enable, disable and delete users, and back up and restore everything
- print the matching Radiator configuration
- move an installation from SQLite to PostgreSQL while Radiator keeps running
- follow a PostgreSQL primary and standby, so Radiator keeps working on the
  standby after it is promoted
- run on three sites, with PostgreSQL under Patroni moving the primary by
  itself and no OTP lost in a failover (a tested setup in the guide)
- keep logging users in at a site that is cut off from the others, from a
  copy of the keys on its server, and copy the counters back to the primary
  when the network returns (`yubikey-partition.sh`)
- give every site one anycast address, IPv4 and IPv6, that FRR advertises
  with BGP only while the local Radiator accepts logins, and shut BGP down
  on one server, or on all of them, for maintenance (`yubikey-anycast.sh`)
- take logins over TACACS+ as well as RADIUS, add service accounts that log
  in with a password (`svc.NAME`), and check every login against groups:
  which accounts may log in to which devices, with a role that gives each
  type of device what it needs, or with a TACACS+ privilege level, commands
  and RADIUS reply attributes of your own (`radiator-groups.example.conf`)
- keep a log of every change to the accounts, groups and access: when, by
  whom, and what
- back up a PostgreSQL database every day on each server, encrypted for a
  certificate whose private key is kept elsewhere, check the backups on
  any machine, and restore one without making used OTPs valid again
  (`yubikey-backup.sh`)
- check a running server and its cluster in a few seconds: the RADIUS and
  TACACS+ logins and their times, Radiator, BGP, the anycast check,
  Patroni, PostgreSQL, etcd, partition mode, the backups, the records on
  their way to a central syslog server, the disk, the load and the memory,
  as a table, or for Nagios or Checkmk
  (`yubikey-health.sh`); and answer a monitoring host's poll over the
  network with all of it, from a service that runs without root and sends
  no secret (`yubikey-health.socket`)
- set up all of that on three sites from one input file: `yubikey-turnkey`
  makes, from `site.toml`, a folder for each server with a `setup.sh` that
  installs and configures everything on it, and the settings for the
  routers and the devices; `setup.sh --status` then says whether a server
  works, for you and for monitoring, and a lost server is set up again
  from its folder (two lost: `setup.sh --alone` on the third first), or
  replaced with new addresses or a new name; `yubikey-turnkey --rotate`
  makes new passwords and keys, which `setup.sh` puts in place in an order
  that keeps the cluster working; upgrades go one server at a time
  (radiator-yubikey, Radiator's patch releases); and each server installs
  Ubuntu's and PostgreSQL's updates by itself, at its own hour

The scripts come as a Debian package, `radiator-yubikey`, which puts them in
`/opt/radiator-yubikey`. `install.sh` installs it, with the packages that it
and Radiator need, after checking that Radiator is installed (from Radiator
Software's packages or from their source).

Tested with **Radiator**, **Ubuntu Server** and **PostgreSQL** from
PostgreSQL's apt repository (with its Patroni and Ubuntu's etcd for three
sites, and FRR for anycast), at the versions in [`versions.env`](versions.env),
including real Radiator logins in containers (`tests/radiator/run.sh`). The
guide's [Versions](docs/guide.md#versions) and each release's notes show
them as a table. Version 2 sets up new servers: it does not upgrade a server
that version 1 set up.

## Documentation

**[docs/guide.md](docs/guide.md)** is the complete how-to: how it works, a lab
in a container, installing Radiator, programming YubiKeys, SQLite and
PostgreSQL (on the Radiator server, or a separate server over TLS),
configuring Radiator, adding accounts, verifying credentials, maintenance,
moving to PostgreSQL, two database servers with replication and failover,
three sites with automatic failover, partition mode for a site that is cut
off, one anycast address for all sites, groups and TACACS+, the turn-key
setup of all of it, security, troubleshooting, and a reference.
The same guide is published as a web page at
<https://robert-patrick-texas.github.io/radiator-yubikey/>, and
`yubikey-db-guide.html` is that page as a single file for offline use.

## Quick start: SQLite

On an Ubuntu server (see [Versions](docs/guide.md#versions)), with the
Radiator packages from Radiator Software (or Radiator from their source: see
[Radiator server](docs/guide.md#radiator-server)), and the
`radiator-yubikey` package and `install.sh` from a
[release](https://github.com/robert-patrick-texas/radiator-yubikey/releases):

```bash
sudo apt install ./radiator_*_all.deb ./radiator-radius-utilxs_*_amd64.deb
rel=https://github.com/robert-patrick-texas/radiator-yubikey/releases
v=$(curl -fsSLI -o /dev/null -w '%{url_effective}' $rel/latest); v=${v##*/v}   # the latest version
curl -fLO $rel/download/v$v/radiator-yubikey_${v}_all.deb
curl -fLO $rel/download/v$v/install.sh
sudo bash install.sh            # Perl modules, SQLite and PostgreSQL tools, the scripts
cd /opt/radiator-yubikey

sudo ./yubikey-db.sh init --owner radiator:radiator                  # the database
sudo install -m 0640 -o root -g radiator radiator.example.conf /etc/radiator/radiator.conf
sudo install -m 0644 yubikey-record.pl /etc/radiator/yubikey-record.pl    # writes each login as JSON
sudo install -d -m 2750 -o radiator -g adm /var/log/radiator/records
sudoedit /etc/radiator/radiator.conf                                 # your RADIUS clients and secrets
./yubikey-db.sh config | sudo tee /etc/radiator/conf.d/yubikey.conf >/dev/null
sudo systemctl enable --now radiator

sudo ./yubikey-db.sh add             # asks for the username, YubiKey values and PIN
sudo ./yubikey-db.sh verify          # asks for a PIN and an OTP, and checks them as Radiator would
```

Program each YubiKey first with
`ykman otp yubico 2 --serial-public-id --generate-private-id --generate-key`
(see [Program the YubiKeys](docs/guide.md#program-the-yubikeys)).

## Quick start: PostgreSQL on the Radiator server

Follow the SQLite quick start, add PostgreSQL from PostgreSQL's apt
repository (see [PostgreSQL server](docs/guide.md#postgresql-server)), and replace
its `init`, `config`, `add` and `verify` lines with these (run as yourself,
not with `sudo`):

```bash
sudo -u postgres ./yubikey-db.sh -b pg init-pg --admin "$USER"       # roles, database, table
./yubikey-db.sh -b pg config | sudo tee /etc/radiator/conf.d/yubikey.conf >/dev/null
sudo systemctl restart radiator
./yubikey-db.sh -b pg add
./yubikey-db.sh -b pg verify
```

For a PostgreSQL server shared by several Radiator servers, see
[PostgreSQL on a separate server](docs/guide.md#postgresql-on-a-separate-server);
for a second database server that takes over when the first fails,
[Two database servers](docs/guide.md#two-database-servers); and for a
database server on each of three sites, with automatic failover,
[Three sites](docs/guide.md#three-sites), with
[Partition mode](docs/guide.md#partition-mode) for a site that is cut off,
and to give them one address, [Anycast](docs/guide.md#anycast).

## Common tasks

| Task | Command (add `-b pg` for PostgreSQL) |
|---|---|
| List users and YubiKeys | `sudo ./yubikey-db.sh list` |
| Check a user's PIN and OTP | `sudo ./yubikey-db.sh verify -u alice` |
| Load users from CSV | `sudo ./yubikey-db.sh import --dry-run users.csv`, then without `--dry-run` |
| Change a PIN (counters kept) | `sudo ./yubikey-db.sh add --update -u alice -P vvccccbbcdef` |
| Label a YubiKey | `sudo ./yubikey-db.sh label alice vvccccbbcdeg 'spare, slot 2'` |
| Suspend a lost YubiKey | `sudo ./yubikey-db.sh disable alice vvccccbbcdef` |
| Remove a user | `sudo ./yubikey-db.sh delete alice` |
| Encrypted backup | `sudo ./yubikey-db.sh export - \| gpg -e -r backup@example.com > yubikeys.csv.gpg` |
| List, add or remove the admins (PostgreSQL) | `sudo -u postgres ./yubikey-db.sh admin list` (see [the guide](docs/guide.md#admins)) |
| The accounts and groups as JSON, without secrets | `sudo ./yubikey-db.sh snapshot` |
| Who changed what | `sudo ./yubikey-db.sh log` (see [the guide](docs/guide.md#the-change-log)) |
| Give a group a role on every device | `sudo ./yubikey-db.sh access set netadmins '*' admin` (see [the guide](docs/guide.md#roles-and-platforms)) |
| Daily encrypted backups (PostgreSQL) | `sudo systemctl enable --now yubikey-backup.timer` (see [the guide](docs/guide.md#automatic-backups)) |
| Move to PostgreSQL | `./yubikey-db-migrate.sh /etc/radiator/db/yubicred.db` (see [the guide](docs/guide.md#move-from-sqlite-to-postgresql)) |

## Repository

| Path | What it is |
|---|---|
| `yubikey-db.sh` | The management script (`yubikey-db.sh help` lists every option) |
| `install.sh` | Installs the `radiator-yubikey` package with the packages it and Radiator need, after checking for Radiator; `--check` changes nothing |
| `yubikey-db-migrate.sh` | Verified copy from SQLite to PostgreSQL, and counter sync for a cutover |
| `yubikey-db-user.example.sh` | Example wrapper: add or update one test account from variables |
| `radiator.example.conf` | Radiator configuration for YubiKey logins |
| `radiator-groups.example.conf`, `dictionary.yubikey` | Radiator configuration for logins over RADIUS and TACACS+ checked against groups, and the dictionary it loads |
| `yubikey-record.pl`, `radiator-yubikey.logrotate` | The hook with which both configurations write each login and each accounting record as one line of JSON, and the daily rotation of those files, which the package installs in `/etc/logrotate.d` |
| `yubikey-partition.sh` | Partition mode: a copy of the keys on each server, used while it can reach no other site; with `yubikey-partition.service` and `yubikey-partition.example.conf` |
| `yubikey-anycast.sh` | Advertises the anycast addresses (through FRR) only while the local Radiator accepts logins; with `yubikey-anycast.service` and `yubikey-anycast.example.conf` |
| `yubikey-backup.sh` | Daily encrypted backups of PostgreSQL, and their check and restore; with `yubikey-backup.service`, `yubikey-backup.timer` and `yubikey-backup.example.conf` |
| `yubikey-health.sh` | Checks a running server and its cluster, and prints a table, or a monitoring plug-in's output for Nagios or Checkmk; with `yubikey-health.example.conf`. Its service for monitoring answers polls over the network (`--poll`): `yubikey-health.socket`, `yubikey-health@.service`, and its sudo rule, `yubikey-health.sudoers` |
| `yubikey-update` | Installs the newest release from GitHub, after checking its signature: on one machine, or on the three servers of a turn-key setup, one at a time |
| `yubikey-pg-clone.sh` | Makes a new PostgreSQL standby for Patroni without waiting for a checkpoint: a copy of Debian's `pg_clonecluster_patroni`, with `--checkpoint=fast` |
| `yubikey-turnkey`, `yubikey-turnkey-setup.sh` | The turn-key setup of three sites from `site.toml` (see `site.example.toml`) |
| `users.example.csv` | Sample CSV file (test values only) |
| `VERSION` | The version, which every script reads from it (`-V` shows it) |
| `versions.env` | The version of each part it is built and tested with (Ubuntu, Radiator, PostgreSQL, Patroni and the rest), in one place: the scripts, the package, the tests, the guide and the release notes read it |
| `docs/guide.md` | The guide; `docs/build-guide.sh` makes `yubikey-db-guide.html` from it, with `docs/guide-template.html`, and puts in the versions table that `docs/versions-table.sh` makes from `versions.env` |
| `yubikey-db-guide.html` | The guide as one web page; `.github/workflows/pages.yml` publishes it on GitHub Pages |
| `CHANGELOG.md`, `LICENSE` | Every release; the license |
| `docs/ROADMAP.md`, `docs/DECISIONS.md` | What is next, not done yet and done; the design decisions |
| `AGENTS.md`, `CLAUDE.md` | How to work on the project: the commands, the rules and the release steps (`CLAUDE.md` loads `AGENTS.md`) |
| `Makefile` | The common commands: `make check`, `make labs`, `make docs`, `make deb` (`make help` lists them) |
| `packaging/` | `build-deb.sh` builds the `radiator-yubikey` package (into `dist/`), from `debian/`; `release.sh` builds, signs and publishes a release; `release-signers` has the keys that a release may be signed with |
| `tests/run-tests.sh` | Regression tests of the scripts against SQLite and PostgreSQL; the expected transcripts are in `tests/expected/`, and the turn-key tests' made-up secrets and key pair in `tests/turnkey/` |
| `tests/in-docker.sh`, `tests/check/` | Run `tests/run-tests.sh` in a container with PostgreSQL, at the versions in `versions.env`, built from `tests/check/Dockerfile` (`make check` and `make test` use it) |
| `tests/radiator/` | Tests against Radiator itself, in containers (bring your own Radiator packages) |
| `tests/make-otp.sh` | Makes OTPs for test keys, for testing without a YubiKey |

## Testing

```bash
make check                                   # 71 scenarios in a container, shellcheck, and ruff and ty
tests/radiator/run.sh ~/radiator-packages    # 161 + 285 + 63 + 63 + 112 + 116 + 61 + 235 + 68 + 48 + 53 + 85 + 108 checks with real Radiator, in Docker, at once
```

`make check` runs the scenarios in a container with PostgreSQL, so it needs
Docker; it runs shellcheck, and ruff and ty on `yubikey-turnkey`, beside them.
Every change runs it. See [Testing](docs/guide.md#testing) in the guide, and
[`AGENTS.md`](AGENTS.md).

## License

[MIT](LICENSE).

## References

- [Radiator reference: `<AuthBy SQLYUBIKEY>`](https://files.radiatorsoftware.com/radiator/ref/AuthBySQLYUBIKEY.html)
- [YubiKey Manager (`ykman`) documentation](https://docs.yubico.com/software/yubikey/tools/ykman/)
