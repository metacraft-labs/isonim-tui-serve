# isonim-tui-serve

WebSocket bridge for the M26 _packet driver_ in
[isonim-tui](../isonim-tui). Hosts a TUI app process and forwards
its `D`/`M`/`P` stdio packet stream to/from a browser tab running
[xterm.js](https://xtermjs.org/).

## What this library does

- Hand-rolled RFC 6455 WebSocket framing
  (`src/isonim_tui_serve/wsframe.nim`).
- **A bounded frame length.** The decoder reads a frame's length as
  the unsigned integer RFC 6455 §5.2 defines and accepts at most
  `MaxWsFramePayload`, 1 MiB (1,048,576 bytes), per frame. A frame
  whose header announces more, or whose 64-bit length has its most
  significant bit set, is refused from the header alone, before any
  of its payload is buffered: the frames before it are still
  forwarded, the bridge sends a Close frame with status 1009
  (message too big) and ends that connection, and goes on serving
  the others.
- **Defined opcodes and clear reserved bits only.** A frame whose
  opcode is not one RFC 6455 defines (0x3-0x7, 0xB-0xF), or that sets
  RSV1, RSV2 or RSV3 (no extension is negotiated), is refused from
  its first byte the same way, with a Close frame carrying status
  1002 (protocol error). The decoder raises nothing for any input:
  the opcode, the reserved bits and the length are each checked as
  integers before any of them is converted, so a malformed header
  ends only its own connection, never the server.
- **Bounded request bodies.** The server reads each request itself
  (`src/isonim_tui_serve/http_request.nim`, `serveConnection`);
  `std/asynchttpserver` only binds, accepts and answers. A body,
  `Content-Length` or chunked, may carry at most `MaxRequestBody`,
  64 KiB. A chunk's size line (at most `MaxChunkSizeLine`, 1024
  bytes) is checked against what is left of the cap before any of
  the chunk is read, and a body or size line past its cap is answered
  `413`. A size that is not hexadecimal, or `Content-Length` together
  with `Transfer-Encoding`, is `400`; a transfer coding other than
  `chunked` is `501`; request and header lines are at most
  `MaxRequestLine` (8 KiB, else `413`) and `MaxHeaderCount` (100, else
  `431`). A body's length is read one way only: a header line must be
  `<name>:<value>` with no whitespace before the colon and no folding,
  and `Content-Length` must be one line with one value, so a repeated
  `Content-Length`, a list such as `5, 10` or `Content-Length :` is `400`;
  a repeated `Transfer-Encoding` is read as the list it adds up to. A
  refusal closes its connection only, and an error while one connection
  is served ends that connection, never the server.
- Self-contained packet codec (`src/isonim_tui_serve/packet.nim`) —
  the same `D`/`M`/`P` 1-byte-type + 4-byte-BE-length wire shape
  that `isonim-tui/drivers/web_driver.nim` speaks.
- One-process bridge: launch a hosted app, pipe each WebSocket
  binary frame's payload (one full packet) into the child's stdin,
  pump the child's stdout through the WebSocket back to the
  browser. The child's stderr is drained onto the bridge's own
  (prefixed `[app]`) and the child is reaped when the connection
  closes.
- **Launch the hosted app without `poStdErrToStdOut`.** The child's
  stdout is a framed wire — one byte of kind, four big-endian bytes
  of length, per packet — so merging stderr into it does not
  annotate the stream, it desynchronises it: a log line `hello`
  parses as kind `h` with a length of `0x656c6c6f`, and the parser
  then waits for 1.7 GB that never arrives. A separate stderr pipe
  keeps the app's diagnostics off the wire, and the drain relays
  them. The bridge survives a host that merges them anyway — the
  drain notices `errorHandle == outputHandle` and stands down rather
  than becoming a second reader of the packet stream — but nothing
  can un-merge the bytes once the child has written them.
- Reference HTML/JS in `static/` that mounts xterm.js (CDN-hosted: an
  exact version of each file the npm package ships, with its `sha384`
  integrity hash, so the browser refuses other bytes) and exchanges
  packets with the bridge. It loads the WebGL renderer
  (the canvas one where WebGL is unavailable) with `customGlyphs`, so
  xterm.js draws box-drawing and block elements itself, and the
  Unicode 11 width table.
- The client's capabilities, DECLARED: xterm.js behind the bridge
  cannot answer an app's start-up queries (a reply would have to come
  back as input), so the page's first packet is `M caps|<json>` —
  the xterm.js version, the renderer, `customGlyphs`, the Unicode
  width table, truecolor and SGR mouse (`ClientCaps`,
  `encodeCapsMeta` / `decodeCapsMeta` in `packet.nim`). A hosted app
  reads it as its answers and asks nothing.
