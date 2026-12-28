## Justfile - isonim-tui-serve.

set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

# `{{rq}}`: the RunQuota bridge (see runquota.just). Every heavy command in a
# recipe that does not go through `repro` is prefixed with it, so it takes a
# lease from the host's shared budget; it is empty where RunQuota is absent.
import 'runquota.just'

alias t := test
alias fmt := format

src-paths := "--path:src --path:tests"
nim-flags := "--styleCheck:usages --styleCheck:error"

# EVERY runnable suite under tests/. A name missing from this list is a
# suite that the direct recipes (`_matrix`, `lint-nim`) never run, and
# `repro.nim`'s `serveTestSpecs` must name the same suites, or `just test`
# never runs it either. The two round-trip suites below had been absent
# since they were written, so no gate had ever executed them; keep this
# list, `serveTestSpecs` and `tests/` in step whenever a suite is added.
tests := "tests/test_serve_packet_framing.nim tests/test_serve_wsframe_round_trip.nim tests/test_serve_element_tree_roundtrip.nim tests/test_serve_select_story_roundtrip.nim tests/test_checks_for_windows.nim tests/test_token_file.nim tests/test_serve_child_pipe.nim tests/test_serve_caps_declaration.nim tests/test_serve_packet_bridge.nim tests/test_serve_bridge_child_io.nim tests/test_serve_binds_loopback_by_default.nim tests/test_listen_failure_frees_socket.nim tests/test_serve_refuses_foreign_origin.nim tests/test_serve_launch_token.nim tests/test_serve_bounded_request_body.nim tests/test_serve_cli_option_values.nim tests/test_nimcache_is_worktree_local.nim tests/test_no_legacy_isonim_apis.nim tests/test_no_private_spec_citations.nim"

# Build through the Reprobuild graph (`repro.nim`), which leases every action
# from the host's RunQuota budget: the server (`test-logs/isonim_tui_serve`),
# the `echo_packet_app` fixture (`tests/echo_packet_app`), and every suite in
# both profiles `just test` runs. CI runs the same command.
build:
    repro build

# Run every suite through the Reprobuild graph (`repro test`): each suite in
# `tests` at `--mm:orc --threads:on` with `-d:release` and with `-d:debug`,
# the two points the former `test-orc` recipe ran. The style gate
# (`--styleCheck:usages --styleCheck:error`) comes from `config.nims`. CI runs
# the same command.
test:
    repro test

test-unit:
    @mkdir -p test-logs
    @for t in tests/test_serve_packet_framing.nim tests/test_serve_wsframe_round_trip.nim \
              tests/test_serve_element_tree_roundtrip.nim tests/test_serve_select_story_roundtrip.nim; do \
      echo "[unit] $t"; \
      {{rq}} nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
          -r $t 2>&1 | tee -a test-logs/test-unit.log; \
    done

test-integration:
    @mkdir -p test-logs
    @for t in tests/test_serve_packet_bridge.nim tests/test_serve_bridge_child_io.nim \
              tests/test_serve_binds_loopback_by_default.nim \
              tests/test_listen_failure_frees_socket.nim \
              tests/test_serve_cli_option_values.nim; do \
      echo "[integration] $t"; \
      {{rq}} nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
          -r $t 2>&1 | tee -a test-logs/test-integration.log; \
    done

# The orc release and debug points, compiled and run directly (no graph).
# `just test` runs the same two points through `repro test`.
test-orc:
    just _matrix orc release on
    just _matrix orc debug on

# Every suite in `tests` at the release and debug points, run directly with
# the compiler in the dev shell (no `repro` needed): the matrix the former
# `just test` ran. CI's nix-flavour `test` job runs it; each compile and run
# takes a RunQuota lease through `_matrix`'s `{{rq}}`.
test-matrix: test-orc

test-arc:
    just _matrix arc release on

test-refc:
    just _matrix refc release on

test-threads-off:
    just _matrix orc release off

test-all: test-orc test-arc test-refc test-threads-off

# The binaries the Playwright suite spawns: the server at
# `test-logs/isonim_tui_serve` and the hosted-app fixture next to its source
# (`tests/echo_packet_app`). The Nim bridge suites compile the fixture on
# demand, but the browser suite does not, so without it the suite stops at
# "fixture not found" and never reaches an assertion. `just build` builds the
# same two through the graph; this recipe needs only the dev shell.
e2e-binaries:
    @mkdir -p test-logs
    {{rq}} nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
        -o:test-logs/isonim_tui_serve src/isonim_tui_serve.nim 2>&1 | tee test-logs/e2e-binaries.log
    {{rq}} nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
        -o:tests/echo_packet_app tests/echo_packet_app.nim 2>&1 | tee -a test-logs/e2e-binaries.log

