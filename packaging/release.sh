#!/usr/bin/env bash
#
# release.sh - Build, sign, tag and publish the release that VERSION names.
#
# Usage: packaging/release.sh [--dry-run]
#   A person runs it, in a terminal of their own, on the release commit:
#   ssh-keygen asks there for the passphrase of the release key. AGENTS.md,
#   "Releasing", has the steps before it and after it.
#
#   1. Checks: a clean tree on main, with all that GitHub has; no such tag yet;
#      a dated section for VERSION at the top of CHANGELOG.md; a key in
#      packaging/release-signers, and the private one on this machine.
#   2. Builds in dist/ the source tarball, the package and its install.sh.
#   3. Writes dist/SHA256SUMS, signs it, and checks the signature against
#      packaging/release-signers, as yubikey-update does on a server.
#   4. Tags the commit, pushes main and the tag, and makes the GitHub release
#      with the notes: the CHANGELOG section, the versions table and
#      packaging/release-download.md.
#   5. Downloads the release, and checks it again.
#
#   --dry-run   All but 4 and 5, in a temporary folder, with a throwaway key:
#               it publishes nothing and needs no key
#   It says what it does before each step, and every 5 s while one runs.
#
# The release key is at ~/.config/radiator-yubikey-release/release_ed25519, or
# where RADIATOR_YUBIKEY_RELEASE_KEY says. This script gives its path to
# ssh-keygen, and never reads it.
#
# Needs git, gh (logged in), ssh-keygen, and what build-deb.sh needs.

set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname -- "$here")
die() { printf 'release.sh: error: %s\n' "$*" >&2; exit 1; }
ok()  { printf '  ok    %s\n' "$*"; }
# run WHAT COMMAND...: say WHAT, run COMMAND with its output shown, and say
# every 5 s that it still runs: no step is silent for long.
run() {
    local what=$1 start=$SECONDS ticker rc=0
    shift
    printf '  ..    %s\n' "$what"
    (while sleep 5 >/dev/null; do printf '  ..    %s: %d s so far\n' "$what" $((SECONDS - start)); done) &
    ticker=$!
    "$@" || rc=$?
    kill "$ticker" 2>/dev/null || true
    wait "$ticker" 2>/dev/null || true
    return "$rc"
}

SIGNER=radiator-yubikey-release
REPO=robert-patrick-texas/radiator-yubikey
signers=$here/release-signers
key=${RADIATOR_YUBIKEY_RELEASE_KEY:-$HOME/.config/radiator-yubikey-release/release_ed25519}
dry=0
case ${1-} in
    '')        ;;
    --dry-run) dry=1 ;;
    *)         echo "usage: packaging/release.sh [--dry-run]" >&2; exit 2 ;;
esac

cd "$root"
version=$(cat VERSION) tag=v$(cat VERSION)
tmp=$(mktemp -d /tmp/yk-release.XXXXXX)
trap 'rm -rf "/tmp/yk-release.${tmp#/tmp/yk-release.}"' EXIT

echo "== Release $version"
[[ -z $(git status --porcelain) ]] || die "changed or untracked files: see git status"
heading=$(grep -m1 '^## ' CHANGELOG.md)
[[ $heading =~ ^"## $version - "([0-9]{4}-[0-9]{2}-[0-9]{2})$ ]] || die "CHANGELOG.md starts with '$heading', not '## $version - DATE'"
day=${BASH_REMATCH[1]}
if ((dry)); then
    out=$tmp/dist signers=$tmp/release-signers key=$tmp/key
    mkdir "$out"
    ssh-keygen -q -t ed25519 -N '' -C throwaway -f "$key"
    printf '%s namespaces="%s" %s\n' "$SIGNER" "$SIGNER" "$(cut -d' ' -f1,2 "$key.pub")" >"$signers"
    ok "a rehearsal: a throwaway key, and nothing is published"
