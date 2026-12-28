## isonim-tui-serve — websocket bridge for the M26 packet driver.
##
## Hosts a TUI app process (running with isonim-tui's `WebDriver`) and
## bridges the stdio packet stream (`D`/`M`/`P` packets, see the
## driver's module docstring) to a browser tab running xterm.js.
##
## Wire summary:
##
##   * Browser establishes a WebSocket connection to `ws://host:port/`,
##     offering the subprotocols `isonim-tui-serve` and
##     `isonim-tui-serve.token.<launch token>` (see `launchToken`).
##   * Each WebSocket *binary* message is one framed packet (`D`/`M`/`P`).
##   * `D` packets travel server → browser; the JS side decodes them
##     and feeds the payload bytes into `term.write(...)` on xterm.js.
##   * `P` and `M` packets travel browser → server; the server forwards
##     them to the hosted child app's stdin.
##
## Hand-rolled RFC 6455 framing (sec 5). The HTTP/Upgrade handshake
## reuses `std/asynchttpserver` to bind, accept and answer; requests are
## read by `isonim_tui_serve/http_request.nim`, with bounded bodies. We do not implement compression
## extensions, fragmented messages > 1 frame, or TLS — this is a
## development-time bridge, not a production-edge gateway.
##
## Every value flowing through the public API is value-typed. The
## server itself is a `ref object` because it owns a listening socket
## and a child process handle.

import std/[asynchttpserver, asyncdispatch, asyncnet, base64,
            httpcore, importutils, nativesockets, net, os, oserrors, osproc,
            strutils, sysrand, terminal]
import std/sha1 as sha1Mod

import ./isonim_tui_serve/child_pipe
import ./isonim_tui_serve/packet
import ./isonim_tui_serve/wsframe
import ./isonim_tui_serve/story_dispatch
import ./isonim_tui_serve/token_file
import ./isonim_tui_serve/http_request

export packet, wsframe, story_dispatch, token_file, http_request

const
  WebSocketGuid* = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    ## Magic GUID required by RFC 6455 §1.3 to compute the handshake
    ## accept-key.

  DefaultAddress* = "127.0.0.1"
    ## The interface `ServeConfig.address` names when the caller leaves it
    ## unset: loopback only. Listening on any other interface is an explicit
    ## choice, and `listen` accepts it only together with a
    ## `ServeConfig.authCheck`.

  BridgeSubprotocol* = "isonim-tui-serve"
    ## The WebSocket subprotocol a client offers, and the one the `101`
    ## reply selects when it was offered. It carries no secret.

  LaunchTokenSubprotocolPrefix* = "isonim-tui-serve.token."
    ## A client presents the launch token as one more offered subprotocol:
    ## this prefix followed by the token. A browser's `WebSocket` cannot set
    ## any other request header, and every other client can send this one.

  LaunchTokenBytes* = 32
    ## The launch token's length in random bytes (256 bits); its text is
    ## twice as many lowercase hexadecimal digits.

  ChildReapTimeoutMs* = 3000
    ## How long `bridgeOnce` waits for a terminated child before killing it.
    ## Long enough for a hosted app that closes a database or a debugger
    ## engine on SIGTERM; short enough that a wedged one cannot hold the
    ## accept loop.

# ---------------------------------------------------------------------------
# Server type
# ---------------------------------------------------------------------------

type
  AppLauncher* = proc (): Process {.gcsafe.}
    ## Launches the hosted app. Returns a Process whose stdin/stdout
    ## carry the packet stream. The server takes ownership and ships
    ## bytes between it and the websocket peer.

  ConnectionHandler* = proc (client: AsyncSocket): Future[void] {.closure,
                                                               gcsafe.}
    ## Takes over one accepted WebSocket connection, for a program that
    ## serves the stream itself instead of hosting an app process (see
    ## `ServeConfig.onConnection`). Called after the `101` reply has been
    ## sent, so every check the server applies to an upgrade has passed.
    ## `client` then carries RFC 6455 frames in both directions (the
    ## `wsframe` module reads and writes them); the handler owns it and
    ## closes it when it is done. A handler that raises has the socket
    ## closed for it, and the server keeps serving.

  AuthCheck* = proc (req: Request): bool {.closure, gcsafe.}
    ## Decides whether one incoming HTTP request may be served. Called for
    ## every request, the WebSocket upgrade included, before anything else
    ## looks at it; `false` answers `403 Forbidden`, so a rejected upgrade is
    ## never switched to WebSocket and starts no hosted app. This library
    ## implements no check of its own: the deployment that embeds the server
    ## supplies whichever one it needs.

  NonLoopbackBindError* = object of CatchableError
    ## Raised by `listen` (and so by `serve`) when `ServeConfig.address` is
    ## not a loopback address and no `ServeConfig.authCheck` is configured.
    ## Raised before any socket is created.

  StaticFile* = object
    ## One file of an IN-MEMORY static bundle, served without touching the
    ## filesystem.
    ##
    ## Exists because a host that embeds its frontend in its own executable
    ## (`staticRead`) has nothing to point `staticDir` at: staging the bundle
    ## into a temporary directory at startup would make "served from the
    ## binary" true only of where the bytes came from, and would leave a
    ## directory behind on every abnormal exit. `path` is matched against the
    ## request path exactly as it arrives, with `/` normalised to
    ## `/index.html` by the caller in `serveStatic`.
    path*: string
    mime*: string
    body*: string

  ServeConfig* = object
    port*: Port
      ## `Port(0)` asks the kernel for an ephemeral port. The bound port is
      ## then readable from `boundPort` AFTER `listen`, which is the only way
      ## a caller can report it — `cfg.port` still says 0.
    address*: string = DefaultAddress
      ## The interface to bind: loopback (`DefaultAddress`) unless the caller
      ## sets it. Any address `isLoopbackAddress` rejects (`""` and
      ## `"0.0.0.0"` mean every IPv4 interface, `"::"` every IPv6 one)
      ## requires `authCheck`; without one `listen` raises
      ## `NonLoopbackBindError`. An IPv6 literal is bound as IPv6. The
      ## default applies to object construction and `default(T)`; a bare
      ## `var cfg: T` is zero-initialised to `""` and is therefore refused,
      ## never bound to every interface. Carried in
      ## the config rather than passed to `serve` so that `listen` /
      ## `boundPort` / `acceptLoop` and the one-call `serve` cannot disagree
      ## about it.
    authCheck*: AuthCheck
      ## The place where a deployment plugs in its own authentication check;
      ## see `AuthCheck`. `nil` (the default) admits every request, which is
      ## accepted only on a loopback address.
    allowedOrigins*: seq[string]
      ## Page origins, besides this bridge's own, that may open a WebSocket
      ## here. A browser sends `Origin` on every WebSocket handshake and does
      ## not apply the same-origin policy to it, so a page at any other
      ## origin can otherwise connect to a loopback bridge and drive the
      ## hosted app. An upgrade whose `Origin` is present and matches neither
      ## an origin this server is serving — the scheme, host and bound port,
      ## including the loopback spellings `localhost`, `127.0.0.1` and
      ## `[::1]` — nor an entry here is answered `403 Forbidden` before the
      ## protocol switch, and the hosted app is not started. A request with
      ## no `Origin` header is not refused by this check. The check runs
      ## whether or not `authCheck` is set; `authCheck` still decides every
      ## request first. Entries are serialized origins (`http://host:port`,
      ## `https://host`). Empty by default.
    staticDir*: string
    staticFiles*: seq[StaticFile]
      ## Consulted BEFORE `staticDir`. Empty by default, so a caller that only
      ## sets `staticDir` behaves exactly as before.
    launchApp*: AppLauncher
    onConnection*: ConnectionHandler
      ## Used instead of `launchApp` when set: each accepted WebSocket
      ## connection is handed to it. The upgrade passes through the same
      ## checks either way (`authCheck`, the `Origin` check and the launch
      ## token), and an upgrade that fails one never reaches it.

  Server* = ref object
    cfg: ServeConfig
    httpServer: AsyncHttpServer
    listening: bool
    token: string

