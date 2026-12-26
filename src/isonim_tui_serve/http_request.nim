## The server's HTTP/1.1 request reader, with every body read bounded.
##
## `std/asynchttpserver` still binds and accepts (`AsyncHttpServer`) and
## still answers (`Request`, `respond`); this module reads each request off
## an accepted connection and hands it to the callback, as its
## `processClient` would, with these limits:
##
##   * a request line or header line of at most `MaxRequestLine` bytes, and
##     at most `MaxHeaderCount` header lines, else `413` / `431`;
##   * a body of at most `MaxRequestBody` bytes, `Content-Length` or
##     chunked, else `413`. A chunk's size line (at most `MaxChunkSizeLine`
##     bytes, else `413`) is checked against what is left of the cap before
##     any of the chunk's data is read;
##   * a chunk size that is not hexadecimal is `400`, and so is a request
##     with both `Content-Length` and `Transfer-Encoding`; a transfer coding
##     other than `chunked` is `501`;
##   * one way to read the body's length, or `400`: a header line must be
##     `<name>:<value>` with a name of token characters only (no space
##     before the colon, no line folded onto the one before it, RFC 9112
##     §5.1 and §5.2), and `Content-Length` must be one header line with
##     one value. A second `Content-Length`, a list such as `5, 10`, or
##     `Content-Length :` would each let two readers of the same bytes
##     disagree on where the body ends.
##
## Every refusal closes the connection, so the rest of a refused body is
## never read into a request: the answer is sent, the sending side shut
## down, and at most `MaxRequestBody` more bytes are discarded, each read
## waiting at most `RefusalDrainMs`, so that closing does not reset the
## connection before the client has read the answer. Chunk extensions are
## ignored and trailer fields skipped (RFC 9112 §7.1). An exception raised
## while one connection is served closes that connection only.

import std/[asyncdispatch, asynchttpserver, asyncnet, httpcore, nativesockets,
            strutils, uri]
when defined(windows):
  from std/winlean import nil
else:
  from std/posix import nil

const
  MaxRequestBody* = 64 * 1024
    ## The most body bytes one request may carry. This server's routes take
    ## no body; the cap leaves room for clients that send a small one.

  MaxChunkSizeLine* = 1024
    ## The longest chunk-size line, extensions included, without its CRLF.

  MaxRequestLine* = 8 * 1024
    ## The longest request line, header line or trailer line.

  MaxHeaderCount* = 100
    ## The most header lines (or trailer lines) one request may carry.

  RefusalDrainMs* = 500
    ## How long each read of a refused connection's remaining input waits
    ## before the connection is closed; at most `MaxRequestBody` bytes are
    ## read in all.

type
  RequestCallback* = proc (request: Request): Future[void] {.closure, gcsafe.}

proc shutdownSending(socket: SocketHandle) =
  ## End the sending side only; what the peer still sends can be read.
  when defined(windows):
    const SD_SEND = 1.cint
    discard winlean.shutdown(socket, SD_SEND)
  else:
    discard posix.shutdown(socket, posix.SHUT_WR)

proc refuse(client: AsyncSocket; code: HttpCode;
            reason: string) {.async.} =
  ## Answer `code` and close the connection. Before the close, the sending
  ## side is shut down and at most `MaxRequestBody` bytes of whatever the
  ## client is still sending are discarded, each read waiting at most
  ## `RefusalDrainMs`:
  ## closing with unread input would reset the connection and could
  ## destroy the answer before the client reads it.
  try:
    await Request(client: client).respond(code, reason,
      newHttpHeaders([("Connection", "close")]))
    shutdownSending(client.getFd())
    let fd = AsyncFD(client.getFd())
    var buf = newString(4096)
    var drained = 0
    while drained < MaxRequestBody:
      let n = asyncdispatch.recvInto(fd, addr buf[0], buf.len)
      if not await withTimeout(n, RefusalDrainMs):
        n.callback = proc () = discard
        break
      let got = n.read()
      if got <= 0: break
      drained += got
  except CatchableError:
    discard
  client.close()

proc parseProtocol(protocol: string): tuple[orig: string, major,
                                            minor: int] =
  ## `HTTP/<major>.<minor>`; raises `ValueError` otherwise.
  if not protocol.startsWith("HTTP/"):
    raise newException(ValueError, "invalid request protocol: " & protocol)
  let parts = protocol[5 .. ^1].split('.')
  if parts.len != 2:
    raise newException(ValueError, "invalid request protocol: " & protocol)
  (orig: protocol, major: parseInt(parts[0]), minor: parseInt(parts[1]))

