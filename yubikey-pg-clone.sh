#!/usr/bin/env bash
#
# yubikey-pg-clone.sh - Make this server's PostgreSQL a new standby: Patroni
#                       runs it as its pg_clonecluster replica method.
#
# Usage (Patroni gives the options):
#   yubikey-pg-clone.sh --datadir=DIR --connstring=CONNSTR
#   DIR names the Debian cluster: /var/lib/postgresql/VERSION/CLUSTER.
#   Other options (Patroni's --scope and --role) are ignored.
#
# What it does, as postgres:
#   1. Drops the cluster if it is there (pg_dropcluster).
#   2. Makes an empty cluster with Debian's pg_createcluster, so that
#      /etc/postgresql/VERSION/CLUSTER holds its files, then removes its data.
#   3. Copies the primary's data with pg_basebackup, with --checkpoint=fast.
#
# Why not Debian's script: this is a copy of pg_clonecluster_patroni from
# Debian's patroni package (4.1.0-2), with two changes. Patroni gives that
# script no way to pass options to pg_basebackup. Without --checkpoint=fast,
# the copy starts only after a checkpoint on the primary, which PostgreSQL
# spreads over up to 90% of checkpoint_timeout (4.5 minutes by default).
# With it, the checkpoint runs at full speed and the copy starts at once.
# And Debian's script takes the version and the cluster from the scope;
# this one takes them from the data folder, so the scope can be any name.
#
# The script it copies: Copyright (c) 2017 Michael Banck, under the MIT
# License, the same terms as this project's LICENSE.

set -euo pipefail

die() { printf 'yubikey-pg-clone.sh: error: %s\n' "$*" >&2; exit 1; }

datadir='' connstring=''
for arg in "$@"; do
    case $arg in
        --datadir=*) datadir=${arg#*=} ;;
        --connstring=*) connstring=${arg#*=} ;;
        *) ;;
    esac
done
[[ -n $datadir && -n $connstring ]] ||
    die "needs --datadir and --connstring (Patroni gives them)"
[[ $datadir =~ ^/var/lib/postgresql/([0-9]+)/([A-Za-z0-9_][A-Za-z0-9_.-]*)$ ]] ||
    die "--datadir must be /var/lib/postgresql/VERSION/CLUSTER, as Debian's, not $datadir"
version=${BASH_REMATCH[1]} cluster=${BASH_REMATCH[2]}

if [[ -f /etc/postgresql/$version/$cluster/postgresql.conf ]]; then
    pg_dropcluster "$version" "$cluster"
    rm -f -- "/etc/postgresql/${version:?}/${cluster:?}/postgresql.base.conf"
fi

pg_createcluster --start-conf=manual --datadir="$datadir" "$version" "$cluster" >/dev/null
rm -rf -- "/var/lib/postgresql/${version:?}/${cluster:?}"
exec "/usr/lib/postgresql/$version/bin/pg_basebackup" --pgdata "$datadir" -X stream \
    --checkpoint=fast --dbname="$connstring"
