## test_serve_binds_loopback_by_default — where the server listens, and who
## may talk to it.
##
## The claims:
##
##   1. A server whose config leaves `address` unset listens on loopback.
##      The verdict is read back from the listening socket itself
##      (`boundAddress`, i.e. `getsockname`), not from the config field, so
##      a default that the config reports but the bind ignores is caught.
##   2. Every form of non-loopback address (`""`, `0.0.0.0`, `::`, a
##      non-loopback IPv4 or IPv6 address, a host name other than
##      `localhost`) with no `authCheck` is refused by `listen` and by
##      `serve` with `NonLoopbackBindError` (the type is checked, so a bind
##      failure cannot pass for a refusal), and nothing is bound: the port
##      is still free afterwards. A positive control shows the probe does
##      see a port the server holds. Other loopback forms (`127.0.0.2`,
##      `localhost`, `::1` where available) start without a check.
##   3. With an `authCheck` configured, a non-loopback address is accepted,
##      and the check decides every request: `false` answers 403 to a plain
##      HTTP request and to a WebSocket upgrade (no `101`, no hosted app
##      started); `true` lets both through.
##   4. The command-line binary refuses a non-loopback `--address` with a
##      non-zero exit and says why, and with no `--address` reports a
##      loopback "listening on" line.
##   5. `isLoopbackAddress` accepts 127.0.0.0/8, `::1` and `localhost`, and
##      nothing else.
##   6. The port the refusal checks probe is one `pickPortFreeOn` proved
##      free on both wildcards (`0.0.0.0` and, when IPv6 is available,
##      `::`). A port held only on IPv6 (`[::]:P` with `IPV6_V6ONLY`) is
##      never the one it returns; without IPv6 only `0.0.0.0` decides; and
##      after a bounded number of taken candidates it raises `OSError`.
##
## Real stack, no mocks: the production server object in-process, real
## sockets, a real child process (`cat`) as the hosted app, and the real
## CLI binary compiled from `src/`.

import std/[asyncdispatch, asynchttpserver, asyncnet, base64, nativesockets,
            net, os, osproc, streams, strutils, times, unittest]

import isonim_tui_serve

const
  ReplyTimeoutMs = 10_000
    ## Bounds how long a failing run waits for a reply; the healthy path
    ## answers at once.

  RepoRoot = currentSourcePath().parentDir.parentDir

  CliBinary = RepoRoot / "tests" / "test_serve_binds_loopback_by_default_cli"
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

proc freePort(): Port =
  ## A port nothing is listening on right now: bind port 0, read it, close.
  let s = newSocket()
  s.bindAddr(Port(0), "127.0.0.1")
  result = s.getLocalAddr()[1]
  s.close()

proc portIsFree(port: Port; address: string;
                domain = Domain.AF_INET): bool =
  ## Whether a fresh socket can bind `address:port`. No SO_REUSEADDR, so a
  ## listener on the port (on any interface that overlaps) makes it fail.
  let s = newSocket(domain)
  try:
    s.bindAddr(port, address)
    result = true
  except OSError:
    result = false
  finally:
    s.close()

proc ipv6LoopbackAvailable(): bool =
  ## Whether this host can bind `::1` at all (IPv6 may be disabled).
  try:
    result = portIsFree(Port(0), "::1", Domain.AF_INET6)
  except CatchableError:
    result = false

const PickPortFreeOnAttempts = 64
  ## How many ports `pickPortFreeOn` tries before it gives up. The kernel
  ## already hands out a port free on both families, so the re-check below
  ## rarely fails; the bound only turns a host with no such port into an
  ## error instead of a loop.

proc pickDualStackPort(): Port =
  ## Bind a socket to port 0 on the IPv6 wildcard and read the port back.
  ## On Linux and macOS the socket is dual-stack by default (IPV6_V6ONLY
  ## off), so it conflicts with a holder of the port on either family, and
  ## the kernel picks a port free on both. Where the default differs, the
  ## caller's re-check of both families still decides.
  let s = newSocket(Domain.AF_INET6)
  try:
    s.bindAddr(Port(0), "::")
    result = s.getLocalAddr()[1]
  finally:
    s.close()

