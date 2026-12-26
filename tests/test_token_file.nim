## `token_file`: what `publishLaunchToken` puts at a path, what it refuses,
## and how the file goes away, on every system this library runs on.
##
## Real files and real processes, no mocks. The other process is this test
## program itself, started with an argument, so the suite needs no other
## program and runs on Windows as well. `test_serve_launch_token` tests the
## same rules on POSIX through the command.

import std/[os, osproc, streams, strutils, tempfiles, unittest]

import isonim_tui_serve/token_file {.all.}

when defined(windows):
  import std/winlean
else:
  import std/posix

const
  ChildFlag = "--as-child"
  LimitMs = 20_000
  TokenA = "a1".repeat(LaunchTokenHexLen div 2)
  TokenB = "b2".repeat(LaunchTokenHexLen div 2)

if paramCount() >= 3 and paramStr(1) == ChildFlag:
  # Publish, say so, and hold the file until the input ends.
  try:
    publishLaunchToken(paramStr(2), paramStr(3), onSignals = true)
  except TokenFileError as e:
    echo "refused: ", e.msg
    quit(3)
  when defined(windows):
    if paramCount() == 4 and paramStr(4).startsWith("event-"):
      discard removeOnConsoleEvent(int32(parseInt(paramStr(4)[6 .. ^1])))
      quit(0)
  echo "published"
  stdout.flushFile()
  if paramCount() == 4 and paramStr(4) == "interrupt":
    # What a user's Ctrl+C, or a supervisor's SIGTERM, does to it.
    when defined(windows):
      proc generateConsoleCtrlEvent(event, group: int32): WINBOOL {.stdcall,
        dynlib: "kernel32", importc: "GenerateConsoleCtrlEvent".}
      proc setConsoleCtrlHandler(handler: pointer; add: int32): WINBOOL {.
        stdcall, dynlib: "kernel32", importc: "SetConsoleCtrlHandler".}
      const CTRL_C_EVENT = 0'i32
      # A process started in a group of its own ignores Ctrl+C, and so do
      # those it starts: take it again.
      discard setConsoleCtrlHandler(nil, 0)
      if generateConsoleCtrlEvent(CTRL_C_EVENT, 0) == 0: quit(4)
    else:
      discard posix.kill(getpid(), SIGTERM)
    sleep(LimitMs)
    quit(5)
  discard stdin.readAll()
  removeLaunchTokenFile()
  quit(0)

proc publishElsewhere(path, token: string): tuple[p: Process, line: string] =
  ## Another process that publishes at `path`; its first line.
  result.p = startProcess(getAppFilename(), args = [ChildFlag, path, token],
                          options = {poStdErrToStdOut})
  result.line = result.p.outputStream.readLine()

proc endOf(p: Process): int =
  p.inputStream.close()
  result = p.waitForExit(LimitMs)
  p.close()

proc killed(p: Process) =
  ## End the process with no chance to clean up.
  p.kill()
  discard p.waitForExit(LimitMs)
  p.close()

proc entries(dir: string): seq[string] =
  for kind, name in walkDir(dir, relative = true): result.add(name)

