#!/usr/bin/env bash
# The image's test suite. build.sh runs it as root in a fresh container made from the built image, with
# BUILDER_MACHINE_ID, ARCH and VERSION set. Networking is cut first: every install below has to work offline.
# Prints "ok <check>" or "FAIL <check>" per check and exits non-zero if any check failed.
set -uo pipefail
ARCH=${ARCH:?}; VERSION=${VERSION:?}; BUILDER_MACHINE_ID=${BUILDER_MACHINE_ID:-}
fails=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1${2:+: $2}"; fails=$((fails + 1)); }
check() { # check <name> <command...>
  local name=$1; shift
  local out
  if out=$("$@" 2>&1); then pass "$name"; else fail "$name" "$(echo "$out" | tail -3 | tr '\n' ' ')"; fi
}
# shellcheck disable=SC2317  # called through check()
login() { su - debian -c "$1"; }   # the cloud-init default user's login shell: profile.d applies

cloud-init status --wait >/dev/null 2>&1 || true
id debian >/dev/null 2>&1 || fail "cloud-init created the debian user"

# Cut the network, and prove it is cut.
ip link set eth0 down 2>/dev/null || true
if curl -fsS -m 5 -o /dev/null https://deb.debian.org/ 2>/dev/null; then fail "network is cut"; else pass "network is cut"; fi

# Clients and tools, found through a login shell's PATH.
check "psql --version"      login 'psql --version'
check "pg_dump --version"   login 'pg_dump --version'
check "sqlplus -V"          login 'sqlplus -V'
check "mariadb --version"   login 'mariadb --version'
check "sqlcmd --version"    login 'sqlcmd --version'
check "incus --version"     login 'incus --version'
check "zfs version (userspace)" login 'zfs version 2>&1 | grep -q "^zfs-2"'
check "java -version"       login 'java -version'
check "zfs userspace from Zabbly" sh -c 'dpkg -s openzfs-zfsutils >/dev/null && ! dpkg -s zfsutils-linux >/dev/null 2>&1'
check "incus from Zabbly"    sh -c "dpkg-query -W -f '\${Version}' incus | grep -Eq '^1:7\.0\.[0-9]+-debian13-[0-9]{12}\$'"   # Zabbly's versions

# Services that only a host runs stay off in database and compute containers.
for u in incus.service incus.socket incus-user.socket incus-lxcfs.service zfs-zed.service zfs-mount.service; do
  if systemctl is-active --quiet "$u"; then fail "$u inactive"; else pass "$u inactive"; fi
done
failed=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
if [ -z "$failed" ]; then pass "no failed units"; else fail "no failed units" "$failed"; fi

# A fresh machine ID, not the builder's.
mid=$(cat /etc/machine-id 2>/dev/null)
if [ -n "$mid" ] && [ "$mid" != "$BUILDER_MACHINE_ID" ]; then pass "fresh machine ID"; else fail "fresh machine ID" "$mid"; fi

# The manifest.
check "manifest names version and arch" sh -c "grep -qx 'version=$VERSION' /etc/openrds-base-image && grep -qx 'arch=$ARCH' /etc/openrds-base-image"

# Every cached wheel is for Debian's Python 3.13 and this architecture, or pure Python.
check "wheels are cp313/py3 for $ARCH" python3 - "$ARCH" <<'PY'
import pathlib, sys
plat = {"arm64": "aarch64", "amd64": "x86_64"}[sys.argv[1]]
wheels = sorted(pathlib.Path("/var/cache/openrds/wheels").glob("*.whl"))
if not wheels:
    sys.exit("no wheels")
bad = []
for w in wheels:
    py, abi, pl = w.stem.split("-")[-3:]
    # cp313, pure Python (py3), or the stable ABI from an older CPython (cp311-abi3 runs on 3.13)
    if not (pl == "any" or plat in pl) or not ("cp313" in py or "py3" in py or abi == "abi3"):
        bad.append(w.name)
if bad:
    sys.exit("wrong tags: " + " ".join(bad))
PY

# A venv installs from the wheel cache alone.
check "offline pip: openrds-api openrds-cli gunicorn psycopg[binary]" sh -c \
  'python3 -m venv /tmp/v && /tmp/v/bin/pip install -q --no-index openrds-api openrds-cli gunicorn "psycopg[binary]" && /tmp/v/bin/python -c "import openrds, openrds_cli, psycopg"'

# PostgreSQL installs from the local apt cache: 17 and 19 resolve, and 18 installs for real the way a database does,
# through openrds-api's agent (build.sh pushes it to /root/agent.sh), offline and well inside its time limit. The
# agent runs openrds-image-trim at the end, so this goes last.
apt-get update -q >/dev/null 2>&1 || true
check "offline apt: postgresql-17 resolves" apt-get -s -q install -y postgresql-17
check "offline apt: postgresql-19 resolves" apt-get -s -q install -y postgresql-19
check "offline apt: mariadb-server resolves" apt-get -s -q install -y mariadb-server
# MariaDB installs for real through openrds-api's MariaDB agent (build.sh pushes it to /root/agent-mariadb.sh), before
# PostgreSQL's install trims the cache; its own trim is held back here.
if [ -f /root/agent-mariadb.sh ]; then
  check "offline agent-mariadb.sh install: mariadb-server" env IMAGE_TRIM=true timeout 120 bash /root/agent-mariadb.sh install
  check "mariadb-server runs" mariadbd --version
else
  fail "offline agent-mariadb.sh install: mariadb-server" "no /root/agent-mariadb.sh (build.sh pushes ../api's)"
fi
if [ -f /root/agent.sh ]; then
  start=$(date +%s)
  check "offline agent.sh install: postgresql-18" env PG_MAJOR=18 PG_USE_PGDG=1 timeout 120 bash /root/agent.sh install
  took=$(( $(date +%s) - start ))
  if [ "$took" -lt 60 ]; then pass "agent.sh install took ${took}s (< 60s)"; else fail "agent.sh install took ${took}s (< 60s)"; fi
  check "postgresql-18 server runs" /usr/lib/postgresql/18/bin/postgres --version
else
  fail "offline agent.sh install: postgresql-18" "no /root/agent.sh (build.sh pushes ../api's)"
fi

if [ "$fails" -eq 0 ]; then echo "verify: all checks passed"; else echo "verify: $fails check(s) failed"; fi
exit $(( fails > 0 ))