- **A launch token on every WebSocket.** Each server mints a token
  when it is created (`launchToken`: 32 bytes from the operating
  system's CSPRNG, as 64 lowercase hex digits). An upgrade must offer
  it as the subprotocol `isonim-tui-serve.token.<token>`; one that
  does not, or offers another value, is answered `401` before the
  protocol switch and starts no hosted app. See
  [Connecting](#connecting).
- An in-memory static bundle (`ServeConfig.staticFiles`) for hosts
  that embed their frontend in their own executable, and a split
  `listen` / `boundPort` / `acceptLoop` so a caller can bind
  `Port(0)` and report the port the kernel chose.

## Status (M26)

This repo lands as part of _isonim-tui's_ M26 milestone. The packet
driver itself (`isonim_tui/drivers/web_driver.nim`) is the
load-bearing change in the corresponding sibling repo; the bridge
here is the optional serve-as-browser path that completes the
milestone.

The Playwright e2e test against the live browser
(`test_serve_browser_e2e`, in `tests/e2e/browser_e2e.spec.ts`) now
ships alongside the Nim integration test. It spawns a real
`isonim-tui-serve` subprocess hosting the `echo_packet_app`
fixture, opens a real Chromium tab against the reference frontend
in `static/index.html`, types a keystroke into the rendered xterm.js
terminal, and asserts the fixture's `D` echo packet appears both on
the WebSocket wire and in the rendered terminal buffer. The Nim-side
bridge keeps its own integration test
(`tests/test_serve_packet_bridge.nim`) that runs the server,
connects with a hand-rolled WebSocket client, and asserts byte
parity without booting a browser.

## Commands

```sh
just build           # repro build: server, fixture, suites (release + debug)
just test            # repro test: every suite, release and debug (Nim)
just test-e2e        # run the Playwright browser suite (separate target)
just lint            # nim check + nixfmt --check + markdownlint
just format          # nimpretty + nixfmt
```

`just build` and `just test` run the Reprobuild graph in `repro.nim`, which
takes a RunQuota lease for each action. The recipes that still call `nim`,
`npm` or `npx` directly (`_matrix` and the `test-*` matrix recipes,
`lint-nim`, `e2e-binaries`, `e2e-deps`, `test-e2e`) put the `{{rq}}` prefix
from `runquota.just` in front of each heavy command; it is empty where
RunQuota is not installed. `just test-runquota-bridge` checks that every one
of them really takes a lease.

### Git hooks

The flake's hook set (`checks.<system>.pre-commit`, run by
`nix flake check`) is the named MCL standard hook set, imported from
devops-modules' `git-hooks/standard-hooks.nix` through the source-only
`standard-hooks-src` input pinned in `flake.lock`, merged with
`check-merge-conflicts` and `just lint`. The set's members (large-file
ceiling, `.ct` recording ban, end-of-file, EditorConfig, nixfmt,
terraform-format, prettier) come from the pin; bump the pin to pick up a
new member. `just test-hooks` checks the evaluated set.

### Running the Playwright e2e suite locally

The browser test lives under `tests/e2e/`. It needs Node 20+ and a
working Chromium. One-time bootstrap:

```sh
just e2e-deps   # npm install (+ npx playwright install chromium outside the
                # Linux dev shell: ~280 MiB into ~/.cache/ms-playwright)
```

Then:

```sh
just test-e2e
# or, from tests/e2e/: npx playwright test
```

On NixOS the bundled Chromium can't run as a generic dynamically
linked binary; export `PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH` to point
at a Nix-built Chromium instead:

```sh
nix shell nixpkgs#chromium nixpkgs#nodejs_20 -- \
  bash -c 'PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH=$(which chromium) just test-e2e'
```

The CI job (`playwright-e2e` in `.github/workflows/ci.yml`) runs on
`ubuntu-latest` where Playwright's bundled binary works directly via
`npx playwright install --with-deps chromium`.

## Project structure

