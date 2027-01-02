# The machine for the scenarios of make check and make test: Ubuntu with
# PostgreSQL from PostgreSQL's apt repository, at the versions in
# versions.env, and the tools tests/run-tests.sh needs. tests/in-docker.sh
# builds it and runs the scenarios in it.
ARG UBUNTU
FROM ubuntu:${UBUNTU}
ARG POSTGRESQL
# The week, such as 2026-W51: in a new one, Docker builds the layer below
# again, with the newest packages.
ARG WEEK
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 PG=${POSTGRESQL}
RUN apt-get update \
 && apt-get install -y --no-install-recommends postgresql-common ca-certificates \
 && /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y \
 && apt-get install -y --no-install-recommends postgresql-${POSTGRESQL} \
      sqlite3 openssl libcrypt-rijndael-perl python3 openssh-client \
 && rm -rf /var/lib/apt/lists/* \
 && (userdel -r ubuntu 2>/dev/null || true) \
 && pg_ctlcluster ${POSTGRESQL} main start \
 && runuser -u postgres -- createuser --createdb --createrole tester \
 && pg_ctlcluster ${POSTGRESQL} main stop \
 && printf '%s\n' 'fsync = off' 'synchronous_commit = off' 'full_page_writes = off' \
      >/etc/postgresql/${POSTGRESQL}/main/conf.d/test.conf
# The test cluster skips fsync: a crash of this throwaway container loses
# nothing that matters, and the scenarios run faster. PostgreSQL starts with
# pg_ctl -w, which returns as soon as it accepts connections.
# The scenarios run as tester, with the caller's user ID, so that the files
# --update writes are the caller's. The role tester is PostgreSQL's default
# for that user, over the default socket, as on a server.
ENTRYPOINT ["sh", "-c", "useradd -m -o -u \"$HOST_UID\" tester && runuser -u postgres -- /usr/lib/postgresql/$PG/bin/pg_ctl -D /var/lib/postgresql/$PG/main -o \"-c config_file=/etc/postgresql/$PG/main/postgresql.conf\" -l /var/log/postgresql/postgresql-$PG-main.log -w -s start && exec runuser -u tester -- \"$@\"", "check"]
