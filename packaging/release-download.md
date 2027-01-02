### Download

With 2.5.0 or later, `sudo /opt/radiator-yubikey/yubikey-update` downloads this release, checks its signature and installs it. For a turn-key setup, run `yubikey-update --cluster site.toml` on the admins' machine (see [Update from GitHub](https://github.com/robert-patrick-texas/radiator-yubikey/blob/v@VERSION@/docs/guide.md#update-from-github)).

By hand: `radiator-yubikey_@VERSION@_all.deb` is the package, and `install.sh` installs it with the packages that it and Radiator need. Download both into one directory, check them, and run `install.sh` there:

```bash
for f in radiator-yubikey_@VERSION@_all.deb install.sh SHA256SUMS SHA256SUMS.sig; do
    curl -fLO "https://github.com/robert-patrick-texas/radiator-yubikey/releases/download/v@VERSION@/$f"
done
curl -fLO https://raw.githubusercontent.com/robert-patrick-texas/radiator-yubikey/v@VERSION@/packaging/release-signers
ssh-keygen -Y verify -f release-signers -I radiator-yubikey-release -n radiator-yubikey-release -s SHA256SUMS.sig <SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
sudo bash install.sh
```

After upgrading, run `init` once on a server set up by hand: `sudo /opt/radiator-yubikey/yubikey-db.sh init` with SQLite (add `--owner radiator:radiator`), or `/opt/radiator-yubikey/yubikey-db.sh -b pg init` as an admin, on the primary. On a turn-key setup, `setup.sh` does it. Version 2 sets up new servers only. With PostgreSQL, it needs PostgreSQL 19 or later: a server that 1.x set up with PostgreSQL 18 stays on 1.x until you move it (see [Upgrade a turn-key setup](https://github.com/robert-patrick-texas/radiator-yubikey/blob/v@VERSION@/docs/guide.md#upgrade-a-turn-key-setup)).

`radiator-yubikey-@VERSION@.tar.gz` unpacks to `radiator-yubikey-@VERSION@/` with the scripts, the guide (Markdown and HTML), the example files, the packaging and the tests. `SHA256SUMS` has its line too.

The guide is also at <https://robert-patrick-texas.github.io/radiator-yubikey/>. Radiator itself is not included; it comes from Radiator Software.
