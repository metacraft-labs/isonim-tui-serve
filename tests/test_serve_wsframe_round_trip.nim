## test_serve_wsframe_round_trip — RFC 6455 codec round-trip.

import std/unittest
import isonim_tui_serve

suite "isonim-tui-serve: WebSocket framing":

  test "client→server masked frame decode":
    let mask: array[4, byte] = [byte 0xDE, 0xAD, 0xBE, 0xEF]
    let payload = "hello, websocket"
    let frame = encodeWsClientFrame(wsOpBinary, payload, mask)
    var dec = initWsFrameDecoder()
    dec.feed(frame)
    let msg = dec.popMessage()
    check msg.complete
    check msg.opcode == wsOpBinary
    check msg.payload == payload

  test "server→client unmasked frame round-trips":
    # Server-side encode produces an unmasked frame. Decoder accepts
    # both masked and unmasked because it inspects the MASK bit.
    let payload = "binary data " & $newSeq[char](200).len
    let frame = encodeWsBinaryFrame(payload)
    var dec = initWsFrameDecoder()
    dec.feed(frame)
    let msg = dec.popMessage()
    check msg.complete
    check msg.opcode == wsOpBinary
    check msg.payload == payload

  test "extended length 16-bit field":
    let payload = newString(200)  # > 125 → 2-byte length field
    let mask: array[4, byte] = [byte 1, 2, 3, 4]
    let frame = encodeWsClientFrame(wsOpBinary, payload, mask)
    var dec = initWsFrameDecoder()
    dec.feed(frame)
    let msg = dec.popMessage()
    check msg.complete
    check msg.payload.len == 200

  test "extended length 64-bit field":
    let payload = newString(70_000)  # > 65535 → 8-byte length field
    let mask: array[4, byte] = [byte 9, 8, 7, 6]
    let frame = encodeWsClientFrame(wsOpBinary, payload, mask)
    var dec = initWsFrameDecoder()
    dec.feed(frame)
    let msg = dec.popMessage()
    check msg.complete
    check msg.payload.len == 70_000

  test "fragmented stream feed":
    let payload = "fragmented"
    let mask: array[4, byte] = [byte 1, 2, 3, 4]
    let frame = encodeWsClientFrame(wsOpBinary, payload, mask)
    var dec = initWsFrameDecoder()
    # Feed 3 bytes at a time.
    var i = 0
    while i < frame.len:
      let j = min(i + 3, frame.len)
      dec.feed(frame[i ..< j])
      i = j
    let msg = dec.popMessage()
    check msg.complete
    check msg.payload == payload

  test "compute_accept_key against RFC 6455 sample":
    # RFC 6455 §1.3: dGhlIHNhbXBsZSBub25jZQ== → s3pPLMBiTxaQ9kYGzzhZRbK+xOo=
    check computeAcceptKey("dGhlIHNhbXBsZSBub25jZQ==") ==
      "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="

# ---------------------------------------------------------------------------
# The bytes on the wire, not only the round trip. The decoder accepts any
# length encoding and ignores FIN, so a round trip cannot see a server frame
# that a browser would refuse: RFC 6455 §5.2 requires FIN=1 on an unfragmented
# message and the MINIMAL length encoding (7 bits up to 125, 16 bits up to
# 65535, 64 bits above), big-endian.
# ---------------------------------------------------------------------------

proc header(frame: string; n: int): seq[int] =
  for i in 0 ..< n: result.add int(uint8(frame[i]))

proc masked(payload: string; mask: array[4, byte]): string =
  result = newString(payload.len)
  for i in 0 ..< payload.len:
    result[i] = char(uint8(payload[i]) xor mask[i mod 4])

proc decodeAll(bytes: string): seq[WsMessage] =
  var dec = initWsFrameDecoder()
  dec.feed(bytes)
  while true:
    let m = dec.popMessage()
    if not m.complete: break
    result.add m

