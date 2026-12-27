## test_listen_failure_frees_socket — a failed bind must not leak a socket.
##
## `asynchttpserver.listen` creates its socket and stores it on the server
## before `bindAddr`. When that bind raises (`EADDRINUSE`, and the same
## path for `EADDRNOTAVAIL`), `Server.listening` stays false. `close`
## used to release resources only `if s.listening`, so the descriptor was
## never closed, and a retry overwrote the field and leaked another one.
##
## On Linux this counts entries in `/proc/self/fd`:
##
##   * Hold a port with another listener, call `listen` on it several
##     times (each must raise the original `OSError`), then `close`.
##     The descriptor count must be back at its starting value.
##   * Control: a successful `listen` allocates one socket, and `close`
##     frees it and the port.
##   * After a failed `listen`, once the holder releases the port, a later
##     `listen` on the same server succeeds.
##   * A second `listen` after success is a no-op: the bound port stays
##     the one already reported.
##   * `requireBindAllowed` still refuses a non-loopback address before
##     any socket exists: the descriptor count is unchanged.
##
## The process-lifetime epoll descriptor is opened once, before the
## starting count, so the comparison is only the sockets `listen`
## allocates. The directory descriptor `/proc/self/fd` itself is open
## during each count and closed before the function returns, so both
## counts include it the same way. `newServer` mints a launch token
## (it opens `/dev/urandom` for the read) before the starting count, so
## that open is not mistaken for a leaked socket.

import std/[asyncnet, nativesockets, net, os, unittest]
when defined(linux):
  # Guarded like test_token_file: the suite is in the build graph on every
  # platform (it skips off Linux), and only the Linux body uses EADDRINUSE.
  from std/posix import EADDRINUSE

import isonim_tui_serve

when defined(linux):
  proc openFdCount(): int =
    ## Entries in `/proc/self/fd`, including the directory being walked.
    for kind, path in walkDir("/proc/self/fd"):
      inc result

  proc warmAsyncDispatcher() =
    ## The first async socket registers the process-lifetime epoll fd.
    ## Open and close one so that fd is already in the starting count.
    let sock = newAsyncSocket()
    sock.close()

proc portIsFree(port: Port; address: string): bool =
  ## Whether a fresh socket can bind `address:port`. No SO_REUSEADDR, so
  ## a listener on that exact address makes it fail.
  let s = newSocket()
  try:
    s.bindAddr(port, address)
    result = true
  except OSError:
    result = false
  finally:
    s.close()

suite "isonim-tui-serve: failed listen frees its socket":

  test "test_listen_failure_frees_socket":
    when not defined(linux):
      skip()
    else:
      const Attempts = 5
      warmAsyncDispatcher()
      let holder = newSocket()
      holder.bindAddr(Port(0), "127.0.0.1")
      let port = holder.getLocalAddr()[1]
      holder.listen()
      defer: holder.close()
      let server = newServer(ServeConfig(port: port, address: "127.0.0.1"))
      let before = openFdCount()
      for i in 1 .. Attempts:
        checkpoint("attempt " & $i)
        var raised = false
        try:
          server.listen()
        except OSError as e:
          raised = true
          # The bind error must surface unchanged: same code, same text
          # the stdlib raises for EADDRINUSE.
          check int32(e.errorCode) == EADDRINUSE
          check e.msg == "Address already in use"
        check raised
      server.close()
      let after = openFdCount()
      check after == before

  test "test_listen_success_close_frees_socket":
    when not defined(linux):
      skip()
    else:
      warmAsyncDispatcher()
      let server = newServer(ServeConfig(port: Port(0), address: "127.0.0.1"))
      let before = openFdCount()
      server.listen()
      # One listening socket, and it really is bound.
      check openFdCount() == before + 1
      let port = server.boundPort()
      check int(port) != 0
      check server.boundAddress() == "127.0.0.1"
      check not portIsFree(port, "127.0.0.1")
      server.close()
      check openFdCount() == before
      check portIsFree(port, "127.0.0.1")

  test "test_listen_retry_succeeds_after_port_is_free":
    when not defined(linux):
      skip()
    else:
      let holder = newSocket()
      holder.bindAddr(Port(0), "127.0.0.1")
      let port = holder.getLocalAddr()[1]
      holder.listen()
      let server = newServer(ServeConfig(port: port, address: "127.0.0.1"))
      var raised = false
      try:
        server.listen()
      except OSError:
        raised = true
      check raised
      # `close` after a failed `listen` is safe, and the same server can
      # bind once the holder lets the port go.
      server.close()
      holder.close()
      server.listen()
      check server.boundPort() == port
      check server.boundAddress() == "127.0.0.1"
      check not portIsFree(port, "127.0.0.1")
      server.close()
      check portIsFree(port, "127.0.0.1")

  test "test_listen_idempotent_after_success":
    when not defined(linux):
      skip()
    else:
      let server = newServer(ServeConfig(port: Port(0), address: "127.0.0.1"))
      server.listen()
      let port = server.boundPort()
      check int(port) != 0
      server.listen()
      check server.boundPort() == port
      check server.boundAddress() == "127.0.0.1"
      server.close()
      check portIsFree(port, "127.0.0.1")

  test "test_require_bind_allowed_refuses_before_socket":
    when not defined(linux):
      skip()
    else:
      warmAsyncDispatcher()
      let server = newServer(ServeConfig(port: Port(0), address: "0.0.0.0"))
      let before = openFdCount()
      expect NonLoopbackBindError:
        server.listen()
      check openFdCount() == before
      server.close()
      check openFdCount() == before
