## test_serve_launch_token — the launch token on the WebSocket upgrade.
##
## The claims, against a server bound with `Port(0)`:
##
##   1. An upgrade that presents no launch token is answered `401` before
##      the protocol switch, and the hosted app is not started: no
##      `Sec-WebSocket-Protocol` header at all, and one that offers only
##      `isonim-tui-serve`.
##   2. An upgrade that presents a wrong token is answered `401` the same
##      way: one character changed, a prefix, the token with a character
##      added, another server's token, the token in another letter case,
##      the empty token, and two token entries of which one is right.
##   3. An upgrade that presents this server's `launchToken` completes the
##      handshake, selects `isonim-tui-serve`, starts the app, and does not
##      echo the token. It is accepted with or without a matching `Origin`.
##   4. The token is 64 lowercase hex digits (256 bits), differs between
##      two servers, and is in neither the page nor any reply.
##   5. `authCheck` and the `Origin` check still decide first: a foreign
##      `Origin` with the right token is a 403, `authCheck` rejecting with
##      the right token is a 403, and `authCheck` admitting without the
##      token is a 401.
##   6. `launchTokenMatches` is an exact comparison.
##   7. The command line: the listening line and every byte it writes to a
##      pipe are token-free; `--token-file <path>` writes the token, mode
##      0600, before the listening line, and removes it on SIGTERM; it
##      refuses an existing path and a symlink; `--token-file` without a
##      path uses `$XDG_RUNTIME_DIR` and refuses to start without it; an
##      upgrade with the file's token succeeds and one without it is
##      refused; on a terminal the page URL with `#token=` is printed, and
##      `--no-print-url` suppresses it.
##   8. The token file is removed on SIGHUP, SIGQUIT and SIGINT as well. A
##      token file left by a server that was killed outright is replaced
##      by the next launch with a new file (another inode), never written
##      into; one held by a running server is not, and neither is a
##      symlink to one. The file is mode 0600 even under umask 0, and a
##      refused launch leaves no temporary file beside the path. A plain
##      file that is not exactly a token (another length, upper case, no
##      newline, a token with more after it) is refused and left byte for
##      byte as it was. A server removes only its own file: when another
##      file has been put at the path since, SIGTERM and
##      `removeLaunchTokenFile` leave that file in place.
##  10. The library installs no signal handler unless asked:
##      `publishLaunchToken` without `onSignals` leaves SIGTERM, SIGINT,
##      SIGHUP and SIGQUIT as they were; `removeLaunchTokenFile` removes
##      the file.
##   9. The reference page loads each third-party script and stylesheet
##      from an exact version with a `sha384` integrity hash and
##      `crossorigin="anonymous"`, and exposes the offered subprotocols
##      to scripts only when the page runs with its test hooks enabled.
##
## Real stack, no mocks: the production server in-process, the CLI built
## from `src/` as a subprocess, real sockets, a real pseudo-terminal, and
## `cat` as the hosted app.

import std/[asyncdispatch, asynchttpserver, asyncnet, base64, nativesockets,
            net, os, osproc, posix, streams, strtabs, strutils, times,
            unittest]

import isonim_tui_serve

const
  ReplyTimeoutMs = 10_000
    ## Bounds how long a failing run waits; the healthy path answers at once.

  RepoRoot = currentSourcePath().parentDir.parentDir

  CliBinary = RepoRoot / "tests" / "test_serve_launch_token_cli"
    ## Matches the `tests/test_*` ignore pattern, like the other compiled
    ## test binaries.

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

type
  Count = ref object
    launches: int
    checks: int
    allow: bool

proc countingLauncher(count: Count): AppLauncher =
  result = proc (): Process {.closure, gcsafe.} =
    inc count.launches
    {.cast(gcsafe).}:
      startProcess("cat", options = {poUsePath})

proc baseConfig(count: Count): ServeConfig =
  ServeConfig(
    port: Port(0),
    address: "127.0.0.1",
    staticFiles: @[StaticFile(path: "/index.html", mime: "text/plain",
                              body: "served")],
    launchApp: countingLauncher(count))

proc configWithAuth(count: Count): ServeConfig =
  ## Built here, not in a test body, so the closure is gc-safe.
  result = baseConfig(count)
  result.authCheck = proc (req: Request): bool {.closure, gcsafe.} =
    inc count.checks
    count.allow

