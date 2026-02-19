-- Tests for the public API surface (requires headless Neovim)
-- Run with: nvim -l test/test_api.lua

local T = require("test.harness")

-- ── Version ────────────────────────────────────────────────────────────

T.test("M.version is a semver string", function()
  local tp = require("toolpath")
  assert(type(tp.version) == "string", "version is not a string")
  assert(tp.version:match("^%d+%.%d+%.%d+"),
    "version does not match semver: " .. tp.version)
end)

-- ── Setup state ────────────────────────────────────────────────────────

T.test("M._setup_done is false before setup", function()
  -- Re-require to get a fresh module (setup hasn't been called in this process)
  local tp = require("toolpath")
  -- We haven't called setup, but the module may have been loaded already.
  -- In a fresh nvim -l invocation, _setup_done should still be false.
  T.eq(tp._setup_done, false)
end)

T.test("M._setup_done is true after setup", function()
  local tp = require("toolpath")
  tp.setup({})
  T.eq(tp._setup_done, true)
end)

-- ── Statusline ─────────────────────────────────────────────────────────

T.test("M.statusline returns empty string when not tracking", function()
  local tp = require("toolpath")
  T.eq(tp.statusline(), "")
end)

-- ── Internal accessors ─────────────────────────────────────────────────

T.test("M._get_bin returns 'path' by default", function()
  -- Need a fresh module to test default. Since we already called setup({}),
  -- and didn't set bin, it should still be the default.
  local tp = require("toolpath")
  T.eq(tp._get_bin(), "path")
end)

T.test("M._get_bin respects opts.bin", function()
  package.loaded["toolpath"] = nil
  local tp = require("toolpath")
  tp.setup({ bin = "/custom/path" })
  T.eq(tp._get_bin(), "/custom/path")
end)

T.test("M._get_session_dir returns nil without record config", function()
  package.loaded["toolpath"] = nil
  local tp = require("toolpath")
  tp.setup({})
  T.eq(tp._get_session_dir(), nil)
end)

-- ── Config validation ──────────────────────────────────────────────────

T.test("M.setup rejects invalid bin type", function()
  package.loaded["toolpath"] = nil
  local tp = require("toolpath")
  local ok, err = pcall(tp.setup, { bin = 42 })
  assert(not ok, "expected error for bin = 42")
  assert(tostring(err):find("bin"), "error should mention 'bin': " .. tostring(err))
end)

T.test("M.setup rejects invalid actor type", function()
  package.loaded["toolpath"] = nil
  local tp = require("toolpath")
  local ok, err = pcall(tp.setup, { actor = {} })
  assert(not ok, "expected error for actor = {}")
  assert(tostring(err):find("actor"), "error should mention 'actor': " .. tostring(err))
end)

T.test("M.setup rejects invalid record type", function()
  package.loaded["toolpath"] = nil
  local tp = require("toolpath")
  local ok, err = pcall(tp.setup, { record = "bad" })
  assert(not ok, "expected error for record = 'bad'")
  assert(tostring(err):find("record"), "error should mention 'record': " .. tostring(err))
end)

os.exit(T.run())
