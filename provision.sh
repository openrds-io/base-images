#!/usr/bin/env bash
# Runs as root inside the builder container (build.sh pushes it, with files/, pins.env and the sources, to /tmp/build).
# Usage: provision.sh <stage>...   stages: base clients pgcache wheels finish, or all. Each stage can be re-run.
# Env: ARCH (arm64|amd64), VERSION.
set -euo pipefail
B=/tmp/build
ARCH=${ARCH:?}; VERSION=${VERSION:?}
# The fingerprint Zabbly publishes for pkgs.zabbly.com/key.asc (expires 2030-08-17); as api's dev/linux/setup-root.sh.
ZABBLY_KEY_FPR=4EFC590696CB15B87C73A3AD82CC8797C838DCFD
INCUS_REPO=https://pkgs.zabbly.com/incus/lts-7.0
ZFS_REPO=https://pkgs.zabbly.com/kernel/stable
export DEBIAN_FRONTEND=noninteractive
log() { echo "== provision: $*"; }
apt_install() { apt-get install -y -q --no-install-recommends "$@"; }

# fetch <name> <dest>: download pins.env's URL_<name>_<ARCH> and check it against SHA256_<name>_<ARCH>.
# An empty pin prints "PIN SHA256_<name>_<ARCH>=<sha>" for build.sh to record.
fetch() {
  local name=$1 dest=$2 url sha want var
  # shellcheck disable=SC1091
  . "$B/pins.env"
  var="URL_${name}_${ARCH}"; url=${!var:?no $var in pins.env}
  var="SHA256_${name}_${ARCH}"; want=${!var:-}
  curl -fsSL --retry 3 -o "$dest" "$url"
  sha=$(sha256sum "$dest" | awk '{print $1}')
  if [ -z "$want" ]; then
    echo "PIN $var=$sha"
  elif [ "$sha" != "$want" ]; then
    echo "sha256 of $url is $sha, pins.env says $want: refusing it" >&2; exit 1
  fi
}

stage_base() {
  log base
  cloud-init status --wait >/dev/null 2>&1 || true
  # No service starts while packages install: this is an image, not a running host.
  printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d; chmod +x /usr/sbin/policy-rc.d
  apt-get update -q
  apt_install ca-certificates curl gnupg
  local key; key=$(mktemp)
  curl -fsSL https://pkgs.zabbly.com/key.asc -o "$key"
  local fpr; fpr=$(gpg --show-keys --with-colons "$key" | awk -F: '$1 == "fpr" { print $10; exit }')
  [ "$fpr" = "$ZABBLY_KEY_FPR" ] || { echo "Zabbly key fingerprint is '$fpr', expected '$ZABBLY_KEY_FPR'" >&2; exit 1; }
  install -d -m 0755 /etc/apt/keyrings
  install -m 0644 "$key" /etc/apt/keyrings/zabbly.asc; rm -f "$key"
  cat > /etc/apt/sources.list.d/zabbly-incus.sources <<SRC
Enabled: yes
Types: deb
URIs: $INCUS_REPO
Suites: trixie
Components: main
Architectures: $ARCH
Signed-By: /etc/apt/keyrings/zabbly.asc
SRC
  cat > /etc/apt/sources.list.d/zabbly-zfs.sources <<SRC
Enabled: yes
Types: deb
URIs: $ZFS_REPO
Suites: trixie
Components: zfs
Architectures: $ARCH
Signed-By: /etc/apt/keyrings/zabbly.asc
SRC
  apt-get update -q
  # Zabbly's ZFS or nothing: no falling back to Debian's. Zabbly calls it openzfs-zfsutils (it provides and
  # replaces zfsutils-linux), so it is installed first: Incus's zfsutils-linux dependency can't then pull Debian's.
  apt-cache madison openzfs-zfsutils | grep -q pkgs.zabbly.com \
    || { echo "Zabbly has no openzfs-zfsutils for trixie/$ARCH; not falling back to Debian's" >&2; exit 1; }
  apt_install openzfs-zfsutils
  apt_install incus openjdk-21-jdk-headless
  ! dpkg -s zfsutils-linux >/dev/null 2>&1 || { echo "Debian's zfsutils-linux got installed" >&2; exit 1; }
  # A database or compute container runs neither an Incus daemon nor ZFS services; openrds-setup enables them on
  # a host. The preset keeps them off through the image's first boot, which re-applies presets.
  install -D -m 0644 "$B/files/openrds.preset" /etc/systemd/system-preset/10-openrds.preset
  local units
  units=$(systemctl list-unit-files --no-legend --plain 'incus*' 'zfs*' 2>/dev/null | awk '$2 != "static" && $2 != "masked" {print $1}')
  # shellcheck disable=SC2086
  [ -z "$units" ] || systemctl disable $units
}

