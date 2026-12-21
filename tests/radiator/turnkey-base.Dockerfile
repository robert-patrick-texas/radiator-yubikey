# The servers of the turn-key labs (turnkey-lib.sh's BASE): a fresh Ubuntu
# server with systemd, and in apt's cache the packages that setup.sh and
# install.sh install. apt-get takes them from the cache, not from the
# Internet. The image has no package lists and no PostgreSQL repository:
# setup.sh still runs apt-get update and adds the repository, as on a real
# server. turnkey-lib.sh's base_build builds it from a folder with
# Radiator's packages, and gives the versions and the packages.
ARG UBUNTU

FROM ubuntu:${UBUNTU} AS server
ENV DEBIAN_FRONTEND=noninteractive
# Ubuntu's container images have a policy-rc.d that stops package scripts
# from starting, stopping and restarting services, and a docker-clean that
# empties apt's cache after each apt-get. Servers have neither. Without
# policy-rc.d, apt-get starts what it installs, and an upgrade restarts the
# units that run, as on a server.
RUN apt-get update \
 && apt-get install -y --no-install-recommends systemd systemd-sysv dbus iproute2 \
 && rm -rf /var/lib/apt/lists/* \
 && rm -f /usr/sbin/policy-rc.d /etc/apt/apt.conf.d/docker-clean

# The packages, downloaded on such a server as setup.sh installs them:
# PACKAGES (setup.sh's and install.sh's lists), Radiator's packages, and
# unattended-upgrades and needrestart, which upgrade.sh installs.
FROM server AS debs
ARG PACKAGES
# The week, such as 2026-W51: in a new one, Docker downloads the newest
# packages again.
ARG WEEK
COPY radiator_*_all.deb radiator-radius-utilxs_*.deb /tmp/radiator/
RUN apt-get update \
 && apt-get install -y postgresql-common ca-certificates \
 && /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y \
 && apt-get install -y --download-only ${PACKAGES} /tmp/radiator/*.deb unattended-upgrades needrestart

FROM server
COPY --from=debs /var/cache/apt/archives/*.deb /var/cache/apt/archives/
