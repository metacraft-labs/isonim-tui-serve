## Reprobuild project file for isonim-tui-serve.
##
## **Typed-Cross-Project-Deps rollout leaf.** ``isonim-tui-serve`` is the
## WebSocket bridge for isonim-tui's M26 packet driver — a hand-rolled
## RFC 6455 frame codec (``src/isonim_tui_serve/wsframe.nim``), a
## self-contained D/M/P packet codec (``src/isonim_tui_serve/packet.nim``),
## a story-dispatch overlay on that transport
## (``src/isonim_tui_serve/story_dispatch.nim``), and the async server that
## bridges a hosted TUI child process to a browser tab
## (``src/isonim_tui_serve.nim``).
##
## Despite its name, this repo is a **pure-Nim LEAF**, not a cross-repo
## consumer. Its nimble file only ``requires "nim >= 2.0.0"``; every
## importable module lives under this repo's own ``src/`` tree, and every
## test ``import isonim_tui_serve`` (the umbrella at ``src/isonim_tui_serve.nim``
## which re-exports ``packet``, ``wsframe`` and ``story_dispatch``). No test
## or source file imports a workspace SIBLING — the packet wire shape is a
## SELF-CONTAINED re-implementation of what ``isonim-tui``'s
## ``web_driver.nim`` speaks (documented deliberately in ``AGENTS.md``:
## "Self-contained packet codec … the same D/M/P wire shape"), NOT a
## build-time ``import`` of that repo. So the ``uses:`` block is just the
## toolchain floor — there is no ``uses: "<sibling>"`` edge and the lock is
## self-only.
##
## A Mode 1 / Mode 3 hybrid of Reprobuild's project conventions (Mode 1:
## the directory layout is the manifest; Mode 3: a small curated
## ``repro.nim`` declares the package and its dependency graph and leaves
## the rest to convention), modelled on the
## canonical ``runquota/repro.nim`` and the just-landed
## ``nim-pty/repro.nim`` / ``nim-libvterm/repro.nim`` /
## ``nim-stackable-hooks/repro.nim`` leaf recipes:
##
## * Declares the upstream tool floor via ``uses:`` so any future consumer
##   picks up the same toolchain the nimble file's
##   ``requires "nim >= 2.0.0"`` implies.
## * Declares ``library isonim_tui_serve`` so a consumer can express a
##   workspace dependency on this repo. The importable umbrella is
##   ``src/isonim_tui_serve.nim`` (consumers ``import isonim_tui_serve``); the
##   submodules under ``src/isonim_tui_serve/`` are importable too.
## * Emits, per runnable test file under ``tests/``, a BUILD edge
##   (``buildNimUnittest.build``) that compiles ``build/test-bin/<stem>`` and
##   an EXECUTE edge (``edge.testBinary.run``) that runs it — Reprobuild's
##   two-edge test template. BUILD halves collect into ``test-builds``;
##   EXECUTE halves collect into ``test`` so ``repro build test`` /
##   ``repro test`` materialise the runnable closure (each execute edge
##   transitively depends on its build edge).
##
## **Module search path + compile flags.** The ``Justfile`` supplies
## ``--path:src --path:tests`` on every ``nim c``. ``--path:src`` is
## load-bearing (``import isonim_tui_serve``); ``--path:tests`` is carried
## too (harmless — no test imports another test module, but it mirrors the
## repo's own invocation), so each BUILD edge passes
## ``paths = @["src", "tests"]``. ``src`` is added to ``extraInputs`` so the
## whole module tree is a declared input of every compile. The
## ``--styleCheck:usages --styleCheck:error`` gate is not a flag of the typed
## ``nim c`` calls; the repo-root ``config.nims`` switches it on for every
## compile in the checkout, so every edge here enforces it exactly as the
## ``Justfile``'s ``nim-flags`` do.
##
## **This graph is what ``just build`` and ``just test`` run** (they are
## ``repro build`` and ``repro test``), so it carries every leg the direct
## recipes ran, and must keep doing so:
##
## * ``just test`` was ``test-orc``: ``_matrix orc release on`` and
##   ``_matrix orc debug on`` over the ``Justfile``'s ``tests`` list. Each
##   suite therefore has TWO build/execute pairs here: the release point
##   (``--mm:orc -d:release --threads:on``, binary ``build/test-bin/<stem>``)
##   and the debug point (``--mm:orc -d:debug --threads:on``, binary
##   ``build/test-bin/<stem>_debug``, its own nimcache). ``--threads:on`` is
##   the wrapper's default ``threadsOn``.
## * ``just build`` compiled the server (``test-logs/isonim_tui_serve``),
##   every suite at the release point, and the ``echo_packet_app`` fixture
##   (``tests/echo_packet_app``). The server and fixture are ``nim.c`` edges
##   with those same outputs, because the Playwright suite spawns both from
##   those paths; a bare ``repro build`` builds them along with both profiles
##   of every suite (it leaves out only the ``test`` collection's execute
##   edges). They are also collected as ``e2e-binaries``.
##
## **Per-test platform gating.** Enumerating EVERY ``tests/*.nim`` and
## re-deriving each file's guards from its imports. ``serveTestSpecs``
## must name exactly the suites in the ``Justfile`` ``tests`` list: a suite
## missing here is one ``repro test`` never runs. (That list once omitted
## the two RS-M13 round-trip suites, which were included here; this list
## in turn omitted ``test_nimcache_is_worktree_local`` from the day it was
## added to the ``Justfile``, and ``test_serve_caps_declaration`` likewise.)
##
##   * ``test_serve_packet_framing`` / ``test_serve_wsframe_round_trip`` /
##     ``test_serve_element_tree_roundtrip`` / ``test_serve_select_story_roundtrip``
##     — pure ``unittest`` codec round-trips (``import std/[…] + isonim_tui_serve``,
##     no I/O, no OS ``when``). Compile + run to exit 0 on every host,
##     including this Linux host. Unconditionally in the graph.
##   * ``test_checks_for_windows`` — ``nim check`` of the library for a
##     Windows target, with ``std/posix`` replaced by a module that is an
##     error to import. It starts ``nim`` only and reads ``src`` at run time.
##     No OS gate; unpooled.
##   * ``test_token_file`` / ``test_serve_child_pipe`` — the token file and
##     the pipes of a hosted app, with the test program itself as the other
##     process. No OS gate: these two run the Windows code on Windows. They
##     start children, so they share the bridge test's capacity-1 pool.
##   * ``test_serve_packet_bridge`` — the end-to-end integration test. It
##     guards its single ``test`` body with
##     ``when defined(windows): skip() else: <real body>``, so it COMPILES
##     everywhere but only exercises the bridge on POSIX. The non-Windows
##     arm spawns a real ``echo_packet_app`` subprocess (compiling it on
##     first run via ``nim c``), binds an async server on an ephemeral
##     port, and drives a hand-rolled WebSocket client. On this Linux host
##     it runs the real round-trip to exit 0. It is in the graph
##     unconditionally (it compiles on all hosts; the in-``test`` guard is
##     the file's own concern, exactly as ``nim-pty``'s
##     ``test_pty_cross_platform`` handles its Windows arm).
##   * ``test_serve_bridge_child_io`` — the bridge's child-process contract
##     (stream integrity under a merged stderr, the stderr drain under a
##     flood, child reaping, ``Port(0)``, the in-memory static bundle).
##     Same shape as the bridge test: every ``test`` body is
##     ``when defined(windows): skip() else: <real body>``, so it compiles
##     everywhere and runs for real on POSIX, and it shares the bridge
##     test's capacity-1 pool because it too forks children and binds
##     sockets.
##   * ``test_serve_binds_loopback_by_default`` — the bind policy: the
##     loopback default read back from the bound socket, the refusal of a
##     non-loopback address without an authentication check, the check
##     gating plain and upgrade requests, and the CLI (compiled from ``src``
##     at run time). ``when defined(windows): skip()`` per socket test, like
##     the bridge suites, and in the same capacity-1 pool.
##   * ``test_listen_failure_frees_socket`` — a failed bind must close the
##     socket ``asynchttpserver.listen`` stored before ``bindAddr``. Counts
##     ``/proc/self/fd`` around several refused listens and one ``close``.
##     Holds a real port, so it shares the bridge pool.
##     ``when not defined(linux): skip()`` per test.
##   * ``test_serve_refuses_foreign_origin`` — the WebSocket ``Origin``
##     check: a raw upgrade against ``Port(0)`` whose ``Origin`` is not one
##     of the bridge's own (or listed in ``allowedOrigins``) is a 403
##     before the protocol switch, a same-origin upgrade and an upgrade
##     with no ``Origin`` are accepted, and ``authCheck`` still runs.
##     Binds a real socket and starts ``cat`` on an accepted upgrade, so it
##     shares the bridge pool. ``when defined(windows): skip()`` per test.
##   * ``test_serve_launch_token`` — the launch token on the upgrade: an
##     upgrade without this server's token, or with a wrong one, is a 401
##     before the protocol switch, one with it is accepted, and the token
##     composes with ``authCheck`` and the ``Origin`` check; then the CLI's
##     hand-off (``--token-file``, nothing on a pipe, the page URL on a
##     pseudo-terminal only). Binds real sockets, starts ``cat``, and
##     compiles and runs the CLI from ``src`` at run time, so it shares the
##     bridge pool and declares ``src``. ``when defined(windows): skip()``
##     per socket test.
##   * ``test_serve_bounded_request_body`` — request bodies within
##     ``MaxRequestBody``: chunked and ``Content-Length`` bodies past the
##     cap, and over-long chunk-size lines, are a 413 from the size alone;
##     bodies within it are served. Binds real sockets, and compiles and
##     runs the CLI from ``src`` at run time, so it shares the bridge pool
##     and declares ``src``. ``when defined(windows): skip()`` per test.
##   * ``test_serve_cli_option_values`` — the CLI's option values:
##     ``--port`` is a whole number from 0 to 65535, and ``--port``,
##     ``--address``, ``--static`` and ``--app`` with no value are refused
##     before anything listens. Compiles and runs the CLI from ``src`` at
##     run time and binds a socket for the accepted ports, so it shares
##     the bridge pool and declares ``src``. Runs on every host.
##   * ``test_nimcache_is_worktree_local`` — the worktree-local nimcache
##     contract of the repo-root ``config.nims``. It probes the real
##     compiler with ``nim dump`` (config evaluation only: no compile, no
##     socket, no child that outlives it) and checks that the binary was
##     itself compiled with a checkout-local nimcache, which the
##     ``buildNimUnittest`` edge satisfies by placing it under ``build/``.
##     No OS gate; unpooled.
##   * ``test_no_legacy_isonim_apis`` — the retired-API gate. It reads the
##     checkout's own sources and Markdown at run time (declared on its
##     execute edge as ``runtimeInputs``), opens no socket and starts no
##     child. No OS gate; unpooled.
##   * ``test_no_private_spec_citations`` — the public-citation gate. It
##     reads every text file of the checkout at run time (CI configuration
##     under ``.github/`` included, all declared as ``runtimeInputs``),
##     opens no socket and starts no child. No OS gate; unpooled.
##   * ``test_serve_caps_declaration`` — the client's capability declaration:
##     the ``caps|`` codec, and the declaration delivered through the real
##     bridge to the ``echo_packet_app`` fixture on every connection. It
##     binds sockets and starts the fixture (compiling it from ``src`` and
##     ``tests/echo_packet_app.nim`` at run time when they are newer), so it
##     is in the bridge pool and declares those as run-time inputs.
##   * ``echo_packet_app.nim`` — a runnable FIXTURE (``import isonim_tui_serve``,
##     a ``proc main()`` stdin/stdout echo child), NOT a ``suite`` test. It
##     is compiled on demand by the bridge suites at run time
##     (``nim c … -o:tests/echo_packet_app``) and is never listed in the
##     repo's ``tests`` set, so it has no execute edge. It does have a
##     ``nim.c`` BUILD edge, outside the ``test`` collection, because
##     ``just build`` has always compiled it for the Playwright suite. The
##     bridge suites rebuild it when ``echo_packet_app.nim`` is NEWER than
##     the binary, not merely when the binary is absent: it is gitignored
##     build output that survives a branch switch, so an absence check would
##     silently test a stale child.
##
## No test file in this repo is host-EXCLUSIVE to a non-Linux OS: every one
## either has no OS gate or an in-``test`` ``when defined(windows): skip()
## else: <real body>``, so every suite listed is in the Linux graph and there
## are no ``when defined(...)`` extraction gates needed on this host.
##
## **Subprocess serialization.** ``test_serve_packet_bridge`` forks a real
## child process, binds a real listening socket on a best-effort ephemeral
## port, and drives a live async WebSocket handshake with sub-second poll
## windows. Under a saturated host during the cross-repo rollout, running
## it concurrently with everything else starves the child + the async
## dispatcher and races the ephemeral-port pick. It is routed through a
## capacity-1 build pool so it runs with the scheduler headroom its
## fork+exec + socket timing needs. This changes ONLY scheduling — no
## ``check`` is skipped, relaxed, or removed; the test still runs in full
## to exit 0. The pure-codec execute edges and every BUILD (compile) edge
## stay unpooled and parallel.
##
## **Tool provisioning.** On Linux and macOS the tools come from ``PATH``:
## ``devEnv:`` activates the flake's dev shell, which puts ``nim`` and the C
## compiler there. Suites that run ``nim`` themselves to compile a fixture or
## the CLI need it at RUN time too. Windows has no flake shell, so the
## declared tools are realized from pinned archives instead of taken from
## whatever the machine has on ``PATH``.

