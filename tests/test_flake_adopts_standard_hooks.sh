#!/usr/bin/env bash
# The flake's hook set is the NAMED mcl standard hook set (`mcl-standard-hooks`,
# devops-modules `git-hooks/standard-hooks.nix`), merged with this repository's
# own checks, not a per-repository enumeration of a few hooks.
#
# Asserted against the evaluated flake (`checks.<system>.pre-commit`, the hook
# set `nix flake check` runs and git-hooks.nix generates its config from):
#
#   * flake.lock pins the set's source as a non-flake devops-modules input at a
#     full commit sha, so the set cannot change under this repository without a
#     commit here;
#   * every member of the set at that pin is enabled, read from the pinned
#     `standard-hooks.nix` itself, so a member added there is checked here
#     without editing this test; the members known today are a floor, so a pin
#     whose set came back empty cannot pass;
#   * the committed-binaries tier keeps its strict defaults: the 1024 KB ceiling
#     on added files and the `.ct` recording ban for both container shapes;
#   * the repository's own checks are still there: `check-merge-conflicts` and
#     the unfiltered `just lint`, whose hook sandbox carries every tool the
#     recipe runs (just, nim, nixfmt, markdownlint-cli2, bash, coreutils, git).
#
# Extra arguments for `nix eval` (for example `--override-input ...`) can be
# passed in NIX_FLAKE_ARGS.
#
#   bash tests/test_flake_adopts_standard_hooks.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
read -r -a flake_args <<<"${NIX_FLAKE_ARGS:-}"
nix_eval() { nix --extra-experimental-features 'nix-command flakes' eval "$@"; }

system="$(nix_eval --raw --impure --expr builtins.currentSystem)"

# The pinned source of the set, from flake.lock.
pin="$(nix_eval --raw --impure --expr "
  let
    lock = builtins.fromJSON (builtins.readFile $REPO/flake.lock);
    rootInputs = lock.nodes.\${lock.root}.inputs;
    node = if rootInputs ? standard-hooks-src
      then lock.nodes.\${rootInputs.standard-hooks-src} else null;
    l = if node == null then { } else node.locked;
    ok = node != null && (node.flake or true) == false
      && (l.type or \"\") == \"github\" && (l.owner or \"\") == \"metacraft-labs\"
      && (l.repo or \"\") == \"devops-modules\"
      && builtins.match \"[0-9a-f]{40}\" (l.rev or \"\") != null;
  in if ok then l.rev else \"\"
")"

# The members of the named set at that pin. `standard-hooks.nix` returns an
# attribute set whose names are fixed before any value is forced, so its names
# are read without evaluating a single hook.
members='[ ]'
if [ -n "$pin" ]; then
  members="$(nix_eval --json --impure --expr "
    let
      src = builtins.fetchGit {
        url = \"https://github.com/metacraft-labs/devops-modules\";
        rev = \"$pin\";
        shallow = true;
      };
    in builtins.attrNames (import (src + \"/git-hooks/standard-hooks.nix\") {
      pkgs = { }; lib = { }; inherit src;
    })
  ")"
fi

failures="$(nix_eval --json "${flake_args[@]}" "$REPO#checks.$system.pre-commit.config.hooks" \
  --apply "hooks:
    let
      pin = \"$pin\";
      named = builtins.fromJSON ''$members'';
      floor = [
        \"ban-added-ct-recordings\" \"check-added-large-files\" \"editorconfig-checker\"
        \"end-of-file-fixer\" \"nixfmt\" \"prettier\" \"terraform-format\"
      ];
      own = [ \"check-merge-conflicts\" \"lint\" ];
      enabled = n: hooks ? \${n} && hooks.\${n}.enable;
      lintPkgs = if hooks ? lint then map (p: p.name) (hooks.lint.extraPackages or [ ]) else [ ];
      lintTools = [ \"bash\" \"coreutils\" \"git\" \"just\" \"markdownlint-cli2\" \"nim\" \"nixfmt\" ];
      # A package name carrying the tool as a whole dash-separated word:
      # nim is TARGET-nim-wrapper-VERSION, bash is bash-interactive-VERSION.
      hasTool = t: builtins.any (n: builtins.match \"(.*-)?\${t}(-.*)?\" n != null) lintPkgs;
      check = cond: msg: if cond then [ ] else [ msg ];
    in
      check (pin != \"\") \"flake.lock pins no non-flake metacraft-labs/devops-modules input 'standard-hooks-src' at a full sha\"
      ++ builtins.concatMap (n: check (enabled n) \"member of the named standard set not enabled: \${n}\") (named ++ floor)
      ++ builtins.concatMap (n: check (enabled n) \"repository check not enabled: \${n}\") own
      ++ check (enabled \"check-added-large-files\" && hooks.check-added-large-files.args == [ \"--maxkb=1024\" ])
        \"check-added-large-files does not run with exactly --maxkb=1024\"
      ++ check (enabled \"ban-added-ct-recordings\" && hooks.ban-added-ct-recordings.files == \"\\\\.ct(\$|/)\")
        \"ban-added-ct-recordings does not cover both .ct container shapes\"
      ++ check (enabled \"lint\" && hooks.lint.entry == \"just lint\" && hooks.lint.pass_filenames == false)
        \"the lint hook is not the unfiltered 'just lint'\"
      ++ builtins.concatMap (t: check (hasTool t) \"the lint hook sandbox lacks \${t}\") lintTools
  ")"

if [ "$failures" != "[]" ]; then
  echo "FAIL: the flake's hook set is not the named mcl standard set plus this repository's checks:" >&2
  printf '%s\n' "$failures" | tr -d '[]' | tr ',' '\n' | sed 's/^ *"\(.*\)"$/  - \1/' >&2
  exit 1
fi
echo "PASS: checks.$system.pre-commit runs the named standard set at devops-modules $pin, check-merge-conflicts and just lint"
