#!/usr/bin/env bash
#
# versions-table.sh - Print the versions in versions.env as a Markdown table,
# with the columns Component, Version and From, and a line on what they mean.
# docs/build-guide.sh puts it in the guide, and make notes in the release
# notes. The labels and sources live here only; the versions in versions.env.
#
# Usage: docs/versions-table.sh

set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=versions.env
. "$root/versions.env"

# The linters (RUFF, TY) stay out: they matter only to those who change the
# code, and the Makefile names them.
printf '%s\n' \
    '| Component | Version | From |' \
    '|---|---|---|' \
    "| Ubuntu Server | $UBUNTU LTS | Canonical |" \
    "| Radiator | $RADIATOR | Radiator Software |" \
    "| PostgreSQL | $POSTGRESQL, its newest minor release | PostgreSQL's apt repository |" \
    "| Patroni, for three sites | $PATRONI | PostgreSQL's apt repository |" \
    "| etcd, for three sites | $ETCD | Ubuntu |" \
    "| FRR, for anycast | $FRR | Ubuntu |" \
    "| Python, for \`yubikey-turnkey\` | $PYTHON or later | Ubuntu, or any other source |" \
    '' \
    "apt installs the newest Patroni, etcd and FRR. The labs of this release ran with the versions shown."