suite "isonim-tui-serve: WebSocket frame bytes (RFC 6455 §5.2)":

  test "server frames carry FIN and the opcode in the first byte":
    check header(encodeWsBinaryFrame("x"), 1) == @[0x82]
    check header(encodeWsTextFrame("x"), 1) == @[0x81]
    check header(encodeWsFrame(wsOpClose, ""), 1) == @[0x88]
    check header(encodeWsFrame(wsOpPing, ""), 1) == @[0x89]
    check header(encodeWsFrame(wsOpPong, ""), 1) == @[0x8A]

  test "server frames use the minimal big-endian length encoding":
    # 125 is the largest 7-bit length; 126 is the first 16-bit one.
    let f125 = encodeWsBinaryFrame(newString(125))
    check header(f125, 2) == @[0x82, 125]
    check f125.len == 2 + 125
    let f126 = encodeWsBinaryFrame(newString(126))
    check header(f126, 4) == @[0x82, 126, 0x00, 126]
    check f126.len == 4 + 126
    let f300 = encodeWsBinaryFrame(newString(0x012C))
    check header(f300, 4) == @[0x82, 126, 0x01, 0x2C]
    # 65535 is the largest 16-bit length; 65536 is the first 64-bit one.
    let f65535 = encodeWsBinaryFrame(newString(65535))
    check header(f65535, 4) == @[0x82, 126, 0xFF, 0xFF]
    check f65535.len == 4 + 65535
    let f65536 = encodeWsBinaryFrame(newString(65536))
    check header(f65536, 10) == @[0x82, 127, 0, 0, 0, 0, 0, 0x01, 0x00, 0x00]
    check f65536.len == 10 + 65536
    let f70000 = encodeWsBinaryFrame(newString(70_000))
    check header(f70000, 10) == @[0x82, 127, 0, 0, 0, 0, 0, 0x01, 0x11, 0x70]

  test "client frames set MASK, use the minimal length encoding and mask every byte":
    let mask: array[4, byte] = [byte 0x11, 0x22, 0x33, 0x44]
    let short = encodeWsClientFrame(wsOpBinary, "abcdef", mask)
    check header(short, 6) == @[0x82, 0x80 or 6, 0x11, 0x22, 0x33, 0x44]
    check short[6 .. ^1] == masked("abcdef", mask)
    let f126 = encodeWsClientFrame(wsOpBinary, newString(126), mask)
    check header(f126, 4) == @[0x82, 0x80 or 126, 0x00, 126]
    let f65535 = encodeWsClientFrame(wsOpText, newString(65535), mask)
    check header(f65535, 4) == @[0x81, 0x80 or 126, 0xFF, 0xFF]
    let f65536 = encodeWsClientFrame(wsOpBinary, newString(65536), mask)
    check header(f65536, 10) ==
      @[0x82, 0x80 or 127, 0, 0, 0, 0, 0, 0x01, 0x00, 0x00]
    check f65536[10 .. 13] == "\x11\x22\x33\x44"

  test "every opcode survives the decoder":
    let mask: array[4, byte] = [byte 5, 6, 7, 8]
    for op in [wsOpText, wsOpBinary, wsOpClose, wsOpPing, wsOpPong]:
      let msgs = decodeAll(encodeWsClientFrame(op, "p", mask))
      check msgs.len == 1
      check msgs[0].opcode == op
      check msgs[0].payload == "p"

  test "a hand-built masked frame decodes with the key's four bytes in turn":
    # Built byte by byte from RFC 6455 §5.3, independent of the encoder.
    let key = [byte 0x37, 0xFA, 0x21, 0x3D]
    let frame = "\x81\x85\x37\xFA\x21\x3D" & masked("Hello", key)
    let msgs = decodeAll(frame)
    check msgs.len == 1
    check msgs[0].opcode == wsOpText
    check msgs[0].payload == "Hello"
    # A 16-bit and a 64-bit length, hand-built.
    var body = newString(300)
    for i in 0 ..< body.len: body[i] = char(i mod 251)
    let f16 = "\x82\xFE\x01\x2C\x01\x02\x03\x04" &
              masked(body, [byte 1, 2, 3, 4])
    check decodeAll(f16)[0].payload == body
    let f64 = "\x82\xFF\x00\x00\x00\x00\x00\x00\x01\x2C\x01\x02\x03\x04" &
              masked(body, [byte 1, 2, 3, 4])
    check decodeAll(f64)[0].payload == body

  test "several frames in one feed come out in order, each once":
    let mask: array[4, byte] = [byte 9, 9, 9, 9]
    let bytes = encodeWsClientFrame(wsOpBinary, "first", mask) &
                encodeWsClientFrame(wsOpText, "second", mask) &
                encodeWsClientFrame(wsOpBinary, "third", mask)
    var dec = initWsFrameDecoder()
    dec.feed(bytes)
    var got: seq[string] = @[]
    while true:
      let m = dec.popMessage()
      if not m.complete: break
      got.add m.payload
    check got == @["first", "second", "third"]
    check not dec.popMessage().complete

  test "an empty decoder has no message":
    var dec = initWsFrameDecoder()
    check not dec.popMessage().complete
    dec.feed("")
    check not dec.popMessage().complete

  test "a frame followed by part of the next keeps only the unread part":
    let mask: array[4, byte] = [byte 1, 2, 3, 4]
    let a = encodeWsClientFrame(wsOpBinary, "alpha", mask)
    let b = encodeWsClientFrame(wsOpBinary, "bravo", mask)
    var dec = initWsFrameDecoder()
    dec.feed(a & b[0 ..< 3])
    let first = dec.popMessage()
    check first.complete and first.payload == "alpha"
    check not dec.popMessage().complete
    dec.feed(b[3 .. ^1])
    let second = dec.popMessage()
    check second.complete and second.payload == "bravo"
    check not dec.popMessage().complete

  test "a frame fed one byte at a time completes only on its last byte":
    # Every header shape: 7-bit, 16-bit and 64-bit lengths, each masked.
    let mask: array[4, byte] = [byte 0xA1, 0xB2, 0xC3, 0xD4]
    for size in [5, 300, 70_000]:
      var payload = newString(size)
      for i in 0 ..< size: payload[i] = char(i mod 256)
      let frame = encodeWsClientFrame(wsOpBinary, payload, mask)
      var dec = initWsFrameDecoder()
      var early = 0
      for i in 0 ..< frame.len - 1:
        dec.feed(frame[i .. i])
        if i < 16 and dec.popMessage().complete: inc early
      check early == 0
      dec.feed(frame[^1 .. ^1])
      let m = dec.popMessage()
      check m.complete
      check m.payload == payload

