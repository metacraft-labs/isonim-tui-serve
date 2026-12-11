## isonim-tui-serve — websocket bridge for the M26 packet driver.
##
## Hosts a TUI app process (running with isonim-tui's `WebDriver`) and
## bridges the stdio packet stream (`D`/`M`/`P` packets, see the
## driver's module docstring) to a browser tab running xterm.js.
##
## Wire summary:
##
##   * Browser establishes a WebSocket connection to `ws://host:port/`.
##   * Each WebSocket *binary* message is one framed packet (`D`/`M`/`P`).
##   * `D` packets travel server → browser; the JS side decodes them
##     and feeds the payload bytes into `term.write(...)` on xterm.js.
##   * `P` and `M` packets travel browser → server; the server forwards
##     them to the hosted child app's stdin.
##
## Hand-rolled RFC 6455 framing (sec 5). The listening socket comes from
## `std/asynchttpserver`; each request on it is read by this module's
## bounded reader (`readRequest`), which holds the head and the body to
## fixed sizes and refuses transfer-coded bodies before reading them. We do
## not implement compression extensions, fragmented messages > 1 frame, or
## TLS — this is a development-time bridge, not a production-edge gateway.
##
## Every value flowing through the public API is value-typed. The
## server itself is a `ref object` because it owns a listening socket
## and a child process handle.

import std/[asynchttpserver, asyncdispatch, asyncnet, base64,
            httpcore, importutils, nativesockets, net, os, oserrors, osproc,
            posix, strutils, uri]
import std/sha1 as sha1Mod

import ./isonim_tui_serve/packet
import ./isonim_tui_serve/wsframe
import ./isonim_tui_serve/story_dispatch

export packet, wsframe, story_dispatch

const
  WebSocketGuid* = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    ## Magic GUID required by RFC 6455 §1.3 to compute the handshake
    ## accept-key.

  DefaultAddress* = "127.0.0.1"
    ## The interface `ServeConfig.address` names when the caller leaves it
    ## unset: loopback only. Listening on any other interface is an explicit
    ## choice, and `listen` accepts it only together with a
    ## `ServeConfig.authCheck`.

  ChildReapTimeoutMs* = 3000
    ## How long `bridgeOnce` waits for a terminated child before killing it.
    ## Long enough for a hosted app that closes a database or a debugger
    ## engine on SIGTERM; short enough that a wedged one cannot hold the
    ## accept loop.

  MaxRequestLineBytes* = 8 * 1024
    ## The longest request line, and the longest header line, the server
    ## reads: a longer request line is answered `414`, a longer header line
    ## `431`. The same per-line ceiling `std/asynchttpserver` applies.

  MaxRequestHeadBytes* = 64 * 1024
    ## The largest request head (the request line and every header line,
    ## line ends included) the server reads; a larger one is answered `431`.

  MaxRequestBodyBytes* = 64 * 1024
    ## The largest request body the server reads. Nothing it serves takes a
    ## body (static files and the WebSocket upgrade are `GET`s), so this is
    ## only what a client can make it hold in memory. A larger
    ## `Content-Length` is answered `413` before any of the body is read. A
    ## body framed by a `Transfer-Encoding` (`chunked`) is not read at all:
    ## it is answered `411 Length Required`.

# ---------------------------------------------------------------------------
# Server type
# ---------------------------------------------------------------------------

type
  AppLauncher* = proc (): Process {.gcsafe.}
    ## Launches the hosted app. Returns a Process whose stdin/stdout
    ## carry the packet stream. The server takes ownership and ships
    ## bytes between it and the websocket peer.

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
    staticDir*: string
    staticFiles*: seq[StaticFile]
      ## Consulted BEFORE `staticDir`. Empty by default, so a caller that only
      ## sets `staticDir` behaves exactly as before.
    launchApp*: AppLauncher

  Server* = ref object
    cfg: ServeConfig
    httpServer: AsyncHttpServer
    listening: bool

# ---------------------------------------------------------------------------
# Handshake
# ---------------------------------------------------------------------------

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