proc pickPortFreeOn(ipv6: bool; candidate: proc (): Port;
                    attempts = PickPortFreeOnAttempts): int =
  ## Draw ports from `candidate` and return the first that binds on the
  ## IPv4 wildcard (`0.0.0.0`) and, with `ipv6`, on the IPv6 wildcard
  ## (`::`) too. Without `ipv6` the IPv6 wildcard is never tried, so a host
  ## with no IPv6 still gets a port. Raises `OSError` after `attempts`
  ## candidates were all taken on some family.
  for _ in 0 ..< attempts:
    let p = candidate()
    if portIsFree(p, "0.0.0.0") and
        (not ipv6 or portIsFree(p, "::", Domain.AF_INET6)):
      return int(p)
  raise newException(OSError, "pickPortFreeOn: no port free on both " &
    "the IPv4 and the IPv6 wildcard after " & $attempts & " attempts")

proc pickPortFreeOn(ipv6: bool; attempts = PickPortFreeOnAttempts): int =
  ## `freePort`, for a test that later asserts the port is still free on
  ## every address family it checks. `freePort` proves the port free on
  ## IPv4 loopback only. IPv4 and IPv6 ports are separate namespaces, so
  ## another process on the host can already hold that port on IPv6, and
  ## a later "still free on `::`" check would then fail although the
  ## server bound nothing. Retrying `freePort` does not help: the kernel
  ## can keep handing back the same port. With `ipv6`, the kernel picks
  ## the port for a dual-stack socket instead, and the port is returned
  ## only once binds on both the IPv4 (`0.0.0.0`) and the IPv6 (`::`)
  ## wildcard succeed.
  let candidate: proc (): Port =
    if ipv6: pickDualStackPort else: freePort
  pickPortFreeOn(ipv6, candidate, attempts)

when not defined(windows):
  let Ipv6V6Only {.importc: "IPV6_V6ONLY", header: "<netinet/in.h>".}: cint

  proc holdIpv6Only(): (Socket, Port) =
    ## Hold a port on `[::]` with `IPV6_V6ONLY`, so the same number stays
    ## free on IPv4: the state a port is in when another process on the
    ## host listens on it over IPv6 alone. The kernel picks the port on
    ## IPv6 only, so on a busy host the same number can already be taken
    ## on IPv4 by someone else; such a port is let go and another drawn,
    ## up to a bound, so the IPv4 side starts out free.
    const Attempts = 32
    for _ in 1 .. Attempts:
      let s = newSocket(Domain.AF_INET6)
      try:
        setSockOptInt(getFd(s), int(toInt(IPPROTO_IPV6)), int(Ipv6V6Only), 1)
        s.bindAddr(Port(0), "::")
      except CatchableError:
        s.close()
        raise
      let port = s.getLocalAddr()[1]
      if portIsFree(port, "0.0.0.0"):
        return (s, port)
      s.close()
    raise newException(OSError, "no IPv6-only port also free on IPv4 in " &
      $Attempts & " draws")

  proc scriptedCandidates(ports: seq[Port]; drawn: ref int;
                          limit: int): proc (): Port =
    ## A candidate source that hands out `ports` in order, repeating the
    ## last, and counts each draw in `drawn`. Past `limit` draws it raises
    ## `ValueError`, so a picker that ignores its bound fails at once
    ## instead of spinning.
    result = proc (): Port =
      inc drawn[]
      if drawn[] > limit:
        raise newException(ValueError, "picker drew " & $drawn[] &
          " candidates, past its bound of " & $limit)
      ports[min(drawn[] - 1, ports.high)]

const NonLoopbackForms = ["", "0.0.0.0", "::", "10.0.0.1", "192.0.2.1",
                          "2001:db8::1", "example.invalid"]
  ## Every form of a non-loopback address the refusal must cover: every
  ## interface (IPv4 and IPv6), specific non-loopback IPv4 and IPv6
  ## addresses (ones this host need not own: only the refusal's exception
  ## type is accepted, so a bind failure cannot pass for a refusal), and a
  ## host name other than `localhost`.

proc recvSome(fd: AsyncFD): Future[string] {.async.} =
  ## Whatever the kernel has for us now (empty at EOF). `AsyncSocket.recv`
  ## would wait for a full buffer or for the peer to hang up, and a
  ## WebSocket connection does neither.
  var buf = newString(4096)
  let n = await asyncdispatch.recvInto(fd, addr buf[0], buf.len)
  buf.setLen(max(n, 0))
  result = buf