# ---------------------------------------------------------------------------
# The bounded frame length. RFC 6455 §5.2 makes the 64-bit length an UNSIGNED
# integer whose most significant bit MUST be 0. Read into an `int`, such a
# length came out negative, passed the "has the whole frame arrived?" check
# and reached `newString`, which raised out of `feed` — and in the bridge that
# exception ended the whole server process. The decoder now refuses that
# frame, and any frame over `MaxWsFramePayload`, from its header alone, with
# close code 1009; it raises nothing and keeps the frames that came before.
# ---------------------------------------------------------------------------

proc lengthHeader(len64: uint64): string =
  ## A masked binary frame header with a 64-bit length field — the bytes a
  ## client sends before any payload.
  result = "\x82\xFF"
  for shift in countdown(7, 0):
    result.add char((len64 shr (shift * 8)) and 0xFF)
  result.add "\x01\x02\x03\x04"

suite "isonim-tui-serve: WebSocket frame length bounds":

  test "the stated maximum and close code":
    check MaxWsFramePayload == 1_048_576
    check WsCloseMessageTooBig == 1009
    check encodeWsCloseFrame(WsCloseMessageTooBig) == "\x88\x02\x03\xF1"

  test "a 127-length frame with the top bit set is refused with 1009":
    var dec = initWsFrameDecoder()
    dec.feed(lengthHeader(0x8000_0000_0000_0000'u64))
    check dec.closeCode == WsCloseMessageTooBig
    check not dec.popMessage().complete

  test "every length with the top bit set is refused, the largest too":
    for len64 in [0x8000_0000_0000_0000'u64, 0x8000_0000_0000_0005'u64,
                  0xFFFF_FFFF_FFFF_FFFF'u64]:
      var dec = initWsFrameDecoder()
      dec.feed(lengthHeader(len64))
      check dec.closeCode == 1009
      check not dec.popMessage().complete

  test "a frame over the maximum is refused with 1009":
    for len64 in [uint64(MaxWsFramePayload) + 1, 0x7FFF_FFFF_FFFF_FFFF'u64]:
      var dec = initWsFrameDecoder()
      dec.feed(lengthHeader(len64))
      check dec.closeCode == 1009
      check not dec.popMessage().complete

  test "the decoder survives a refusal: later bytes are ignored":
    let mask: array[4, byte] = [byte 1, 2, 3, 4]
    var dec = initWsFrameDecoder()
    dec.feed(lengthHeader(0x8000_0000_0000_0000'u64))
    dec.feed(encodeWsClientFrame(wsOpBinary, "after", mask))
    dec.feed("")
    check not dec.popMessage().complete
    check dec.closeCode == 1009

  test "the frames before a refused one are still delivered, in order":
    let mask: array[4, byte] = [byte 9, 8, 7, 6]
    var dec = initWsFrameDecoder()
    dec.feed(encodeWsClientFrame(wsOpBinary, "first", mask) &
             encodeWsClientFrame(wsOpText, "second", mask) &
             lengthHeader(uint64(MaxWsFramePayload) + 1) &
             encodeWsClientFrame(wsOpBinary, "third", mask))
    check dec.closeCode == 1009
    let a = dec.popMessage()
    let b = dec.popMessage()
    check a.complete and a.payload == "first"
    check b.complete and b.payload == "second"
    check not dec.popMessage().complete

  test "the refusal comes from the length field, before mask and payload":
    # Byte by byte: nothing is decided until the eighth length byte arrives,
    # and the four mask bytes are not needed.
    let header = lengthHeader(0x8000_0000_0000_0000'u64)
    var dec = initWsFrameDecoder()
    for i in 0 ..< 9:
      dec.feed(header[i .. i])
      check dec.closeCode == 0
    dec.feed(header[9 .. 9])
    check dec.closeCode == 1009

  test "a normal frame still parses (the control)":
    let mask: array[4, byte] = [byte 0x37, 0xFA, 0x21, 0x3D]
    var dec = initWsFrameDecoder()
    dec.feed(encodeWsClientFrame(wsOpBinary, "hello", mask))
    let m = dec.popMessage()
    check m.complete
    check m.payload == "hello"
    check dec.closeCode == 0

  test "a frame of exactly the maximum still parses":
    var payload = newString(MaxWsFramePayload)
    for i in 0 ..< payload.len: payload[i] = char(i mod 253)
    let mask: array[4, byte] = [byte 0xA1, 0xB2, 0xC3, 0xD4]
    let frame = encodeWsClientFrame(wsOpBinary, payload, mask)
    var dec = initWsFrameDecoder()
    dec.feed(frame[0 ..< 10])
    check dec.closeCode == 0
    dec.feed(frame[10 .. ^1])
    let m = dec.popMessage()
    check m.complete
    check m.payload == payload
    check dec.closeCode == 0

# ---------------------------------------------------------------------------
# Undefined opcodes and reserved bits. RFC 6455 §5.2 defines six opcodes
# (0x0, 0x1, 0x2, 0x8, 0x9, 0xA), reserves the other ten, and requires RSV1,
# RSV2 and RSV3 to be 0 unless an extension was negotiated (none is here); a
# frame that breaks either rule fails the connection. The opcode nibble used
# to be converted straight to `WsOpcode`: for 0xB-0xF that conversion raised a
# RangeDefect out of `feed` (the range check stays on in -d:release), and
# 0x3-0x7 fell into the enum's holes and passed as frames. The decoder now
# refuses both, and a reserved bit, from the first byte with close code 1002,
# raises nothing and keeps the frames that came before.
# ---------------------------------------------------------------------------

proc rawFrame(b0: int; payload: string): string =
  ## A masked frame with first byte `b0`, built byte by byte, independent of
  ## the encoder (which cannot express an undefined opcode or a reserved bit).
  let key = [byte 0x5A, 0x01, 0xC3, 0x7E]
  result = char(b0) & char(0x80 or payload.len)
  for b in key: result.add char(b)
  result.add masked(payload, key)

proc feedRaised(dec: var WsFrameDecoder; bytes: string): string =
  ## `""` when `feed` returns, else the name of what it raised — so a raise
  ## is reported as a failed check naming the exception, per input.
  try:
    dec.feed(bytes)
  except CatchableError, Defect:
    result = $getCurrentException().name

proc drain(dec: var WsFrameDecoder): seq[WsMessage] =
  while true:
    let m = dec.popMessage()
    if not m.complete: break
    result.add m

const DefinedNibbles = [0x0, 0x1, 0x2, 0x8, 0x9, 0xA]

suite "isonim-tui-serve: WebSocket opcodes and reserved bits":

  test "the stated close code":
    check WsCloseProtocolError == 1002
    check encodeWsCloseFrame(WsCloseProtocolError) == "\x88\x02\x03\xEA"

  test "every one of the 16 opcode nibbles: defined decode, undefined refused with 1002":
    let mask: array[4, byte] = [byte 3, 1, 4, 1]
    for nibble in 0x0 .. 0xF:
      let before = encodeWsClientFrame(wsOpBinary, "before", mask)
      let after = encodeWsClientFrame(wsOpBinary, "after", mask)
      var dec = initWsFrameDecoder()
      let raised = dec.feedRaised(before & rawFrame(0x80 or nibble, "op") &
                                  after)
      checkpoint "opcode nibble " & $nibble
      check raised == ""
      let msgs = dec.drain()
      if nibble in DefinedNibbles:
        # Decodes exactly as before: all three frames, the middle one with
        # its opcode and payload, and no refusal.
        check dec.closeCode == 0
        check msgs.len == 3
        if msgs.len == 3:
          check ord(msgs[1].opcode) == nibble
          check msgs[1].payload == "op"
          check msgs[0].payload == "before"
          check msgs[2].payload == "after"
      else:
        # Refused with 1002: the frame before it is delivered; neither the
        # refused frame nor anything after it is.
        check dec.closeCode == WsCloseProtocolError
        check msgs.len == 1
        if msgs.len == 1:
          check msgs[0].payload == "before"
        check dec.feedRaised(after) == ""
        check not dec.popMessage().complete
        check dec.closeCode == WsCloseProtocolError

  test "an undefined opcode is refused from the first byte alone":
    for nibble in [0x3, 0x7, 0xB, 0xF]:
      var dec = initWsFrameDecoder()
      check dec.feedRaised($char(0x80 or nibble)) == ""
      check dec.closeCode == WsCloseProtocolError
    var ok = initWsFrameDecoder()
    check ok.feedRaised("\x82") == ""
    check ok.closeCode == 0

  test "each reserved bit, and all three, is refused with 1002":
    for rsv in [0x40, 0x20, 0x10, 0x70]:
      for nibble in DefinedNibbles:
        var dec = initWsFrameDecoder()
        checkpoint "rsv " & $rsv & " opcode " & $nibble
        check dec.feedRaised(rawFrame(0x80 or rsv or nibble, "x")) == ""
        check dec.closeCode == WsCloseProtocolError
        check not dec.popMessage().complete

  test "a reserved bit refuses the stream after the frames before it":
    let mask: array[4, byte] = [byte 7, 7, 7, 7]
    var dec = initWsFrameDecoder()
    check dec.feedRaised(encodeWsClientFrame(wsOpText, "kept", mask) &
                         rawFrame(0xC2, "compressed?") &
                         encodeWsClientFrame(wsOpBinary, "dropped", mask)) == ""
    check dec.closeCode == WsCloseProtocolError
    let msgs = dec.drain()
    check msgs.len == 1
    if msgs.len == 1:
      check msgs[0].payload == "kept"

  test "every possible first byte: never raises, refused exactly when RFC 6455 says":
    # All 256 values: FIN either way, every RSV combination, every nibble.
    var refused = 0
    for b0 in 0 .. 255:
      var dec = initWsFrameDecoder()
      checkpoint "first byte " & $b0
      check dec.feedRaised(rawFrame(b0, "z")) == ""
      let expectRefused = (b0 and 0x70) != 0 or
                          (b0 and 0x0F) notin DefinedNibbles
      if expectRefused:
        inc refused
        check dec.closeCode == WsCloseProtocolError
        check not dec.popMessage().complete
      else:
        check dec.closeCode == 0
        let m = dec.popMessage()
        check m.complete and m.payload == "z"
    # 2 FIN values x (8 RSV x 16 nibbles - 1 clear RSV x 6 defined) = 244.
    check refused == 244