proc readLine(client: AsyncSocket; line: FutureVar[string];
              maxLength: int): Future[void] {.async.} =
  ## One CRLF-terminated line into `line`, read up to `maxLength + 1`
  ## bytes: a longer line is left with `maxLength + 1` bytes, which the
  ## caller refuses. `""` means the peer closed; a blank line is `"\r\n"`.
  line.mget().setLen(0)
  line.clean()
  await client.recvLineInto(line, maxLength = maxLength)

const FieldNameChars = Letters + Digits +
  {'!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~'}
  ## RFC 9110 §5.6.2 `tchar`: the characters of a field name.

proc isFieldLine(line: string): bool =
  ## `<name>:<value>` with a non-empty name of `tchar`s, so no whitespace
  ## before the colon and no folded continuation line.
  let colon = line.find(':')
  colon > 0 and line[0 ..< colon].allCharsInSet(FieldNameChars)

type
  ChunkSize = object
    ok: bool
      ## The line is a chunk size (hex digits, then optional extensions).
    overCap: bool
      ## The size exceeds `limit`; `size` is then meaningless.
    size: int

proc parseChunkSize(line: string; limit: int): ChunkSize =
  ## The size on a chunk-size line, without ever holding a value above
  ## `limit`: parsing stops as soon as it is exceeded, so no digit count
  ## can overflow.
  var i = 0
  var digits = 0
  while i < line.len and line[i] in HexDigits:
    let d =
      case line[i]
      of '0'..'9': ord(line[i]) - ord('0')
      of 'a'..'f': ord(line[i]) - ord('a') + 10
      else: ord(line[i]) - ord('A') + 10
    if not result.overCap:
      result.size = result.size * 16 + d
      if result.size > limit:
        result.overCap = true
    inc digits
    inc i
  if digits == 0:
    return
  while i < line.len and line[i] in {' ', '\t'}:
    inc i
  if i < line.len and line[i] != ';':
    return
  result.ok = true

proc readChunkedBody(client: AsyncSocket; line: FutureVar[string]):
    Future[tuple[ok: bool, body: string]] {.async.} =
  ## Read a chunked body. `ok == false`: the request was refused, or the
  ## client went away, and the connection is closed.
  var total = 0
  while true:
    await readLine(client, line, MaxChunkSizeLine)
    if line.mget.len == 0:
      client.close()
      return (false, "")
    if line.mget.len > MaxChunkSizeLine:
      await refuse(client, Http413, "chunk-size line too long")
      return (false, "")
    let parsed = parseChunkSize(line.mget, MaxRequestBody - total)
    if not parsed.ok:
      await refuse(client, Http400, "invalid chunk size")
      return (false, "")
    if parsed.overCap:
      await refuse(client, Http413, "request body too large")
      return (false, "")
    if parsed.size == 0:
      break
    let data = await client.recv(parsed.size)
    if data.len != parsed.size:
      client.close()
      return (false, "")
    result.body.add(data)
    total += parsed.size
    let separator = await client.recv(2)
    if separator != "\r\n":
      await refuse(client, Http400, "chunk data must end with CRLF")
      return (false, "")
  # Trailer fields, up to the blank line.
  var trailers = 0
  while true:
    await readLine(client, line, MaxRequestLine)
    if line.mget.len == 0:
      client.close()
      return (false, "")
    if line.mget.len > MaxRequestLine:
      await refuse(client, Http413, "trailer line too long")
      return (false, "")
    if line.mget == "\c\L":
      return (true, result.body)
    inc trailers
    if trailers > MaxHeaderCount:
      await refuse(client, Http431, "too many trailer fields")
      return (false, "")