import repro_project_dsl
import repro_dsl_stdlib/foreign_env

# ``ct_test_nim_unittest`` supplies the ``buildNimUnittest.build(...)``
# typed-tool used by every test BUILD edge and the ``edge.testBinary.run(...)``
# UFCS dispatch for the EXECUTE edges. It re-exports ``repro_project_dsl`` so
# the import order is unimportant. Like the ``nim-pty`` / ``nim-libvterm``
# leaf recipes this file does NOT import ``ct_test_runner_install`` (that
# module is engine-coupled and reprobuild-internal): the execute edges route
# through the engine's default direct-binary runner (run the binary, key on
# exit status), which is exactly the exit-0 verification this corpus needs —
# Nim ``unittest`` prints per-suite results and exits non-zero on failure.
import ct_test_nim_unittest

type
  ServeTestSpec = object
    ## One entry per runnable test file. ``source`` is the repo-relative
    ## ``.nim`` path; ``binary`` is the ``build/test-bin/<stem>`` output.
    ## ``pool`` names the serialization pool (empty = unpooled/parallel).
    source: string
    binary: string
    pool: string
    runtimeInputs: seq[string]
      ## Checkout paths the test reads at RUN time, declared on its
      ## execute edge (empty for a test that reads only its binary).
    declaresNim: bool
      ## Declares ``nim`` on the execute edge. An edge that declares a tool
      ## gets a ``PATH`` with the declared tools ONLY, so this is for a test
      ## that starts nothing but ``nim``. The bridge and CLI suites also need
      ## ``cat`` and a C compiler; they declare nothing and inherit ``PATH``.
    networkReason: string
      ## Why the execute edge declares network use (empty: its network stays
      ## closed). The declaration opens the network for the whole step.

