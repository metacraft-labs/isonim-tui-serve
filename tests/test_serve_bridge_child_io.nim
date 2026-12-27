## test_serve_bridge_child_io — the bridge's child-process contract.
##
## *Why this file exists.* `tests/test_serve_packet_bridge.nim` proves the
## codecs meet in the middle: one packet in, one packet out. That is a
## *codec* claim, and it is blind to everything the bridge does to the child
## around it — who reads which of the child's pipes, whether the child is
## reaped, whether a chatty child wedges. A bug that stole 399 of 400 packets
## passed it, because one packet sent immediately after connect is delivered
## before the competing reader's first poll interval elapses.
##
## So the claims here are about the *stream*, not the round trip:
##
##   1. **Nothing else reads the child's stdout.** `poStdErrToStdOut` makes
##      `startProcess` set `errHandle = outHandle` (osproc, POSIX branch) —
##      one pipe, two names. A stderr drain that polls `errorHandle` without
##      checking is then a second reader on the packet stream, and `read(2)`
##      hands each chunk to exactly one of them. Measured on the unfixed
##      code: 400 packets sent, 1 delivered.
##   2. **The child's stderr is still drained when it really is a separate
##      pipe** — the hang the drain exists to prevent. An undrained pipe
##      stops the child mid-`write` at 64 KiB, and the session silently stops
##      painting.
##   3. **The child is reaped**, not merely signalled — no zombie per
##      browser connection.
##   4. `listen` / `boundPort` make `Port(0)` usable, and `staticFiles`
##      shadows `staticDir`.
##   5. **A refused frame length ends only its own connection** — a Close
##      frame with 1009, the app reaped — and the server keeps serving.
##   6. **So does an undefined opcode or a reserved bit** — a Close frame
##      with 1002 instead.
##
## *Not timing-dependent.* Every verdict is a count or a state, never a
## deadline: claim 1 asserts *exactly* the packets sent came back, in order;
## claims 2 and 3 assert an event that either happens or never does. The
## timeouts below only bound how long a failing run takes — no assertion
## passes *because* a timeout was generous, and none fails because the host
## was slow. (A test whose green verdict needed a sleep to land first is the
## defect this file was written to catch.)
##
## Real-stack, no mocks: the production server object in-process, a real OS
## child process, and a hand-rolled WebSocket client on a real socket.

import std/[asyncdispatch, asyncnet, base64, os, osproc, posix, random,
            strutils, times, unittest]

import isonim_tui_serve

const
  StreamPacketCount = 400
    ## Enough that a competing reader on the same pipe cannot fail to win a
    ## turn: the bridge's stdout loop yields to the dispatcher on every
    ## `EAGAIN` and on every WebSocket send, and the stderr drain's own poll
    ## is 20 ms. One packet (what the older test sends) is decided before
    ## either loop has polled twice; 400 is decided many times over.

  FloodBytes = 256 * 1024
    ## Four times the 64 KiB Linux pipe capacity, so "the child blocked" is
    ## not a question of how the kernel rounds the buffer.

  IdleTimeoutMs = 10_000
    ## How long the client waits for the *next* byte before concluding the
    ## stream has stalled. Sized for a loaded shared runner; the healthy path
    ## never reaches it, and the broken path fails no matter how long it is.

  ReapTimeoutMs = 15_000

# ---------------------------------------------------------------------------
# Fixture
# ---------------------------------------------------------------------------

proc fixturePath(): string =
  let here = currentSourcePath().parentDir
  let outBin = here / "echo_packet_app"
  let src = here / "echo_packet_app.nim"
  if not fileExists(outBin) or
     getLastModificationTime(src) > getLastModificationTime(outBin):
    let cmd = "nim c -d:release --threads:on --hints:off --warnings:off " &
              "--path:" & here / ".." / "src" & " " &
              "-o:" & outBin & " " & src
    let exit = execShellCmd(cmd)
    doAssert exit == 0, "failed to build echo_packet_app: " & cmd
  outBin