proc exchange(port: Port; request: string;
              untilClose: bool): Future[string] {.async.} =
  ## Send `request` to 127.0.0.1:`port`. Return the reply up to the end of
  ## its header (plus whatever arrived with it), or, with `untilClose`,
  ## everything until the server closes the connection.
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

proc httpGet(port: Port): string =
  waitFor exchange(port, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
                         "Connection: close\r\n\r\n", untilClose = true)

proc wsUpgrade(port: Port; token: string): string =
  waitFor exchange(port, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
                         "Upgrade: websocket\r\nConnection: Upgrade\r\n" &
                         "Sec-WebSocket-Key: " &
                         encode("0123456789abcdef") & "\r\n" &
                         "Sec-WebSocket-Protocol: " &
                         launchTokenProtocolHeader(token) & "\r\n" &
                         "Sec-WebSocket-Version: 13\r\n\r\n",
                   untilClose = false)

proc runAcceptLoop(server: Server) {.async.} =
  ## The accept loop, with the failure `close` causes swallowed.
  try:
    await server.acceptLoop()
  except CatchableError:
    discard

type
  Gate = ref object
    allow: bool
    checks: int
    launches: int

proc gatedConfig(gate: Gate; address: string): ServeConfig =
  ServeConfig(
    port: Port(0),
    address: address,
    staticFiles: @[StaticFile(path: "/index.html", mime: "text/plain",
                              body: "served")],
    authCheck: proc (req: Request): bool {.closure, gcsafe.} =
      inc gate.checks
      gate.allow,
    launchApp: proc (): Process {.closure, gcsafe.} =
      inc gate.launches
      {.cast(gcsafe).}:
        startProcess("cat", options = {poUsePath}))

proc newestSourceTime(): Time =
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

proc runCliToExit(exe: string; args: openArray[string]): tuple[
    output: string, exitCode: int] =
  ## Run the CLI and collect its combined output. Bounded: a CLI that keeps
  ## running (one that bound the socket instead of refusing) is stopped and
  ## reported with exit code 0, which the caller's checks reject.
  let p = startProcess(exe, args = args, options = {poStdErrToStdOut})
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

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