# ---------------------------------------------------------------------------
# Handshake
# ---------------------------------------------------------------------------

static:
  # `token_file` checks a leftover file's text against this length.
  doAssert LaunchTokenHexLen == 2 * LaunchTokenBytes

proc mintLaunchToken(): string =
  ## `LaunchTokenBytes` bytes from the operating system's CSPRNG, as
  ## lowercase hex. Raises `OSError` when the system has none to give.
  var raw: array[LaunchTokenBytes, byte]
  if not urandom(raw):
    raiseOSError(osLastError(), "isonim-tui-serve: no random bytes for the " &
                 "launch token")
  result = newStringOfCap(2 * LaunchTokenBytes)
  for b in raw:
    result.add(toHex(int(b), 2).toLowerAscii())

proc launchTokenMatches*(presented, expected: string): bool =
  ## Whether `presented` is `expected`, compared in time that depends only
  ## on the lengths, never on where the first differing byte is. An empty
  ## `expected` matches nothing.
  var diff = presented.len xor expected.len
  for i in 0 ..< expected.len:
    let p = if i < presented.len: ord(presented[i]) else: 0
    diff = diff or (p xor ord(expected[i]))
  diff == 0 and expected.len > 0

proc launchTokenProtocolHeader*(token: string): string =
  ## The `Sec-WebSocket-Protocol` value a non-browser client sends to
  ## present `token`: `BridgeSubprotocol`, then the token entry.
  BridgeSubprotocol & ", " & LaunchTokenSubprotocolPrefix & token

proc computeAcceptKey*(clientKey: string): string =
  ## RFC 6455 §1.3: SHA-1(clientKey ++ guid), base64-encoded.
  let combined = clientKey & WebSocketGuid
  {.push warning[Deprecated]: off.}
  let digest = sha1Mod.secureHash(combined)
  let bytes = sha1Mod.Sha1Digest(digest)
  {.pop.}
  # `Sha1Digest` is a 20-byte array; need raw bytes for base64.
  var raw = newString(20)
  for i in 0 ..< 20: raw[i] = char(bytes[i])
  encode(raw)

proc readHeader(headers: HttpHeaders; key: string): string =
  if headers.hasKey(key):
    let vs = headers[key]
    result = $vs
  else:
    result = ""

# ---------------------------------------------------------------------------
# Packet bridge
# ---------------------------------------------------------------------------

type
  BridgeStop = ref object
    ## Set by `bridgeOnce` when its connection is over, BEFORE the child's
    ## descriptors are closed. The two readers and the writer below poll a
    ## raw descriptor between `sleepAsync`s, and a descriptor number is
    ## reused by the next connection as soon as it is closed: a reader that
    ## woke after the close and read "its" number would take the NEXT
    ## connection's bytes — measured: a second connection lost its app's
    ## first packet, the reply to the client's first packet (its `caps|`
    ## declaration).
    stopped: bool

