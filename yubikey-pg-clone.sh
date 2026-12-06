#!/usr/bin/env bash
#
# yubikey-pg-clone.sh - Make this server's PostgreSQL a new standby: Patroni
#                       runs it as its pg_clonecluster replica method.
#
# Usage (Patroni gives the options):
#   yubikey-pg-clone.sh --scope=18-main --datadir=DIR --connstring=CONNSTR
#   The scope names the Debian cluster, as VERSION-CLUSTER or VERSION/CLUSTER.
#   Other options (Patroni's --role=replica) are ignored.
#
# What it does, as postgres:
#   1. Drops the cluster if it is there (pg_dropcluster).
#   2. Makes an empty cluster with Debian's pg_createcluster, so that
#      /etc/postgresql/VERSION/CLUSTER holds its files, then removes its data.
#   3. Copies the primary's data with pg_basebackup, with --checkpoint=fast.
#
# Why not Debian's script: this is a copy of pg_clonecluster_patroni from
# Debian's patroni package (4.1.0-2), with one change. Patroni gives that
# script no way to pass options to pg_basebackup. Without --checkpoint=fast,
# the copy starts only after a checkpoint on the primary, which PostgreSQL
# spreads over up to 90% of checkpoint_timeout (4.5 minutes by default).
# With it, the checkpoint runs at full speed and the copy starts at once.
#
# The script it copies: Copyright (c) 2017 Michael Banck, under the MIT
# License, the same terms as this project's LICENSE.

set -euo pipefail

die() { printf 'yubikey-pg-clone.sh: error: %s\n' "$*" >&2; exit 1; }

scope='' datadir='' connstring=''
for arg in "$@"; do
    case $arg in
        --scope=*) scope=${arg#*=} ;;
        --datadir=*) datadir=${arg#*=} ;;
        --connstring=*) connstring=${arg#*=} ;;
        *) ;;
    esac
done
[[ -n $scope && -n $datadir && -n $connstring ]] ||
    die "needs --scope, --datadir and --connstring (Patroni gives them)"

# The scope is VERSION-CLUSTER or VERSION/CLUSTER.
if [[ $scope == *-* ]]; then
    version=${scope%%-*} cluster=${scope##*-}
else
    version=${scope%%/*} cluster=${scope##*/}
fi

if [[ -f /etc/postgresql/$version/$cluster/postgresql.conf ]]; then
    pg_dropcluster "$version" "$cluster"
    rm -f -- "/etc/postgresql/$version/$cluster/postgresql.base.conf"
fi

pg_createcluster --start-conf=manual --datadir="$datadir" "$version" "$cluster" >/dev/null
rm -rf -- "${datadir:?}"
exec "/usr/lib/postgresql/$version/bin/pg_basebackup" --pgdata "$datadir" -X stream \
    --checkpoint=fast --dbname="$connstring"
