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
##
## On POSIX systems removal goes by the file this process holds, not by its
## name alone: the path is unlinked only while it still names that file (the
## same device and inode as the held descriptor), so a file another launch has
## since put at the path is left alone.
##
## On Windows the same rules hold by other means. The new file belongs to
## this user and its access list names nobody else; a volume without access
## lists is refused. The server keeps it open for reading and lets others
## read or delete it but not write it, so whoever asks to write it is refused
## while the server runs: that is the lock, and the system drops it when the
## process ends. The file is put at the path by a rename that refuses any
## existing name. A leftover is opened for writing, which fails for the file
## of a running server, without following a link, passes the same checks, and
## is deleted through that handle first. A server ended with
## `TerminateProcess` leaves its file, as one killed with SIGKILL does.

import std/[os, oserrors, strutils, sysrand]

const LaunchTokenHexLen* = 64
  ## `2 * LaunchTokenBytes`: the text of a launch token.

type
  TokenFileError* = object of CatchableError
    ## The token file cannot be written. The message names the path and the
    ## reason, never the token.

proc refuse(path, why: string) {.noreturn.} =
  raise newException(TokenFileError,
    "refusing the token file " & path & ": " & why)

proc isTokenText(text: string): bool =
  ## Exactly `LaunchTokenHexLen` lowercase hex digits and a newline.
  if text.len != LaunchTokenHexLen + 1: return false
  for i in 0 ..< LaunchTokenHexLen:
    if text[i] notin {'0'..'9', 'a'..'f'}: return false
  text[LaunchTokenHexLen] == '\n'

proc tempNameFor(path: string): string =
  ## An unused name beside `path`, from the system's random generator.
  var nonce: array[8, byte]
  if not urandom(nonce):
    refuse(path, "no random bytes for a temporary name")
  var suffix = ""
  for b in nonce: suffix.add(toHex(int(b), 2).toLowerAscii())
  path & "." & suffix & ".tmp"

when defined(windows):
  include ./token_file_windows
else:
  include ./token_file_posix

proc defaultLaunchTokenFile*(name: string): string =
  ## `<name>-<pid>.token` in a per-user directory, not the shared `/tmp`:
  ## `$XDG_RUNTIME_DIR`, or `%LOCALAPPDATA%\Temp` on Windows. Raises
  ## `TokenFileError` when that variable is unset.
  const variable = when defined(windows): "LOCALAPPDATA" else: "XDG_RUNTIME_DIR"
  var dir = getEnv(variable)
  if dir.len == 0:
    raise newException(TokenFileError,
      "a token file without a path needs $" & variable)
  when defined(windows): dir = dir / "Temp"
  dir / (name & "-" & $getCurrentProcessId() & ".token")

proc publishLaunchToken*(path, token: string; onSignals = false) =
  ## Write `token` and a newline to a new file only this user can read and
  ## put it at `path`, as the module comment describes; keep it locked. With
  ## `onSignals`, also install process-wide handlers that remove it and end
  ## the process: for SIGINT, SIGTERM, SIGHUP and SIGQUIT, or on Windows for
  ## Ctrl+C, Ctrl+Break and the closing of the console.
  ## Raises `TokenFileError` when the path is refused or cannot be written,
  ## and when a file was already published by this process; whatever holds
  ## `path`, a leftover token file excepted, is then left as it was.
  if isPublished():
    raise newException(TokenFileError, "a token file is already published")
  placeAndHold(path, token & "\n")
  if onSignals: removeOnSignals()

proc removeLaunchTokenFile*() =
  ## Remove the published file, if any. For the exits a program handles
  ## itself, its own signal handlers included; with `onSignals` the signals
  ## (or console events) are handled already.
  removePublished()
