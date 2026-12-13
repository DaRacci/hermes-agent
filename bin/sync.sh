#!/usr/bin/env bash
# Maintained-fork sync: rebuild main, rebase every patch, rebuild integration.
#
# Invariants
#   * main is REBUILT as upstream/main + a fixed delta, never rebased. Rebuilding
#     a delta onto a fresh tree cannot conflict, while rebasing a deletion
#     commit conflicts every time upstream touches a workflow file.
#   * a rebuild runs when upstream moved OR the delta no longer matches main, so
#     an edited delta never sits unshipped behind an unchanged upstream.
#   * every force-push is lease-checked against a sha read moments earlier.
#   * divergence (main not shaped like our own rebuild) halts the run.
#   * patch branches here are automation-owned. They are NOT the PR heads.
#
# The delta also carries nix/release-version.nix: upstream keeps no version in
# the tree, so the newest stable upstream tag is resolved here and stamped into
# main for nix/mkHermesAgent.nix to pass to the package.
#
# Usage: DRY_RUN=1 sync.sh
set -euo pipefail

DRY_RUN=${DRY_RUN:-0}
UPSTREAM=${UPSTREAM:-upstream}
ORIGIN=${ORIGIN:-origin}
MAINT_DIR=${MAINT_DIR:-/tmp/maintenance}
WT_ROOT=${WT_ROOT:-/tmp/wt}
DELTA_WORKFLOW="$MAINT_DIR/ci/fork-maintenance.yml"
SUMMARY=${GITHUB_STEP_SUMMARY:-/dev/null}

log()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
note() { printf '   %s\n' "$*"; }
die()  { printf '\n!! %s\n' "$*" >&2; exit 1; }
# run: execute unless dry-run
run() {
  if [ "$DRY_RUN" = "1" ]; then printf '   [dry-run] %s\n' "$*"; else "$@"; fi
}

git config user.name  "RacciDev-Bot"
git config user.email "agent@racci.dev"

# The runner's checkout only knows origin; add upstream idempotently.
if ! git remote get-url "$UPSTREAM" >/dev/null 2>&1; then
  git remote add "$UPSTREAM" "https://github.com/NousResearch/hermes-agent.git"
fi

mkdir -p "$WT_ROOT"
declare -A RESULT=()   # slug -> clean|conflict|skipped|missing|obsolete
declare -A CFILES=()   # slug -> comma-separated conflicted files
declare -a CONFLICT_FILES=()

log "fetch"
# v* tags come along because the release identity is resolved from them;
# --no-tags alone would leave the clone with nothing to read.
git fetch --filter=blob:none --no-tags "$UPSTREAM" \
  '+refs/heads/main:refs/remotes/upstream/main' \
  '+refs/tags/v*:refs/tags/v*'
git fetch --filter=blob:none --no-tags "$ORIGIN" '+refs/heads/*:refs/remotes/origin/*'

UP=$(git rev-parse upstream/main)
MAIN=$(git rev-parse origin/main)
LAST=$(git log -1 --format='%(trailers:key=Upstream,valueonly)' "$MAIN" | tr -d '\n')
note "upstream   $UP"
note "main       $MAIN"
note "built on   ${LAST:-<none: not a rebuild commit>}"

# ── divergence guard ────────────────────────────────────────────────────────
if [ -n "$LAST" ]; then
  PREV=$(git rev-parse "$MAIN^")
  if [ "$PREV" != "$LAST" ]; then
    die "main diverged: built-on trailer says $LAST but parent is $PREV"
  fi
fi

# ── release identity ────────────────────────────────────────────────────────
# Upstream writes no version into the tree (pyproject.toml stays 0.0.0 and
# __release_date__ is a stale calendar date), so the release tag is the only
# number that exists. Resolve the newest stable tag once and render it as a
# Nix file, which the delta then carries on main.
VERSION_FILE="$WT_ROOT/release-version.nix"
version_out=$(bash "$(dirname "${BASH_SOURCE[0]}")/release-version.sh" "$UPSTREAM" "$UP") \
  || die "cannot resolve a stable release version from $UPSTREAM tags"
