## isonim-tui-serve's files cite no private specification repository.
##
## WHY. This repository is public. A reader who follows a citation to a
## private repository gets a 404, and the citation leaks the name and layout
## of material that is not published. So a comment or a document that needs
## background from an internal design document states that background in
## place, or links a public source.
##
## WHAT THIS CHECKS. The organisation's private specification and
## project-management repositories are named `<project>-pm`, and were
## formerly named `<project>-specs`. A word ending in `-pm` or `-specs` is
## therefore a citation of one of them, under its current name or a retired
## one. The gate reports every such word in every text file of the checkout:
## sources, tests, the reference frontend, the documentation, the Justfile,
## the Nix and Reprobuild files and the CI configuration under `.github/`.
## It names no repository itself: the suffix is the rule.
##
## WHY THE GATE CANNOT PASS VACUOUSLY. It asserts the scope it read (enough
## files, and the files that once carried such citations among them) and
## runs the detector against planted lines that must be caught before
## trusting a clean tree.
##
## NO MOCKS: the real files of this checkout, read from the filesystem. It
## does not shell out to git, so it runs in any tree that holds the sources.

import std/[os, strutils, unittest]

const RepoRoot = currentSourcePath().parentDir.parentDir
  ## `tests/<this file>` -> the checkout root.

const
  Suffixes = ["-specs", "-pm"]
    ## The two name endings of a private specification repository. Planted
    ## lines below build their samples by concatenation, so this file is
    ## scanned like every other.
  HiddenDirs = [".github"]
    ## The one hidden directory holding tracked text: the CI configuration
    ## and the sibling clone-list. `.git` and hidden caches are skipped;
    ## `.agents/AGENTS.md` is a symbolic link to `AGENTS.md`.
  SkippedDirs = ["build", "nimcache", "node_modules", "result", "test-logs",
                 "bench-results", "playwright-report", "test-results"]
    ## Build and test outputs.

proc isNameChar(c: char): bool = c.isAlphaNumeric or c in {'_', '.', '-'}

proc citations*(line: string): seq[string] =
  ## Every word of `line` that ends in one of `Suffixes`: the suffix follows
  ## at least one letter or digit, and no letter, digit or `_` follows it.
  for suffix in Suffixes:
    var start = 0
    while true:
      let at = line.find(suffix, start)
      if at < 0: break
      start = at + suffix.len
      if at == 0 or not line[at - 1].isAlphaNumeric: continue
      let after = at + suffix.len
      if after < line.len and
          (line[after].isAlphaNumeric or line[after] == '_'):
        continue
      var first = at
      while first > 0 and line[first - 1].isNameChar: dec first
      result.add line[first ..< after]

proc isText(body: string): bool = '\0' notin body

proc collectFiles(dir, rel: string; acc: var seq[string]) =
  ## Walks `dir` (the checkout path `rel`), pruning hidden and build
  ## directories before descending. Symbolic links are not followed (their
  ## targets in the checkout are read directly; a Nix `result` link points
  ## outside it).
  for kind, name in walkDir(dir, relative = true, skipSpecial = true):
    let r = if rel.len == 0: name else: rel & "/" & name
    case kind
    of pcDir:
      if name in HiddenDirs or
          not (name.startsWith(".") or name in SkippedDirs):
        collectFiles(dir / name, r, acc)
    of pcFile:
      acc.add r
    else: discard

proc textFiles(): seq[string] =
  var all: seq[string]
  collectFiles(RepoRoot, "", all)
  for f in all:
    if readFile(RepoRoot / f).isText: result.add f

suite "the detector catches a planted citation":
  # The positive controls: a detector that cannot see these lines would
  # report every tree clean.
  let specs = "-" & "specs"
  let pm = "-" & "pm"
  test "a repository name, in prose and in a path":
    check citations("# see example" & specs & "/Some-Spec.md") ==
      @["example" & specs]
    check citations("governed by `acme" & pm & "/policies/x.md`") ==
      @["acme" & pm]
    check citations("## ``tool" & specs & "/Package-Model.md``") ==
      @["tool" & specs]
    check citations("the `acme" & pm & "` repo") == @["acme" & pm]
    check citations("in the acme" & specs) == @["acme" & specs]
    check citations("Front" & pm & " and back" & specs & ".") ==
      @["back" & specs, "Front" & pm]
  test "a dotted or hyphenated name is reported whole":
    check citations("see my-project" & pm & ".") == @["my-project" & pm]
  test "words that merely contain the suffix are not citations":
    check citations("the trace-format-spec, a single spec").len == 0
    check citations("a run" & pm & "ap call").len == 0
    check citations("npm install && npx playwright test").len == 0
    check citations("at 3 " & pm[1 .. ^1] & ", " & specs[1 .. ^1]).len == 0
    check citations("acme" & pm & "_local").len == 0
    check citations("acme" & specs & "ification").len == 0
    check citations("a list " & specs & " and " & pm).len == 0

suite "the checkout's files":
  let files = textFiles()
  echo "  scanned ", files.len, " text files"

  test "the gate read the right tree":
    check files.len >= 30
    for f in ["AGENTS.md", "Justfile", "repro.nim", "config.nims",
              "isonim_tui_serve.nimble", "flake.nix",
              ".github/sibling-repos",
              ".github/workflows/ci.yml",
              ".github/workflows/ci-reprobuild.yml",
              "src/isonim_tui_serve.nim",
              "src/isonim_tui_serve/packet.nim",
              "static/index.html",
              "tests/test_serve_packet_bridge.nim",
              "tests/test_no_private_spec_citations.nim"]:
      checkpoint "expected to scan " & f
      check f in files

  test "no file cites a private specification repository":
    for f in files:
      let lines = readFile(RepoRoot / f).splitLines
      for n, line in lines:
        for c in citations(line):
          checkpoint f & ":" & $(n + 1) & ": " & c
          fail()