proc makeLauncher(exe: string; mergeStderr: bool): AppLauncher =
  let exeCap = exe
  let opts = if mergeStderr: {poStdErrToStdOut} else: {}
  result = proc (): Process {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      startProcess(exeCap, args = @[], options = opts)

# ---------------------------------------------------------------------------
# Minimal WebSocket client (same shape as test_serve_packet_bridge.nim)
# ---------------------------------------------------------------------------

proc randMaskKey(): array[4, byte] =
  for i in 0 ..< 4: result[i] = byte(rand(0 .. 255))

proc recvSome(fd: AsyncFD; size: int): Future[string] {.async.} =
  var buf = newString(size)
  let n = await asyncdispatch.recvInto(fd, addr buf[0], size)
  if n <= 0: return ""
  buf.setLen(n)
  result = buf

proc recvSomeOrIdle(fd: AsyncFD; size: int): Future[string] {.async.} =
  ## `recvSome` with an idle bound, so a stalled stream FAILS the test
  ## instead of hanging it forever.
  let pending = recvSome(fd, size)
  if await withTimeout(pending, IdleTimeoutMs):
    return pending.read()
  # Orphan the abandoned read rather than leaving an unconsumed failure.
  pending.callback = proc () = discard
  return ""

var serverToken = ""
  ## The launch token of the server `startServer` started last; every
  ## upgrade here presents it.

proc handshake(s: AsyncSocket; port: int) {.async.} =
  let key = encode("0123456789abcdef0123")
  await s.send("GET / HTTP/1.1\r\n" &
               "Host: 127.0.0.1:" & $port & "\r\n" &
               "Upgrade: websocket\r\n" &
               "Connection: Upgrade\r\n" &
               "Sec-WebSocket-Key: " & key & "\r\n" &
               "Sec-WebSocket-Protocol: " &
               launchTokenProtocolHeader(serverToken) & "\r\n" &
               "Sec-WebSocket-Version: 13\r\n\r\n")
  let fd = AsyncFD(getFd(s))
  var resp = ""
  while not resp.contains("\r\n\r\n"):
    let chunk = await recvSomeOrIdle(fd, 4096)
    if chunk.len == 0: break
    resp.add(chunk)
  doAssert resp.startsWith("HTTP/1.1 101"), "handshake failed: " & resp

proc connectWs(port: int): Future[AsyncSocket] {.async.} =
  let sock = newAsyncSocket()
  await sock.connect("127.0.0.1", Port(port))
  await handshake(sock, port)
  return sock

proc sendPacket(sock: AsyncSocket; kind: char; payload: string) {.async.} =
  await sock.send(encodeWsClientFrame(
    wsOpBinary, encodePacket(kind, payload), randMaskKey()))

proc collectPayloads(sock: AsyncSocket; want: int): Future[seq[string]] {.async.} =
  ## Read WebSocket frames until `want` `D` payloads have arrived or the
  ## stream goes idle. Returns however many actually arrived — the caller
  ## asserts on the count, so "fewer" is a failure rather than a hang.
  let fd = AsyncFD(getFd(sock))
  var dec = initWsFrameDecoder()
  var parser = initPacketParser()
  var got: seq[string] = @[]
  while got.len < want:
    let chunk = await recvSomeOrIdle(fd, 65536)
    if chunk.len == 0: break
    dec.feed(chunk)
    while true:
      let msg = dec.popMessage()
      if not msg.complete: break
      if msg.opcode != wsOpBinary and msg.opcode != wsOpText: continue
      parser.feedString(msg.payload)
      while parser.pendingPackets() > 0:
        let (ok, kind, payload) = parser.pop()
        if not ok: break
        if kind == PacketTypeDisplay: got.add(payload)
  return got

proc firstMismatch(got: seq[string]): int =
  ## Index of the first payload that is not this position's echo, or `-1`.
  ## Reported as an index rather than by comparing two 400-element seqs, so a
  ## failure names the packet that went missing instead of printing the wire.
  for i in 0 ..< got.len:
    if got[i] != "echo:seq" & $i & "|": return i
  -1

proc httpGet(port: int; path: string): Future[(string, string)] {.async.} =
  ## Returns `(status line, body)`. Reads exactly `Content-Length` bytes so
  ## it does not depend on the server closing the connection.
  let sock = newAsyncSocket()
  await sock.connect("127.0.0.1", Port(port))
  await sock.send("GET " & path & " HTTP/1.1\r\n" &
                  "Host: 127.0.0.1:" & $port & "\r\n" &
                  "Connection: close\r\n\r\n")
  let fd = AsyncFD(getFd(sock))
  var resp = ""
  while not resp.contains("\r\n\r\n"):
    let chunk = await recvSomeOrIdle(fd, 4096)
    if chunk.len == 0: break
    resp.add(chunk)
  let headEnd = resp.find("\r\n\r\n")
  doAssert headEnd >= 0, "no HTTP headers in: " & resp
  let head = resp[0 ..< headEnd]
  var body = resp[headEnd + 4 ..^ 1]
  var contentLen = 0
  for line in head.splitLines():
    if line.toLowerAscii.startsWith("content-length:"):
      contentLen = parseInt(line.split(':')[1].strip())
  while body.len < contentLen:
    let chunk = await recvSomeOrIdle(fd, 4096)
    if chunk.len == 0: break
    body.add(chunk)
  sock.close()
  return (head.splitLines()[0], body)

# ---------------------------------------------------------------------------
# Server / process helpers
# ---------------------------------------------------------------------------

proc acceptTask(server: Server) {.async.} =
  try:
    await server.acceptLoop()
  except CatchableError:
    discard

proc startServer(cfg: ServeConfig): Server =
  ## `listen` first, THEN accept — so `boundPort` is already the kernel's
  ## answer and no test has to guess a port or race a bind.
  result = newServer(cfg)
  serverToken = result.launchToken()
  result.listen()
  asyncCheck acceptTask(result)

proc pumpDispatcher(ms: int) =
  ## Give the dispatcher `ms` of turns. Used only where the thing under test
  ## runs on the server's side of the socket (reaping) and the test itself
  ## has nothing to await.
  let deadline = epochTime() + float(ms) / 1000.0
  while epochTime() < deadline:
    try:
      poll(20)
    except ValueError, CatchableError:
      sleep(20)

proc procState(pid: int): char =
  ## `'-'` when the process has LEFT the process table; otherwise a letter
  ## describing it — `'Z'` for a zombie where that is cheaply knowable,
  ## `'A'` where only its presence is.
  ##
  ## Presence is decided by `kill(pid, 0)`: a syscall, not a lookup in a
  ## filesystem that may not exist (`/proc`, absent on macOS) and not a spawn
  ## of a tool that may not be on `PATH` (`ps`, not guaranteed inside a
  ## `nix develop` shell). Both of those answer "no such process" when what
  ## they mean is "I could not look" — and that is the one wrong answer this
  ## check cannot tolerate, because it is the answer the test is waiting for.
  ## A reader that cannot tell "gone" from "cannot see" would report the
  ## child reaped on any host it does not understand.
  ##
  ## A zombie still holds its table entry, so `kill` succeeds for it and
  ## starts failing only once the bridge has reaped it — which is exactly
  ## the transition under test. (`kill` can also fail with `EPERM` for a
  ## process we may not signal; not reachable here, where the process in
  ## question is this test's own grandchild.)
  if posix.kill(Pid(pid), cint(0)) != cint(0):
    return '-'
  when defined(linux):
    # A real state letter where one is free, so a failure reads "zombie"
    # rather than merely "still there".
    let statPath = "/proc/" & $pid & "/stat"
    if fileExists(statPath):
      var raw = ""
      try:
        raw = readFile(statPath)
      except CatchableError:
        raw = ""
      # The `comm` field may contain spaces and parentheses, so the state is
      # read relative to the LAST `')'`.
      let closeParen = raw.rfind(')')
      if closeParen >= 0 and closeParen + 2 < raw.len:
        return raw[closeParen + 2]
  'A'

template captureStderr(sink: var string; body: untyped) =
  ## Redirect fd 2 to a temp file for the duration of `body`, then read it
  ## back. The bridge's stderr drain writes to fd 2, so this is how a test
  ## observes the relay — and it also keeps 256 KiB of relayed flood out of
  ## the suite's log. `unittest` reports on stdout, which is untouched.
  flushFile(stderr)
  let capPath = getTempDir() /
    ("isonim_tui_serve_stderr_" & $getpid() & "_" & $rand(1_000_000) & ".log")
  let capFd = posix.open(capPath.cstring,
                         O_RDWR or O_CREAT or O_TRUNC, 0o600.Mode)
  doAssert capFd >= 0, "cannot open " & capPath
  let savedFd = dup(STDERR_FILENO)
  doAssert savedFd >= 0
  doAssert dup2(capFd, STDERR_FILENO) >= 0
  discard posix.close(capFd)
  try:
    body
  finally:
    flushFile(stderr)
    discard dup2(savedFd, STDERR_FILENO)
    discard posix.close(savedFd)
  sink = try: readFile(capPath) except CatchableError: ""
  removeFile(capPath)

# ---------------------------------------------------------------------------
# Client flows
#
# Top-level rather than nested in the `test` bodies: `{.async.}` inside a
# proc body makes asyncmacro emit a closure iterator whose generated
# `except:` trips `[BareExcept]`, and this suite compiles warning-clean.
# ---------------------------------------------------------------------------

proc streamFlow(port: int; count: int): Future[seq[string]] {.async.} =
  ## Send `count` `P` packets back to back, then read until `count` `D`
  ## payloads have come back (or the stream stalls).
  let sock = await connectWs(port)
  for i in 0 ..< count:
    await sendPacket(sock, PacketTypeInput, "seq" & $i & "|")
  let got = await collectPayloads(sock, count)
  sock.close()
  return got

proc chattyFlow(port: int; marker: string;
                floodBytes: int): Future[seq[string]] {.async.} =
  ## Make the child log, then flood its stderr past the pipe capacity, then
  ## answer one more packet — so the third payload only exists if the child
  ## survived the flood.
  let sock = await connectWs(port)
  await sendPacket(sock, PacketTypeMeta, "log:" & marker)
  await sendPacket(sock, PacketTypeMeta, "flood:" & $floodBytes)
  await sendPacket(sock, PacketTypeInput, "after-flood|")
  let got = await collectPayloads(sock, 3)
  sock.close()
  return got

proc pidFlow(port: int): Future[(AsyncSocket, string)] {.async.} =
  ## Ask the child for its own pid and return it with the socket STILL OPEN,
  ## so the caller can confirm the pid names a live process before hanging
  ## up. Closing here instead would leave "is it alive?" a question about
  ## whether the bridge had had a turn yet; leaving the connection open makes
  ## it a question about nothing — the bridge does not tear down a child
  ## whose browser is still connected.
  let sock = await connectWs(port)
  await sendPacket(sock, PacketTypeMeta, "pid")
  let got = await collectPayloads(sock, 1)
  return (sock, if got.len == 1: got[0] else: "")

# ---------------------------------------------------------------------------

suite "isonim-tui-serve: bridge child I/O":

  setup:
    randomize()

  test "test_serve_bridge_no_packet_loss_merged_stderr":
    ## THE REGRESSION. With `poStdErrToStdOut` the child has ONE pipe named
    ## twice, so any second reader of `errorHandle` is a second reader of the
    ## packet stream and the bytes go to whichever loop calls `read` first.
    ## The count must be exact: 400 sent, 400 back, in order.
    when defined(windows):
      skip()
    else:
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: ".",
        launchApp: makeLauncher(fixturePath(), mergeStderr = true)))
      let port = int(server.boundPort())
      check port != 0

      let got = waitFor streamFlow(port, StreamPacketCount)
      check got.len == StreamPacketCount
      check firstMismatch(got) == -1
      server.close()
      pumpDispatcher(200)

  test "test_serve_bridge_no_packet_loss_separate_stderr":
    ## The same claim for a child whose stderr genuinely is its own pipe —
    ## the configuration in which the drain must keep running.
    when defined(windows):
      skip()
    else:
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: ".",
        launchApp: makeLauncher(fixturePath(), mergeStderr = false)))
      let port = int(server.boundPort())

      let got = waitFor streamFlow(port, StreamPacketCount)
      check got.len == StreamPacketCount
      check firstMismatch(got) == -1
      server.close()
      pumpDispatcher(200)

  test "test_serve_bridge_drains_separate_stderr_pipe":
    ## What the drain is FOR. The child writes a marker line, then 256 KiB —
    ## four pipe-capacities — and only then answers. Undrained, it blocks
    ## inside that write and `D "flooded"` never arrives; the marker also
    ## proves the relay reaches the bridge's own stderr, prefixed.
    when defined(windows):
      skip()
    else:
      const Marker = "child-diagnostic-marker-7f3a"
      var relayed = ""
      var got: seq[string] = @[]
      captureStderr(relayed):
        let server = startServer(ServeConfig(
          port: Port(0), address: "127.0.0.1", staticDir: ".",
          launchApp: makeLauncher(fixturePath(), mergeStderr = false)))
        let port = int(server.boundPort())

        got = waitFor chattyFlow(port, Marker, FloodBytes)
        server.close()
        pumpDispatcher(200)

      check got == @["logged", "flooded", "echo:after-flood|"]
      check ("[app] " & Marker) in relayed

  test "test_serve_bridge_reaps_the_child":
    ## `terminate()` alone leaves a `<defunct>` entry per browser connection
    ## for the life of the bridge. After the client hangs up the child must
    ## leave the process table entirely — never linger as `Z`.
    when defined(windows):
      skip()
    else:
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: ".",
        launchApp: makeLauncher(fixturePath(), mergeStderr = false)))
      let port = int(server.boundPort())

      let (sock, answer) = waitFor pidFlow(port)
      require answer.startsWith("pid:")
      let childPid = parseInt(answer[4 ..^ 1])
      # The connection is STILL OPEN here, so the bridge has not begun to
      # tear anything down and this cannot be a race with the reaper: it
      # asserts only that the pid the child reported names a real process,
      # which is what makes the disappearance below mean something.
      check procState(childPid) != '-'
      sock.close()

      var state = procState(childPid)
      let deadline = epochTime() + float(ReapTimeoutMs) / 1000.0
      while state != '-' and epochTime() < deadline:
        pumpDispatcher(50)
        state = procState(childPid)
      check state == '-'
      server.close()

  test "test_serve_listen_boundport_and_static_bundle":
    ## `Port(0)` is only usable if the kernel's answer is readable between
    ## the bind and the first accept, and an embedded page must not be
    ## shadowed by a same-named file in the working directory.
    when defined(windows):
      skip()
    else:
      let shadowDir = getTempDir() / ("isonim_tui_serve_static_" & $getpid())
      createDir(shadowDir)
      writeFile(shadowDir / "index.html", "FROM DISK")
      defer: removeDir(shadowDir)

      let cfg = ServeConfig(
        port: Port(0), address: "127.0.0.1",
        staticDir: shadowDir,
        staticFiles: @[StaticFile(path: "/index.html",
                                  mime: "text/html; charset=utf-8",
                                  body: "FROM MEMORY")],
        launchApp: nil)
      let server = startServer(cfg)
      # The config still says 0; only `boundPort` knows.
      check int(cfg.port) == 0
      check int(server.boundPort()) != 0
      let port = int(server.boundPort())

      let (status, body) = waitFor httpGet(port, "/")
      check status.startsWith("HTTP/1.1 200")
      check body == "FROM MEMORY"

      let (status2, body2) = waitFor httpGet(port, "/missing.js")
      check status2.startsWith("HTTP/1.1 404")
      check body2.len > 0

      server.close()
      pumpDispatcher(100)