proc startServer(cfg: ServeConfig): Server =
  result = newServer(cfg)
  result.listen()
  asyncCheck runAcceptLoop(result)

proc recvSome(fd: AsyncFD): Future[string] {.async.} =
  var buf = newString(4096)
  let n = await asyncdispatch.recvInto(fd, addr buf[0], buf.len)
  buf.setLen(max(n, 0))
  result = buf

proc exchange(port: Port; request: string;
              untilClose = false): Future[string] {.async.} =
  ## Send `request`; return the reply through the end of its header, or
  ## through EOF when `untilClose`.
  let sock = newAsyncSocket()
  await sock.connect("127.0.0.1", port)
  await sock.send(request)
  let fd = AsyncFD(getFd(sock))
  var resp = ""
  while untilClose or "\r\n\r\n" notin resp:
    let chunk = recvSome(fd)
    if not await withTimeout(chunk, ReplyTimeoutMs):
      chunk.callback = proc () = discard
      break
    let data = chunk.read()
    if data.len == 0:
      break
    resp.add(data)
  sock.close()
  result = resp

proc statusLine(resp: string): string =
  let nl = resp.find("\r\n")
  if nl >= 0: resp[0 ..< nl] else: resp

proc upgradeRequest(port: Port; protocolLines: seq[string];
                    origin = ""): string =
  ## An upgrade with one `Sec-WebSocket-Protocol` line per entry of
  ## `protocolLines` (none when empty).
  result = "GET / HTTP/1.1\r\nHost: 127.0.0.1:" & $int(port) & "\r\n" &
    "Upgrade: websocket\r\nConnection: Upgrade\r\n" &
    "Sec-WebSocket-Key: " & encode("0123456789abcdef") & "\r\n" &
    "Sec-WebSocket-Version: 13\r\n"
  for line in protocolLines:
    result.add("Sec-WebSocket-Protocol: " & line & "\r\n")
  if origin.len > 0:
    result.add("Origin: " & origin & "\r\n")
  result.add("\r\n")

proc upgrade(port: Port; protocolLines: seq[string]; origin = ""): string =
  waitFor exchange(port, upgradeRequest(port, protocolLines, origin))

proc withToken(token: string): seq[string] =
  @[launchTokenProtocolHeader(token)]

proc flipped(token: string; at: int): string =
  ## `token` with the hex digit at `at` changed to a different one.
  result = token
  result[at] = if token[at] == '0': '1' else: '0'

proc isLowerHex(s: string): bool =
  for c in s:
    if c notin {'0'..'9', 'a'..'f'}: return false
  true

proc containsHexRun(s: string; n: int): bool =
  ## Whether `s` holds `n` consecutive lowercase hex digits.
  var run = 0
  for c in s:
    if c in {'0'..'9', 'a'..'f'}:
      inc run
      if run >= n: return true
    else:
      run = 0
  false

proc waitForLaunches(count: Count; n: int) =
  let deadline = epochTime() + float(ReplyTimeoutMs) / 1000.0
  while count.launches < n and epochTime() < deadline:
    pumpDispatcher(20)

# --- The CLI -----------------------------------------------------------------

proc newestSourceTime(): times.Time =
  result = getLastModificationTime(RepoRoot / "src" / "isonim_tui_serve.nim")
  for f in walkDirRec(RepoRoot / "src"):
    let t = getLastModificationTime(f)
    if t > result: result = t

proc cliBinary(): string =
  ## The CLI compiled from this checkout's `src/`, rebuilt whenever a source
  ## file is newer than the binary.
  if not fileExists(CliBinary) or
     newestSourceTime() > getLastModificationTime(CliBinary):
    let cmd = "nim c -d:release --threads:on --hints:off --warnings:off " &
              "--path:" & RepoRoot / "src" & " -o:" & CliBinary & " " &
              RepoRoot / "src" / "isonim_tui_serve.nim"
    let exit = execShellCmd(cmd)
    doAssert exit == 0, "failed to build the CLI: " & cmd
  CliBinary

proc scratchDir(name: string): string =
  result = getTempDir() / ("isonim-tui-serve-launch-token-" &
                           $getCurrentProcessId() & "-" & name)
  removeDir(result)
  createDir(result)

proc envWith(key, value: string; drop = ""): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    if k != drop: result[k] = v
  if key.len > 0: result[key] = value

proc portOf(listeningLine: string): Port =
  Port(parseInt(listeningLine.rsplit(':', 1)[1]))

