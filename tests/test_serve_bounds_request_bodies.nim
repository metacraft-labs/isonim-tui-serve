## test_serve_bounds_request_bodies — every request is read within fixed
## bounds, and a request outside them is refused, not obeyed.
##
## WHY. `std/asynchttpserver`'s own request reader takes a chunked body's
## sizes on trust: each chunk-size line is parsed as hex and that many bytes
## are allocated at once (`maxBody` bounds `Content-Length` only). A single
## request whose first chunk declared `7fffffffffff` bytes (128 TiB) ended
## the server with "out of memory" before any handler, `authCheck` included,
## had seen it. The server now reads each request itself, within
## `MaxRequestLineBytes`, `MaxRequestHeadBytes` and `MaxRequestBodyBytes`.
##
## The claims:
##
##   1. That request is answered with an error status and its connection
##      closed, and the server process keeps running: the next request is
##      served, and so is a WebSocket upgrade, whose packet makes the round
##      trip through the hosted app. The server here is the real CLI binary,
##      compiled from `src/`, in a process of its own, so a server that dies
##      is observed instead of taking the test with it.
##   2. A body framed by a `Transfer-Encoding`, chunked or not, on any
##      method, is answered `411` without being read, and the connection is
##      closed. The refusal comes before `authCheck` is consulted.
##   3. A `Content-Length` body of up to `MaxRequestBodyBytes` is read and
##      the request served; a larger declared length is answered `413`
##      before any of the body is read, and a malformed or conflicting one
##      `400`.
##   4. The head is bounded and well formed: a request line over
##      `MaxRequestLineBytes` is answered `414`; a header line over it, or a
##      head over `MaxRequestHeadBytes`, `431`; a header name that is not a
##      token (`Transfer-Encoding :`) `400`; an HTTP major version other than
##      1 `505`.
##   5. An exception raised while serving one connection (the hosted app
##      cannot be started) ends that connection only: the CLI keeps serving.
##   6. Controls: a plain request is served, and so is each request on a
##      keep-alive connection, in turn.
##
## Every verdict is a status line, a byte string or a process state. The
## timeouts only bound how long a failing run waits; the healthy path
## answers at once.
##
## NO RESET CAN EAT A REPLY. A server that closes a connection with bytes
## still unread in the kernel's receive queue makes the kernel answer with a
## reset, which can destroy the reply before the client reads it. So every
## refused request here either ends exactly where the server stops reading
## (the over-long line and head cases), or is under 4000 bytes and sent in
## one write, which the server's socket reads ahead in full before it
## decides (the transfer-coded, length and token cases).

import std/[asyncdispatch, asynchttpserver, asyncnet, os, osproc, posix,
            streams, strutils, times, unittest]

import isonim_tui_serve

const
  IdleTimeoutMs = 5_000
    ## How long a reply may stay silent before the exchange stops waiting.

  RepoRoot = currentSourcePath().parentDir.parentDir

  CliBinary = RepoRoot / "tests" / "test_serve_bounds_request_bodies_cli"
    ## Matches the `tests/test_*` ignore pattern, like the other compiled
    ## test binaries.

  HugeChunkRequest = "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
                     "Transfer-Encoding: chunked\r\n\r\n" &
                     "7fffffffffff\r\n"
    ## The first chunk declares 0x7fffffffffff bytes (128 TiB); no chunk
    ## data follows.

  PlainGet = "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"

# ---------------------------------------------------------------------------
# Client helpers
# ---------------------------------------------------------------------------

type Reply = tuple[text: string, closed: bool]
  ## Everything the server sent, and whether it then closed the connection
  ## (`false`: it went silent for `IdleTimeoutMs` with the connection open).

proc recvSome(fd: AsyncFD): Future[string] {.async.} =
  ## Whatever the kernel has now (empty at EOF or on a reset).
  var buf = newString(65536)
  let n = await asyncdispatch.recvInto(fd, addr buf[0], buf.len)
  buf.setLen(max(n, 0))
  return buf

proc recvSomeOrIdle(fd: AsyncFD): Future[(bool, string)] {.async.} =
  ## `(true, bytes)`, or `(false, "")` when nothing came for
  ## `IdleTimeoutMs`.
  let pending = recvSome(fd)
  if await withTimeout(pending, IdleTimeoutMs):
    return (true, pending.read())
  pending.callback = proc () = discard
  return (false, "")

