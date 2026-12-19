#!/usr/bin/env bash
set -euo pipefail

# Find all stable release branches on nixpkgs
echo "Fetching available NixOS stable branches from upstream..."
BRANCHES=$(git ls-remote --heads https://github.com/NixOS/nixpkgs "refs/heads/nixos-[0-9][0-9].[0-9][0-9]" | awk '{print $2}' | sed 's|refs/heads/nixos-||' | sort -V)
mapfile -t STABLE_VERSIONS <<< "$BRANCHES"
NUM_STABLE=${#STABLE_VERSIONS[@]}

LATEST_STABLE="${STABLE_VERSIONS[NUM_STABLE-1]}"

echo "Upstream latest stable: ${LATEST_STABLE}"

CURRENT_STABLE=$(grep -oP 'nixpkgs-stable\.url = "github:NixOS/nixpkgs/nixos-\K[0-9.]+' flake.nix)
CURRENT_OLD=$(grep -oP 'nixpkgs-old\.url = "github:NixOS/nixpkgs/nixos-\K[0-9.]+' flake.nix)

echo "Currently configured stable:     ${CURRENT_STABLE}"
echo "Currently configured old stable: ${CURRENT_OLD}"

NEW_RELEASE="false"

# Rename versions in a file: old stable -> current stable, current stable ->
# latest stable. Done through placeholders: renaming in place makes the
# first step's result collide with the second (old -> 26.05 then every
# 26.05 -> 26.11 turned both entries into "26.11").
shift_versions() {
  local file=$1
  local old_re=${CURRENT_OLD//./\\.} stable_re=${CURRENT_STABLE//./\\.}
  sed -i -E \
    -e "s/(^|[^0-9.])${old_re}([^0-9]|$)/\1@OLD@\2/g" \
    -e "s/(^|[^0-9.])${stable_re}([^0-9]|$)/\1@STABLE@\2/g" \
    "$file"
  sed -i -e "s/@OLD@/${CURRENT_STABLE}/g" -e "s/@STABLE@/${LATEST_STABLE}/g" "$file"
}

if [ "${LATEST_STABLE}" != "${CURRENT_STABLE}" ]; then
  echo "New NixOS release detected! Upgrading: stable ${CURRENT_STABLE} -> ${LATEST_STABLE}, old stable ${CURRENT_OLD} -> ${CURRENT_STABLE}"
  NEW_RELEASE="true"
  for f in flake.nix .github/workflows/build.yml README.md; do
    shift_versions "$f"
  done
  # Sanity: every version must appear exactly where expected, no duplicates.
  for v in "${CURRENT_STABLE}" "${LATEST_STABLE}"; do
    n=$(grep -c "\"${v}\" = mkRunnerImage" flake.nix || true)
    [ "$n" = 1 ] || { echo "error: \"${v}\" defined ${n} times in flake.nix after the shift" >&2; exit 1; }
  done
  if grep -q "nixos-${CURRENT_OLD}\b" flake.nix .github/workflows/build.yml; then
    echo "error: ${CURRENT_OLD} still referenced after the shift" >&2; exit 1
  fi
fi

echo "Running nix flake update..."
nix flake update

HAS_CHANGES="false"
if [ -n "$(git status --porcelain)" ]; then
  HAS_CHANGES="true"
fi

echo "Summary:"
echo "  has_changes:   ${HAS_CHANGES}"
echo "  new_release:   ${NEW_RELEASE}"
echo "  latest_stable: ${LATEST_STABLE}"
echo "  old_stable:    ${CURRENT_STABLE}"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "has_changes=${HAS_CHANGES}"
    echo "new_release=${NEW_RELEASE}"
    echo "latest_stable=${LATEST_STABLE}"
    echo "old_stable=${CURRENT_STABLE}"
  } >> "$GITHUB_OUTPUT"
fi
