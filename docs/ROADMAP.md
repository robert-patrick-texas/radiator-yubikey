# Roadmap

What is next comes first, then what is not done yet, then what is done. A checked box
is done. Each release's details are in [`CHANGELOG.md`](../CHANGELOG.md), and the
decisions behind them in [`DECISIONS.md`](DECISIONS.md).

## Next

None chosen: the owner names the next item, from "Not done yet" or anew.

## Not done yet

### Upgrades a turn-key setup doesn't cover yet

The guide's [Upgrade a turn-key setup](guide.md#upgrade-a-turn-key-setup) covers a new
release of radiator-yubikey, a newer Radiator, and Ubuntu's updates. It lists as not
covered yet:

- [ ] PostgreSQL's next major version.
- [ ] Ubuntu's next release.
- [ ] A new CA (the servers' certificates can be renewed today; the CA can't).

### Backups

- [ ] Restore a backup made with an older schema. Only when the schema next changes.

### Testing time

Less time for the tests, by faster tests and more of them at once. `make check` took
about 35 s, and now about 10 s with 8 processors or more. The labs took about 65
minutes one after another, and now about 16 minutes at once.

- [x] `make labs` runs the labs it names at the same time, not one after another.
- [x] A shorter `turnkey` lab: it is now two labs, `turnkey` and `turnkey2`, which
  run side by side in about 16 minutes. `upgrade` has a lab of its own, and runs
  beside them.
- [x] Shorter slow scenarios: `pg_partition` 7 s, `anycast_run` 3 s and `pg_backup`
  9 s, alone; `pg_anycast` stays at 10 s.

## Done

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
