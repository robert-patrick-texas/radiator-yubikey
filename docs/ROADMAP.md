# Roadmap

What is next comes first, then what is not done yet, then what is done. A checked box
is done. Each release's details are in [`CHANGELOG.md`](../CHANGELOG.md), and the
decisions behind them in [`DECISIONS.md`](DECISIONS.md).

## Next

- [ ] **2.3.0:** a log of every change to the accounts and the groups: when, by whom and
  what. It keeps its lines for ever. An admin can clear it, and the log then says when and
  by whom. It changes the tables, so the restore of a backup made with an older schema
  (below) comes with it.
- [ ] **2.3.0:** platforms and roles. A device gets a platform, such as `ios` or `junos`,
  and a group gets a role, such as `admin` or `read-only`. Radiator then sends what that
  type of device needs, over RADIUS and TACACS+.
- [ ] **2.4.0:** a command that adds a platform of the site's own, for a brand that the
  release doesn't know.
- [ ] The accounting records of every server, sent to a central syslog server. Until then,
  each server keeps its own.

## Not done yet

### Upgrades a turn-key setup doesn't cover yet

The guide's [Upgrade a turn-key setup](guide.md#upgrade-a-turn-key-setup) covers a new
release of radiator-yubikey, a newer Radiator, and the updates from Ubuntu and from
PostgreSQL's repository. It lists as not covered yet:

- [ ] Ubuntu's next release.
- [ ] A new CA (the servers' certificates can be renewed today; the CA can't).

### Backups

- [ ] Restore a backup made with an older schema. Only when the schema next changes.

## Done

- [x] **2.2.0** (2027-01-01): commands that list, add and remove the PostgreSQL admins; the
  accounts and groups as JSON for other programs; RADIUS accounting in a log of its own,
  and both accounting logs rotated; the guide's settings for each type of device, not yet
  tested on real devices.
- [x] **2.1.4** (2027-01-01): an admin's database login may have single dots in it, as
  Linux logins such as `jane.doe` have.
- [x] **2.1.3** (2026-12-23): BGP without BFD for a router (`bfd = false`); a restart of
  the anycast check keeps the anycast addresses on small servers too.
- [x] **2.1.2** (2026-12-23): the turn-key servers refuse BFD echo, so a router that uses
  it keeps its BGP sessions; the labs run with Patroni 5.0.0.
- [x] **2.1.1** (2026-12-21): a restart of the anycast check keeps the anycast addresses
  on `lo`; partition mode's copy gets the check's new key within a few checks.
- [x] **2.1.0** (2026-12-21): maintenance mode, which shuts BGP down for a router, a
  server or the cluster; `yubikey-health.sh`, and a service that monitoring hosts poll;
  a turn-key upgrade restarts a service only for new settings.
- [x] **2.0.2** (2026-12-21): a planned switchover no longer refuses a login with groups
  or a service account. Tests: the groups lab stops PostgreSQL while four logins wait.
- [x] **2.0.1** (2026-12-20): a turn-key server restarts Patroni after an unattended
  update of Patroni that `needrestart` missed. Tests: faster labs: the servers' image
  keeps the packages that `setup.sh` installs, and `turnkey3` is split in two.
- [x] **2.0.0** (2026-12-20): PostgreSQL 19 from PostgreSQL's apt
  repository, for new setups only (no upgrade from 1.x); `versions.env`, the one place
  for versions, read by the code, the tests, the labs, the guide and the release notes;
  the Patroni instance `yubikey`; unattended upgrades from PostgreSQL's repository, each
  server at its own hour. Tests: `make check` runs the scenarios in a container; the
  upgrade lab tests the unattended upgrades.
- [x] **1.17.0** (2026-12-20): PostgreSQL 18 and Patroni from PostgreSQL's apt
  repository; `setup.sh --status` says when the first server can take the primary
  back, and the guide how to move it back; a turn-key upgrade restarts the anycast
  check, partition mode and FRR only for new settings. Tests: eleven labs, about 10
  minutes at once, not 14; a repeat mode for the switchover after a rejoin; each lab
  build has its own image tag.
