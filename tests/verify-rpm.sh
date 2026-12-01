#!/bin/bash
# Checks CI cannot infer. Run from the repo root with the built RPMs in rpms/.
set -euo pipefail

fail() { echo "FAIL: $*" >&2; exit 1; }
# `grep -q X && fail` would exit 1 under `set -e` when grep finds nothing,
# ending the script silently as a pass. Always use an explicit if.
refute() { if grep -q "$1" "$2"; then fail "$3"; fi; }
# Directives only -- the units carry comments that legitimately mention
# ":latest" and the placeholder names while explaining why they are not used.
directives() { grep -v '^[[:space:]]*#' "$1" > "$1.directives"; echo "$1.directives"; }

for v in tcs altair; do
  rpm=$(ls rpms/nfsv2-bootserver-$v-*.rpm 2>/dev/null | head -1) \
    || fail "no $v subpackage built"
  [ -n "$rpm" ] || fail "no $v subpackage built"

  d=$(mktemp -d)
  trap 'rm -rf "$d"' EXIT
  ( cd "$d" && rpm2cpio "$OLDPWD/$rpm" | cpio -idm --quiet )

  unit="$d/usr/lib/systemd/system/nfsv2-bootserver-$v.service"
  [ -f "$unit" ] || fail "$v: unit not in package"

  # The unit must pin a real version tag, never :latest -- otherwise `rpm -q`
  # stops telling you what the host actually runs.
  dir=$(directives "$unit")
  # Must be the NVR-unique tag. A bare :<version> is retagged by every build
  # of that version, which would make `dnf downgrade` a no-op for the image.
  grep -qE 'Environment=IMAGE=ghcr\.io/gemini-rtsw/nfsv2-bootserver:[0-9][^-]*-git[0-9a-z]+$' "$dir" \
    || fail "$v: unit does not pin an NVR-unique <version>-git<hash> image tag"
  refute ':latest'            "$dir" "$v: unit pins :latest"
  refute '@IMAGE@\|@VARIANT@' "$dir" "$v: unsubstituted placeholder in unit"

  # Splitting one export path across several lines silently disables the later
  # lines in nfs-user-server -- the failure mode behind the Dec 2025 outage.
  exports="$d/etc/nfsv2-bootserver/$v/exports"
  [ -f "$exports" ] || fail "$v: exports not in package"
  dupes=$(grep -v '^[[:space:]]*#' "$exports" | awk 'NF {print $1}' | sort | uniq -d)
  [ -z "$dupes" ] || fail "$v: exports splits a path across lines: $dupes"

  # Config must be noreplace, or a routine upgrade wipes the client list.
  conf=$(rpm -qpc "$rpm" 2>/dev/null)
  for f in "/etc/nfsv2-bootserver/$v/exports" \
           "/etc/nfsv2-bootserver/$v/rhosts" \
           "/etc/sysconfig/nfsv2-bootserver-$v"; do
    echo "$conf" | grep -qx "$f" || fail "$v: $f is not marked %config"
  done

  # The unit must NOT be %config: it carries the image tag and has to be
  # overwritten on upgrade for a new release to move the host to a new image.
  if echo "$conf" | grep -q "nfsv2-bootserver-$v.service"; then
    fail "$v: unit is %config; upgrades would not move the image tag"
  fi

  rm -rf "$d"; trap - EXIT
  echo "OK: $v"
done

# tcs console exports: host kernel NFS exports for the consoles. Every client
# must be squashed to the crates' uid: a console must never get root (or its
# own uid) on /gemini, where the RPM-installed binaries live.
rpm=$(ls rpms/nfsv2-bootserver-tcs-[0-9]*.rpm 2>/dev/null | head -1) || true
[ -n "$rpm" ] || fail "no tcs subpackage built"
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
( cd "$d" && rpm2cpio "$OLDPWD/$rpm" | cpio -idm --quiet )
f=/etc/exports.d/nfsv2-bootserver-tcs-consoles.exports
[ -f "$d$f" ] || fail "tcs console exports: $f not in package"
rpm -qpc "$rpm" 2>/dev/null | grep -qx "$f" || fail "tcs console exports: $f is not marked %config"
lines=$(grep -v '^[[:space:]]*#' "$d$f" | awk 'NF')
[ "$(echo "$lines" | awk '{print $1}' | sort | tr '\n' ' ')" = "/gemdata /gemini " ] \
  || fail "tcs console exports: expected exactly /gemdata and /gemini, got: $(echo "$lines" | awk '{print $1}' | tr '\n' ' ')"
for c in $(echo "$lines" | awk '{for (i = 2; i <= NF; i++) print $i}'); do
  case "$c" in
    *no_root_squash*) fail "tcs console exports: no_root_squash in $c" ;;
    *'(rw,'*all_squash,anonuid=2966,anongid=10*) ;;
    *) fail "tcs console exports: client $c is not rw,all_squash,anonuid=2966,anongid=10" ;;
  esac
done
rm -rf "$d"; trap - EXIT
echo "OK: tcs-consoles"

echo "All RPM checks passed."
