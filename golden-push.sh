# golden-push [--root KEY] [INSTALLABLE...]
#
# Uploads what this CI job added to its /nix to the yeradon golden store.
# The job's /nix is a ZFS clone of golden (runner hook template), so "new"
# means registered after this container started. Paths are signed with
# ci-golden-1 (the daemon only imports signed paths), and `nix copy` sends
# only what the daemon lacks.
#
# --root KEY: also upload a gc root "ci-gcroot-KEY-<timestamp>" referencing
# the closures of INSTALLABLE... and the flake inputs of ./, so the nightly
# GC keeps the newest generations per KEY. Use it on default-branch runs.
#
# Outside the golden setup (no socket) it does nothing, so workflows can
# call it unconditionally.
set -euo pipefail

SOCKET=/nix-golden/socket
KEY_FILE=/etc/nix-golden/signing-key
root_key=""
if [ "${1:-}" = "--root" ]; then
  root_key="$2"
  shift 2
  if ! [[ "$root_key" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then
    echo "golden-push: invalid root key '$root_key'" >&2
    exit 2
  fi
fi

if [ ! -S "$SOCKET" ] || [ ! -r "$KEY_FILE" ]; then
  echo "golden-push: no golden store here, skipping"
  exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Paths registered since this container started (its PID 1).
# Not `stat /proc/1`: procfs creates that inode lazily, so its mtime is when
# something first looked at it (often golden-push itself), which dropped
# most of the job's paths. Field 22 of /proc/1/stat is the start time in
# clock ticks since boot (field 20 once "pid (comm) " is cut off, since comm
# may contain spaces). Minus 2 minutes of margin: paths that were already in
# golden are skipped by `nix copy`, so signing a few extra is harmless.
boot=$(awk '/^btime/ {print $2}' /proc/stat)
ticks=$(sed 's/^.*) //' /proc/1/stat | awk '{print $20}')
started=$(( boot + ticks / $(getconf CLK_TCK 2>/dev/null || echo 100) - 120 ))
nix path-info --all --json \
  | jq -r --argjson t "$started" '
      (if type == "array" then .[] | {path, registrationTime}
       else to_entries[] | {path: .key, registrationTime: .value.registrationTime} end)
      | select(.registrationTime >= $t) | .path' \
  | grep -v '\.drv$' > "$work/paths" || true

if [ "$#" -gt 0 ]; then
  nix path-info --recursive "$@" >> "$work/paths"
fi

if [ -n "$root_key" ]; then
  {
    if [ "$#" -gt 0 ]; then nix path-info "$@"; fi
    if [ -f flake.nix ]; then nix flake archive --json . | jq -r '.. | .path? // empty'; fi
  } | sort -u | jq -R . | jq -s . > "$work/root.json"
  root=$(nix eval --impure --raw --expr "
    builtins.toFile \"ci-gcroot-$root_key-$(date -u +%Y%m%d%H%M%S)\"
      (builtins.concatStringsSep \"\n\"
        (map builtins.storePath (builtins.fromJSON (builtins.readFile $work/root.json))))")
  echo "$root" >> "$work/paths"
fi

sort -u -o "$work/paths" "$work/paths"
count=$(wc -l < "$work/paths")
if [ "$count" -eq 0 ]; then
  echo "golden-push: nothing new"
  exit 0
fi

echo "golden-push: signing and uploading $count paths (only missing ones are sent)"
xargs -a "$work/paths" nix store sign --key-file "$KEY_FILE"
xargs -a "$work/paths" nix copy --to "unix://$SOCKET"
if [ -n "$root_key" ]; then echo "golden-push: gc root $root"; fi