proc forwardChildStdoutToWs(child: Process; client: AsyncSocket;
                            stop: BridgeStop) {.async.} =
  ## Read framed packets from the child's stdout (non-blocking) and
  ## forward them as WebSocket binary messages.
  var parser = initPacketParser()
  let pipe = child.outputHandle
  makePollable(pipe)
  var chunk = ""
  while not stop.stopped:
    case readAvailable(pipe, chunk)
    of pipeData:
      parser.feedString(chunk)
      while parser.pendingPackets() > 0:
        let (ok, kind, payload) = parser.pop()
        if not ok: break
        let framed = encodePacket(kind, payload)
        let frame = encodeWsBinaryFrame(framed)
        try:
          await client.send(frame)
        except OSError, IOError:
          return
    of pipeClosed:
      # EOF — child closed stdout.
      return
    of pipeEmpty:
      # Yield to the dispatcher for ~10 ms; fresh bytes might be
      # waiting after that.
      await sleepAsync(10)

proc writeToChild(pipe: FileHandle; data: string;
                  stop: BridgeStop): Future[bool] {.async.} =
  ## Write all of `data` to the child. While the pipe is full the dispatcher
  ## runs on, so what the child writes meanwhile is still forwarded. False
  ## when the child closed its end or the connection is over.
  var start = 0
  while start < data.len:
    if stop.stopped: return false
    let wrote = writeAvailable(pipe, data, start)
    if wrote < 0: return false
    if wrote == 0: await sleepAsync(1)
    start += wrote
  return true

proc forwardWsToChildStdin(client: AsyncSocket; child: Process;
                           stop: BridgeStop) {.async.} =
  ## Read WebSocket frames from the client and forward each binary
  ## message's payload (which is itself one framed packet) to the
  ## child process's stdin.
  var dec = initWsFrameDecoder()
  let pipe = child.inputHandle
  makeWritable(pipe)
  let clientFd = AsyncFD(getFd(client))
  while not client.isClosed:
    # Read directly from the underlying AsyncFD: `client.recv()` /
    # `client.recvInto()` on a buffered AsyncSocket keeps looping
    # readIntoBuf until either the requested size is filled or the
    # peer hangs up — useless for incremental frame parsing where the
    # next-frame size is unknown. Going one level lower returns
    # whatever the kernel hands us right now.
    var rawBuf = newString(4096)
    let n = await asyncdispatch.recvInto(clientFd, addr rawBuf[0],
                                         rawBuf.len)
    if n <= 0: break
    dec.feed(rawBuf[0 ..< n])
    while true:
      let msg = dec.popMessage()
      if not msg.complete: break
      if msg.opcode == wsOpClose:
        return
      if msg.opcode == wsOpBinary or msg.opcode == wsOpText:
        if not await writeToChild(pipe, msg.payload, stop): return
    if dec.closeCode != 0:
      # The decoder refused a frame: by its length (`MaxWsFramePayload`),
      # or by an undefined opcode or a reserved bit in its first byte. The
      # frames before it have been forwarded above and nothing after it is;
      # this connection ends here with a Close frame naming the reason
      # (RFC 6455 §7.4.1: 1009, message too big, or 1002, protocol error),
      # and the server goes on serving the others.
      try:
        await client.send(encodeWsCloseFrame(dec.closeCode))
      except CatchableError:
        discard
      return

proc drainChildStderr(child: Process; stop: BridgeStop) {.async.} =
  ## Copy the child's stderr to ours, forever.
  ##
  ## NOT LOGGING FOR ITS OWN SAKE — this prevents a HANG. `startProcess`
  ## without `poParentStreams` gives the child a *pipe* for stderr, and a pipe
  ## nobody reads fills at 64 KB on Linux; the next write blocks the child
  ## indefinitely, in the middle of whatever it was doing, and from the
  ## browser's side that is a session that silently stops painting. A hosted
  ## app that logs — a debugger engine, say — reaches that in seconds.
  ##
  ## Prefixed, so an operator can tell the bridge's own diagnostics from the
  ## hosted app's.
  ##
  ## NO-OP WHEN THE CHILD HAS ONLY ONE PIPE. `startProcess` with
  ## `poStdErrToStdOut` sets `errHandle = outHandle` (osproc) —
  ## the same fd under two names, not two fds. There is then no second pipe
  ## that can fill, so the hang above is not reachable and this proc has
  ## nothing to prevent; what it *would* do is become a second reader of the
  ## packet stream, and `read(2)` gives each chunk to exactly one reader. The
  ## packets it won would never reach the browser — they would be printed
  ## here, as `[app]`-prefixed lines, which is precisely how the defect was
  ## first seen. Measured before this guard: 400 packets sent, 1 delivered.
  ##
  ## The check lives HERE rather than at the call sites because `AppLauncher`
  ## is supplied by the host: this library cannot choose the child's process
  ## options, only refuse to read a pipe that is already being read.
  let pipe = child.errorHandle
  if pipe == child.outputHandle:
    return
  makePollable(pipe)
  var chunk = ""
  while not stop.stopped:
    case readAvailable(pipe, chunk)
    of pipeData:
      for line in chunk.splitLines():
        if line.len > 0:
          try: stderr.writeLine("[app] " & line) except IOError: discard
    of pipeClosed:
      return
    of pipeEmpty:
      await sleepAsync(20)

proc bridgeOnce(client: AsyncSocket; child: Process) {.async.} =
  ## Run the two halves concurrently until either side hangs up.
  let stop = BridgeStop()
  let outFut = forwardChildStdoutToWs(child, client, stop)
  let inFut = forwardWsToChildStdin(client, child, stop)
  # Not awaited by the bridge: a hosted app that never writes to stderr would
  # otherwise keep the connection open after both real halves had finished.
  # It ends at EOF, or at `stop` (below), before the descriptor is closed.
  let errFut = drainChildStderr(child, stop)
  await outFut or inFut
  stop.stopped = true
  try: client.close() except CatchableError: discard
  try: child.terminate() except CatchableError: discard
  # AND REAPED. `terminate` only sends the signal; without a `waitForExit` the
  # exited child stays a zombie for the life of the bridge and its own
  # grandchildren are never collected either — one leaked process table entry
  # per browser connection, which is exactly the shape of leak a long-running
  # dev server must not have. Bounded, because a child that ignores SIGTERM
  # must not wedge the accept loop; on the timeout it is killed outright and
  # then reaped.
  try:
    if child.waitForExit(ChildReapTimeoutMs) < 0:
      child.kill()
      discard child.waitForExit(ChildReapTimeoutMs)
  except CatchableError:
    discard
  # Both readers see `stop` at their next wake (each sleeps at most 20 ms)
  # and return without reading again; only then are the descriptors closed.
  if not outFut.finished:
    try: await outFut except CatchableError: discard
  if not errFut.finished:
    try: await errFut except CatchableError: discard
  try: child.close() except CatchableError: discard

