#!/usr/bin/env bash
# Publish the maintenance delta onto main with a credential GitHub will accept.
#
# Why this exists: `.github/workflows/*` may only be created or updated by a
# credential carrying the `workflow` scope — a GITHUB_TOKEN cannot do it, so the
# sync job's own push is rejected the moment the delta's bytes change. This runs
# the same rebuild (never a rebase) from a host that holds such a credential, so
# a workflow edit ships without putting a long-lived PAT in the repository.
#
# It is sync.sh's first block and nothing else: the shared rebuild, the release
# identity and the byte comparison live in bin/lib.sh, so the commit this pushes
# is identical to the one sync.sh would have built.
#
# Invariants, identical to sync.sh's rebuild:
#   * main = upstream/main + the delta, rebuilt from a fresh tree each time.
#   * divergence halts: a main not shaped like our own rebuild is a human's edit.
#   * every force-push is lease-checked against a sha read moments earlier.
#
# Run it from a scratch checkout, not the maintenance tree: it checks out the
# upstream tip and `git add -A`s, so untracked files there would land in the
# delta commit, and the tree it executes from is replaced.
#
# Usage:
#   bin/publish-delta.sh            # publish if main does not already carry it
#   DRY_RUN=1 bin/publish-delta.sh  # print the plan, push nothing
set -euo pipefail

. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

DRY_RUN=${DRY_RUN:-0}
UPSTREAM=${UPSTREAM:-upstream}
ORIGIN=${ORIGIN:-origin}
MAINT_DIR=${MAINT_DIR:-/tmp/maintenance}
DELTA_WORKFLOW="$MAINT_DIR/ci/fork-maintenance.yml"

[ -f "$DELTA_WORKFLOW" ] || die "no delta workflow at $DELTA_WORKFLOW — set MAINT_DIR to a maintenance checkout"

maint_identity
ensure_remote "$UPSTREAM" "https://github.com/NousResearch/hermes-agent.git"

log "fetch"
fetch_upstream "$UPSTREAM" --tags
fetch_origin "$ORIGIN" main

read_main_state "$UPSTREAM" "$ORIGIN"
note "upstream   $UP"
note "main       $MAIN"
note "built on   ${LAST:-<none: not a rebuild commit>}"

# ── divergence guard ────────────────────────────────────────────────────────
assert_main_is_rebuild "$MAIN" "${LAST:-}"

# ── release identity ────────────────────────────────────────────────────────
VERSION_FILE=$(mktemp)
trap 'rm -f "$VERSION_FILE"' EXIT
render_release_version "$VERSION_FILE" "$UPSTREAM" "$UP"

# ── is there anything to publish? ───────────────────────────────────────────
DELTA_STALE=0
if delta_is_fresh "$MAIN" "$DELTA_WORKFLOW" "$VERSION_FILE"; then
  note "delta      matches main"
else
  DELTA_STALE=1
fi

if [ "$LAST" = "$UP" ] && [ "$DELTA_STALE" = "0" ]; then
  log "nothing to publish"
  echo "PUBLISHED=0"
  exit 0
fi

# ── rebuild main on the current upstream tip ────────────────────────────────
log "rebuild main on $UP"
rebuild_delta "$UP" "$DELTA_WORKFLOW" "$VERSION_FILE"

NEW=$(git rev-parse HEAD)
log "push main $MAIN -> $NEW"
run git push --force-with-lease="refs/heads/main:$MAIN" "$ORIGIN" "HEAD:refs/heads/main"

echo "PUBLISHED=1"
echo "MAIN_SHA=$NEW"
echo "UPSTREAM_SHA=$UP"
echo "VERSION=$REL_VERSION"
