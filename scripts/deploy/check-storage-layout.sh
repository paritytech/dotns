#!/usr/bin/env bash
#
# Compares the storage layout of every upgradeable dotNS contract with its build at an earlier
# release, and fails on any change an in-place upgrade cannot carry: a slot that moved, was
# removed or changed type. Appending variables, and shrinking a gap by what was appended before
# it, pass. Run it before upgrading a live network, against the release that network runs.
#
# Usage: scripts/deploy/check-storage-layout.sh <release-tag>
#
# The release is checked out in a temporary worktree, its pinned dependencies are installed with
# its own setup.bash, and both trees are built. Contracts the release did not have yet are
# skipped. The OpenZeppelin upgrades-core CLI in node_modules does the comparison.

set -euo pipefail

ref="${1:?usage: $0 <release-tag>}"
root=$(git rev-parse --show-toplevel)
work=$(mktemp -d "${TMPDIR:-/tmp}/dotns-layout.XXXXXX")
trap 'git -C "$root" worktree remove --force "$work/tree" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

echo "=== Building $ref ==="
git -C "$root" worktree add --quiet --detach "$work/tree" "$ref"
(cd "$work/tree" && bash setup.bash >/dev/null 2>&1 \
  && forge build --force --skip test --skip script --out "$work/$ref-out" >/dev/null)
# The CLI names a reference directory by its basename, which must differ from `build-info`.
mv "$work/$ref-out/build-info" "$work/$ref"

echo "=== Building the working tree ==="
# A fresh output directory: an incremental build can leave older build-info files beside the
# new ones, and the CLI then finds each contract twice.
cd "$root"
forge build --force --skip test --skip script --out "$work/current" >/dev/null

failed=0
for file in $(grep -rlE 'UUPSUpgradeable|Initializable' contracts | xargs grep -lE '^contract '); do
  name=$(sed -nE 's/^contract ([A-Za-z0-9_]+).*/\1/p' "$file" | head -n 1)
  if [ ! -f "$work/tree/$file" ]; then
    echo "--- $name: not in $ref, skipped"
    continue
  fi
  echo "--- $name"
  if ! npx --no-install @openzeppelin/upgrades-core validate "$work/current/build-info" \
    --contract "$file:$name" \
    --reference "$ref:$file:$name" \
    --referenceBuildInfoDirs "$work/$ref"; then
    failed=1
  fi
done

if [ "$failed" -ne 0 ]; then
  echo "Storage layout is not compatible with $ref." >&2
  exit 1
fi
echo "Storage layout is compatible with $ref."