proc stopAndCollect(p: Process): string =
  ## SIGTERM the CLI (a process this test started), reap it, and return
  ## everything it wrote after what the caller already read.
  p.terminate()
  discard p.waitForExit(ReplyTimeoutMs)
  result = p.outputStream.readAll()
  p.close()

proc runCliToExit(args: openArray[string];
                  env: StringTableRef = nil): tuple[output: string,
                                                    exitCode: int] =
  let p = startProcess(cliBinary(), args = args, env = env,
                       options = {poStdErrToStdOut})
  let deadline = epochTime() + float(ReplyTimeoutMs) / 1000.0
  var code = p.peekExitCode()
  while code == -1 and epochTime() < deadline:
    sleep(20)
    code = p.peekExitCode()
  if code == -1:
    p.terminate()
    discard p.waitForExit()
    code = 0
  result = (p.outputStream.readAll(), code)
  p.close()

proc cSigaction(sig: cint; act, old: ptr Sigaction): cint {.
    importc: "sigaction", header: "<signal.h>".}

proc querySigaction(sig: cint; old: ptr Sigaction): cint =
  ## `sigaction(sig, NULL, old)`: read the disposition without changing it.
  cSigaction(sig, nil, old)

proc inodeOf(path: string): Ino =
  var st: Stat
  doAssert stat(path.cstring, st) == 0
  st.st_ino

proc noTemporaryFiles(dir: string): bool =
  ## Whether `dir` holds no `*.tmp` file a token file write left behind.
  for f in walkDir(dir):
    if f.path.endsWith(".tmp"): return false
  true

proc fileMode(path: string): int =
  var st: Stat
  doAssert stat(path.cstring, st) == 0, path
  int(st.st_mode) and 0o777

# --- A pseudo-terminal -------------------------------------------------------

proc posix_openpt(flags: cint): cint {.importc, header: "<stdlib.h>".}
proc grantpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
proc unlockpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
proc ptsname(fd: cint): cstring {.importc, header: "<stdlib.h>".}

proc runOnTerminal(args: seq[string]; want, tokenPath: string;
                   timeoutMs: int): tuple[output, token: string] =
  ## Run the CLI with a pseudo-terminal as its stdin, stdout and stderr;
  ## return what it wrote until `want` arrived (and a little after), or
  ## until `timeoutMs`, and the token `tokenPath` held while it ran. The
  ## child is this test's own, and is terminated and reaped before
  ## returning.
  let master = posix_openpt(O_RDWR or O_NOCTTY)
  doAssert master >= 0, "posix_openpt"
  doAssert grantpt(master) == 0 and unlockpt(master) == 0
  let slaveName = $ptsname(master)
  let exe = cliBinary()
  var argv = @[exe] & args
  let cargv = allocCStringArray(argv)
  let pid = fork()
  doAssert pid >= 0, "fork"
  if pid == 0:
    discard setsid()
    let slave = posix.open(slaveName.cstring, O_RDWR)
    if slave < 0: exitnow(126)
    discard dup2(slave, 0)
    discard dup2(slave, 1)
    discard dup2(slave, 2)
    if slave > 2: discard posix.close(slave)
    discard posix.close(master)
    discard execv(exe.cstring, cargv)
    exitnow(127)
  deallocCStringArray(cargv)
  let flags = fcntl(master, F_GETFL, 0)
  discard fcntl(master, F_SETFL, flags or O_NONBLOCK)
  let deadline = epochTime() + float(timeoutMs) / 1000.0
  var sawAt = 0.0
  var buf: array[4096, char]
  while epochTime() < deadline:
    let n = posix.read(master, addr buf[0], buf.len)
    if n > 0:
      for i in 0 ..< int(n): result.output.add(buf[i])
      if sawAt == 0.0 and want in result.output:
        sawAt = epochTime()
        if fileExists(tokenPath):
          result.token = readFile(tokenPath).strip()
    elif n == 0:
      break
    else:
      let e = cint(osLastError())
      if e != EAGAIN and e != EWOULDBLOCK and e != EINTR:
        break # EIO: the terminal's other end closed
      sleep(20)
    if sawAt > 0.0 and epochTime() - sawAt > 0.3:
      break
  discard posix.kill(pid, SIGTERM)
  var status: cint
  discard waitpid(pid, status, 0)
  discard posix.close(master)

