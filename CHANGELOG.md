# Changelog

## Unreleased

### Tests

- `tests/radiator/upgrade.sh` starts from 2.5.0 (its git tag), not 2.4.0.
- The scenario `self_update_cluster` also runs `yubikey-update` from a package
  that is unpacked in a folder, for servers of a version before it.

## 2.5.0 - 2027-01-02

This release adds `yubikey-update`, a command that installs the newest release
from GitHub, and its releases are signed from now on. The command already
upgrades a turn-key setup from 2.4.0. On the admins' machine, next to
`site.toml`, unpack this package and run the command from there:

`dpkg-deb -x radiator-yubikey_2.5.0_all.deb new && new/opt/radiator-yubikey/yubikey-update --cluster site.toml`

Or upgrade by hand as before: run this release's `yubikey-turnkey` with the same
`site.toml`, the same `secrets.toml` and its package (`-p`), copy the folders,
and run `setup.sh` on the primary first, then on the other two, one at a time
(see [Upgrade a turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)). On a
server set up by hand, install the package. This release changes nothing in the
database or in Radiator's configuration.

### Added

- **An update command:** `yubikey-update` gets the newest release from GitHub,
  checks its signature, shows what is new, asks, and installs it. `--check`
  only says whether there is a newer one. Nothing updates by itself (D-39).
- `yubikey-update --cluster site.toml`, on the admins' machine, upgrades the
  three servers of a turn-key setup over SSH: the folders, a backup on the
  primary, then the primary, and the others one at a time. After each, it waits
  until `setup.sh --status` and the health checks are no worse than before. It
  stops at the first server where something fails. Run again, it goes on with
  the servers that aren't done.