stage_clients() {
  log clients
  apt_install postgresql-common unzip bzip2 libaio1t64 mariadb-client
  /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y
  apt_install postgresql-client-19
  # Oracle Instant Client: basic and sqlplus unpack into the same instantclient_<v> directory.
  local tmp; tmp=$(mktemp -d)
  fetch oracle_basic "$tmp/basic.zip"
  fetch oracle_sqlplus "$tmp/sqlplus.zip"
  unzip -q -o "$tmp/basic.zip" -d "$tmp/ic"; unzip -q -o "$tmp/sqlplus.zip" -d "$tmp/ic"
  rm -rf /opt/oracle/instantclient; install -d /opt/oracle
  mv "$tmp"/ic/instantclient_* /opt/oracle/instantclient
  echo /opt/oracle/instantclient > /etc/ld.so.conf.d/openrds-oracle.conf
  # Instant Client asks for libaio.so.1; Debian 13 ships it as libaio.so.1t64.
  local libdir; libdir=/usr/lib/$(uname -m)-linux-gnu
  [ -e "$libdir/libaio.so.1" ] || ln -s libaio.so.1t64 "$libdir/libaio.so.1"
  ldconfig
  # go-sqlcmd: one binary, for both architectures.
  fetch sqlcmd "$tmp/sqlcmd.tar.bz2"
  install -d /opt/sqlcmd/bin
  tar -xjf "$tmp/sqlcmd.tar.bz2" -C /opt/sqlcmd/bin sqlcmd
  rm -rf "$tmp"
  install -m 0644 "$B/files/openrds-clients.sh" /etc/profile.d/openrds-clients.sh
}

stage_pgcache() {
  log pgcache
  apt-get clean
  # PostgreSQL 17-19 and Debian 13's own MariaDB 11.8 server, which openrds-api's agents install offline in a database's
  # system container
  apt-get install -y -q --download-only postgresql-17 postgresql-18 postgresql-19 postgresql-common ssl-cert logrotate \
    mariadb-server
  rm -rf /var/cache/openrds/apt; install -d /var/cache/openrds/apt
  mv /var/cache/apt/archives/*.deb /var/cache/openrds/apt/
  apt_install apt-utils
  (cd /var/cache/openrds/apt && apt-ftparchive packages . > Packages && gzip -kf Packages)
  install -m 0644 "$B/files/openrds-local.sources" /etc/apt/sources.list.d/openrds-local.sources
}

stage_wheels() {
  log wheels
  apt_install python3-venv python3-pip
  local v=/tmp/wheelvenv
  rm -rf "$v"; python3 -m venv "$v"
  "$v/bin/pip" install -q --upgrade pip
  rm -rf /var/cache/openrds/wheels; install -d /var/cache/openrds/wheels
  grep -v '^-e ' "$B/src/ui-requirements.txt" > "$B/src/ui-req.txt"
  "$v/bin/pip" wheel -q -w /var/cache/openrds/wheels "$B/src/api" "$B/src/cli" -r "$B/src/ui-req.txt" \
    gunicorn 'psycopg[binary]' pip setuptools wheel
  rm -rf "$v"
  install -m 0644 "$B/files/pip.conf" /etc/pip.conf
}

stage_finish() {
  log finish
  install -m 0755 "$B/files/openrds-image-trim" /usr/local/sbin/openrds-image-trim
  {
    echo "version=$VERSION"
    echo "arch=$ARCH"
    echo "built=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    dpkg-query -W -f 'pkg.${Package}=${Version}\n' incus openzfs-zfsutils openjdk-21-jdk-headless \
      postgresql-client-19 mariadb-client 2>/dev/null
    echo "oracle-instantclient=$(/opt/oracle/instantclient/sqlplus -V 2>/dev/null | grep -o 'Release [0-9.]*' | head -1)"
    echo "sqlcmd=$(/opt/sqlcmd/bin/sqlcmd --version 2>/dev/null | head -1)"
    echo "apt-cache=$(find /var/cache/openrds/apt -name '*.deb' -printf '%f\n' 2>/dev/null | sort | tr '\n' ' ')"
    echo "wheels=$(find /var/cache/openrds/wheels -name '*.whl' -printf '%f\n' 2>/dev/null | sort | tr '\n' ' ')"
  } > /etc/openrds-base-image
  rm -f /usr/sbin/policy-rc.d
  apt-get clean
  rm -rf /var/lib/apt/lists/*
  cloud-init clean --logs --machine-id
  rm -rf "$B"
}

[ $# -gt 0 ] || { echo "usage: $0 {base|clients|pgcache|wheels|finish|all}..." >&2; exit 2; }
for s in "$@"; do
  case $s in
    all) stage_base; stage_clients; stage_pgcache; stage_wheels; stage_finish ;;
    base|clients|pgcache|wheels|finish) "stage_$s" ;;
    *) echo "unknown stage: $s" >&2; exit 2 ;;
  esac
done
