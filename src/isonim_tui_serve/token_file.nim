## isonim_tui_serve/token_file — hands a server's launch token to the
## program that started it, through a file only this user can read.
##
## One file per process. `publishLaunchToken` writes it before the server
## reports that it is listening and holds a lock on it while the process
## runs. `removeLaunchTokenFile` removes it on the exits the program handles
## itself (an error out of its accept loop, a return from `main`). Removal
## on SIGINT, SIGTERM, SIGHUP or SIGQUIT is opt-in, because the handlers
## are process-wide: a command-line program passes `onSignals = true`, and
## a program that embeds the server and has handlers of its own leaves it
## off and calls `removeLaunchTokenFile` from them. The `isonim_tui_serve`
## command and every program that embeds the server and offers
## `--token-file` use this module, so the rules below hold for all of them.
##
## The token is written to a new file beside the path, created with
## `O_CREAT | O_EXCL | O_NOFOLLOW` and mode 0600, set to 0600 again before
## any byte is written (whatever the umask), and locked. Only then is it
## put at the path: with `link`, which refuses any existing path, a
## symlink included; or, when the path holds a leftover, with `rename`
## over it. The path is therefore never a partly written file, and a
## leftover is replaced by the new file, never written into. A server
## killed outright (SIGKILL, a crash) cannot remove its file, so an
## existing path is replaced only when it is such a leftover: opened
## without following a symlink, a regular file of this user with one link,
## holding exactly a token, and with no lock on it. The lock is what tells
## a leftover from the file of a running server: the kernel drops it when
## that process ends, however it ends, and pids are reused. Anything else
## is refused and left as it is.

import std/[os, oserrors, posix, strutils]

const LaunchTokenHexLen* = 64
  ## `2 * LaunchTokenBytes`: the text of a launch token.

type
  TokenFileError* = object of CatchableError
    ## The token file cannot be written. The message names the path and the
    ## reason, never the token.

var publishedPath: cstring = nil
  ## The file this process published, for the signal handlers. Allocated
  ## outside the GC'd heap so a handler can read it at any moment.
var publishedFd: cint = -1
  ## Holds the lock for the life of the process.

var O_NOFOLLOW {.importc, header: "<fcntl.h>".}: cint
var LOCK_EX {.importc, header: "<sys/file.h>".}: cint
var LOCK_NB {.importc, header: "<sys/file.h>".}: cint
proc flock(fd, operation: cint): cint {.importc, header: "<sys/file.h>".}
proc c_rename(oldpath, newpath: cstring): cint {.importc: "rename", header: "<stdio.h>".}

proc removeTokenFileAndExit(sig: cint) {.noconv.} =
  # Async-signal-safe only: `unlink` and `_exit`.
  if publishedPath != nil:
    discard posix.unlink(publishedPath)
  exitnow(128 + sig)

proc refuse(path, why: string) {.noreturn.} =
  raise newException(TokenFileError,
    "refusing the token file " & path & ": " & why)

proc looksLikeTokenFile(fd: cint): bool =
  ## Exactly `LaunchTokenHexLen` lowercase hex digits and a newline.
  var buf = newString(LaunchTokenHexLen + 2)
  let n = posix.pread(fd, addr buf[0], buf.len, 0)
  if n != LaunchTokenHexLen + 1: return false
  for i in 0 ..< LaunchTokenHexLen:
    if buf[i] notin {'0'..'9', 'a'..'f'}: return false
  buf[LaunchTokenHexLen] == '\n'

proc checkLeftover(path: string): cint =
  ## The locked descriptor of the leftover token file at `path`. Raises
  ## `TokenFileError` when `path` is anything else.
  result = posix.open(path.cstring,
                      O_RDONLY or O_NOFOLLOW or O_CLOEXEC or O_NONBLOCK or
                      O_NOCTTY)
  if result < 0:
    refuse(path, "it exists (" & osErrorMsg(osLastError()) & ")")
  let fd = result
  var st: Stat
  if fstat(fd, st) != 0 or not S_ISREG(st.st_mode) or
     st.st_uid != geteuid() or st.st_nlink != 1 or
     not looksLikeTokenFile(fd):
    discard posix.close(fd)
    refuse(path, "it exists and is not a stale token file")
  if flock(fd, LOCK_EX or LOCK_NB) != 0:
    discard posix.close(fd)
    refuse(path, "a running server holds it")

