## test_serve_refuses_foreign_origin — who may open the WebSocket.
##
## A browser sends `Origin` on every WebSocket handshake and does not apply
## the same-origin policy to that handshake. The page at any other origin
## open in the same browser can therefore connect to a loopback bridge and
## drive the hosted app. The only gate before this check was the optional
## `ServeConfig.authCheck`, and a loopback bind ships with none.
##
## The claims, against a server bound with `Port(0)`:
##
##   1. An upgrade whose `Origin` is present and is not an allowed origin
##      is answered `403` before the protocol switch: the status line is
##      not `101`, the accept key is absent, and the hosted app is not
##      started. `Origin: http://evil.example` is the case, and so is a
##      foreign host on the bound port, the bound host on another port,
##      and a different scheme.
##   2. An upgrade whose `Origin` is one of the bridge's own origins — the
##      scheme, host and bound port, including the loopback spellings
##      `localhost`, `127.0.0.1` and `[::1]` — completes the handshake.
##   3. An upgrade with no `Origin` header (a non-browser client, a test,
##      a command-line tool) completes the handshake, as it did before.
##   4. An origin listed in `ServeConfig.allowedOrigins` is accepted. A
##      different foreign origin still is not, and the bridge's own
##      origins and a missing `Origin` still are.
##   5. `authCheck`, when configured, still runs for the request. A
##      foreign origin is refused even when the check allows it, and a
##      same-origin upgrade is refused when the check rejects it.
##   6. The check is the WebSocket upgrade only. A plain GET carrying a
##      foreign `Origin` is still served.
##   7. The host the server is actually bound to is one of its own
##      origins, not only the three loopback spellings. On Linux that is
##      probed with `127.0.0.2`.
##   8. Only one exact origin passes: a list of several, an empty value,
##      the bound port with characters before or after it, other IPv6
##      spellings of loopback, and a `Host` header naming the foreign page
##      are each a 403.
##   9. A wildcard bind (which needs `authCheck`) still enforces the check,
##      and the wildcard address is not an allowed origin.
##  10. With `ServeConfig.onConnection` in place of a hosted app, the same
##      upgrade checks hold: a foreign `Origin`, a missing or wrong launch
##      token, and a rejecting `authCheck` are each refused before the
##      `101`, and the handler is not called; an allowed upgrade reaches
##      the handler (and not `launchApp`, when both are set), whose frames
##      the client receives. A handler that raises has its socket closed,
##      and the server still serves the next upgrade.
##
## Real stack, no mocks: the production server object in-process, real
## sockets, and `cat` as the hosted app so a refused upgrade that started
## one anyway is visible in the launch count.

import std/[asyncdispatch, asynchttpserver, asyncnet, base64, nativesockets,
            net, os, osproc, strutils, times, unittest]

import isonim_tui_serve

const
  ReplyTimeoutMs = 10_000
    ## Bounds how long a failing run waits for a reply; the healthy path
    ## answers at once.

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc pumpDispatcher(ms: int) =
  let deadline = epochTime() + float(ms) / 1000.0
  while epochTime() < deadline:
    if hasPendingOperations():
      poll(10)
    else:
      sleep(10)

proc runAcceptLoop(server: Server) {.async.} =
  ## The accept loop, with the failure `close` causes swallowed.
  try:
    await server.acceptLoop()
  except CatchableError:
    discard

type
  Count = ref object
    launches: int
    checks: int
    allow: bool

proc countingLauncher(count: Count): AppLauncher =
  result = proc (): Process {.closure, gcsafe.} =
    inc count.launches
    {.cast(gcsafe).}:
      startProcess("cat", options = {poUsePath})

var serverToken = ""
  ## The launch token of the server `startServer` started last, presented
  ## on every upgrade here so that a refusal is the `Origin` check's.

proc startServer(cfg: ServeConfig): Server =
  result = newServer(cfg)
  serverToken = result.launchToken()
  result.listen()
  asyncCheck runAcceptLoop(result)

proc baseConfig(count: Count): ServeConfig =
  ServeConfig(
    port: Port(0),
    address: "127.0.0.1",
    staticFiles: @[StaticFile(path: "/index.html", mime: "text/plain",
                              body: "served")],
    launchApp: countingLauncher(count))

