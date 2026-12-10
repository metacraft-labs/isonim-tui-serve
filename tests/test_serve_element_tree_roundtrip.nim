## test_serve_element_tree_roundtrip — RS-M13 element-tree codec.
##
## Asserts the hand-rolled JSON serializer in
## ``isonim_tui_serve/packet.nim`` produces byte-for-byte the locked
## wire shape, and that decoding the bytes round-trips back to the
## same manifest. Also asserts the ``boundsUnit: "cells"`` tag is
## present (the RS-M13 addition vs. the RS-M11 schema).

import std/[strutils, unittest]
import isonim_tui_serve

suite "RS-M13: element-tree body codec":

  test "encodeElementTreeBody emits the locked byte shape":
    let manifest = TuiElementTreeManifest(
      frameSeq: 7,
      surfaceCols: 80,
      surfaceRows: 24,
      elements: @[
        TuiElementEntry(
          id: "task_app/views/TaskRow#1",
          componentPath: "task_app/views/TaskRow#1",
          kind: "row",
          bounds: TuiElementBounds(x: 2, y: 5, w: 76, h: 1)),
        TuiElementEntry(
          id: "task_app/views/FilterBar",
          componentPath: "task_app/views/FilterBar",
          kind: "bar",
          bounds: TuiElementBounds(x: 0, y: 22, w: 80, h: 1))])

    let body = encodeElementTreeBody(manifest)
    const Expected =
      "{\"type\":\"element-tree\"" &
      ",\"boundsUnit\":\"cells\"" &
      ",\"frameSeq\":7" &
      ",\"surfaceCols\":80" &
      ",\"surfaceRows\":24" &
      ",\"elements\":[" &
        "{\"id\":\"task_app/views/TaskRow#1\"" &
        ",\"componentPath\":\"task_app/views/TaskRow#1\"" &
        ",\"kind\":\"row\"" &
        ",\"bounds\":{\"x\":2,\"y\":5,\"w\":76,\"h\":1}}," &
        "{\"id\":\"task_app/views/FilterBar\"" &
        ",\"componentPath\":\"task_app/views/FilterBar\"" &
        ",\"kind\":\"bar\"" &
        ",\"bounds\":{\"x\":0,\"y\":22,\"w\":80,\"h\":1}}" &
      "]}"
    check body == Expected

  test "decodeElementTreeBody round-trips":
    let manifest = TuiElementTreeManifest(
      frameSeq: 3,
      surfaceCols: 100,
      surfaceRows: 30,
      elements: @[
        TuiElementEntry(
          id: "a", componentPath: "demo/A", kind: "tile",
          bounds: TuiElementBounds(x: 0, y: 0, w: 10, h: 2)),
        TuiElementEntry(
          id: "b", componentPath: "demo/B", kind: "row",
          bounds: TuiElementBounds(x: 10, y: 0, w: 90, h: 2))])
    let body = encodeElementTreeBody(manifest)
    check isElementTreeBody(body)
    let decoded = decodeElementTreeBody(body)
    check decoded.frameSeq == manifest.frameSeq
    check decoded.surfaceCols == manifest.surfaceCols
    check decoded.surfaceRows == manifest.surfaceRows
    check decoded.elements.len == manifest.elements.len
    for i in 0 ..< manifest.elements.len:
      check decoded.elements[i].id == manifest.elements[i].id
      check decoded.elements[i].componentPath ==
            manifest.elements[i].componentPath
      check decoded.elements[i].kind == manifest.elements[i].kind
      check decoded.elements[i].bounds.x == manifest.elements[i].bounds.x
      check decoded.elements[i].bounds.y == manifest.elements[i].bounds.y
      check decoded.elements[i].bounds.w == manifest.elements[i].bounds.w
      check decoded.elements[i].bounds.h == manifest.elements[i].bounds.h

  test "decode rejects missing boundsUnit tag":
    const Body =
      "{\"type\":\"element-tree\"" &
      ",\"frameSeq\":1,\"surfaceCols\":80,\"surfaceRows\":24" &
      ",\"elements\":[]}"
    expect TuiPacketProtocolError:
      discard decodeElementTreeBody(Body)

  test "decode rejects wrong boundsUnit value":
    const Body =
      "{\"type\":\"element-tree\"" &
      ",\"boundsUnit\":\"pixels\"" &
      ",\"frameSeq\":1,\"surfaceCols\":80,\"surfaceRows\":24" &
      ",\"elements\":[]}"
    expect TuiPacketProtocolError:
      discard decodeElementTreeBody(Body)

  test "manifestKey is stable across calls":
    let manifest = TuiElementTreeManifest(
      frameSeq: 1,
      surfaceCols: 80,
      surfaceRows: 24,
      elements: @[
        TuiElementEntry(
          id: "a", componentPath: "demo/A", kind: "row",
          bounds: TuiElementBounds(x: 1, y: 2, w: 3, h: 4))])
    let key1 = manifestKey(manifest)
    let key2 = manifestKey(manifest)
    check key1 == key2
    check key1.contains("80x24")
    check key1.contains("a:1,2,3,4")