when not defined(windows):
  # The child mode of `test_serve_token_file_removal_leaves_a_successors_file`:
  # publish, put another file at the path, then remove.
  if paramCount() == 2 and paramStr(1) == "--publish-replace-remove":
    let path = paramStr(2)
    publishLaunchToken(path, 'e'.repeat(2 * LaunchTokenBytes))
    removeFile(path)
    writeFile(path, 'd'.repeat(2 * LaunchTokenBytes) & "\n")
    removeLaunchTokenFile()
    echo "replaced"
    quit(0)

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

suite "isonim-tui-serve: a connection needs the launch token":

  test "test_serve_upgrade_without_launch_token_is_refused":
    when defined(windows):
      skip()
    else:
      let count = Count()
      let server = startServer(baseConfig(count))
      try:
        let port = server.boundPort()
        for lines in [newSeq[string](), @[BridgeSubprotocol], @[""]]:
          checkpoint("Sec-WebSocket-Protocol lines: " & $lines)
          let resp = upgrade(port, lines)
          checkpoint("answered: " & statusLine(resp))
          check resp.startsWith("HTTP/1.1 401")
          check "Sec-WebSocket-Accept" notin resp
        pumpDispatcher(100)
        check count.launches == 0
      finally:
        server.close()
        pumpDispatcher(300)

  test "test_serve_upgrade_with_wrong_launch_token_is_refused":
    when defined(windows):
      skip()
    else:
      let count = Count()
      let server = startServer(baseConfig(count))
      let other = newServer(baseConfig(count))
      try:
        let port = server.boundPort()
        let token = server.launchToken()
        let wrong = @[
          flipped(token, 0),
          flipped(token, token.len div 2),
          flipped(token, token.high),
          token[0 ..< token.high],
          token & "0",
          other.launchToken(),
          token.toUpperAscii(),
          "",
          "0".repeat(token.len),
        ]
        for presented in wrong:
          checkpoint("presented a token of length " & $presented.len)
          let resp = upgrade(port, withToken(presented))
          checkpoint("answered: " & statusLine(resp))
          check resp.startsWith("HTTP/1.1 401")
          check "Sec-WebSocket-Accept" notin resp
        # The right token next to a wrong one is not one token.
        let both = BridgeSubprotocol & ", " & LaunchTokenSubprotocolPrefix &
                   flipped(token, 3) & ", " & LaunchTokenSubprotocolPrefix &
                   token
        check upgrade(port, @[both]).startsWith("HTTP/1.1 401")
        pumpDispatcher(100)
        check count.launches == 0
      finally:
        server.close()
        pumpDispatcher(300)

  test "test_serve_upgrade_with_launch_token_is_accepted":
    when defined(windows):
      skip()
    else:
      let count = Count()
      let server = startServer(baseConfig(count))
      try:
        let port = server.boundPort()
        let token = server.launchToken()
        let resp = upgrade(port, withToken(token))
        checkpoint("answered: " & statusLine(resp))
        check resp.startsWith("HTTP/1.1 101")
        check "Sec-WebSocket-Accept" in resp
        check ("Sec-WebSocket-Protocol: " & BridgeSubprotocol & "\r\n") in resp
        check token notin resp
        # The token entry alone: accepted, and no subprotocol is selected,
        # so the token is not reflected.
        let alone = upgrade(port, @[LaunchTokenSubprotocolPrefix & token])
        check alone.startsWith("HTTP/1.1 101")
        check "Sec-WebSocket-Protocol" notin alone
        # With the bridge's own Origin, as the reference page sends it.
        let page = upgrade(port, withToken(token),
                           origin = "http://127.0.0.1:" & $int(port))
        check page.startsWith("HTTP/1.1 101")
        waitForLaunches(count, 3)
        check count.launches == 3
      finally:
        server.close()
        pumpDispatcher(300)

  test "test_serve_launch_token_shape":
    when defined(windows):
      skip()
    else:
      let a = newServer(ServeConfig(port: Port(0)))
      let b = newServer(ServeConfig(port: Port(0)))
      check a.launchToken().len == 2 * LaunchTokenBytes
      check LaunchTokenBytes >= 16
      check isLowerHex(a.launchToken())
      check a.launchToken() != b.launchToken()
      check a.launchToken() != "0".repeat(2 * LaunchTokenBytes)
      # Fixed for the server's life.
      check a.launchToken() == a.launchToken()

  test "test_serve_launch_token_not_in_page_or_refusal":
    when defined(windows):
      skip()
    else:
      let count = Count()
      let server = startServer(baseConfig(count))
      try:
        let port = server.boundPort()
        let token = server.launchToken()
        let page = waitFor exchange(port,
          "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
          untilClose = true)
        check page.startsWith("HTTP/1.1 200")
        check token notin page
        let refused = waitFor exchange(port,
          upgradeRequest(port, withToken(flipped(token, 5))))
        check refused.startsWith("HTTP/1.1 401")
        check token notin refused
        check server.pageUrl() == "http://127.0.0.1:" & $int(port) &
                                  "/#token=" & token
      finally:
        server.close()
        pumpDispatcher(300)

  test "test_serve_launch_token_composes_with_origin_and_auth_check":
    when defined(windows):
      skip()
    else:
      let count = Count(allow: true)
      let server = startServer(configWithAuth(count))
      try:
        let port = server.boundPort()
        let token = server.launchToken()
        # A foreign Origin is refused even with the right token.
        let foreign = upgrade(port, withToken(token),
                              origin = "http://evil.example")
        check foreign.startsWith("HTTP/1.1 403")
        # authCheck admitting does not stand in for the token.
        check upgrade(port, @[]).startsWith("HTTP/1.1 401")
        # authCheck rejecting is a 403 even with the right token.
        count.allow = false
        check upgrade(port, withToken(token)).startsWith("HTTP/1.1 403")
        pumpDispatcher(100)
        check count.launches == 0
        # Both satisfied, and the token: accepted.
        count.allow = true
        check upgrade(port, withToken(token)).startsWith("HTTP/1.1 101")
        waitForLaunches(count, 1)
        check count.launches == 1
        check count.checks == 4
      finally:
        server.close()
        pumpDispatcher(300)

  test "test_serve_launch_token_matches_is_exact":
    check launchTokenMatches("abc", "abc")
    check not launchTokenMatches("abd", "abc")
    check not launchTokenMatches("ab", "abc")
    check not launchTokenMatches("abcd", "abc")
    check not launchTokenMatches("", "abc")
    check not launchTokenMatches("", "")
    check not launchTokenMatches("ABC", "abc")

  test "test_serve_cli_keeps_the_launch_token_off_a_pipe":
    ## Without `--token-file` the token is nowhere a pipe can see, and
    ## every upgrade is refused.
    when defined(windows):
      skip()
    else:
      let p = startProcess(cliBinary(), args = ["--port", "0", "--app", "cat"],
                           options = {poStdErrToStdOut})
      let line = p.outputStream.readLine()
      check line.startsWith("isonim-tui-serve listening on http://127.0.0.1:")
      let port = portOf(line)
      check upgrade(port, @[]).startsWith("HTTP/1.1 401")
      let rest = stopAndCollect(p)
      let output = line & "\n" & rest
      check "#token=" notin output
      check not containsHexRun(output, 2 * LaunchTokenBytes)

  test "test_serve_cli_token_file":
    ## `--token-file <path>`: written before the listening line, mode 0600,
    ## its token opens the WebSocket, and it is gone after SIGTERM. Nothing
    ## the CLI writes to its pipes carries the token.
    when defined(windows):
      skip()
    else:
      let dir = scratchDir("explicit")
      let path = dir / "launch.token"
      let p = startProcess(cliBinary(),
        args = ["--port", "0", "--app", "cat", "--token-file", path],
        options = {poStdErrToStdOut})
      let line = p.outputStream.readLine()
      check line.startsWith("isonim-tui-serve listening on http://127.0.0.1:")
      check fileExists(path)
      check fileMode(path) == 0o600
      let text = readFile(path)
      check text.endsWith("\n")
      let token = text.strip()
      check token.len == 2 * LaunchTokenBytes
      check isLowerHex(token)
      check line.find(token) < 0
      let port = portOf(line)
      check upgrade(port, withToken(token)).startsWith("HTTP/1.1 101")
      check upgrade(port, @[]).startsWith("HTTP/1.1 401")
      check upgrade(port, withToken(flipped(token, 7))).startsWith(
        "HTTP/1.1 401")
      let rest = stopAndCollect(p)
      checkpoint(rest)
      check ("launch token in " & path) in rest
      check token notin rest
      check not fileExists(path)
      removeDir(dir)

  test "test_serve_cli_token_file_refuses_existing_path_and_symlink":
    when defined(windows):
      skip()
    else:
      let dir = scratchDir("refuse")
      let existing = dir / "existing"
      writeFile(existing, "keep\n")
      let r1 = runCliToExit(["--port", "0", "--app", "cat",
                             "--token-file", existing])
      check r1.exitCode != 0
      check "listening on" notin r1.output
      check readFile(existing) == "keep\n"
      check noTemporaryFiles(dir)
      let target = dir / "target"
      let link = dir / "link"
      createSymlink(target, link)
      let r2 = runCliToExit(["--port", "0", "--app", "cat",
                             "--token-file", link])
      check r2.exitCode != 0
      check not fileExists(target)
      check noTemporaryFiles(dir)
      removeDir(dir)

  test "test_serve_cli_token_file_is_0600_under_any_umask":
    when defined(windows):
      skip()
    else:
      let dir = scratchDir("umask")
      let path = dir / "launch.token"
      let old = umask(Mode(0))
      let p = startProcess(cliBinary(),
        args = ["--port", "0", "--app", "cat", "--token-file", path],
        options = {poStdErrToStdOut})
      discard umask(old)
      discard p.outputStream.readLine()
      check fileMode(path) == 0o600
      check readFile(path).len == 2 * LaunchTokenBytes + 1
      discard stopAndCollect(p)
      check not fileExists(path)
      check noTemporaryFiles(dir)
      removeDir(dir)

  test "test_token_file_installs_no_signal_handler_unless_asked":
    when defined(windows):
      skip()
    else:
      let dir = scratchDir("nosignals")
      let path = dir / "embedded.token"
      var before: array[4, Sigaction]
      let sigs = [SIGTERM, SIGINT, SIGHUP, SIGQUIT]
      for i, sig in sigs:
        check querySigaction(sig, addr before[i]) == 0
      publishLaunchToken(path, 'b'.repeat(2 * LaunchTokenBytes))
      check fileMode(path) == 0o600
      check readFile(path) == 'b'.repeat(2 * LaunchTokenBytes) & "\n"
      for i, sig in sigs:
        checkpoint("signal " & $sig)
        var now: Sigaction
        check querySigaction(sig, addr now) == 0
        check cast[pointer](now.sa_handler) ==
          cast[pointer](before[i].sa_handler)
      removeLaunchTokenFile()
      check not fileExists(path)
      check noTemporaryFiles(dir)
      removeDir(dir)

  test "test_serve_cli_token_file_default_path":
    ## `--token-file` without a path: `$XDG_RUNTIME_DIR`, named after the
    ## process; refused when that variable is unset.
    when defined(windows):
      skip()
    else:
      let dir = scratchDir("runtime")
      let p = startProcess(cliBinary(),
        args = ["--token-file", "--port", "0", "--app", "cat"],
        env = envWith("XDG_RUNTIME_DIR", dir),
        options = {poStdErrToStdOut})
      let line = p.outputStream.readLine()
      check line.startsWith("isonim-tui-serve listening on http://127.0.0.1:")
      let path = dir / ("isonim-tui-serve-" & $p.processID & ".token")
      check fileExists(path)
      check fileMode(path) == 0o600
      let token = readFile(path).strip()
      check upgrade(portOf(line), withToken(token)).startsWith("HTTP/1.1 101")
      let rest = stopAndCollect(p)
      check ("launch token in " & path) in rest
      check token notin rest
      check not fileExists(path)
      let r = runCliToExit(["--port", "0", "--app", "cat", "--token-file"],
                           env = envWith("", "", drop = "XDG_RUNTIME_DIR"))
      check r.exitCode != 0
      check "XDG_RUNTIME_DIR" in r.output
      removeDir(dir)

  test "test_serve_cli_prints_page_url_on_a_terminal_only":
    ## On a terminal the page URL carries the token the file holds;
    ## `--no-print-url` suppresses it.
    when not defined(linux) and not defined(macosx):
      skip()
    else:
      let dir = scratchDir("tty")
      let path = dir / "launch.token"
      let (shown, token) = runOnTerminal(@["--port", "0", "--app", "cat",
                                           "--token-file", path],
                                         "#token=", path, ReplyTimeoutMs)
      check "isonim-tui-serve listening on http://127.0.0.1:" in shown
      check token.len == 2 * LaunchTokenBytes
      check "isonim-tui-serve open http://127.0.0.1:" in shown
      check ("/#token=" & token) in shown
      let path2 = dir / "quiet.token"
      let (quiet, token2) = runOnTerminal(
        @["--port", "0", "--app", "cat", "--token-file", path2,
          "--no-print-url"],
        "launch token in", path2, ReplyTimeoutMs)
      check "isonim-tui-serve listening on http://127.0.0.1:" in quiet
      check "#token=" notin quiet
      check token2.len == 2 * LaunchTokenBytes
      check token2 notin quiet
      removeDir(dir)

  test "test_serve_cli_token_file_removed_on_other_signals":
    when defined(windows):
      skip()
    else:
      let dir = scratchDir("signals")
      for sig in [SIGHUP, SIGQUIT, SIGINT]:
        checkpoint("signal " & $sig)
        let path = dir / ("launch-" & $sig & ".token")
        let p = startProcess(cliBinary(),
          args = ["--port", "0", "--app", "cat", "--token-file", path],
          options = {poStdErrToStdOut})
        discard p.outputStream.readLine()
        check fileExists(path)
        discard posix.kill(Pid(p.processID), sig)
        check p.waitForExit(ReplyTimeoutMs) != -1
        p.close()
        check not fileExists(path)
      removeDir(dir)

  test "test_serve_cli_token_file_replaces_a_stale_one":
    ## A server killed with SIGKILL cannot remove its file. The next launch
    ## with the same path replaces it with a new token, mode 0600.
    when defined(windows):
      skip()
    else:
      let dir = scratchDir("stale")
      let path = dir / "launch.token"
      let first = startProcess(cliBinary(),
        args = ["--port", "0", "--app", "cat", "--token-file", path],
        options = {poStdErrToStdOut})
      discard first.outputStream.readLine()
      let stale = readFile(path).strip()
      first.kill()
      discard first.waitForExit(ReplyTimeoutMs)
      first.close()
      check readFile(path).strip() == stale
      discard posix.chmod(path.cstring, Mode(0o644))
      let staleInode = inodeOf(path)
      let second = startProcess(cliBinary(),
        args = ["--port", "0", "--app", "cat", "--token-file", path],
        options = {poStdErrToStdOut})
      let line = second.outputStream.readLine()
      check line.startsWith("isonim-tui-serve listening on http://127.0.0.1:")
      let fresh = readFile(path).strip()
      check fresh.len == 2 * LaunchTokenBytes
      check fresh != stale
      check fileMode(path) == 0o600
      check inodeOf(path) != staleInode
      let port = portOf(line)
      check upgrade(port, withToken(fresh)).startsWith("HTTP/1.1 101")
      check upgrade(port, withToken(stale)).startsWith("HTTP/1.1 401")
      discard stopAndCollect(second)
      check not fileExists(path)
      removeDir(dir)

  test "test_serve_cli_token_file_refuses_a_live_one":
    ## The file of a running server, and a symlink to a stale token file,
    ## are refused; the running server keeps its token.
    when defined(windows):
      skip()
    else:
      let dir = scratchDir("live")
      let path = dir / "launch.token"
      let first = startProcess(cliBinary(),
        args = ["--port", "0", "--app", "cat", "--token-file", path],
        options = {poStdErrToStdOut})
      let line = first.outputStream.readLine()
      let token = readFile(path).strip()
      let r = runCliToExit(["--port", "0", "--app", "cat",
                            "--token-file", path])
      check r.exitCode != 0
      check "listening on" notin r.output
      check readFile(path).strip() == token
      check upgrade(portOf(line), withToken(token)).startsWith("HTTP/1.1 101")
      discard stopAndCollect(first)
      # A symlink to a file that looks like a stale token file.
      let target = dir / "looks-stale"
      writeFile(target, 'a'.repeat(2 * LaunchTokenBytes) & "\n")
      let link = dir / "link.token"
      createSymlink(target, link)
      let r2 = runCliToExit(["--port", "0", "--app", "cat",
                             "--token-file", link])
      check r2.exitCode != 0
      check readFile(target) == 'a'.repeat(2 * LaunchTokenBytes) & "\n"
      removeDir(dir)

  test "test_serve_cli_token_file_refuses_a_plain_file_and_leaves_it":
    when defined(windows):
      skip()
    else:
      let dir = scratchDir("plain")
      let token = 'c'.repeat(2 * LaunchTokenBytes)
      for (label, text) in [
          ("one line of text", "keep\n"),
          ("empty", ""),
          ("upper case", token.toUpperAscii() & "\n"),
          ("no newline", token),
          ("one digit short", token[1 .. ^1] & "\n"),
          ("more after the token", token & "\nmore\n"),
          ("a non-hex digit", token[0 ..< ^1] & "g\n")]:
        checkpoint(label)
        let path = dir / "plain.token"
        writeFile(path, text)
        let before = inodeOf(path)
        let r = runCliToExit(["--port", "0", "--app", "cat",
                              "--token-file", path])
        check r.exitCode != 0
        check "listening on" notin r.output
        check "is not a stale token file" in r.output
        check readFile(path) == text
        check inodeOf(path) == before
        check noTemporaryFiles(dir)
        removeFile(path)
      removeDir(dir)

  test "test_serve_token_file_removal_leaves_a_successors_file":
    when defined(windows):
      skip()
    else:
      let dir = scratchDir("successor")
      # The command line, on SIGTERM.
      let path = dir / "launch.token"
      let p = startProcess(cliBinary(),
        args = ["--port", "0", "--app", "cat", "--token-file", path],
        options = {poStdErrToStdOut})
      discard p.outputStream.readLine()
      check fileExists(path)
      removeFile(path)
      let successor = 'd'.repeat(2 * LaunchTokenBytes) & "\n"
      writeFile(path, successor)
      discard stopAndCollect(p)
      check fileExists(path)
      if fileExists(path):
        check readFile(path) == successor
      # Positive control: with nothing put in its place, the file goes.
      let path2 = dir / "own.token"
      let p2 = startProcess(cliBinary(),
        args = ["--port", "0", "--app", "cat", "--token-file", path2],
        options = {poStdErrToStdOut})
      discard p2.outputStream.readLine()
      check fileExists(path2)
      discard stopAndCollect(p2)
      check not fileExists(path2)
      # The library: `removeLaunchTokenFile` after the published file was
      # replaced. Run in a child process, since a process publishes once.
      let path3 = dir / "embedded.token"
      let child = startProcess(getAppFilename(),
        args = ["--publish-replace-remove", path3],
        options = {poStdErrToStdOut})
      let output = child.outputStream.readAll()
      check child.waitForExit(ReplyTimeoutMs) == 0
      child.close()
      checkpoint(output)
      check "replaced" in output
      check fileExists(path3)
      if fileExists(path3):
        check readFile(path3) == successor
      removeDir(dir)

  test "test_serve_page_assets_carry_integrity":
    let page = readFile(RepoRoot / "static" / "index.html")
    var external = 0
    var at = 0
    while true:
      let open = page.find('<', at)
      if open < 0: break
      let close = page.find('>', open)
      if close < 0: break
      let tag = page[open .. close]
      at = close + 1
      let isScript = tag.startsWith("<script")
      let isLink = tag.startsWith("<link")
      if not (isScript or isLink): continue
      let attr = if isScript: "src=\"" else: "href=\""
      let a = tag.find(attr)
      if a < 0: continue
      let url = tag[a + attr.len ..< tag.find('"', a + attr.len)]
      if not (url.startsWith("https://") or url.startsWith("http://")):
        continue
      inc external
      checkpoint(url)
      check url.startsWith("https://")
      check "integrity=\"sha384-" in tag
      check "crossorigin=\"anonymous\"" in tag
      # An exact version, and a file the package ships (not one the CDN
      # minifies on request, whose bytes the hash cannot pin).
      check ".min." notin url
      var versioned = false
      for part in url.split('/'):
        let v = part.rfind('@')
        if v > 0:
          let nums = part[v + 1 .. ^1].split('.')
          versioned = nums.len == 3 and nums[0].len > 0 and
            nums[0].allCharsInSet(Digits) and nums[1].allCharsInSet(Digits) and
            nums[2].allCharsInSet(Digits)
      check versioned
    check external >= 5

  test "test_serve_page_test_hooks_gate":
    ## The subprotocols (which carry the token) are put on `window` only
    ## under `window.__ttyTestHooks === true`.
    let page = readFile(RepoRoot / "static" / "index.html")
    let assign = page.find("window.__ttyProtocols =")
    check assign > 0
    check page.count("window.__ttyProtocols") == 1
    let gate = page.rfind("if (window.__ttyTestHooks === true)", 0, assign)
    check gate > 0
    check page.find('}', gate) > assign