proc setNonBlocking(fd: cint) =
  ## Mark `fd` non-blocking via fcntl(F_SETFL, O_NONBLOCK).
  let flags = fcntl(fd, F_GETFL, 0)
  if flags == -1: return
  discard fcntl(fd, F_SETFL, flags or O_NONBLOCK)

type
  BridgeStop = ref object
    ## Set by `bridgeOnce` when its connection is over, BEFORE the child's
    ## descriptors are closed. The two readers below poll a raw descriptor
    ## between `sleepAsync`s, and a descriptor number is reused by the next
    ## connection as soon as it is closed: a reader that woke after the close
    ## and read "its" number would take the NEXT connection's bytes — measured:
    ## a second connection lost its app's first packet, the reply to the
    ## client's first packet (its `caps|` declaration).
    stopped: bool

proc forwardChildStdoutToWs(child: Process; client: AsyncSocket;
                            stop: BridgeStop) {.async.} =
  ## Read framed packets from the child's stdout (non-blocking) and
  ## forward them as WebSocket binary messages.
  var parser = initPacketParser()
  let fd = cint(child.outputHandle)
  setNonBlocking(fd)
  var rawBuf: array[4096, byte]
  while not stop.stopped:
    let n = posix.read(fd, addr rawBuf[0], rawBuf.len)
    if n > 0:
      var s = newString(int(n))
      for i in 0 ..< int(n): s[i] = char(rawBuf[i])
      parser.feedString(s)
      while parser.pendingPackets() > 0:
        let (ok, kind, payload) = parser.pop()
        if not ok: break
        let framed = encodePacket(kind, payload)
        let frame = encodeWsBinaryFrame(framed)
        try:
          await client.send(frame)
        except OSError, IOError:
          return
    elif n == 0:
      # EOF — child closed stdout.
      return
    else:
      let e = osLastError()
      if cint(e) == EAGAIN or cint(e) == EWOULDBLOCK:
        # Yield to the dispatcher for ~10 ms; fresh bytes might be
        # waiting after that.
        await sleepAsync(10)
        continue
      if cint(e) == EINTR: continue
      return

proc forwardWsToChildStdin(client: AsyncSocket; child: Process) {.async.} =
  ## Read WebSocket frames from the client and forward each binary
  ## message's payload (which is itself one framed packet) to the
  ## child process's stdin.
  var dec = initWsFrameDecoder()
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
        let inFd = cint(child.inputHandle)
        var off = 0
        while off < msg.payload.len:
          let p = cast[pointer](cast[uint](unsafeAddr msg.payload[0]) +
                                uint(off))
          let w = posix.write(inFd, p, msg.payload.len - off)
          if w <= 0:
            let e = osLastError()
            if cint(e) == EINTR: continue
            return
          off += int(w)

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
  ## `poStdErrToStdOut` sets `errHandle = outHandle` (osproc, POSIX branch) —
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
  let fd = cint(child.errorHandle)
  if fd == cint(child.outputHandle):
    return
  setNonBlocking(fd)
  var rawBuf: array[4096, byte]
  while not stop.stopped:
    let n = posix.read(fd, addr rawBuf[0], rawBuf.len)
    if n > 0:
      var s = newString(int(n))
      for i in 0 ..< int(n): s[i] = char(rawBuf[i])
      for line in s.splitLines():
        if line.len > 0:
          try: stderr.writeLine("[app] " & line) except IOError: discard
    elif n == 0:
      return
    else:
      let e = osLastError()
      if cint(e) == EAGAIN or cint(e) == EWOULDBLOCK:
        await sleepAsync(20)
        continue
      if cint(e) == EINTR: continue
      return

proc bridgeOnce(client: AsyncSocket; child: Process) {.async.} =
  ## Run the two halves concurrently until either side hangs up.
  let stop = BridgeStop()
  let outFut = forwardChildStdoutToWs(child, client, stop)
  let inFut = forwardWsToChildStdin(client, child)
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