proc readReply(sock: AsyncSocket): Future[Reply] {.async.} =
  let fd = AsyncFD(getFd(sock))
  var text = ""
  while true:
    let (arrived, data) = await recvSomeOrIdle(fd)
    if not arrived:
      return (text, false)
    if data.len == 0:
      return (text, true)
    text.add(data)

proc exchange(port: Port; request: string): Future[Reply] {.async.} =
  ## Send `request` verbatim on a fresh connection and read the reply. When
  ## nothing listens on `port` any more, the reply is empty.
  let sock = newAsyncSocket()
  try:
    await sock.connect("127.0.0.1", port)
  except OSError:
    sock.close()
    return ("", true)
  await sock.send(request)
  let reply = await readReply(sock)
  sock.close()
  return reply

proc wsRoundTrip(port: Port; payload: string): Future[seq[(char, string)]] {.
    async.} =
  ## Upgrade a fresh connection, send one `D` packet in a masked binary
  ## frame, and return every packet that comes back before the connection
  ## goes quiet. With `cat` as the hosted app, the packet comes back as it
  ## was sent. Empty when the upgrade is not answered `101`.
  let sock = newAsyncSocket()
  try:
    await sock.connect("127.0.0.1", port)
  except OSError:
    sock.close()
    return @[]
  await sock.send("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
                  "Upgrade: websocket\r\nConnection: Upgrade\r\n" &
                  "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" &
                  "Sec-WebSocket-Version: 13\r\n\r\n")
  let fd = AsyncFD(getFd(sock))
  var head = ""
  while "\r\n\r\n" notin head:
    let (arrived, data) = await recvSomeOrIdle(fd)
    if not arrived or data.len == 0:
      break
    head.add(data)
  var got: seq[(char, string)] = @[]
  if not head.startsWith("HTTP/1.1 101"):
    sock.close()
    return got
  var dec = initWsFrameDecoder()
  var parser = initPacketParser()
  let headEnd = head.find("\r\n\r\n") + 4
  if headEnd < head.len:
    dec.feed(head[headEnd .. ^1])
  await sock.send(encodeWsClientFrame(
    wsOpBinary, encodePacket(PacketTypeDisplay, payload), [7'u8, 1, 9, 3]))
  while got.len == 0:
    let (arrived, data) = await recvSomeOrIdle(fd)
    if not arrived or data.len == 0:
      break
    dec.feed(data)
    while true:
      let msg = dec.popMessage()
      if not msg.complete:
        break
      if msg.opcode == wsOpBinary:
        parser.feedString(msg.payload)
        while parser.pendingPackets() > 0:
          let (ok, kind, body) = parser.pop()
          if ok:
            got.add((kind, body))
  sock.close()
  return got

# ---------------------------------------------------------------------------
# Servers
# ---------------------------------------------------------------------------

proc newestSourceTime(): times.Time =
  result = getLastModificationTime(RepoRoot / "src" / "isonim_tui_serve.nim")
  for f in walkDirRec(RepoRoot / "src"):
    let t = getLastModificationTime(f)
    if t > result: result = t

proc cliBinary(): string =
  ## The CLI compiled from this checkout's `src/`, rebuilt whenever a source
  ## file is newer than the binary (it is untracked build output that
  ## survives a branch switch).
  if not fileExists(CliBinary) or
     newestSourceTime() > getLastModificationTime(CliBinary):
    let cmd = "nim c -d:release --threads:on --hints:off --warnings:off " &
              "--path:" & RepoRoot / "src" & " -o:" & CliBinary & " " &
              RepoRoot / "src" / "isonim_tui_serve.nim"
    let exit = execShellCmd(cmd)
    doAssert exit == 0, "failed to build the CLI: " & cmd
  CliBinary

proc startCli(app = "cat"): (Process, Port) =
  ## The CLI on a kernel-chosen loopback port, serving `static/` and hosting
  ## `app`; the port is read from its "listening on" line.
  let p = startProcess(cliBinary(),
                       args = ["--port", "0", "--static", RepoRoot / "static",
                               "--app", app],
                       options = {poStdErrToStdOut})
  let line = p.outputStream.readLine()
  doAssert line.startsWith("isonim-tui-serve listening on http://127.0.0.1:"),
    "unexpected first line from the CLI: " & line
  (p, Port(parseInt(line[line.rfind(':') + 1 .. ^1])))

proc stopCli(p: Process): string =
  ## Stop the CLI if it still runs, and return what it printed after its
  ## first line. Read without blocking: a hosted `cat` may still hold the
  ## pipe open after the CLI is gone.
  if p.running:
    p.terminate()
  discard p.waitForExit()
  let fd = cint(p.outputHandle)
  discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) or O_NONBLOCK)
  var buf = newString(4096)
  while true:
    let n = posix.read(fd, addr buf[0], buf.len)
    if n <= 0:
      break
    result.add(buf[0 ..< n])
  p.close()

type Counter = ref object
  checks: int

proc runAcceptLoop(server: Server) {.async.} =
  ## The accept loop, with the failure `close` causes swallowed.
  try:
    await server.acceptLoop()
  except CatchableError:
    discard

proc startServer(counter: Counter): Server =
  ## The production server in-process on a kernel-chosen loopback port,
  ## serving one in-memory page and counting `authCheck` calls (it admits
  ## every request).
  result = newServer(ServeConfig(
    port: Port(0),
    staticFiles: @[StaticFile(path: "/index.html", mime: "text/plain",
                              body: "served")],
    authCheck: proc (req: Request): bool {.closure, gcsafe.} =
      inc counter.checks
      true))
  result.listen()
  asyncCheck runAcceptLoop(result)

proc stopServer(server: Server) =
  server.close()
  let deadline = epochTime() + 0.1
  while epochTime() < deadline:
    if hasPendingOperations(): poll(10) else: sleep(10)

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

suite "isonim-tui-serve: requests are read within bounds":

  test "test_serve_survives_a_huge_chunk_size":
    when defined(windows):
      skip()
    else:
      let (p, port) = startCli()
      let refused = waitFor exchange(port, HugeChunkRequest)
      let page = waitFor exchange(port, PlainGet)
      let echoed = waitFor wsRoundTrip(port, "after the refusal")
      let survived = p.running
      let output = stopCli(p)
      checkpoint("CLI output after its first line:\n" & output)
      checkpoint("reply to the chunked request: " & refused.text)
      check refused.text.startsWith("HTTP/1.1 411")
      check refused.closed
      check survived
      check page.text.startsWith("HTTP/1.1 200")
      check "xterm" in page.text
      check echoed == @[(PacketTypeDisplay, "after the refusal")]

  test "test_serve_refuses_transfer_coded_bodies_unread":
    when defined(windows):
      skip()
    else:
      let counter = Counter()
      let server = startServer(counter)
      let port = server.boundPort()
      for (meth, header) in [
          ("POST", "Transfer-Encoding: chunked"),
          ("GET", "Transfer-Encoding: chunked"),
          ("PUT", "transfer-encoding: gzip, CHUNKED"),
          ("POST", "Transfer-Encoding: chunked\r\nContent-Length: 5")]:
        checkpoint(meth & " with " & header)
        let reply = waitFor exchange(port,
          meth & " / HTTP/1.1\r\nHost: 127.0.0.1\r\n" & header & "\r\n\r\n" &
          "5\r\nhello\r\n0\r\n\r\n")
        check reply.text.startsWith("HTTP/1.1 411")
        check reply.text.count("HTTP/1.1 ") == 1
        check reply.closed
      check counter.checks == 0
      let page = waitFor exchange(port, PlainGet)
      check page.text.startsWith("HTTP/1.1 200")
      check page.text.endsWith("served")
      check counter.checks == 1
      stopServer(server)

  test "test_serve_bounds_content_length":
    when defined(windows):
      skip()
    else:
      let server = startServer(Counter())
      let port = server.boundPort()
      # At the bound: read whole, then served.
      let atBound = waitFor exchange(port,
        "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n" &
        "Content-Length: " & $MaxRequestBodyBytes & "\r\n\r\n" &
        repeat('x', MaxRequestBodyBytes))
      check atBound.text.startsWith("HTTP/1.1 200")
      check atBound.text.endsWith("served")
      # Over it, malformed, or conflicting: refused before any body is read.
      for (lengths, status) in [
          (@[$(MaxRequestBodyBytes + 1)], "413"),
          (@["99999999999999999999999999"], "413"),
          (@["-1"], "400"),
          (@["5x"], "400"),
          (@["5, 6"], "400"),
          (@["5", "6"], "400")]:
        checkpoint("Content-Length: " & lengths.join(" / "))
        var head = "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        for value in lengths:
          head.add("Content-Length: " & value & "\r\n")
        let reply = waitFor exchange(port, head & "\r\n")
        check reply.text.startsWith("HTTP/1.1 " & status)
        check reply.closed
      # The same length on two lines is one length (RFC 9110 §8.6), and an
      # expectation of `100 Continue` is met before the body is read.
      let same = waitFor exchange(port,
        "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n" &
        "Content-Length: 5\r\nContent-Length: 5\r\n" &
        "Expect: 100-continue\r\n\r\nhello")
      check same.text.startsWith("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200")
      check same.text.endsWith("served")
      stopServer(server)

  test "test_serve_bounds_the_request_head":
    when defined(windows):
      skip()
    else:
      let server = startServer(Counter())
      let port = server.boundPort()
      # A request line one byte over the bound, sent without its end.
      let longLine = waitFor exchange(port,
        "GET /" & repeat('a', MaxRequestLineBytes - 4))
      check longLine.text.startsWith("HTTP/1.1 414")
      check longLine.closed
      # Header lines, each within the bound, until the head passes its own;
      # nothing is sent after the line that passes it.
      var head = "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n"
      var i = 0
      while head.len <= MaxRequestHeadBytes:
        head.add("X-Fill-" & $i & ": " & repeat('y', 1000) & "\r\n")
        inc i
      let tooBig = waitFor exchange(port, head)
      check tooBig.text.startsWith("HTTP/1.1 431")
      check tooBig.closed
      # One header line one byte over the line bound, sent without its end.
      let longHeader = waitFor exchange(port,
        "GET / HTTP/1.1\r\nX-Long: " & repeat('z', MaxRequestLineBytes - 7))
      check longHeader.text.startsWith("HTTP/1.1 431")
      check longHeader.closed
      # Malformed heads: a field name that is not a token, and an HTTP
      # major version this server does not speak.
      for (request, status) in [
          ("POST / HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
           "Transfer-Encoding : chunked\r\n\r\n0\r\n\r\n", "400"),
          ("GET / HTTP/1.1\r\n folded: line\r\n\r\n", "400"),
          ("GET / HTTP/2.0\r\nHost: 127.0.0.1\r\n\r\n", "505")]:
        checkpoint(request)
        let reply = waitFor exchange(port, request)
        check reply.text.startsWith("HTTP/1.1 " & status)
        check reply.text.count("HTTP/1.1 ") == 1
        check reply.closed
      let page = waitFor exchange(port, PlainGet)
      check page.text.startsWith("HTTP/1.1 200")
      stopServer(server)

  test "test_serve_keeps_serving_after_one_connection_fails":
    ## The hosted app cannot be started: the upgrade's connection ends, and
    ## the next request is served by the same process.
    when defined(windows):
      skip()
    else:
      let (p, port) = startCli(app = RepoRoot / "tests" / "no_such_app")
      let upgrade = waitFor exchange(port,
        "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
        "Upgrade: websocket\r\nConnection: Upgrade\r\n" &
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" &
        "Sec-WebSocket-Version: 13\r\n\r\n")
      let page = waitFor exchange(port, PlainGet)
      let survived = p.running
      let output = stopCli(p)
      checkpoint("CLI output after its first line:\n" & output)
      check upgrade.text.startsWith("HTTP/1.1 101")
      check upgrade.closed
      check survived
      check page.text.startsWith("HTTP/1.1 200")
      check "ended by an error" in output

  test "test_serve_keep_alive_serves_each_request_in_turn":
    when defined(windows):
      skip()
    else:
      let server = startServer(Counter())
      let port = server.boundPort()
      # Two requests on one HTTP/1.1 connection: two answers, then the
      # close the second one asked for.
      let both = waitFor exchange(port,
        "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n" & PlainGet)
      check both.text.count("HTTP/1.1 200") == 2
      check both.closed
      # HTTP/1.0 without `keep-alive`: one answer, then closed.
      let old = waitFor exchange(port, "GET / HTTP/1.0\r\n\r\n")
      check old.text.startsWith("HTTP/1.1 200")
      check old.text.count("HTTP/1.1 ") == 1
      check old.closed
      stopServer(server)