# ---------------------------------------------------------------------------
# The HTTP side and the connection's end.
#
# Every verdict below is again an event or a byte string: what the server
# answered, or whether it closed the connection. `rawExchange` reads until
# the server closes (or the idle bound passes), so a handler that answers
# twice is seen answering twice; `closedByServer` tells a close (EOF) from a
# connection that is merely quiet, which `recvSomeOrIdle` cannot.
# ---------------------------------------------------------------------------

proc rawExchange(port: int; request: string): Future[string] {.async.} =
  ## Send `request` verbatim and return everything the server sends until it
  ## closes the connection or goes idle.
  let sock = newAsyncSocket()
  await sock.connect("127.0.0.1", Port(port))
  await sock.send(request)
  let fd = AsyncFD(getFd(sock))
  var resp = ""
  while true:
    let chunk = await recvSomeOrIdle(fd, 65536)
    if chunk.len == 0: break
    resp.add chunk
  sock.close()
  return resp

proc getRequest(port: int; path: string): string =
  "GET " & path & " HTTP/1.1\r\nHost: 127.0.0.1:" & $port &
    "\r\nConnection: close\r\n\r\n"

proc headerValue(resp, name: string): string =
  ## The value of header `name` in the FIRST response of `resp`.
  let headEnd = resp.find("\r\n\r\n")
  let head = if headEnd >= 0: resp[0 ..< headEnd] else: resp
  for line in head.splitLines():
    let colon = line.find(':')
    if colon > 0 and cmpIgnoreCase(line[0 ..< colon], name) == 0:
      return line[colon + 1 .. ^1].strip()
  ""

