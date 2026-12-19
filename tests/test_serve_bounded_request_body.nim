## test_serve_bounded_request_body — request bodies are read within a cap.
##
## The claims, against a server bound with `Port(0)`:
##
##   1. A chunked body within `MaxRequestBody` is read and the request is
##      served; chunk extensions and trailers are accepted, a body of
##      exactly `MaxRequestBody` is accepted, and the next request on the
##      same connection is served too.
##   2. A chunk whose size line announces more than the cap allows is
##      answered `413` from the size line alone: the reply arrives while
##      none of that chunk's data has been sent, and the connection is
##      closed.
##   3. Chunks that together pass the cap are answered `413` at the chunk
##      that passes it, before its data is read.
##   4. A chunk-size line longer than `MaxChunkSizeLine` is answered `413`.
##   5. A `Content-Length` above the cap is answered `413` without reading
##      the body.
##   6. A chunk size that is not hexadecimal is answered `400`.
##   7. Through the command line: chunk sizes of 2^48 - 1, 2^63 - 1 and a
##      20-digit size are each answered `413`, and the same server process
##      still serves the page afterwards.
##
## Real stack, no mocks: the production server in-process and the CLI
## built from `src/`, real sockets.

import std/[asyncdispatch, asynchttpserver, asyncnet, nativesockets, net, os,
            osproc, streams, strutils, times, unittest]

import isonim_tui_serve

const
  ReplyTimeoutMs = 10_000
    ## Bounds how long a failing run waits; the healthy path answers at once.

  RepoRoot = currentSourcePath().parentDir.parentDir

  CliBinary = RepoRoot / "tests" / "test_serve_bounded_request_body_cli"
    ## Matches the `tests/test_*` ignore pattern.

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
  try:
    await server.acceptLoop()
  except CatchableError:
    discard

proc startServer(): Server =
  result = newServer(ServeConfig(
    port: Port(0),
    address: "127.0.0.1",
    staticFiles: @[StaticFile(path: "/index.html", mime: "text/plain",
                              body: "served")]))
  result.listen()
  asyncCheck runAcceptLoop(result)

proc recvSome(fd: AsyncFD): Future[string] {.async.} =
  var buf = newString(65536)
  let n = await asyncdispatch.recvInto(fd, addr buf[0], buf.len)
  buf.setLen(max(n, 0))
  result = buf

type
  Reply = object
    text: string
      ## Everything the server sent.
    closed: bool
      ## The server closed the connection.

proc converse(port: Port; request: string; wantReplies = 1;
              address = "127.0.0.1"): Future[Reply] {.async.} =
  ## Send `request` (and nothing more), then read until the server closes
  ## the connection, `wantReplies` complete responses (by `Content-Length`)
  ## have arrived, or `ReplyTimeoutMs` passes with nothing new.
  let sock = newAsyncSocket()
  await sock.connect(address, port)
  await sock.send(request)
  let fd = AsyncFD(getFd(sock))
  while true:
    var complete = 0
    var at = 0
    while true:
      let head = result.text.find("\r\n\r\n", at)
      if head < 0: break
      var length = 0
      for line in result.text[at ..< head].splitLines():
        if line.toLowerAscii().startsWith("content-length:"):
          length = parseInt(line.split(':', 1)[1].strip())
      if result.text.len < head + 4 + length: break
      inc complete
      at = head + 4 + length
    if complete >= wantReplies: break
    let chunk = recvSome(fd)
    if not await withTimeout(chunk, ReplyTimeoutMs):
      chunk.callback = proc () = discard
      break
    let data = chunk.read()
    if data.len == 0:
      result.closed = true
      break
    result.text.add(data)
  sock.close()

proc talk(port: Port; request: string; wantReplies = 1): Reply =
  waitFor converse(port, request, wantReplies)

proc refused(port: Port; request: string): Reply =
  ## A request the server refuses: read until it closes the connection.
  waitFor converse(port, request, wantReplies = high(int))

proc chunkedPost(chunks: string): string =
  "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
    "Transfer-Encoding: chunked\r\n\r\n" & chunks

proc chunk(data: string): string =
  toHex(data.len).strip(chars = {'0'}, trailing = false).toLowerAscii() &
    "\r\n" & data & "\r\n"

proc hexOf(n: int): string =
  result = toHex(n).toLowerAscii()
  while result.len > 1 and result[0] == '0':
    result = result[1 .. ^1]

const GetPage = "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"

proc servesPage(port: Port): bool =
  let r = talk(port, GetPage)
  r.text.startsWith("HTTP/1.1 200") and r.text.endsWith("served")

# --- The CLI -----------------------------------------------------------------

proc newestSourceTime(): times.Time =
  result = getLastModificationTime(RepoRoot / "src" / "isonim_tui_serve.nim")
  for f in walkDirRec(RepoRoot / "src"):
    let t = getLastModificationTime(f)
    if t > result: result = t

proc cliBinary(): string =
  if not fileExists(CliBinary) or
     newestSourceTime() > getLastModificationTime(CliBinary):
    let cmd = "nim c -d:release --threads:on --hints:off --warnings:off " &
              "--path:" & RepoRoot / "src" & " -o:" & CliBinary & " " &
              RepoRoot / "src" / "isonim_tui_serve.nim"
    let exit = execShellCmd(cmd)
    doAssert exit == 0, "failed to build the CLI: " & cmd
  CliBinary

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

