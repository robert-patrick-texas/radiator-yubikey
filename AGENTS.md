# Working on radiator-yubikey

Instructions for anyone, person or agent, changing this project. The guide,
[`docs/guide.md`](docs/guide.md), is the reference: its
[Testing](docs/guide.md#testing) section says how to test, and its
[Which tests a change needs](docs/guide.md#which-tests-a-change-needs) table says
which labs a change runs.

## What this is

Shell scripts, Radiator configuration and a Debian package for YubiKey OTP logins on
Radiator, with SQLite or PostgreSQL, on Ubuntu Server LTS: one server, two servers with
failover, or three sites with partition mode and anycast, which `yubikey-turnkey` sets
up from one input file. `versions.env` names the version of each part. Version 2 sets
up new servers only: it does not upgrade a server that version 1 set up.

## Where things are

| Path | What it holds |
|---|---|
| [`docs/guide.md`](docs/guide.md) | The guide; `make docs` writes its versions table from `versions.env` (`docs/versions-table.sh`), and builds `yubikey-db-guide.html` from it |
| [`docs/ROADMAP.md`](docs/ROADMAP.md) | What is next, what is not done yet, and what is done |
| [`docs/DECISIONS.md`](docs/DECISIONS.md) | The design decisions, with their dates |
| [`CHANGELOG.md`](CHANGELOG.md) | Every release; `## Unreleased` holds what is not released yet |
| `VERSION` | The version, in one place: every script reads it |
| `versions.env` | The version of each part (Ubuntu, Radiator, PostgreSQL, Patroni, etcd, FRR, the oldest Python, the linters), in one place: the code, the tests, the labs, the guide and the release notes read it |
| [`README.md`](README.md) | The first page, with a table of every file |

## Commands

| Task | Command |
|---|---|
| What every change runs: the scenarios in a container (2 for each processor at once, 4 to 16; `JOBS=N` to change), and shellcheck and lint beside them, about 15 seconds; it needs Docker | `make check` |
| Some scenarios only, in the container | `make test SCENARIOS="add verify"` |
| Lint only: ruff and ty on `yubikey-turnkey`, for `PYTHON` in `versions.env` (the oldest it supports) and Ubuntu's, through `uvx`; ruff also checks for type hints on each function, and for a docstring on each one not inside another function | `make lint` |
| Accept a deliberate change to a transcript | `tests/in-docker.sh --update NAME...`, then review every hunk of `git diff tests/expected` |
| The labs with real Radiator, all eleven at once, about 10 minutes | `make labs RADIATOR_PACKAGES=DIR`, or `LABS="turnkey turnkey2"` for some |
| Rebuild the HTML guide, with the versions table and the guide's `PG=` line from `versions.env` | `make docs` |
| VERSION's release notes, with the versions table after them | `make notes` |
| Build the package and the stamped `install.sh` into `dist/`, from a clean tree | `make deb` (it stops on changed or untracked files; `packaging/build-deb.sh dist` builds anyway) |
| List the targets | `make help` |

`make check` and `make test` run the scenarios in a container (`tests/in-docker.sh`):
Ubuntu with PostgreSQL from PostgreSQL's apt repository, at the versions in
`versions.env`. They need Docker, usable without `sudo`, and no local PostgreSQL. Run
directly, `tests/run-tests.sh` needs a local PostgreSQL of the version in
`versions.env` and a role with `CREATEDB` and `CREATEROLE` for its `pg_*` and
`migrate_*` scenarios; without one they are skipped (`pg_collation` also needs ICU).
The lint needs `uv`: `uvx` fetches the ruff and ty versions that `versions.env`
names. The labs need the licensed Radiator packages, which are not in this repository.

## Rules

- **Nothing real is committed:** no real YubiKey (AES key or private ID), database, user
  CSV, password, host name or address. `.gitignore` keeps databases, CSV files and a
  filled-in `yubikey-db-user.sh` out. Examples use made-up keys and the reserved
  documentation ranges.
- **The three sites are West, East1 and East2,** never their locations.
- **The version lives only in `VERSION`.** Test transcripts show `<VERSION>`.
- **The versions of the parts live only in `versions.env`,** as the version lives only
  in `VERSION`. The code, the tests and the labs read it, and `make docs` writes the
  guide's table and its `PG=` line from it. A new PostgreSQL or Patroni needs a change
  to `versions.env` only, and `make docs`. Elsewhere, write PostgreSQL, Patroni,
  Radiator or Ubuntu with no number, or point to the table. History stays as written.
- **Every change runs `make check`.** A change also runs the labs that its row in the
  guide's table names, and a release runs all eleven.
- **A change to `docs/guide.md` comes with a rebuilt `yubikey-db-guide.html`** in the
  same commit.
- **Don't edit a lab's scripts or the packaged files while a lab runs, in any session**
  (`yubikey-turnkey-setup.sh`, `yubikey-turnkey`, `README.md`, `CHANGELOG.md`,
  `yubikey-db-guide.html`): bash reads a script as it goes, and the labs package the
  working tree.
- **Radiator, Ubuntu and PostgreSQL stay at the versions in `versions.env`.** A change
  there is a decision for `docs/DECISIONS.md`, and runs all eleven labs. A change of
  `POSTGRESQL` is a new major version of radiator-yubikey (D-25): its `setup.sh` stops
  on servers set up with the old one, as 2.0.0 does on 1.x.
- **Commit and push only when the owner says "commit and push",** and release only on
  "release X.Y.Z". Commits use the GitHub noreply address. Never force-push or rewrite
  pushed history.

## Releasing

Feature commits are pushed first; the release is a commit of its own.

1. Set `VERSION`. In `CHANGELOG.md`, turn `## Unreleased` into `## X.Y.Z - DATE` with a
   short opening paragraph. In `versions.env`, set the tested lines `PATRONI`, `ETCD`
   and `FRR` to the versions that the release's run of all eleven labs installed: the
   test image that `make labs` built for it has the same ones
   (`docker run --rm --entrypoint dpkg-query yk-radiator-test:RADIATOR -W patroni etcd-server frr`,
   with the Radiator package's version as `RADIATOR`).
2. `make docs`, then `make check`. `make docs` also writes the versions table into
   `docs/guide.md`. The guide's version chip shows `VERSION` only after
   step 1. While `CHANGELOG.md` starts with `## Unreleased`, the chip reads
   "Unreleased, after X.Y.Z".
3. Commit the release, and run `make labs RADIATOR_PACKAGES=DIR LABS="package upgrade"`
   on it before tagging: both depend on `VERSION`.
4. Build the tarball from the tracked files, reproducibly, with `git status --short`
   empty (steps 4 and 5 read the working tree, not the commit): `mkdir -p dist`, then
   `git ls-files | grep -vE '^(\.github/|\.gitignore$)' | tar --create --file=- --files-from=- --sort=name --owner=0 --group=0 --numeric-owner --mode='u=rwX,go=rX' --mtime='DATE 00:00:00Z' --transform "s,^,radiator-yubikey-X.Y.Z/," | gzip -9n > dist/radiator-yubikey-X.Y.Z.tar.gz`.
5. `make deb`. It stops when `git status` shows changed or untracked files. It writes
   the package and a stamped `dist/install.sh`: attach that one, not the repository's.
   The package's file times are the CHANGELOG date, as the tarball's `--mtime`. Write a `.sha256` for each of the three files, in `dist/` so
   no folder is named: `(cd dist && for f in radiator-yubikey-X.Y.Z.tar.gz radiator-yubikey_X.Y.Z_all.deb install.sh; do sha256sum "$f" > "$f.sha256"; done)`.
6. `git tag -a vX.Y.Z -m "Release X.Y.Z"`, push `main` and the tag, then
   `gh release create vX.Y.Z` with the three files and their `.sha256` files,
   `--verify-tag --title X.Y.Z`, and the CHANGELOG section plus the previous release's
   Download block as the notes. Write the CHANGELOG section with `make notes`: it puts
   each paragraph and list item on one line, because GitHub shows each newline in
   release notes as a line break. It also adds a Versions heading and the versions table
   after the section. Keep the Download block's paragraphs on one line too.
   Link the guide in the notes by its tag URL
   (`.../blob/vX.Y.Z/docs/guide.md#anchor`): relative links don't work there.
7. Bump the guide's samples of radiator-yubikey's own version at the next release: the
   `install.sh --check` sample, `setup.sh --check`'s package line, `--status`'s
   `setup.sh` line, and the upgrade's `installing radiator-yubikey` line. Radiator's
   version in the `install.sh` and upgrade samples is an example: it needs no bump.
8. After the release, in a commit of its own, start the upgrade lab from the new tag:
   `OLD=` in `tests/radiator/upgrade.sh` and a `### Tests` line in CHANGELOG; the guide names no version there. Then run
   `make labs RADIATOR_PACKAGES=DIR LABS=upgrade`. While `OLD` is empty (until 2.0.0,
   the first of its major version, is released), `upgrade.sh` sets up this folder as
   `VERSION` and upgrades it to the same files as `VERSION.1`.
