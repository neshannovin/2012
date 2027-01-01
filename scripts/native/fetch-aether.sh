#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
destination="$root/.native-src/aether"
mkdir -p "$(dirname "$destination")"
if [[ ! -f "$destination/aether/Cargo.toml" ]]; then
  ref="${AETHER_REF:-84b2eb3c1a7d8f6135c5b1d40bb71baa0ecfaa6c}"
  git init -q "$destination"
  git -C "$destination" remote add origin https://github.com/patterniha/Aether.git
  git -C "$destination" fetch --depth 1 origin "$ref"
  git -C "$destination" checkout --detach FETCH_HEAD
  git -C "$destination" submodule update --init --recursive --depth 1 ||
    git -C "$destination" submodule update --init --recursive
fi
[[ -f "$destination/aether/Cargo.toml" ]]
# Record the exact source shipped by a mutable main branch.
mkdir -p "$root/.native-dist"
git -C "$destination" rev-parse HEAD > "$root/.native-dist/AETHER_REVISION.txt"
git -C "$destination" submodule status --recursive >> "$root/.native-dist/AETHER_REVISION.txt"
# Keep complete corresponding source including checked-out submodules as a release artifact,
# not as vendored repository files. Clone-time archive precedes all generated target/ content.
tar --exclude='.git' --exclude='target' \
  -czf "$root/.native-dist/Aether-${NATIVE_PLATFORM:-source}-corresponding-source.tar.gz" \
  -C "$(dirname "$destination")" aether \
  -C "$root/.native-dist" AETHER_REVISION.txt
echo "Aether source staged; optionally pin AETHER_REF to a release tag."
