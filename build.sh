#!/usr/bin/env bash
# Builds the OpenRDS Debian 13 base image for the architecture of the Incus server the local `incus` client talks
# to (arm64 on Colima, amd64 on the lab workstation), exports it to dist/<version>/, imports it and verifies it.
# Images are built weekly, apart from openrds's own releases: the version is the build date (UTC, YYYYMMDD), and is
# also the release tag. The release's assets keep the same names every week, so that an installer can always fetch
# https://github.com/openrds-io/base-images/releases/latest/download/openrds-debian13-base-<arch>.tar.gz (+ .sha256).
#
# Usage: ./build.sh [--keep] [--skip-verify] [--stages "base clients ..."]
#   --keep         keep the builder and test containers (for debugging)
#   --skip-verify  publish and export without running verify.sh
#   --stages       provision only these stages (default: all); a partial build is for debugging, not for release
# Env: VERSION     another version than today's date (a second build the same day: VERSION=20261203.2)
# Needs ../api, ../cli and ../ui beside this repo: their HEADs are what the wheel cache is built from (check out
# their latest release tags for a release build).
# The image is imported as openrds/debian13-base-<version>; once verified, the alias openrds-api uses,
# openrds/debian13-base, moves to it.
set -euo pipefail
cd "$(dirname "$0")"
KEEP=0 VERIFY=1 STAGES=all
while [ $# -gt 0 ]; do
  case $1 in
    --keep) KEEP=1 ;;
    --skip-verify) VERIFY=0 ;;
    --stages) STAGES=$2; shift ;;
    *) sed -n '2,17p' "$0" >&2; exit 2 ;;
  esac
  shift
done

VERSION=${VERSION:-$(date -u +%Y%m%d)}
ALIAS="openrds/debian13-base-$VERSION"
CURRENT_ALIAS=openrds/debian13-base
SOURCE_IMAGE=images:debian/13/cloud
die() { echo "build.sh: $*" >&2; exit 1; }
say() { echo "== build: $*"; }
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

command -v incus >/dev/null || die "no incus client on PATH"
server=$(incus query /1.0) \
  || die "incus can't reach its server (on a Linux host: are you in incus-admin? log in again, or run newgrp incus-admin)"
case $(echo "$server" | python3 -c 'import json,sys; print(json.load(sys.stdin)["environment"]["architectures"][0])') in
  aarch64) ARCH=arm64 ;;
  x86_64) ARCH=amd64 ;;
  *) die "unsupported server architecture" ;;
esac

# The sources the wheels are built from.
for r in api cli ui; do
  [ -d "../$r/.git" ] || die "../$r is missing: check out api, cli and ui beside base-images"
  [ -z "$(git -C "../$r" status --porcelain --untracked-files=no)" ] || say "warning: ../$r has uncommitted changes; building from its HEAD"
done
api_v=$(sed -n 's/^__version__ = "\(.*\)".*/\1/p' ../api/openrds/__init__.py)
cli_v=$(sed -n 's/^__version__ = "\(.*\)".*/\1/p' ../cli/openrds_cli/__init__.py)

DIST="dist/$VERSION"
mkdir -p "$DIST"
LOG="$DIST/build-$ARCH.log"
exec > >(tee "$LOG") 2>&1
say "$ALIAS for $ARCH from $SOURCE_IMAGE (api $api_v, cli $cli_v)"

BUILDER="orbuild-base-images-$$"
TESTER="orverify-base-images-$$"
cleanup() {
  [ "$KEEP" = 1 ] && { say "kept $BUILDER and $TESTER"; return; }
  incus delete -f "$BUILDER" >/dev/null 2>&1 || true
  incus delete -f "$TESTER" >/dev/null 2>&1 || true
}
trap cleanup EXIT

wait_ready() {
  for _ in $(seq 1 60); do incus exec "$1" -- true >/dev/null 2>&1 && break; sleep 2; done
  incus exec "$1" -- true >/dev/null || die "$1 never became ready"
  incus exec "$1" -- cloud-init status --wait >/dev/null 2>&1 || true
}

say "launching $BUILDER"
incus launch "$SOURCE_IMAGE" "$BUILDER" -c security.nesting=true >/dev/null
wait_ready "$BUILDER"