# ---------------------------------------------------------------------------
# Escaping, refusal and the cadence key. The bodies above use only
# identifier-safe strings and well-formed JSON, so they cannot tell a
# serializer that escapes per RFC 8259 from one that does not, or a decoder
# that refuses a malformed body with `TuiPacketProtocolError` (what a bridge
# turns into close status 1002) from one that crashes or guesses.
# ---------------------------------------------------------------------------

proc oneElement(id: string): TuiElementTreeManifest =
  TuiElementTreeManifest(frameSeq: 1, surfaceCols: 80, surfaceRows: 24,
    elements: @[TuiElementEntry(id: id, componentPath: "p", kind: "k",
      bounds: TuiElementBounds(x: 1, y: 2, w: 3, h: 4))])

const ValidBody =
  "{\"type\":\"element-tree\",\"boundsUnit\":\"cells\"" &
  ",\"frameSeq\":1,\"surfaceCols\":80,\"surfaceRows\":24" &
  ",\"elements\":[{\"id\":\"a\",\"componentPath\":\"p\",\"kind\":\"k\"" &
  ",\"bounds\":{\"x\":1,\"y\":2,\"w\":3,\"h\":4}}]}"

suite "RS-M13: element-tree escaping, refusals and manifestKey":

  test "strings are escaped per RFC 8259, byte for byte":
    let id = "q\"b\\n\nr\rt\tc\x01u\x1f sp"
    let body = encodeElementTreeBody(oneElement(id))
    check "\"id\":\"q\\\"b\\\\n\\nr\\rt\\tc\\u0001u\\u001f sp\"" in body
    check "\b\f".len == 2
    let bf = encodeElementTreeBody(oneElement("\b\f"))
    check "\"id\":\"\\b\\f\"" in bf

  test "escaped strings decode back to the original":
    for id in ["quote\"d", "back\\slash", "line\nbreak", "ctl\x01\x1f\x7f",
               "tab\tcr\r", "plain words", "utf8 \xC3\xA9"]:
      let decoded = decodeElementTreeBody(encodeElementTreeBody(oneElement(id)))
      checkpoint(id)
      check decoded.elements.len == 1
      check decoded.elements[0].id == id

  test "the valid reference body decodes":
    let m = decodeElementTreeBody(ValidBody)
    check m.surfaceCols == 80 and m.surfaceRows == 24
    check m.elements[0].bounds == TuiElementBounds(x: 1, y: 2, w: 3, h: 4)

  test "malformed bodies are refused with TuiPacketProtocolError":
    for bad in [
        "not json",
        "[]",
        ValidBody.replace("\"type\":\"element-tree\"",
                          "\"type\":\"select-story\""),
        ValidBody.replace("\"type\":\"element-tree\"", "\"type\":7"),
        ValidBody.replace("\"boundsUnit\":\"cells\"", "\"boundsUnit\":1"),
        ValidBody.replace("\"frameSeq\":1", "\"frameSeq\":\"1\""),
        ValidBody.replace("\"surfaceRows\":24", "\"surfaceRows\":2.5"),
        ValidBody.replace("\"elements\":[", "\"elements\":{\"e\":[") & "}",
        ValidBody.replace("\"elements\":[{", "\"elements\":[7,{"),
        ValidBody.replace("\"id\":\"a\"", "\"id\":1"),
        ValidBody.replace("\"kind\":\"k\"", "\"kind\":null"),
        ValidBody.replace("\"bounds\":{\"x\":1,\"y\":2,\"w\":3,\"h\":4}",
                          "\"bounds\":[1,2,3,4]"),
        ValidBody.replace("\"h\":4", "\"h\":\"4\""),
        ValidBody.replace(",\"h\":4", "")]:
      checkpoint(bad)
      expect TuiPacketProtocolError:
        discard decodeElementTreeBody(bad)

  test "isElementTreeBody probes the type tag, not any mention":
    check isElementTreeBody(ValidBody)
    check not isElementTreeBody(
      "{\"type\":\"select-story\",\"group\":\"g\",\"name\":\"element-tree\"" &
      ",\"kind\":\"k\",\"storyId\":\"element-tree\"}")
    check not isElementTreeBody(encodeCapsMeta(ClientCaps()))

  test "manifestKey changes with every id, bound and surface dimension":
    let base = oneElement("a")
    let key = manifestKey(base)
    var other = base
    other.elements[0].id = "b"
    check manifestKey(other) != key
    for i in 0 .. 3:
      var moved = base
      case i
      of 0: moved.elements[0].bounds.x = 9
      of 1: moved.elements[0].bounds.y = 9
      of 2: moved.elements[0].bounds.w = 9
      else: moved.elements[0].bounds.h = 9
      check manifestKey(moved) != key
    var resized = base
    resized.surfaceRows = 25
    check manifestKey(resized) != key
    resized = base
    resized.surfaceCols = 81
    check manifestKey(resized) != key
    # frameSeq is a counter, not content: the cadence rule emits only on
    # an (id, bounds) or surface change.
    var later = base
    later.frameSeq = 99
    check manifestKey(later) == key