REL_TAG=$(printf '%s\n' "$version_out" | sed -n 's/^TAG=//p')
REL_VERSION=$(printf '%s\n' "$version_out" | sed -n 's/^VERSION=//p')
REL_DISTANCE=$(printf '%s\n' "$version_out" | sed -n 's/^DISTANCE=//p')
note "version    $REL_VERSION (tag $REL_TAG, +$REL_DISTANCE commits)"
cat > "$VERSION_FILE" <<EOF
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

# ── delta freshness ────────────────────────────────────────────────────────
# Rebuilding is also what publishes the delta: main carries the current
# ci/fork-maintenance.yml and nix/release-version.nix only if it was rebuilt
# after either last changed. Reusing main while the delta has moved would leave
# an edit to it inert on maintenance until upstream happens to advance, so
# compare the content directly. A delta file main does not have at all also
# counts as stale.
#
# Publishing a changed delta means the force-push modifies a workflow file,
# which GitHub refuses for the default GITHUB_TOKEN (it has no `workflows`
# permission). That case now fails the run at the push instead of silently
# reusing a stale main; a token allowed to update workflow files publishes it.
DELTA_STALE=0
if ! git show "$MAIN:.github/workflows/fork-maintenance.yml" 2>/dev/null | cmp -s - "$DELTA_WORKFLOW"; then
  DELTA_STALE=1
  note "delta      stale (main does not carry $DELTA_WORKFLOW)"
elif ! git show "$MAIN:nix/release-version.nix" 2>/dev/null | cmp -s - "$VERSION_FILE"; then
  DELTA_STALE=1
  note "delta      stale (main does not carry the current release version)"
else
  note "delta      matches main"
fi

# ── rebuild main (or reuse the current one) ─────────────────────────────────
# Never exit early here: patches may still be stale relative to main even when
# upstream has not moved, and the workflow needs INTEGRATION_SHA on every run.
if [ "$LAST" = "$UP" ] && [ "$DELTA_STALE" = "0" ]; then
  log "upstream unchanged — reusing main $MAIN"
  NEWMAIN="$MAIN"
else
  if [ "$LAST" = "$UP" ]; then
    log "delta changed — rebuilding main on $UP"
  else
    log "rebuild main on $UP"
  fi
  git checkout -q --detach "$UP"
  git rm -r -q .github/workflows 2>/dev/null || true
  mkdir -p .github/workflows nix
  cp "$DELTA_WORKFLOW" .github/workflows/fork-maintenance.yml
  cp "$VERSION_FILE" nix/release-version.nix
  git add -A
  run git commit -q -m "chore(ci): rebuild maintenance delta on upstream $UP

Delta applied to a fresh upstream tree rather than rebased onto it, so
upstream edits to workflow files can never conflict with this commit.

Upstream: $UP"
  NEWMAIN=$(git rev-parse HEAD)
  git branch -f main "$NEWMAIN"
  run git push --force-with-lease="refs/heads/main:$MAIN" "$ORIGIN" main:main
  echo "- main: $MAIN -> $NEWMAIN (upstream $UP)" >> "$SUMMARY"
fi

# ── rebase every patch onto the rebuilt main ────────────────────────────────
log "rebase patches"
CLEAN_BRANCHES=()

