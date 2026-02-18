local M = {}

function M.check()
  local health = vim.health

  health.start("toolpath.nvim")

  -- Plugin version
  local tp = require("toolpath")
  health.info("version: " .. tp.version)

  -- Neovim version
  if vim.fn.has("nvim-0.10") == 1 then
    health.ok("Neovim >= 0.10")
  else
    health.error("Neovim >= 0.10 required", "Update Neovim to 0.10 or later")
  end

  -- setup() called
  if tp._setup_done then
    health.ok("setup() has been called")
  else
    health.warn("setup() has not been called", {
      'Add require("toolpath").setup({...}) to your init.lua',
    })
  end

  -- Binary found
  local bin = tp._get_bin()
  if vim.fn.executable(bin) == 1 then
    health.ok("`" .. bin .. "` is executable")
  else
    health.error("`" .. bin .. "` not found or not executable", {
      "Install the Toolpath CLI: https://github.com/empathic-ai/toolpath",
      "Or set `bin` in setup() to the full path",
    })
    return
  end

  -- Binary is actually the Toolpath CLI (not some other `path`)
  local result = vim.system({ bin, "haiku" }, { text = true, timeout = 5000 }):wait()
  if result.code == 0 then
    health.ok("`" .. bin .. " haiku` works — confirmed Toolpath CLI")
  else
    health.error("`" .. bin .. "` exists but `" .. bin .. " haiku` failed", {
      "The binary may not be the Toolpath CLI",
      "stderr: " .. (result.stderr or "(empty)"),
    })
  end

  -- Session directory
  local session_dir = tp._get_session_dir()
  if session_dir then
    local stat = vim.uv.fs_stat(session_dir)
    if stat and stat.type == "directory" then
      -- Check writable by attempting to create and remove a temp file
      local test_path = session_dir .. "/.toolpath_health_check"
      local f = io.open(test_path, "w")
      if f then
        f:close()
        os.remove(test_path)
        health.ok("session directory exists and is writable: " .. session_dir)
      else
        health.error("session directory is not writable: " .. session_dir)
      end
    else
      health.warn("session directory does not exist: " .. session_dir, {
        "It will be created automatically on first use",
      })
    end
  else
    health.info("no session directory configured (record.dir not set)")
  end
end

return M