# Install the Playwright suite's npm dependencies. In the dev shell on Linux,
# `@playwright/test` is pinned to the nixpkgs playwright-driver version the
# shell exports (PLAYWRIGHT_NIX_VERSION), so it finds the browsers the store
# has; elsewhere the suite's own version is installed and Chromium downloaded.
e2e-deps:
    #!/usr/bin/env bash
    set -euo pipefail
    cd tests/e2e
    if [ -n "${PLAYWRIGHT_NIX_VERSION:-}" ]; then
      {{rq}} npm install --no-audit --no-fund --no-save "@playwright/test@${PLAYWRIGHT_NIX_VERSION}"
    else
      {{rq}} npm install --no-audit --no-fund
      {{rq}} npx playwright install chromium
    fi

# Run the Playwright browser e2e suite (run `just e2e-deps` once first).
# `--workers=1` is the suite's own setting (playwright.config.ts), stated on
# the command line so the RunQuota adapter keeps it instead of widening it.
test-e2e: e2e-binaries
    cd tests/e2e && {{rq}} npx playwright test --workers=1

_matrix mm mode threads:
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[{{mm}}/{{mode}}/threads:{{threads}}] $t"; \
      {{rq}} nim c {{nim-flags}} {{src-paths}} \
        --mm:{{mm}} -d:{{mode}} --threads:{{threads}} \
        -r $t 2>&1 | tee -a test-logs/{{mm}}-{{mode}}-threads-{{threads}}.log; \
    done

lint: lint-nim lint-nix lint-markdown

lint-nim:
    @mkdir -p test-logs
    {{rq}} nim check {{nim-flags}} {{src-paths}} --mm:orc src/isonim_tui_serve.nim 2>&1 | tee test-logs/lint-nim.log
    @for t in {{tests}}; do \
      echo "Checking $t"; \
      {{rq}} nim check {{nim-flags}} {{src-paths}} --mm:orc --threads:on $t 2>&1 | tee -a test-logs/lint-nim.log; \
    done

lint-nix:
    nixfmt --check flake.nix

# Run through the recipe shell (`set shell`), not a `#!/usr/bin/env` shebang:
# the lint hook runs this recipe in the `nix flake check` sandbox, which has no
# /usr/bin/env.
lint-markdown:
    command -v markdownlint-cli2 >/dev/null
    documents=(); \
    while IFS= read -r -d '' document; do \
      documents+=("$document"); \
    done < <(git ls-files -z -- '*.md'); \
    if (( ${#documents[@]} == 0 )); then \
      echo "No tracked Markdown documents" >&2; \
      exit 1; \
    fi; \
    markdownlint-cli2 "${documents[@]}"

format: format-nim format-nix

format-nim:
    @if command -v nimpretty >/dev/null 2>&1; then \
      nimpretty src/isonim_tui_serve.nim src/isonim_tui_serve/*.nim tests/*.nim; \
    else \
      echo "nimpretty not available; skipping Nim formatting"; \
    fi

format-nix:
    nixfmt flake.nix

bump-version version:
    sed -i 's/^version[[:space:]]*=.*/version       = "{{version}}"/' isonim_tui_serve.nimble

bench *FLAGS:
    @echo "isonim-tui-serve has no benchmark suite yet — bridge throughput will land in a follow-up milestone."

bench-quick:
    just bench --quick

clean:
    rm -rf test-logs nim-cache

# Entering the dev shell from another git repository must write nothing there.
# Runs `nix develop`, so it is not part of the in-shell test recipes.
test-dev-shell:
    bash tests/test_dev_shell_writes_nothing_elsewhere.sh

# The flake's hook set (`checks.<system>.pre-commit`) is the named mcl standard
# set pinned in flake.lock plus check-merge-conflicts and `just lint`, and the
# lint hook's sandbox carries the tools the recipe runs. Evaluates the flake,
# so it is not part of the in-shell test recipes.
test-hooks:
    bash tests/test_flake_adopts_standard_hooks.sh

# The gate for the `{{rq}}` bridge: every bridged recipe above takes a lease
# for each heavy command, and two sessions at once stay inside one budget
# (`tests/test_runquota_bridge.sh`, with stand-in tools and a private
# RunQuota daemon); then the same run with `{{rq}}` stripped from the
# Justfile, which must fail. Needs `runquota` with the `run` verb and
# `runquotad` on PATH (or in RUNQUOTA_BIN_DIR).
test-runquota-bridge:
    bash tests/test_runquota_bridge.sh --require
    bash tests/test_runquota_bridge.sh --require --mutate-drop-bridge
