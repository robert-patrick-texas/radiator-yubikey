# Ubuntu with Radiator, the Perl modules its YubiKey support needs, SQLite,
# PostgreSQL and Patroni (from PostgreSQL's apt repository, as setup.sh
# installs them), etcd and FRR for the three-site test, and debhelper and
# lintian to build and check the radiator-yubikey package. Built by
# tests/radiator/run.sh, which copies the Radiator packages next to this file
# and gives the versions of Ubuntu and PostgreSQL from versions.env.
ARG UBUNTU
FROM ubuntu:${UBUNTU}
ARG POSTGRESQL
ENV DEBIAN_FRONTEND=noninteractive
COPY *.deb /tmp/radiator/
# The week, such as 2026-W51, from run.sh: in a new one, Docker builds the
# layer below again, with the packages a new server gets.
ARG WEEK
RUN apt-get update \
 && apt-get install -y --no-install-recommends postgresql-common ca-certificates \
 && /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y \
 && apt-get install -y --no-install-recommends /tmp/radiator/*.deb \
      libauth-yubikey-decrypter-perl libcrypt-rijndael-perl libcache-fastmmap-perl \
      libdbd-sqlite3-perl libdbd-pg-perl \
      sqlite3 postgresql-${POSTGRESQL} postgresql-client-${POSTGRESQL} openssl openssh-client procps sudo \
      patroni python3-etcd etcd-server etcd-client iproute2 curl frr debhelper lintian \
 && rm -rf /var/lib/apt/lists/* /tmp/radiator
