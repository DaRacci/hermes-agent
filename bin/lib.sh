#!/usr/bin/env bash
# Shared plumbing for the fork-maintenance scripts. Sourced, never executed:
#
#   . "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
#
# sync.sh runs the whole pipeline from a GitHub runner; publish-delta.sh exists
# only to push a changed workflow file with a credential that carries the
# `workflow` scope; upstream.sh cuts a PR head. All three rebuild or replay the
# same delta, and sync decides "reuse or rebuild" by comparing that delta byte
# for byte — so the rendering lives here once, and no entry point can drift out
# of agreement with the others.
#
# Callers keep their own `set -euo pipefail`, DRY_RUN and remote variables.

# ── output and dry-run ──────────────────────────────────────────────────────
log()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
note() { printf '   %s\n' "$*"; }
die()  { printf '\n!! %s\n' "$*" >&2; exit 1; }
# run: execute unless dry-run
run() {
  if [ "${DRY_RUN:-0}" = "1" ]; then printf '   [dry-run] %s\n' "$*"; else "$@"; fi
}

# ── repository setup ────────────────────────────────────────────────────────
maint_identity() {
  git config user.name  "RacciDev-Bot"
  git config user.email "agent@racci.dev"
}

# The runner's checkout only knows origin; a local clone may lack upstream.
ensure_remote() { # <name> <url>
  git remote get-url "$1" >/dev/null 2>&1 || git remote add "$1" "$2"
}

# ── fetch ───────────────────────────────────────────────────────────────────
# --tags is for the release identity: upstream keeps no version in the tree, so
# the newest stable tag is what the delta stamps. --no-tags alone would leave
# the clone with nothing to read.
fetch_upstream() { # <remote> [--tags]
  local remote=$1
  local refspecs=("+refs/heads/main:refs/remotes/$remote/main")
  [ "${2:-}" = "--tags" ] && refspecs+=('+refs/tags/v*:refs/tags/v*')
  git fetch --filter=blob:none --no-tags "$remote" "${refspecs[@]}"
}

fetch_origin() { # <remote> [all|main]
  local remote=$1 mode=${2:-all}
  if [ "$mode" = "all" ]; then
    git fetch --filter=blob:none --no-tags "$remote" "+refs/heads/*:refs/remotes/$remote/*"
  else
    git fetch --filter=blob:none --no-tags "$remote" "+refs/heads/main:refs/remotes/$remote/main"
  fi
}

# ── main's shape ────────────────────────────────────────────────────────────
# Sets UP, MAIN and LAST (main's `Upstream:` trailer) for the caller.
# shellcheck disable=SC2034  # the three assignments are this function's output
read_main_state() { # <upstream-remote> <origin-remote>
  UP=$(git rev-parse "$1/main")
  MAIN=$(git rev-parse "$2/main")
  LAST=$(git log -1 --format='%(trailers:key=Upstream,valueonly)' "$MAIN" | tr -d '\n')
}

# main must be a commit we generated: its parent is the upstream sha in its own
# trailer. Anything else means a human pushed to main; stop rather than clobber
# it. A main with no trailer is either the first delta commit or a human's, and
# the rebuild below is the only thing that may replace it.
assert_main_is_rebuild() { # <main-sha> <upstream-trailer>
  [ -n "$2" ] || return 0
  local parent
  parent=$(git rev-parse "$1^")
  [ "$parent" = "$2" ] || die "main diverged: trailer says $2 but parent is $parent"
}