const bridgePool = "isonim_tui_serve.bridge-serial"

const serveTestSpecs: seq[ServeTestSpec] = @[
  # Pure codec round-trips — no I/O, no OS gate. Run in parallel.
  ServeTestSpec(source: "tests/test_serve_packet_framing.nim",
    binary: "build/test-bin/test_serve_packet_framing", pool: ""),
  ServeTestSpec(source: "tests/test_serve_wsframe_round_trip.nim",
    binary: "build/test-bin/test_serve_wsframe_round_trip", pool: ""),
  ServeTestSpec(source: "tests/test_serve_element_tree_roundtrip.nim",
    binary: "build/test-bin/test_serve_element_tree_roundtrip", pool: ""),
  ServeTestSpec(source: "tests/test_serve_select_story_roundtrip.nim",
    binary: "build/test-bin/test_serve_select_story_roundtrip", pool: ""),
  # The Windows target: ``nim check`` with ``std/posix`` refused. Starts
  # ``nim`` only and reads ``src`` at run time.
  ServeTestSpec(source: "tests/test_checks_for_windows.nim",
    binary: "build/test-bin/test_checks_for_windows", pool: "",
    runtimeInputs: @["src"], declaresNim: true),
  # The token file and the hosted app's pipes, on every host, Windows
  # included. Each starts copies of itself, so both are in the bridge pool.
  ServeTestSpec(source: "tests/test_token_file.nim",
    binary: "build/test-bin/test_token_file", pool: bridgePool),
  ServeTestSpec(source: "tests/test_serve_child_pipe.nim",
    binary: "build/test-bin/test_serve_child_pipe", pool: bridgePool),
  # The ``caps|`` declaration: the codec, then the declaration delivered
  # through the real bridge to the fixture on every connection. Binds
  # sockets and starts the fixture (rebuilding it from ``src`` and its own
  # source when they are newer), so it is in the bridge pool and declares
  # what that rebuild reads.
  ServeTestSpec(source: "tests/test_serve_caps_declaration.nim",
    binary: "build/test-bin/test_serve_caps_declaration", pool: bridgePool,
    runtimeInputs: @["src", "tests/echo_packet_app.nim"]),
  # End-to-end bridge integration — spawns a real subprocess + async
  # server on an ephemeral port. Serialized through a capacity-1 pool so
  # its fork+exec + socket timing runs with headroom (no check weakened).
  # In-``test`` ``when defined(windows): skip() else: <body>`` — compiles
  # everywhere, runs the real round-trip on this POSIX host.
  ServeTestSpec(source: "tests/test_serve_packet_bridge.nim",
    binary: "build/test-bin/test_serve_packet_bridge", pool: bridgePool),
  # The bridge's child-process contract — stream integrity under a merged
  # stderr, the stderr drain under a flood, child reaping, ``Port(0)`` and
  # the in-memory static bundle. Spawns a real child and binds a real
  # socket, so it shares the bridge test's capacity-1 pool.
  ServeTestSpec(source: "tests/test_serve_bridge_child_io.nim",
    binary: "build/test-bin/test_serve_bridge_child_io", pool: bridgePool),
  # Where the server listens and who may talk to it: the loopback default
  # read back from the bound socket, the refusal of a non-loopback address
  # without an authentication check, and that check gating plain and
  # upgrade requests. Binds real sockets, starts a real child, and compiles
  # and runs the CLI from ``src`` (``nim`` at run time, like the fixture
  # above), so it shares the bridge pool and declares ``src`` as a run-time
  # input. It also listens on ``localhost``: glibc may look that name up by
  # connecting a socket to ``127.0.0.1`` port 0, which sends nothing. The
  # engine refuses that connect in a step with a closed network, so this
  # suite's two Linux steps (release, debug) run with the network open. Remove
  # ``networkReason`` here once the engine handles a loopback connect to
  # port 0.
  ServeTestSpec(source: "tests/test_serve_binds_loopback_by_default.nim",
    binary: "build/test-bin/test_serve_binds_loopback_by_default",
    pool: bridgePool, runtimeInputs: @["src"],
    networkReason: (when defined(linux):
      "looking up localhost connects to 127.0.0.1 port 0" else: "")),
  # A failed bind must close the socket ``asynchttpserver.listen`` stored
  # before ``bindAddr``. Counts ``/proc/self/fd`` around several refused
  # listens and one ``close`` (serial: it holds a real port).
  ServeTestSpec(source: "tests/test_listen_failure_frees_socket.nim",
    binary: "build/test-bin/test_listen_failure_frees_socket",
    pool: bridgePool),
  # A WebSocket upgrade from a foreign Origin is refused before the
  # protocol switch. Binds a real socket and starts ``cat`` when the
  # upgrade is accepted, so it shares the bridge pool.
  ServeTestSpec(source: "tests/test_serve_refuses_foreign_origin.nim",
    binary: "build/test-bin/test_serve_refuses_foreign_origin",
    pool: bridgePool),
  # The launch token on the WebSocket upgrade, and the CLI's hand-off of it.
  # Binds real sockets, starts ``cat`` on an accepted upgrade, and compiles
  # and runs the CLI from ``src`` (``nim`` at run time), so it shares the
  # bridge pool and declares ``src`` as a run-time input.
  ServeTestSpec(source: "tests/test_serve_launch_token.nim",
    binary: "build/test-bin/test_serve_launch_token",
    pool: bridgePool, runtimeInputs: @["src"]),
  # Request bodies within ``MaxRequestBody``. Binds real sockets and
  # compiles and runs the CLI from ``src`` (``nim`` at run time), so it
  # shares the bridge pool and declares ``src`` as a run-time input.
  ServeTestSpec(source: "tests/test_serve_bounded_request_body.nim",
    binary: "build/test-bin/test_serve_bounded_request_body",
    pool: bridgePool, runtimeInputs: @["src"]),
  # The CLI's option values: `--port` is a whole number from 0 to 65535,
  # and `--port`, `--address`, `--static` and `--app` with no value are
  # refused. Compiles and runs the CLI from `src` (`nim` at run time) and
  # binds a socket for the accepted ports, so it shares the bridge pool
  # and declares `src` as a run-time input.
  ServeTestSpec(source: "tests/test_serve_cli_option_values.nim",
    binary: "build/test-bin/test_serve_cli_option_values",
    pool: bridgePool, runtimeInputs: @["src"]),
  # The worktree-local nimcache contract (``config.nims``): probes the real
  # compiler with ``nim dump`` (config evaluation only, no compile, no
  # socket), and checks that this binary was itself compiled with a
  # checkout-local nimcache. No OS gate. Run in parallel.
  ServeTestSpec(source: "tests/test_nimcache_is_worktree_local.nim",
    binary: "build/test-bin/test_nimcache_is_worktree_local", pool: "",
    declaresNim: true),
  # The retired-API gate: reads the checkout's sources and Markdown at run
  # time (no socket, no child). No OS gate. Run in parallel.
  ServeTestSpec(source: "tests/test_no_legacy_isonim_apis.nim",
    binary: "build/test-bin/test_no_legacy_isonim_apis", pool: "",
    runtimeInputs: @["src", "tests", "static", "scripts", "README.md",
                     "AGENTS.md", "config.nims", "isonim_tui_serve.nimble",
                     "repro.nim"]),
  # The public-citation gate: reads every text file of the checkout at run
  # time (no socket, no child). No OS gate. Run in parallel.
  # Its inputs list each top-level entry of the checkout by hand: a new
  # top-level file or directory must be added here too, or a change to it
  # alone does not re-run the gate.
  ServeTestSpec(source: "tests/test_no_private_spec_citations.nim",
    binary: "build/test-bin/test_no_private_spec_citations", pool: "",
    runtimeInputs: @["src", "tests", "static", "scripts", ".github",
                     ".agents", ".editorconfig", ".envrc", ".gitignore",
                     ".pre-commit-config.yaml", "README.md", "AGENTS.md",
                     "Justfile", "runquota.just", "LICENSE", "config.nims",
                     "flake.nix", "flake.lock", "isonim_tui_serve.nimble",
                     "repro.nim", "repro.lock"]),
]