- **Releases are signed:** each has `SHA256SUMS`, with the checksums of its
  files, and `SHA256SUMS.sig`. The package has the keys that a release may be
  signed with, in `release-signers` (D-38). The guide's [Update from
  GitHub](docs/guide.md#update-from-github) says what is checked, and how to
  update without a way to GitHub.
- `ssh` in a `[[server]]` of `site.toml` says how `yubikey-update` logs in to
  that server, when it isn't the `fqdn`.

### Changed

- A release no longer has a `.sha256` file for each of its files: `SHA256SUMS`
  takes their place.
- The package recommends `curl` and `openssh-client`, which `yubikey-update`
  needs. Ubuntu Server has both.

### Tests

- New scenarios `self_update` and `self_update_cluster`, with real signatures:
  a release signed by another key, for another purpose, or not at all; files
  that were changed; an old release under a new name; and three servers of
  which one doesn't answer, fails, or isn't well after.
- The lab `upgrade` ends with `yubikey-update --cluster`, from an HTTPS server
  in place of GitHub, over SSH, with a login every second all along; then it
  updates a single machine with `apt`.
- `packaging/release.sh` builds, signs and publishes a release, and says what
  it does as it goes. `--dry-run` rehearses it.
- `tests/radiator/upgrade.sh` starts from 2.4.0 (its git tag), not 2.3.0. It
  checks that the records go on in the same file through an upgrade.

## 2.4.0 - 2027-01-02

This release writes the logins and the accounting as JSON, and can send them to
a central syslog server. It also takes a type of device that it doesn't know.
**The log files change their names, their folder and their format:** a tool
that reads the old ones needs a change. **It also closes a hole:** in 2.3.0 and
older, somebody who may change the groups could make Radiator run a command on
its server (see Fixed).

On a turn-key setup, run this release's `yubikey-turnkey` with the same
`site.toml`, the same `secrets.toml` and its package (`-p`). Copy the folders,
and run `setup.sh` on the primary first, then on the other two, one at a time
(see [Upgrade a turn-key
setup](docs/guide.md#upgrade-a-turn-key-setup)). This upgrade restarts Radiator
once on each server. Nothing goes to a syslog server until you add `[syslog]` to
`site.toml`. On a server set up by hand, install the package, and run `init`
once. Your `radiator.conf` goes on writing the old files until you change it
(see [After upgrading the
scripts](docs/guide.md#after-upgrading-the-scripts)). **On several servers, use
a platform of your own only once all of them run this version:** in partition
mode, an older one doesn't know it.

### Added

- **A central syslog server:** with `[syslog]` in `site.toml`, each turn-key
  server sends its records there: every login, accepted or refused, and the
  accounting over TACACS+ and RADIUS. The server's own rsyslog sends them, one
  line of JSON each (RFC 5424). Radiator doesn't talk to the syslog server, so
  one that is down never holds up a login. Records wait on the disk until it is
  back, up to 1 GB of each type. Without `[syslog]`, nothing is sent (D-36).
- Four methods: RELP, or syslog over TLS, TCP or UDP. TLS needs the certificate
  of the syslog server's CA (`ca`), and each side then checks the other's name.
  TCP, UDP, and RELP without `ca` send in clear text: `yubikey-turnkey` warns.
  One port takes everything, or `[syslog.ports]` gives the logins, the TACACS+
  and the RADIUS accounting a port each.
- **A filter for a network tool's routine work:** `[[syslog.quiet]]` leaves out
  the commands that you name, for one account and its own addresses, and its
  accepted logins if you say so. A refused login, another command or another
  address is always sent. Once an hour, one line says how many records of each
  account were left out. The files on the servers keep them all.
- `setup.sh` has a step `syslog`. It adds a file of its own in `/etc/rsyslog.d`
  and changes no other. It checks rsyslog's whole configuration first. When
  there is a fault, it puts the file from before back, and rsyslog runs on.
  When you take `[syslog]` out of `site.toml`, it removes what it made.
- **The health check has a row `syslog`:** how many records wait, and whether a
  connection to the syslog server is open. It warns when records wait and none
  was sent for 5 minutes, when the server stops answering, when rsyslog doesn't
  run or doesn't send, and when records were thrown away. It is never critical,
  because the logins don't need the syslog server. `setup.sh --status` has the
  same line, and the metric is `syslog_waiting`.
- `[logs] keep_months` in `site.toml` sets how long each server keeps its
  records of the logins and the accounting: 1 to 120 months of 31 days, 12 by
  default. A change restarts nothing.
- **A platform of your own,** for a brand that the tool doesn't know:
  `platform add NAME` takes the RADIUS attributes that its devices get, the
  TACACS+ rule for its service, or both. `<role>` stands for the brand's name
  for a role, and `<level>` for the role's privilege level. A device with no
  platform gets its RADIUS attributes too, until `platform off NAME`.
  `platform add --update` changes it, and `platform delete` removes it with the
  roles' names on it (D-37).
- `[[platform]]` in `site.toml` has a platform of the site's own, with the
  names for the roles and the lines for Radiator's dictionary. `setup.sh` makes
  each one once, before the groups.
- `/etc/radiator/dictionary.local` is for the attributes that Radiator's
  dictionary lacks. `radiator-groups.example.conf` loads it after
  `dictionary.yubikey`, and a turn-key setup always writes it. On a server set
  up by hand, make the file (it can be empty): without it, Radiator starts,
  with an error in its log.

### Changed

- **Radiator writes each login and each accounting record as one line of
  JSON.** The files are `logins.log`, `tacacs.log` and `radius.log`, in the new
  folder `/var/log/radiator/records`. They take the place of
  `authentication.log`, `tacacs-accounting.log` and `radius-accounting.log`.
  The time is in UTC, with microseconds. A TACACS+ command has a field of its
  own, with its arguments. A tool that reads the old files needs a change.
- A RADIUS accounting record holds the account, the device, the event, and the
  session's ID, time and bytes (`session_time`, `bytes_in`, `bytes_out`). It no
  longer holds the other attributes that `radius-accounting.log` had, such as
  the device's port and the packets.
- The group `adm` can read the records, so that rsyslog can. No line holds the
  password, the PIN or the OTP of a login. A command is there as the device
  sent it, also when somebody typed a password in it.
- The records rotate every day, and are compressed a day later. The package
  keeps them for 372 days (`/etc/logrotate.d/radiator-yubikey`).
- Nothing deletes the old files: the guide's [After upgrading the
  scripts](docs/guide.md#after-upgrading-the-scripts) has the command. On a
  turn-key setup, `setup.sh` changes to the new ones. A server set up by hand
  goes on with the old ones until you install the hook `yubikey-record.pl` and
  take over the new clauses.
- The database's table `platforms` has two new columns. Run `init` once: it
  says `Added the columns for platforms of your own`. Until then, the commands
  for service accounts, groups, roles and platforms stop, and so do `snapshot`
  and `log`. Radiator's clause has the same query as before.
- `snapshot` has `radius_reply` and `tacacs_rule` for each platform. Both are
  empty for a built-in one.
- The health check's row `disk` also looks at `/var/log`, when that is a file
  system of its own. Its metric is `disk_log`.
- `yubikey-turnkey` refuses a `reply` of a `[[group]]` that `access set -r`
  refuses, and a rule that ends with a backslash. Before, `setup.sh` was the
  first to find such a reply.

### Fixed

- **Somebody who may change the groups could run a command on Radiator's
  server,** as the user `radiator`, with the reply attribute `Exec-Program` in
  `access set -r`, or with two command rules that end with a backslash. Both
  are refused now. What is there already stays as it is: look for it with
  `access list`, and delete it. An admin of the database can still write such a
  text with `psql`.
- `access set -r` refuses a quoted value that ends with a backslash. It took
  one before, but Radiator read on past the quote, into the next attribute.
- `install.sh --yes` no longer stops when a file of the package in `/etc` was
  changed on the server and the package has a new one. It keeps the server's
  file, and the package's is beside it, as `.dpkg-dist`. Until now, such an
  upgrade failed without a terminal. On a server set up by hand, a kept
  `/etc/logrotate.d/radiator-yubikey` doesn't rotate the new records: put the
  package's file in its place.

### Tests

- A new lab, `syslog`: Radiator, rsyslog with Ubuntu's own settings, and a
  syslog server that goes away and comes back, over each of the four methods.
  It also tests certificates with a wrong name, the filter, and a fault in
  rsyslog's configuration.
- Five new scenarios. `records` runs the hook with made-up requests, 3,000 of
  them with random bytes, and Python's own JSON reader reads each line.
  `platforms` and `pg_platforms` add platforms to a database that 2.3.0 made.
  `turnkey_syslog` checks the file for rsyslog, and `health_syslog` the health
  check, on made-up counters.
- The lab `groups` adds a platform of the site's own on both databases, and
  logs in to it over RADIUS and TACACS+. It checks that a read-only role gets
  the same answers to 14 other services and commands as without it. It also
  checks the records: their fields, an IPv6 device, a name that isn't UTF-8, a
  command of 19 KB, and 120 at once from Radiator's four processes.
- The lab `turnkey` adds a syslog server over RELP with TLS, from `site.toml`:
  the records of the three servers, the filter, the server away and back, new
  certificates, and `[syslog]` taken out again.
- `tests/radiator/upgrade.sh` starts from 2.3.0 (its git tag), not 2.2.0. It
  checks that the old logs stay and the records begin, and adds a platform to
  the database that 2.3.0 made.

## 2.3.0 - 2027-01-01

This release keeps a log of every change to the accounts and groups, and gives
groups roles that fit every type of device. On a turn-key setup, run this
release's `yubikey-turnkey` with the same `site.toml`, the same `secrets.toml`
and its package (`-p`). Copy the folders, and run `setup.sh` on the primary
first, then on the other two, one at a time (see [Upgrade a turn-key
setup](docs/guide.md#upgrade-a-turn-key-setup)). This upgrade restarts Radiator
once on each server, for its new query. On a server set up by hand, install the
package, then run `init` once, install `dictionary.yubikey` again and write
Radiator's clause again (see [After upgrading the
scripts](docs/guide.md#after-upgrading-the-scripts)). **On several servers, use
roles only once all of them run this version:** in partition mode, an older one
doesn't know a role's command rule.

### Added

- **A log of every change** to the accounts, groups, members, access, rules,
  roles and platforms: when, by whom, and what. It never holds a secret.
  `yubikey-db.sh log` shows it, also as JSON. In PostgreSQL, it also has the
  changes made with psql. `log clear` empties it, as `postgres` only, and the
  log then says so (D-34).
- **Roles** for groups: `access set GROUP DEVICE_GROUP admin`, `read-only`, or
  one of your own. Each type of device gets what it needs for the role, over
  TACACS+ and RADIUS. `role list`, `set`, `name` and `delete` manage them
  (D-35). Access with a privilege level works as before.
- **Platforms,** the types of device: `ios`, `nxos`, `asa`, `junos`, `aoscx`,
  `panos`, `infoblox`, `wti` and `linux`. Over RADIUS, a device with a platform
  (`NasType` in its `<Client>`, `platform` in `site.toml`) gets only its own
  attributes. One without gets those of every type. `platform on` and
  `platform off` choose which.
- WTI console servers and power units: their RADIUS attribute in
  `dictionary.yubikey`, and their settings in the guide.
- A Nexus can get its role over TACACS+ too.
- `access check USER DEVICE_GROUP PLATFORM` shows what an account gets on that
  type of device.
- `snapshot` has the roles, the platforms, and the role of each access.

### Changed

- A restore (`yubikey-backup.sh restore`) keeps the change log. It also takes a
  backup made by an older version, and brings its tables up to date in the same
  transaction.
- A restore locks the database's tables before it reads what to keep. Until now,
  a login or a change made while it waited for a lock could be lost, and with the
  login its counter: that OTP could then be used once more.
- `add --update` and `import --update` change a YubiKey's row in place, where
  they deleted it and added it again.
- Commands that change something, and those for groups, stop on a database of
  an older version until `init` has run.
- Radiator's clause `GroupAccess` has a new query. Write it again with
  `config`, as the guide's [After upgrading the
  scripts](docs/guide.md#after-upgrading-the-scripts) says.
- `access list` has a column for the role, and `group list` shows it.

### Fixed

- Partition mode's copy takes RADIUS reply attributes and command rules with a
  backslash in them, such as a Nexus role. Until now, one such text stopped every
  update of the copy, and `yubikey-partition.sh status` said so.

### Tests

- New scenarios for the log and the roles, on SQLite and PostgreSQL. The groups
  lab logs in from a device of each platform. The upgrade lab restores a backup
  that the older version made.
- `tests/radiator/upgrade.sh` starts from 2.2.0 (its git tag), not
  2.1.4.

## 2.2.0 - 2027-01-01

This release adds commands that manage the PostgreSQL admins and that print
the accounts and groups as JSON. Radiator now records RADIUS accounting. To
upgrade, install this release's package as before. On a turn-key setup, run
this release's `yubikey-turnkey` with the same `site.toml`, the same
`secrets.toml` and its package (`-p`). Copy the folders, and run `setup.sh` on
the primary first, then on the other two, one at a time (see [Upgrade a
turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)). This upgrade
restarts Radiator once on each server, for its new settings. A server set up
by hand with `radiator-groups.example.conf` needs two changes to record RADIUS
accounting (see [After upgrading the
scripts](docs/guide.md#after-upgrading-the-scripts)).

### Added

- `yubikey-db.sh -b pg admin list`, `admin add LOGIN` and `admin remove LOGIN`
  manage the PostgreSQL logins that may change the accounts. `remove` deletes
  the login and ends its sessions. It refuses the only admin, and a login with
  other rights in PostgreSQL. Until now, a login taken out of `[admin]
  logins` in `site.toml` kept its role in the database.
- `yubikey-db.sh snapshot` prints the accounts, service accounts and groups,
  with their access and rules, as one JSON object for other programs. It
  holds no AES key, private ID, PIN or password.
- `radiator-groups.example.conf` records RADIUS accounting in
  `/var/log/radiator/radius-accounting.log`. Until now, Radiator answered it
  and kept nothing. Each server keeps the records that it took itself.
- The package rotates `tacacs-accounting.log` and `radius-accounting.log` every
  month, and keeps 25 (`/etc/logrotate.d/radiator-yubikey`). Until now,
  nothing rotated `tacacs-accounting.log`. If you have a logrotate file of your
  own for it, remove that one: logrotate refuses a log that two files name.
- `dictionary.yubikey` has `Cisco-VPN-Privilege-Level`, the privilege level of
  a RADIUS login on a Cisco ASA.
- The guide has the settings for each type of device: what its group needs, and
  what to set on the device. The devices' part comes from the vendors'
  documents: no real device has been tested yet.

### Tests

- New scenarios: `pg_admin`, `snapshot` and `pg_snapshot`.
- `tests/radiator/e2e.sh` and `turnkey.sh` add and remove an admin.
- `tests/radiator/groups.sh` sends what Junos, PAN-OS, Infoblox and NX-OS
  ask for over TACACS+, one RADIUS reply for every type of device, and RADIUS
  accounting.
- `tests/radiator/package.sh` rotates the accounting logs.
- `tests/radiator/geo.sh` and `geo2.sh` wait until West may confirm East1's
  commits again before they take East2 away. `geo2.sh` could cut the link
  too soon, and the first login at East1 then got no answer.
- `tests/radiator/upgrade.sh` starts from 2.1.4 (its git tag), not
  2.1.3.

## 2.1.4 - 2027-01-01

With this release, an admin's database login may have dots in it, such as
`jane.doe`. To upgrade, install this release's package as before. On a
turn-key setup, run this release's `yubikey-turnkey` with the same
`site.toml`, the same `secrets.toml` and its package (`-p`). Copy the
folders, and run `setup.sh` on the primary first, then on the other two,
one at a time (see [Upgrade a turn-key
setup](docs/guide.md#upgrade-a-turn-key-setup)).

### Added

- An admin's database login may have single dots in it, as Linux logins such
  as `jane.doe` have: in `[admin] logins` in `site.toml`, and with
  `yubikey-db.sh -b pg init-pg --admin`. With the same name as the Linux
  login, the admin needs no password on the servers. The guide says how to
  add an admin to a turn-key setup.

### Changed

- The HTML guide's text, notes and lists use the full width of their column,
  as its tables do. A long command in a table wraps, so the Troubleshooting
  table no longer scrolls sideways.

### Tests

- `pg_init`, `turnkey_errors` and `turnkey_rotate`: admin logins with dots.
- `tests/radiator/turnkey.sh` adds the admin `jane.doe`, who changes a group
  over the network and on the primary.
- `tests/radiator/upgrade.sh` starts from 2.1.3 (its git tag), not
  2.1.2.

## 2.1.3 - 2026-12-23

This release adds BGP without BFD for a router where BFD doesn't work. It
also keeps the anycast addresses on small servers when the anycast check
restarts. To upgrade, install this release's package as before. On a
turn-key setup, run this release's `yubikey-turnkey` with the same
`site.toml`, the same `secrets.toml` and its package (`-p`). Copy the
folders, and run `setup.sh` on the primary first, then on the other two,
one at a time (see [Upgrade a turn-key
setup](docs/guide.md#upgrade-a-turn-key-setup)). This upgrade can still
take each server's anycast addresses away once, for about 5 s.

### Added

- `bfd = false` in a `[[server.router]]` of `site.toml`: BGP without BFD
  with that router, for one where BFD doesn't work, such as a pair of
  Cisco Nexus switches with a vPC. The server then asks the router for
  BGP timers of 3 and 10 s, so that the router drops a server that stops
  within 10 s. `routers.md` says so for that router, and the server's
  firewall doesn't open UDP 3784 to it. Without the line, nothing changes.

### Fixed

- A restart of the anycast check keeps the anycast addresses on `lo` on
  small servers too. In 2.1.1 and 2.1.2, the addresses could still come
  off for about 5 s: systemd's stop signal also ended the `systemctl`
  with which the check asks whether it is a restart, and the check took
  that for a no. It now asks again. The 2.1.2 notes said that the
  addresses stay through an upgrade from 2.1.1: on some servers they came
  off once. The upgrade to this release can still take them off once,
  because the old script handles that stop.

### Tests

- The scenario `anycast_restart` also ends `systemctl` with a TERM, twice
  and each time.
- `tests/radiator/turnkey5.sh` sets up West's second router without BFD,
  while that router still has it, and checks that its sessions hold. The
  lab has 85 checks.
- `tests/radiator/upgrade.sh` starts from 2.1.2 (its git tag), not
  2.1.1.

## 2.1.2 - 2026-12-23

With this release, a turn-key server keeps its BGP sessions with a router
that uses BFD echo, as Cisco IOS does by default. The labs ran with
Patroni 5.0.0. To upgrade, install this release's package as before. On a
turn-key setup, run this release's `yubikey-turnkey` with the same
`site.toml`, the same `secrets.toml` and its package (`-p`). Copy the
folders, and run `setup.sh` on the primary first, then on the other two,
one at a time (see [Upgrade a turn-key
setup](docs/guide.md#upgrade-a-turn-key-setup)). From 2.1.1, each server
keeps its anycast addresses through the upgrade.

### Fixed

- A turn-key server's BGP sessions no longer drop every few seconds with
  a router that uses BFD echo, as Cisco IOS does by default for IPv4.
  FRR says by default that it takes echo packets, but the server doesn't
  return them, so the router dropped BFD, and BGP with it. The
  `frr.conf` that `yubikey-turnkey` writes now tells the routers to send
  none (the BFD profile `RADIUS-NO-ECHO`). BFD itself stays on, and the
  routers need no change. `setup.sh` puts the new setting in with
  `frr-reload.py`, which keeps the sessions up. For a server set up by
  hand, see [Troubleshooting](docs/guide.md#troubleshooting).

### Changed

- The labs now run with Patroni 5.0.0, which PostgreSQL's apt repository
  has in place of 4.1.6. `setup.sh` installs it on a new server, and
  the unattended upgrades bring it to the others. No setting changes.
  While a standby takes over, Patroni 5 calls it `promoted`, not
  `Leader`, until it accepts writes. `setup.sh --status` and
  `yubikey-health.sh` say `no primary` for those few seconds.

### Tests

- `tests/radiator/turnkey.sh` checks that the servers tell their router
  to send no BFD echo packets.
- `tests/radiator/upgrade.sh` starts from 2.1.1 (its git tag), not
  2.1.0. It also checks that no anycast address comes off `lo` while the
  package restarts the check. The lab has 73 checks.

## 2.1.1 - 2026-12-21

With this release, a restart of the anycast check no longer takes a
server's anycast addresses away while Radiator works. Partition mode's
copy gets the check's new key within a few checks. To upgrade, install
this release's package as before. On a turn-key setup, run this
release's `yubikey-turnkey` with the same `site.toml`, the same
`secrets.toml` and its package (`-p`). Copy the folders, and run
`setup.sh` on the primary first, then on the other two, one at a time
(see [Upgrade a turn-key
setup](docs/guide.md#upgrade-a-turn-key-setup)). This upgrade still
takes each server's anycast addresses away once, for 5 to 10 s.

### Changed

- A restart of `yubikey-anycast.service` (`systemctl restart`, or an
  upgrade of the package) no longer takes the server's anycast addresses
  off `lo` while Radiator works, so the routers see no change. Before,
  they were off for 5 to 10 s. The new check logs in at once, before it
  asks etcd or FRR: if that first check fails, the addresses come off at
  once, not after `FALL` failed checks. An address that is no longer in
  `ADDRESSES` comes off when the new check starts. A stop, a reboot, a
  crash or a start that fails still takes them off. So does a restart of
  Radiator or FRR in the same command, or a systemd that doesn't answer.
  If no new check starts at all, the kernel removes them 20 s and
  `TIMEOUT` after the stop.
- The upgrade to this release still takes the addresses off `lo` once on
  each server, for 5 to 10 s, because the old script handles that stop.
  Later upgrades don't, while Radiator works.
- `yubikey-anycast.sh withdraw` also removes the addresses that were
  kept for a restart when the settings file is bad. Run by hand, it
  always withdraws, also during a restart.
- `yubikey-partition.sh` updates its copy of the keys soon after the
  anycast check on its server gets a new key, by a renewal or by
  `enroll`. Before, the copy got the key at the next sync, up to `SYNC`
  seconds later (300 by default), and a server cut off in that time
  could withdraw its anycast addresses. The service now looks at the
  check's key file every `INTERVAL` seconds. When the key is new, it
  updates the copy at each check until the copy has the key, because a
  standby can get the key a little later than the key file. After 12
  updates without the key, it logs that once and goes back to an update
  every `SYNC` seconds. A server without the anycast check works as
  before.

### Tests

- A new scenario, `anycast_restart`: the addresses kept for a restart,
  the first check good or failed (off after one login, before FRR is
  asked), a new check stopped while it starts, an address no longer in
  `ADDRESSES`, bad settings, `withdraw` by hand, a crash, a restart
  together with Radiator or FRR, and a stop where `systemctl` says stop,
  fails or hangs.
- `tests/radiator/turnkey.sh` restarts West's check and watches `lo`
  with `ip monitor`: no address may come off.
- The new scenario `pg_partition_key` checks when the copy gets the
  anycast check's new key: at once, after a delay, after PostgreSQL was
  down, or never. It also checks that no key or PIN shows in the log,
  the status file or a command line.
- `tests/radiator/geo2.sh` no longer runs `yubikey-partition.sh sync`
  after West's check renews its key: it checks that the running service
  brings the new key to West's copy.
- `tests/radiator/upgrade.sh` starts from 2.1.0 (its git tag), not
  2.0.2.

## 2.1.0 - 2026-12-21

This release adds a maintenance mode for BGP, health checks, and a
service that monitoring hosts poll. An upgrade of a turn-key setup now
restarts a service only for new settings. To upgrade, install this
release's package as before. With the scripts from git, install
`yubikey-anycast.service` again. On a turn-key setup, first set
`shutdown = true` in `site.toml` for each router whose sessions you
shut down by hand with vtysh: the upgrade would open them again. Then
run this release's `yubikey-turnkey` with that `site.toml`, the same
`secrets.toml` and its package (`-p`). Copy the folders, and run
`setup.sh` on the primary first, then on the other two (see [Upgrade a
turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)).

### Added

- `yubikey-anycast.sh maintenance on` shuts BGP down on a server, and
  `maintenance off` opens it again. FRR closes each BGP session with a
  Cease notice (Administrative Shutdown), and the routers withdraw the
  server's anycast routes, while Radiator and the anycast check go on.
  The line ` bgp shutdown` also goes in `/etc/frr/frr.conf`, right after
  `router bgp`, so the maintenance lasts through a restart of FRR, a
  reboot, `setup.sh` and `setup.sh --reset`. `maintenance status` prints
  `off`, or `on:` and why, with since when. It works on any server with
  FRR and the anycast check, the setups by hand too.
- `yubikey-anycast.sh maintenance on --cluster` (and `off --cluster`)
  shuts BGP down on all three servers of a turn-key setup, through the
  key `/radiator-yubikey/maintenance` in the cluster's etcd. The running
  check on each server reads it about every 30 s, with a read that its
  own etcd member answers without quorum, and keeps the last value it
  read while etcd doesn't answer. New settings in `anycast.conf` name
  etcd: `ETCD_ENDPOINTS`, `ETCD_CACERT`, `ETCD_CERT` and `ETCD_KEY`;
  `yubikey-turnkey` writes them for each server, with its own etcd
  member. A change needs that member and two of the three; while it is
  down, run the command on another server. In two lab runs, every
  server's routes were gone 18 and 20 s after `on --cluster`, and back
  27 and 28 s after `off --cluster`.
- In `site.toml`, `shutdown = true` in a `[[server.router]]` keeps both
  sessions with that router shut down (`neighbor ADDRESS shutdown`), for
  a router that isn't ready. `routers.md` says so, and how to open them.
  `setup.sh --status` doesn't count those sessions as down, and warns
  when every session is shut down. Before, a session shut down by hand
  with vtysh came back at the next `setup.sh` run.
- In `site.toml`, `start_in_maintenance = true` in `[anycast]` puts a
  new server, a rebuilt one, or one after `--reset` in maintenance
  before FRR first starts with BGP. No BGP session then comes up until
  `yubikey-anycast.sh maintenance off` on it. Later runs of `setup.sh`
  leave a server's maintenance as it is.
- `yubikey-health.sh` checks a running server and its cluster, and
  changes nothing. It logs in over RADIUS and TACACS+ with the anycast
  check's service account (or one named in its settings) and times both
  logins. It also checks Radiator's service and ports, BGP and
  maintenance mode, the anycast check, Patroni, PostgreSQL, etcd,
  partition mode, the backups, the disk, the load, the memory and the
  clock. It prints a table, or a monitoring plug-in's output: one line
  for Nagios and Icinga (`-f nagios`), or Checkmk local-check lines
  (`-f checkmk`). Every format exits with a Nagios plug-in's status. It
  works on every setup and checks only what it finds there. Its settings
  are in the optional `/etc/radiator/health.conf` (see
  `yubikey-health.example.conf` and [Health
  checks](docs/guide.md#health-checks)).
- The `BGP` row of `yubikey-health.sh` and of its service reports
  maintenance mode. While a server's own maintenance or the cluster's is
  on, the row is a WARNING that says why and since when. Sessions that
  FRR shows as shut down on purpose, such as those of a router with
  `shutdown = true` in `site.toml`, don't count as down. When every
  session is shut down on purpose, the row is a WARNING, as in
  `setup.sh --status`: no router sends devices to the server.
  `out/monitoring.md` tells the monitoring hosts' admins that a server
  in maintenance answers WARNING.
- A service for monitoring: a monitoring host polls a server on TCP port
  4812, and gets the state of its whole stack in one answer, as a table
  or for Nagios or Checkmk. The server makes the RADIUS and TACACS+
  logins itself, at 127.0.0.1, so no secret or password crosses the
  network. For each poll, systemd (`yubikey-health.socket`) runs
  `yubikey-health.sh` as the user `yubikey-health`, not as root. One
  sudo rule (`yubikey-health.sudoers`) lets that user run the read-only
  commands that some checks need root for. The service answers only the
  addresses in its list, `127.0.0.1` and `::1` by default (the `ALLOW`
  setting, and the socket's `IPAddressAllow`). The package installs the
  units, not enabled. [The service for
  monitoring](docs/guide.md#the-service-for-monitoring) says how to set
  it up by hand.
- `yubikey-health.sh --poll HOST` asks a server's service, prints its
  answer, and exits with its state, so a Nagios command or a Checkmk
  datasource program can run it on the monitoring host. There it needs
  only bash and coreutils, no settings and no root. With no answer, it
  says `UNKNOWN` and names the likely causes. Two new settings,
  `PATRONI_MEMBERS` and `USUAL_PRIMARY`, let a check run without root
  still warn when a Patroni member is missing, or when another member is
  the primary.
- The turn-key setup runs the service on every server, also after an
  upgrade: `setup.sh` makes the user, the sudo rule and
  `/etc/radiator/health.conf`, and starts the socket. A new, optional
  `[monitoring]` table in `site.toml` lists the monitoring hosts or
  subnets (`hosts`, IPv4 and IPv6) and the port. Without it, only the
  server itself may poll. The firewall lets the hosts reach the port on
  each server's own addresses. `out/monitoring.md` tells the monitoring
  hosts' admins what to poll and how; with your own firewall, it also
  lists the rules that firewall needs. `setup.sh --status` shows whether
  the socket listens.

### Changed

- `setup.sh` keeps a server's maintenance: the line ` bgp shutdown`
  stays in `frr.conf` while this server's or the cluster's maintenance
  is on, and that line alone reloads nothing. Its report and `--status`
  say `BGP: shut down for maintenance` and why, as a WARNING, not a
  CRITICAL.
- `setup.sh` applies new settings for FRR with FRR's `frr-reload.py`
  instead of a restart. A router shut down or opened in `site.toml` then
  leaves the other router's sessions up; the lab checks that their
  session count stays the same. If `frr-reload.py` fails, `setup.sh`
  restarts FRR as before. It installs `frr-pythontools`, which holds the
  script. It doesn't use `systemctl reload frr`: on Ubuntu, the lab
  showed that it restarts FRR.
- The running anycast check keeps BGP as the maintenance flags say.
  About every 30 s it checks FRR, and opens BGP that was shut down by
  hand with `bgp shutdown` (use `maintenance on` instead). A
  `neighbor ADDRESS shutdown` stays as it is. So
  `yubikey-anycast.service` now lets the check run `vtysh` and change
  `/etc/frr/frr.conf` (the capabilities `CAP_DAC_OVERRIDE` and
  `CAP_CHOWN`, and `/etc/frr` writable). With the scripts from git,
  install the unit again.

### Fixed

- An upgrade of a turn-key setup restarted Radiator on every server, and
  reloaded Patroni, PostgreSQL and the firewall, even when no setting
  changed. Each file that `yubikey-turnkey` makes names its version in
  its first line, so each upgrade changed every file. `setup.sh` now
  restarts or reloads a service only when its files changed in more than
  comments and blank lines, as the guide said. Radiator then keeps its
  open TACACS+ connections through an upgrade with no new settings. In
  three runs of the upgrade lab, which logs in over TACACS+ every
  second, no login failed during the upgrade of the three servers (38,
  37 and 57 logins). The package still restarts the anycast check and
  partition mode, so they run the new scripts.

### Tests

- The new scenario `anycast_maintenance` runs `maintenance` and the
  running check against stand-ins for `vtysh` and `etcdctl`. It covers
  this server's and the cluster's maintenance, and etcd that doesn't
  answer, has no quorum, or logs a warning on a read that works. It also
  covers FRR stopped or refusing, a comment line inside `router bgp`,
  and the line in `frr.conf` added once and removed. The new scenarios
  `health` and `health_serve` run `yubikey-health.sh` against a stand-in
  RADIUS server, the stand-in TACACS+ server and stand-ins for the
  commands it runs: each format, state and exit status, the checks that
  need root run without it (also with a settings file only root can
  read), `--serve` as the service's user with clients in its list and
  not, `--root`, and `--poll`. The turnkey scenarios show a router shut
  down, `start_in_maintenance` and `[monitoring]`. There are 55
  scenarios.
- `tests/radiator/upgrade.sh` checks that the upgrade to this version
  leaves Radiator's process as it was on each server, restarts FRR on
  none, and reloads neither Patroni nor the firewall, unless the new
  folder has new settings for them. Where `frr.conf` has new settings,
  it checks that `frr-reload.py` ran. A chain that the lab adds to the
  firewall before the upgrade shows whether `iptables-restore` ran. The
  lab has 72 checks.
- `tests/radiator/turnkey5.sh` checks maintenance on West: its routes
  gone at both routers, logins through East1, `--status`, and the health
  checks and their service warning, kept through a restart of FRR and
  through `setup.sh`. It shuts down West's second router in `site.toml`
  and opens it again, with FRR not restarted and the first router's
  sessions kept. It sets the cluster's maintenance on East1 and ends it
  on West. It then starts West over twice in maintenance from the start;
  the second time, West's own maintenance stays through `--reset`. The
  lab has 77 checks.
- `tests/radiator/turnkey.sh` polls each server's service from the
  monitoring host over IPv4 and IPv6. It checks the whole stack OK with
  the logins' times, and each format. The checks that need root run
  through the sudo rule, with sudo-rs. An address not in the list gets
  no answer, and the firewall lets only the host in. A poll warns while
  etcd is stopped or a router is down, and is CRITICAL while a login is
  refused. The lab has 195 checks.
- `tests/radiator/groups.sh` runs `yubikey-health.sh` against real
  Radiator on PostgreSQL. Both logins pass with a time, in each format.
  A wrong password is refused over both (CRITICAL). Without an account,
  Radiator answers the Status-Server request. Run as another user, the
  logins say they need root. `tests/radiator/package.sh` checks the
  packaged `yubikey-health.sh` and the new units: installed, not
  enabled, sound to `systemd-analyze verify`, and stopped by a removal.
  It also sets the service up by hand as the guide says, with the
  classic sudo, and polls it (57 checks).
- `tests/radiator/upgrade.sh` starts from 2.0.2 (its git tag), not
  2.0.1.

## 2.0.2 - 2026-12-21

A planned switchover no longer refuses a login with groups or a service
account (see Fixed). To upgrade, install this release's package as
before, then write Radiator's clauses again with `config` and restart
Radiator. On a turn-key setup, run this release's `yubikey-turnkey` with
the same `site.toml` and `secrets.toml` and its package (`-p`; it makes
no new secrets). Copy the folders, and run `setup.sh` on the primary
first, then on the other two: it writes the new clauses and restarts
Radiator (see [Upgrade a turn-key
setup](docs/guide.md#upgrade-a-turn-key-setup)).

### Fixed

- A planned switchover could refuse a login with groups or a service
  account (`No such user`). The service-account and group checks did not
  hold the login: when the old primary cut off their query, and no server
  took a new connection at once, they refused it. They now hold it, as the
  YubiKey check does, and try again every 0.5 s for up to 5 s. To apply it,
  write Radiator's clauses again with `config` and restart Radiator (see
  [After upgrading the scripts](docs/guide.md#after-upgrading-the-scripts)).
  On a turn-key setup, `setup.sh` does it.

### Tests

- `tests/radiator/groups.sh` stops PostgreSQL for about a second while
  four logins wait: a YubiKey login, a service account over TACACS+ and
  RADIUS, and an authorization that only the group check answers. Each
  must wait and pass. Before the fix, three of the four failed.
- `tests/radiator/upgrade.sh` starts from 2.0.1 (its git tag), not
  2.0.0.

## 2.0.1 - 2026-12-20

A turn-key server now restarts Patroni after an unattended update of
Patroni that `needrestart` missed, so it no longer goes on running the
old Patroni (see Fixed). The labs are faster. To upgrade, install this
release's package as before. On a turn-key setup, run this release's
`yubikey-turnkey` with the same `site.toml` and `secrets.toml` and its
package (`-p`; it makes no new secrets). Copy the folders, and run
`setup.sh` on the primary first, then on the other two: it installs the
new `52radiator-yubikey` (see [Upgrade a turn-key
setup](docs/guide.md#upgrade-a-turn-key-setup)).

### Fixed

- After an unattended update of Patroni, a turn-key server could go on
  running the old Patroni. `needrestart` restarts a program for new
  files only when they changed more than 2 seconds after it started, and
  `unattended-upgrade` installs in steps: when Patroni's step came right
  after a restart for PostgreSQL's, nothing restarted Patroni again.
  `52radiator-yubikey` now also restarts `patroni@yubikey` after each
  `apt` run in which Patroni's package became as new as the running
  Patroni or newer, but not in `setup.sh`'s own `apt-get`, which
  restarts what it installs. The upgrade lab found it: in 2 of 4 runs,
  East1 and West ran Patroni 4.1.5 after the update to 4.1.6.

### Tests

- `tests/radiator/upgrade.sh` starts from 2.0.0 (its git tag), not from
  this folder. It sets up 2.0.0, upgrades it to this version, then to a
  newer Radiator, and then runs the unattended upgrades, as before.
- `turnkey3`, the longest lab, is split in two, because the longest lab
  sets the time of `make labs`. `turnkey3` keeps the servers rebuilt on
  new containers. The new lab `turnkey5` starts West over while two
  servers' etcd is down, and then while all three's is. Each check is in
  one lab; only the setup checks repeat.
- The turn-key labs start their servers from an image whose apt cache
  holds the packages that `setup.sh` and `install.sh` install, so
  `apt-get` takes them from the cache instead of downloading them. The
  servers still run `apt-get update` and add PostgreSQL's repository
  themselves, as a real server does. `run.sh` builds the image once
  before the labs start, and Docker downloads the newest packages again
  each week. On one server alone, `setup.sh`'s apt steps took 36 s
  instead of 47 s.
- `run.sh`, the guide, `README.md` and `AGENTS.md` no longer give the
  number of labs, so a new lab needs no change there. `run.sh` takes the
  lab names in its usage and error messages from its own list.

## 2.0.0 - 2026-12-20

Version 2 sets up new servers with PostgreSQL 19, from PostgreSQL's apt
repository, and names the version of each part in one file,
`versions.env`. It does not upgrade a server that 1.x set up: its
`setup.sh` stops on one before it changes anything, and moving such a
server is up to you. Each turn-key server now installs the updates of
PostgreSQL and Patroni by itself, at its own hour, one server at a time.
With SQLite, install this release's package as before. With PostgreSQL,
`yubikey-db.sh` now needs PostgreSQL 19 or later (see
[Versions](docs/guide.md#versions)).

### Changed

- Breaking: `setup.sh` sets up new servers only, with the PostgreSQL
  major version that `versions.env` names (19). Before it changes
  anything, it stops on a server that version 1 set up (it has
  `/etc/patroni/18-main.yml`), or that has a PostgreSQL cluster of
  another major version holding databases. Moving such a server is up to
  the operator: there is no upgrade from 1.x or from PostgreSQL 18.
- Breaking: the Patroni instance is named `yubikey`, with no version in
  the name: `/etc/patroni/yubikey.yml`, the unit `patroni@yubikey`, the
  scope `yubikey`, `/var/lib/postgresql/yubikey.pgpass` and
  `postgresql-yubikey.log`. Commands use
  `patronictl -c /etc/patroni/yubikey.yml`. PostgreSQL's own folders
  stay Debian's, such as `/var/lib/postgresql/19/main`. Patroni makes
  the cluster with Debian's `pg_createcluster`, because
  `pg_createcluster_patroni` reads the version from the scope.
  `yubikey-pg-clone.sh` takes the version and the cluster from the data
  folder. `yubikey-backup.service` and `yubikey-partition.service` start
  after `patroni@yubikey`.
- Breaking: `yubikey-db.sh` and `yubikey-db-migrate.sh` need PostgreSQL
  19 or later. They read the lowest version from `versions.env` beside
  them, which the package now installs in `/opt/radiator-yubikey`.
  SQLite use doesn't need the file.
- `versions.env` names the version of each part in one place: Ubuntu,
  Radiator, PostgreSQL, Patroni, etcd, FRR, the oldest Python for
  `yubikey-turnkey`, and the linters. The scripts, the package,
  `yubikey-turnkey` and `setup.sh` (through each server's `server.env`),
  the tests, the labs, the guide and the release notes read it. A new
  PostgreSQL major version needs a change there only, and `make docs`.
  Messages and comments name no fixed version.
- The guide's setups by hand install PostgreSQL from PostgreSQL's apt
  repository, use `$PG`, set once, in PostgreSQL's folders, and name the
  Patroni instance `yubikey`. The guide's "Upgrade a turn-key setup"
  says how updates come now, and that moving a server set up by 1.x is
  up to the operator.
- `make check` and `make test` run the scenarios in a container, with
  Ubuntu and PostgreSQL at the versions in `versions.env`. They need
  Docker, and no local PostgreSQL. `tests/run-tests.sh` run alone needs
  a local PostgreSQL of that version for its `pg_*` and `migrate_*`
  scenarios.

### Added

- `unattended-upgrades` installs updates from PostgreSQL's apt
  repository too: PostgreSQL's minor releases, `libpq5` and Patroni. A
  new PostgreSQL major version is a new package, so it doesn't come this
  way. Each server updates at its own hour, one hour apart from 06:00
  UTC, the first server in `site.toml` (the usual primary) last, with up
  to 15 minutes of random delay, so two servers never restart Patroni at
  once. `yubikey-turnkey` writes
  `/etc/apt/apt.conf.d/52radiator-yubikey` and a drop-in for
  `apt-daily-upgrade.timer`, and `setup.sh` installs them.
- The guide and each release's notes show the versions as one table,
  made from `versions.env` by `docs/versions-table.sh`: `make docs`
  writes it into the guide, with the guide's `PG=` line and the chips at
  the top, and `make notes` adds it after the release's section.

### Removed

- The guide's move from Ubuntu's PostgreSQL and Patroni to the
  repository's, for servers set up by 1.16.1 or older, and "PostgreSQL's
  next major version" from the upgrades the guide doesn't cover yet:
  version 2 sets up new servers only.

### Tests

- The labs read the versions of Ubuntu and PostgreSQL from
  `versions.env`, and use the instance name `yubikey`. `geo` and `geo2`,
  which set up Patroni themselves, make the cluster with
  `pg_createcluster`, as `setup.sh` does.
- `tests/radiator/upgrade.sh` no longer starts from 1.17.0. Until 2.0.0
  is released, it sets up this tree and upgrades it to itself (as
  VERSION.1), then to a newer Radiator. It installs the second-newest
  builds of PostgreSQL and Patroni first, then runs `unattended-upgrade`
  on each server in turn, the primary last. It checks that both packages
  move to the newest build, that needrestart restarts Patroni and that
  the cluster recovers, with a TACACS+ login every second, and it checks
  each server's timer. Where the repository holds one build only, it
  prints SKIP for that update.
- The transcripts show PostgreSQL's major version as `<POSTGRESQL>` and
  the Ubuntu release as `<UBUNTU>`, as they show `<VERSION>`. In a copy
  of the tree with PostgreSQL 20 and Ubuntu 28.04 in `versions.env`, the
  turn-key, `install`, `pg_offline` and `help` scenarios passed with no
  change to their transcripts.
- The turn-key scenarios mask radiator-yubikey's version only where it
  stands alone. With 2.0.0, the made-up device subnet `10.2.0.0/22` was
  masked as well.

## 1.17.0 - 2026-12-20

PostgreSQL 18 and Patroni now come from PostgreSQL's own apt repository,
which has each PostgreSQL release within days, and Patroni 4.1.6 where
Ubuntu has 4.1.0. After a failover, `setup.sh --status` says when the
first server is ready to take the primary back. A turn-key upgrade now
restarts the anycast check, partition mode and FRR only when their
settings change (see Changed and Fixed). To upgrade, install this
release's package as before. On a turn-key setup, run this release's
`yubikey-turnkey` with the same `site.toml` and `secrets.toml` and its
package (`-p`; it makes no new secrets). Copy the folders, and run
`setup.sh` on the primary first, then on the other two: it adds
PostgreSQL's repository. Then run the planned updates, one server at a
time with the primary last, to move each server to the repository's
packages (see
[Upgrade a turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)). On
servers set up by hand, add the repository and keep PostgreSQL 18 as the
guide says (see [PostgreSQL server](docs/guide.md#postgresql-server)).

### Changed

- `setup.sh --status` now says whether the first server is ready to take
  the primary back when another server has it. The `Patroni` warning
  adds `east1 is ready` and the switchover command, or
  `east1 is not ready` and the first reason. The reasons are: not yet a
  `Quorum Standby`, a tag that forbids it to become the primary, a lag
  of 1 MB or more, or an older timeline. These follow Patroni's checks
  of a switchover candidate, as far as `patronictl list` shows them, and
  add a check of the timeline. The line stays a warning, and the exit
  codes stay the same. When the first server is the primary, the output
  is as before.
- The guide has a new section,
  [Move the primary back](docs/guide.md#move-the-primary-back). Before
  the switchover, `setup.sh --status` must say that the first server is
  ready. On servers set up by hand, `patronictl list` must show it.
  After the switchover, patronictl must answer
  `Successfully switched over to "east1"`: it exits with 0 even when a
  switchover fails. On `Switchover failed` or any other answer, wait
  about 30 s, check again, and run it again. The other steps that move
  the primary back now link to this section. A new troubleshooting row
  covers `Switchover failed, details: ...`.
- `setup.sh` now installs PostgreSQL 18 and Patroni from PostgreSQL's
  own apt repository, `apt.postgresql.org`, not from Ubuntu's archive.
  It adds the repository with the script and signing key that Ubuntu's
  `postgresql-common` ships. The repository has PostgreSQL's builds of
  each 18.x update and a newer Patroni: 4.1.6, where Ubuntu has 4.1.0
  (checked on 2026-12-20). `setup.sh` installs `postgresql-18` and
  `postgresql-client-18` by name, because from this repository the
  packages `postgresql` and `postgresql-client` bring PostgreSQL 19. Its
  `packages:` line now shows the version of `postgresql-18`.
- On a server set up by 1.16.1 or older, `setup.sh` adds the repository
  and removes the empty packages `postgresql` and `postgresql-client`,
  which would bring PostgreSQL 19 at the next upgrade. PostgreSQL 18
  stays, marked as installed by hand, and runs on as it was. The guide's
  planned updates, one server at a time with the primary last, then move
  each server to the repository's PostgreSQL 18, Patroni and `libpq5`
  19, which works with PostgreSQL 18. `needrestart` restarts Patroni for
  them, and Radiator for the new `libpq5`.
- `unattended-upgrades` takes nothing from PostgreSQL's repository, so
  the repository's PostgreSQL and Patroni change with the planned
  updates. But Ubuntu ships each new PostgreSQL 18 release as a security
  update, and `unattended-upgrades` still installs it where it is newer
  than the server's, as before. The next planned update then brings the
  repository's build back. The guide now says so, and to run the planned
  updates soon after each PostgreSQL release: the repository usually has
  it first.
- The guide's planned updates now run `apt-get upgrade --with-new-pkgs`.
  The repository's Patroni needs a new package, `python3-systemd`, and a
  plain `apt-get upgrade` keeps such an upgrade back.
- `install.sh` no longer installs `postgresql-client` where a client of
  one major version, such as `postgresql-client-18`, is installed
  already. From PostgreSQL's repository, `postgresql-client` would add
  the client of PostgreSQL 19. Installing `postgresql-client-18` again
  would upgrade it, and the server with it. `install.sh --check` now
  shows that versioned client.
- The guide installs PostgreSQL 18 and Patroni from PostgreSQL's apt
  repository everywhere: one server, a separate server, two servers, and
  three sites set up by hand. It says how to keep PostgreSQL 18 on a
  server that has Ubuntu's `postgresql` or `postgresql-client` package.
  The turn-key samples show the new `packages` step.

### Fixed

- The 1.16.1 notes said that an upgrade doesn't restart the anycast
  check, and to restart it by hand. That was wrong: since 1.6.0, the
  package restarts the anycast check and partition mode where they run.
  The 1.16.1 notes here and on GitHub are corrected.
- A turn-key upgrade now restarts the anycast check and partition mode
  once on each server, not twice, and no longer restarts FRR. The
  package restarts the two, so they run the new scripts. `setup.sh` then
  restarted them again, and FRR too, because the first line of
  `anycast.conf`, `partition.conf` and `frr.conf` names the version.
  Each restart of the anycast check or of FRR takes the server's anycast
  routes away for a few seconds. Now `setup.sh` restarts them only when
  a setting changes, not a comment.

### Tests

- `tests/radiator/upgrade.sh` starts from 1.16.1 (its git tag), not
  1.16.0.
- The turn-key labs (`turnkey.sh`, `turnkey2.sh` and `upgrade.sh`) now
  set up their servers without Ubuntu's `policy-rc.d`, as real servers
  have none. That file stopped package scripts from starting, stopping
  and restarting services. Now `apt-get` starts the services it
  installs, and an upgrade of radiator-yubikey restarts the anycast
  check and partition mode, as on a server. `setup.sh` needed no change.
  The labs now also run its step that removes the single-server etcd
  that the etcd package starts.
- `tests/radiator/upgrade.sh` now checks that after the upgrade, the
  anycast check and partition mode run the new scripts on all three
  servers. Each has a new main process, and that process holds the new
  script open, not the replaced one.
- `tests/radiator/upgrade.sh` also checks that the upgrade of
  radiator-yubikey starts the anycast check and partition mode once on
  each server, and FRR not at all. It counts systemd's start messages
  for each unit in the server's journal. Where the new folder has new
  settings in a unit's file, it expects one start more. With the checks
  above, it has 64 checks, not 59.
- `turnkey.sh` and `turnkey2.sh` now wait until `setup.sh --status` says
  the first server is ready before they move the primary back to it.
  They also check that patronictl answers `Successfully switched over`.
  So the labs test the new report on a real cluster, and they show
  patronictl's answer when a switchover fails. `turnkey.sh` has 243
  checks, not 241, and `turnkey2.sh` has 102, not 101.
- `geo.sh` now waits up to 10 s for a login at West after East2 takes
  over from a cut-off East1, with and without partition mode. It made
  one try, and that try failed once in the last four geo runs, with
  `Yubikey secret not found in database`. A Radiator process at West
  that has just found no primary rejects logins at once for up to 2 s
  (`FailureBackoffTime`), then connects to East2. The check now tries
  once a second, with a new OTP each time, and still fails when West
  can't log in. The lab still has 214 checks.
- `geo.sh` tries a planned switchover again, for up to 30 s, when
  patronictl does not report it done, and prints patronictl's answer for
  each failed try. patronictl exits 0 even when a switchover fails, so
  the lab printed nothing, and every check after it failed. The
  switchover back to East1 right after East1 rejoins did not happen in 2
  of 4 geo runs on 2026-12-20, with nothing in the log to say why. It
  stops when patronictl says the target is already the leader: a try
  that gets no answer in time can still succeed.
- When a planned switchover fails, `geo.sh` now also prints each
  member's role, state, timeline and lag, from the table that patronictl
  prints before the try. Patroni switches over only to a Quorum Standby
  that is at most 1 MB behind, and whose REST API answers the leader
  within 2 s. So if the switchover back to East1 fails again, the log
  shows whether East1 was a Quorum Standby yet, and how far behind it
  was. When a `cluster` check fails, such as "back to normal, East1 the
  primary", the lab prints the same line from `patronictl list`. The lab
  still has 214 checks.
- `tests/radiator/run.sh` and the turn-key labs now give each image they
  build a tag of its own, beside the shared one, such as
  `yk-radiator-test:4.31-1-run4242` and `yk-turnkey-base:26.04-tk-4242`
  (4242 is the process ID). The labs start their containers from that
  tag, and the run removes it at the end, also after Ctrl-C or a lab's
  time limit. Before, a build in another run could move the shared tag
  while a lab ran, and the lab then started its next containers from the
  other run's image. Docker, with its containerd image store, also
  deletes an image when its last tag moves. With `KEEP=1`, the tag stays
  with the containers. The guide says how to remove a tag that a killed
  run left; the turn-key labs remove theirs at their next run.
- `tests/radiator/upgrade.sh` now moves its three servers from Ubuntu's
  PostgreSQL 18 and Patroni to the repository's, with `needrestart`: the
  standbys, a switchover, then the old primary. It checks that the
  upgrade to this version adds the repository and removes the empty
  packages. A simulation checks what the guide's
  `apt-get upgrade --with-new-pkgs` would install: the repository's
  PostgreSQL 18, Patroni and `libpq5`, and no PostgreSQL 19. After the
  updates, it checks that all three run the repository's PostgreSQL and
  Patroni, by the server's version and Patroni's REST API. In three
  runs, a login every second missed none during the move. It has 67
  checks, not 64.
- The labs' image (`tests/radiator/Dockerfile`) now installs PostgreSQL
  18 and Patroni from PostgreSQL's repository too. `run.sh` passes the
  ISO week to the build, so Docker builds the image's packages again
  each week. Before, Docker's build cache kept the packages of
  2026-12-05, older than a new server gets. `WEEK=$(date +%s)` builds
  them again at once.
- A release now runs eleven labs, not eight, all at once: `e2e`,
  `groups`, `ha`, `geo`, `geo2`, `package`, `turnkey` to `turnkey4` and
  `upgrade`. On this host, with PostgreSQL's packages, they passed in 9
  min 33 s at once, not 14 min with the eight before (2026-12-20). The
  longest is now `turnkey3`.
- The three-site lab is now two labs that run at the same time: `geo`
  and the new `geo2`. `geo.sh` keeps normal operation, the planned
  switchovers, anycast, the reboots, the power losses, the Patroni crash
  and the primary's site cut off. `geo2.sh` has West cut off, the broken
  link between the East sites, the standby copied again, two servers
  down, partition mode and the automatic backups. Each lab sets up its
  own three sites with the same 11 checks, so `geo.sh` has 111 checks
  and `geo2.sh` 114, not 214 in one lab. With `make labs` on this host,
  both times beside other labs, the old lab took 13 min 39 s and the two
  new ones took 7 min 1 s and 7 min 28 s at once.
- `geo.sh` and `geo2.sh` take their names and subnets from `LAB` and
  `NET`, as the turn-key labs do. The defaults are `geo` on
  172.16.97.0/24 and 172.16.98.0/24, as before, and `geo2` on
  172.16.105.0/24 and 172.16.106.0/24. Set both to run a geo lab beside
  itself, as in `LAB=geo3 NET=107 tests/radiator/geo.sh IMAGE`. `run.sh`
  clears `LAB`, `NET` and `GEO_REPEAT`, so a value left set in the shell
  cannot change a full run. `run.sh` now stops each geo lab after 15
  minutes, not 30.
- Where a check needs no order, the geo labs now run it on the three
  sites at once: Patroni's REST API, the client's logins in each
  authentication log, the load users' replays, and partition mode's
  copies and modes. They also cut a site's links, and heal them, on the
  three servers at once. The checks and the order of their lines stay
  the same. This saves only seconds: nearly all of a geo lab's time is
  waits that its checks need.
- After the crash on the primary, `geo.sh` now waits up to 20 s for
  Patroni's unit to be active again. The `patroni@` unit of PostgreSQL's
  repository (`Type=notify`) stays `activating` until Patroni tells
  systemd that it is ready. A trial with that package failed here on
  2026-12-20, with `expected active, got activating`. Ubuntu's unit
  passes as before.
- `GEO_REPEAT=N tests/radiator/geo.sh IMAGE` sets up the three sites,
  then runs only the section where East1 is cut off, N times. Each time,
  it shows whether the switchover back to East1 worked at the first try,
  with patronictl's answer and the members before the try. It ends with
  a count, such as `Switchback: 9 of 10 at the first try`. It stops
  early if East1 does not become the primary again. That switchover
  failed at the first try in 2 of 12 geo runs on 2026-12-20. This mode
  compares test images, such as two Patroni versions, on that one
  question, and with `LAB` and `NET` it runs beside the other labs.
  Beside the other labs on 2026-12-20, it worked at the first try 10 of
  10 times on Patroni 4.1.0 (Ubuntu) and 10 of 10 on 4.1.6 (the
  repository): the misses did not come back with either.
- The turn-key tests are now four labs, not two, so they take less time
  when run at once. `turnkey.sh` keeps the setup, the day-two tasks and
  `--rotate` (171 checks). `turnkey2.sh` keeps two servers lost and the
  start over with `--reset`, and now has East2 started over in place too
  (67 checks). The new `turnkey3.sh` has the rebuilt servers and etcd
  down (70 checks), and the new `turnkey4.sh` the replaced servers (53
  checks). Each new lab first sets up its own three servers, with the 8
  setup checks that `turnkey2.sh` starts with. With `make labs` on the
  turn-key labs on a 64-processor host, the longest one took 9:21, not
  13:23.
- The turn-key labs now run steps on different servers at the same time
  when the test needs no order. These steps are `setup.sh --check` and
  `--status` on the three servers, the anycast checks after setup, the
  logins with the new keys after `--rotate`, `--reset` on all three, the
  start of two new servers, the servers' routes and the routers' FRR.
  The results still print in the same order. The servers' image, the
  package and the backup key pair are now made at the same time too.
  `--reset` on all three now takes 5 s, not 27 to 40 s.
- The two new labs use the subnets 172.16.109.0/24 to 172.16.112.0/24
  and fd53:109::/64 to fd53:112::/64, and the locks
  `/tmp/yk-lab-tk3.lock` and `/tmp/yk-lab-tk4.lock`. `run.sh` now stops
  a turn-key lab after 20 minutes, not 30.
- A turn-key lab stopped with Ctrl-C now removes its containers,
  networks and image tag. On Ubuntu 26.04, Ctrl-C on one lab run alone
  left them: `run.sh`'s `timeout` passes the signal on, and this second
  signal stopped the lab's clean-up before it began. The clean-up now
  ignores it. It also first stops the steps that the lab runs in the
  background, with what they started. Before, those steps ran on until
  their own time limits and kept the lab's lock, so a new run of the lab
  stopped at once.

## 1.16.1 - 2026-12-20

Fixes for servers where Perl runs with `PERL_UNICODE` or `PERL5OPT`
set. With a `D` in it, the anycast check failed every RADIUS login and
took the anycast addresses off, and `service add --generate` made weak
passwords. With an `S`, `export`, `import --from-export`,
`access check` and `yubikey-db-migrate.sh` got letters outside ASCII
wrong (see Fixed). Without these settings, nothing changes. Give a
service account whose password was generated with a `D` set a new one:
`service password NAME --generate`. To upgrade, install this release's
package as before. On a turn-key setup, run this release's
`yubikey-turnkey` with the same `site.toml` and `secrets.toml` and its
package (`-p`; it makes no new secrets). Copy the folders, and run
`setup.sh` on the primary first, then on the other two (see
[Upgrade a turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)).
The upgrade restarts the anycast check where it runs, so it takes its
fix at once.

### Changed

- `setup.sh` and `setup.sh --check` now check the other two servers in 3
  s, not 6, when neither answers (measured on a copy of the code). The
  preflight tries TCP port 2380 on each server. It made the tries one
  after another, and each try to a server that doesn't answer waits its
  full 3 s. Now it makes both at once. The lines it prints, and their
  order, stay the same.
- The clause that `config` writes for Radiator now opens `/dev/urandom`
  with `:raw`, as the scripts do. Radiator was not affected: it compiles
  its hooks in a module, where `PERL_UNICODE` does not change how files
  open. You need not write the clause again.

### Fixed

- `service add --generate` and `service password --generate` made less
  random passwords when `PERL_UNICODE` held `D`, as in `SDA`, or
  `PERL5OPT` was `-CD`. Perl then read `/dev/urandom` as UTF-8 text. It
  printed `Malformed UTF-8 character` warnings, and half of the
  characters were `a`, not 1 in 62 (1,000 passwords made with
  `PERL_UNICODE=SDA`). Now the script reads the device as bytes. To
  replace a password made this way, run
  `service password NAME --generate`.
- With `PERL_UNICODE` set, for example to `SDA`, `yubikey-db.sh` got
  labels and rules with letters outside ASCII wrong. `export` failed on
  any such label, with `malformed UTF-8 character in JSON string` or
  `Wide character in subroutine entry`. `import --from-export` changed
  such labels (`clé` became `clÃ©`) or refused them. `access check`
  showed a rule with `cmd=café` as `cmd=cafÃ©`. Now all three read and
  write bytes, whatever `PERL_UNICODE` says.
- `yubikey-db-migrate.sh` failed with `PERL_UNICODE` set, for example to
  `SDA`, when a row had letters outside ASCII, such as the label
  `clé 1`. Its fingerprint check then found every row changed, and it
  rolled the migration back. Now it reads the snapshot as bytes.
- `yubikey-anycast.sh` failed every RADIUS login when `PERL_UNICODE`
  held `D`, as in `SDA`, or `PERL5OPT` was `-CD`. Perl stopped with
  `send() isn't allowed on :utf8 handles`. A running check with that
  setting would take the anycast addresses off. With `S` in
  `PERL_UNICODE`, a `SECRET` or `TACACS_KEY` with letters outside ASCII
  also went out as other bytes, and the login failed. Now the check
  reads and sends bytes, whatever `PERL_UNICODE` says.

### Tests

- `tests/radiator/upgrade.sh` starts from 1.16.0 (its git tag), not
  1.15.0.
- The `groups` and `pg_groups` scenarios also run
  `service add --generate` under `PERL_UNICODE=SDA`. They check that it
  prints no warning, makes 32 letters and digits, and stores the
  matching hash. `groups` also runs `access check` under
  `PERL_UNICODE=SDA`, with a rule that has `café`.
- The `labels` scenario exports and restores its UTF-8 labels under
  `PERL_UNICODE=SDA`, and compares the files with an export made without
  it. `migrate_new` migrates the label `clé 1` under `PERL_UNICODE=SDA`.
- The `anycast` scenario runs a check under `PERL_UNICODE=SDA`, with a
  secret and a TACACS+ key that have letters outside ASCII. The stand-in
  RADIUS and TACACS+ servers now remove the port file of a server
  started before, so a scenario can start them again.
- After Patroni crashes on the primary, `geo.sh` no longer waits a fixed
  3 s. It waits until systemd has started a new Patroni process, for up
  to 10 s. Then it waits until the new Patroni holds the lease again,
  which Patroni's REST API shows (`/primary` answers 200). Before, the
  check that East1 kept the lease could pass on the lease the crashed
  process left in etcd. Now it proves that the new process renewed it.
  Both checks show how long their wait took.
- With the link between East1 and East2 cut in partition mode, `geo.sh`
  now counts its 20 s wait from the cut, not from East2's rejected
  login. That login took 4.4 s in the last two geo runs, so the wait
  ends about 4 s sooner. It still lasts longer than three checks of the
  partition service.
- `turnkey.sh`, `turnkey2.sh` and `upgrade.sh` no longer start their
  output with a blank line. `turnkey-lib.sh` printed it when they loaded
  it. The line moved there by mistake in 1.12.0, from before the
  `== setup.sh` heading in `turnkey.sh`. It is back in its old place.
- The guide now gives measured times for `make check`: about 9 s with 64
  processors, 11 s with 8 and 22 s with 4. It said about 20 s with 4
  processors, but nobody had measured that. `AGENTS.md` and `make help`
  now give the time with 4 processors too. Each time is the middle of
  several runs on a busy test host, with `taskset` to choose the
  processors.

## 1.16.0 - 2026-12-19

Faster `import` for labels that are not plain ASCII, a faster
`setup.sh --alone`, and a fix for passwords hashed while `PERL_UNICODE`
was set (see Changed and Fixed). If you added or imported a user while
`PERL_UNICODE` was set, and the password has letters outside ASCII,
Radiator rejects that password: set it again (`add --update` or
`import --update`). To upgrade, install this release's package as
before. On a turn-key setup, run this release's `yubikey-turnkey` with
the same `site.toml` and `secrets.toml` and its package (`-p`; it makes
no new secrets). Copy the folders, and run `setup.sh` on the primary
first, then on the other two (see
[Upgrade a turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)).

### Changed

- Faster `import` for labels that are not plain ASCII, such as
  `clé de secours`. It checks them in the one Perl process it already
  runs for the AES keys and passwords. Before, it started a new Perl for
  each such label, about 12 ms a row. 2,000 rows with UTF-8 labels load
  in 2.5 s, not 28. The checks and their messages are the same.
- `setup.sh --alone` now checks in about 3 s, not 24, that the other two
  servers are gone. It tries 8 TCP connections, to etcd's, PostgreSQL's
  and Patroni's ports on both servers. It made them one after another,
  and each try to a lost server waits its full 3 s. Now it makes them
  all at once. The result and the message stay the same.

### Fixed

- `yubikey-db.sh` hashed a password with letters outside ASCII, such as
  `pé`, wrongly when `PERL_UNICODE` was set, for example to `SDA` or to
  an empty value. `add` and `import` hashed its Latin-1 bytes, not the
  UTF-8 bytes that Radiator checks, so Radiator rejected the password.
  For `пароль`, they stopped with `could not hash the password`.
  `verify` made the same mistake, so it accepted the wrong hash. With
  `D` in `PERL_UNICODE`, `add` and `import` also printed
  `Malformed UTF-8 character` warnings. Now all three use the password's
  bytes as given, whatever `PERL_UNICODE` or `PERL5OPT` say.
- The guide's version chip named the last release, even on the Pages
  site. But the site publishes the guide from main, which can describe
  changes made since. Now, while `CHANGELOG.md` starts with
  `## Unreleased`, `docs/build-guide.sh` writes "Unreleased, after
  X.Y.Z" in the chip. A release's guide still reads "Scripts version
  X.Y.Z": the release turns `## Unreleased` into its own heading before
  `make docs`.

### Tests

- `tests/radiator/upgrade.sh` starts from 1.15.0 (its git tag), not
  1.14.1.
- `make lint` uses ruff 0.17.8 and ty 1.5.0, the newest, not 0.17.6 and
  1.3.0. They find no fault in `yubikey-turnkey`, which stays the same.
- `tests/run-tests.sh` takes about 9 s, not 12, on a busy test host. Its
  two longest scenarios are now four: `pg_anycast_run` holds the running
  check's renewal from `pg_anycast`, and `pg_backup_restore` holds the
  restores of a decrypted dump from `pg_backup`. Every check stays: the
  four transcripts hold the lines of the old two, and nothing else. 52
  scenarios now.
- The `labels` scenario imports UTF-8 labels with bad ones in the
  middle. It checks that each row after a bad label gets the right
  result, and that a label of 255 `é` (510 bytes) fits. A stand-in
  `perl` counts the starts: the import starts Perl once.
- The `verify` scenario adds a user with the password `pé` under
  `PERL_UNICODE=SDA`, and checks the stored hash. `verify` accepts the
  password with and without `PERL_UNICODE`.
- The labs' Docker networks use 172.16.96.0/24 to 172.16.104.0/24, not
  172.31.96.0/24 to 172.31.104.0/24. Unless `/etc/docker/daemon.json`
  sets `default-address-pools`, Docker gives a network made without a
  subnet a /16 from 172.17.0.0/16 to 172.31.0.0/16. On a host with many
  Docker networks, another network could take 172.31.0.0/16, and a lab
  could then not make its own (`Pool overlaps`). Docker's default pools
  leave out 172.16.0.0/16. The IPv6 networks stay fd53:N::/64. The guide
  now names the subnets, so you can check them against the host's
  networks (see [The automated test](docs/guide.md#the-automated-test)).
- `upgrade.sh` also runs from an unpacked release tarball, not only from
  a git clone. Where the git tag of the version it starts from is
  missing, set `OLD_TARBALL` to that version's release tarball, such as
  `radiator-yubikey-1.15.0.tar.gz`. Outside a git clone, it builds the
  new version from every file of the unpacked folder but `dist/`. With
  neither the tag nor `OLD_TARBALL`, it stops at once and says what to
  set.
- `geo.sh` runs about 12 s faster (its first run with this change).
  With the link between East1 and East2 cut, its 35 s wait now starts
  at East2's rejected login, not after East2 withdraws its route. The
  wait still lasts longer than the 30 s lease.

## 1.15.0 - 2026-12-08

On three sites, a new standby copies the primary at once. The anycast
check, partition mode and `setup.sh` keep to their times when the
system clock is set back. `yubikey-turnkey` stops with an error on a
broken `secrets.toml`, not a traceback (see Changed and Fixed). The
package now needs bash 5.3 or later, which Ubuntu 26.04 has. To upgrade,
install this release's package as before. On three servers set up by
hand, also change the `command` under `pg_clonecluster` in
`/etc/patroni/18-main.yml`, and reload Patroni (see Changed). On a
turn-key setup, run this release's `yubikey-turnkey` with the same
`site.toml` and `secrets.toml` and its package (`-p`; it makes no new
secrets). Copy the folders, and run `setup.sh` on the primary first,
then on the other two: it writes the new `command` and reloads Patroni
(see [Upgrade a turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)).

### Changed

- On three sites, a new standby copies the primary at once. It no longer
  waits for a checkpoint on the primary, which took up to 94 s a copy in
  the labs, and can take up to 4.5 minutes. Patroni now makes the copy
  with the package's new `yubikey-pg-clone.sh`: Debian's
  `pg_clonecluster_patroni` with `pg_basebackup --checkpoint=fast`.
  `yubikey-turnkey` writes it into `/etc/patroni/18-main.yml`, and
  `setup.sh` reloads Patroni. On servers set up by hand, change the
  `command` under `pg_clonecluster` in that file, as in
  [Set up the three servers](docs/guide.md#set-up-the-three-servers),
  then run `sudo systemctl reload patroni@18-main`.

### Fixed

- `yubikey-anycast.sh` and `yubikey-partition.sh` stopped checking for
  a while when the system clock was set back while a check ran. Before
  the next check, the service waited `INTERVAL` plus the time the clock
  went back. So after a step back of 10 minutes, the anycast check left
  the addresses on `lo` for 10 minutes, whatever Radiator did. Now the
  service waits `INTERVAL`.
- `yubikey-partition.sh` updated the copy late when the system clock was
  set back: `SYNC` seconds after the last update, plus the time the
  clock went back. So after a step back of 10 minutes, a server could
  begin partition mode with a copy up to 15 minutes old, not 5
  (`SYNC=300`). Now the service updates the copy every `SYNC` seconds,
  whatever the clock does: it counts with bash 5.3's `BASH_MONOSECONDS`.
  So the package now depends on bash 5.3 or later (Ubuntu 26.04 has
  5.3).
- `setup.sh` waited too long when the system clock was set back during a
  wait: its limit, plus the time the clock went back. So after a step
  back of 10 minutes, it gave up on the other servers after 40 minutes,
  not 30 (`TURNKEY_WAIT=1800`). A step forward cut a wait short:
  `setup.sh` could stop at once, with `gave up after 1800 s`. Now each
  wait lasts its limit, whatever the clock does: `setup.sh` counts with
  bash 5.3's `BASH_MONOSECONDS`, as `yubikey-partition.sh` does. Ubuntu
  26.04, which `setup.sh` needs, has bash 5.3.
- `yubikey-partition.sh` counted its wait between checks in whole
  seconds, so a check could come up to 1 s early. Partition mode could
  then begin up to `ENTER` seconds before the time its log line gives.
  Now it counts in microseconds, as `yubikey-anycast.sh` does.
- The guide said that the anycast check tries a key renewal that didn't
  finish again 6 checks later. It tries again after 6 times `INTERVAL`
  (30 s by default).
- `yubikey-turnkey` ended with a Python traceback and exit code 1 when
  `openssl` was not installed, every certificate was in `secrets.toml`
  and there was no `[backup]`. It wrote `out/`, then failed to check the
  certificates' dates. Now it says that `openssl` is missing, and exits
  with 2.
- `yubikey-turnkey` named a table twice when `site.toml` gave a value in
  its place: `[cluster]cluster: must be a table`. Now it says
  `[cluster]: must be a table`.
- `yubikey-turnkey` ended with a Python traceback and exit code 1 when a
  SCRAM verifier in `secrets.toml` was broken: not text, bad base64, or
  a count of 0 or too high. Now it makes the verifier again, as it does
  for one that doesn't fit its password.
- `yubikey-turnkey` ended with a Python traceback and exit code 1 when
  `site.toml` or `secrets.toml` was not UTF-8. Now it names the file and
  the bad byte, and exits with 2.
- `yubikey-turnkey` ended with a Python traceback and exit code 1 on some
  values of a device no longer in `site.toml`. It kept that device's
  table in `secrets.toml` whole and unchecked, and could not write a
  decimal, a list or a date back. Now it keeps only the device's `secret`
  and `tacacs_key`, checked as a listed device's are, and drops the rest.
  A bad secret or key stops it with an error that names it, such as
  `device.10.9.0.1.secret`.
- `yubikey-turnkey` made new values when `secrets.toml` gave a single
  value in place of a table, such as `cluster = 5`. A run then made new
  database passwords, for example. With `anycast = 5`, it wrote `out/`
  and then ended with a Python traceback and exit code 1. Now it stops
  with an error that names the table, such as
  `secrets.toml: cluster: not valid`, and writes nothing. A device's own
  table counts too, for a device in `site.toml` or not.
- `setup.sh` could miss etcd's refusal of this server's member when the
  system clock was set back during a run. It read etcd's log from the
  time it started, so it didn't see etcd's next lines until the clock
  passed that time again. It could then wait its full limit
  (`TURNKEY_WAIT`, 30 minutes). It should have stopped with the reason,
  or added the member again. Now it reads etcd's log from where the log
  stood when the etcd step began, whatever the clock does.

### Tests

- `geo.sh` installs the package before Patroni starts, so a new standby
  copies the primary with `yubikey-pg-clone.sh`.
- Ctrl-C during `tests/run-tests.sh` also stops the stand-in servers and
  the services that the scenarios run in the background. They ignore
  Ctrl-C, and ran on after it.
- The scenarios pass under `LC_ALL=C`. In C, bash showed a label with a
  non-ASCII letter in `pg_labels`' commands as an octal escape.
- `migrate_offline` passes when `psql` is not installed: a stand-in
  takes its place. The scenario needs no server.
- `upgrade.sh` copies into its lab only the files that git tracks or
  would track, not the ignored ones.
- `geo.sh` shows patronictl's output only when a switchover fails, and
  no progress dots from `openssl genpkey`.
- `tests/radiator/upgrade.sh` starts from 1.14.1 (its git tag), not
  1.14.0.
- `make labs` (`tests/radiator/run.sh`) runs the labs it names at the same
  time, each with its output in a log file. It shows when each lab starts
  and ends, and the failed checks of a lab that fails. Ctrl-C stops them
  all. All eight labs take about 16 minutes, not 65.
- The turn-key tests are two labs that run side by side: `turnkey.sh`
  (241 checks) and the new `turnkey2.sh` (101: two servers lost, a start
  over and servers replaced, after a setup of its own). `turnkey.sh`,
  `turnkey2.sh` and `upgrade.sh` each have their own containers, subnets
  and lock, so all three run at once. `--rotate` now runs after "etcd
  down", before any server is replaced.
- `make check` also lints `yubikey-turnkey`, with ruff and ty for Python
  3.11 (the oldest it supports) and 3.14 (Ubuntu 26.04's). `make lint`
  runs the lint alone. Both tools come through `uvx`, so `make check` now
  needs `uv`. Small changes in `yubikey-turnkey` clear their findings.
  None was a bug, and its output stays the same.
- Each function in `yubikey-turnkey` has type hints, and each one not
  inside another function has a docstring. `make lint` checks for both:
  ruff's `ANN` rules, and its `D` rules in Google style. For valid input,
  the output of `yubikey-turnkey` stays the same.
- `make docs` gives no warning with pandoc 3.8 or later.
  `docs/build-guide.sh` turns off code colors with
  `--syntax-highlighting=none` when pandoc takes it, and with
  `--no-highlight` when not.
- `make check` takes about 10 seconds, not 35, with 8 processors or more.
  `tests/run-tests.sh` runs 2 scenarios at once for each processor (4 to
  16), not 4, and `make check` runs shellcheck beside them. The services in
  `anycast_run`, `pg_anycast` and `pg_partition` check about ten times a
  second, with a stand-in for `sleep`. `pg_partition` and `pg_backup` wait
  for the state they need, not for set times.
- `geo.sh` sets up the three sites at once, and adds its load users at
  once.

## 1.14.1 - 2026-12-06

A fix for partition mode's log. When partition mode began while this
server's PostgreSQL didn't answer, the service could log the failure
twice (see Fixed). Nothing else changes for a server, so the upgrade can
wait. To upgrade, install this release's package as before; on a
turn-key setup, run this release's `yubikey-turnkey` with the same
`site.toml` and `secrets.toml` and its package (`-p`; it makes no new
secrets), copy the folders, and run `setup.sh` on the primary first,
then on the other two (see
[Upgrade a turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)).

### Fixed

- `yubikey-partition.sh` logged a failure twice when partition mode
  began while this server's PostgreSQL didn't answer. The
  `partition mode` line named it. If PostgreSQL still didn't answer at
  the next check, a `copy: cannot read this server's PostgreSQL` line
  named it again. Now the service logs it once, as the guide shows. A
  different failure, and the copy's update once PostgreSQL answers, are
  logged as before.

### Tests

- `tests/radiator/upgrade.sh` starts from 1.14.0 (its git tag), not
  1.13.0.
- The `pg_partition` scenario waits for the service's copy and log to
  change, not for a set time. It failed now and then on a busy host:
  30 of 96 runs under a heavy load, none now.

## 1.14.0 - 2026-12-06

The PostgreSQL group lists and Radiator's group query sort the same way
on every server, partition mode's sync no longer blocks logins on a
large database, and `import`, `export` and `member` are faster (see
Changed and Fixed). To upgrade, install this release's package as
before. With PostgreSQL, write Radiator's clause again from `config` and
restart Radiator, to take the new group query; it matters only on a
database whose collation is not `C` or `C.UTF-8`. On a turn-key setup,
run this release's `yubikey-turnkey` with the same `site.toml` and
`secrets.toml` and its package (`-p`; it makes no new secrets), copy the
folders, and run `setup.sh` on the primary first, then on the other
two: it writes the new query (see
[Upgrade a turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)).

### Changed

- `yubikey-db.sh -b pg`: `group list`, `access list`, `access check`
  and Radiator's group query (the `AuthSelect` of `GroupAccess` that
  `config` prints) sort by the bytes of the names (`COLLATE "C"`), as
  `list`, `export` and `service list` have since 1.13.0. On a cluster
  made with a locale such as `en_US.UTF-8`, two groups that tie on the
  privilege level could give a user another group's reply than on
  SQLite. Now the group whose name comes first in byte order wins on
  both. On a cluster made with `C` or `C.UTF-8`, and on SQLite, nothing
  changes. A turn-key setup takes the new query when its `setup.sh`
  runs, as in every upgrade. On another server, Radiator keeps the query
  it has: write its clause again from `config`, then restart Radiator.
- `yubikey-turnkey-setup.sh` removes the anycast checks of servers no
  longer in `site.toml` in byte order too.
- `apt purge radiator-yubikey` deletes the services' state folders:
  `/var/lib/yubikey-partition` (partition mode's copy, with every
  YubiKey's AES key), `/var/lib/yubikey-anycast` (the check's key) and
  `/var/lib/yubikey-backup` (the last backup's result). They stayed after
  a purge. `apt remove` keeps them, and the backups themselves stay.
- Faster `import`: it starts Perl once, not two or three times for each
  row, and checks a label in plain ASCII without Perl. 1,000 rows load
  in 6 s, not 26 (3 s, not 38, with `--update`). The SQL it sends is the
  same.
- Faster `export`: it reads the database with JSON::XS when
  `libjson-xs-perl` is installed, which the package now recommends.
  30,000 rows take 0.4 s, not 10; the file is the same, byte for byte.
  Without it, `export` uses JSON::PP, as before. `yubikey-db-migrate.sh`
  reads its snapshot the same way (30,000 rows: 1.4 s, not 7.3, for a
  dry run).
- Faster `member add` and `member delete`: one database session for all
  the users, not two for each. 100 users take 0.2 s, not 6, on
  PostgreSQL. The messages, the exit status and the result are the same,
  except when the database fails part way through an `add`: then no
  user is added, where the users before the failure stayed added.

### Fixed

- Partition mode: the sync every 5 minutes took time that grew with the
  square of the number of YubiKeys, and kept the copy locked meanwhile.
  With 30,000 YubiKeys it took 30 s, and the logins that used the copy
  in that time failed ("database is locked"). It now takes under 1 s:
  the sync's table of PostgreSQL's rows has an index.
- `install.sh` took the newest package next to it by file name, so it
  chose `radiator-yubikey_1.13.0_all.deb` over `1.13.0.1`, and apt-get
  then refused the downgrade. It now compares the package versions. Its
  hint to run it as root also left out the options; it now repeats them.
- `yubikey-partition.sh` lists the peers that answer in byte order, and
  `yubikey-turnkey-setup.sh` sums its folder's packages in byte order,
  whatever the system's locale. `yubikey-db-migrate.sh` lowers the
  public and private IDs by ASCII rules, so a database with a Turkish
  collation no longer turns `I` into `ı` and rejects the ID.
- The package no longer restarts `yubikey-backup.service` when it is
  upgraded. An upgrade at the time of the daily backup stopped the
  running backup and started it again, and apt waited for it. Now that
  backup finishes with the old script, and the timer starts the new one
  next time. The other services and the timer restart as before.
- `packaging/build-deb.sh` builds the same package, byte for byte,
  whatever the files' times and the caller's environment. A file time
  older than the release date, or a variable such as
  `DPKG_DEB_COMPRESSOR_TYPE`, changed the `.deb`: so the 1.13.0 package
  carries file times from the working tree, and a build of the `v1.13.0`
  tag does not match it byte for byte (the files are the same).
- `packaging/build-deb.sh` stops when OUTDIR is the repository itself.
  It replaced the repository's `install.sh` with the stamped copy.
- `make deb` stops when `git status` shows changed or untracked files,
  so a release package holds only committed files.
  `packaging/build-deb.sh dist` builds anyway. `make shellcheck` also
  checks `packaging/build-deb.sh` and `docs/build-guide.sh`, and
  `SHELLCHECK=FILE` runs another shellcheck.

### Tests

- `tests/radiator/upgrade.sh` starts from 1.13.0 (its git tag), not
  1.12.2.
- A new scenario, `pg_collation`, makes a PostgreSQL database that sorts
  by ICU's rules for English, and checks that `list`, `export`,
  `service list`, `group list`, `access list`, `access check` and
  Radiator's group query still sort by bytes. It fails with 1.13.0's
  `yubikey-db.sh`. It needs a server built with ICU, as Ubuntu's is;
  without one it is skipped. 50 scenarios now.
- `ha.sh` uses the Docker network 172.31.96.0/24, not 172.31.98.0/24,
  which `geo.sh` uses too. The labs ha and geo can now run at the same
  time.
- A second run of the same lab stops at once, with exit status 2, and
  leaves the first run's containers alone. `ha.sh`, `geo.sh`,
  `package.sh`, and `turnkey.sh` with `upgrade.sh`, each take a lock
  (`/tmp/yk-lab-*.lock`) first. Labs of different kinds can run at the
  same time.
- `turnkey.sh` and `upgrade.sh` copy only Radiator Software's packages
  from DIR: a radiator-yubikey package there replaced the one built
  from the working tree. The labs also remove their temporary folder
  when they stop early.
- The `install` scenario checks that `install.sh` picks the newest
  package by version, and that its hint to run it as root keeps the
  options.
- `tests/run-tests.sh` runs 4 scenarios at once; `JOBS=N` sets how
  many, and `JOBS=1` runs them one at a time, as before. The slowest
  start first. The results show in the usual order, each failure with
  its whole diff, and a scenario that stops without a result counts as
  failed. Each scenario has its own scratch folder and its own
  PostgreSQL names (`yk_test_<pid>_<N>_*`). `make check` takes about
  35 s, not about 2.5 minutes.
- `yubikey-backup.sh` takes two settings for tests:
  `BACKUP_RETRY_WAIT`, the wait before a run's second try, and
  `BACKUP_LOCK_WAIT`, the longest a restore waits for a lock. Both are
  10 s by default, as before. `pg_backup` sets them to 0 and 2 s, and
  takes 12 s, not 30.
- `make shellcheck` checks 8 files at once: about 2 s, not 9.

## 1.13.0 - 2026-12-05

Tested with Radiator 4.31-1, and the PostgreSQL lists sort the same way
on every server (see Changed). Nothing else changes for a server: one
on 1.12.2 keeps working, with Radiator 4.30 or 4.31. To upgrade, install
this release's package as before; on a turn-key setup, run this
release's `yubikey-turnkey` with the same `site.toml` and `secrets.toml`
and its package (`-p`; it makes no new secrets), copy the folders, and
run `setup.sh` on the primary first, then on the other two (see
[Upgrade a turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)).

### Changed

- `yubikey-db.sh -b pg`: `list`, `export` and `service list` sort by the
  bytes of the user name and the public ID (`COLLATE "C"`), as the SQLite
  backend does, whatever collation the PostgreSQL cluster was made with.
  On a cluster made with a locale such as `en_US.UTF-8`, the rows came in
  that locale's order (`comma.user` before `DOMAIN\old user`), so the same
  accounts were listed and exported in another order than elsewhere. On a
  cluster made with `C` or `C.UTF-8` nothing changes. `group list`,
  `access list` and Radiator's group query still sort as the cluster
  does.
- The package declares `Standards-Version: 4.7.4` (it was 4.7.3).
  Nothing else in the package changes.
- Tested with Radiator 4.31-1 (it was 4.30-1). The guide, the README,
  the example configurations and `install.sh`'s hint now name 4.31.
  Radiator 4.31 changes none of the modules that the logins, the groups
  and the database hooks use, so nothing else changes, and a server on
  4.30 keeps working. To move a turn-key setup to 4.31, follow "A newer
  Radiator" in the guide's "Upgrade a turn-key setup". Radiator 4.31
  still answers a refused TACACS+ Authorize-Only request with the wrong
  kind of packet, so `radiator-groups.example.conf` keeps its workaround.

### Tests

- `tests/radiator/upgrade.sh` starts from 1.12.2 (its git tag), not
  1.12.1.
- The labs' containers that run systemd (`package.sh`, `geo.sh` and
  `turnkey-lib.sh`, so `turnkey.sh` and `upgrade.sh` too) make their
  cgroup tree writable with `mount -o remount,bind,rw`, not
  `remount,rw`. Where Docker itself runs inside an unprivileged
  container, the plain remount is refused (`permission denied`) and the
  lab's container exits at once; changing the mount's own read-only flag
  is allowed there. The containers stay non-privileged.
- The `anycast` scenario passes on a host of any name. `list` makes its
  `username` column as wide as `anycast-HOST`, and the expected
  transcript fits a 3-letter name. The anycast scenarios now run
  `yubikey-anycast.sh` with a stand-in `hostname`, which prints a made-up
  name.
- The scenarios' own PostgreSQL queries sort with `COLLATE "C"` too.
  `pg_restore` failed on a database with the collation `en_US.UTF-8`;
  with that collation all 49 scenarios now pass.
- The labs' scripts pass shellcheck 0.12.0, which reports a pipe into
  `grep -q` under `pipefail` (SC2337): `grep` stops reading at its first
  match, and the command still writing then fails the pipe. In
  `e2e.sh`, `geo.sh`, `geo-node.sh` and `package-node.sh`, five such
  checks read the command's output with `< <(...)` instead.
- The `pg_backup` scenario passes on any PostgreSQL version: its
  transcript shows the server's version as `<PG>`, not 18.6.
- All seven labs run on Radiator 4.31-1, and the scenarios' stand-in
  Radiator says 4.31. `tests/radiator/upgrade.sh` reads the Radiator
  version from the packages it is given and makes its newer Radiator
  from them, as `VERSION+lab1`; it named 4.30-1 itself.

## 1.12.2 - 2026-11-02

The guide makes the backups' key file with 600,000 rounds of PBKDF2 for
its passphrase, and names the certificate `yubikey-backups` (see
Changed). Only the guide and the tests change: the scripts are the same
as 1.12.1's, so a server running 1.12.1 needs no upgrade. To upgrade
anyway, install this release's package as before; on a turn-key setup,
run this release's `yubikey-turnkey` with the same `site.toml` and
`secrets.toml` and its package (`-p`; it makes no new secrets), copy the
folders, and run `setup.sh` on the primary first, then on the other two
(see [Upgrade a turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)).

### Changed

- The guide's commands for the backups' key pair (step 1 of
  [Automatic backups](docs/guide.md#automatic-backups) and of
  [Set up three sites with yubikey-turnkey](docs/guide.md#set-up-three-sites-with-yubikey-turnkey))
  encrypt `backup.key` with `openssl pkcs8 -iter 600000`: 600,000 rounds
  of PBKDF2 (HMAC-SHA256) instead of the 2,048 of `genpkey -aes-256-cbc`,
  so each guess at its passphrase takes about 300 times as long. The key
  file is still AES-256-CBC, since OpenSSL can't encrypt one with
  AES-GCM; the backups themselves are AES-256-GCM, as before. The
  certificate's name is `CN=yubikey-backups` (a hyphen, not a space).

### Tests

- `tests/radiator/upgrade.sh` starts from 1.12.1 (its git tag), not
  1.12.0.
- `tests/radiator/turnkey-lib.sh` and `tests/radiator/geo.sh` make the
  backups' key pair with the guide's new commands.

## 1.12.1 - 2026-10-17

A fix for the anycast check, which sometimes took the anycast addresses
off `lo` twice when it stopped, and logged an error the second time (see
Fixed). Nothing else changes. To upgrade, install this release's package
as before; on a turn-key setup, run this release's `yubikey-turnkey` with
the same `site.toml` and `secrets.toml` and its package (`-p`; it makes
no new secrets), copy the folders, and run `setup.sh` on the primary
first, then on the other two (see
[Upgrade a turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)).

### Fixed

- `yubikey-anycast.sh run`: at a stop, it sometimes took the anycast
  addresses off `lo` twice at once, the second time logging `error: cannot
  remove ADDRESS from lo` (they were removed either way). Bash also ran
  its exit trap in the background `sleep` between two checks, when the
  stop's TERM reached that child while it was still working out how long
  to sleep. The trap now runs only in the check's own shell, and the time
  is worked out before the `sleep` starts. `tests/run-tests.sh`'s
  `anycast_run` failed on it once; a stress test of its stop, 2 times in
  150.

### Tests

- `tests/radiator/upgrade.sh` starts from 1.12.0 (its git tag), not
  1.11.0, with `turnkey.sh`'s whole `site.toml` (`[backup]` too), and
  checks that `yubikey-turnkey` makes no new secrets. The guide's
  [Upgrade a turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)
  keeps the line from 1.11.0 to 1.12.0 as its example.

## 1.12.0 - 2026-10-17

Day two for the turn-key setup: `setup.sh --status` checks a server;
encrypted daily backups with `yubikey-backup.sh` (also for an installation
set up by hand); a lost server set up again, and `setup.sh --alone` when
two are lost; a server replaced with new addresses or a new name; new
passwords and keys with `yubikey-turnkey --rotate`; and upgrades, of
radiator-yubikey, of Radiator's packages and Ubuntu's (see the guide's
[Turn-key setup](docs/guide.md#turn-key-setup)). Nothing changes for an
installation that doesn't use it, except that the package adds the
backups' units, neither enabled nor started. To upgrade a turn-key setup
from 1.11.0, run this release's `yubikey-turnkey` with the same
`site.toml` and `secrets.toml` (it adds two SCRAM verifiers), copy the
folders, and run `setup.sh` on the primary first, then on the other two
(see [Upgrade a turn-key setup](docs/guide.md#upgrade-a-turn-key-setup)).

### Added

- `setup.sh --status` (and the package's `yubikey-turnkey-setup.sh
  --status`, without the folder): checks a turn-key server without
  changing anything (its services, etcd, Patroni, Radiator's listeners,
  the anycast check and its key, partition mode, BGP, the firewall, the
  certificates, the disk, the clock, and whether `setup.sh` has made what
  its folder holds) and sums it up in its first line, `OK`, `WARNING` or
  `CRITICAL`, with the exit status that monitoring tools expect (0, 1, 2;
  3 when it can't check). See the guide's
  [Check a turn-key server](docs/guide.md#check-a-turn-key-server).
- `yubikey-backup.sh`, with `yubikey-backup.service` and
  `yubikey-backup.timer` (installed, not enabled): an encrypted backup of
  a PostgreSQL database every day on each server, from its own
  PostgreSQL (a standby's too), with `pg_dump` and `openssl cms`
  (AES-256-GCM, RSA-OAEP) for a certificate whose private key is kept off
  the servers; the dump is never on disk in clear. It keeps `KEEP` of
  them, 7 by default, in `/var/backups` (`yubikey-db.cms.0`, the newest,
  to `.6`, group `adm`). `check` decrypts one and reads it back whole,
  `decrypt` writes it out, both only when the file is whole and
  unchanged, and on any machine with `openssl` and `pg_restore`.
  `restore`, on the primary, says what it would undo (YubiKeys, service
  accounts and groups added, deleted or changed since), asks, and
  replaces every table in one transaction, keeping the counters that are
  ahead and the anycast checks' keys; it waits at most 10 s for a lock.
  `status` exits 0 while the newest is less than 26 hours old. See the
  guide's [Automatic backups](docs/guide.md#automatic-backups).
- Turn-key setup: `[backup]` in `site.toml` (`certificate`, `keep`; in
  `site.example.toml`): `setup.sh` installs the certificate and the
  settings, starts the timer and makes the first backup; `--status` warns
  when the newest backup is more than 26 hours old, the last one failed,
  or the timer is off; `--reset` leaves the backups. `yubikey-turnkey`
  checks the certificate (RSA, 3072 bits or more, no private key in the
  file), and writes `secrets.toml` encrypted for it
  (`out/secrets.toml.cms`, and on each server
  `/var/backups/yubikey-turnkey-secrets.toml.cms`), made again only when
  `secrets.toml` or the certificate changes. Without `[backup]` it says
  that the servers make no backups. See the guide's
  [Turn-key backups](docs/guide.md#turn-key-backups).
- Turn-key: a lost server is set up again with the same name and
  addresses, while the other two run: its folder and `setup.sh`, on a new
  server, or after `setup.sh --reset NAME` on it alone. `setup.sh` removes
  the server's etcd member from before and adds it again (as a learner
  until it has caught up), and its etcd joins the cluster that runs;
  Patroni copies the database, on the first server too, which is then a
  standby (`--status` says to move the primary back); the database is
  left as it is; and the anycast check takes its key (renewed since,
  perhaps) and counter from the database. While two
  servers' etcd is down, it stops at etcd, before starting it, and says
  why; when all three's was, it joins once the others run again. The
  runbook says what to do when a server is lost. See the guide's
  [Rebuild a turn-key server](docs/guide.md#rebuild-a-turn-key-server).
- Turn-key: `setup.sh --alone`, for when two servers are lost for good: on
  the third, it makes its etcd a cluster of one, with its data, and its
  PostgreSQL the primary (which Patroni, in quorum mode, doesn't do by
  itself), after checking that the other two answer on none of etcd's,
  PostgreSQL's and Patroni's ports, and asking (`--yes`: it doesn't). Then
  `setup.sh` on the other two, set up again, joins them to it, at the same
  time too, and the third's partition mode moves the counters of the
  logins in between into the database. The runbook has a "Two servers
  lost" section. See the guide's
  [Two servers lost](docs/guide.md#two-servers-lost).
- Turn-key: a server replaced, with new addresses or a new name (when a
  site moves, say): after `site.toml` and `yubikey-turnkey`, `setup.sh`
  with the new folders on the two that stay, then on the new server, which
  removes the old server's etcd member before adding its own (and stops
  while that one still answers). `yubikey-turnkey` says when a server has
  new addresses (a new certificate), or is gone from `site.toml` (its
  anycast key and certificate with it). The runbook has an "A server
  replaced" section. See the guide's
  [Replace a turn-key server](docs/guide.md#replace-a-turn-key-server).
- Turn-key: `yubikey-turnkey --rotate WHAT[,WHAT]` makes new passwords,
  secrets or keys in `secrets.toml`: `radiator` (Radiator's database
  password), `patroni` (Patroni's REST API password, and the passwords of
  the roles `replicator` and `rewinder`), `admins` or `admin:LOGIN`,
  `localhost` (the secret and TACACS+ key of each server's own client),
  `catch-all`, `devices` or `device:ADDRESS`; it says in what order to run
  `setup.sh`. On the primary, `setup.sh` gives the database's roles their
  new passwords (Patroni sets `replicator`'s and `rewinder`'s only when it
  makes the cluster); on the other two, it waits until the primary has,
  from their own copy of the database, before Patroni or Radiator use
  them. An admin's password is set only when `secrets.toml` has a new one,
  so one the admin changed stays until then (the role's comment names the
  one set last). The anycast checks' PINs and TACACS+ passwords aren't
  rotated: their logins work only from the server itself, and each check
  renews its key by itself. See the guide's
  [Rotate passwords and keys](docs/guide.md#rotate-passwords-and-keys).
- Turn-key upgrades: `setup.sh` installs Radiator's packages from its
  folder when they are newer than those installed (a patch release): the
  newest of each (a folder copied over the one before keeps the old ones),
  over the old ones, keeping the server's `radiator.conf` (the package's
  new sample goes beside it, as `radiator.conf.dpkg-dist`), and restarts
  Radiator; never older ones. Its own `apt-get` runs keep `needrestart`,
  which Ubuntu Server has, to listing the services to restart: it would
  restart Patroni, which on the primary is a failover. The guide's
  [Upgrade a turn-key setup](docs/guide.md#upgrade-a-turn-key-setup) says
  how to upgrade radiator-yubikey (from 1.11.0), Radiator and Ubuntu's
  packages, one server at a time, and what Ubuntu's automatic updates and
  `needrestart` do to the cluster (left as Ubuntu has them).

### Changed

- `yubikey-partition.sh status` says why the copy isn't updated, while it
  isn't (`copy not updated: ...`).
- The turn-key runbook checks each server with `setup.sh --status`, and
  says where the backups are.
- `yubikey-turnkey` says `removed out/FILE` for a file of its own it
  removed from `out/`.
- Turn-key: every server's folder has `db/` and the roles' SCRAM
  verifiers, and whichever server is the primary applies them when its
  `setup.sh` runs (it was the first server only): the anycast checks of
  the three servers, each once, and those of servers no longer in
  `site.toml` removed. A first server that isn't the primary waits for its
  anycast check instead of stopping.
- Turn-key: on a server whose etcd already ran, `setup.sh` needs only
  etcd's quorum (it waited for all three), and doesn't restart etcd when
  only its `ETCD_INITIAL_*` settings changed.
- `setup.sh --reset NAME` says what to run next: `setup.sh` on this server
  alone joins the other two again; after `--reset` on all three, on all
  three.
- Turn-key: `setup.sh` sets the roles' passwords only when they are new
  (it set radiator's and the admins' on every run on the primary, which
  undid an admin's own change). `secrets.toml` gets the SCRAM verifiers
  of the replication and rewind passwords (the first run of this version
  makes them), and `secrets.env` has those passwords and verifiers.

### Tests

- `tests/radiator/run.sh` runs the labs named (`run.sh DIR turnkey
  upgrade`), and stops a lab after about twice its usual time (60 minutes
  for `turnkey`, 30 for `geo`), then goes on with the next; `e2e` and
  `groups` run with `docker run --init`, so they stop too. In `turnkey.sh`
  and `upgrade.sh`, `setup.sh` waits at most 5 minutes for the other
  servers (`TURNKEY_WAIT=300`), not 30. The guide's Testing says which
  labs a change needs; a release runs all seven.
- `tests/radiator/geo.sh` (214 checks, 212 or 213 before): the same
  number each run (a login at East1 when a switchover back to it isn't
  needed). At West, cut off, a login is now expected to be rejected
  within 11 s, not 7: within 10 s of a new connection, the hooks allow
  its query 6 s, so it takes 10 s (2 of 8 tries in the lab). The guide
  says so too.
- `tests/radiator/turnkey.sh`: where it reads an anycast check's last
  login, it waits up to 30 s for one that passes; the last one, right
  after a switchover, may be from during it.
- `tests/radiator/upgrade.sh` (59 checks), new, run by `run.sh` as
  `upgrade`: in `turnkey.sh`'s lab, three servers set up with
  radiator-yubikey 1.11.0 from its git tag, then upgraded to this version
  (built from the working tree, as 1.11.0.1 before the release), the
  primary first; a newer Radiator (4.30-1 again as 4.30-1+lab1, with a
  changed sample `radiator.conf`) on each; PostgreSQL updated on each with
  `needrestart` installed, the primary after a switchover, and on the
  primary without one (a failover); a TACACS+ login every second all
  along (one missed, for a second, while Radiator restarted in the
  upgrade).
- `tests/radiator/turnkey.sh`: its lab is in
  `tests/radiator/turnkey-lib.sh`, which `upgrade.sh` shares; the servers
  have `SYS_PTRACE`, as root has on a server (`needrestart` needs it to
  see other users' processes).
- `tests/radiator/turnkey.sh` (334 checks): `setup.sh --status` on
  the three servers, from the package without the folder, and not as root;
  and what it says with etcd stopped on one server, a router down, the
  primary moved, the anycast addresses withdrawn, a folder copied but not
  set up, a backup 30 hours old and the backups' timer stopped. The
  backups: the first, made by `setup.sh`; more on a standby, of which it
  keeps `keep`; one checked and decrypted on the admins' machine with a
  key pair made as the guide says; a restore on the primary after a login,
  a deleted YubiKey, a group change and a renewed anycast key (what it
  undoes, the counters and the checks' keys it keeps, logins right after),
  refused on a standby; servers rebuilt with the same names and addresses
  (West, whose check renewed its key, and East1, lost while it was the
  primary, on new containers, with logins going on meanwhile, etcd's
  member added again, the check's key and counter from the database, and
  the primary moved back; East2 in place after `--reset`); `setup.sh`
  stopping at etcd while East2's is stopped, and joining when all three's
  was; two servers lost (East1 and East2: logins through West from its
  copy, `setup.sh --alone` on West, refused while they run, without a
  terminal and when not answered yes, the two set up again at the same
  time, the OTP used on West alone refused after, the primary moved
  back); after `--reset` on all three, the last backup restored into the
  new cluster; servers replaced: West moved to new addresses, after
  `--reset` on it (its `--check` warning before the two that stay knew
  it), and East1, lost while the primary, replaced by a server of a new
  name and addresses, which then became the primary; and new passwords
  and keys with `--rotate` (a standby run first waits for the primary;
  a TACACS+ login every second all along; the standbys' replication cut
  and connected again with the new password; a switchover with the new
  REST API password; the admin's old password refused, the new one
  working, and their own kept until `--rotate admin:LOGIN`; a device's
  old TACACS+ key refused, the new one working).
- `tests/radiator/geo.sh` (212 checks): the guide's steps for automatic
  backups on the three sites, a backup checked and decrypted on the
  client, and restored on the primary at its prompt after a login (the OTP
  stays used; logins and anycast go on).
- `tests/radiator/package.sh`: the backups' units are installed, neither
  enabled nor started, and pass `systemd-analyze verify`.
- `tests/run-tests.sh` (49 scenarios): `turnkey` runs `setup.sh --status`
  as a normal user and with another option, `--alone` as a normal user and
  with another option, and `--yes` alone, and checks `secrets.toml.cms`
  (it decrypts to `secrets.toml`, is made again only when it or the
  certificate changes, and goes with `[backup]`), and `db/` in every
  folder; `turnkey_errors` the checks of `[backup]`; `turnkey_secrets` a
  server with new addresses and a server renamed (what the tool says, and
  the keys and certificate that go and come); `pg_partition` shows the
  copy that isn't updated; new: `backup` (the settings, `status`, and
  `decrypt` of whole, changed and cut files, with right and wrong keys and
  passphrases), `pg_backup` (`run` and how many it keeps, `check`, and
  `restore`: its list of changes, the counters and anycast keys it keeps,
  Radiator's rights after it, a changed file, a wrong passphrase, a dump
  cut short, a lock held for long, and a database without the tables),
  whose test key pair is in `tests/turnkey/`, and `turnkey_rotate` (what
  each `--rotate` makes anew, and nothing else; its errors; a
  `secrets.toml` of 1.11.0 gets the new SCRAM verifiers).

## 1.11.0 - 2026-10-16

The turn-key setup: three sites, with partition mode, anycast, groups and
TACACS+, set up from one input file with `yubikey-turnkey` (see the
guide's new section, [Turn-key setup](docs/guide.md#turn-key-setup)).
Nothing changes for an installation that doesn't use it, and there is
nothing to do after upgrading from 1.10.0. The package now depends on
`python3`.

### Added

- `yubikey-turnkey`: the setup of three sites (with partition mode,
  anycast, groups and TACACS+) from one input file, `site.toml` (see
  `site.example.toml`). It makes every password, key and certificate once,
  in `secrets.toml` (mode `0600`), and writes a folder for each server with
  a `setup.sh` that installs and configures everything on it: the
  packages, `/etc/hosts`, etcd, PostgreSQL under Patroni, the database
  with the anycast checks' keys and service accounts and the groups to
  start with, Radiator with the devices, partition mode, FRR and the
  anycast check, and an iptables firewall. The three servers run it at the
  same time, and it can be run again: it changes only what differs. It
  also writes a runbook, a sheet for the routers and one for the devices
  (with their secrets and keys), and the admins' PostgreSQL settings. The
  guide has a new section, [Turn-key setup](docs/guide.md#turn-key-setup).
- The package has `yubikey-turnkey`, `yubikey-turnkey-setup.sh` (which it
  copies as each server's `setup.sh`) and `site.example.toml`, and depends
  on `python3`.

### Tests

- `tests/run-tests.sh`: scenarios `turnkey` (the example input, with fixed
  secrets: everything it writes), `turnkey_errors` (the input checks) and
  `turnkey_secrets` (the secrets it makes, and changed by hand); 46 scenarios
  in all.
- `tests/radiator/turnkey.sh` (`run.sh DIR turnkey`, 96 checks): the
  folders that `yubikey-turnkey` makes, run on three fresh Ubuntu 26.04
  servers at once, with two routers at one site and a device behind them:
  logins at the anycast addresses over RADIUS and TACACS+, IPv4 and IPv6,
  refused for a group without access; a server withdrawn from both of its
  routers when only its TACACS+ login fails; the firewall; `setup.sh` run
  again, a reboot, a new device, new certificates, and `--reset`.
- `tests/radiator/tacacs.pl` connects over IPv6 without
  `libio-socket-inet6-perl`.

## 1.10.0 - 2026-10-16

TACACS+, service accounts and groups, and an anycast check that also logs
in over TACACS+ and renews its own key. Nothing changes for an installation
that doesn't use them. To use them, run `yubikey-db.sh init` (or `-b pg
init`), which adds their tables, and follow the guide's new section,
[Groups and TACACS+](docs/guide.md#groups-and-tacacs). A clause written
again with `config` for a remote PostgreSQL has three `DBAuth` lines, one
for each clause: put Radiator's password on each. With PostgreSQL, `init`
also adds the function with which the anycast check renews its key; until
then, the check logs that it can't, and works as before.

### Added

- Service accounts (`svc.NAME`), which log in with a password instead of a
  YubiKey: `yubikey-db.sh service add|password|list|enable|disable|delete|label`.
  Passwords are at least 12 characters, asked for twice, read from standard
  input, or generated (`--generate`), and stored as `{crypt}` SHA-512
  hashes.
- Groups: `group add|delete|list|label`, `member add|delete`,
  `access set|delete|list|check` and `rule add|delete|list`. A group may
  log in to a device group (the `Identifier` of the devices' `<Client>`
  clauses, or `*`) at a TACACS+ privilege level, with RADIUS reply
  attributes and TACACS+ command rules. An account gets the most
  privileged of its groups allowed on the device, and only while it has an
  active YubiKey or is an active service account. `access check` shows
  what Radiator finds for an account on a device group.
- Tables `service_accounts`, `user_groups`, `group_members`,
  `group_access` and `group_rules`, and the view `access_replies`, in both
  databases. `init` adds them to an existing database and prints
  `Added the service-account and group tables`. In PostgreSQL, Radiator's
  role may read only the view and the service accounts' names, password
  hashes and `active`.
- `config` also prints the clauses `ServiceAccounts` and `GroupAccess` (for
  PostgreSQL, reading from any server that answers, the primary or a
  standby). Both have `NoDefault`, so Radiator never falls back to an
  account called `DEFAULT`.
- `radiator-groups.example.conf`: RADIUS and TACACS+ (port 49) through the
  same Handlers, the YubiKey or password check followed by the group check,
  devices in `/etc/radiator/clients.d`, TACACS+ accounting to a file. Every
  TACACS+ authorization asks the groups again (`AllowAuthorizeOnly`,
  `AuthorizationTimeout 0`), so a change, or a disabled account, applies to
  sessions already open within 2 seconds, whichever of Radiator's
  processes answers. It works around Radiator 4.30 answering a refused
  TACACS+ authorization with an authentication packet, which devices take
  for an error.
- `dictionary.yubikey`, with the attribute `YubiKey-Via` that marks TACACS+
  requests; a RADIUS client can't send it.
- Partition mode: the copy also holds the service accounts and groups, and
  a copy made by an older version gets their tables at the next sync.
  `setup` now runs `yubikey-db.sh init` on an existing copy too.
- `config`: the YubiKey clause has `NoDefault`, so Radiator never falls
  back to a user called `DEFAULT`. Radiator 4.30's YubiKey clauses already
  don't, by default (and look up the login's own username in any case), so
  nothing changes; the line keeps it so. `e2e.sh` checks that a YubiKey
  stored for `DEFAULT` logs in no one else, with and without the line.
- `yubikey-db-migrate.sh` copies only the YubiKeys, as before, and warns
  when the SQLite database has service accounts or groups, which it doesn't
  copy.
- The anycast check can log in over TACACS+ too. With `TACACS_KEY` (the
  `TACACSPLUSKey` of `<Client 127.0.0.1>`) in `/etc/radiator/anycast.conf`,
  each check of `yubikey-anycast.sh` also logs in over TACACS+, at the same
  time as the RADIUS login, as the service account `svc.anycast-HOSTNAME`;
  asks for the session's authorization, as a device does; and checks that
  Radiator listens on TCP port 49 on the anycast addresses. The addresses
  come off `lo` when either login fails. `yubikey-anycast.sh enroll-tacacs`
  makes the account's password and prints it for `yubikey-db.sh service
  add`. `radiator-groups.example.conf` accepts these accounts only from
  127.0.0.1 and doesn't log their logins; they need a group with access to
  device group `localhost`. Without `TACACS_KEY`, the check works as before.
- The anycast check renews its key by itself: every 365 days
  (`RENEW_DAYS`), or sooner when only 30 days of OTPs are left, after a
  good check, it gives the key a new private ID and AES key, in the
  database and in its key file, and its counters start again. It writes
  with Radiator's own login (from `yubikey-cluster.conf`, or
  `yubikey.conf`) through the new PostgreSQL function `anycast_renew`,
  which Radiator's role may run and which changes only the keys of
  `anycast-*` users. A renewal whose answer was lost is finished with the
  same key. Not in partition mode, and not with SQLite. `status` shows the
  next renewal; `yubikey-anycast.sh renew` renews the key at once. The key
  file has a new line, `made=`; a key file from before has the date it was
  written.

### Tests

- `tests/run-tests.sh`: scenarios `groups` and `pg_groups` (42 in all),
  which also run Radiator's `GroupAccess` query (on PostgreSQL as
  Radiator's role); `pg_partition` checks the copied groups.
- `tests/radiator/groups.sh` (`run.sh DIR groups`): Radiator with
  `radiator-groups.example.conf`, logins over TACACS+ and RADIUS on SQLite
  and PostgreSQL, with `tests/radiator/tacacs.pl`, a small TACACS+ client
  on Radiator's own modules, and the anycast check over both.
- The `anycast` and `anycast_run` scenarios also run the check against a
  stand-in TACACS+ server: its answers, a wrong key, no answer, and the
  addresses withdrawn when only the TACACS+ login fails.
- `tests/run-tests.sh`: scenario `pg_anycast` (43 in all), the key renewed
  in PostgreSQL: by hand and by the running check, hex and base64 keys, a
  lost answer, no function, partition mode, and what Radiator's role may
  do with the function.
- `e2e.sh`: the check renews its key over TLS with Radiator's login, then
  logs in with the new key, and Radiator refuses the old one. `geo.sh`:
  West's check renews its key under systemd, with partition mode set up,
  and West's copy gets it.

## 1.9.0 - 2026-10-15

A planned switchover no longer leaves a login unanswered now and then. After
upgrading, run `yubikey-db.sh -b pg init` (once, against the primary), and
write Radiator's clause again with `yubikey-db.sh -b pg config` on each
Radiator server, then restart Radiator. Either can come first; until both
are done, Radiator works as before.

### Fixed

- In a planned switchover, or a clean restart of the primary, a login whose
  counters were waiting for the standby when the old primary stopped got no
  answer. PostgreSQL had saved them (`canceling the wait for synchronous
  replication ... The transaction has already committed locally`), but
  Radiator only saw its connection drop, saved them again on the new
  primary, and the trigger refused that as a replay (`counter violation`,
  then `Database update failed`). On three sites, with four logins at a
  time at each site, 6 of 24 switchovers left 1 to 3 logins unanswered (10
  of 9,180 logins), which made `geo.sh` fail now and then since 1.7.0. The
  same login may now save the same counters again; with this version, 26
  more switchovers left none unanswered.

### Added

- PostgreSQL: a `login_id` column, the ID of the Radiator login that last
  saved the counters, kept by the trigger. Radiator's role can neither read
  nor write it. `init` adds it to an existing table and prints
  `Added the login_id column to the yubikeys table`; the other commands
  work with or without it.

### Changed

- `config` for PostgreSQL: `YubiKeyConnect` gives each login a random ID (16
  bytes from `/dev/urandom`), and `UpdateQuery` names the login with
  `set_config('yubikey.login_id', ID, true)`, a condition that is always
  true, for that save only. It also works with a table made before this
  version, as before.
- The trigger `yubikeys_counters_forward` (PostgreSQL) runs on every save of
  the counters. It still refuses counters that don't move forward, except
  the same counters saved again by the login that the save names, and it
  keeps that login's ID in `login_id` (empty after a save that names none,
  from the scripts or from a clause written before this version). The same
  OTP sent twice at the same moment is still refused the second time: the
  two logins have different IDs.

### Tests

- `e2e.sh` loses the answer to a save: every commit waits for a standby that
  doesn't exist, and Radiator's session is ended once its save waits, as a
  primary's fast shutdown ends it. With the `UpdateQuery` of 1.8.1 the
  login gets no answer, though the save was committed; with this version's
  it is accepted, and the same OTP is then a replay.
- `pg_radiator` runs the `UpdateQuery` from `config` as Radiator's role: the
  same counters saved again by the same login pass; by another login, by a
  save that names none, and older counters by the same login are refused;
  Radiator's role can't read or write `login_id`; a table made by 1.8.1
  (without the column, with the old trigger) works with the new clause, and
  `init` adds the column.

## 1.8.1 - 2026-10-15

The scripts are the same as in 1.8.0; this release adds a test with real
Radiator of a user with two YubiKeys. Nothing to do after upgrading from
1.8.0.

### Tests

- `e2e.sh` logs in, on SQLite and PostgreSQL, as a user with two YubiKeys:
  each is found by its public ID, with its own counters (the second's lower
  counter is accepted), its own PIN (the other's is refused) and its own
  `active`; another user's YubiKey is refused, and `verify` shows the label
  of the YubiKey that typed the OTP; 125 checks.

## 1.8.0 - 2026-10-15

Each YubiKey can have a label, such as `primary, slot 1` or `spare, slot 2`,
to tell a user's YubiKeys apart. After upgrading, run `yubikey-db.sh init`
(with `-b pg` for PostgreSQL, once, against the primary) to add the label
column; until then the other commands ask for it, and Radiator keeps
working either way.

### Added

- A label for each YubiKey, such as `primary, slot 1` or `spare, slot 2`, to
  tell a user's YubiKeys apart: a new `label` column (UTF-8 text, up to 255
  characters, no control characters; empty for none). Radiator never reads
  it, and Radiator's PostgreSQL role can't.
- `label USER PUBLIC_ID LABEL` sets the label of one of a user's YubiKeys;
  `''` removes it.
- `add -l LABEL`. On a terminal, `add` without `-l` asks for a label (Enter
  for none).
- `import` takes the label as an optional 7th CSV field, after `active`.
  Files with 4 to 6 fields load as before.
- `list` shows each YubiKey's label, and `verify` shows it on its first line.
- `export` writes the label as a 12th column, and `import --from-export`
  restores it. Exports made before this version (11 columns) still restore.
- `yubikey-db-migrate.sh` copies the labels, from a SQLite database with or
  without the label column, and includes them in its row-by-row check;
  `--mode sync` lists a row whose label differs, without changing it.
- `yubikey-db-user.example.sh` has `cred_label`.

### Changed

- With `--update` or `--replace` (in `add`, `import` and
  `import --from-export`), a YubiKey given no label keeps the label it has,
  even when its private ID or AES key changed. A label that is given
  replaces it.
- `init` adds the `label` column to a table made by an older version, and
  says so. Until then, the other commands stop with a message to run
  `init`; Radiator keeps working either way. With two database servers or
  three sites, run it once, against the primary.
- `yubikey-db-migrate.sh` refuses a PostgreSQL table without the `label`
  column, with a message to run `yubikey-db.sh -b pg init` first.
- Your own `INSERT INTO yubikeys VALUES (...)` statements that don't name
  the columns, like those of the old example commands, fail once the table
  has the `label` column: name the columns, or use `add` or `import`.
- The version is in one file, `VERSION`, which each script reads from next
  to it (`-V` shows it; `unknown` without the file). The package's scripts,
  and the `install.sh` attached to a release, have it written in, so that
  each also runs on its own.
- The README's and the guide's download commands take the latest release
  instead of naming a version.

### Tests

- New scenarios `labels` and `pg_labels`: labels set by `add`, `import` and
  `label`, invalid labels, kept and replaced by `--update` and `--replace`,
  exported and restored (also from an export made before this version),
  hidden from Radiator's role, and added by `init` to a database made by
  1.7.0. `migrate_new` migrates a 1.7.0 SQLite database, `migrate_invalid`
  rejects invalid labels, and `migrate_errors` refuses a 1.7.0 PostgreSQL
  table. The table dumps in every scenario show the label.
- `e2e.sh` logs in with a labeled YubiKey on both databases.
- The transcripts show the scripts' version as `<VERSION>`, so a new version
  changes none. `package.sh` checks that the package's version is the one
  in `VERSION`, and that the `install.sh` built with it has it written in.

## 1.7.0 - 2026-10-14

Planned switchovers and clean restarts of the primary no longer reject
logins: while no server accepts writes but every server answers, Radiator
holds each login until the new primary is ready, for up to 5 s. After a
database failure, Radiator tries again after 2 s instead of 10 s.

### Added

- `config` for PostgreSQL adds two hooks to Radiator's clause
  (`ConnectionHook` and `NoConnectionsHook`). While no server accepts
  writes but every listed server answers, as during a planned switchover or
  a clean restart of the primary, Radiator holds each login and tries again
  every 0.5 s, for up to 5 s, instead of rejecting it; when a server doesn't
  answer at all, it backs off as before. For 10 s after each new
  connection, a query may take 6 s instead of 2: a primary just promoted
  saves a change only once a standby streams from it (1.5 to 3 s in the
  test), and a counter update cut short at 2 s was saved anyway, so
  Radiator's second try failed as a replay and the login got no answer. On
  three sites, with four logins at a time at each site, a planned
  switchover now rejects no login and leaves none unanswered; the slowest
  login at each site took 3.5 to 5.5 s. Radiator builds a login's query before it runs it, and
  needs a connection to build it, so `config` also writes a clause
  `YubiKeyConnect` that connects first (holding the login the same way),
  and makes `YubiKeyLocal`, the name the Handlers use, a group of
  `YubiKeyConnect` and the YubiKey clause, now `YubiKeySQL`. Existing
  configurations are not changed: write `config` again and restart
  Radiator.

### Changed

- `config` for PostgreSQL writes `FailureBackoffTime 2` instead of 10. Each
  of Radiator's processes that finds no server accepting writes rejects
  logins without trying for that long, so a planned switchover on three
  sites rejected logins for about 10 s, though the new primary was ready
  2 to 3 s after the old one began to hand over; with 2 s, and without the
  hooks above, for 2 to 5 s. The guide's "about 5 s" was measured with one
  login a second, which missed the processes still waiting. In return,
  while there is no primary, more rejects wait for servers that don't
  answer: with the primary powered off, about 16% of rejects took about 3 s
  (5% before); at a site cut off from the other two, about 14% took about
  4 s (3% before).

### Tests

- `geo.sh` switches the primary over twice while four users at each site log
  in at the same time, and checks that every login is accepted, within 8 s,
  and that none of their OTPs is a replay.
- `ha.sh` checks that Radiator compiles the hooks, that a login is held
  until the standby is promoted and then accepted, and that with no
  primary for longer it is held for 5 s, then rejected.

## 1.6.0 - 2026-10-13

The scripts as a Debian package, `radiator-yubikey`, in
`/opt/radiator-yubikey`, and `install.sh`, which installs it with the
packages that it and Radiator need, after checking that Radiator is
installed, from Radiator Software's packages or from their source.

### Added

- The MIT license (`LICENSE`).
- The `radiator-yubikey` package, built by `packaging/build-deb.sh` from
  `packaging/debian/` (the same files always build the same package): the
  scripts, their examples, `tests/make-otp.sh`, the HTML guide, README and
  changelog in `/opt/radiator-yubikey`, and `yubikey-partition.service` and
  `yubikey-anycast.service`, neither enabled nor started. An upgrade
  restarts the services that run and leaves stopped ones stopped; a removal
  stops them. It depends on `perl` and `sqlite3` or `postgresql-client`, not
  on Radiator, so that either kind of Radiator works.
- `install.sh`: looks for Radiator (Radiator Software's `radiator` or
  `radiator-locked` package, or a `radiusd` from their source, in
  `/opt/radiator/radiator`, on the `PATH`, or given with `--radiusd`).
  Without it, says how to install it and asks whether to go on; with no
  terminal, stops (exit status 3) unless `--yes`. Then installs with
  `apt-get` the Perl modules that Radiator's YubiKey support and
  `DupCache shared` need, the SQLite and PostgreSQL drivers and tools, and
  the package; checks that Radiator's Perl loads Radiator's SQLYUBIKEY
  module and those modules; and lists what is left to do (for Radiator from
  source, a missing `radiator` user or `radiator.service`; units installed
  by hand that hide the package's, with the commands that replace them).
  `--check` changes nothing.
- `tests/radiator/package.sh` (in `run.sh`), 48 checks: the package builds
  the same twice, lintian finds nothing, and nothing is outside
  `/opt/radiator-yubikey` but its units; `install.sh` on fresh Ubuntu 26.04
  containers without Radiator, with Radiator Software's packages, and with
  Radiator's source unpacked in `/opt/radiator/radiator` or installed with
  `make install`, each with a login through Radiator; the units under
  systemd through an install, an upgrade, a removal and a purge.
- `tests/run-tests.sh`: the `install` scenario, `install.sh` with stand-ins
  for `apt-get`, `dpkg-query` and Radiator.

### Changed

- `yubikey-partition.service` and `yubikey-anycast.service` run the scripts
  in `/opt/radiator-yubikey`, not `/usr/local/sbin`.
- Guide: installs the scripts with the package (or a clone in
  `/opt/radiator-yubikey`, not `/opt/yubikey-db`), covers Radiator from its
  source, and says how to move from scripts and units installed by hand.
  Partition mode and anycast no longer copy scripts and units.
- `tests/radiator/geo.sh` installs the package on the three sites; the test
  image has debhelper and lintian.

### Fixed

- `yubikey-partition.sh` read its copy of the keys without waiting for a
  writer to finish. While Radiator was saving a counter in the copy, or the
  copy was being updated, leaving partition mode failed with "database is
  locked" and waited for a later check, and the copy's size in `setup`,
  `sync`, `status` and the service's log could be blank. Its reads now wait
  up to 10 s, as its writes already did (and the size shows `?` if the copy
  still can't be read). `tests/run-tests.sh`: `pg_partition` leaves
  partition mode while the copy is locked.
- `tests/radiator/geo.sh` could fail now and then: reading a site's copy of
  the keys while partition mode's service was updating it ("database is
  locked"; it now waits for the lock), and the replayed OTP at West right
  after its cut was healed, before every Radiator process had reconnected
  (it now retries while the answer is "secret not found", as other checks
  after a cut do).

## 1.5.0 - 2026-10-13

Partition mode: a site that can reach no other site logs users in from a
copy of the keys on its own server, and copies the counters back to the
primary when the network returns.

### Added

- `yubikey-partition.sh`, with `yubikey-partition.service` and
  `yubikey-partition.example.conf`: every 5 minutes it updates a SQLite
  copy of the keys from the server's own PostgreSQL (counters only move
  forward). When neither of the other servers has answered for 3 checks (5 s
  apart), it updates the copy once more (a standby that is cut off still
  answers reads), points Radiator's `yubikey.conf` (now a link) at the
  copy's clause and restarts Radiator. A former primary, whose PostgreSQL
  Patroni is stopping, uses the last copy until PostgreSQL answers again. When another server answers and the primary can be reached, it
  copies the counters that moved forward in the copy to the primary (only
  forward, with Radiator's own login), points the link back at the cluster,
  restarts Radiator, and copies once more.
- Guide: "Partition mode": how it works, the risks it accepts (an OTP used
  at another site works once more at the cut-off site; changes reach it
  only when the network is back), what users see, as measured, the setup,
  running it, security notes and troubleshooting rows.
- `tests/radiator/geo.sh`: partition mode with West cut off, the primary's
  site cut off, two servers down at once, and the link between the East
  sites broken (no partition mode: East2 still reaches West).
- `tests/run-tests.sh`: the `pg_partition` scenario: the copy follows the
  database, the counters go back only forward, and the service switches
  Radiator's clause both ways.

### Fixed

- `tests/radiator/ha.sh` could fail now and then on a replayed OTP right
  after a failover: one of Radiator's four processes had not reconnected yet
  and answered `Yubikey secret not found in database`. Those checks now
  wait for an answer from the database.

## 1.4.0 - 2026-10-13

One anycast address for all sites: each server advertises it with BGP only
while its Radiator accepts logins.

### Added

- `yubikey-anycast.sh`, with `yubikey-anycast.service` and
  `yubikey-anycast.example.conf`: every 5 s it logs in to the local Radiator
  with a YubiKey key of its own (made by `enroll`, loaded with
  `yubikey-db.sh import --replace -`) and checks that Radiator listens on the
  anycast addresses. After 2 good checks it puts the addresses (IPv4 and
  IPv6) on `lo`, where FRR advertises them; after 3 failed checks, or when it
  stops, it takes them off, and FRR withdraws them. `status` shows the state
  and how many OTPs the key has left (485 days at one check every 5 s).
- `radiator.example.conf`: the check's users (`anycast-*`) can log in only
  from 127.0.0.1, without entries in the authentication log; and a
  commented-out `BindAddress` for anycast.
- Guide: "Anycast": how it works, what devices see in each failure, as
  measured, the setup on each server (FRR with BGP and BFD, Radiator's
  `BindAddress`, `ip_nonlocal_bind`, the check), what the routers need,
  maintenance, security notes and troubleshooting rows.
- `tests/radiator/geo.sh`: an FRR router for West and a RADIUS client behind
  it, on IPv4 and IPv6; the anycast checks run through every failure of the
  three-site test, plus West's Radiator stopping, its check stopping, and
  West losing power (BFD).
- `tests/run-tests.sh`: the `anycast` and `anycast_run` scenarios, against a
  stand-in RADIUS server that checks requests as Radiator does.

### Changed

- The HTML guide links to the GitHub repository (header and footer), and
  the guide names it in its introduction.
- The guide and the three-site test call the sites only West, East1 and
  East2, without their locations.

### Found while testing

- Radiator 4.30 starts even when it can't listen on an address in
  `BindAddress` (it logs `Could not bind authentication socket: Cannot
  assign requested address`), and then never answers there. The guide sets
  `ip_nonlocal_bind`, and the check also makes sure Radiator listens on the
  anycast addresses.

## 1.3.0 - 2026-10-13

Three sites with automatic failover: a tested setup with etcd, PostgreSQL
under Patroni, and Radiator on each of three sites.

### Added

- Guide: "Three sites": how etcd, Patroni and quorum commit keep one primary
  and lose no OTP in a failover; what users see in each failure, as
  measured; the setup (packages, certificates, etcd, Patroni, the database,
  Radiator); switchovers, reboots, copying a standby again; what happens
  when a site is cut off. West, 55 ms from the East sites, becomes the
  primary only as a last resort (`failover_priority`). Troubleshooting rows
  for four Patroni problems found while building it, and security notes.
- `tests/radiator/geo.sh` (with `geo-node.sh`): 90 checks with three
  systemd containers, one per site, and traffic control adding the WAN
  delays. It measures login times per site, and goes through a reboot of
  each server, a power loss and a Patroni crash on the primary, West cut
  off, the primary's site cut off, the link between the East sites broken,
  a standby copied again, and two servers down at once. `run.sh DIR geo`
  runs it alone; the test image also has Patroni, etcd, iproute2 and curl.

### Found while testing

- Patroni's check of whether a former primary must be rewound connects to
  `localhost` with the replication settings; with `sslmode=verify-full`
  that fails, and a former primary with a commit no standby confirmed never
  rejoins. The guide's configuration uses the local socket for it
  (`use_unix_socket_repl`).
- Debian's `patroni@` unit doesn't restart Patroni after a crash, leaving
  PostgreSQL running unattended; the guide adds `Restart=on-failure`.
- The `patroni` package doesn't install `python3-etcd`, which it needs for
  etcd, and Patroni (Python 3.14) refuses a CA certificate without
  `keyUsage`.

## 1.2.1 - 2026-10-13

The same OTP is now accepted only once even when it reaches two Radiator
servers, or two Radiator processes, at the same moment; and
`radiator.example.conf` runs a Radiator farm.

### Fixed

- **The same OTP could be accepted twice at the same moment.** Radiator reads
  the counters, checks the OTP, then saves the counters with an `UPDATE` that
  succeeds even when another login has just saved the same values. Two
  requests with the same OTP that both read the counters before either
  saved them were both accepted: on two Radiator servers sharing a
  PostgreSQL database, or on two processes of one Radiator farm. A new
  trigger, `yubikeys_counters_forward` (SQLite and PostgreSQL), refuses a
  save that doesn't move the counters forward; Radiator then gives the
  second request no answer (`Database update failed`). The tests reproduce
  the race with a lock that holds both saves: before the trigger both
  logins were accepted, with it exactly one.
  **Existing databases: run `init` again** (`sudo ./yubikey-db.sh init
  --owner radiator:radiator`, or `./yubikey-db.sh -b pg init` as an admin,
  once against the primary) to add the trigger.

### Changed

- `radiator.example.conf` runs four Radiator processes (`FarmSize 4`), so
  one slow database query no longer holds up every other login, with
  `DupCache shared` so a retransmitted request is recognized by every
  process. This needs `libcache-fastmmap-perl` (the Radiator package only
  suggests it), and the cache file, about 290 MB, is kept at
  `/var/lib/radiator/dupcache` rather than in `/tmp`, which may be held in
  memory.
- Each farm process has its own database connection and
  `FailureBackoffTime`, so after a database failure the first login in each
  process may take 2 to 5 s; logins work again sooner after a promotion
  (3 to 5 s in the test).
- `init` help and docs say that it also brings a database made by an older
  version up to date.

### Tests

- `tests/run-tests.sh`: new `counters` scenario (SQLite), trigger checks in
  `pg_radiator`, the trigger in the `pg_init` schema listing; 34 scenarios.
- `tests/radiator/e2e.sh`: the race in two farm processes, SQLite and
  PostgreSQL, with and without the trigger; 92 checks.
- `tests/radiator/ha.sh`: the race across two Radiator servers, and `init`
  from the admin's host adding the trigger on the primary (and, by
  replication, the standby); 56 checks.

## 1.2.0 - 2026-10-12

Two PostgreSQL servers: a primary and a streaming standby that Radiator
follows when it is promoted, tested through failures with two Radiator
servers.

### Added

- `config`, with several hosts in `PGHOST` (`PGHOST=db1,db2`), writes one
  `DBSource` with both hosts and `target_session_attrs=read-write`: libpq
  connects only to the server that accepts writes, so every Radiator server
  uses the primary, and follows the standby once it is promoted.
- `yubikey-db.sh` and `yubikey-db-migrate.sh` send their changes to the
  writable server too: with several hosts in `PGHOST`,
  `PGTARGETSESSIONATTRS` defaults to `read-write`.
- `tests/radiator/ha.sh` (run by `tests/radiator/run.sh`, or alone with
  `run.sh DIR ha`): two PostgreSQL servers with asynchronous replication over
  TLS and two Radiator servers, in four containers, through a dead primary, a
  hung primary, failovers, a planned switchover, and an old primary started
  as it was. 50 checks.
- Guide: "Two database servers": replication setup, Radiator and admin
  settings, failover, rebuilding the old primary as the standby, planned
  switchover, the replay window of asynchronous replication, and what users
  see during a failover (measured).

### Changed

- `config` for PostgreSQL adds `Timeout 2`, `ConnectTimeout` and
  `FailureBackoffTime 10`, and `connect_timeout=2` (from `PGCONNECT_TIMEOUT`)
  to a TCP `DBSource`. Radiator's defaults wait up to 60 s for a query and,
  after a failed connection, reject every login for 600 s; the test measured
  2 to 5 s for the first login after a database failure, and logins working
  again within 10 s of a promotion. Existing configurations are not changed:
  write `config` again, or add the lines by hand.

## 1.1.0 - 2026-10-12

PostgreSQL support, a migration path from SQLite, a `verify` command that
checks credentials exactly as Radiator does, and a how-to guide in which every
procedure was tested with Radiator 4.30.

### Added

- **PostgreSQL backend** (`-b pg`), for PostgreSQL 18 or later (`init` and
  `init-pg` refuse older servers):
  - `init-pg` creates an admin role that owns the database and table, and a
    Radiator login role that can read the keys but update only `accessed` and
    the counters (column-level grants). `--admin LOGIN` adds operators, and
    `--set-password` sets Radiator's password for connections over the
    network.
  - Connections use the standard libpq settings (`PGHOST`, `PGUSER`,
    `PGSSLMODE`, `PGSSLROOTCERT`, `PGSERVICE`, ...), with passwords in
    `~/.pgpass`; `-d` names the database.
  - `config` prints a `dbi:Pg` clause, using `to_timestamp(%5)` because
    Radiator's default `current_timestamp()` is not valid in PostgreSQL. For
    a remote server it includes `host`, `port`, `sslmode` and, when
    `PGSSLROOTCERT` is set, `sslrootcert`.
  - Errors are terse, so a duplicate key never prints the private ID.
- **`yubikey-db-migrate.sh`**: copies the users and keys from the SQLite
  database into PostgreSQL in one transaction.
  - Reads a consistent snapshot (`sqlite3 .backup`), so Radiator can keep
    running on SQLite; the snapshot is shredded on exit.
  - Copies counters, so previously used OTPs stay rejected, and normalizes
    rows from the old example statements (text `active` values, hex keys,
    modhex private IDs, literal `current_timestamp`), reporting each change.
    An `active` of `false`, which Radiator treated as active, becomes 0, and
    the report says those keys could log in before.
  - Verifies every row against an independent SHA-256 fingerprint of the
    snapshot and commits only if all match; `--dry-run` checks everything
    and rolls back.
  - `--mode sync`, for the cutover, adds missing keys and moves counters
    forward only, never backward; rows that differ are listed and left
    unchanged.
  - Invalid rows are listed by user and public ID (never key or private ID)
    and block the migration unless `--skip-invalid` is given.
- **`verify`**: asks for a username, static password and OTP, and checks them
  the way Radiator 4.30's `<AuthBy SQLYUBIKEY>` does with the clause from
  `config`: public ID length, `active`, the password, decryption and CRC, the
  private ID, and replay. It prints one line per check, never shows the AES
  key or private ID, and saves an accepted OTP's counters so it can't be used
  again. Values can be piped in. `--no-require2factor` matches a Radiator
  configured without `Require2Factor`. Needs `Crypt::Rijndael`.
- **`export`**: writes every record and field to CSV, with AES keys as 32 hex
  characters and private IDs in clear text, to a file created with mode 0600
  (an existing file is replaced only with `--force`) or to standard output
  with `export -`.
- **`import --from-export`** restores a file written by `export`, into either
  database: standard CSV quoting, the export header required, passwords
  stored as they are, and created, accessed and the counters restored. With
  `--replace`, counters never move backward (the database's are kept where
  they are ahead), so it also rolls a cutover back to SQLite.
- **`add --update` and `import --update`**: add new YubiKeys and update the
  ones already in the database. A YubiKey whose private ID and AES key are
  unchanged (stored as base64 or hex) gets the new username, password and
  `active` value and keeps its counters and times; one that was reprogrammed
  is replaced and its counters reset. Each updated or replaced row is
  reported.
- **`import -`** reads the CSV from standard input, for example
  `gpg -d users.csv.gpg | yubikey-db.sh import -`, also with `--from-export`.
- **`yubikey-db-user.example.sh`**: an example wrapper that adds or updates
  one test account from variables at the top of the file, sends them to
  `import --update -` through a pipe, and offers to check the record with
  `verify` (`require2factor=no` if Radiator runs without `Require2Factor`).
- **`radiator.example.conf`**: a Radiator configuration for YubiKey logins,
  to replace the package's sample, which accepts every login from 127.0.0.1.
- **`tests/make-otp.sh`**: makes the OTP of a test key, for testing without a
  YubiKey.

### Changed

- Supported platform is now Ubuntu 26.04 LTS only, with PostgreSQL 18 for
  the PostgreSQL backend. Ubuntu 24.04 and PostgreSQL 16 are not supported.
- `add` and `import` accept only 12-character public IDs, the only length
  Radiator reads from a login. Restoring an export and migrating still copy
  whatever is there.
- The comment that `config` prints above `Require2Factor` now describes what
  it does: a login may be `1234:OTP` or `1234OTP`, a user with no stored
  password is always rejected, and without it the password is optional for
  everyone.
- Internal: every database operation in `yubikey-db.sh` goes through a
  documented `db_*` backend interface (SQLite and PostgreSQL).

### Fixed

- Documentation that Radiator 4.30 contradicts: Radiator disables a key only
  when `active` is 0 or empty, so the text `true` was never rejected and the
  text `false` never disabled a key; and `Trace 4` writes every AES key and
  password hash to Radiator's log.

### Documentation

- A how-to guide, `docs/guide.md`, also published at
  <https://robert-patrick-texas.github.io/radiator-yubikey/>: how it works, a
  lab container, server installation, programming YubiKeys, SQLite,
  PostgreSQL on the Radiator server or on a separate server over TLS
  (`verify-full`, `scram-sha-256`), Radiator configuration and startup with
  systemd, adding accounts, verifying credentials, maintenance, backups, the
  SQLite-to-PostgreSQL cutover and rollback, security, troubleshooting, a
  reference, and the checks Radiator 4.30 makes on a login. Every procedure
  was run as written in containers with Radiator 4.30.
- `yubikey-db-guide.html` is generated from the guide (`docs/build-guide.sh`,
  pandoc), and `README.md` is a short front page with quick starts.

### Tests

- `tests/run-tests.sh`: 33 scenarios with golden transcripts, covering both
  backends, the migration, export and restore, `--update`, `verify` (also
  against Yubico's published sample OTP) and the example wrapper. The
  PostgreSQL scenarios need a local PostgreSQL 18 server, and the `verify`
  scenarios `openssl` and `Crypt::Rijndael`; they are skipped without them.
- `tests/radiator/run.sh`: builds a Docker image with Radiator from your own
  packages and runs 78 checks of real Radiator logins: SQLite with and
  without `Require2Factor`, PostgreSQL over the local socket and over TLS,
  the example wrapper, `radiator.example.conf`, and a cutover from SQLite to
  PostgreSQL while Radiator runs, comparing every verdict with `verify`.

## 1.0.1 - 2026-10-06

- Added `-V` / `--version` to `yubikey-db.sh`.
- Fixed the `ykman` example in the script's header comment to use slot 2,
  matching the README and HTML guide (slot 1's factory setting can't be restored).
- README and HTML guide updates made since the 1.0 package was built.
- Added version numbers to the README and HTML guide.

## 1.0 - 2026-10-01

- First release: `init`, `add`, `import`, `list`, `enable`, `disable`,
  `delete`, and `config` commands for the SQLite backend.
