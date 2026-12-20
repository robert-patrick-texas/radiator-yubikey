#!/usr/bin/env bash
#
# build-guide.sh - Build yubikey-db-guide.html, the single-file HTML version
# of docs/guide.md, with pandoc and docs/guide-template.html.
#
# Usage: docs/build-guide.sh
#
# docs/guide.md is the source: edit it, then run this and commit both files.
# Needs pandoc 3 (Ubuntu: sudo apt install pandoc).

set -euo pipefail

docs=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname -- "$docs")
command -v pandoc >/dev/null || { echo "build-guide.sh: pandoc not found (sudo apt install pandoc)" >&2; exit 1; }

title=$(sed -n '1s/^# //p' "$docs/guide.md")
version=$(cat -- "$root/VERSION")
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
          -o "$root/yubikey-db-guide.html"
echo "Wrote $root/yubikey-db-guide.html"
