## test_serve_cli_option_values — the command line's option values.
##
## The claims, against the CLI compiled from `src/`:
##
##   1. `--port` takes a whole number from 0 to 65535. 0 lets the kernel
##      pick, as the usage text says, and a free port is bound as named.
##      70000, -1, 65536, `abc`, and any other value that is not such a
##      number, end the program with exit code 1 and one line on standard
##      error that names `--port`, before anything listens.
##   2. `--port`, `--address`, `--static` and `--app` with no value end
##      the same way, naming that option. `--token-file` keeps its
##      optional path: as the last argument it is accepted, and the
##      program does not treat the missing path as a missing value.
##
## Real stack, no mocks: the CLI is compiled from this checkout's `src/`
## and started as a subprocess. A refusal is read from the process exit
## and from standard error; a successful listen is read from the
## `listening on` line the CLI prints after the bind.

import std/[nativesockets, net, os, osproc, streams, strtabs, strutils,
            tempfiles, times, unittest]

const
  ReplyTimeoutMs = 10_000
    ## Bounds how long a failing run waits for the CLI to exit or to
    ## print its listening line. The healthy path answers at once.

  RepoRoot = currentSourcePath().parentDir.parentDir

  CliBinary = RepoRoot / "tests" / "test_serve_cli_option_values_cli"
    ## Matches the `tests/test_*` ignore pattern, like the other compiled
    ## test binaries.

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc newestSourceTime(): Time =
  result = getLastModificationTime(RepoRoot / "src" / "isonim_tui_serve.nim")
  for f in walkDirRec(RepoRoot / "src"):
    let t = getLastModificationTime(f)
    if t > result: result = t

proc cliBinary(): string =
  ## The CLI compiled from this checkout's `src/`, rebuilt whenever a source
  ## file is newer than the binary (it is untracked build output that
  ## survives a branch switch).
  let binary =
    when defined(windows): CliBinary & ".exe"
    else: CliBinary
  if not fileExists(binary) or
     newestSourceTime() > getLastModificationTime(binary):
    let cmd = quoteShellCommand(["nim", "c", "-d:release", "--threads:on",
      "--hints:off", "--warnings:off", "--path:" & RepoRoot / "src",
      "-o:" & binary, RepoRoot / "src" / "isonim_tui_serve.nim"])
    let exit = execShellCmd(cmd)
    doAssert exit == 0, "failed to build the CLI: " & cmd
  binary

proc freePort(): Port =
  ## A port nothing is listening on right now: bind port 0, read it, close.
  ## The kernel hands out an unprivileged port, so a user without special
  ## rights can bind it again.
  let s = newSocket()
  s.bindAddr(Port(0), "127.0.0.1")
  result = s.getLocalAddr()[1]
  s.close()

proc stopCli(p: Process) =
  if p.peekExitCode() == -1:
    p.terminate()
  discard p.waitForExit(ReplyTimeoutMs)
  p.close()

proc runCliToExit(args: openArray[string]): tuple[
    stdout, stderr: string, exitCode: int, timedOut: bool] =
  ## Run the CLI until it exits. Standard error is kept separate from
  ## standard output (`startProcess` merges them unless asked not to).
  ## A CLI that keeps running (one that bound a socket instead of
  ## refusing) is stopped and reported as timed out, which the caller's
  ## checks reject: a refusal that never happens must fail the test, not
  ## only a refusal whose text is wrong. The wait polls `peekExitCode`
  ## rather than `waitForExit(timeout)`, which kills the process on
  ## timeout and then reports the kill as the exit code.
  let p = startProcess(cliBinary(), args = args, options = {})
  let deadline = epochTime() + float(ReplyTimeoutMs) / 1000.0
  var code = p.peekExitCode()
  while code == -1 and epochTime() < deadline:
    sleep(10)
    code = p.peekExitCode()
  if code == -1:
    p.terminate()
    discard p.waitForExit(ReplyTimeoutMs)
    result = (p.outputStream.readAll(), p.errorStream.readAll(), -1, true)
  else:
    result = (p.outputStream.readAll(), p.errorStream.readAll(), code, false)
  p.close()

proc oneLineNaming(stderr, option: string): bool =
  ## Standard error is one line, and that line names `option`.
  let lines = stderr.strip(leading = false, trailing = true,
                           chars = {'\n', '\r'}).splitLines()
  lines.len == 1 and option in lines[0]