proc newTokenFile(path, text: string): tuple[fd: cint, temp: string] =
  ## A new file beside `path` holding `text`: mode 0600, locked, not yet at
  ## `path`. Raises `TokenFileError`.
  var nonce: array[8, byte]
  let urandom = posix.open("/dev/urandom", O_RDONLY or O_CLOEXEC)
  if urandom < 0 or posix.read(urandom, addr nonce[0], nonce.len) != nonce.len:
    if urandom >= 0: discard posix.close(urandom)
    refuse(path, "no random bytes for a temporary name")
  discard posix.close(urandom)
  var suffix = ""
  for b in nonce: suffix.add(toHex(int(b), 2).toLowerAscii())
  let temp = path & "." & suffix & ".tmp"
  let fd = posix.open(temp.cstring,
                      O_WRONLY or O_CREAT or O_EXCL or O_NOFOLLOW or
                      O_CLOEXEC or O_NOCTTY, Mode(0o600))
  if fd < 0:
    refuse(path, "cannot create a file beside it (" &
                 osErrorMsg(osLastError()) & ")")
  proc fail(why: string) {.noreturn.} =
    discard posix.close(fd)
    discard posix.unlink(temp.cstring)
    refuse(path, why)
  # 0600 before the first byte: the creation mode is masked by the umask,
  # which may leave fewer bits but never more; set it exactly anyway.
  if fchmod(fd, Mode(0o600)) != 0:
    fail(osErrorMsg(osLastError()))
  if flock(fd, LOCK_EX or LOCK_NB) != 0:
    fail("cannot lock it")
  var off = 0
  while off < text.len:
    let w = posix.write(fd, unsafeAddr text[off], text.len - off)
    if w < 0:
      if osLastError() == OSErrorCode(EINTR): continue
      fail("cannot write it")
    off += int(w)
  (fd, temp)

proc placeTokenFile(path, temp: string) =
  ## Put the file at `temp` at `path`: `link` when the path is free,
  ## `rename` over a leftover token file. Removes `temp`. Raises
  ## `TokenFileError`, leaving `path` as it was.
  if posix.link(temp.cstring, path.cstring) == 0:
    discard posix.unlink(temp.cstring)
    return
  let err = osLastError()
  if err != OSErrorCode(EEXIST):
    discard posix.unlink(temp.cstring)
    refuse(path, osErrorMsg(err))
  var leftover: cint = -1
  try:
    leftover = checkLeftover(path)
  except TokenFileError as e:
    discard posix.unlink(temp.cstring)
    raise e
  # The leftover stays locked until it has been replaced, so a second
  # launch checking it at the same moment is refused.
  let renamed = c_rename(temp.cstring, path.cstring)
  let renameErr = osLastError()
  discard posix.close(leftover)
  if renamed != 0:
    discard posix.unlink(temp.cstring)
    refuse(path, osErrorMsg(renameErr))

proc defaultLaunchTokenFile*(name: string): string =
  ## `$XDG_RUNTIME_DIR/<name>-<pid>.token`: a per-user directory, not the
  ## shared `/tmp`. Raises `TokenFileError` when `XDG_RUNTIME_DIR` is unset.
  let dir = getEnv("XDG_RUNTIME_DIR")
  if dir.len == 0:
    raise newException(TokenFileError,
      "a token file without a path needs $XDG_RUNTIME_DIR")
  dir / (name & "-" & $getCurrentProcessId() & ".token")

proc publishLaunchToken*(path, token: string; onSignals = false) =
  ## Write `token` and a newline to a new file (mode 0600) and put it at
  ## `path`, as the module comment describes; keep it locked. With
  ## `onSignals`, also install process-wide handlers for SIGINT, SIGTERM,
  ## SIGHUP and SIGQUIT that remove it and end the process. Raises
  ## `TokenFileError` when the path is refused or cannot be written, and
  ## when a file was already published by this process; `path` is then
  ## left as it was.
  if publishedPath != nil:
    raise newException(TokenFileError, "a token file is already published")
  let (fd, temp) = newTokenFile(path, token & "\n")
  try:
    placeTokenFile(path, temp)
  except TokenFileError as e:
    discard posix.close(fd)
    raise e
  publishedFd = fd
  let c = cast[cstring](allocShared0(path.len + 1))
  copyMem(c, unsafeAddr path[0], path.len)
  publishedPath = c
  if onSignals:
    var action: Sigaction
    action.sa_handler = removeTokenFileAndExit
    discard sigemptyset(action.sa_mask)
    for sig in [SIGTERM, SIGINT, SIGHUP, SIGQUIT]:
      discard sigaction(sig, action, nil)

proc removeLaunchTokenFile*() =
  ## Remove the published file, if any. For the exits a program handles
  ## itself, its own signal handlers included; with `onSignals` the four
  ## signals are handled already.
  if publishedPath != nil:
    discard posix.unlink(publishedPath)