proc closedByServer(sock: AsyncSocket): Future[bool] {.async.} =
  ## Whether the server closes `sock` (EOF) within the idle bound. Bytes that
  ## arrive meanwhile are skipped. `false` means it was still open.
  let fd = AsyncFD(getFd(sock))
  while true:
    let pending = recvSome(fd, 65536)
    if not await withTimeout(pending, IdleTimeoutMs):
      pending.callback = proc () = discard
      return false
    if pending.read().len == 0:
      return true

proc wsUpgradeRequest(port: int; upgrade = "websocket";
                      key = "dGhlIHNhbXBsZSBub25jZQ=="): string =
  result = "GET / HTTP/1.1\r\nHost: 127.0.0.1:" & $port & "\r\n" &
           "Upgrade: " & upgrade & "\r\nConnection: Upgrade\r\n"
  if key.len > 0:
    result.add "Sec-WebSocket-Key: " & key & "\r\n"
  result.add "Sec-WebSocket-Protocol: " &
    launchTokenProtocolHeader(serverToken) & "\r\n"
  result.add "Sec-WebSocket-Version: 13\r\n\r\n"

proc upgradeFlow(port: int;
                 request: string): Future[(string, AsyncSocket)] {.async.} =
  ## Send an upgrade request; return the response head and the still-open
  ## socket.
  let sock = newAsyncSocket()
  await sock.connect("127.0.0.1", Port(port))
  await sock.send(request)
  let fd = AsyncFD(getFd(sock))
  var resp = ""
  while not resp.contains("\r\n\r\n"):
    let chunk = await recvSomeOrIdle(fd, 4096)
    if chunk.len == 0: break
    resp.add chunk
  return (resp, sock)

