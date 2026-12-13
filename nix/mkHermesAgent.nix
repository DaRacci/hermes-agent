# nix/mkHermesAgent.nix — the one place the package's input wiring lives
#
# `nix/packages.nix` builds through this, and so does any downstream flake
# (`flake.lib.mkHermesAgent`), so the fork and its consumers cannot drift
# into two different wiring sets.
#
# Flake-level, not perSystem: `inputs'` only exists inside perSystem, so each
# flake input is resolved for the caller's system here.
#
# NO IFD. `src` is a source tree — the flake's own source by default, or a
# caller's `builtins.path` of an already-patched checkout — so nothing below
# reads or imports from a derivation. A `patches` argument would force a
# build to learn the version, which is the wall nix-config already hit.
#
# The version is read from `nix/release-version.nix` in that source tree, not
# from a derivation: upstream keeps no version in the tree, so this fork's sync
# stamps the newest stable upstream tag there.
{ inputs }:
{
  pkgs,
  # Source tree to build. A flake set (the default) carries provenance;
  # a plain path carries none and gets the neutral values.
  src ? inputs.self,
  # The optional groups this variant ships; the user's additions go on top.
  defaultDependencyGroups ? [ ],
  extraDependencyGroups ? [ ],
  extraPythonPackages ? [ ],
  # Release identity. Null means "take nix/release-version.nix from `src`",
  # which is what sync.sh writes; an explicit value wins. A source tree with no
  # such file is an untouched upstream checkout and keeps upstream's 0.0.0.
  version ? null,
  # Commits since the release tag, for the "+N.g<sha>" display version. Null
  # means "take the file's value, but only when the build knows its revision".
  distance ? null,
}:
let
  # Provenance for install-stamp.json. `inputs.self` exposes these as
  # top-level attributes (sourceInfo is only a store path, not a record); a
  # plain path exposes none, so every field falls back to its
  # hermes-agent.nix default rather than inventing a sentinel that could be a
  # real value. A flake URL's requested ref is not exposed as self.ref once
  # Nix resolves it to an immutable source, so `branch` is normally null for
  # remote flakes.
  source = if builtins.isAttrs src then src else { };
  dirtyRevision = source.dirtyRev or null;
  rev =
    source.rev or (if dirtyRevision != null then builtins.substring 0 40 dirtyRevision else null);
  rawRef = source.ref or null;
  branch = if rawRef != null then builtins.replaceStrings [ "refs/heads/" ] [ "" ] rawRef else null;
  dirty = dirtyRevision != null;
  lastModified = source.lastModified or null;

  # Release identity written by bin/sync.sh from the newest stable upstream
  # tag. Importing a source file carries no derivation, so the "no IFD" rule
  # above still holds. A source tree without the file is an untouched upstream
  # checkout: it keeps upstream's placeholder instead of inventing a number.
  release =
    let
      file = "${toString src}/nix/release-version.nix";
    in
    if builtins.pathExists file then import file else { };
  resolvedVersion = if version != null then version else release.version or "0.0.0";
  # hermes-agent.nix throws on a non-zero distance without an exact revision,
  # and a plain-path source has none, so the file's distance only counts when
  # the build actually knows the commit it is describing.
  resolvedDistance =
    if distance != null then
      distance
    else if rev != null then
      release.distance or 0
    else
      0;

  # pm/lock.json translated into one derivation per tool. callPackage adds
  # .override/.overrideDerivation to the returned SET, so keep only the real
  # derivations.
  pmPackages = pkgs.lib.filterAttrs (_: pkgs.lib.isDerivation) (
    pkgs.callPackage "${src}/nix/pm-packages.nix" { }
  );
in
pkgs.callPackage "${src}/nix/hermes-agent.nix" {
  inherit (inputs) uv2nix pyproject-nix pyproject-build-systems;
  inherit pmPackages;

  # Passed explicitly so `override (prev: ...)` sees them: an argument default
  # never lands in `prev`, so a function-form override that appends to
  # `prev.extraDependencyGroups` would hit a missing attribute.
  inherit
    defaultDependencyGroups
    extraDependencyGroups
    extraPythonPackages
    rev
    branch
    dirty
    lastModified
    ;

  # Release identity, resolved above from nix/release-version.nix unless the
  # caller passed one. `version` is what install-stamp.json reports as
  # baseVersion, so it is the number plugin minimum-version gates compare.
  version = resolvedVersion;
  distance = resolvedDistance;
}
