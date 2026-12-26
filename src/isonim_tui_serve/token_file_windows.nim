## The Windows half of `token_file`, included by it: see its comment for the
## rules.

import std/[widestrs, winlean]

const
  FILE_SHARE_NONE = 0'i32
  CREATE_NEW_FILE = 1'i32
  TOKEN_QUERY = 8'i32
  TokenUserClass = 1'i32
  FileDispositionClass = 4'i32
  SE_FILE_OBJECT = 1'i32
  OWNER_SECURITY_INFORMATION = 1'i32
  SDDL_REVISION_1 = 1'i32
  FILE_TYPE_DISK = 1'i32
  FILE_PERSISTENT_ACLS = 8'i32
  ERROR_SHARING_VIOLATION = 32'i32
  ERROR_ALREADY_EXISTS = 183'i32
  DELETE_ACCESS = 0x00010000'i32
  CTRL_C_EVENT = 0'i32
  CTRL_BREAK_EVENT = 1'i32
  CTRL_CLOSE_EVENT = 2'i32

type
  Sid = pointer
  TokenUser = object
    sid: Sid
    attributes: int32

proc openProcessToken(process: Handle; access: int32;
                      token: var Handle): WINBOOL {.stdcall,
  dynlib: "advapi32", importc: "OpenProcessToken", sideEffect.}
proc getTokenInformation(token: Handle; class: int32; info: pointer;
                         len: int32; needed: var int32): WINBOOL {.stdcall,
  dynlib: "advapi32", importc: "GetTokenInformation", sideEffect.}
proc convertSidToStringSidW(sid: Sid; text: var pointer): WINBOOL {.stdcall,
  dynlib: "advapi32", importc: "ConvertSidToStringSidW", sideEffect.}
proc convertSddl(text: WideCString; revision: int32; descriptor: var pointer;
                 size: pointer): WINBOOL {.stdcall, dynlib: "advapi32",
  importc: "ConvertStringSecurityDescriptorToSecurityDescriptorW", sideEffect.}
proc getSecurityInfo(file: Handle; kind, what: int32; owner: var Sid;
                     group, dacl, sacl: pointer;
                     descriptor: var pointer): int32 {.stdcall,
  dynlib: "advapi32", importc: "GetSecurityInfo", sideEffect.}
proc equalSid(a, b: Sid): WINBOOL {.stdcall, dynlib: "advapi32",
  importc: "EqualSid", sideEffect.}
proc localFree(p: pointer): pointer {.stdcall, dynlib: "kernel32",
  importc: "LocalFree", sideEffect.}
proc getFileType(file: Handle): int32 {.stdcall, dynlib: "kernel32",
  importc: "GetFileType", sideEffect.}
proc getVolumeFlags(file: Handle; name: pointer; nameLen: int32;
                    serial, component: pointer; flags: var int32;
                    fsName: pointer; fsNameLen: int32): WINBOOL {.stdcall,
  dynlib: "kernel32", importc: "GetVolumeInformationByHandleW", sideEffect.}
proc setFileInformation(file: Handle; class: int32; info: pointer;
                        len: int32): WINBOOL {.stdcall, dynlib: "kernel32",
  importc: "SetFileInformationByHandle", sideEffect.}
proc setConsoleCtrlHandler(handler: proc (event: int32): WINBOOL {.stdcall.};
                           add: WINBOOL): WINBOOL {.stdcall,
  dynlib: "kernel32", importc: "SetConsoleCtrlHandler", sideEffect.}
proc deleteFileRaw(path: pointer): WINBOOL {.stdcall, dynlib: "kernel32",
  importc: "DeleteFileW", sideEffect.}

var publishedPath: pointer = nil
  ## The file this process published, as UTF-16, for the console handler.
  ## Allocated outside the GC'd heap so a handler can read it at any moment.
var publishedHandle: Handle = INVALID_HANDLE_VALUE
  ## Holds the lock for the life of the process.

{.push stackTrace: off, checks: off.}
proc removeOnConsoleEvent(event: int32): WINBOOL {.stdcall.} =
  # Runs on a thread the system made: no Nim memory, one system call. 0
  # passes the event on, and the next handler ends the process on these
  # three. A service gets others, a user's logoff among them, and runs on.
  if event in [CTRL_C_EVENT, CTRL_BREAK_EVENT, CTRL_CLOSE_EVENT] and
     publishedPath != nil:
    discard deleteFileRaw(publishedPath)
  0
{.pop.}

proc lastError(): string = osErrorMsg(osLastError())

proc withUserSid(path: string; action: proc (sid: Sid)) =
  ## Call `action` with this user's SID. Raises `TokenFileError` when the
  ## system does not say who that is.
  var token: Handle
  if openProcessToken(getCurrentProcess(), TOKEN_QUERY, token) == 0:
    refuse(path, "cannot tell which user this is (" & lastError() & ")")
  defer: discard closeHandle(token)
  var info: array[32, uint64]  # aligned; a TOKEN_USER is at most 84 bytes
  var needed: int32
  if getTokenInformation(token, TokenUserClass, addr info[0],
                         int32(sizeof(info)), needed) == 0:
    refuse(path, "cannot tell which user this is (" & lastError() & ")")
  action(cast[ptr TokenUser](addr info[0]).sid)