```text
src/
  isonim_tui_serve.nim                # public top-level — async server + handlers
  isonim_tui_serve/packet.nim         # packet (D/M/P) framing
  isonim_tui_serve/wsframe.nim        # RFC 6455 frame codec
  isonim_tui_serve/token_file.nim     # the launch token file
                                     # (`--token-file`)
  isonim_tui_serve/http_request.nim   # HTTP/1.1 request reader with
                                     # bounded bodies
tests/
  test_serve_packet_bridge.nim        # spawn server, websocket client,
                                     # real subprocess
  test_serve_bridge_child_io.nim      # stream integrity, stderr drain,
                                     # reaping, bind(0), refused
                                     # frame lengths and opcodes
  test_serve_binds_loopback_by_default.nim
                                     # loopback default, non-loopback
                                     # refusal, authCheck, CLI
  test_listen_failure_frees_socket.nim
                                     # a failed bind closes its socket
  test_serve_refuses_foreign_origin.nim
                                     # foreign Origin refused; own
                                     # origins, no Origin, and
                                     # allowedOrigins accepted; the
                                     # same checks on onConnection
  test_serve_launch_token.nim         # upgrade without or with a wrong
                                     # launch token refused, with it
                                     # accepted; the CLI's token file,
                                     # pipe and terminal output
  test_serve_bounded_request_body.nim # chunked and Content-Length
                                     # bodies past the cap refused
                                     # (413), within it served; an
                                     # ambiguous length refused (400)
  test_serve_cli_option_values.nim    # --port 0..65535; a missing
                                     # option value refused
  test_serve_packet_framing.nim       # codec round-trip (no I/O)
  test_serve_wsframe_round_trip.nim   # ws codec round-trip, frame
                                     # length bounds, opcode and
                                     # reserved-bit refusal (no I/O)
  test_serve_element_tree_roundtrip.nim
                                     # element-tree body codec (no I/O)
  test_serve_select_story_roundtrip.nim
                                     # select-story/apply-mutation codec (no I/O)
  e2e/                                # Playwright browser e2e suite
    package.json
    playwright.config.ts
    browser_e2e.spec.ts               # real Chromium against bridge + xterm.js
static/
  index.html                          # xterm.js + websocket glue
.github/workflows/ci.yml              # lint + test
flake.nix                             # nix devShell
Justfile                              # build/test/lint/format
isonim_tui_serve.nimble               # single-source-of-truth version
```

## Running locally

```sh
# 1. Build the bridge.
nim c -d:release -o:isonim-tui-serve src/isonim_tui_serve.nim

# 2. Start the bridge against an isonim-tui app that uses WebDriver.
./isonim-tui-serve --port 8765 --static static --app "./my-app"

# 3. Open the URL it prints, http://127.0.0.1:8765/#token=<launch token>.
```

The page URL carries the launch token in its fragment, and the command
prints it only when its standard output is a terminal: it is a convenience
for a person at that terminal, and a terminal's scrollback is not private
either, so `--no-print-url` leaves it out. Whatever stdout is, the
`listening on` line never carries the token. `--token-file <path>` writes
the token to `<path>` (mode 0600) before the `listening on` line is
printed, and the file is removed when the server ends on SIGINT, SIGTERM,
SIGHUP, SIGQUIT or an error. The server holds a lock on the file while it
runs. The token is written to a new file beside the path (mode 0600 from
its creation, set again before the first byte) and only then put at the
path, so the path never holds a partly written file. An existing path is
refused, and left as it is, unless it is a token file left by a server
that no longer runs (a regular file of this user holding only a token,
with no lock on it), which the new file replaces; a symlink is always
refused. A program that embeds the server and publishes a token file
with `publishLaunchToken` gets the signal handlers only by asking
(`onSignals = true`, as this command does), since they are process-wide.
`--token-file` with no path writes
`$XDG_RUNTIME_DIR/isonim-tui-serve-<pid>.token` and refuses to start when
`XDG_RUNTIME_DIR` is unset. A program that starts the server reads the token
from the file and hands it to its client.

The server listens on loopback (`127.0.0.1`) by default. `--address <ip>`
names another interface, but listening on a non-loopback address requires
an authentication check, which only a program embedding the server can
configure (`ServeConfig.authCheck`, below); the CLI therefore refuses any
non-loopback `--address` and exits non-zero. `--port 0` asks the kernel
for an ephemeral port — the line the CLI prints then carries the address
and port that were actually bound, flushed before the first accept, so a
supervisor or a test never has to guess one.

## Embedding the server

```nim
let server = newServer(ServeConfig(
  port: Port(0),                 # the kernel chooses
  # address defaults to "127.0.0.1" (loopback). Any other address
  # needs `authCheck`, or `listen` raises NonLoopbackBindError.
  staticDir: "",                 # optional when staticFiles is set
  staticFiles: @[StaticFile(path: "/index.html",
                            mime: "text/html; charset=utf-8",
                            body: myEmbeddedPage)],
  launchApp: launcher))
server.listen()                  # bind, do not accept yet
echo "listening on port ", int(server.boundPort())
waitFor server.acceptLoop()      # `serve()` is these three in a row
```

`authCheck` is where a deployment plugs in its own authentication check:
a `proc (req: Request): bool` called for every HTTP request, the WebSocket
upgrade included, before anything else handles it. `false` answers
`403 Forbidden` and the hosted app is not started. The library ships no
check of its own. Loopback by default; listening on other interfaces
requires an authentication check.