# ── release identity ────────────────────────────────────────────────────────
# Upstream writes no version into the tree (pyproject.toml stays 0.0.0 and
# __release_date__ is a stale calendar date), so the release tag is the only
# number that exists. Resolve the newest stable tag and render it as the Nix
# file the delta carries. Sets REL_TAG, REL_VERSION, REL_DISTANCE.
render_release_version() { # <version-file> <upstream-remote> <upstream-sha>
  local version_file=$1 upstream=$2 tip=$3 out
  out=$(bash "$(dirname "${BASH_SOURCE[0]}")/release-version.sh" "$upstream" "$tip") \
    || die "cannot resolve a stable release version from $upstream tags"
  REL_TAG=$(printf '%s\n' "$out" | sed -n 's/^TAG=//p')
  REL_VERSION=$(printf '%s\n' "$out" | sed -n 's/^VERSION=//p')
  REL_DISTANCE=$(printf '%s\n' "$out" | sed -n 's/^DISTANCE=//p')
  note "version    $REL_VERSION (tag $REL_TAG, +$REL_DISTANCE commits)"
  cat > "$version_file" <<EOF
# Generated from the newest stable upstream tag — do not edit.
#
# Upstream keeps no version in the tree, so the release tag is the only place
# the number exists; nix/mkHermesAgent.nix passes this to the package, which
# writes it into install-stamp.json.
{
  version = "$REL_VERSION";
  distance = $REL_DISTANCE;
}
EOF
}

# ── maintenance delta ───────────────────────────────────────────────────────
# The delta is the workflow that runs this pipeline plus the release-version
# file. Both are compared byte for byte against main, so they are rendered in
# exactly one place: a writer-specific comment once made sync rebuild main for
# nothing because publish-delta.sh had produced different bytes.
delta_is_fresh() { # <main-sha> <delta-workflow> <version-file>
  local main=$1 workflow=$2 version_file=$3
  if ! git show "$main:.github/workflows/fork-maintenance.yml" 2>/dev/null | cmp -s - "$workflow"; then
    note "delta      stale (main does not carry the current workflow delta)"
    return 1
  fi
  if ! git show "$main:nix/release-version.nix" 2>/dev/null | cmp -s - "$version_file"; then
    note "delta      stale (main does not carry the current release version)"
    return 1
  fi
  return 0
}

# main = upstream/main + the delta, rebuilt on a fresh tree. Never a rebase: a
# delta commit that deletes upstream's workflows conflicts with every upstream
# edit to them, while a fresh tree cannot conflict at all.
rebuild_delta() { # <upstream-sha> <delta-workflow> <version-file>
  git checkout -q --detach "$1"
  git rm -r -q .github/workflows 2>/dev/null || true
  mkdir -p .github/workflows nix
  cp "$2" .github/workflows/fork-maintenance.yml
  cp "$3" nix/release-version.nix
  git add -A
  run git commit -q -m "chore(ci): rebuild maintenance delta on upstream $1

Delta applied to a fresh upstream tree rather than rebased onto it, so
upstream edits to workflow files can never conflict with this commit.

Upstream: $1"
}

# ── replaying a patch ───────────────────────────────────────────────────────
# Commits on <tip> that are neither upstream's nor maintenance delta. A commit
# carrying the `Upstream:` trailer is a delta rebuild, and one touching
# .github/workflows is delta content: replaying either conflicts with the tree
# it is replayed onto, and GitHub rejects a ref update that reintroduces
# workflow files. Both tests are needed — the first delta commit predates the
# trailer. Result lands in OWN.
own_patch_commits() { # <tip-ref> <upstream-sha> [verbose]
  local tip=$1 upstream=$2 verbose=${3:-0} c
  git rev-parse --verify -q "$tip" >/dev/null || die "no such ref: $tip"
  OWN=()
  while read -r c; do
    [ -z "$c" ] && continue
    if [ -n "$(git log -1 --format='%(trailers:key=Upstream,valueonly)' "$c" | tr -d '\n')" ]; then
      if [ "$verbose" = 1 ]; then note "skip delta  $(git log -1 --format='%h %s' "$c")" >&2; fi
      continue
    fi
    if git diff-tree --no-commit-id --name-only -r "$c" | grep -q '^\.github/workflows/'; then
      if [ "$verbose" = 1 ]; then note "skip wf     $(git log -1 --format='%h %s' "$c")" >&2; fi
      continue
    fi
    OWN+=("$c")
  done < <(git rev-list --reverse --no-merges "$tip" --not "$upstream")
}