package isonim_tui_serve:
  devEnv:
    when not defined(windows):
      useFlakeDevShell()

  defaultToolProvisioning(when defined(windows): "tarball" else: "path")

  uses:
    # Toolchain floor — the PATH-resolvable binaries the build needs.
    # ``nim`` compiles every test binary (the ``buildNimUnittest.build``
    # edges below, matching the nimble file's ``requires "nim >= 2.0.0"``)
    # and is also invoked at RUN time by ``test_serve_packet_bridge`` to
    # compile its ``echo_packet_app`` fixture. Native Nim selects Clang on
    # Darwin and GCC elsewhere as the C back-end ``nim c`` shells out to and
    # links through; declare that actual backend so its identity and
    # executable directory reach each compile action under action-scoped
    # tool selection. Sufficient for the path-mode resolver under
    # ``nix develop``.
    "nim >=2.0"
    when defined(macosx):
      "clang"
    else:
      "gcc >=12"

  # Library declaration — the ``src/`` tree the tests put on ``--path`` is
  # importable when this package is consumed via ``uses: "isonim_tui_serve"``.
  # The umbrella is ``src/isonim_tui_serve.nim`` (it re-exports ``packet``,
  # ``wsframe`` and ``story_dispatch``); consumers ``import isonim_tui_serve``.
  library isonim_tui_serve

  build:
    # Two-edge test template: one compile BUILD edge + one EXECUTE edge per
    # runnable test file and per profile. BUILD halves collect into
    # ``test-builds`` (compile verification); EXECUTE halves collect into
    # ``test`` so ``repro test`` / ``repro build test`` materialise the
    # runnable closure.
    #
    # ``paths = @["src", "tests"]`` supplies ``--path:src --path:tests`` (the
    # ``Justfile`` bakes both in). ``src`` is an ``extraInput`` so the whole
    # module tree is a declared input of every compile.
    var testBuildActions: seq[BuildActionDef] = @[]
    var testExecuteActions: seq[BuildActionDef] = @[]

    # Capacity-1 pool serialising the subprocess/socket bridge suites, in
    # both profiles: a debug and a release run of the same suite would race
    # for the fixture binary they both rebuild on demand.
    let serialPool = buildPool(bridgePool, 1'u32)
    discard serialPool

    proc emitTestPair(source, binary, pool, profile: string;
                      runtimeInputs: seq[string]; declaresNim: bool;
                      networkReason: string;
                      buildActions, executeActions: var seq[BuildActionDef]) =
      ## ``profile`` is the ``-d:`` the ``Justfile``'s ``_matrix`` passes:
      ## ``release`` keeps ``binary`` as given, ``debug`` appends ``_debug``
      ## so the two binaries, their nimcaches (keyed on the binary's stem)
      ## and their action ids never collide.
      let profiledBinary =
        if profile == "release": binary
        else: binary & "_" & profile
      var lastSlash = -1
      for i in 0 ..< profiledBinary.len:
        if profiledBinary[i] == '/' or profiledBinary[i] == '\\':
          lastSlash = i
      let stem =
        if lastSlash >= 0: profiledBinary[lastSlash + 1 .. ^1]
        else: profiledBinary
      let edge = buildNimUnittest.build(
        source = source,
        binary = profiledBinary,
        defines = @[profile],
        paths = @["src", "tests"],
        mm = "orc",
        extraInputs = @["src"],
        actionId = "isonim_tui_serve.test_build." & stem)
      buildActions.add(edge.action)
      # ``registerImplicitName = false`` because the BUILD edge already owns
      # the binary basename as the implicit target name; the explicit
      # ``actionId`` is the execute edge's selector (two-edge shape).
      let executeEdge =
        if pool.len > 0:
          edge.testBinary.run(
            actionId = "isonim_tui_serve.test_execute." & stem,
            extraInputs = runtimeInputs,
            pool = pool,
            registerImplicitName = false)
        else:
          edge.testBinary.run(
            actionId = "isonim_tui_serve.test_execute." & stem,
            extraInputs = runtimeInputs,
            registerImplicitName = false)
      if declaresNim:
        appendRegisteredActionToolIdentityRefs(executeEdge.id, ["nim"])
      if networkReason.len > 0:
        withNetworkEscapeHatch(executeEdge, networkReason)
      executeActions.add(executeEdge)

    # ``just test`` ran ``_matrix orc release on`` and then
    # ``_matrix orc debug on``: both profiles, every suite.
    for profile in ["release", "debug"]:
      for spec in serveTestSpecs:
        emitTestPair(spec.source, spec.binary, spec.pool, profile,
          spec.runtimeInputs, spec.declaresNim, spec.networkReason,
          testBuildActions, testExecuteActions)

    # The two binaries ``just build`` has always produced besides the
    # suites, at the paths the Playwright suite spawns them from
    # (``tests/e2e/browser_e2e.spec.ts``): the server, and the hosted-app
    # fixture next to its source. Same flags as the ``Justfile``'s
    # ``nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on``
    # (the style gate comes from ``config.nims``). Each has its own nimcache
    # under ``build/``.
    let serverBinary = nim.c(
      source = "src/isonim_tui_serve.nim",
      binary = "test-logs/isonim_tui_serve",
      defines = @["release"],
      paths = @["src", "tests"],
      mm = "orc",
      threadsOn = true,
      nimcache = "build/nimcache/isonim_tui_serve",
      extraInputs = @["src"],
      actionId = "isonim_tui_serve.server_build")
    let fixtureBinary = nim.c(
      source = "tests/echo_packet_app.nim",
      binary = "tests/echo_packet_app",
      defines = @["release"],
      paths = @["src", "tests"],
      mm = "orc",
      threadsOn = true,
      nimcache = "build/nimcache/echo_packet_app",
      extraInputs = @["src"],
      actionId = "isonim_tui_serve.fixture_build")

    discard collect("test", testExecuteActions)
    discard collect("test-builds", testBuildActions)
    discard collect("e2e-binaries", @[serverBinary, fixtureBinary])