# ---------------------------------------------------------------------------
# HTTP request handler
# ---------------------------------------------------------------------------

proc mimeForPath(path: string): string =
  if path.endsWith(".html"): "text/html; charset=utf-8"
  elif path.endsWith(".js"): "application/javascript"
  elif path.endsWith(".css"): "text/css"
  else: "application/octet-stream"

proc staticRelativePath*(urlPath: string;
                         dosPaths = doslikeFileSystem): string =
  ## `urlPath` as a path relative to `staticDir`, or "" when it names
  ## something else: a `..` segment, a NUL, or, under `dosPaths`, a `:` (a
  ## drive or a file stream) or a segment of dots and spaces only, which
  ## Windows shortens. With `dosPaths` a backslash separates segments as `/`
  ## does; elsewhere it is an ordinary character of a file name.
  let seps = if dosPaths: {'/', '\\'} else: {'/'}
  let relative = urlPath.strip(trailing = false, chars = seps)
  if '\0' in relative or (dosPaths and ':' in relative):
    return ""
  for segment in relative.split(seps):
    if segment == "..":
      return ""
    if dosPaths and segment.len > 1 and segment.allCharsInSet({'.', ' '}):
      return ""
  relative

proc staticFilePath*(staticDir, urlPath: string): string =
  ## The file `urlPath` names inside `staticDir`, resolved (symlinks too,
  ## where `expandFilename` follows them), or "" when there is none or it
  ## lies outside the resolved `staticDir`.
  let relative = staticRelativePath(urlPath)
  if staticDir.len == 0 or relative.len == 0:
    return ""
  try:
    var root = expandFilename(staticDir)
    if not root.endsWith(DirSep):
      root.add DirSep
    let full = expandFilename(staticDir / relative)
    if full.startsWith(root) and fileExists(full): full else: ""
  except OSError:
    ""

proc serveStatic(req: Request; cfg: ServeConfig) {.async.} =
  ## Serve a single file: from `cfg.staticFiles` if the path is in the
  ## in-memory bundle, otherwise from `cfg.staticDir`. For the bridge demo we
  ## map "/" → "index.html" and any other path → that file under
  ## `staticDir`. Only a file that lies inside `staticDir` once resolved is
  ## served (`staticFilePath`).
  var path = req.url.path
  if path == "/" or path == "":
    path = "/index.html"
  if "/.." in path or path.startsWith(".."):
    await req.respond(Http400, "bad path")
    return
  # THE IN-MEMORY BUNDLE FIRST, and no filesystem access at all when it hits:
  # an embedded frontend must not be shadowed by a same-named file that
  # happens to sit in the working directory.
  for f in cfg.staticFiles:
    if f.path == path:
      let mime = if f.mime.len > 0: f.mime else: mimeForPath(path)
      var headers = newHttpHeaders([("Content-Type", mime)])
      await req.respond(Http200, f.body, headers)
      return
  let full = staticFilePath(cfg.staticDir, path)
  if full.len == 0:
    await req.respond(Http404, "not found: " & path)
    return
  let body = readFile(full)
  let mime = mimeForPath(path)
  var headers = newHttpHeaders([("Content-Type", mime)])
  await req.respond(Http200, body, headers)

proc handleWebSocketUpgrade(req: Request; cfg: ServeConfig;
                            selectProtocol: bool) {.async.} =
  ## Complete the RFC 6455 handshake, then hand the socket to
  ## `cfg.onConnection`, or bridge it to a freshly-spawned child app
  ## process. `selectProtocol`: the client offered
  ## `BridgeSubprotocol`, so the reply selects it (a browser that offered
  ## subprotocols fails a reply that selects none). The token entry is
  ## never selected, so the reply does not carry it.
  let key = readHeader(req.headers, "Sec-WebSocket-Key")
  if key.len == 0:
    await req.respond(Http400, "missing Sec-WebSocket-Key")
    return
  let accept = computeAcceptKey(key.strip())
  var resp = "HTTP/1.1 101 Switching Protocols\r\n" &
             "Upgrade: websocket\r\n" &
             "Connection: Upgrade\r\n" &
             "Sec-WebSocket-Accept: " & accept & "\r\n"
  if selectProtocol:
    resp.add("Sec-WebSocket-Protocol: " & BridgeSubprotocol & "\r\n")
  resp.add("\r\n")
  await req.client.send(resp)
  # The connection has now left the HTTP layer; we own the socket.
  if cfg.onConnection != nil:
    try:
      await cfg.onConnection(req.client)
    except CatchableError:
      try: req.client.close() except CatchableError: discard
    return
  if cfg.launchApp == nil:
    try: req.client.close() except CatchableError: discard
    return
  let child = cfg.launchApp()
  await bridgeOnce(req.client, child)

# ---------------------------------------------------------------------------
# WebSocket Origin
# ---------------------------------------------------------------------------

type
  ParsedOrigin = object
    ## One serialized origin (`scheme://host:port`). `ok` is false when the
    ## text is not an origin — `null`, a path, a missing host.
    ok: bool
    scheme: string
    host: string
    port: int