proc controlFrameFlow(port: int): Future[seq[string]] {.async.} =
  ## A packet inside a TEXT frame, then a ping whose payload looks like a
  ## packet, then a binary packet: the app sees the first and the last.
  let sock = await connectWs(port)
  await sock.send(encodeWsClientFrame(wsOpText,
    encodePacket(PacketTypeInput, "in-text|"), randMaskKey()))
  await sock.send(encodeWsClientFrame(wsOpPing,
    encodePacket(PacketTypeInput, "in-ping|"), randMaskKey()))
  await sendPacket(sock, PacketTypeInput, "in-binary|")
  let got = await collectPayloads(sock, 2)
  sock.close()
  return got

proc closeFrameFlow(port: int): Future[(string, bool)] {.async.} =
  ## Ask for the child's pid, then send a Close frame and keep the socket
  ## open: the bridge must end the connection itself.
  let sock = await connectWs(port)
  await sendPacket(sock, PacketTypeMeta, "pid")
  let got = await collectPayloads(sock, 1)
  await sock.send(encodeWsClientFrame(wsOpClose, "\x03\xE8", randMaskKey()))
  let closed = await closedByServer(sock)
  sock.close()
  let answer = if got.len == 1: got[0] else: ""
  return (answer, closed)

proc childExitFlow(port: int): Future[(string, bool)] {.async.} =
  ## Ask for the child's pid, then tell it to exit and keep the socket open:
  ## the bridge must end the connection once the app is gone.
  let sock = await connectWs(port)
  await sendPacket(sock, PacketTypeMeta, "pid")
  let got = await collectPayloads(sock, 1)
  await sendPacket(sock, PacketTypeMeta, "quit")
  let closed = await closedByServer(sock)
  sock.close()
  let answer = if got.len == 1: got[0] else: ""
  return (answer, closed)

proc kindsFlow(port: int): Future[seq[(char, string)]] {.async.} =
  ## Make the app answer with an `M` packet, then a `D` packet; return every
  ## packet that came back, kind included.
  let sock = await connectWs(port)
  await sendPacket(sock, PacketTypeMeta, "meta:from-app")
  await sendPacket(sock, PacketTypeInput, "after|")
  let fd = AsyncFD(getFd(sock))
  var dec = initWsFrameDecoder()
  var parser = initPacketParser()
  var got: seq[(char, string)] = @[]
  while got.len < 2:
    let chunk = await recvSomeOrIdle(fd, 65536)
    if chunk.len == 0: break
    dec.feed(chunk)
    while true:
      let msg = dec.popMessage()
      if not msg.complete: break
      parser.feedString(msg.payload)
      while parser.pendingPackets() > 0:
        let (_, kind, payload) = parser.pop()
        got.add((kind, payload))
  sock.close()
  return got

proc waitGone(pid: int): char =
  var state = procState(pid)
  let deadline = epochTime() + float(ReapTimeoutMs) / 1000.0
  while state != '-' and epochTime() < deadline:
    pumpDispatcher(50)
    state = procState(pid)
  state

