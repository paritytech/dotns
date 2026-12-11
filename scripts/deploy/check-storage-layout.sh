#!/usr/bin/env bash
#
# Compares the storage layout of every upgradeable dotNS contract with its build at an earlier
# release, and fails on any change an in-place upgrade cannot carry: a slot that moved, was
# removed or changed type. Appending variables, and shrinking a gap by what was appended before
# it, pass. Run it before upgrading a live network, against the release that network runs.
#
# Usage: scripts/deploy/check-storage-layout.sh <release-tag>
#        scripts/deploy/check-storage-layout.sh --network <network>
#
# With --network, the baseline is the release the network declares on chain: `version()` on its
# protocol registry, whose address comes from the network's manifest under deployments/.
#
# The release is checked out in a temporary worktree, its pinned dependencies are installed with
# its own setup.bash, and both trees are built. Contracts the release did not have yet are
# skipped. The OpenZeppelin upgrades-core CLI in node_modules does the comparison.

set -euo pipefail

usage="usage: $0 <release-tag> | --network <network>"
root=$(git rev-parse --show-toplevel)

# Prints the release `network` declares on chain, as a tag. Retries, since a single RPC failure
# must not pass for a missing baseline.
declared_release() {
  local manifest rpc registry version attempt
  case "$1" in
    polkadot)
      manifest="$root/deployments/polkadot/420420419.json"
      rpc="https://eth-rpc.polkadot.io"
      ;;
    *)
      echo "Unknown network: $1" >&2
      return 1
      ;;
  esac
  registry=$(node -e 'console.log(require(process.argv[1]).DotnsProtocolRegistry)' "$manifest")
  for attempt in 1 2 3; do
    if version=$(cast call "$registry" 'version()(string)' --rpc-url "$rpc" 2>/dev/null); then
      version=${version//\"/}
      [ -n "$version" ] && { echo "v$version"; return 0; }
    fi
    sleep $((attempt * 5))
  done
  echo "Could not read the release $1 declares from $rpc." >&2
  return 1
}

case "${1:-}" in
  --network)
    ref=$(declared_release "${2:?$usage}")
    echo "=== $2 runs $ref ==="
    ;;
  "" | -*)
    echo "$usage" >&2
    exit 1
    ;;
  *) ref="$1" ;;
esac
git -C "$root" rev-parse --quiet --verify "refs/tags/$ref" >/dev/null || {
  echo "No tag $ref in this checkout." >&2
  exit 1
}
work=$(mktemp -d "${TMPDIR:-/tmp}/dotns-layout.XXXXXX")
trap 'git -C "$root" worktree remove --force "$work/tree" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

# A tag can hold a slash (`upgrades/<network>-<release>`), and the reference is named after a
# directory, so the directory takes the tag with each slash replaced.
base=${ref//\//-}

echo "=== Building $ref ==="
git -C "$root" worktree add --quiet --detach "$work/tree" "$ref"
(cd "$work/tree" && bash setup.bash >/dev/null 2>&1 \
  && forge build --force --skip test --skip script --out "$work/$base-out" >/dev/null)
# The CLI names a reference directory by its basename, which must differ from `build-info`.
mv "$work/$base-out/build-info" "$work/$base"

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
    --reference "$base:$file:$name" \
    --referenceBuildInfoDirs "$work/$base"; then
    failed=1
  fi
done

if [ "$failed" -ne 0 ]; then
  echo "Storage layout is not compatible with $ref." >&2
  exit 1
fi
echo "Storage layout is compatible with $ref."