proc parsePortToken(token: string): int =
  ## A decimal port in 1..65535, with no leading zero. 0 means "not a port":
  ## `08765` must not compare equal to `8765`.
  if token.len == 0 or token.len > 5: return 0
  if token.len > 1 and token[0] == '0': return 0
  var n = 0
  for c in token:
    if c notin {'0'..'9'}: return 0
    n = n * 10 + (ord(c) - ord('0'))
  if n < 1 or n > 65535: return 0
  n

proc defaultOriginPort(scheme: string): int =
  ## The port a serialized origin omits. 0 means the scheme has none, so
  ## the port has to be written out.
  case scheme
  of "http", "ws": 80
  of "https", "wss": 443
  else: 0

proc schemeCharsOk(scheme: string): bool =
  if scheme.len == 0: return false
  for c in scheme:
    if c notin {'a'..'z', '0'..'9', '+', '-', '.'}: return false
  true

proc parseOrigin(raw: string): ParsedOrigin =
  ## Parse one origin. Scheme and host are lowercased; a missing port is
  ## the scheme's default, so `http://host` and `http://host:80` are the
  ## same origin. A single trailing slash is ignored. Anything that is not
  ## one origin — a path, a query, a userinfo, an unbracketed IPv6 address,
  ## the opaque origin `null` — comes back with `ok == false`, and a check
  ## that requires a match then refuses it.
  var s = raw.strip()
  if s.len > 1 and s[^1] == '/':
    s.setLen(s.len - 1)
  let sep = s.find("://")
  if sep <= 0: return
  let scheme = s[0 ..< sep].toLowerAscii()
  if not schemeCharsOk(scheme): return
  let rest = s[sep + 3 .. ^1]
  if rest.len == 0: return
  if rest.contains({'/', '?', '#', '@', ' ', '\\', '\t'}): return
  var host = ""
  var portToken = ""
  if rest[0] == '[':
    let bracket = rest.find(']')
    if bracket < 2: return
    host = rest[1 ..< bracket].toLowerAscii()
    if host.len == 0 or '[' in host or ']' in host: return
    let after = rest[bracket + 1 .. ^1]
    # Nothing after the brackets: the scheme's default port. A port is
    # `:digits`. Anything else (`[::1]extra`, `[:]`) is not an origin.
    if after.len > 0:
      if after.len == 1 or after[0] != ':':
        return
      portToken = after[1 .. ^1]
  else:
    let colons = rest.count(':')
    if colons > 1:
      # An IPv6 address belongs in brackets. Guessing where the port is
      # would accept a spelling no browser sends and reject one it does.
      return
    elif colons == 1:
      let colon = rest.find(':')
      if colon <= 0: return
      host = rest[0 ..< colon].toLowerAscii()
      portToken = rest[colon + 1 .. ^1]
    else:
      host = rest.toLowerAscii()
  if host.len == 0: return
  let port =
    if portToken.len == 0: defaultOriginPort(scheme)
    else: parsePortToken(portToken)
  if port == 0: return
  ParsedOrigin(ok: true, scheme: scheme, host: host, port: port)

proc originHost(address: string): string =
  ## The host spelling of `address` inside an origin, or "" when `address`
  ## is not one host. A wildcard (`""`, `0.0.0.0`, `::`) is every interface,
  ## and a browser never puts that in `Origin`. An IPv6 address is bracketed.
  let a = address.strip().toLowerAscii()
  if a.len == 0 or a == "0.0.0.0" or a == "::" or a == "*":
    return ""
  if a[0] == '[':
    if a[^1] != ']' or a.len < 3: return ""
    return a
  if ':' in a:
    return "[" & a & "]"
  a

proc addUniqueHost(hosts: var seq[string]; address: string) =
  let host = originHost(address)
  if host.len == 0: return
  for existing in hosts:
    if existing == host: return
  hosts.add(host)

proc originsOf(cfg: ServeConfig; boundAddr: string;
               boundPort: Port): seq[ParsedOrigin] =
  ## The origins an upgrade may name: this server's own, then
  ## `cfg.allowedOrigins`.
  ##
  ## Own means the scheme, host and port the bridge is serving on. The
  ## scheme is `http` — this server does not speak TLS. The port is the
  ## bound one, never `cfg.port`, which stays 0 when the kernel chose it.
  ## The host is the address that was asked for and the address the socket
  ## is bound to, plus the loopback spellings of that port (`localhost`,
  ## `127.0.0.1`, `[::1]`): a page opened as `localhost` sends that origin
  ## even when the socket is bound to `127.0.0.1`, and the connection
  ## arrives there all the same.
  var hosts: seq[string] = @[]
  addUniqueHost(hosts, "localhost")
  addUniqueHost(hosts, "127.0.0.1")
  addUniqueHost(hosts, "::1")
  addUniqueHost(hosts, cfg.address)
  addUniqueHost(hosts, boundAddr)
  for host in hosts:
    let parsed = parseOrigin("http://" & host & ":" & $int(boundPort))
    if parsed.ok: result.add(parsed)
  for extra in cfg.allowedOrigins:
    let parsed = parseOrigin(extra)
    if parsed.ok: result.add(parsed)