- [x] **1.16.1** (2026-12-20): Perl reads and writes bytes whatever `PERL_UNICODE` says:
  the anycast check's RADIUS logins, generated service passwords, `export`,
  `import --from-export`, `access check` and the migration; a faster preflight in
  `setup.sh`.
- [x] **1.16.0** (2026-12-19): a faster `import` of labels that are not plain ASCII, and
  a faster `setup.sh --alone`; passwords hashed right when `PERL_UNICODE` is set; the
  guide's version chip says when the guide is ahead of the last release. Tests:
  `upgrade.sh` also runs from a release tarball, and the labs' subnets are outside
  Docker's default address pools.
- [x] **1.15.0** (2026-12-08): a new standby on three sites copies the primary at once;
  the anycast check, partition mode and `setup.sh` keep to their times when the clock is
  set back; `yubikey-turnkey` stops with an error on broken input, not a traceback. Less
  time for the tests: `make check` about 10 s, not 35, and the eight labs about 16
  minutes at once, not 65 one after another (`turnkey` is two labs now).
- [x] **1.14.1** (2026-12-06): partition mode logs a failure to update its copy once,
  not twice.
- [x] **1.14.0** (2026-12-06): the group lists and Radiator's group query sorted by their
  bytes on PostgreSQL too; partition mode's sync no longer blocks logins; faster
  `import`, `export` and `member`; a purge deletes the state folders.
- [x] **1.13.0** (2026-12-05): tested with Radiator 4.31, and the PostgreSQL lists sorted
  by their bytes (`COLLATE "C"`), whatever the cluster's collation.
- [x] **1.12.2** (2026-11-02): the backups' key file with 600,000 rounds of PBKDF2, and
  the certificate named `yubikey-backups`.
- [x] **1.12.1** (2026-10-17): a fix for the anycast check, which sometimes took the
  anycast addresses off `lo` twice when it stopped.
- [x] **1.12.0** (2026-10-17): day two for the turn-key setup: `setup.sh --status`,
  encrypted daily backups, a lost server set up again, a server replaced, new passwords
  and keys.
- [x] **1.11.0** (2026-10-16): the turn-key setup of three sites from one input file,
  with `yubikey-turnkey`.
- [x] **1.10.0** (2026-10-16): TACACS+, service accounts and groups, and an anycast
  check that also logs in over TACACS+ and renews its own key.
- [x] **1.9.0** (2026-10-15): a planned switchover no longer leaves a login unanswered
  now and then.
- [x] **1.8.1** (2026-10-15): a test with real Radiator of a user with two YubiKeys.
- [x] **1.8.0** (2026-10-15): a label for each YubiKey, to tell a user's keys apart.
- [x] **1.7.0** (2026-10-14): planned switchovers and clean restarts of the primary no
  longer reject logins.
- [x] **1.6.0** (2026-10-13): the scripts as a Debian package, with `install.sh`.
- [x] **1.5.0** (2026-10-13): partition mode.
- [x] **1.4.0** (2026-10-13): one anycast address for all sites, advertised with BGP
  only while Radiator accepts logins.
- [x] **1.3.0** (2026-10-13): three sites with automatic failover: etcd, PostgreSQL
  under Patroni, and Radiator on each site.
- [x] **1.2.1** (2026-10-13): an OTP is accepted only once, even when it reaches two
  Radiator servers or processes at the same moment.
- [x] **1.2.0** (2026-10-12): two PostgreSQL servers, a primary and a streaming standby.
- [x] **1.1.0** (2026-10-12): PostgreSQL support, a migration from SQLite, `verify`, and
  the guide.
- [x] **1.0.1** (2026-10-06) and **1.0** (2026-10-01): the first releases, on SQLite.
