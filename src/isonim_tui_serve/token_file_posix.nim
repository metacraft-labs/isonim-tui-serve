## The POSIX half of `token_file`, included by it: see its comment for the
## rules.

import std/posix

var publishedPath: cstring = nil
  ## The file this process published, for the signal handlers. Allocated
  ## outside the GC'd heap so a handler can read it at any moment.
var publishedFd: cint = -1
  ## Holds the lock for the life of the process.
var publishedDev: Dev
var publishedIno: Ino
  ## The device and inode of the file `publishedFd` holds, read once before
  ## it is published, so the signal handler compares without allocating.

var O_NOFOLLOW {.importc, header: "<fcntl.h>".}: cint
var LOCK_EX {.importc, header: "<sys/file.h>".}: cint
var LOCK_NB {.importc, header: "<sys/file.h>".}: cint
proc flock(fd, operation: cint): cint {.importc, header: "<sys/file.h>".}
proc c_rename(oldpath, newpath: cstring): cint {.importc: "rename", header: "<stdio.h>".}

proc unlinkIfStillPublished() =
  ## Unlink `publishedPath` only while it names the file `publishedFd`
  ## holds. Async-signal-safe: `open`, `fstat`, `close` and `unlink` only.
  if publishedPath == nil or publishedFd < 0: return
  let fd = posix.open(publishedPath,
                      O_RDONLY or O_NOFOLLOW or O_CLOEXEC or O_NONBLOCK or
                      O_NOCTTY)
  if fd < 0: return
  var st: Stat
  let same = fstat(fd, st) == 0 and st.st_dev == publishedDev and
             st.st_ino == publishedIno
  discard posix.close(fd)
  if same:
    discard posix.unlink(publishedPath)

proc removeTokenFileAndExit(sig: cint) {.noconv.} =
  # Async-signal-safe only: see `unlinkIfStillPublished`, then `_exit`.
  unlinkIfStillPublished()
  exitnow(128 + sig)

proc looksLikeTokenFile(fd: cint): bool =
  var buf = newString(LaunchTokenHexLen + 2)
  let n = posix.pread(fd, addr buf[0], buf.len, 0)
  if n < 0: return false
  buf.setLen(int(n))
  isTokenText(buf)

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
  let temp = tempNameFor(path)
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

proc placeAndHold(path, text: string) =
  ## Put a new file holding `text` at `path` and keep it locked.
  let (fd, temp) = newTokenFile(path, text)
  var st: Stat
  if fstat(fd, st) != 0:
    let why = osErrorMsg(osLastError())
    discard posix.unlink(temp.cstring)
    discard posix.close(fd)
    refuse(path, why)
  try:
    placeTokenFile(path, temp)
  except TokenFileError as e:
    discard posix.close(fd)
    raise e
  publishedDev = st.st_dev
  publishedIno = st.st_ino
  publishedFd = fd
  let c = cast[cstring](allocShared0(path.len + 1))
  copyMem(c, unsafeAddr path[0], path.len)
  publishedPath = c

proc isPublished(): bool = publishedPath != nil

proc removeOnSignals() =
  var action: Sigaction
  action.sa_handler = removeTokenFileAndExit
  discard sigemptyset(action.sa_mask)
  for sig in [SIGTERM, SIGINT, SIGHUP, SIGQUIT]:
    discard sigaction(sig, action, nil)

proc removePublished() = unlinkIfStillPublished()