proc configWithAuth(count: Count): ServeConfig =
  ## `authCheck` has to be built here, not in the test body: a closure
  ## formed there is not gc-safe, because the test's locals are treated
  ## as globals.
  result = baseConfig(count)
  result.authCheck = proc (req: Request): bool {.closure, gcsafe.} =
    inc count.checks
    count.allow

proc recvSome(fd: AsyncFD): Future[string] {.async.} =
  ## Whatever the kernel has for us now (empty at EOF). `AsyncSocket.recv`
  ## would wait for a full buffer or for the peer to hang up, and a
  ## WebSocket connection does neither.
  var buf = newString(4096)
  let n = await asyncdispatch.recvInto(fd, addr buf[0], buf.len)
  buf.setLen(max(n, 0))
  result = buf

proc exchange(port: Port; request: string;
              address = "127.0.0.1"): Future[string] {.async.} =
  ## Send `request` to `address`:`port` and return the reply through the
  ## end of its header (plus whatever arrived with it).
  let sock = newAsyncSocket()
  await sock.connect(address, port)
  await sock.send(request)
  let fd = AsyncFD(getFd(sock))
  var resp = ""
  while "\r\n\r\n" notin resp:
    let chunk = recvSome(fd)
    if not await withTimeout(chunk, ReplyTimeoutMs):
      chunk.callback = proc () = discard
      break
    let data = chunk.read()
    if data.len == 0:
      break
    resp.add(data)
  sock.close()
  result = resp

proc statusLine(resp: string): string =
  let nl = resp.find("\r\n")
  if nl >= 0: resp[0 ..< nl] else: resp

proc upgradeRequest(port: Port; origin: string; includeOrigin: bool): string =
  result = "GET / HTTP/1.1\r\nHost: 127.0.0.1:" & $int(port) & "\r\n" &
    "Upgrade: websocket\r\nConnection: Upgrade\r\n" &
    "Sec-WebSocket-Key: " & encode("0123456789abcdef") & "\r\n" &
    "Sec-WebSocket-Version: 13\r\n" & "Sec-WebSocket-Protocol: " & launchTokenProtocolHeader(serverToken) & "\r\n"
  if includeOrigin:
    result.add("Origin: " & origin & "\r\n")
  result.add("\r\n")

proc upgrade(port: Port; origin: string; includeOrigin: bool;
             address = "127.0.0.1"): string =
  waitFor exchange(port, upgradeRequest(port, origin, includeOrigin), address)

proc otherPort(bound: Port): int =
  ## A port that is not `bound`, so an origin that names it is a different
  ## origin. Ephemeral ports are not 1; 2 covers the impossible case.
  if int(bound) == 1: 2 else: 1

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

