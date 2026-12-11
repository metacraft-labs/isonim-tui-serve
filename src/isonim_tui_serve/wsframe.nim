## Minimal RFC 6455 WebSocket framing.
##
## Implements:
##
##   * Server-side frame *encode* (FIN + opcode + length, no mask).
##   * Server-side frame *decode* of client→server frames (mandatory
##     mask per RFC 6455 §5.3).
##   * Binary, text, ping, pong, close opcodes. Continuation frames
##     are *not* supported — the test client and the reference HTML
##     send each packet as a single frame, which is plenty for the
##     bridge use-case.
##   * A bounded frame length: a frame whose payload length is over
##     `MaxWsFramePayload` (1 MiB), or whose 64-bit length has its most
##     significant bit set, is refused from its header alone and the
##     decoder reports close code 1009 (`closeCode`).
##   * Defined opcodes and clear reserved bits only: a frame whose opcode
##     is not one of the six RFC 6455 defines, or that sets RSV1, RSV2 or
##     RSV3 (no extension is ever negotiated), is refused from its first
##     byte and the decoder reports close code 1002 (`closeCode`).
##
## Hand-rolled because:
##
##   * The Nim ecosystem has WebSocket libs (e.g. `ws`, `news`) but
##     pulling them in would force a heavier dep tree on the serve
##     repo. The framing itself is ~80 LOC of bit-twiddling.
##   * Predictable behaviour is more important than spec coverage for
##     a development bridge.
##
## *No threads, no mocks.* Pure functions over `string` + a single
## stream-state object.