suite "isonim-tui-serve: binds loopback by default":

  test "test_serve_binds_loopback_by_default":
    when defined(windows):
      skip()
    else:
      let cfg = ServeConfig(port: Port(0))
      let server = newServer(cfg)
      server.listen()
      # Read back from the socket, not from `cfg.address`.
      check server.boundAddress() == "127.0.0.1"
      check int(server.boundPort()) != 0
      # Positive control for the probe used by the refusal test below: a
      # port the server holds is not free.
      check not portIsFree(server.boundPort(), "127.0.0.1")
      server.close()

  test "test_serve_default_address_is_loopback_in_every_construction":
    check ServeConfig().address == "127.0.0.1"
    check ServeConfig(port: Port(8765), staticDir: "static").address ==
      "127.0.0.1"
    check default(ServeConfig).address == "127.0.0.1"
    # A config that is declared but never constructed is zero-initialised
    # (Nim applies field defaults to constructors and `default`, not to a
    # bare `var`): its address is "", which `listen` refuses rather than
    # binding every interface.
    var declared: ServeConfig
    expect NonLoopbackBindError:
      requireBindAllowed(declared)
    check DefaultAddress == "127.0.0.1"

  test "test_serve_refuses_non_loopback_without_auth_check":
    when defined(windows):
      skip()
    else:
      let probeV6 = ipv6LoopbackAvailable()
      for address in NonLoopbackForms:
        checkpoint("address: \"" & address & "\"")
        # The port must start free on every family checked below, or a
        # port another process holds on IPv6 would fail the "still free"
        # check although the server bound nothing.
        let port = Port(pickPortFreeOn(ipv6 = probeV6))
        let server = newServer(ServeConfig(port: port, address: address))
        expect NonLoopbackBindError:
          server.listen()
        # Should the refusal ever be missing, release the socket so the
        # checks below fail instead of the port staying taken.
        server.close()
        # Nothing was bound: the port is still free on every interface.
        check portIsFree(port, "0.0.0.0")
        if probeV6:
          check portIsFree(port, "::", Domain.AF_INET6)
        check server.boundPort() == port  # still the configured one
        # `serve` refuses as well, synchronously: the future it returns has
        # already failed. Never `waitFor` it, which would accept forever
        # should the refusal be missing.
        let served = server.serve()
        check served.failed
        if served.failed:
          expect NonLoopbackBindError:
            served.read()
        else:
          served.callback = proc () = discard
          server.close()
        check portIsFree(port, "0.0.0.0")

  test "test_pick_port_free_on_skips_port_held_only_on_ipv6":
    ## A port held on IPv6 alone (`[::]:P` with `IPV6_V6ONLY`) must not
    ## come back from the picker: the refusal test checks that same port
    ## is still free on `::`, and would fail although the server bound
    ## nothing. The candidates are scripted (P, P, then a port free on
    ## both), so the picker is offered P every run, which is the state a
    ## busy host reaches only by chance. A picker that takes its first
    ## candidate, as `freePort` alone did, returns P.
    when defined(windows):
      skip()
    else:
      if not ipv6LoopbackAvailable():
        skip()
      else:
        let (v6, held) = holdIpv6Only()
        try:
          # The collision is real: P is free on IPv4 and taken on IPv6.
          check portIsFree(held, "0.0.0.0")
          check not portIsFree(held, "::", Domain.AF_INET6)
          let other = pickDualStackPort()
          check other != held
          let drawn = new int
          let chosen = pickPortFreeOn(ipv6 = true,
            scriptedCandidates(@[held, held, other], drawn, limit = 8),
            attempts = 8)
          checkpoint("picker returned " & $chosen & " held " & $int(held))
          check chosen == int(other)
          check drawn[] == 3
          # The kernel-backed source never hands back P either, and every
          # port it returns binds on both wildcards.
          for _ in 0 ..< 16:
            let p = pickPortFreeOn(ipv6 = true)
            check p != int(held)
            check portIsFree(Port(p), "0.0.0.0")
            check portIsFree(Port(p), "::", Domain.AF_INET6)
        finally:
          v6.close()

  test "test_pick_port_free_on_gives_up_after_bounded_attempts":
    ## When every candidate is taken, the picker stops after `attempts`
    ## draws and raises `OSError` naming the bound, instead of looping.
    ## Uses IPv4 only, so it runs on hosts without IPv6 too.
    when defined(windows):
      skip()
    else:
      let s = newSocket()
      try:
        s.bindAddr(Port(0), "127.0.0.1")
        let held = s.getLocalAddr()[1]
        check not portIsFree(held, "0.0.0.0")
        let drawn = new int
        var message = ""
        try:
          discard pickPortFreeOn(ipv6 = false,
            scriptedCandidates(@[held], drawn, limit = 6), attempts = 5)
        except OSError as e:
          message = e.msg
        checkpoint("picker raised: " & message)
        check drawn[] == 5
        check "after 5 attempts" in message
      finally:
        s.close()

  test "test_pick_port_free_on_ipv4_only_never_probes_ipv6":
    ## With `ipv6 = false` (the refusal test's choice when the host cannot
    ## bind `::1`) only IPv4 decides: a port held on IPv6 alone is accepted
    ## on the first draw. A picker that probed `::` regardless would reject
    ## every port on a host without IPv6 and never return.
    when defined(windows):
      skip()
    else:
      if not ipv6LoopbackAvailable():
        skip()
      else:
        let (v6, held) = holdIpv6Only()
        try:
          check not portIsFree(held, "::", Domain.AF_INET6)
          let drawn = new int
          let chosen = pickPortFreeOn(ipv6 = false,
            scriptedCandidates(@[held], drawn, limit = 4), attempts = 4)
          check chosen == int(held)
          check drawn[] == 1
        finally:
          v6.close()

  test "test_serve_loopback_forms_start_without_auth_check":
    when defined(windows):
      skip()
    else:
      # Other loopback forms need no check either; each is read back from
      # the bound socket. Linux routes all of 127.0.0.0/8 to loopback, so
      # 127.0.0.2 is bindable there; macOS assigns only 127.0.0.1 to lo0,
      # so binding 127.0.0.2 fails with "Can't assign requested address".
      # `test_serve_is_loopback_address` checks the 127/8 classification on
      # every platform. `::1` is tried only when the host has IPv6 loopback.
      var forms = @[("localhost", "127.0.0.1"), ("LOCALHOST", "127.0.0.1")]
      when defined(linux):
        forms.add(("127.0.0.2", "127.0.0.2"))
      if ipv6LoopbackAvailable():
        forms.add(("::1", "::1"))
      for (address, expected) in forms:
        checkpoint("address: " & address)
        let server = newServer(ServeConfig(port: Port(0), address: address))
        server.listen()
        check server.boundAddress() == expected
        check int(server.boundPort()) != 0
        server.close()

  test "test_serve_non_loopback_with_auth_check_gates_every_request":
    when defined(windows):
      skip()
    else:
      let gate = Gate(allow: false)
      let server = newServer(gatedConfig(gate, "0.0.0.0"))
      server.listen()
      check server.boundAddress() == "0.0.0.0"
      let port = server.boundPort()
      asyncCheck runAcceptLoop(server)

      # Rejected: a plain request and an upgrade both get 403.
      let denied = httpGet(port)
      check denied.startsWith("HTTP/1.1 403")
      let deniedWs = wsUpgrade(port, server.launchToken())
      check deniedWs.startsWith("HTTP/1.1 403")
      check "101" notin deniedWs.splitLines()[0]
      check gate.checks == 2
      check gate.launches == 0

      # Admitted: the page is served and the upgrade switches protocols and
      # starts the hosted app.
      gate.allow = true
      let served = httpGet(port)
      check served.startsWith("HTTP/1.1 200")
      check served.endsWith("served")
      let upgraded = wsUpgrade(port, server.launchToken())
      check upgraded.startsWith("HTTP/1.1 101")
      let deadline = epochTime() + float(ReplyTimeoutMs) / 1000.0
      while gate.launches == 0 and epochTime() < deadline:
        pumpDispatcher(20)
      check gate.launches == 1
      check gate.checks == 4
      # Let the bridge notice the closed client and reap `cat`.
      pumpDispatcher(300)
      server.close()

  test "test_serve_cli_refuses_non_loopback_and_reports_loopback":
    when defined(windows):
      skip()
    else:
      let exe = cliBinary()
      for address in ["0.0.0.0", ""]:
        let (output, exitCode) = runCliToExit(
          exe, ["--address", address, "--port", "0", "--app", "true"])
        check exitCode != 0
        check "requires an authentication check" in output
        check "listening on http" notin output

      let help = execCmdEx(quoteShellCommand([exe, "--help"]))
      check help.exitCode == 0
      check "authentication check" in help.output

      let p = startProcess(exe, args = ["--port", "0", "--app", "true"],
                           options = {poStdErrToStdOut})
      let line = p.outputStream.readLine()
      check line.startsWith("isonim-tui-serve listening on http://127.0.0.1:")
      check not line.endsWith(":0")
      p.terminate()
      discard p.waitForExit()
      p.close()

  test "test_serve_is_loopback_address":
    for a in ["127.0.0.1", "127.1.2.3", "127.255.255.255", "::1",
              "localhost", "LocalHost"]:
      check isLoopbackAddress(a)
    for a in ["", "0.0.0.0", "::", "192.168.1.10", "10.0.0.1",
              "128.0.0.1", "::2", "example.com", "localhost.example.com"]:
      check not isLoopbackAddress(a)

  test "test_serve_listen_is_idempotent_and_reports_config_before":
    ## Before `listen`, `boundAddress` and `boundPort` report the config. A
    ## second `listen` is a no-op: the port a caller already reported does
    ## not silently become a different one.
    when defined(windows):
      skip()
    else:
      let server = newServer(ServeConfig(port: Port(0), address: "localhost"))
      check server.boundAddress() == "localhost"
      check server.boundPort() == Port(0)
      server.listen()
      let first = server.boundPort()
      check int(first) != 0
      check server.boundAddress() == "127.0.0.1"
      server.listen()
      check server.boundPort() == first
      server.close()
      check portIsFree(first, "127.0.0.1")