suite "isonim-tui-serve: refuses a foreign WebSocket Origin":

  test "test_serve_refuses_foreign_origin":
    ## `Origin: http://evil.example`, and the other ways an origin fails
    ## to be this server's own: a foreign host on the bound port, the
    ## bound host on another port, the bound host with the scheme's
    ## default port left off, a different scheme, and the opaque origin
    ## `null`. Each is a 403, the upgrade is not completed, and `cat`
    ## is not started.
    when defined(windows):
      skip()
    else:
      let count = Count()
      let server = startServer(baseConfig(count))
      try:
        let port = server.boundPort()
        check int(port) != 0
        let refused = @[
          "http://evil.example",
          "http://evil.example:" & $int(port),
          "http://127.0.0.1.evil.example:" & $int(port),
          "http://localhost.evil.example:" & $int(port),
          "http://127.0.0.1:" & $otherPort(port),
          "http://127.0.0.1",
          "https://127.0.0.1:" & $int(port),
          "null",
        ]
        for origin in refused:
          checkpoint("Origin: " & origin)
          let resp = upgrade(port, origin, includeOrigin = true)
          checkpoint("answered: " & statusLine(resp))
          check resp.startsWith("HTTP/1.1 403")
          check not statusLine(resp).startsWith("HTTP/1.1 101")
          check "Sec-WebSocket-Accept" notin resp
        check count.launches == 0
      finally:
        server.close()
        pumpDispatcher(300)

  test "test_serve_allows_same_origin_upgrade":
    ## The bridge's own origins: the bound host and port, and the loopback
    ## spellings of that port. Scheme and host compare case-insensitively,
    ## which is how an origin is defined.
    when defined(windows):
      skip()
    else:
      let count = Count()
      let server = startServer(baseConfig(count))
      try:
        let port = server.boundPort()
        let allowed = @[
          "http://127.0.0.1:" & $int(port),
          "http://localhost:" & $int(port),
          "http://[::1]:" & $int(port),
          "HTTP://LocalHost:" & $int(port),
        ]
        for origin in allowed:
          checkpoint("Origin: " & origin)
          let resp = upgrade(port, origin, includeOrigin = true)
          checkpoint("answered: " & statusLine(resp))
          check resp.startsWith("HTTP/1.1 101")
          check "Sec-WebSocket-Accept" in resp
        check count.launches == allowed.len
      finally:
        server.close()
        pumpDispatcher(300)

  test "test_serve_allows_origin_listed_in_allowed_origins":
    ## A caller that embeds the bridge in another page names that page's
    ## origin. The comparison is the origin, not the raw string: case does
    ## not count, a default port may be written or omitted, and one
    ## trailing slash is not part of it. Listing an origin does not open
    ## every other origin, and does not close the bridge's own. An entry
    ## that is not an origin (`null`, `*`) allows nothing.
    when defined(windows):
      skip()
    else:
      let count = Count()
      var cfg = baseConfig(count)
      cfg.allowedOrigins = @[
        "http://embed.example/",
        "https://pages.example:8443",
        # Not origins: listing them opens nothing. `null` stays refused,
        # and `*` is not a wildcard.
        "null",
        "*",
      ]
      let server = startServer(cfg)
      try:
        let port = server.boundPort()
        let accepted = @[
          "http://embed.example",
          "HTTP://Embed.Example",
          "http://embed.example:80",
          "https://pages.example:8443",
          "http://127.0.0.1:" & $int(port),
          "",
        ]
        var launches = 0
        for origin in accepted:
          let sendOrigin = origin.len > 0
          checkpoint("Origin: " & (if sendOrigin: origin else: "(absent)"))
          let resp = upgrade(port, origin, includeOrigin = sendOrigin)
          checkpoint("answered: " & statusLine(resp))
          check resp.startsWith("HTTP/1.1 101")
          inc launches
        let foreign = upgrade(port, "http://evil.example",
                              includeOrigin = true)
        check foreign.startsWith("HTTP/1.1 403")
        let otherPortOnListed = upgrade(port, "https://pages.example",
                                        includeOrigin = true)
        check otherPortOnListed.startsWith("HTTP/1.1 403")
        for notListed in ["null", "*", "http://*"]:
          checkpoint("Origin: " & notListed)
          check upgrade(port, notListed,
                        includeOrigin = true).startsWith("HTTP/1.1 403")
        check count.launches == launches
      finally:
        server.close()
        pumpDispatcher(300)

  test "test_serve_bound_host_is_an_own_origin":
    ## `127.0.0.2` is loopback on Linux and is not one of the three
    ## spellings. A server bound there serves `http://127.0.0.2:<port>`,
    ## and the spellings stay allowed too. macOS does not assign
    ## `127.0.0.2` to the loopback interface, so the bind is Linux-only;
    ## the spelling check itself does not depend on the bind.
    when defined(windows) or not defined(linux):
      skip()
    else:
      let count = Count()
      var cfg = baseConfig(count)
      cfg.address = "127.0.0.2"
      let server = startServer(cfg)
      try:
        check server.boundAddress() == "127.0.0.2"
        let port = server.boundPort()
        let own = upgrade(port, "http://127.0.0.2:" & $int(port),
                          includeOrigin = true, address = "127.0.0.2")
        check own.startsWith("HTTP/1.1 101")
        let spelled = upgrade(port, "http://localhost:" & $int(port),
                              includeOrigin = true, address = "127.0.0.2")
        check spelled.startsWith("HTTP/1.1 101")
        let foreign = upgrade(port, "http://evil.example",
                              includeOrigin = true, address = "127.0.0.2")
        check foreign.startsWith("HTTP/1.1 403")
        check count.launches == 2
      finally:
        server.close()
        pumpDispatcher(300)

  test "test_serve_allows_upgrade_without_origin":
    ## No `Origin` header at all: the clients that are not browsers.
    when defined(windows):
      skip()
    else:
      let count = Count()
      let server = startServer(baseConfig(count))
      try:
        let port = server.boundPort()
        let resp = upgrade(port, "", includeOrigin = false)
        check resp.startsWith("HTTP/1.1 101")
        check "Sec-WebSocket-Accept" in resp
        check count.launches == 1
      finally:
        server.close()
        pumpDispatcher(300)

  test "test_serve_origin_check_applies_with_auth_check":
    ## `authCheck` still runs first, on every request. The origin check
    ## applies as well: a foreign origin is refused when the check allows
    ## the request, and a same-origin upgrade is refused when the check
    ## rejects it. Neither starts the hosted app.
    when defined(windows):
      skip()
    else:
      let count = Count(allow: true)
      let server = startServer(configWithAuth(count))
      try:
        let port = server.boundPort()
        let foreign = upgrade(port, "http://evil.example",
                              includeOrigin = true)
        check foreign.startsWith("HTTP/1.1 403")
        check count.checks == 1
        check count.launches == 0

        let same = upgrade(port, "http://127.0.0.1:" & $int(port),
                           includeOrigin = true)
        check same.startsWith("HTTP/1.1 101")
        check count.checks == 2
        check count.launches == 1

        count.allow = false
        let rejected = upgrade(port, "http://127.0.0.1:" & $int(port),
                               includeOrigin = true)
        check rejected.startsWith("HTTP/1.1 403")
        check count.checks == 3
        check count.launches == 1
      finally:
        server.close()
        pumpDispatcher(300)

  test "test_serve_foreign_origin_does_not_block_static_get":
    ## The origin check gates the upgrade, not the page the bridge serves.
    when defined(windows):
      skip()
    else:
      let count = Count()
      let server = startServer(baseConfig(count))
      try:
        let port = server.boundPort()
        let resp = waitFor exchange(port,
          "GET / HTTP/1.1\r\nHost: 127.0.0.1:" & $int(port) & "\r\n" &
          "Origin: http://evil.example\r\nConnection: close\r\n\r\n")
        check resp.startsWith("HTTP/1.1 200")
        check count.launches == 0
      finally:
        server.close()
        pumpDispatcher(100)

