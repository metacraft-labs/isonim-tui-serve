## test_serve_packet_framing — packet codec round-trip.
##
## Round-trip a representative packet sequence through encode + parse;
## the decoded `(kind, payload)` pairs must match what was encoded.
## Exercises partial-buffer carry-over by feeding the parser in
## prime-sized chunks.

import std/unittest
import isonim_tui_serve

suite "isonim-tui-serve: packet codec":

  test "encode + parse round-trip across chunked feeds":
    var p = initPacketParser()
    let pkts = @[
      ('D', "hello world"),
      ('M', "resize|80|24"),
      ('P', "key|enter|0|"),
      ('D', ""),
      ('P', "key|a|97|"),
      ('M', "ping"),
    ]
    var combined = ""
    for (k, v) in pkts:
      combined.add encodePacket(k, v)
    # Feed in 7-byte chunks to exercise partial-packet boundary handling.
    var i = 0
    while i < combined.len:
      let j = min(i + 7, combined.len)
      p.feedString(combined[i ..< j])
      i = j
    check p.pendingPackets() == pkts.len
    var decoded: seq[(char, string)] = @[]
    while p.pendingPackets() > 0:
      let (ok, kind, payload) = p.pop()
      check ok
      decoded.add (kind, payload)
    check decoded == pkts

  test "empty payload still produces a packet":
    var p = initPacketParser()
    p.feedString(encodePacket('D', ""))
    let (ok, kind, payload) = p.pop()
    check ok
    check kind == 'D'
    check payload == ""

  test "large payload survives chunking":
    var p = initPacketParser()
    var big = newString(50_000)
    for i in 0 ..< big.len: big[i] = char((i mod 95) + 32)
    let pkt = encodePacket('D', big)
    # Feed one byte at a time.
    for ch in pkt:
      p.feedString($ch)
    let (ok, kind, payload) = p.pop()
    check ok
    check kind == 'D'
    check payload == big

# ---------------------------------------------------------------------------
# The header bytes themselves. The round trip above is blind to an encoder
# and a parser that agree with each other but not with the wire shape the
# packet driver speaks: one byte of kind, then the payload length as FOUR
# big-endian bytes. Hand-built headers pin each of the four bytes.
# ---------------------------------------------------------------------------

proc hdr(kind: char; b1, b2, b3, b4: int): string =
  kind & char(b1) & char(b2) & char(b3) & char(b4)

suite "isonim-tui-serve: packet header bytes":

  test "the encoder writes kind, then the length as four big-endian bytes":
    check encodePacket('M', "") == hdr('M', 0, 0, 0, 0)
    check encodePacket('P', "x") == hdr('P', 0, 0, 0, 1) & "x"
    check encodePacket('D', "hello") == hdr('D', 0, 0, 0, 5) & "hello"
    let p300 = encodePacket('D', newString(0x012C))
    check p300[0 .. 4] == hdr('D', 0, 0, 0x01, 0x2C)
    check p300.len == 5 + 0x012C
    let p70k = encodePacket('M', newString(0x011170))
    check p70k[0 .. 4] == hdr('M', 0, 0x01, 0x11, 0x70)

  test "the encoder writes the most significant length byte":
    # 0x01000003 bytes: the only payload size that sets the first length
    # byte is one of 16 MiB or more.
    let big = newString(0x01000003)
    let pkt = encodePacket('D', big)
    check pkt[0 .. 4] == hdr('D', 0x01, 0x00, 0x00, 0x03)
    check pkt.len == 5 + big.len

  test "a one-byte payload is carried, both ways":
    let pkt = encodePacket('P', "z")
    check pkt[5] == 'z'
    var p = initPacketParser()
    p.feedString(hdr('P', 0, 0, 0, 1) & "q")
    let (ok, kind, payload) = p.pop()
    check ok
    check kind == 'P'
    check payload == "q"

  test "the parser reads each of the four length bytes at its weight":
    # Byte 4: weight 1. Byte 3: weight 256.
    var p = initPacketParser()
    p.feedString(hdr('M', 0, 0, 0x01, 0x00) & newString(256))
    check p.pendingPackets() == 1
    check p.pop()[2].len == 256
    # Byte 2: weight 65536. One byte short of complete is no packet; the
    # last byte completes it.
    p = initPacketParser()
    let body = newString(0x010000)
    p.feedString(hdr('D', 0, 0x01, 0x00, 0x00) & body[0 ..< ^1])
    check p.pendingPackets() == 0
    p.feedString(body[^1 .. ^1])
    check p.pendingPackets() == 1
    check p.pop()[2].len == 0x010000
    # Byte 1: weight 16 MiB. 64 KiB of payload is nowhere near enough, so
    # the packet stays pending.
    p = initPacketParser()
    p.feedString(hdr('D', 0x01, 0, 0, 0) & newString(0x010000))
    check p.pendingPackets() == 0

  test "a header alone, or a short one, is not a packet":
    var p = initPacketParser()
    p.feedString("D\x00\x00")
    check p.pendingPackets() == 0
    p.feedString("\x00")
    check p.pendingPackets() == 0
    p.feedString("\x02")
    check p.pendingPackets() == 0
    p.feedString("a")
    check p.pendingPackets() == 0
    p.feedString("b")
    check p.pendingPackets() == 1
    check p.pop() == (true, 'D', "ab")

  test "every kind byte is kept, and packets come out in order":
    var p = initPacketParser()
    p.feedString(encodePacket('M', "one") & encodePacket('P', "two") &
                 encodePacket('D', "three") & encodePacket('M', ""))
    check p.pendingPackets() == 4
    check p.pop() == (true, 'M', "one")
    check p.pendingPackets() == 3
    check p.pop() == (true, 'P', "two")
    check p.pop() == (true, 'D', "three")
    check p.pop() == (true, 'M', "")
    check p.pendingPackets() == 0

  test "an empty parser pops nothing":
    var p = initPacketParser()
    check p.pendingPackets() == 0
    let (ok, _, payload) = p.pop()
    check not ok
    check payload == ""
    p.feedString(encodePacket('D', "only"))
    check p.pop()[0]
    check not p.pop()[0]