proc serveStatic(req: Request; cfg: ServeConfig) {.async.} =
  ## Serve a single file: from `cfg.staticFiles` if the path is in the
  ## in-memory bundle, otherwise from `cfg.staticDir`. For the bridge demo we
  ## map "/" → "index.html" and any other path → that file under
  ## `staticDir`. No directory traversal — paths must be relative.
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
  let staticDir = cfg.staticDir
  if staticDir.len == 0:
    await req.respond(Http404, "not found: " & path)
    return
  let full = staticDir / path[1 ..^ 1]
  if not fileExists(full):
    await req.respond(Http404, "not found: " & path)
    return
  let body = readFile(full)
  let mime = mimeForPath(path)
  var headers = newHttpHeaders([("Content-Type", mime)])
  await req.respond(Http200, body, headers)

proc handleWebSocketUpgrade(req: Request; cfg: ServeConfig) {.async.} =
  ## Complete the RFC 6455 handshake, then bridge to a freshly-spawned
  ## child app process.
  let key = readHeader(req.headers, "Sec-WebSocket-Key")
  if key.len == 0:
    await req.respond(Http400, "missing Sec-WebSocket-Key")
    return
  let accept = computeAcceptKey(key.strip())
  let resp = "HTTP/1.1 101 Switching Protocols\r\n" &
             "Upgrade: websocket\r\n" &
             "Connection: Upgrade\r\n" &
             "Sec-WebSocket-Accept: " & accept & "\r\n\r\n"
  await req.client.send(resp)
  # The connection has now left the HTTP layer; we own the socket.
  if cfg.launchApp == nil:
    try: req.client.close() except CatchableError: discard
    return
  let child = cfg.launchApp()
  await bridgeOnce(req.client, child)

proc handler(req: Request; cfg: ServeConfig) {.async.} =
  # The authentication check comes first, ahead of the upgrade branch: a
  # rejected WebSocket upgrade gets a plain HTTP 403 and never reaches the
  # `101 Switching Protocols` reply or `launchApp`.
  if cfg.authCheck != nil and not cfg.authCheck(req):
    await req.respond(Http403, "forbidden")
    return
  let upgrade = readHeader(req.headers, "Upgrade")
  if upgrade.toLowerAscii == "websocket":
    await handleWebSocketUpgrade(req, cfg)
  else:
    await serveStatic(req, cfg)

# ---------------------------------------------------------------------------
# Bounded request reader
#
# WHY NOT `asynchttpserver.acceptRequest`. Its per-connection loop reads each
# request's body before the request reaches any callback, and it takes a
# `Transfer-Encoding: chunked` body's sizes on trust: each chunk-size line is
# parsed as hex and that many bytes are allocated at once, with no limit
# (`maxBody` bounds `Content-Length` only). One request whose chunk size is
# `7fffffffffff` asks for 128 TiB and ends the process with "out of memory",
# before `authCheck` or the upgrade branch could see the request. No callback
# can come early enough, so the connection loop below replaces it: it reads
# the head within `MaxRequestLineBytes` / `MaxRequestHeadBytes`, refuses a
# transfer-coded body without reading it, and reads a `Content-Length` body
# only up to `MaxRequestBodyBytes`.
# ---------------------------------------------------------------------------

const TokenChars = {'!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^',
                    '_', '`', '|', '~'} + Digits + Letters
  ## RFC 9110 §5.6.2 `tchar`: the characters of a header field name.

proc refuseRequest(client: AsyncSocket; code: HttpCode) {.async.} =
  ## Answer `code` and close the connection. The request's body, if any, is
  ## still unread, so nothing that follows it on this connection can be read
  ## as a request.
  let text = $code
  try:
    await client.send("HTTP/1.1 " & text & "\r\nContent-Length: " &
                      $text.len & "\r\nConnection: close\r\n\r\n" & text)
  except CatchableError:
    discard
  client.close()

proc declaredLength(value: string): int =
  ## The body length one `Content-Length` value declares: -1 unless it is a
  ## run of decimal digits. Saturates at `MaxRequestBodyBytes + 1`, so a
  ## length of any size is "too large" rather than an overflow.
  if value.len == 0:
    return -1
  for c in value:
    if c notin Digits:
      return -1
    result = min(result * 10 + (ord(c) - ord('0')), MaxRequestBodyBytes + 1)

