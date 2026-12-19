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
##   8. A body's length is read one way only. A second `Content-Length`
##      line (equal or not), a `Content-Length` list such as `5, 10`, a
##      header name followed by whitespace before its colon, a folded
##      header line and a line with no colon are each answered `400`, and
##      the connection is closed.
##   9. The other refusals of the request head: `Content-Length` together
##      with `Transfer-Encoding` is `400`; a transfer coding other than
##      `chunked`, alone, listed or on a second line, is `501`; more than
##      `MaxHeaderCount` header lines is `431`; a header line longer than
##      `MaxRequestLine` is `413`.
##  10. `Expect: 100-continue` is answered `100 Continue` before the body
##      is read, for a `Content-Length` body and for a chunked one, and the
##      request is then served.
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

proc postWith(headerLines: string; body = ""): string =
  ## A POST to `/` with `headerLines` (each ending in CRLF) and `body`.
  "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\n" & headerLines & "\r\n" & body

proc expectContinue(port: Port; head, body: string):
    Future[tuple[interim, final: string]] {.async.} =
  ## Send `head`, wait for an interim reply before sending `body`, then
  ## read the final reply. A server that never sends `100 Continue` leaves
  ## `interim` empty after `ReplyTimeoutMs`.
  let sock = newAsyncSocket()
  await sock.connect("127.0.0.1", port)
  await sock.send(head)
  let fd = AsyncFD(getFd(sock))
  var text = ""
  while "\r\n\r\n" notin text:
    let chunk = recvSome(fd)
    if not await withTimeout(chunk, ReplyTimeoutMs):
      chunk.callback = proc () = discard
      break
    let data = chunk.read()
    if data.len == 0: break
    text.add(data)
  result.interim = text
  await sock.send(body)
  text = ""
  while "served" notin text:
    let chunk = recvSome(fd)
    if not await withTimeout(chunk, ReplyTimeoutMs):
      chunk.callback = proc () = discard
      break
    let data = chunk.read()
    if data.len == 0: break
    text.add(data)
  result.final = text
  sock.close()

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

suite "isonim-tui-serve: one reading of the request head":

  test "test_serve_ambiguous_content_length_is_refused":
    when defined(windows):
      skip()
    else:
      let server = startServer()
      try:
        let port = server.boundPort()
        for (name, request) in [
            ("repeated, different", postWith(
              "Content-Length: 5\r\nContent-Length: 10\r\n",
              "hellohello")),
            ("repeated, equal", postWith(
              "Content-Length: 5\r\nContent-Length: 5\r\n", "hello")),
            ("a list", postWith("Content-Length: 5, 10\r\n",
                                "hellohello")),
            ("a list of equal values", postWith("Content-Length: 5, 5\r\n",
                                                "hello")),
            ("a space before the colon", postWith(
              "Content-Length : 5\r\n", "hello")),
            ("a tab before the colon", postWith(
              "Content-Length\t: 5\r\n", "hello")),
            ("a folded line", postWith(
              "Content-Length: 5\r\n 10\r\n", "hello")),
            ("no colon", postWith("Content-Length 5\r\n", "hello"))]:
          checkpoint(name)
          let r = refused(port, request)
          check r.text.startsWith("HTTP/1.1 400")
          check r.text.count("HTTP/1.1 ") == 1
          check r.closed
        check servesPage(port)
      finally:
        server.close()
        pumpDispatcher(200)

  test "test_serve_length_and_coding_together_are_refused":
    when defined(windows):
      skip()
    else:
      let server = startServer()
      try:
        let port = server.boundPort()
        let r = refused(port, postWith(
          "Content-Length: 5\r\nTransfer-Encoding: chunked\r\n",
          "5\r\nhello\r\n0\r\n\r\n"))
        check r.text.startsWith("HTTP/1.1 400")
        check r.closed
      finally:
        server.close()
        pumpDispatcher(200)

  test "test_serve_unsupported_transfer_coding_is_refused":
    when defined(windows):
      skip()
    else:
      let server = startServer()
      try:
        let port = server.boundPort()
        for (name, lines) in [
            ("gzip", "Transfer-Encoding: gzip\r\n"),
            ("gzip, chunked", "Transfer-Encoding: gzip, chunked\r\n"),
            ("on two lines",
             "Transfer-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n")]:
          checkpoint(name)
          let r = refused(port, postWith(lines, "0\r\n\r\n"))
          check r.text.startsWith("HTTP/1.1 501")
          check r.closed
      finally:
        server.close()
        pumpDispatcher(200)

  test "test_serve_too_many_or_too_long_header_lines_are_refused":
    when defined(windows):
      skip()
    else:
      let server = startServer()
      try:
        let port = server.boundPort()
        var many = ""
        for i in 0 .. MaxHeaderCount:
          many.add("X-Field-" & $i & ": v\r\n")
        let r1 = refused(port, postWith(many))
        check r1.text.startsWith("HTTP/1.1 431")
        check r1.closed
        var atCap = ""
        for i in 1 ..< MaxHeaderCount:
          atCap.add("X-Field-" & $i & ": v\r\n")
        check talk(port, postWith(atCap)).text.startsWith("HTTP/1.1 200")
        let long = "X-Long: " & 'a'.repeat(MaxRequestLine) & "\r\n"
        let r2 = refused(port, postWith(long))
        check r2.text.startsWith("HTTP/1.1 413")
        check r2.closed
        check servesPage(port)
      finally:
        server.close()
        pumpDispatcher(200)

  test "test_serve_expect_continue_is_answered_before_the_body":
    when defined(windows):
      skip()
    else:
      let server = startServer()
      try:
        let port = server.boundPort()
        for (name, lines, body) in [
            ("Content-Length", "Content-Length: 5\r\n", "hello"),
            ("chunked", "Transfer-Encoding: chunked\r\n",
             "5\r\nhello\r\n0\r\n\r\n")]:
          checkpoint(name)
          let head = "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\n" & lines &
                     "Expect: 100-continue\r\n\r\n"
          let r = waitFor expectContinue(port, head, body)
          check r.interim.startsWith("HTTP/1.1 100 Continue\r\n")
          check r.final.startsWith("HTTP/1.1 200")
          check "served" in r.final
      finally:
        server.close()
        pumpDispatcher(200)