suite "isonim-tui-serve: HTTP handshake, static files and connection end":

  setup:
    randomize()

  test "test_serve_upgrade_answers_rfc6455_handshake":
    ## RFC 6455 §4.2.2: 101, `Upgrade: websocket`, `Connection: Upgrade` and
    ## the accept key for the request's key — the RFC's own sample pair.
    ## The `Upgrade` token is case-insensitive (RFC 7230 §6.7), and the
    ## whitespace around a header value is not part of it (RFC 7230 §3.2.4).
    when defined(windows):
      skip()
    else:
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: "", launchApp: nil))
      let port = int(server.boundPort())
      for (token, key) in [("websocket", "dGhlIHNhbXBsZSBub25jZQ=="),
                           ("WebSocket", "dGhlIHNhbXBsZSBub25jZQ=="),
                           ("websocket", "dGhlIHNhbXBsZSBub25jZQ== \t")]:
        checkpoint("Upgrade: " & token & ", key: [" & key & "]")
        let resp = waitFor rawExchange(port,
                                       wsUpgradeRequest(port, token, key))
        check resp.startsWith("HTTP/1.1 101")
        check cmpIgnoreCase(headerValue(resp, "Upgrade"), "websocket") == 0
        check cmpIgnoreCase(headerValue(resp, "Connection"), "Upgrade") == 0
        check headerValue(resp, "Sec-WebSocket-Accept") ==
          "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
      server.close()
      pumpDispatcher(100)

  test "test_serve_upgrade_without_key_is_refused":
    when defined(windows):
      skip()
    else:
      var launches = 0
      let launcher = proc (): Process {.closure, gcsafe.} =
        {.cast(gcsafe).}:
          inc launches
          startProcess("cat", options = {poUsePath})
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: "",
        launchApp: launcher))
      let port = int(server.boundPort())
      let resp = waitFor rawExchange(port, wsUpgradeRequest(port, key = ""))
      check resp.startsWith("HTTP/1.1 400")
      check "Sec-WebSocket-Accept" notin resp
      check launches == 0
      server.close()
      pumpDispatcher(100)

  test "test_serve_upgrade_without_app_closes_the_connection":
    ## With no `launchApp` the upgrade is answered and the connection then
    ## closed, not left open with nothing behind it.
    when defined(windows):
      skip()
    else:
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: "", launchApp: nil))
      let port = int(server.boundPort())
      let (head, sock) = waitFor upgradeFlow(port, wsUpgradeRequest(port))
      check head.startsWith("HTTP/1.1 101")
      check waitFor closedByServer(sock)
      sock.close()
      server.close()
      pumpDispatcher(100)

  test "test_serve_static_mime_types_and_single_response":
    ## Content-Type by extension from `staticDir`; an in-memory file's own
    ## `mime` wins, and an empty one falls back to the extension. Exactly one
    ## response per request: an in-memory hit does not also read the disk.
    when defined(windows):
      skip()
    else:
      let dir = getTempDir() / ("isonim_tui_serve_mime_" & $getpid())
      createDir(dir)
      defer: removeDir(dir)
      writeFile(dir / "index.html", "FROM DISK")
      writeFile(dir / "app.js", "js")
      writeFile(dir / "site.css", "css")
      writeFile(dir / "blob.dat", "dat")
      writeFile(dir / "plain.txt", "DISK TEXT")
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: dir,
        staticFiles: @[
          StaticFile(path: "/plain.txt", mime: "text/plain",
                     body: "MEMORY TEXT"),
          StaticFile(path: "/bundle.js", mime: "", body: "bundle")],
        launchApp: nil))
      let port = int(server.boundPort())
      for (path, mime, body) in [
          ("/", "text/html; charset=utf-8", "FROM DISK"),
          ("/index.html", "text/html; charset=utf-8", "FROM DISK"),
          ("/app.js", "application/javascript", "js"),
          ("/site.css", "text/css", "css"),
          ("/blob.dat", "application/octet-stream", "dat"),
          ("/plain.txt", "text/plain", "MEMORY TEXT"),
          ("/bundle.js", "application/javascript", "bundle")]:
        checkpoint(path)
        let resp = waitFor rawExchange(port, getRequest(port, path))
        check resp.startsWith("HTTP/1.1 200")
        check headerValue(resp, "Content-Type") == mime
        check resp.endsWith("\r\n\r\n" & body)
        check resp.count("HTTP/1.1 ") == 1
      server.close()
      pumpDispatcher(100)

  test "test_serve_static_refuses_paths_outside_static_dir":
    ## No directory traversal: a `..` segment is a 400, and the file it
    ## names is never sent.
    when defined(windows):
      skip()
    else:
      let root = getTempDir() / ("isonim_tui_serve_trav_" & $getpid())
      createDir(root / "pub")
      defer: removeDir(root)
      writeFile(root / "pub" / "index.html", "public")
      writeFile(root / "secret.txt", "SECRET-OUTSIDE-STATIC-DIR")
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: root / "pub",
        launchApp: nil))
      let port = int(server.boundPort())
      for path in ["/../secret.txt", "/sub/../../secret.txt"]:
        checkpoint(path)
        let resp = waitFor rawExchange(port, getRequest(port, path))
        check resp.startsWith("HTTP/1.1 400")
        check "SECRET" notin resp
        check resp.count("HTTP/1.1 ") == 1
      server.close()
      pumpDispatcher(100)

  test "test_static_relative_path_refuses_every_form_that_leaves_the_directory":
    ## The Windows forms are checked on every host: `dosPaths` selects them.
    for path in ["/../s", "/a/../../s", "/a/..", "/a\0b"]:
      checkpoint(path)
      check staticRelativePath(path, dosPaths = false) == ""
      check staticRelativePath(path, dosPaths = true) == ""
    for path in ["/a\\..\\..\\s", "/..\\s", "/a/..\\s", "/C:/s", "/C:\\s",
                 "/C:s", "/\\C:\\s", "/index.html::$DATA", "/a/.. /s", "/.../s"]:
      checkpoint(path)
      check staticRelativePath(path, dosPaths = true) == ""
    for (path, relative) in [("/index.html", "index.html"),
                             ("/a/b..c/d.js", "a/b..c/d.js"),
                             ("//etc/hosts", "etc/hosts"),
                             ("/./a.js", "./a.js")]:
      checkpoint(path)
      check staticRelativePath(path, dosPaths = false) == relative
      check staticRelativePath(path, dosPaths = true) == relative
    check staticRelativePath("/\\\\host\\share\\s", dosPaths = true) ==
      "host\\share\\s"
    check staticRelativePath("/a\\b:c", dosPaths = false) == "a\\b:c"

  test "test_serve_static_serves_only_files_that_resolve_inside_static_dir":
    ## A link that stays inside `staticDir` is served, one that leaves it is
    ## not found, and so is a sibling directory whose name begins like it.
    when defined(windows):
      skip()
    else:
      let root = getTempDir() / ("isonim_tui_serve_link_" & $getpid())
      createDir(root / "pub")
      createDir(root / "pub-other")
      defer: removeDir(root)
      writeFile(root / "pub" / "index.html", "public")
      writeFile(root / "secret.txt", "SECRET-OUTSIDE-STATIC-DIR")
      writeFile(root / "pub-other" / "x.txt", "SECRET-OUTSIDE-STATIC-DIR")
      createSymlink(root / "pub" / "index.html", root / "pub" / "in.html")
      createSymlink(root / "secret.txt", root / "pub" / "out.txt")
      createSymlink(root / "pub-other", root / "pub" / "outdir")
      # `staticDir` itself may be reached through a link.
      createSymlink(root / "pub", root / "served")
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: root / "served",
        launchApp: nil))
      let port = int(server.boundPort())
      for path in ["/", "/index.html", "/in.html"]:
        checkpoint(path)
        let resp = waitFor rawExchange(port, getRequest(port, path))
        check resp.startsWith("HTTP/1.1 200")
        check resp.endsWith("\r\n\r\npublic")
      for path in ["/out.txt", "/outdir/x.txt", "/missing.txt", "/outdir"]:
        checkpoint(path)
        let resp = waitFor rawExchange(port, getRequest(port, path))
        check resp.startsWith("HTTP/1.1 404")
        check "SECRET" notin resp
      server.close()
      pumpDispatcher(100)

  test "test_serve_static_refuses_every_spelling_of_a_file_outside":
    ## Over HTTP, on every host: backslash, drive and percent-encoded forms.
    ## A percent-encoded path is not decoded, so it names a file with `%` in
    ## its name. A path with a segment that starts with `..` is a bad request
    ## (400); any other is not found (404).
    let root = getTempDir() / ("isonim_tui_serve_forms_" & $getCurrentProcessId())
    createDir(root / "pub" / "a")
    defer: removeDir(root)
    writeFile(root / "pub" / "index.html", "public")
    writeFile(root / "pub" / "100%25.txt", "percent")
    writeFile(root / "secret.txt", "SECRET-OUTSIDE-STATIC-DIR")
    let server = startServer(ServeConfig(
      port: Port(0), address: "127.0.0.1", staticDir: root / "pub",
      launchApp: nil))
    let port = int(server.boundPort())
    let absolute = (root / "secret.txt").replace('\\', '/')
    for path in ["/../secret.txt", "/a/../../secret.txt",
                 "/..\\secret.txt", "/a\\..\\..\\secret.txt", "/a/..\\..\\secret.txt",
                 "/%2e%2e/secret.txt", "/..%2fsecret.txt", "/%2e%2e%2fsecret.txt",
                 "/%2e%2e%5csecret.txt", "/..%5csecret.txt",
                 "/%252e%252e%252fsecret.txt",
                 "/" & absolute, "/" & absolute.replace('/', '\\'),
                 "/" & absolute.replace(":", "%3a").replace("/", "%5c"),
                 "/C:/secret.txt", "/C:\\secret.txt", "/C:secret.txt",
                 "/C%3a%5csecret.txt", "/\\\\?\\" & absolute.replace('/', '\\')]:
      checkpoint(path)
      let resp = waitFor rawExchange(port, getRequest(port, path))
      check resp.startsWith(if "/.." in path: "HTTP/1.1 400"
                            else: "HTTP/1.1 404")
      check "SECRET" notin resp
    for (path, body) in [("/index.html", "public"), ("/100%25.txt", "percent")]:
      checkpoint(path)
      let resp = waitFor rawExchange(port, getRequest(port, path))
      check resp.startsWith("HTTP/1.1 200")
      check resp.endsWith("\r\n\r\n" & body)
    server.close()
    pumpDispatcher(100)

  test "test_serve_without_static_dir_serves_no_files_from_cwd":
    ## `staticDir` is optional when `staticFiles` is set; left empty, it
    ## names no directory — in particular not the working directory.
    when defined(windows):
      skip()
    else:
      let probe = "isonim_tui_serve_cwd_probe_" & $getpid() & ".txt"
      writeFile(getCurrentDir() / probe, "CWD-FILE")
      defer: removeFile(getCurrentDir() / probe)
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: "",
        staticFiles: @[StaticFile(path: "/index.html", mime: "",
                                  body: "embedded")],
        launchApp: nil))
      let port = int(server.boundPort())
      let resp = waitFor rawExchange(port, getRequest(port, "/" & probe))
      check resp.startsWith("HTTP/1.1 404")
      check "CWD-FILE" notin resp
      server.close()
      pumpDispatcher(100)

  test "test_serve_bridge_text_frames_carry_packets_control_frames_do_not":
    ## A packet may arrive in a binary or a text frame; a ping's payload is
    ## the peer's, not the app's input.
    when defined(windows):
      skip()
    else:
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: ".",
        launchApp: makeLauncher(fixturePath(), mergeStderr = false)))
      let port = int(server.boundPort())
      let got = waitFor controlFrameFlow(port)
      check got == @["echo:in-text|", "echo:in-binary|"]
      server.close()
      pumpDispatcher(200)

  test "test_serve_bridge_close_frame_ends_the_connection":
    ## A Close frame ends the session: the bridge closes the socket and
    ## reaps the app without waiting for the client to hang up.
    when defined(windows):
      skip()
    else:
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: ".",
        launchApp: makeLauncher(fixturePath(), mergeStderr = false)))
      let port = int(server.boundPort())
      let (answer, closed) = waitFor closeFrameFlow(port)
      require answer.startsWith("pid:")
      check closed
      check waitGone(parseInt(answer[4 ..^ 1])) == '-'
      server.close()
      pumpDispatcher(200)

  test "test_serve_bridge_app_exit_ends_the_connection":
    ## When the hosted app exits, the browser's connection ends with it
    ## rather than staying open with nothing behind it.
    when defined(windows):
      skip()
    else:
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: ".",
        launchApp: makeLauncher(fixturePath(), mergeStderr = false)))
      let port = int(server.boundPort())
      let (answer, closed) = waitFor childExitFlow(port)
      require answer.startsWith("pid:")
      check closed
      check waitGone(parseInt(answer[4 ..^ 1])) == '-'
      server.close()
      pumpDispatcher(200)

  test "test_serve_bridge_keeps_the_kind_of_each_app_packet":
    ## The app's packets reach the browser as they were written: an `M`
    ## packet stays an `M` packet.
    when defined(windows):
      skip()
    else:
      let server = startServer(ServeConfig(
        port: Port(0), address: "127.0.0.1", staticDir: ".",
        launchApp: makeLauncher(fixturePath(), mergeStderr = false)))
      let port = int(server.boundPort())
      let got = waitFor kindsFlow(port)
      check got == @[(PacketTypeMeta, "from-app"),
                     (PacketTypeDisplay, "echo:after|")]
      server.close()
      pumpDispatcher(200)

