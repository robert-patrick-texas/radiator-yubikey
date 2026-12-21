#!/usr/bin/env bash
#
# in-docker.sh - Run tests/run-tests.sh in a container: Ubuntu with PostgreSQL
# from PostgreSQL's apt repository, at the versions in versions.env
# (tests/check/Dockerfile). make check and make test use it, so the pg
# scenarios need no PostgreSQL on this host.
#
# Usage: tests/in-docker.sh [run-tests.sh's arguments]
#   JOBS=N goes to run-tests.sh. Needs Docker, usable without sudo.
#
# Each run builds the image with a tag of its own beside the shared one, runs
# that tag, and then removes it: the shared tag stays as the next build's
# cache.

set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=versions.env
. "$root/versions.env"
image=yk-check:$POSTGRESQL
tag=$image-run$$
docker build -q -t "$image" -t "$tag" --build-arg UBUNTU="$UBUNTU" \
    --build-arg POSTGRESQL="$POSTGRESQL" --build-arg WEEK="$(date +%G-W%V)" \
    "$root/tests/check" >/dev/null
trap 'docker rmi "$tag" >/dev/null 2>&1 || true' EXIT
docker run --rm --network none -v "$root:/src" -w /src -e HOST_UID="$(id -u)" \
    ${JOBS:+-e JOBS="$JOBS"} "$tag" tests/run-tests.sh "$@"