while IFS=$'\t' read -r order slug branch; do
  ref="refs/remotes/origin/$branch"
  if ! git rev-parse --verify -q "$ref" >/dev/null; then
    note "$slug: branch $branch missing on fork — skipped"
    RESULT[$slug]="missing"
    continue
  fi
  OLD=$(git rev-parse "$ref")
  wt="$WT_ROOT/$slug"
  git worktree remove --force "$wt" 2>/dev/null || true
  # Replay onto the REBUILT main, not onto the bare upstream tip. GitHub
  # refuses a ref update made with a GitHub App token that would reintroduce
  # workflow files, so a patch branch must keep main's delta in its tree —
  # otherwise moving the ref from "delta applied" back to "upstream tree"
  # looks like creating 56 workflow files.
  git worktree add -q --detach "$wt" "$NEWMAIN"

  # Replay only this branch's OWN commits onto the upstream tip. A commit that
  # carries the `Upstream:` trailer is a maintenance-delta rebuild; replaying
  # one onto a main that already contains the delta conflicts with itself, so
  # those are filtered out here — and never land on a patch branch again.
  own=()
  while read -r c; do
    [ -z "$c" ] && continue
    # Skip maintenance-delta commits. Two tests because the very first delta
    # commit predates the trailer: it deleted upstream's workflows, and
    # replaying it is what makes GitHub reject the push ("GitHub App ...
    # without workflows permission").
    if [ -n "$(git log -1 --format='%(trailers:key=Upstream,valueonly)' "$c" | tr -d '\n')" ]; then
      continue
    fi
    if git diff-tree --no-commit-id --name-only -r "$c" | grep -q '^\.github/workflows/'; then
      continue
    fi
    own+=("$c")
  done < <(git rev-list --reverse --no-merges "$OLD" --not "$UP")

  if [ "${#own[@]}" -eq 0 ]; then
    note "$slug: no patch commits ahead of upstream — obsolete"
    RESULT[$slug]="obsolete"
    git worktree remove --force "$wt" 2>/dev/null || true
    continue
  fi

  if ( cd "$wt" && git checkout -q -B "replay-$slug" && git cherry-pick "${own[@]}" >/dev/null 2>&1 ); then
    NEW=$( cd "$wt" && git rev-parse HEAD )
    note "$slug: clean ($OLD -> $NEW, ${#own[@]} commit(s))"
    run git push --force-with-lease="refs/heads/$branch:$OLD" "$ORIGIN" "$NEW:refs/heads/$branch"
    git update-ref "$ref" "$NEW"
    RESULT[$slug]="clean"
    CLEAN_BRANCHES+=("$branch")
  else
    files=$( cd "$wt" && git diff --name-only --diff-filter=U | paste -sd, - || true )
    ( cd "$wt" && git cherry-pick --abort >/dev/null 2>&1 || true )
    note "$slug: CONFLICT (${files:-unknown})"
    RESULT[$slug]="conflict"
    CFILES[$slug]="$files"
    CONFLICT_FILES+=("$slug:$files")
  fi
  git worktree remove --force "$wt" 2>/dev/null || true
done < <(jq -r '.patches[] | select(.status=="active") | [.order,.slug,.branch] | @tsv' "$MAINT_DIR/manifest.json" | sort -n)