suite "test_token_file":
  setup:
    let dir = createTempDir("isonim-tui-serve-token-", "")
    let path = dir / "launch.token"
  teardown:
    removeDir(dir)

  test "test_published_token_is_whole_and_alone":
    let (p, line) = publishElsewhere(path, TokenA)
    check line == "published"
    check readFile(path) == TokenA & "\n"
    check entries(dir) == @["launch.token"]
    check endOf(p) == 0
    check entries(dir).len == 0

  test "test_file_of_a_running_process_is_refused":
    let (first, line) = publishElsewhere(path, TokenA)
    check line == "published"
    when defined(windows):
      # There the lock also keeps every other program from writing it.
      expect IOError: writeFile(path, TokenB & "\n")
    let (second, answer) = publishElsewhere(path, TokenB)
    check answer.startsWith("refused: refusing the token file")
    check TokenB notin answer
    check endOf(second) == 3
    check readFile(path) == TokenA & "\n"
    check entries(dir) == @["launch.token"]
    check endOf(first) == 0

  test "test_leftover_of_a_killed_process_is_replaced":
    let (first, line) = publishElsewhere(path, TokenA)
    check line == "published"
    killed(first)
    check readFile(path) == TokenA & "\n"
    let (second, answer) = publishElsewhere(path, TokenB)
    check answer == "published"
    check readFile(path) == TokenB & "\n"
    check entries(dir) == @["launch.token"]
    check endOf(second) == 0
    check entries(dir).len == 0

  test "test_an_interrupt_removes_it":
    # `poDaemon` gives the child a console of its own on Windows, so the
    # event reaches nobody else.
    let p = startProcess(getAppFilename(),
                         args = [ChildFlag, path, TokenA, "interrupt"],
                         options = {poStdErrToStdOut, poDaemon})
    check p.outputStream.readLine() == "published"
    let status = p.waitForExit(LimitMs)
    p.close()
    check status notin [0, 4, 5]
    check entries(dir).len == 0

  when defined(windows):
    test "test_a_logoff_or_a_shutdown_does_not_remove_it":
      # A service gets these two when a user logs off or the system stops,
      # and runs on. The first three end the process.
      for (event, left) in [(5, 1), (6, 1), (0, 0), (1, 0), (2, 0)]:
        checkpoint("event " & $event)
        let p = startProcess(getAppFilename(),
                             args = [ChildFlag, path, TokenA, "event-" & $event],
                             options = {poParentStreams})
        check p.waitForExit(LimitMs) == 0
        p.close()
        check entries(dir).len == left

  test "test_any_other_file_is_refused_and_kept":
    for text in ["", "notes\n", TokenA, TokenA & "\n\n",
                 TokenA.toUpperAscii() & "\n"]:
      checkpoint(escape(text))
      writeFile(path, text)
      let (p, answer) = publishElsewhere(path, TokenB)
      check answer.startsWith("refused: ")
      check endOf(p) == 3
      check readFile(path) == text
      check entries(dir) == @["launch.token"]
    removeFile(path)
    createDir(path)
    let (p, answer) = publishElsewhere(path, TokenB)
    check answer.startsWith("refused: ")
    check endOf(p) == 3
    check dirExists(path)
    check entries(dir) == @["launch.token"]

  test "test_a_second_name_of_a_token_file_is_refused":
    # A file with two names is not one this module wrote.
    let other = dir / "other"
    writeFile(other, TokenA & "\n")
    createHardlink(other, path)
    let (p, answer) = publishElsewhere(path, TokenB)
    check answer.startsWith("refused: ")
    check endOf(p) == 3
    check readFile(other) == TokenA & "\n"
    check readFile(path) == TokenA & "\n"

  test "test_a_missing_directory_is_refused":
    let (p, answer) = publishElsewhere(dir / "none" / "launch.token", TokenA)
    check answer.startsWith("refused: ")
    check TokenA notin answer
    check endOf(p) == 3

  test "test_only_this_user_may_open_it":
    let (p, line) = publishElsewhere(path, TokenA)
    check line == "published"
    when defined(windows):
      # The system's own description of the file's access: this user is the
      # owner, and the one entry of a list that inherits nothing.
      proc getNamedSecurityInfoW(name: WideCString; kind, what: int32;
        owner, group, dacl, sacl: pointer;
        descriptor: var pointer): int32 {.stdcall, dynlib: "advapi32",
        importc: "GetNamedSecurityInfoW".}
      proc describe(descriptor: pointer; revision, what: int32;
        text: var pointer; len: pointer): WINBOOL {.stdcall,
        dynlib: "advapi32",
        importc: "ConvertSecurityDescriptorToStringSecurityDescriptorW".}
      const OwnerAndAccess = 5'i32
      var descriptor, text: pointer
      check getNamedSecurityInfoW(newWideCString(path), 1, OwnerAndAccess, nil,
                                  nil, nil, nil, descriptor) == 0
      check describe(descriptor, 1, OwnerAndAccess, text, nil) != 0
      let rules = $cast[WideCString](text)
      checkpoint(rules)
      let owner = rules[2 ..< rules.find("D:")]
      check rules.startsWith("O:") and owner.len > 0
      check rules.count('(') == 1
      check rules.endsWith("(A;;FA;;;" & owner & ")")
      check rules.find("D:P") > 0
    else:
      var st: Stat
      check stat(path.cstring, st) == 0
      check (int(st.st_mode) and 0o7777) == 0o600
      check st.st_uid == geteuid()
    check endOf(p) == 0

  test "test_default_path_is_in_the_users_own_directory":
    const variable =
      when defined(windows): "LOCALAPPDATA" else: "XDG_RUNTIME_DIR"
    let before = getEnv(variable)
    let had = existsEnv(variable)
    putEnv(variable, dir)
    let name = defaultLaunchTokenFile("server")
    check name.startsWith(dir)
    check name.endsWith("server-" & $getCurrentProcessId() & ".token")
    delEnv(variable)
    expect TokenFileError: discard defaultLaunchTokenFile("server")
    if had: putEnv(variable, before)