proc readRequest(client: AsyncSocket;
                 address: string): Future[(bool, Request)] {.async.} =
  ## Read one request from `client`, head and body, within the bounds above.
  ## `(true, request)` when there is a request to handle; `(false, _)` when
  ## there is none, because the peer hung up or because the request was
  ## refused, and in both cases the connection is closed.
  var req = Request(client: client, hostname: address,
                    headers: newHttpHeaders(), url: initUri())
  # One empty line before the request line is tolerated (RFC 9112 §2.2), as
  # `std/asynchttpserver` tolerates it.
  var line = ""
  for attempt in 0 .. 1:
    line = await client.recvLine(maxLength = MaxRequestLineBytes)
    if line.len == 0:
      client.close()
      return (false, req)
    if line.len > MaxRequestLineBytes:
      await refuseRequest(client, Http414)
      return (false, req)
    if line != "\r\n":
      break
  var headBytes = line.len + 2

  let parts = line.split(' ')
  if parts.len != 3:
    await refuseRequest(client, Http400)
    return (false, req)
  case parts[0]
  of "GET": req.reqMethod = HttpGet
  of "POST": req.reqMethod = HttpPost
  of "HEAD": req.reqMethod = HttpHead
  of "PUT": req.reqMethod = HttpPut
  of "DELETE": req.reqMethod = HttpDelete
  of "PATCH": req.reqMethod = HttpPatch
  of "OPTIONS": req.reqMethod = HttpOptions
  of "CONNECT": req.reqMethod = HttpConnect
  of "TRACE": req.reqMethod = HttpTrace
  else:
    await refuseRequest(client, Http400)
    return (false, req)
  try:
    parseUri(parts[1], req.url)
  except ValueError:
    await refuseRequest(client, Http400)
    return (false, req)
  let version = parts[2]
  if version.len != 8 or not version.startsWith("HTTP/") or
     version[5] notin Digits or version[6] != '.' or version[7] notin Digits:
    await refuseRequest(client, Http400)
    return (false, req)
  req.protocol = (orig: version, major: ord(version[5]) - ord('0'),
                  minor: ord(version[7]) - ord('0'))
  if req.protocol.major != 1:
    await refuseRequest(client, Http505)
    return (false, req)

  var lengths: seq[string] = @[]
  var transferCoded = false
  while true:
    line = await client.recvLine(maxLength = MaxRequestLineBytes)
    if line.len == 0:
      client.close()
      return (false, req)
    if line == "\r\n":
      break
    headBytes += line.len + 2
    if line.len > MaxRequestLineBytes or headBytes > MaxRequestHeadBytes:
      await refuseRequest(client, Http431)
      return (false, req)
    # A field name is a token: no whitespace before the colon (RFC 9112
    # §5.1), so `Transfer-Encoding :` cannot slip past the check below.
    let colon = line.find(':')
    if colon <= 0 or not allCharsInSet(line[0 ..< colon], TokenChars):
      await refuseRequest(client, Http400)
      return (false, req)
    let (key, values) = parseHeader(line)
    if cmpIgnoreCase(key, "Content-Length") == 0:
      lengths.add(values)
    elif cmpIgnoreCase(key, "Transfer-Encoding") == 0:
      transferCoded = true
    req.headers[key] = values

  # A transfer-coded body's size is known only from the coding itself, and
  # nothing here decodes one: refuse it unread, whatever the method.
  if transferCoded:
    await refuseRequest(client, Http411)
    return (false, req)
  # Every `Content-Length` value, on one line or several, must declare the
  # same length (RFC 9110 §8.6).
  var bodyLen = 0
  for i, value in lengths:
    let n = declaredLength(value.strip())
    if n < 0 or (i > 0 and n != bodyLen):
      await refuseRequest(client, Http400)
      return (false, req)
    bodyLen = n
  if bodyLen > MaxRequestBodyBytes:
    await refuseRequest(client, Http413)
    return (false, req)
  if bodyLen > 0:
    if "100-continue" in req.headers.getOrDefault("Expect"):
      await client.send("HTTP/1.1 100 Continue\r\n\r\n")
    req.body = await client.recv(bodyLen)
    if req.body.len != bodyLen:
      # The peer hung up inside the body.
      client.close()
      return (false, req)
  return (true, req)