suite "isonim-tui-serve: request bodies within a cap (SEC-587)":

  test "test_serve_chunked_body_within_cap_is_read":
    when defined(windows):
      skip()
    else:
      let server = startServer()
      try:
        let port = server.boundPort()
        let small = talk(port, chunkedPost(
          chunk("hello") & "6;name=value\r\n world\r\n0\r\n\r\n"))
        check small.text.startsWith("HTTP/1.1 200")
        check small.text.endsWith("served")
        # A trailer field after the last chunk.
        let trailer = talk(port, chunkedPost(
          chunk("abc") & "0\r\nX-Trailer: 1\r\n\r\n"))
        check trailer.text.startsWith("HTTP/1.1 200")
        # Exactly the cap, in chunks of 4096.
        var body = ""
        var left = MaxRequestBody
        while left > 0:
          let n = min(4096, left)
          body.add(chunk('x'.repeat(n)))
          left -= n
        let full = talk(port, chunkedPost(body & "0\r\n\r\n"))
        check full.text.startsWith("HTTP/1.1 200")
        # The next request on the same connection is framed correctly.
        let two = talk(port, chunkedPost(chunk("hi") & "0\r\n\r\n") & GetPage,
                       wantReplies = 2)
        check two.text.count("HTTP/1.1 200") == 2
      finally:
        server.close()
        pumpDispatcher(200)

  test "test_serve_chunk_size_above_cap_is_refused_from_its_size_line":
    when defined(windows):
      skip()
    else:
      let server = startServer()
      try:
        let port = server.boundPort()
        # The size line only; none of the chunk's data is ever sent.
        let r = refused(port, chunkedPost(hexOf(MaxRequestBody + 1) & "\r\n"))
        checkpoint(r.text)
        check r.text.startsWith("HTTP/1.1 413")
        check r.closed
        check servesPage(port)
      finally:
        server.close()
        pumpDispatcher(200)

  test "test_serve_chunked_body_total_above_cap_is_refused":
    when defined(windows):
      skip()
    else:
      let server = startServer()
      try:
        let port = server.boundPort()
        var body = ""
        var left = MaxRequestBody
        while left > 0:
          let n = min(4096, left)
          body.add(chunk('y'.repeat(n)))
          left -= n
        # One byte more, announced but not sent.
        let r = refused(port, chunkedPost(body & "1\r\n"))
        checkpoint(r.text)
        check r.text.startsWith("HTTP/1.1 413")
        check r.closed
        check servesPage(port)
      finally:
        server.close()
        pumpDispatcher(200)

  test "test_serve_oversized_chunk_size_line_is_refused":
    when defined(windows):
      skip()
    else:
      let server = startServer()
      try:
        let port = server.boundPort()
        let lines = @[
          "1;" & 'a'.repeat(MaxChunkSizeLine),
          '0'.repeat(MaxChunkSizeLine + 1) & "1",
          '0'.repeat(20_000) & "1",
        ]
        for line in lines:
          checkpoint("size line of " & $line.len & " bytes")
          let r = refused(port, chunkedPost(line & "\r\n"))
          checkpoint(r.text)
          check r.text.startsWith("HTTP/1.1 413")
          check r.closed
        check servesPage(port)
      finally:
        server.close()
        pumpDispatcher(200)

  test "test_serve_content_length_above_cap_is_refused":
    when defined(windows):
      skip()
    else:
      let server = startServer()
      try:
        let port = server.boundPort()
        let r = refused(port, "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
                              "Content-Length: " & $(MaxRequestBody + 1) &
                              "\r\n\r\n")
        check r.text.startsWith("HTTP/1.1 413")
        check r.closed
        let ok = talk(port, "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
                            "Content-Length: 5\r\n\r\nhello")
        check ok.text.startsWith("HTTP/1.1 200")
        check servesPage(port)
      finally:
        server.close()
        pumpDispatcher(200)

  test "test_serve_malformed_chunk_size_is_refused":
    when defined(windows):
      skip()
    else:
      let server = startServer()
      try:
        let port = server.boundPort()
        for line in ["zz", "", "-1", "0x10", " "]:
          checkpoint("size line [" & line & "]")
          let r = refused(port, chunkedPost(line & "\r\n"))
          check r.text.startsWith("HTTP/1.1 400")
          check r.closed
        check servesPage(port)
      finally:
        server.close()
        pumpDispatcher(200)

  test "test_serve_cli_survives_huge_chunk_sizes":
    when defined(windows):
      skip()
    else:
      let dir = getTempDir() / ("isonim-tui-serve-body-" &
                                $getCurrentProcessId())
      removeDir(dir)
      createDir(dir)
      writeFile(dir / "index.html", "served")
      let p = startProcess(cliBinary(),
        args = ["--port", "0", "--static", dir, "--app", "cat"],
        options = {poStdErrToStdOut})
      try:
        let line = p.outputStream.readLine()
        check line.startsWith("isonim-tui-serve listening on http://127.0.0.1:")
        let port = Port(parseInt(line.rsplit(':', 1)[1]))
        for size in ["ffffffffffff", "7fffffffffffffff",
                     "ffffffffffffffffffff"]:
          checkpoint("chunk size " & size)
          let r = refused(port, chunkedPost(size & "\r\n"))
          check r.text.startsWith("HTTP/1.1 413")
          check p.peekExitCode() == -1
          check servesPage(port)
      finally:
        if p.peekExitCode() == -1:
          p.terminate()
        discard p.waitForExit(ReplyTimeoutMs)
        p.close()
        removeDir(dir)
