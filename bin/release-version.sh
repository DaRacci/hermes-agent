#!/usr/bin/env bash
# Print the newest stable upstream release tag, its version core, and how far
# the upstream tip is past it.
#
# Why this exists: upstream keeps no version in the tree. pyproject.toml says
# 0.0.0, hermes_cli/__init__.py's __release_date__ is a stale calendar date,
# and the release tag is the only place the number actually lives. The Nix
# package therefore has to be told a version, and the fork tells it the newest
# stable tag it is building on top of.
#
# sync.sh and publish-delta.sh stamp the output into nix/release-version.nix,
# which nix/mkHermesAgent.nix passes to nix/hermes-agent.nix.
#
# Stable tags are `vX.Y.Z` with a major of at most three digits — the same
# shape hermes_cli/update_channel.py's STABLE_TAG_RE enforces. The three-digit
# cap is load-bearing: the retired CalVer tags (v2026.9.24) would otherwise
# sort above every real release. `rc.*-v...` and `canary.*-v...` tags are
# deliberately excluded; a release candidate is not what a stable build is.
#
# Usage: bin/release-version.sh [upstream-remote] [tip-sha]
#   The remote must already have its v* tags fetched (sync.sh does).
# Output: one key=value per line — TAG, VERSION, DISTANCE.
set -euo pipefail

UPSTREAM=${1:-${UPSTREAM:-upstream}}
TIP=${2:-}

if [ -z "$TIP" ]; then
  TIP=$(git rev-parse "$UPSTREAM/main")
fi

STABLE_RE='^v(0|[1-9][0-9]{0,2})\.[0-9]+\.[0-9]+$'
TAG=$(git tag -l 'v*' | grep -E "$STABLE_RE" | sort -V | tail -1 || true)
if [ -z "$TAG" ]; then
  printf 'release-version: no stable vX.Y.Z tag in this clone — fetch %s tags first\n' "$UPSTREAM" >&2
  exit 3
fi

VERSION=${TAG#v}
DISTANCE=$(git rev-list --count "$TAG..$TIP")

printf 'TAG=%s\nVERSION=%s\nDISTANCE=%s\n' "$TAG" "$VERSION" "$DISTANCE"