proc upgradeWithHeaders(port: Port; host: string; originLines: seq[string];
                        address = "127.0.0.1"): string =
  ## An upgrade whose `Host` and `Origin` header lines are given verbatim
  ## (`originLines` are whole lines, without the CRLF), for the spellings
  ## `upgradeRequest` cannot produce: several `Origin` lines, an empty one,
  ## a list in one line, a `Host` that names the foreign page.
  var req = "GET / HTTP/1.1\r\nHost: " & host & "\r\n" &
    "Upgrade: websocket\r\nConnection: Upgrade\r\n" &
    "Sec-WebSocket-Key: " & encode("0123456789abcdef") & "\r\n" &
    "Sec-WebSocket-Version: 13\r\n" & "Sec-WebSocket-Protocol: " & launchTokenProtocolHeader(serverToken) & "\r\n"
  for line in originLines:
    req.add(line & "\r\n")
  req.add("\r\n")
  waitFor exchange(port, req, address)

suite "isonim-tui-serve: Origin spellings that are not one own origin":

  test "test_serve_refuses_ambiguous_or_lookalike_origin":
    ## Each of these is refused with 403 and starts nothing:
    ##   - several `Origin` values as a list in one line, even when one of
    ##     them (the first or the last) is the bridge's own: a browser sends
    ##     exactly one, and checking one member of a list would let the
    ##     request choose which is checked;
    ##   - several `Origin` lines whose last is foreign. The HTTP layer
    ##     keeps only the last line, so `evil` then `own` reaches the check
    ##     as `own`; no browser sends two lines, and a client that can write
    ##     two can also write none, so that order is not a bypass;
    ##   - an `Origin` line with an empty or blank value;
    ##   - the bound port followed by more characters, or written with a
    ##     leading zero, so a prefix or suffix match cannot pass;
    ##   - IPv6 spellings of loopback other than the one a browser
    ##     serializes (`[::1]`), and an unbracketed `::1`;
    ##   - a foreign `Origin` whose request names the same foreign page in
    ##     `Host`: the `Host` header does not add an allowed origin.
    ## A server still answers after all of them, and its own origin is
    ## still accepted.
    when defined(windows):
      skip()
    else:
      let count = Count()
      let server = startServer(baseConfig(count))
      try:
        let port = server.boundPort()
        let p = $int(port)
        let own = "http://127.0.0.1:" & p
        let hostLine = "127.0.0.1:" & p
        let refused: seq[(string, seq[string])] = @[
          (hostLine, @["Origin: " & own, "Origin: http://evil.example"]),
          (hostLine, @["Origin: " & own & ", http://evil.example"]),
          (hostLine, @["Origin: http://evil.example, " & own]),
          (hostLine, @["Origin: " & own & ", " & own]),
          (hostLine, @["Origin:"]),
          (hostLine, @["Origin: "]),
          (hostLine, @["Origin: \t "]),
          (hostLine, @["Origin: http://localhost:" & p & ".evil.example"]),
          (hostLine, @["Origin: http://localhost:" & p & "0"]),
          (hostLine, @["Origin: http://localhost:" & p & "x"]),
          (hostLine, @["Origin: http://localhost:0" & p]),
          (hostLine, @["Origin: http://localhost:" & p & "@evil.example"]),
          (hostLine, @["Origin: http://evil.example#@localhost:" & p]),
          (hostLine, @["Origin: http://[::ffff:127.0.0.1]:" & p]),
          (hostLine, @["Origin: http://[0:0:0:0:0:0:0:1]:" & p]),
          (hostLine, @["Origin: http://::1:" & p]),
          (hostLine, @["Origin: http://[::1]" & p]),
          (hostLine, @["Origin: ws://127.0.0.1:" & p]),
          (hostLine, @["Origin: file://"]),
          ("evil.example:" & p, @["Origin: http://evil.example:" & p]),
          ("evil.example", @["Origin: http://evil.example"]),
        ]
        for (host, lines) in refused:
          checkpoint("Host: " & host & " | " & lines.join(" | "))
          let resp = upgradeWithHeaders(port, host, lines)
          checkpoint("answered: " & statusLine(resp))
          check resp.startsWith("HTTP/1.1 403")
          check "Sec-WebSocket-Accept" notin resp
        check count.launches == 0
        let after = upgrade(port, own, includeOrigin = true)
        check after.startsWith("HTTP/1.1 101")
        check count.launches == 1
      finally:
        server.close()
        pumpDispatcher(300)

  test "test_serve_wildcard_bind_with_auth_check_enforces_origin":
    ## A bind to every interface needs `authCheck`; the origin check still
    ## applies there. A foreign `Origin` that the check admits is refused,
    ## the wildcard address itself is never an allowed origin, and the
    ## loopback spellings of the bound port still are.
    when defined(windows):
      skip()
    else:
      let count = Count(allow: true)
      var cfg = configWithAuth(count)
      cfg.address = "0.0.0.0"
      let server = startServer(cfg)
      try:
        let port = server.boundPort()
        let p = $int(port)
        for origin in ["http://evil.example", "http://0.0.0.0:" & p]:
          checkpoint("Origin: " & origin)
          let resp = upgrade(port, origin, includeOrigin = true)
          check resp.startsWith("HTTP/1.1 403")
        check count.launches == 0
        check count.checks == 2
        let own = upgrade(port, "http://127.0.0.1:" & p, includeOrigin = true)
        check own.startsWith("HTTP/1.1 101")
        check count.launches == 1
      finally:
        server.close()
        pumpDispatcher(300)