proc upgradeOriginAllowed(req: Request; cfg: ServeConfig; boundAddr: string;
                          boundPort: Port): bool =
  ## Whether this upgrade's `Origin` may proceed.
  ##
  ## No header: a non-browser client (a test, a command-line tool, another
  ## process). Those clients are not the browser attack this check exists
  ## for, and refusing them would break every one of them; they still have
  ## to present the launch token (`launchToken`). A header that is
  ## present has to be exactly one allowed origin; an empty one, `null`, a
  ## list of several (`a, b`) or a foreign page is not. A browser sends one
  ## serialized origin, never a list, and checking only one member of a
  ## list would let the request choose which member is checked. (The HTTP
  ## layer keeps only the last of several `Origin` lines, so that is the one
  ## checked; a client that can write several lines can also write none.)
  if not req.headers.hasKey("Origin"):
    return true
  let values = seq[string](req.headers["Origin"])
  if values.len != 1:
    return false
  let presented = parseOrigin(values[0])
  if not presented.ok:
    return false
  for allowed in originsOf(cfg, boundAddr, boundPort):
    if presented.scheme == allowed.scheme and
       presented.host == allowed.host and
       presented.port == allowed.port:
      return true
  false

# ---------------------------------------------------------------------------
# Launch token
# ---------------------------------------------------------------------------

type
  OfferedProtocols = object
    bridge: bool
      ## `BridgeSubprotocol` was offered.
    tokenEntries: int
      ## How many offered subprotocols carry `LaunchTokenSubprotocolPrefix`.
    token: string
      ## The last such entry's token.

proc offeredProtocols(req: Request): OfferedProtocols =
  ## The subprotocols the upgrade offers. The HTTP layer splits a header's
  ## value at commas and keeps the last of several header lines.
  if not req.headers.hasKey("Sec-WebSocket-Protocol"):
    return
  for value in seq[string](req.headers["Sec-WebSocket-Protocol"]):
    for item in value.split(','):
      let entry = item.strip()
      if entry == BridgeSubprotocol:
        result.bridge = true
      elif entry.startsWith(LaunchTokenSubprotocolPrefix):
        inc result.tokenEntries
        result.token = entry[LaunchTokenSubprotocolPrefix.len .. ^1]

proc upgradeTokenAccepted(offered: OfferedProtocols; token: string): bool =
  ## Exactly one token entry, and it is this launch's token.
  offered.tokenEntries == 1 and launchTokenMatches(offered.token, token)

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

proc isLoopbackAddress*(address: string): bool =
  ## Whether `address` names only the loopback interface: an IPv4 address in
  ## 127.0.0.0/8, the IPv6 address `::1`, or the name `localhost`. `""` (every
  ## interface), `0.0.0.0`, `::`, every other address and every other host
  ## name are not: a name other than `localhost` may resolve anywhere.
  if cmpIgnoreCase(address, "localhost") == 0:
    return true
  if not isIpAddress(address):
    return false
  let ip = parseIpAddress(address)
  case ip.family
  of IpAddressFamily.IPv4:
    result = ip.address_v4[0] == 127'u8
  of IpAddressFamily.IPv6:
    result = ip == parseIpAddress("::1")

proc bindDomain(address: string): Domain =
  ## `asynchttpserver.listen` binds IPv4 unless told otherwise, so an IPv6
  ## literal such as `::1` needs `AF_INET6` to be bindable at all.
  if isIpAddress(address) and
     parseIpAddress(address).family == IpAddressFamily.IPv6:
    AF_INET6
  else:
    AF_INET

proc describeAddress(address: string): string =
  if address.len == 0: "every interface (\"\")" else: address

proc requireBindAllowed*(cfg: ServeConfig) =
  ## Raise `NonLoopbackBindError` unless `cfg` may be listened on: the
  ## address is loopback, or an `authCheck` is configured. `listen` calls
  ## it before creating the socket; a CLI can call it to fail early.
  if not isLoopbackAddress(cfg.address) and cfg.authCheck == nil:
    raise newException(NonLoopbackBindError,
      "refusing to listen on " & describeAddress(cfg.address) &
      ": listening on a non-loopback address requires an authentication " &
      "check (ServeConfig.authCheck)")

proc newServer*(cfg: ServeConfig): Server =
  ## Mints this server's launch token (`launchToken`). Raises `OSError` when
  ## the operating system has no random bytes to give.
  Server(cfg: cfg, httpServer: newAsyncHttpServer(), listening: false,
         token: mintLaunchToken())

proc launchToken*(s: Server): string =
  ## The token every WebSocket upgrade to this server must present: minted
  ## by `newServer` from the operating system's CSPRNG, `LaunchTokenBytes`
  ## random bytes as lowercase hex, fixed for the server's life. A client
  ## offers it as the subprotocol `LaunchTokenSubprotocolPrefix & token`
  ## (`launchTokenProtocolHeader`); an upgrade without it, or with any other
  ## value, is answered `401` before the protocol switch. Hand it only to
  ## the client this server is for, and do not log it.
  s.token

proc releaseStoredSocket(httpServer: AsyncHttpServer) =
  ## Close the socket `asynchttpserver.listen` stored, when it stored one.
  ## That proc assigns the socket before `bindAddr`, so a failed bind
  ## leaves an open descriptor there. `AsyncHttpServer.close` dereferences
  ## the field, and `newAsyncSocket` itself can fail before anything is
  ## stored, so a nil field is left alone. Closing an already-closed
  ## socket (one a previous attempt stored) is a no-op.
  privateAccess(AsyncHttpServer)
  if not httpServer.socket.isNil:
    httpServer.close()

