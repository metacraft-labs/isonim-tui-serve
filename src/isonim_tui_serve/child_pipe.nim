## isonim_tui_serve/child_pipe — reads and writes the pipes of a hosted
## app, by the handles `osproc` gives.
##
## Neither a read nor a write waits: the bridge polls both between two turns
## of the async dispatcher. An app that is writing does not read, so a write
## that waited for it would keep the bridge from taking what it writes, and
## neither would go on. On POSIX the descriptors are made non-blocking. On
## Windows the pipe is asked how many bytes it holds before it is read, and
## its writing end is set to take what fits.

when defined(windows):
  import std/winlean

  const PIPE_NOWAIT = 1'i32

  proc setPipeState(pipe: Handle; mode: var int32;
                    maxCollection, timeout: pointer): WINBOOL {.stdcall,
    dynlib: "kernel32", importc: "SetNamedPipeHandleState", sideEffect.}
else:
  import std/[oserrors, posix]

type
  PipeState* = enum
    ## What one `readAvailable` found.
    pipeData    ## bytes were read
    pipeEmpty   ## nothing to read now; the app still holds the pipe
    pipeClosed  ## the app closed its end, or the pipe failed

proc makePollable*(pipe: FileHandle) =
  ## Prepare the reading end `pipe` for `readAvailable`.
  when defined(windows):
    discard
  else:
    let flags = fcntl(pipe, F_GETFL, 0)
    if flags == -1: return
    discard fcntl(pipe, F_SETFL, flags or O_NONBLOCK)

proc readAvailable*(pipe: FileHandle; data: var string;
                    maxLen: Positive = 4096): PipeState =
  ## Set `data` to at most `maxLen` bytes the app has written, without
  ## waiting for any. `pipe` must have been passed to `makePollable`.
  data.setLen(0)
  when defined(windows):
    var available: int32
    if not peekNamedPipe(Handle(pipe), lpTotalBytesAvail = addr available):
      return pipeClosed
    if available <= 0: return pipeEmpty
    data.setLen(min(int(available), maxLen))
    var got: int32
    if winlean.readFile(Handle(pipe), addr data[0], int32(data.len),
                        addr got, nil) == 0:
      data.setLen(0)
      return pipeClosed
    data.setLen(int(got))
    if got > 0: pipeData else: pipeEmpty
  else:
    data.setLen(maxLen)
    while true:
      let n = posix.read(pipe, addr data[0], data.len)
      if n > 0:
        data.setLen(int(n))
        return pipeData
      let e = cint(osLastError())
      if n < 0 and e == EINTR: continue
      data.setLen(0)
      return if n < 0 and (e == EAGAIN or e == EWOULDBLOCK): pipeEmpty
             else: pipeClosed

proc makeWritable*(pipe: FileHandle) =
  ## Prepare the writing end `pipe` for `writeAvailable`. The app's own end
  ## is not changed.
  when defined(windows):
    var mode: int32 = PIPE_NOWAIT
    discard setPipeState(Handle(pipe), mode, nil, nil)
  else:
    makePollable(pipe)

proc writeAvailable*(pipe: FileHandle; data: string; start: Natural): int =
  ## Write what the pipe has room for of `data`, from `start` on, without
  ## waiting: the number of bytes written, 0 when the pipe is full, or -1
  ## when the app has closed its end. `pipe` must have been passed to
  ## `makeWritable`, and `start` must be below `data.len`.
  when defined(windows):
    # A pipe may take nothing of a write that does not fit whole, so a
    # smaller part is tried until one fits or a single byte does not.
    var size = min(data.len - start, 4096)
    while true:
      var wrote: int32
      if winlean.writeFile(Handle(pipe), unsafeAddr data[start], int32(size),
                           addr wrote, nil) == 0:
        return -1
      if wrote > 0: return int(wrote)
      if size == 1: return 0
      size = size div 2
  else:
    while true:
      let n = posix.write(pipe, unsafeAddr data[start], data.len - start)
      if n > 0: return int(n)
      let e = cint(osLastError())
      if n < 0 and e == EINTR: continue
      return if n < 0 and (e == EAGAIN or e == EWOULDBLOCK): 0 else: -1