`allowedOrigins` lists page origins, besides the bridge's own, that may
open a WebSocket to it. A browser sends `Origin` on every WebSocket
handshake and does not apply the same-origin policy to that handshake, so
any other page open in the same browser could otherwise connect to a
loopback bridge and drive the hosted app. An upgrade whose `Origin` header
is present and is neither an origin the bridge is serving — the scheme,
host and port it is bound on, including `localhost`, `127.0.0.1` and
`[::1]` for that port — nor an entry of `allowedOrigins` is answered
`403 Forbidden` before the protocol switch, and the hosted app is not
started. So is an `Origin` that is empty, the opaque origin `null` (a
sandboxed frame, a `file:` page) or a list of several origins. The
comparison is exact: scheme, host (case-insensitive) and port, with no
prefix or suffix match, and the `Host` header adds no allowed origin.
The check runs whether or not `authCheck` is configured;
`authCheck` still decides every request as before. A request with no
`Origin` header (a non-browser client, a test, a command-line tool) is
not refused by this check; it still needs the launch token. Entries are
serialized origins such as `https://app.example` or
`http://pages.example:8443`. Empty by default.
The command line does not set the list: a server it starts allows only
its own origins.

`launchToken` is the token this server requires on every WebSocket
upgrade; `pageUrl` is the page's URL with it in the fragment. Hand either
only to the client the server is for, and do not log them.

`onConnection` serves the WebSocket in-process instead of starting a
child: a `proc (client: AsyncSocket): Future[void]` called with the
upgraded socket once the `101` reply has been sent, after the same
`authCheck`, `Origin` and launch-token checks as `launchApp`. The
handler owns the socket from then on, reading and writing frames with
`wsframe` and closing it when done; a `CatchableError` it raises closes
the socket and leaves the server running. When it is set, `launchApp` is
not used.

A program that embeds the server and hands the token to the program that
started it uses `token_file` (exported by `isonim_tui_serve`), the module
behind the CLI's `--token-file`, so the rules above hold for it too:
`publishLaunchToken(path, server.launchToken())` after `listen` and
before the program reports that it is listening; `removeLaunchTokenFile()`
on an exit the program handles itself; `defaultLaunchTokenFile(name)` for
`$XDG_RUNTIME_DIR/<name>-<pid>.token`. `publishLaunchToken` and
`defaultLaunchTokenFile` raise `TokenFileError`, whose message never
carries the token.

### Connecting

A client opens the WebSocket at `ws://<host>:<port>/` and offers two
subprotocols: `isonim-tui-serve` and
`isonim-tui-serve.token.<launch-token>`. A browser's `WebSocket` sets no
other request header, so the token travels this way for every client; a
non-browser client sends the header
`Sec-WebSocket-Protocol: isonim-tui-serve, isonim-tui-serve.token.<token>`
(`launchTokenProtocolHeader`). The server compares the token in constant
time, requires exactly one token entry, and answers an upgrade without the
right token `401 Unauthorized` before the protocol switch, without starting
the hosted app. The `101` reply selects `isonim-tui-serve` when it was
offered and never names the token. The token is checked after `authCheck`
and the `Origin` check, and replaces neither.

The reference page in `static/` takes the token from its URL's fragment
(`#token=<hex>`, which a browser never sends to the server), removes it at
once from the address bar and the tab's history entry, keeps it in
`sessionStorage` so a reload still connects, and presents it on the upgrade.
Only a page with `window.__ttyTestHooks === true` set before it loads (the
browser suite does this) puts its subprotocols, and so the token, on
`window`.
A token is valid only while the server that minted it runs.

`staticFiles` is consulted before `staticDir`, so an embedded page
cannot be shadowed by a same-named file in the working directory.
`boundPort` is meaningful only after `listen` — `ServeConfig.port`
still reads `0`.

## Specs

This document is the library's specification: the packet wire shape, the
bridge's child-process contract, the request-body bounds, the bind,
authentication, launch-token and WebSocket origin policy and the embedding
API described above are what the suites under `tests/` hold it to.
The packet format is the one isonim-tui's packet driver
(`isonim_tui/drivers/web_driver.nim`) speaks; `packet.nim` re-implements it
rather than importing it. The repository's own conventions (the `just`
recipes, the Reprobuild graph in `repro.nim`, the lint and format gates) are
those listed under [Commands](#commands).

This repository is public, so its files cite no private specification:
background a reader needs is stated here, or linked from a public source.
`tests/test_no_private_spec_citations.nim` enforces that.