# ── rebuild integration ─────────────────────────────────────────────────────
log "rebuild integration"
git worktree remove --force "$WT_ROOT/integration" 2>/dev/null || true
git worktree add -q -B integration "$WT_ROOT/integration" "$NEWMAIN"
applied=0
for branch in "${CLEAN_BRANCHES[@]:-}"; do
  [ -z "$branch" ] && continue
  slug=${branch#patch/}
  if ( cd "$WT_ROOT/integration" && git merge --no-ff -q -m "merge patch: $slug" "origin/$branch" >/dev/null 2>&1 ); then
    applied=$((applied+1))
  else
    note "integration: merge of $branch failed — excluding"
    ( cd "$WT_ROOT/integration" && git merge --abort >/dev/null 2>&1 || true )
    RESULT[$slug]="integration-merge-failed"
  fi
done
INTEG=$( cd "$WT_ROOT/integration" && git rev-parse HEAD )
OLD_INTEG=$(git rev-parse -q --verify refs/remotes/origin/integration || true)
INTEG_CHANGED=0
if [ "$INTEG" = "$OLD_INTEG" ]; then
  note "integration unchanged ($INTEG)"
else
  INTEG_CHANGED=1
  run git push --force-with-lease="refs/heads/integration:${OLD_INTEG:-}" "$ORIGIN" "$INTEG:refs/heads/integration"
  note "integration: ${OLD_INTEG:-<new>} -> $INTEG ($applied patch(es))"
fi

# ── pin the integration tip ────────────────────────────────────────────────
# integration is rebuilt and force-pushed on every run, so a commit that only
# the branch points at goes unreachable at the next rebuild and GitHub garbage
# collects the object. A flake input that locked such a rev then fails with
# 404 on /archive/<rev>.tar.gz, which is how a host's autoUpgrade breaks a day
# or two after the pin was written. Publish an immutable tag per tip so every
# rev a consumer can lock stays reachable for as long as the tag exists.
# Tag names embed the short sha, so an existing tag always names this commit.
PIN_TAG="pin/integration-${INTEG:0:12}"
if git ls-remote --exit-code --tags "$ORIGIN" "refs/tags/$PIN_TAG" >/dev/null 2>&1; then
  note "pin tag $PIN_TAG already published"
else
  # tag.gpgsign is enabled globally by the workflow; a signed tag needs a
  # message, and these pins only need to hold the object, so force a
  # lightweight tag instead of failing on a missing tag message.
  run git -c tag.gpgsign=false tag -f "$PIN_TAG" "$INTEG"
  # A failed tag push must not fail the sync: the integration push already
  # landed and the CI gate runs on that sha. The next run retries this tag.
  if run git push "$ORIGIN" "refs/tags/$PIN_TAG"; then
    note "pin tag $PIN_TAG -> ${INTEG:0:12}"
  else
    note "warning: could not publish $PIN_TAG — retrying on the next run"
  fi
fi
echo "- integration: $INTEG ($applied patch(es) applied)" >> "$SUMMARY"

# ── summary ─────────────────────────────────────────────────────────────────
log "result"
{
  echo ""
  echo "| patch | result |"
  echo "|---|---|"
  for slug in "${!RESULT[@]}"; do echo "| $slug | ${RESULT[$slug]} |"; done
} >> "$SUMMARY"

for entry in "${CONFLICT_FILES[@]:-}"; do
  [ -n "$entry" ] && printf 'CONFLICT %s\n' "$entry"
done

failed=0
for slug in "${!RESULT[@]}"; do
  case "${RESULT[$slug]}" in clean|obsolete) ;; *) failed=$((failed+1)) ;; esac
done
if [ "$failed" -gt 0 ]; then
  printf '!! %s patch(es) not applied — integration is INCOMPLETE\n' "$failed"
fi

echo "PATCHES_FAILED=$failed"
echo "INTEGRATION_CHANGED=$INTEG_CHANGED"
echo "INTEGRATION_SHA=$INTEG"
echo "UPSTREAM_SHA=$UP"
echo "VERSION=$REL_VERSION"

# ── issue bookkeeping ───────────────────────────────────────────────────────
# One issue per conflicting patch, plus a dashboard. Skipped in dry-run so a
# rehearsal never touches the tracker.
if [ "$DRY_RUN" != "1" ] && [ "${ISSUES:-1}" = "1" ] && command -v gh >/dev/null 2>&1; then
  results="$WT_ROOT/sync-results.tsv"
  : > "$results"
  for slug in "${!RESULT[@]}"; do
    printf '%s\t%s\t%s\n' "$slug" "${RESULT[$slug]}" "${CFILES[$slug]:-}" >> "$results"
  done
  bash "$MAINT_DIR/bin/issues.sh" "$results" "$UP" "$INTEG" \
    || note "issues: bookkeeping failed (run continues; tracker may be stale)"
fi