proc listen*(s: Server) =
  ## Bind and listen, WITHOUT accepting anything yet.
  ##
  ## Split out of `serve` for one reason, and it is a testability reason with a
  ## product consequence: `ServeConfig.port` may be `Port(0)`, and the only
  ## moment at which the kernel's answer exists is between the `bind` and the
  ## first `accept`. A caller that has to print "listening on …" — or a test
  ## that has to connect without guessing — needs to run code in that gap.
  ## `serve` is `listen` + `acceptLoop`, so nothing that used it changes.
  ##
  ## Idempotent: a second call is a no-op rather than a second socket, because
  ## the port a caller already reported must not silently become a different
  ## one.
  ##
  ## Raises `NonLoopbackBindError`, before any socket exists, when
  ## `cfg.address` is not loopback and `cfg.authCheck` is nil.
  ## A bind failure (`EADDRINUSE`, `EADDRNOTAVAIL`, ...) is raised
  ## unchanged, after the socket stored before `bindAddr` is closed, so a
  ## retry does not leak a descriptor.
  if s.listening:
    return
  requireBindAllowed(s.cfg)
  try:
    s.httpServer.listen(s.cfg.port, s.cfg.address, bindDomain(s.cfg.address))
  except CatchableError as err:
    # The socket is already stored. Release it, then re-raise that same
    # error object so a cleanup failure cannot replace the bind error.
    try:
      releaseStoredSocket(s.httpServer)
    except CatchableError:
      discard
    raise err
  s.listening = true

proc boundPort*(s: Server): Port =
  ## The port actually bound, which is the ONLY meaningful answer when
  ## `cfg.port` is 0. Callable only after `listen`; before it, the underlying
  ## socket does not exist and `getPort` would fault, so this reports the
  ## configured port instead of crashing.
  if not s.listening: s.cfg.port else: s.httpServer.getPort()

proc boundAddress*(s: Server): string =
  ## The address the listening socket is actually bound to, read back from
  ## the socket (`getsockname`), so it reports what the kernel did rather
  ## than what the config asked for. Before `listen` it reports
  ## `cfg.address`.
  if not s.listening:
    return s.cfg.address
  # `asynchttpserver` keeps its socket private and offers only `getPort`;
  # `privateAccess` reads the same socket that `getPort` reads.
  privateAccess(AsyncHttpServer)
  result = getLocalAddr(s.httpServer.socket)[0]

proc pageUrl*(s: Server): string =
  ## The page's URL with this launch's token in its fragment:
  ## `http://<host>:<port>/#token=<launchToken>`. A browser never sends the
  ## fragment to the server; the reference page reads the token from it,
  ## removes it from the address bar and its history entry, and presents
  ## it on the upgrade. Meaningful after `listen`. A wildcard bind names
  ## the loopback host of its family. The URL carries the token: hand it
  ## only to the client this server is for.
  var host = originHost(s.boundAddress())
  if host.len == 0:
    host = if ':' in s.boundAddress(): "[::1]" else: "127.0.0.1"
  "http://" & host & ":" & $int(s.boundPort()) & "/#token=" & s.token

proc handler(req: Request; server: Server) {.async.} =
  # The authentication check comes first, ahead of the upgrade branch: a
  # rejected WebSocket upgrade gets a plain HTTP 403 and never reaches the
  # `101 Switching Protocols` reply, `launchApp` or `onConnection`.
  let cfg = server.cfg
  if cfg.authCheck != nil and not cfg.authCheck(req):
    await req.respond(Http403, "forbidden")
    return
  let upgrade = readHeader(req.headers, "Upgrade")
  if upgrade.toLowerAscii == "websocket":
    # ORIGIN, BEFORE THE PROTOCOL SWITCH. A browser sends `Origin` on every
    # WebSocket handshake and does not apply the same-origin policy to it
    # (RFC 6455 §10.2), so a page at any other origin open in this browser
    # can otherwise connect to a loopback bridge and drive the hosted app.
    # A present `Origin` that is not one of this server's own origins, and
    # not listed in `allowedOrigins`, is a 403 here: no `101`, and
    # neither `launchApp` nor `onConnection` is called. The check runs
    # whether or not `authCheck` is set; the check above still decides the
    # request first.
    if not upgradeOriginAllowed(req, cfg, server.boundAddress(),
                                server.boundPort()):
      await req.respond(Http403, "forbidden")
      return
    # THE LAUNCH TOKEN, BEFORE THE PROTOCOL SWITCH: exactly one offered
    # `isonim-tui-serve.token.<token>` subprotocol, equal to this server's
    # `launchToken` (compared in constant time). Anything else is a 401
    # here: no `101`, and no `launchApp` or `onConnection`. It runs after
    # `authCheck` and the `Origin` check, which it does not replace.
    let offered = offeredProtocols(req)
    if not upgradeTokenAccepted(offered, server.token):
      await req.respond(Http401, "unauthorized", newHttpHeaders(
        [("WWW-Authenticate", "isonim-tui-serve-launch-token")]))
      return
    await handleWebSocketUpgrade(req, cfg, offered.bridge)
  else:
    await serveStatic(req, cfg)

proc acceptLoop*(s: Server) {.async.} =
  ## Accept forever. `listen` must have been called. Each connection's
  ## requests are read by `serveConnection` (`http_request.nim`), which
  ## bounds every body by `MaxRequestBody` and ends only its own
  ## connection on an error.
  proc cb(req: Request) {.async.} =
    await handler(req, s)
  # `asynchttpserver` keeps its socket private; `privateAccess` reads the
  # same socket its own `acceptRequest` accepts on.
  privateAccess(AsyncHttpServer)
  while true:
    let (address, client) = await s.httpServer.socket.acceptAddr()
    asyncCheck serveConnection(client, address, cb)

proc serve*(s: Server) {.async.} =
  ## Block-forever serve loop. Run it with `waitFor`.
  s.listen()
  await s.acceptLoop()

proc close*(s: Server) =
  ## Stop listening. Open bridged connections are owned by their own futures
  ## and are not touched here.
  if s.listening:
    s.httpServer.close()
    s.listening = false

proc port*(s: Server): Port = s.cfg.port

# ---------------------------------------------------------------------------
# Tiny CLI
# ---------------------------------------------------------------------------