# ---------------------------------------------------------------------------
# Refused frame lengths. A frame whose header announces a payload over
# `MaxWsFramePayload`, or a 64-bit length with its most significant bit set,
# ends ITS connection with a Close frame carrying 1009 (message too big). It
# must not end the server: before the bound, the top-bit length was read as a
# negative `int` and the exception it caused left the bridge process.
# ---------------------------------------------------------------------------

proc lengthHeader(len64: uint64): string =
  ## A masked binary frame header with a 64-bit length field, sent without
  ## any payload.
  result = "\x82\xFF"
  for shift in countdown(7, 0):
    result.add char((len64 shr (shift * 8)) and 0xFF)
  result.add "\x01\x02\x03\x04"

proc framesUntilClosed(sock: AsyncSocket):
    Future[(seq[WsMessage], bool)] {.async.} =
  ## Every frame the server sends until it closes `sock`, and whether it did
  ## close it (EOF) within the idle bound.
  let fd = AsyncFD(getFd(sock))
  var dec = initWsFrameDecoder()
  var frames: seq[WsMessage] = @[]
  while true:
    let pending = recvSome(fd, 65536)
    if not await withTimeout(pending, IdleTimeoutMs):
      pending.callback = proc () = discard
      return (frames, false)
    let chunk = pending.read()
    if chunk.len == 0:
      return (frames, true)
    dec.feed(chunk)
    while true:
      let m = dec.popMessage()
      if not m.complete: break
      frames.add m