const
  MaxWsFramePayload* = 1024 * 1024
    ## The largest frame payload `WsFrameDecoder` accepts: 1 MiB
    ## (1,048,576 bytes). The bridge receives one packet per frame from the
    ## browser — keystrokes, mouse reports, a paste, the `caps|` declaration
    ## — so a legitimate frame is far smaller. A frame that announces more is
    ## refused as soon as its length field has arrived, before any of its
    ## payload is buffered: the decoder holds at most one frame, so this
    ## bounds what one connection can make the bridge keep in memory.

  WsCloseMessageTooBig* = 1009
    ## RFC 6455 §7.4.1 status code 1009, "message too big": the close code
    ## `WsFrameDecoder.closeCode` reports for a refused frame, and the one
    ## the bridge closes that connection with.

  WsCloseProtocolError* = 1002
    ## RFC 6455 §7.4.1 status code 1002, "protocol error": the close code
    ## `WsFrameDecoder.closeCode` reports for a frame with an undefined
    ## opcode or a reserved bit set, and the one the bridge closes that
    ## connection with.

  WsLengthMsb = 1'u64 shl 63
    ## RFC 6455 §5.2: the most significant bit of a 64-bit payload length
    ## MUST be 0.

  WsRsvBits = 0x70'u8
    ## RSV1, RSV2 and RSV3 of a frame's first byte. RFC 6455 §5.2: they MUST
    ## be 0 unless an extension that defines them was negotiated, and the
    ## handshake here negotiates none.

  WsDefinedOpcodes = {0x0'u8, 0x1, 0x2, 0x8, 0x9, 0xA}
    ## The opcode nibbles `WsOpcode` names. RFC 6455 §5.2 reserves the other
    ## ten (0x3-0x7 and 0xB-0xF), and an endpoint that receives one MUST
    ## fail the connection.

type
  WsOpcode* = enum
    wsOpContinuation = 0x0
    wsOpText = 0x1
    wsOpBinary = 0x2
    wsOpClose = 0x8
    wsOpPing = 0x9
    wsOpPong = 0xA

  WsMessage* = object
    complete*: bool
    opcode*: WsOpcode
    payload*: string

  WsFrameDecoder* = object
    buf: string
    queue: seq[WsMessage]
    refusedWith: int
      ## `0`, or the close code of the frame that ended the stream.

proc initWsFrameDecoder*(): WsFrameDecoder =
  WsFrameDecoder(buf: "", queue: @[], refusedWith: 0)

# ---------------------------------------------------------------------------
# Encode (server → client; no mask)
# ---------------------------------------------------------------------------

proc encodeWsFrame*(opcode: WsOpcode; payload: string): string =
  ## Build one un-masked WebSocket frame. FIN=1, no extensions, no
  ## continuations.
  let n = payload.len
  var hdr = newString(2)
  hdr[0] = char(0x80 or (uint8(ord(opcode)) and 0x0F))
  if n < 126:
    hdr[1] = char(uint8(n))  # MASK bit clear
  elif n <= 0xFFFF:
    hdr[1] = char(126)
    hdr.add char((n shr 8) and 0xFF)
    hdr.add char(n and 0xFF)
  else:
    hdr[1] = char(127)
    let n64 = uint64(n)
    for shift in countdown(7, 0):
      hdr.add char(uint8((n64 shr (shift * 8)) and 0xFF))
  result = hdr & payload

proc encodeWsBinaryFrame*(payload: string): string {.inline.} =
  encodeWsFrame(wsOpBinary, payload)

proc encodeWsTextFrame*(payload: string): string {.inline.} =
  encodeWsFrame(wsOpText, payload)

proc encodeWsCloseFrame*(code: int): string =
  ## A server Close frame whose payload is the two-byte, big-endian status
  ## `code` (RFC 6455 §5.5.1), with no reason text.
  encodeWsFrame(wsOpClose, char((code shr 8) and 0xFF) & char(code and 0xFF))

# ---------------------------------------------------------------------------
# Encode (client → server; with mask) — used by the test
# ---------------------------------------------------------------------------

proc encodeWsClientFrame*(opcode: WsOpcode; payload: string;
                          mask: array[4, byte]): string =
  ## Build one frame from a client-side perspective: MASK bit set,
  ## payload XOR-masked with the given key. Used by the integration
  ## test that talks to the server with a hand-rolled client.
  let n = payload.len
  var hdr = newString(2)
  hdr[0] = char(0x80 or (uint8(ord(opcode)) and 0x0F))
  if n < 126:
    hdr[1] = char(0x80 or uint8(n))
  elif n <= 0xFFFF:
    hdr[1] = char(0x80 or 126)
    hdr.add char((n shr 8) and 0xFF)
    hdr.add char(n and 0xFF)
  else:
    hdr[1] = char(0x80 or 127)
    let n64 = uint64(n)
    for shift in countdown(7, 0):
      hdr.add char(uint8((n64 shr (shift * 8)) and 0xFF))
  for b in mask:
    hdr.add char(b)
  var masked = newString(n)
  for i in 0 ..< n:
    masked[i] = char(uint8(payload[i]) xor mask[i mod 4])
  result = hdr & masked

# ---------------------------------------------------------------------------
# Decode (client → server; mask required)
# ---------------------------------------------------------------------------

type
  FrameParse = enum
    fpIncomplete  ## the buffer does not hold the whole frame yet
    fpFrame       ## one frame parsed
    fpTooBig      ## the header announces a payload length that is refused
    fpProtocolError
      ## the first byte carries an undefined opcode or a reserved bit

proc tryParseFrame(buf: string; off: var int;
                   out_msg: var WsMessage): FrameParse =
  ## Try to parse one full frame starting at `buf[off]`. On success,
  ## advance `off` to the byte after the frame, fill `out_msg` and return
  ## `fpFrame`. Returns `fpIncomplete` (and leaves `off` untouched) if the
  ## buffer doesn't yet hold a complete frame, and `fpTooBig` as soon as the
  ## length field shows a payload over `MaxWsFramePayload` or with the most
  ## significant bit of a 64-bit length set — without waiting for the mask
  ## key or the payload. Returns `fpProtocolError` as soon as the first byte
  ## shows an opcode outside `WsDefinedOpcodes` or a reserved bit set.
  let start = off
  if buf.len - start < 1: return fpIncomplete
  let b0 = uint8(buf[start])
  # The opcode nibble is checked as an INTEGER before it becomes a `WsOpcode`.
  # The enum has holes and ends at 0xA, so converting 0xB-0xF raised a
  # RangeDefect (the range check stays on in -d:release) that left `feed`, the
  # async handlers and the whole bridge process; 0x3-0x7 landed in the holes
  # and passed as frames no endpoint defines.
  let opBits = b0 and 0x0F
  if (b0 and WsRsvBits) != 0 or opBits notin WsDefinedOpcodes:
    return fpProtocolError
  let opcode = WsOpcode(opBits)
  if buf.len - start < 2: return fpIncomplete
  let b1 = uint8(buf[start + 1])
  let masked = (b1 and 0x80) != 0
  let lenField = b1 and 0x7F
  var headerLen = 2
  # The length is the UNSIGNED integer of RFC 6455 §5.2, so it is read into a
  # `uint64` and bounded before it becomes an `int`. Read into an `int`, a
  # 64-bit length with its top bit set came out negative, passed every
  # "has the whole frame arrived?" comparison and reached `newString`, which
  # raised; the exception left the async handlers and ended the whole bridge
  # process, not only the connection that sent the frame.
  var payloadLen64 = uint64(lenField)
  if lenField == 126:
    if buf.len - start < headerLen + 2: return fpIncomplete
    payloadLen64 = (uint64(uint8(buf[start + 2])) shl 8) or
                   uint64(uint8(buf[start + 3]))
    headerLen += 2
  elif lenField == 127:
    if buf.len - start < headerLen + 8: return fpIncomplete
    payloadLen64 = 0
    for i in 0 ..< 8:
      payloadLen64 = (payloadLen64 shl 8) or uint64(uint8(buf[start + 2 + i]))
    headerLen += 8
  if (payloadLen64 and WsLengthMsb) != 0 or
     payloadLen64 > uint64(MaxWsFramePayload):
    return fpTooBig
  let payloadLen = int(payloadLen64)
  var maskKey: array[4, byte]
  if masked:
    if buf.len - start < headerLen + 4: return fpIncomplete
    for i in 0 ..< 4:
      maskKey[i] = byte(buf[start + headerLen + i])
    headerLen += 4
  if buf.len - start < headerLen + payloadLen: return fpIncomplete
  var payload = newString(payloadLen)
  for i in 0 ..< payloadLen:
    let raw = byte(buf[start + headerLen + i])
    payload[i] = char(if masked: raw xor maskKey[i mod 4] else: raw)
  out_msg = WsMessage(complete: true, opcode: opcode, payload: payload)
  off = start + headerLen + payloadLen
  fpFrame

proc feed*(d: var WsFrameDecoder; data: string) =
  ## Append `data` and queue every frame it completes. A refused frame
  ## (see `closeCode`) ends the stream: the frames before it stay queued,
  ## the bytes after it are dropped, and every later `feed` is ignored —
  ## they cannot be trusted to begin at a frame boundary.
  if d.refusedWith != 0:
    return
  if data.len > 0:
    d.buf.add(data)
  var off = 0
  while off < d.buf.len:
    var msg: WsMessage
    case tryParseFrame(d.buf, off, msg)
    of fpFrame:
      d.queue.add msg
    of fpIncomplete:
      break
    of fpTooBig:
      d.refusedWith = WsCloseMessageTooBig
      d.buf = ""
      return
    of fpProtocolError:
      d.refusedWith = WsCloseProtocolError
      d.buf = ""
      return
  if off > 0:
    if off >= d.buf.len:
      d.buf.setLen(0)
    else:
      d.buf = d.buf[off ..^ 1]

proc closeCode*(d: WsFrameDecoder): int =
  ## `0` while every frame so far has been accepted. Once a frame is refused,
  ## the status code to close the connection with:
  ##
  ##   * `WsCloseMessageTooBig` (1009) — its payload length over
  ##     `MaxWsFramePayload`, or its 64-bit length with the most significant
  ##     bit set;
  ##   * `WsCloseProtocolError` (1002) — an opcode outside
  ##     `WsDefinedOpcodes` (0x3-0x7, 0xB-0xF), or RSV1, RSV2 or RSV3 set.
  ##
  ## The decoder stays usable: `popMessage` still delivers the frames that
  ## came before the refused one. `feed` raises nothing for any input,
  ## because every header field that could fail a conversion (the opcode,
  ## the reserved bits, the length) is checked as an integer before it is
  ## converted.
  d.refusedWith

proc popMessage*(d: var WsFrameDecoder): WsMessage =
  if d.queue.len == 0:
    return WsMessage(complete: false)
  let m = d.queue[0]
  d.queue.delete(0)
  m