when isMainModule:
  const Usage = """
Usage: isonim_tui_serve --app <command> [options]

  --app <command>    the TUI app to host, started once per connection
  --port <n>         port to listen on (default 8765; 0 lets the kernel pick)
  --address <ip>     interface to listen on (default 127.0.0.1). Loopback by
                     default; listening on other interfaces requires an
                     authentication check, which only a program embedding
                     the server can configure (ServeConfig.authCheck), so
                     this command refuses any non-loopback address.
  --static <dir>     directory of static files to serve (default static)
  --token-file [path]
                     write this launch's token to <path>, readable by this
                     user only (mode 0600), and remove it when the server
                     ends (SIGINT, SIGTERM, SIGHUP, SIGQUIT or an error;
                     on Windows Ctrl+C, Ctrl+Break, the console closing
                     or an error). An existing path is
                     refused, unless it is a token file left by a server
                     that no longer runs; a symlink is always refused.
                     Without a path:
                     $XDG_RUNTIME_DIR/isonim-tui-serve-<pid>.token, or that
                     name in %LOCALAPPDATA%\Temp on Windows. Every
                     WebSocket client must present the token.
  --no-print-url     do not print the page URL (it carries the token) even
                     when standard output is a terminal
  --help             show this help

When standard output is a terminal, the page URL with the launch token in
its fragment is printed for a local human to open, unless --no-print-url is
given. Otherwise the token is written only to the --token-file.
"""

  proc main() =
    var port = 8765
    var address = DefaultAddress
    var staticDir = "static"
    var appCmd = ""
    var tokenFile = ""
    var wantTokenFile = false
    var printUrl = true
    var i = 1

    proc requireValue(opt: string): string =
      ## The next argument, or a refusal that names `opt` when it is missing.
      inc i
      if i > paramCount():
        quit("isonim-tui-serve: " & opt & ": missing value", 1)
      paramStr(i)

    proc parsePort(raw: string): int =
      ## `--port` is a whole number from 0 to 65535. 0 lets the kernel pick.
      ## `Port` keeps the lower 16 bits, so a value outside that range must
      ## be refused here, before anything listens.
      try:
        result = parseInt(raw)
      except ValueError:
        quit("isonim-tui-serve: --port: expected a whole number from 0 to 65535",
             1)
      if result < 0 or result > 65535:
        quit("isonim-tui-serve: --port: expected a whole number from 0 to 65535",
             1)

    while i <= paramCount():
      let arg = paramStr(i)
      case arg
      of "--port":
        port = parsePort(requireValue("--port"))
      of "--address":
        address = requireValue("--address")
      of "--static":
        staticDir = requireValue("--static")
      of "--app":
        appCmd = requireValue("--app")
      of "--token-file":
        wantTokenFile = true
        if i < paramCount() and not paramStr(i + 1).startsWith("--"):
          inc i
          tokenFile = paramStr(i)
      of "--no-print-url":
        printUrl = false
      of "--help", "-h":
        stdout.write(Usage)
        quit(0)
      else:
        quit("unknown arg: " & arg, 1)
      inc i
    if appCmd.len == 0:
      quit("--app <command> is required", 1)
    if wantTokenFile and tokenFile.len == 0:
      try:
        tokenFile = defaultLaunchTokenFile("isonim-tui-serve")
      except TokenFileError as e:
        quit("isonim-tui-serve: --token-file: " & e.msg, 1)
    let parts = appCmd.split(' ')
    let exe = parts[0]
    let args = if parts.len > 1: parts[1 ..^ 1] else: @[]
    let cfg = ServeConfig(
      port: Port(port),
      address: address,
      staticDir: staticDir,
      # NOT `poStdErrToStdOut`. The child's stdout is a *framed* wire — a
      # 1-byte kind and a 4-byte big-endian length per packet — so merging
      # stderr into it does not add noise, it desynchronises the stream: a
      # log line like "hello" is read as kind 'h' with a length of
      # 0x656c6c6f, and the parser then waits for 1.7 GB that never comes.
      # A separate stderr pipe keeps the app's diagnostics off the wire, and
      # `drainChildStderr` relays them here prefixed with `[app]`.
      launchApp: proc (): Process =
        startProcess(exe, args = args, options = {poUsePath}))
    let s = newServer(cfg)
    # LISTEN, THEN REPORT, THEN ACCEPT. `--port 0` asks the kernel to choose
    # and the answer only exists after the bind, so the line below prints the
    # address and port that were actually taken rather than the ones that
    # were asked for.
    try:
      s.listen()
    except NonLoopbackBindError as e:
      # The command line has no way to configure `authCheck`, so a
      # non-loopback `--address` always ends here.
      quit("isonim-tui-serve: " & e.msg &
           "; the command line cannot configure one", 1)
    # The token file exists before the listening line is printed, so a
    # supervisor that waits for that line can read it at once.
    if tokenFile.len > 0:
      try:
        publishLaunchToken(tokenFile, s.launchToken(), onSignals = true)
      except TokenFileError as e:
        quit("isonim-tui-serve: " & e.msg, 1)
    let bound = s.boundAddress()
    let host = if ':' in bound: "[" & bound & "]" else: bound
    # Token-free: this line is for supervisors and logs.
    echo "isonim-tui-serve listening on http://", host, ":",
         int(s.boundPort())
    if tokenFile.len > 0:
      echo "isonim-tui-serve launch token in ", tokenFile
    # The URL with the token goes to a terminal only, for a local human.
    if printUrl and isatty(stdout):
      echo "isonim-tui-serve open ", s.pageUrl()
    flushFile(stdout)
    try:
      waitFor s.acceptLoop()
    finally:
      # An error out of the accept loop ends the server: the file goes too.
      removeLaunchTokenFile()
  main()