proc refusedFrameFlow(port: int; header: string):
    Future[(string, seq[WsMessage], bool)] {.async.} =
  ## Ask the child for its pid, then send `header`, whose length the bridge
  ## must refuse. Returns the pid answer, every frame the server sent after
  ## the header, and whether the server closed the connection.
  let sock = await connectWs(port)
  await sendPacket(sock, PacketTypeMeta, "pid")
  let got = await collectPayloads(sock, 1)
  await sock.send(header)
  let (frames, closed) = await framesUntilClosed(sock)
  sock.close()
  let answer = if got.len == 1: got[0] else: ""
  return (answer, frames, closed)

template checkRefusedWith(header, closePayload: string) =
  ## The connection that sent `header` gets exactly one frame back, a Close
  ## frame whose payload is `closePayload` (the big-endian status code), and
  ## is closed; its app is reaped; and the server still serves the next
  ## connection (the control). A template, so that its `check`s fail the
  ## `test` it is expanded in.
  let server = startServer(ServeConfig(
    port: Port(0), address: "127.0.0.1", staticDir: ".",
    launchApp: makeLauncher(fixturePath(), mergeStderr = false)))
  let port = int(server.boundPort())
  let (answer, frames, closed) = waitFor refusedFrameFlow(port, header)
  require answer.startsWith("pid:")
  check frames.len == 1
  if frames.len == 1:
    check frames[0].opcode == wsOpClose
    check frames[0].payload == closePayload
  check closed
  check waitGone(parseInt(answer[4 ..^ 1])) == '-'
  check waitFor(streamFlow(port, 1)) == @["echo:seq0|"]
  server.close()
  pumpDispatcher(200)

template checkRefusedWith1009(len64: uint64) =
  checkRefusedWith(lengthHeader(len64), "\x03\xF1")  # 1009, big-endian

suite "isonim-tui-serve: refused frame lengths":

  test "test_serve_bridge_refuses_a_top_bit_length_with_1009":
    ## The 127-length frame whose 64-bit length has its top bit set — one
    ## frame that used to end the whole server process.
    when defined(windows):
      skip()
    else:
      checkRefusedWith1009(0x8000_0000_0000_0000'u64)

  test "test_serve_bridge_refuses_a_frame_over_the_maximum_with_1009":
    ## One byte over `MaxWsFramePayload`: refused from the header, so the
    ## bridge never waits for, or buffers, the payload it announces.
    when defined(windows):
      skip()
    else:
      checkRefusedWith1009(uint64(MaxWsFramePayload) + 1)

# ---------------------------------------------------------------------------
# Undefined opcodes and reserved bits. Opcode 0xB-0xF used to raise out of
# the decoder's conversion to `WsOpcode` and end the bridge process; now such
# a frame, one with opcode 0x3-0x7, and one with RSV1-3 set end ITS
# connection with a Close frame carrying 1002 (protocol error).
# ---------------------------------------------------------------------------

proc firstByteFrame(b0: int): string =
  ## A masked frame with first byte `b0` and the one-byte payload "x".
  result = char(b0) & "\x81\x01\x02\x03\x04"
  result.add char(uint8('x') xor 1)

suite "isonim-tui-serve: refused opcodes and reserved bits":

  test "test_serve_bridge_refuses_an_undefined_opcode_with_1002":
    ## 0x8B: FIN + opcode 0xB, past the end of `WsOpcode`.
    when defined(windows):
      skip()
    else:
      checkRefusedWith(firstByteFrame(0x8B), "\x03\xEA")  # 1002

  test "test_serve_bridge_refuses_an_opcode_in_a_hole_with_1002":
    ## 0x83: FIN + opcode 0x3, between the defined data and control opcodes.
    when defined(windows):
      skip()
    else:
      checkRefusedWith(firstByteFrame(0x83), "\x03\xEA")

  test "test_serve_bridge_refuses_a_reserved_bit_with_1002":
    ## 0xC2: FIN + RSV1 + binary; no extension is negotiated.
    when defined(windows):
      skip()
    else:
      checkRefusedWith(firstByteFrame(0xC2), "\x03\xEA")