proc processRequest(client: AsyncSocket; address: string;
                    line: FutureVar[string];
                    callback: RequestCallback): Future[bool] {.async.} =
  ## Read one request and serve it. `true`: keep the connection for the
  ## next request.
  var request = Request(client: client, hostname: address,
                        headers: newHttpHeaders(), url: initUri())

  # Request line, after at most one blank line (RFC 9112 §2.2).
  for _ in 0 .. 1:
    await readLine(client, line, MaxRequestLine)
    if line.mget.len == 0:
      client.close()
      return false
    if line.mget.len > MaxRequestLine:
      await refuse(client, Http413, "request line too long")
      return false
    if line.mget != "\c\L":
      break
  let parts = line.mget.split(' ')
  if parts.len != 3:
    await refuse(client, Http400, "bad request line")
    return false
  case parts[0]
  of "GET": request.reqMethod = HttpGet
  of "POST": request.reqMethod = HttpPost
  of "HEAD": request.reqMethod = HttpHead
  of "PUT": request.reqMethod = HttpPut
  of "DELETE": request.reqMethod = HttpDelete
  of "PATCH": request.reqMethod = HttpPatch
  of "OPTIONS": request.reqMethod = HttpOptions
  of "CONNECT": request.reqMethod = HttpConnect
  of "TRACE": request.reqMethod = HttpTrace
  else:
    await refuse(client, Http400, "bad method")
    return false
  try:
    request.url = parseUri(parts[1])
    request.protocol = parseProtocol(parts[2])
  except ValueError:
    await refuse(client, Http400, "bad request line")
    return false

  # Headers.
  var count = 0
  while true:
    await readLine(client, line, MaxRequestLine)
    if line.mget.len == 0:
      client.close()
      return false
    if line.mget.len > MaxRequestLine:
      await refuse(client, Http413, "header line too long")
      return false
    if line.mget == "\c\L":
      break
    inc count
    if count > MaxHeaderCount:
      await refuse(client, Http431, "too many header fields")
      return false
    if not isFieldLine(line.mget):
      await refuse(client, Http400, "invalid header line")
      return false
    let (key, value) = parseHeader(line.mget)
    # Every value is kept (`add`, not `[]=`), so a field sent twice is
    # seen twice below rather than the last one silently winning.
    for v in value:
      request.headers.add(key, v)

  # Body.
  let hasLength = request.headers.hasKey("Content-Length")
  let hasCoding = request.headers.hasKey("Transfer-Encoding")
  if hasLength and hasCoding:
    await refuse(client, Http400,
                 "Content-Length and Transfer-Encoding together")
    return false
  if hasCoding:
    let codings = seq[string](request.headers["Transfer-Encoding"])
    if codings.len != 1 or
       cmpIgnoreCase(codings[0].strip(), "chunked") != 0:
      await refuse(client, Http501, "only the chunked coding is supported")
      return false
    if request.headers.getOrDefault("Expect").toLowerAscii() ==
       "100-continue":
      await client.send("HTTP/1.1 100 Continue\c\L\c\L")
    let (ok, body) = await readChunkedBody(client, line)
    if not ok:
      return false
    request.body = body
  elif hasLength:
    var length = 0
    let values = seq[string](request.headers["Content-Length"])
    if values.len != 1:
      await refuse(client, Http400, "invalid Content-Length")
      return false
    let text = values[0]
    if text.len == 0 or text.len > 19 or not text.allCharsInSet(Digits):
      await refuse(client, Http400, "invalid Content-Length")
      return false
    length = parseInt(text)
    if length > MaxRequestBody:
      await refuse(client, Http413, "request body too large")
      return false
    if length > 0:
      if request.headers.getOrDefault("Expect").toLowerAscii() ==
         "100-continue":
        await client.send("HTTP/1.1 100 Continue\c\L\c\L")
      request.body = await client.recv(length)
      if request.body.len != length:
        client.close()
        return false

  await callback(request)

  # An upgraded connection belongs to the callback from here on.
  if "upgrade" in request.headers.getOrDefault("connection").toLowerAscii():
    return false
  let connection = request.headers.getOrDefault("connection")
  if (request.protocol.major == 1 and request.protocol.minor == 1 and
      cmpIgnoreCase(connection, "close") != 0) or
     (request.protocol.major == 1 and request.protocol.minor == 0 and
      cmpIgnoreCase(connection, "keep-alive") == 0):
    return not client.isClosed
  client.close()
  false

proc serveConnection*(client: AsyncSocket; address: string;
                      callback: RequestCallback) {.async.} =
  ## Serve the requests of one accepted connection until it closes. Never
  ## raises: an error ends this connection only.
  var line = newFutureVar[string]("isonim_tui_serve.serveConnection")
  line.mget() = newStringOfCap(80)
  try:
    while not client.isClosed:
      if not await processRequest(client, address, line, callback):
        break
  except CatchableError:
    discard
  if not client.isClosed:
    client.close()
