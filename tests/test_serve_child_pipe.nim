## `child_pipe`: the pipes of a hosted app, read without waiting and
## written in full, on every system this library runs on.
##
## Real pipes and a real child process, no mocks. The child is this test
## program itself, started with an argument, so the suite needs no other
## program and runs on Windows as well.

import std/[asyncdispatch, asyncnet, base64, os, osproc, streams, strutils,
            times, unittest]

import isonim_tui_serve
import isonim_tui_serve/child_pipe

const
  ChildFlag = "--as-child"
  LimitMs = 20_000
    ## Bounds how long a failing run waits.
  Big = 300_000
    ## More than a pipe holds, so a write has to wait for the reader.
  Redraws = 400
  RedrawLen = 5000
    ## What the hosted app writes before it reads on: far more than a pipe
    ## holds, so the bridge has the paste in hand while it is written.

proc sumOf(data: string): int =
  for c in data: result = (result * 31 + ord(c)) mod 1_000_003

proc pasted(): string =
  for i in 0 ..< Big: result.add(char((i * 7 + i div 251) mod 256))

let
  key = encodePacket(PacketTypeInput, "k")
  paste = encodePacket(PacketTypeInput, pasted())

proc serveMain() {.async.} =
  ## The real server, whose hosted app is this program again.
  let server = newServer(ServeConfig(port: Port(0), launchApp:
    proc (): Process {.closure, gcsafe.} =
      startProcess(getAppFilename(), args = ["--as-child", "redraw"],
                   options = {})))
  server.listen()
  echo int(server.boundPort), " ", server.launchToken()
  stdout.flushFile()
  await server.acceptLoop()

proc childMain(mode: string) =
  ## What the child does; it ends at the end of its input.
  case mode
  of "quiet-then-echo":
    let line = stdin.readLine()
    stdout.write("got:" & line)
    stdout.flushFile()
    discard stdin.readAll()
  of "count":
    var got = newString(Big)
    got.setLen(stdin.readBuffer(addr got[0], got.len))
    stdout.write($got.len & ":" & $sumOf(got) & "\n")
  of "redraw":
    # A key press, a redraw, and only then the next input.
    var got = newString(key.len)
    discard stdin.readBuffer(addr got[0], got.len)
    for _ in 1 .. Redraws:
      stdout.write(encodePacket(PacketTypeDisplay, 'x'.repeat(RedrawLen)))
    stdout.flushFile()
    got.setLen(paste.len)
    got.setLen(stdin.readBuffer(addr got[0], got.len))
    stdout.write(encodePacket(PacketTypeDisplay, "sum:" & $sumOf(got)))
    stdout.flushFile()
    discard stdin.readAll()
  of "serve": waitFor serveMain()
  of "bytes":
    var all = ""
    for i in 0 .. 255: all.add(char(i))
    stdout.write(all)
  of "exit": discard
  of "sleep": sleep(LimitMs)
  else: quit(2)

if paramCount() == 2 and paramStr(1) == ChildFlag:
  childMain(paramStr(2))
  quit(0)

proc start(mode: string): Process =
  result = startProcess(getAppFilename(), args = [ChildFlag, mode],
                        options = {})
  makeWritable(result.inputHandle)

proc finish(p: Process) =
  p.terminate()
  discard p.waitForExit(LimitMs)
  p.close()

proc readUntil(p: Process; done: proc (s: string): bool):
    tuple[text: string, last: PipeState] =
  ## Everything read until `done`, the pipe closes, or the limit.
  let deadline = epochTime() + LimitMs / 1000
  var chunk = ""
  result.last = pipeEmpty
  while epochTime() < deadline:
    result.last = readAvailable(p.outputHandle, chunk)
    case result.last
    of pipeData:
      result.text.add(chunk)
      if done(result.text): return
    of pipeClosed: return
    of pipeEmpty: sleep(5)

proc writeUntil(p: Process; data: string): int =
  ## Write all of `data`, trying again while the pipe is full; how many
  ## bytes the child took before it closed or the limit passed.
  let deadline = epochTime() + LimitMs / 1000
  while result < data.len and epochTime() < deadline:
    let n = writeAvailable(p.inputHandle, data, result)
    if n < 0: return
    if n == 0: sleep(1)
    result += n

proc within[T](work: Future[T]; what: string): Future[T] {.async.} =
  doAssert await withTimeout(work, LimitMs), what & ": no answer"
  return work.read()

