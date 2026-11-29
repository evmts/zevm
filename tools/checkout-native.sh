#!/usr/bin/env bash
# Places the native build inputs into the zevm-owned .deps/ directory, at the
# revisions pinned in native-dependencies.json.
#
#   bash tools/checkout-native.sh                         clone or update .deps/ to the pins
#   bash tools/checkout-native.sh --with-guillotine       also provision .deps/guillotine
#   bash tools/checkout-native.sh --guillotine-only       provision only .deps/guillotine
#   bash tools/checkout-native.sh --link voltaire=<path>  build against a maintainer checkout
#   bash tools/checkout-native.sh --unlink voltaire       drop the link, clone the pin again
#   bash tools/checkout-native.sh --status                print what .deps/ holds; change nothing
#
# Every repository operation uses jj (https://jj-vcs.dev). Each dependency is an
# owned `jj git clone` under .deps/. Nested dependencies (git submodules of the
# pinned commit, which jj does not materialize) are separate owned clones at the
# exact commit ids recorded in the parent's tree. The script writes only inside
# .deps/. It never fetches into, moves, or snapshots a linked checkout.
#
# ZEVM_NATIVE_URL_BASE (default https://github.com) selects a mirror that serves
# <base>/<owner>/<repo>.git; a local directory works. jj fetches branches, not
# bare commit ids, so the remote must advertise a branch that contains each pin.
# ZEVM_WITH_GUILLOTINE=1 also selects Guillotine. ZEVM_GUILLOTINE_SOURCE overrides
# its clone URL. Use --link guillotine=<path> to select a maintainer checkout.
set -euo pipefail
cd "$(dirname "$0")/.."

deps_dir=.deps
manifest=native-dependencies.json
url_base=${ZEVM_NATIVE_URL_BASE:-https://github.com}
required=(voltaire guillotine-mini)
with_guillotine=${ZEVM_WITH_GUILLOTINE:-0}
guillotine_only=0
# Build inputs that the pinned Voltaire commit records as git submodules:
# "<parent path under .deps> <path in parent> <owner/repo>". Order matters: a
# parent row precedes its children. The optional `skills` submodule is skipped.
nested=(
  "voltaire packages/voltaire-zig/lib/libwally-core evmts/libwally-core"
  "voltaire/packages/voltaire-zig/lib/libwally-core src/secp256k1 BlockstreamResearch/secp256k1-zkp"
  "voltaire vendor/execution-apis ethereum/execution-apis"
)
status_only=0
links=()
unlinks=()

usage() {
  sed -n '2,/^set /{ /^#/p; }' "$0" | sed 's/^# \{0,1\}//'
}

die() {
  echo "checkout-native: $*" >&2
  exit 1
}

known_name() {
  case "$1" in
    voltaire | guillotine-mini | guillotine) return 0 ;;
    *) return 1 ;;
  esac
}

while [ $# -gt 0 ]; do
  case "$1" in
    --link)
      [ $# -ge 2 ] || die "--link needs <name>=<path>"
      links+=("$2")
      if [ "${2%%=*}" = guillotine ]; then with_guillotine=1; fi
      shift 2
      ;;
    --unlink)
      [ $# -ge 2 ] || die "--unlink needs <name>"
      unlinks+=("$2")
      if [ "$2" = guillotine ]; then with_guillotine=1; fi
      shift 2
      ;;
    --with-guillotine)
      with_guillotine=1
      shift
      ;;
    --guillotine-only)
      with_guillotine=1
      guillotine_only=1
      shift
      ;;
    --status)
      status_only=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1 (see --help)"
      ;;
  esac
done

# Reads .<name>.<key> from the manifest without jq, so a fresh machine needs
# only jj. The caller validates the value's shape.
manifest_field() {
  awk -v name="\"$1\"" -v key="\"$2\"" '
    $0 ~ name "[[:space:]]*:[[:space:]]*\\{" { inside = 1; next }
    inside && /\}/ { inside = 0 }
    inside && $0 ~ key "[[:space:]]*:" {
      sub(/^[^:]*:[[:space:]]*"/, "")
      sub(/".*$/, "")
      print
      exit
    }
  ' "$manifest"
}

# Read-only jj query against the repository rooted exactly at $1. The explicit
# -R and the .jj test keep jj from climbing to an unrelated parent repository,
# and --ignore-working-copy keeps the query from snapshotting the checkout.
jj_read() {
  local repo=$1
  shift
  [ -d "$repo/.jj" ] || return 1
  jj --repository "$repo" --ignore-working-copy --no-pager "$@"
}

# The commit a checkout is at: the parent of jj's working-copy commit.
head_of() {
  jj_read "$1" log -r @- --no-graph -T commit_id 2>/dev/null || echo unknown
}

# Commit id that the tree of $2 in repository $1 records for submodule path $3.
submodule_pin() {
  jj_read "$1" debug tree -r "$2" "root:\"$3\"" 2>/dev/null |
    sed -n 's/.*GitSubmodule(CommitId("\([0-9a-f]\{40\}\)")).*/\1/p'
}

checkout_marker() {
  case "$1" in
    guillotine) echo src/frame/frame.zig ;;
    *) echo build.zig ;;
  esac
}