proc serveConnection(client: AsyncSocket; address: string;
                     cfg: ServeConfig) {.async.} =
  ## Serve one connection's requests in turn until either side closes it.
  ## Persistence follows `std/asynchttpserver`: an HTTP/1.1 connection stays
  ## open unless the request said `Connection: close`, an HTTP/1.0 one only
  ## with `Connection: keep-alive`, and an upgrade request's connection is
  ## the bridge's (or closed) once the handler returns.
  ##
  ## An exception raised while serving the connection (a hosted app that
  ## cannot be started, say) ends that connection only: it is reported on
  ## stderr, and the accept loop keeps serving the others.
  try:
    while not client.isClosed:
      let (ok, req) = await readRequest(client, address)
      if not ok:
        break
      await handler(req, cfg)
      if client.isClosed:
        break
      let connection = req.headers.getOrDefault("Connection")
      let persistent =
        if "upgrade" in connection or "close" in connection: false
        elif req.protocol == HttpVer11: true
        else: "keep-alive" in connection
      if not persistent:
        client.close()
  except CatchableError as e:
    try:
      stderr.writeLine("isonim-tui-serve: connection from " & address &
                       " ended by an error: " & e.msg)
    except IOError:
      discard
    try: client.close() except CatchableError: discard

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
  # `maxBody` is the standard library reader's own `Content-Length` limit.
  # `acceptLoop` does not use that reader (see "Bounded request reader"); the
  # limit is set to the same bound so that the two can never disagree.
  Server(cfg: cfg,
         httpServer: newAsyncHttpServer(maxBody = MaxRequestBodyBytes),
         listening: false)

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
  if s.listening:
    return
  requireBindAllowed(s.cfg)
  s.httpServer.listen(s.cfg.port, s.cfg.address, bindDomain(s.cfg.address))
  s.listening = true

proc listeningSocket(s: Server): AsyncSocket =
  ## The listening socket. `asynchttpserver` keeps it private and offers only
  ## `getPort`; `privateAccess` reads the same socket that `getPort` reads.
  privateAccess(AsyncHttpServer)
  s.httpServer.socket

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
  result = getLocalAddr(s.listeningSocket())[0]

proc acceptLoop*(s: Server) {.async.} =
  ## Accept forever. `listen` must have been called.
  ##
  ## Each connection is served by the bounded reader (`serveConnection`),
  ## not by `asynchttpserver.acceptRequest`, whose reader allocates whatever
  ## a chunked body's size lines declare; see "Bounded request reader".
  while true:
    let (address, client) = await s.listeningSocket().acceptAddr()
    asyncCheck serveConnection(client, address, s.cfg)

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
  --help             show this help
"""
  proc main() =
    var port = 8765
    var address = DefaultAddress
    var staticDir = "static"
    var appCmd = ""
    var i = 1
    while i <= paramCount():
      let arg = paramStr(i)
      case arg
      of "--port":
        inc i
        port = parseInt(paramStr(i))
      of "--address":
        inc i
        address = paramStr(i)
      of "--static":
        inc i
        staticDir = paramStr(i)
      of "--app":
        inc i
        appCmd = paramStr(i)
      of "--help", "-h":
        stdout.write(Usage)
        quit(0)
      else:
        quit("unknown arg: " & arg, 1)
      inc i
    if appCmd.len == 0:
      quit("--app <command> is required", 1)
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
    let bound = s.boundAddress()
    let host = if ':' in bound: "[" & bound & "]" else: bound
    echo "isonim-tui-serve listening on http://", host, ":",
         int(s.boundPort())
    flushFile(stdout)
    waitFor s.acceptLoop()
  main()