proc pasteDuringRedraw(port: int; token: string):
    Future[tuple[redraws: int, last: string]] {.async.} =
  ## Send a key press and a paste at once, and read what the app answers.
  let sock = newAsyncSocket(buffered = false)
  await sock.connect("127.0.0.1", Port(port))
  await sock.send("GET / HTTP/1.1\r\nHost: 127.0.0.1:" & $port & "\r\n" &
    "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " &
    encode("0123456789abcdef") & "\r\nSec-WebSocket-Protocol: " &
    launchTokenProtocolHeader(token) & "\r\nSec-WebSocket-Version: 13\r\n\r\n")
  while true:
    let line = await within(sock.recvLine(), "handshake")
    if line.len == 0 or line == "\r\n": break
  let mask = [1'u8, 2, 3, 4]
  let sent = sock.send(encodeWsClientFrame(wsOpBinary, key, mask) &
                       encodeWsClientFrame(wsOpBinary, paste, mask))
  var frames = initWsFrameDecoder()
  var packets = initPacketParser()
  while result.last.len == 0:
    let chunk = await within(sock.recv(65536), "the app's output stopped after " &
                             $result.redraws & " of " & $Redraws & " redraws")
    if chunk.len == 0: break
    frames.feed(chunk)
    while true:
      let msg = frames.popMessage()
      if not msg.complete: break
      packets.feedString(msg.payload)
      while packets.pendingPackets() > 0:
        let (ok, _, payload) = packets.pop()
        if not ok: break
        if payload.len == RedrawLen: inc result.redraws
        else: result.last = payload
  doAssert await withTimeout(sent, LimitMs), "the paste was not taken"
  sock.close()

suite "test_serve_child_pipe":
  test "test_read_does_not_wait_for_a_silent_child":
    let p = start("quiet-then-echo")
    makePollable(p.outputHandle)
    var chunk = "left over"
    let t0 = epochTime()
    for _ in 1 .. 20:
      check readAvailable(p.outputHandle, chunk) == pipeEmpty
      check chunk.len == 0
    check epochTime() - t0 < 5.0
    check writeUntil(p, "hello\n") == 6
    let r = readUntil(p, proc (s: string): bool = s.len >= 9)
    check r.text == "got:hello"
    check r.last == pipeData
    p.finish()

  test "test_every_byte_value_arrives_and_then_the_end":
    let p = start("bytes")
    makePollable(p.outputHandle)
    let r = readUntil(p, proc (s: string): bool = false)
    check r.text.len == 256
    for i in 0 ..< min(256, r.text.len): check ord(r.text[i]) == i
    check r.last == pipeClosed
    p.finish()

  test "test_read_takes_no_more_than_asked":
    let p = start("bytes")
    makePollable(p.outputHandle)
    var chunk = ""
    var all = ""
    let deadline = epochTime() + LimitMs / 1000
    while epochTime() < deadline:
      case readAvailable(p.outputHandle, chunk, 7)
      of pipeData:
        check chunk.len in 1 .. 7
        all.add(chunk)
      of pipeClosed: break
      of pipeEmpty: sleep(5)
    check all.len == 256
    p.finish()

  test "test_a_write_larger_than_the_pipe_arrives_whole":
    let p = start("count")
    makePollable(p.outputHandle)
    let data = pasted()
    check writeUntil(p, data) == Big
    let r = readUntil(p, proc (s: string): bool = '\n' in s)
    check r.text == $Big & ":" & $sumOf(data) & "\n"
    p.finish()

  test "test_a_write_does_not_wait_for_a_child_that_does_not_read":
    # This child never reads, so the pipe fills up.
    let p = start("sleep")
    let data = pasted()
    var taken = 0
    while true:
      let n = writeAvailable(p.inputHandle, data, taken)
      if n <= 0:
        check n == 0
        break
      taken += n
    check taken in 1 ..< Big
    p.kill()
    discard p.waitForExit(LimitMs)
    p.close()

  test "test_a_paste_while_the_app_redraws_arrives":
    # The server is a process of its own: if it stopped, this one would
    # still see that no answer comes.
    let server = startProcess(getAppFilename(), args = [ChildFlag, "serve"],
                              options = {})
    defer:
      server.kill()
      discard server.waitForExit(LimitMs)
      server.close()
    let where = server.outputStream.readLine().split(' ')
    let r = waitFor pasteDuringRedraw(parseInt(where[0]), where[1])
    check r.redraws == Redraws
    check r.last == "sum:" & $sumOf(paste)

  test "test_the_end_of_a_child_is_seen_by_the_reader":
    let p = start("exit")
    makePollable(p.outputHandle)
    let r = readUntil(p, proc (s: string): bool = false)
    check r.text.len == 0
    check r.last == pipeClosed
    p.finish()
