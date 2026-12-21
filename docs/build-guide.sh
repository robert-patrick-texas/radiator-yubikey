#!/usr/bin/env bash
#
# build-guide.sh - Build yubikey-db-guide.html, the single-file HTML version
# of docs/guide.md, with pandoc and docs/guide-template.html. First it writes
# the versions from versions.env into docs/guide.md: the table between
# <!-- versions --> and <!-- /versions --> (docs/versions-table.sh), and the
# PostgreSQL major version in the line PG=N.
#
# Usage: docs/build-guide.sh
#
# docs/guide.md is the source: edit it, then run this and commit both files.
# Needs pandoc 3 (Ubuntu: sudo apt install pandoc).

set -euo pipefail

docs=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname -- "$docs")
command -v pandoc >/dev/null || { echo "build-guide.sh: pandoc not found (sudo apt install pandoc)" >&2; exit 1; }

# The versions, from versions.env. A new version then needs only versions.env
# and this script, not an edit of the guide.
# Both are read first, so that a missing or broken versions.env stops the script
# before it writes the guide.
table=$("$docs/versions-table.sh")
pg=$(sed -n 's/^POSTGRESQL=//p' "$root/versions.env")
[[ $pg =~ ^[0-9]+$ ]] || { echo "build-guide.sh: versions.env has no POSTGRESQL=N line" >&2; exit 1; }
guide=$(VERSIONS=$table PG=$pg awk '
    /^<!-- versions -->$/ { print; print ENVIRON["VERSIONS"]; skip = 1; n++; next }
    /^<!-- \/versions -->$/ { skip = 0 }
    skip { next }
    /^PG=[0-9]+( |$)/ { sub(/^PG=[0-9]+/, "PG=" ENVIRON["PG"]); p++ }
    { print }
    END { exit !(n == 1 && !skip && p == 1) }' "$docs/guide.md") ||
    { echo "build-guide.sh: docs/guide.md needs one <!-- versions --> line, one <!-- /versions --> after it, and one PG=N line" >&2; exit 1; }
if [[ $guide != "$(cat -- "$docs/guide.md")" ]]; then
    printf '%s\n' "$guide" >"$docs/guide.md"
    echo "Wrote the versions into $docs/guide.md"
fi

title=$(sed -n '1s/^# //p' "$docs/guide.md")
version=$(cat -- "$root/VERSION")
# The chips name the versions of Radiator, Ubuntu and PostgreSQL in versions.env.
# shellcheck source=versions.env
. "$root/versions.env"
# The version chip. While CHANGELOG.md starts with "## Unreleased", the guide
# may describe changes made after VERSION: say so.
chip="Scripts version $version"
if [[ $(sed -n '/^## /{p;q}' "$root/CHANGELOG.md") == '## Unreleased' ]]; then chip="Unreleased, after $version"; fi
description="How to set up offline YubiKey OTP logins on Radiator RADIUS with SQLite or PostgreSQL on Linux, and add, verify and maintain accounts with yubikey-db.sh."

# No code colors. Pandoc 3.8 and later call --no-highlight deprecated, and
# older pandoc refuses the new option: use the one this pandoc takes.
highlight=--no-highlight
if pandoc --syntax-highlighting=none </dev/null >/dev/null 2>&1; then highlight=--syntax-highlighting=none; fi

# Leave out the title line (the template shows it) and the Markdown contents
# list (the template has its own).
sed -e '1d' -e '/^<!-- toc -->$/,/^<!-- \/toc -->$/d' "$docs/guide.md" \
    | pandoc -f gfm -t html5 --standalone --template "$docs/guide-template.html" \
          --section-divs "$highlight" --toc --toc-depth=2 \
          --metadata title="$title" --metadata description="$description" --metadata chip="$chip" \
          --metadata radiator="$RADIATOR" --metadata ubuntu="$UBUNTU" --metadata postgresql="$POSTGRESQL" \
          -o "$root/yubikey-db-guide.html"
echo "Wrote $root/yubikey-db-guide.html"
