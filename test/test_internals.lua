-- Tests for pure functions exported via M._internals
-- Run with: nvim -l test/test_internals.lua

local T = require("test.harness")
local I = require("toolpath")._internals

-- ── format_base_uri ────────────────────────────────────────────────────

T.test("format_base_uri: SSH github URL", function()
  T.eq(I.format_base_uri("git@github.com:org/repo.git"), "github:org/repo")
end)

T.test("format_base_uri: HTTPS github URL", function()
  T.eq(I.format_base_uri("https://github.com/org/repo.git"), "github:org/repo")
end)

T.test("format_base_uri: SSH gitlab URL", function()
  T.eq(I.format_base_uri("git@gitlab.com:team/project.git"), "gitlab:team/project")
end)

T.test("format_base_uri: HTTPS without .git suffix", function()
  T.eq(I.format_base_uri("https://github.com/org/repo"), "github:org/repo")
end)

T.test("format_base_uri: nil input", function()
  T.eq(I.format_base_uri(nil), nil)
end)

T.test("format_base_uri: unrecognized format fallback", function()
  T.eq(I.format_base_uri("file:///local/repo"), "file:///local/repo")
end)

T.test("format_base_uri: nested path", function()
  T.eq(I.format_base_uri("git@github.com:org/sub/repo.git"), "github:org/sub/repo")
end)

-- ── build_parent_map ───────────────────────────────────────────────────

T.test("build_parent_map: linear chain", function()
  local entries = { { seq = 1 }, { seq = 2 }, { seq = 3 } }
  local map = I.build_parent_map(entries)
  T.eq(map, { [1] = 0, [2] = 1, [3] = 2 })
end)

T.test("build_parent_map: branching with alt entries", function()
  -- seq 1 → seq 2 (main), with an alt branch at seq 1 → seq 3
  local entries = {
    { seq = 1 },
    { seq = 2, alt = { { seq = 3 }, { seq = 4 } } },
  }
  local map = I.build_parent_map(entries)
  -- Main: 1→0, 2→1. Alt branch forks from same parent as seq 2 (i.e. 1): 3→1, 4→3
  T.eq(map[1], 0)
  T.eq(map[2], 1)
  T.eq(map[3], 1)
  T.eq(map[4], 3)
end)

T.test("build_parent_map: empty entries", function()
  local map = I.build_parent_map({})
  T.eq(map, {})
end)

-- ── find_step_ancestor ─────────────────────────────────────────────────

T.test("find_step_ancestor: direct parent is a step", function()
  local parent_map = { [1] = 0, [2] = 1, [3] = 2 }
  local step_seqs = { [2] = true }
  T.eq(I.find_step_ancestor(parent_map, 3, step_seqs), 2)
end)

T.test("find_step_ancestor: ancestor several levels up", function()
  local parent_map = { [1] = 0, [2] = 1, [3] = 2, [4] = 3 }
  local step_seqs = { [1] = true }
  T.eq(I.find_step_ancestor(parent_map, 4, step_seqs), 1)
end)

T.test("find_step_ancestor: no ancestor returns 0", function()
  local parent_map = { [1] = 0, [2] = 1 }
  local step_seqs = {}
  T.eq(I.find_step_ancestor(parent_map, 2, step_seqs), 0)
end)

T.test("find_step_ancestor: target seq is 0 (initial state)", function()
  local parent_map = { [1] = 0 }
  local step_seqs = {}
  T.eq(I.find_step_ancestor(parent_map, 1, step_seqs), 0)
end)

os.exit(T.run())