say "pushing provision.sh, files/, pins.env and the sources"
tmp=$(mktemp -d)
mkdir -p "$tmp/build/src/api" "$tmp/build/src/cli"
git -C ../api archive HEAD | tar -x -C "$tmp/build/src/api"
git -C ../cli archive HEAD | tar -x -C "$tmp/build/src/cli"
git -C ../ui show HEAD:requirements.txt > "$tmp/build/src/ui-requirements.txt"
cp -R provision.sh pins.env files "$tmp/build/"
incus file push -r -p "$tmp/build" "$BUILDER/tmp/" >/dev/null
rm -rf "$tmp"

BUILDER_MACHINE_ID=$(incus exec "$BUILDER" -- cat /etc/machine-id)
say "provisioning: $STAGES"
# shellcheck disable=SC2086
incus exec "$BUILDER" --env ARCH="$ARCH" --env VERSION="$VERSION" -- bash /tmp/build/provision.sh $STAGES

# Record first-use pins.
{ grep -o '^PIN SHA256_[a-z_0-9]*=[0-9a-f]*' "$LOG" || true; } | sed 's/^PIN //' | while IFS='=' read -r var sha; do
  sed -i.bak "s/^$var=\$/$var=$sha/" pins.env && rm -f pins.env.bak
  say "pinned $var=$sha in pins.env (check it before you commit)"
done

say "publishing $ALIAS"
incus stop "$BUILDER"
incus image delete "$ALIAS" >/dev/null 2>&1 || true
incus publish "$BUILDER" --alias "$ALIAS" \
  description="openrds: Debian 13 base $VERSION ($ARCH)" \
  openrds.base_version="$VERSION" openrds.arch="$ARCH" openrds.api_version="$api_v" openrds.cli_version="$cli_v" \
  >/dev/null

TARBALL="openrds-debian13-base-$ARCH.tar.gz"
say "exporting $DIST/$TARBALL"
tmp=$(mktemp -d)
incus image export "$ALIAS" "$tmp/" >/dev/null
out=$(ls "$tmp")
[ "$(echo "$out" | wc -l)" -eq 1 ] || die "expected one unified tarball from incus image export, got: $out"
mv "$tmp/$out" "$DIST/$TARBALL"; rm -rf "$tmp"
(cd "$DIST" && sha256 "$TARBALL" > "$TARBALL.sha256")
FINGERPRINT=$(cut -d' ' -f1 "$DIST/$TARBALL.sha256")

fails=0
post() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
post "$DIST/$TARBALL.sha256 checks" "(cd '$DIST' && sha256 -c '$TARBALL.sha256' >/dev/null)"
post "the image's fingerprint is the tarball's sha256" \
  "incus image info '$ALIAS' | grep -qx 'Fingerprint: $FINGERPRINT'"
post "image property openrds.base_version=$VERSION" \
  "incus image get-property '$ALIAS' openrds.base_version 2>/dev/null | grep -qx '$VERSION'"
post "image property openrds.arch=$ARCH" "incus image get-property '$ALIAS' openrds.arch 2>/dev/null | grep -qx '$ARCH'"

if [ "$VERIFY" = 1 ]; then
  say "verifying in $TESTER"
  incus launch "$ALIAS" "$TESTER" >/dev/null
  wait_ready "$TESTER"
  incus file push verify.sh "$TESTER/root/verify.sh" >/dev/null
  incus file push ../api/openrds/providers/incus/agent.sh "$TESTER/root/agent.sh" >/dev/null
  incus file push ../api/openrds/providers/incus/agent-mariadb.sh "$TESTER/root/agent-mariadb.sh" >/dev/null
  incus exec "$TESTER" --env ARCH="$ARCH" --env VERSION="$VERSION" --env BUILDER_MACHINE_ID="$BUILDER_MACHINE_ID" \
    -- bash /root/verify.sh || fails=$((fails + 1))
fi

ls -l "$DIST/$TARBALL"
[ "$fails" -eq 0 ] || die "$fails check(s) failed; see $LOG ($CURRENT_ALIAS not moved)"
[ "$VERIFY" = 1 ] || { say "done: $ALIAS imported, $DIST/$TARBALL (not verified: $CURRENT_ALIAS not moved)"; exit 0; }
incus image alias delete "$CURRENT_ALIAS" >/dev/null 2>&1 || true
incus image alias create "$CURRENT_ALIAS" "$FINGERPRINT"
say "done: $ALIAS imported and now $CURRENT_ALIAS, $DIST/$TARBALL"
