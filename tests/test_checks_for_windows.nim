## The library and its command compile for Windows, and no part of it that is compiled
## there uses `std/posix`.
##
## `nim check --os:windows` runs on every host, so a change that breaks the
## Windows build is seen without a Windows machine. That alone is not
## enough: `nim check` accepts most calls into `std/posix` with a Windows
## target, although Windows has no such function or file. So the check runs
## with `std/posix` replaced by a module that is an error to import.
##
## CONTROLS. A module that imports `std/posix` must fail the same check for
## Windows, and only for that reason, or the replacement is not in effect;
## a module that imports it for other systems only must pass.
##
## NO MOCKS of the code under test: the real compiler on the real sources.
## What the Windows code does is tested by `test_token_file` and
## `test_serve_child_pipe`, which run on Windows too.

import std/[os, osproc, strutils, tempfiles, unittest]

const
  RepoRoot = currentSourcePath().parentDir.parentDir
  Refusal = "std/posix in a Windows build"

let nimExe =
  if fileExists(getCurrentCompilerExe()): getCurrentCompilerExe()
  else: findExe("nim")

proc checkForWindows(source: string): tuple[output: string, exitCode: int] =
  ## `nim check` with a Windows target on a program holding `source`.
  let dir = createTempDir("isonim-tui-serve-windows-", "")
  defer: removeDir(dir)
  writeFile(dir / "main.nim", source)
  writeFile(dir / "no_posix.nim", "{.error: \"" & Refusal & "\".}\n")
  writeFile(dir / "main.nims",
    "patchFile(\"stdlib\", \"posix\", \"no_posix\")\n")
  execCmdEx(quoteShellCommand([nimExe, "check", "--os:windows",
    "--threads:on", "--mm:orc", "--hints:off", "--warnings:off",
    "--styleCheck:usages", "--styleCheck:error",
    "--nimcache:" & dir / "cache", "--path:" & RepoRoot / "src",
    dir / "main.nim"]))

suite "test_checks_for_windows":
  setup:
    require nimExe.len > 0

  test "test_library_checks_without_posix":
    let r = checkForWindows("import isonim_tui_serve\n")
    checkpoint(r.output)
    check r.exitCode == 0
    check "Error:" notin r.output

  test "test_command_checks_without_posix":
    # Included, the command's own block is compiled as the main module's.
    const Command = RepoRoot / "src" / "isonim_tui_serve.nim"
    let r = checkForWindows("include " & escape(Command) & "\n" &
      "when not declared(main): {.error: \"the command was left out\".}\n")
    checkpoint(r.output)
    check r.exitCode == 0
    check "Error:" notin r.output

  test "test_control_an_import_of_posix_fails":
    let r = checkForWindows("import std/posix\ndiscard getpid()\n")
    checkpoint(r.output)
    check r.exitCode != 0
    check Refusal in r.output

  test "test_control_an_import_of_posix_elsewhere_passes":
    let r = checkForWindows(
      "when not defined(windows):\n  import std/posix\n  discard getpid()\n")
    checkpoint(r.output)
    check r.exitCode == 0