# ---------------------------------------------------------------------------
# The connection hook
# ---------------------------------------------------------------------------

const HookGreeting = "from the connection hook"

type HookCount = ref object
  calls: int
  raises: bool

proc hookConfig(count: Count; hooked: HookCount): ServeConfig =
  ## `baseConfig` with a connection hook. `launchApp` stays set, so a
  ## launch would show that the hook was not used.
  result = configWithAuth(count)
  result.onConnection = proc (client: AsyncSocket): Future[void] {.async,
                                                       closure, gcsafe.} =
    inc hooked.calls
    if hooked.raises:
      raise newException(IOError, "the hook failed")
    await client.send(encodeWsBinaryFrame(HookGreeting))
    await client.send(encodeWsCloseFrame(1000))
    client.close()

proc upgradeOffering(port: Port; protocols: string;
                     origin = ""): string =
  result = "GET / HTTP/1.1\r\nHost: 127.0.0.1:" & $int(port) & "\r\n" &
    "Upgrade: websocket\r\nConnection: Upgrade\r\n" &
    "Sec-WebSocket-Key: " & encode("0123456789abcdef") & "\r\n" &
    "Sec-WebSocket-Version: 13\r\n"
  if protocols.len > 0:
    result.add("Sec-WebSocket-Protocol: " & protocols & "\r\n")
  if origin.len > 0:
    result.add("Origin: " & origin & "\r\n")
  result.add("\r\n")