template refusedBeforeListen(args: openArray[string]; option: string) =
  let r = runCliToExit(args)
  checkpoint("args: " & args.join(" ") & " exit: " & $r.exitCode &
             " stderr: [" & r.stderr & "] stdout: [" & r.stdout & "]")
  check not r.timedOut
  check r.exitCode == 1
  check oneLineNaming(r.stderr, option)
  check r.stdout.len == 0
  check "listening on" notin r.stdout
  check "listening on" notin r.stderr
  check "ValueError" notin r.stderr
  check "IndexDefect" notin r.stderr
  check "unhandled exception" notin r.stderr

proc listenAndStop(args: openArray[string]; env: StringTableRef = nil): tuple[
    line: string, alive: bool] =
  ## Start the CLI and read the `listening on` line it prints after the
  ## bind. `readLine` returns when that line arrives or when the process
  ## ends (the line is then empty), so a CLI that refuses exits the read
  ## instead of waiting out a timer.
  let p = startProcess(cliBinary(), args = args, env = env, options = {})
  try:
    discard p.outputStream.readLine(result.line)
    result.alive = p.peekExitCode() == -1
  finally:
    stopCli(p)

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

suite "isonim-tui-serve: CLI option values":

  test "test_serve_cli_refuses_port_out_of_range_or_not_a_number":
    ## 70000, -1 and 65536 are outside 0..65535; `Port` keeps the lower
    ## 16 bits, so without a check they listen on 4464, 65535 and a
    ## kernel-picked port. `abc` is not a number and used to raise
    ## `ValueError`. Each must exit 1 with one line naming `--port`.
    for value in ["70000", "-1", "65536", "abc"]:
      refusedBeforeListen(["--port", value, "--app", "true"], "--port")

  test "test_serve_cli_refuses_option_without_its_value":
    ## Each of these options requires a value. As the last argument they
    ## used to raise `IndexDefect`. `--token-file` is not in this list:
    ## its path is optional.
    refusedBeforeListen(["--app", "true", "--port"], "--port")
    refusedBeforeListen(["--app", "true", "--address"], "--address")
    refusedBeforeListen(["--app", "true", "--static"], "--static")
    refusedBeforeListen(["--port", "0", "--app"], "--app")

  test "test_serve_cli_accepts_port_zero_and_a_free_port":
    ## 0 lets the kernel pick: the listening line names the port that
    ## was bound, never `:0`. A free port is bound as named.
    let zero = listenAndStop(["--port", "0", "--app", "true"])
    checkpoint("port 0 line: [" & zero.line & "]")
    check zero.alive
    check zero.line.startsWith("isonim-tui-serve listening on http://127.0.0.1:")
    check not zero.line.endsWith(":0")

    # Another process can take the port between `freePort` and the CLI's
    # bind; the CLI then ends without a listening line. Pick another one.
    var port: Port
    var named: tuple[line: string, alive: bool]
    for attempt in 1 .. 5:
      port = freePort()
      named = listenAndStop(["--port", $int(port), "--app", "true"])
      if named.line.len > 0: break
    checkpoint("free port " & $int(port) & " line: [" & named.line & "]")
    check named.alive
    check named.line.startsWith("isonim-tui-serve listening on http://127.0.0.1:")
    check named.line.endsWith(":" & $int(port))

  test "test_serve_cli_token_file_path_stays_optional":
    ## `--token-file` as the last argument keeps its optional path: the
    ## token goes to the per-user directory and the CLI listens. That
    ## directory is one of this test's own, so nothing is left in the
    ## user's (on Windows `terminate` gives the CLI no chance to remove
    ## the file).
    let dir = createTempDir("serve-cli-values-", "")
    defer: removeDir(dir)
    createDir(dir / "Temp")
    let env = newStringTable(
      when defined(windows): modeCaseInsensitive else: modeCaseSensitive)
    for key, value in envPairs(): env[key] = value
    env["XDG_RUNTIME_DIR"] = dir
    env["LOCALAPPDATA"] = dir
    let r = listenAndStop(["--port", "0", "--app", "true", "--token-file"], env)
    checkpoint("line: [" & r.line & "]")
    check r.alive
    check r.line.startsWith("isonim-tui-serve listening on http://127.0.0.1:")