proc createPrivateFile(path, temp: string): Handle =
  ## A new file at `temp`, open for writing and shared with nobody, that
  ## belongs to this user and that only this user may open.
  var file = INVALID_HANDLE_VALUE
  withUserSid(path) do (sid: Sid):
    var sidText: pointer
    if convertSidToStringSidW(sid, sidText) == 0:
      refuse(path, "cannot name this user (" & lastError() & ")")
    let user = $cast[WideCString](sidText)
    discard localFree(sidText)
    # Owner: this user. One entry, all access for this user, and none
    # inherited from the directory.
    let rules = newWideCString("O:" & user & "D:P(A;;FA;;;" & user & ")")
    var attributes: SECURITY_ATTRIBUTES
    attributes.nLength = int32(sizeof(attributes))
    if convertSddl(rules, SDDL_REVISION_1, attributes.lpSecurityDescriptor,
                   nil) == 0:
      refuse(path, "cannot describe its access (" & lastError() & ")")
    file = createFileW(newWideCString(temp), GENERIC_WRITE or GENERIC_READ,
                       FILE_SHARE_NONE, addr attributes, CREATE_NEW_FILE,
                       FILE_ATTRIBUTE_NORMAL, 0)
    let why = lastError()
    discard localFree(attributes.lpSecurityDescriptor)
    if file == INVALID_HANDLE_VALUE:
      refuse(path, "cannot create a file beside it (" & why & ")")
  file

proc readTokenText(file: Handle): string =
  ## At most one byte more than a token file holds, from the start.
  result = newString(LaunchTokenHexLen + 2)
  var got: int32
  if winlean.readFile(file, addr result[0], int32(result.len), addr got,
                      nil) == 0:
    got = 0
  result.setLen(int(got))

proc newTokenFile(path, text: string): tuple[file: Handle, temp: string] =
  ## A new file beside `path` holding `text`: for this user only, locked, not
  ## yet at `path`. Raises `TokenFileError`.
  let temp = tempNameFor(path)
  let writing = createPrivateFile(path, temp)
  proc fail(why: string) {.noreturn.} =
    discard deleteFileW(newWideCString(temp))
    refuse(path, why)
  var flags, wrote: int32
  var why = ""
  if getVolumeFlags(writing, nil, 0, nil, nil, flags, nil, 0) == 0:
    why = lastError()
  elif (flags and FILE_PERSISTENT_ACLS) == 0:
    why = "its volume cannot keep a file to one user"
  elif winlean.writeFile(writing, unsafeAddr text[0], int32(text.len),
                         addr wrote, nil) == 0 or int(wrote) != text.len:
    why = "cannot write it"
  discard closeHandle(writing)
  if why.len > 0: fail(why)
  let held = createFileW(newWideCString(temp), GENERIC_READ,
                         FILE_SHARE_READ or FILE_SHARE_DELETE, nil,
                         OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, 0)
  if held == INVALID_HANDLE_VALUE: fail("cannot lock it")
  if readTokenText(held) != text:
    discard closeHandle(held)
    fail("it changed while it was written")
  (held, temp)

proc deleteLeftover(path: string) =
  ## Delete the leftover token file at `path`. Raises `TokenFileError`, and
  ## deletes nothing, when `path` is anything else.
  let file = createFileW(newWideCString(path),
                         GENERIC_READ or GENERIC_WRITE or DELETE_ACCESS,
                         FILE_SHARE_NONE, nil, OPEN_EXISTING,
                         FILE_FLAG_OPEN_REPARSE_POINT, 0)
  if file == INVALID_HANDLE_VALUE:
    let e = osLastError()
    if int32(e) == ERROR_SHARING_VIOLATION:
      refuse(path, "a running server or another program holds it")
    refuse(path, "it exists (" & osErrorMsg(e) & ")")
  defer: discard closeHandle(file)
  var info: BY_HANDLE_FILE_INFORMATION
  var ours = getFileType(file) == FILE_TYPE_DISK and
             getFileInformationByHandle(file, addr info) != 0 and
             (info.dwFileAttributes and (FILE_ATTRIBUTE_DIRECTORY or
                                         FILE_ATTRIBUTE_REPARSE_POINT)) == 0 and
             info.nNumberOfLinks == 1 and isTokenText(readTokenText(file))
  if ours:
    var owner: Sid
    var descriptor: pointer
    ours = getSecurityInfo(file, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION,
                           owner, nil, nil, nil, descriptor) == 0
    if ours:
      defer: discard localFree(descriptor)
      withUserSid(path) do (sid: Sid):
        ours = equalSid(owner, sid) != 0
  if not ours:
    refuse(path, "it exists and is not a stale token file")
  var delete = 1'u8
  if setFileInformation(file, FileDispositionClass, addr delete, 1) == 0:
    refuse(path, lastError())

proc placeAndHold(path, text: string) =
  ## Put a new file holding `text` at `path` and keep it locked.
  let (file, temp) = newTokenFile(path, text)
  let source = newWideCString(temp)
  let target = newWideCString(path)
  proc giveUp() =
    discard deleteFileW(source)
    discard closeHandle(file)
  if moveFileW(source, target) == 0:
    let e = osLastError()
    if int32(e) notin [ERROR_FILE_EXISTS, ERROR_ALREADY_EXISTS]:
      giveUp()
      refuse(path, osErrorMsg(e))
    try:
      deleteLeftover(path)
    except TokenFileError as e:
      giveUp()
      raise e
    if moveFileW(source, target) == 0:
      let why = lastError()
      giveUp()
      refuse(path, why)
  let bytes = (target.len + 1) * sizeof(Utf16Char)
  let kept = allocShared0(bytes)
  copyMem(kept, addr target[0], bytes)
  publishedHandle = file
  publishedPath = kept

proc isPublished(): bool = publishedPath != nil

proc removeOnSignals() =
  discard setConsoleCtrlHandler(removeOnConsoleEvent, 1)

proc removePublished() =
  ## The name is gone only when the last handle is closed, on some versions
  ## of the system, so ours is closed as well. A second call finds nothing.
  let path = publishedPath
  if path == nil: return
  publishedPath = nil
  discard deleteFileRaw(path)
  discard closeHandle(publishedHandle)
  publishedHandle = INVALID_HANDLE_VALUE