proc readToClose(port: Port; request: string): string =
  ## Everything the server sends for `request` until it closes.
  let sock = waitFor asyncnet.dial("127.0.0.1", port)
  waitFor sock.send(request)
  let fd = AsyncFD(getFd(sock))
  while true:
    let chunk = recvSome(fd)
    if not waitFor withTimeout(chunk, ReplyTimeoutMs):
      chunk.callback = proc () = discard
      break
    let data = chunk.read()
    if data.len == 0:
      break
    result.add(data)
  sock.close()

suite "isonim-tui-serve: the connection hook passes the same checks":

  test "test_serve_connection_hook_receives_an_allowed_upgrade":
    when defined(windows):
      skip()
    else:
      let count = Count(allow: true)
      let hooked = HookCount()
      let server = startServer(hookConfig(count, hooked))
      let port = server.boundPort()
      let own = "http://127.0.0.1:" & $int(port)
      let reply = readToClose(port, upgradeOffering(port,
        launchTokenProtocolHeader(serverToken), own))
      check statusLine(reply) == "HTTP/1.1 101 Switching Protocols"
      check "Sec-WebSocket-Protocol: " & BridgeSubprotocol in reply
      check serverToken notin reply
      var decoder = initWsFrameDecoder()
      decoder.feed(reply[reply.find("\r\n\r\n") + 4 .. ^1])
      let msg = decoder.popMessage()
      check msg.payload == HookGreeting
      check hooked.calls == 1
      check count.launches == 0
      check count.checks == 1
      server.close()

  test "test_serve_connection_hook_path_refuses_a_foreign_origin":
    when defined(windows):
      skip()
    else:
      let count = Count(allow: true)
      let hooked = HookCount()
      let server = startServer(hookConfig(count, hooked))
      let port = server.boundPort()
      let reply = readToClose(port, upgradeOffering(port,
        launchTokenProtocolHeader(serverToken), "http://evil.example"))
      check statusLine(reply) == "HTTP/1.1 403 Forbidden"
      check "Sec-WebSocket-Accept" notin reply
      pumpDispatcher(100)
      check hooked.calls == 0
      check count.launches == 0
      server.close()

  test "test_serve_connection_hook_path_refuses_without_the_launch_token":
    when defined(windows):
      skip()
    else:
      let count = Count(allow: true)
      let hooked = HookCount()
      let server = startServer(hookConfig(count, hooked))
      let port = server.boundPort()
      let own = "http://127.0.0.1:" & $int(port)
      var wrong = serverToken
      wrong[0] = (if wrong[0] == 'a': 'b' else: 'a')
      for protocols in ["", BridgeSubprotocol,
                        launchTokenProtocolHeader(wrong)]:
        checkpoint("offered: " & protocols)
        for origin in ["", own]:
          let reply = readToClose(port, upgradeOffering(port, protocols,
                                                        origin))
          check statusLine(reply) == "HTTP/1.1 401 Unauthorized"
          check "Sec-WebSocket-Accept" notin reply
      pumpDispatcher(100)
      check hooked.calls == 0
      check count.launches == 0
      server.close()

  test "test_serve_connection_hook_path_runs_the_auth_check":
    when defined(windows):
      skip()
    else:
      let count = Count(allow: false)
      let hooked = HookCount()
      let server = startServer(hookConfig(count, hooked))
      let port = server.boundPort()
      let reply = readToClose(port, upgradeOffering(port,
        launchTokenProtocolHeader(serverToken)))
      check statusLine(reply) == "HTTP/1.1 403 Forbidden"
      pumpDispatcher(100)
      check count.checks == 1
      check hooked.calls == 0
      server.close()

  test "test_serve_connection_hook_that_raises_is_contained":
    when defined(windows):
      skip()
    else:
      let count = Count(allow: true)
      let hooked = HookCount(raises: true)
      let server = startServer(hookConfig(count, hooked))
      let port = server.boundPort()
      let first = readToClose(port, upgradeOffering(port,
        launchTokenProtocolHeader(serverToken)))
      check statusLine(first) == "HTTP/1.1 101 Switching Protocols"
      check hooked.calls == 1
      hooked.raises = false
      let second = readToClose(port, upgradeOffering(port,
        launchTokenProtocolHeader(serverToken)))
      check statusLine(second) == "HTTP/1.1 101 Switching Protocols"
      check HookGreeting in second
      check hooked.calls == 2
      check count.launches == 0
      server.close()