link_dependency() {
  local name=${1%%=*} target=${1#*=} destination marker
  [ "$name" != "$1" ] || die "--link needs <name>=<path>, got: $1"
  known_name "$name" || die "unknown dependency: $name"
  marker=$(checkout_marker "$name")
  [ -f "$target/$marker" ] || die "$target has no $marker; not a $name checkout"
  target=$(cd -- "$target" && pwd -P)
  destination="$deps_dir/$name"
  if [ -e "$destination" ] && [ ! -L "$destination" ]; then
    die "$destination is an owned clone; remove it before linking ($name is not overwritten)"
  fi
  mkdir -p "$deps_dir"
  rm -f "$destination"
  ln -s "$target" "$destination"
}

unlink_dependency() {
  local name=$1 destination="$deps_dir/$1"
  known_name "$name" || die "unknown dependency: $name"
  if [ -L "$destination" ]; then rm -f "$destination"; fi
}

# Makes $1 an owned jj clone of $2 whose checkout is commit $3.
clone_pin() {
  local destination=$1 source=$2 revision=$3 depth edits
  if [ ! -d "$destination/.jj" ]; then
    if [ -e "$destination" ] && [ -n "$(ls -A "$destination" 2>/dev/null)" ]; then
      die "$destination exists and is not a jj clone; remove it"
    fi
    # Try a shallow clone first, then a full one when the pin is older than the
    # shallow history of every branch.
    for depth in 100 0; do
      rm -rf "$destination"
      echo "checkout-native: cloning into $destination"
      if [ "$depth" = 0 ]; then
        jj --no-pager git clone --quiet "$source" "$destination"
      else
        jj --no-pager git clone --quiet --depth "$depth" "$source" "$destination"
      fi
      if jj_read "$destination" log -r "$revision" --no-graph -T commit_id >/dev/null 2>&1; then break; fi
    done
  fi
  if [ "$(head_of "$destination")" != "$revision" ]; then
    # .deps/ is zevm-owned, so a pin bump moves an unedited checkout forward.
    # Snapshots the owned clone so unsaved edits count; nested clones sit at
    # submodule paths, which jj leaves out of the parent's working copy.
    edits=$(jj --repository "$destination" --no-pager diff --summary -r @)
    if [ -n "$edits" ]; then
      die "$destination has local edits and is not at pin $revision; move them elsewhere or remove it"
    fi
    if ! jj_read "$destination" log -r "$revision" --no-graph -T commit_id >/dev/null 2>&1; then
      jj --repository "$destination" --no-pager git fetch --quiet
    fi
    jj --repository "$destination" --no-pager new --quiet "$revision" ||
      die "$destination could not check out $revision. The remote must advertise a branch containing the pin."
  fi
  [ "$(head_of "$destination")" = "$revision" ] || die "$destination is not at pin $revision"
}

sync_nested() {
  local owner=$1 row parent path repository parent_dir revision
  for row in "${nested[@]}"; do
    read -r parent path repository <<<"$row"
    [ "${parent%%/*}" = "$owner" ] || continue
    parent_dir="$deps_dir/$parent"
    revision=$(submodule_pin "$parent_dir" "$(head_of "$parent_dir")" "$path")
    [[ "$revision" =~ ^[0-9a-f]{40}$ ]] || die "$parent_dir records no submodule commit at $path"
    if [ "$status_only" = 1 ]; then
      echo "checkout-native:   $parent/$path at $(head_of "$parent_dir/$path") (pin $revision)"
      continue
    fi
    clone_pin "$parent_dir/$path" "$url_base/$repository.git" "$revision"
    echo "checkout-native:   $parent/$path at pin $revision"
  done
}

sync_dependency() {
  local name=$1 repository revision destination head marker source edits
  repository=$(manifest_field "$name" repository)
  revision=$(manifest_field "$name" revision)
  [[ "$repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "invalid $name repository: $repository"
  [[ "$revision" =~ ^[0-9a-f]{40}$ ]] || die "invalid $name revision: $revision"
  destination="$deps_dir/$name"
  marker=$(checkout_marker "$name")

  if [ -L "$destination" ]; then
    [ -f "$destination/$marker" ] || die "$destination links to a missing checkout; run --unlink $name"
    head=$(head_of "$destination")
    if [ "$head" = unknown ]; then
      echo "checkout-native: $name linked -> $(readlink "$destination") (not a jj checkout; revision not checked)"
    elif [ "$head" = "$revision" ]; then
      echo "checkout-native: $name linked -> $(readlink "$destination") (at pin $revision)"
    else
      echo "checkout-native: $name linked -> $(readlink "$destination") (at $head, pin $revision; left as is)"
    fi
    return 0
  fi

  if [ "$status_only" = 1 ]; then
    if [ -d "$destination/.jj" ]; then
      echo "checkout-native: $name cloned at $(head_of "$destination") (pin $revision)"
      sync_nested "$name"
    else
      echo "checkout-native: $name missing (pin $revision)"
    fi
    return 0
  fi

  mkdir -p "$deps_dir"
  source="$url_base/$repository.git"
  if [ "$name" = guillotine ]; then
    source=${ZEVM_GUILLOTINE_SOURCE:-$source}
  fi
  clone_pin "$destination" "$source" "$revision"
  [ -f "$destination/$marker" ] || die "$destination has no $marker at pin $revision"
  if [ "$name" = guillotine ]; then
    edits=$(jj --repository "$destination" --no-pager diff --summary -r @)
    [ -z "$edits" ] || die "$destination has local edits. Use --link guillotine=<path> for a maintainer checkout."
  fi
  echo "checkout-native: $name at pin $revision"
  sync_nested "$name"
}

[ -f "$manifest" ] || die "$manifest not found"
command -v jj >/dev/null 2>&1 || die "jj is required (https://jj-vcs.dev/latest/install-and-setup/)"
if [ "$status_only" = 0 ]; then
  for name in ${unlinks[@]+"${unlinks[@]}"}; do unlink_dependency "$name"; done
  for spec in ${links[@]+"${links[@]}"}; do link_dependency "$spec"; done
fi
if [ "$guillotine_only" = 0 ]; then
  for name in "${required[@]}"; do sync_dependency "$name"; done
fi
if [ "$with_guillotine" = 1 ]; then sync_dependency guillotine; fi