else
    out=$root/dist
    mkdir -p "$out"
    [[ -t 0 ]] || die "run it in your own terminal: ssh-keygen asks there for the key's passphrase"
    [[ $(git symbolic-ref --short HEAD) == main ]] || die "not on main"
    run "asking GitHub for main" git fetch origin || die "cannot reach GitHub"
    git merge-base --is-ancestor origin/main HEAD || die "GitHub's main has commits that this one lacks"
    [[ -z $(git tag -l "$tag") && -z $(git ls-remote --tags origin "$tag") ]] || die "the tag $tag is there already"
    grep -q '^[^#[:space:]]' "$signers" || die "packaging/release-signers lists no key (AGENTS.md, \"The release key\")"
    [[ -f $key ]] || die "no release key at $key (AGENTS.md, \"The release key\")"
    run "asking GitHub who is logged in" gh auth status >/dev/null 2>&1 || die "gh is not logged in"
fi
ok "the tree, the version and the key"

tarball=radiator-yubikey-$version.tar.gz deb=radiator-yubikey_${version}_all.deb
make_tarball() {
    git ls-files | grep -vE '^(\.github/|\.gitignore$)' \
        | tar --create --file=- --files-from=- --sort=name --owner=0 --group=0 --numeric-owner --mode='u=rwX,go=rX' \
              --mtime="$day 00:00:00Z" --transform "s,^,radiator-yubikey-$version/," | gzip -9n >"$out/$tarball"
}
run "building $tarball" make_tarball
run "building $deb and install.sh" "$here/build-deb.sh" "$out"
ok "built:"
(cd "$out" && stat -c '          %s bytes  %n' "$tarball" "$deb" install.sh)

# signed DIR: whether the files in DIR are the ones that were signed.
signed() {
    ssh-keygen -Y verify -f "$signers" -I "$SIGNER" -n "$SIGNER" -s "$1/SHA256SUMS.sig" <"$1/SHA256SUMS" >/dev/null 2>&1 \
        && (cd "$1" && sha256sum --quiet --strict -c SHA256SUMS)
}
(cd "$out" && sha256sum "$deb" "$tarball" install.sh | tee SHA256SUMS | sed 's/^/          /' && rm -f SHA256SUMS.sig)
echo "  ..    signing SHA256SUMS: ssh-keygen asks for the release key's passphrase"
ssh-keygen -Y sign -f "$key" -n "$SIGNER" "$out/SHA256SUMS" || die "not signed: nothing published"
signed "$out" || { rm -f "$out/SHA256SUMS.sig"; die "packaging/release-signers doesn't take the signature: nothing published"; }
ok "SHA256SUMS: signed, and checked as a server does"

{
    awk -v version="$version" -f "$here/release-notes.awk" CHANGELOG.md
    printf '\n### Versions\n\n'
    docs/versions-table.sh
    echo
    cat "$here/release-download.md"
} | sed -e "s/@VERSION@/$version/g" -e "s|](docs/|](https://github.com/$REPO/blob/$tag/docs/|g" >"$tmp/notes.md"
ok "the notes: $(wc -l <"$tmp/notes.md") lines"

if ((dry)); then
    echo
    echo "Not done: the tag $tag, the push and the GitHub release. The notes:"
    echo
    cat "$tmp/notes.md"
    exit 0
fi
git tag -a "$tag" -m "Release $version"
ok "tagged: $tag"
run "pushing main and $tag to GitHub" git push --progress origin main "$tag"
run "making the GitHub release, with its 5 files" gh release create "$tag" -R "$REPO" --verify-tag --title "$version" --notes-file "$tmp/notes.md" \
    "$out/$deb" "$out/$tarball" "$out/install.sh" "$out/SHA256SUMS" "$out/SHA256SUMS.sig"
ok "published"
mkdir "$tmp/back"
run "downloading it again, to check it" gh release download "$tag" -R "$REPO" -D "$tmp/back"
signed "$tmp/back" || die "what GitHub gives back doesn't pass the check: look at the release"
ok "downloaded again: the signature and the checksums are right"
echo
echo "$version is released: https://github.com/$REPO/releases/tag/$tag"
