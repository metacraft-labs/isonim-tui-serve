## isonim_tui_serve/token_file — hands a server's launch token to the
## program that started it, through a file only this user can read.
##
## One file per process. `publishLaunchToken` writes it before the server
## reports that it is listening, holds a lock on it while the process runs,
## and removes it when the process ends on SIGINT, SIGTERM, SIGHUP or
## SIGQUIT; `removeLaunchTokenFile` removes it on any other exit the
## program handles itself (an error out of its accept loop, a return from
## `main`). The `isonim_tui_serve` command and every program that embeds
## the server and offers `--token-file` use this module, so the rules
## below hold for all of them.
##
## A new file is created with `O_CREAT | O_EXCL` and mode 0600, which
## refuses any existing path, a symlink included. A server killed outright
## (SIGKILL, a crash) cannot remove its file, so an existing path is reused
## only when it is such a leftover: opened without following a symlink, a
## regular file of this user with one link, holding exactly a token, and
## with no lock on it. The lock is what tells a leftover from the file of a
## running server: the kernel drops it when that process ends, however it
## ends, and pids are reused. Anything else is refused.

import std/[os, oserrors, posix]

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

proc openTokenFile(path: string): cint =
  ## The descriptor of `path`, created new or reclaimed from a leftover,
  ## locked and empty. Raises `TokenFileError` otherwise.
  result = posix.open(path.cstring,
                      O_RDWR or O_CREAT or O_EXCL or O_CLOEXEC, Mode(0o600))
  if result >= 0:
    if flock(result, LOCK_EX or LOCK_NB) != 0:
      discard posix.close(result)
      discard posix.unlink(path.cstring)
      refuse(path, "cannot lock it")
    return
  if osLastError() != OSErrorCode(EEXIST):
    refuse(path, osErrorMsg(osLastError()))
  result = posix.open(path.cstring,
                      O_RDWR or O_NOFOLLOW or O_CLOEXEC or O_NONBLOCK)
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
  if ftruncate(fd, 0) != 0:
    discard posix.close(fd)
    refuse(path, osErrorMsg(osLastError()))

proc defaultLaunchTokenFile*(name: string): string =
  ## `$XDG_RUNTIME_DIR/<name>-<pid>.token`: a per-user directory, not the
  ## shared `/tmp`. Raises `TokenFileError` when `XDG_RUNTIME_DIR` is unset.
  let dir = getEnv("XDG_RUNTIME_DIR")
  if dir.len == 0:
    raise newException(TokenFileError,
      "a token file without a path needs $XDG_RUNTIME_DIR")
  dir / (name & "-" & $getCurrentProcessId() & ".token")

proc publishLaunchToken*(path, token: string) =
  ## Write `token` and a newline to `path` (mode 0600), keep it locked, and
  ## remove it when the process ends on SIGINT, SIGTERM, SIGHUP or SIGQUIT
  ## (handlers for those are installed here). Raises `TokenFileError` when
  ## the path is refused or cannot be written, and when a file was already
  ## published by this process.
  if publishedPath != nil:
    raise newException(TokenFileError, "a token file is already published")
  let fd = openTokenFile(path)
  let text = token & "\n"
  var off = 0
  while off < text.len:
    let w = posix.pwrite(fd, unsafeAddr text[off], text.len - off, Off(off))
    if w < 0:
      if osLastError() == OSErrorCode(EINTR): continue
      discard posix.close(fd)
      discard posix.unlink(path.cstring)
      raise newException(TokenFileError,
        "cannot write the token file " & path)
    off += int(w)
  discard fchmod(fd, Mode(0o600))
  publishedFd = fd
  let c = cast[cstring](allocShared0(path.len + 1))
  copyMem(c, unsafeAddr path[0], path.len)
  publishedPath = c
  var action: Sigaction
  action.sa_handler = removeTokenFileAndExit
  discard sigemptyset(action.sa_mask)
  for sig in [SIGTERM, SIGINT, SIGHUP, SIGQUIT]:
    discard sigaction(sig, action, nil)

proc removeLaunchTokenFile*() =
  ## Remove the published file, if any. For the exits a program handles
  ## itself; the signals above are handled already.
  if publishedPath != nil:
    discard posix.unlink(publishedPath)
