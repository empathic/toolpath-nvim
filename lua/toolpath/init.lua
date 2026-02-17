-- toolpath.nvim — Track Neovim editing history as Toolpath documents
--
-- Thin wrapper around `path track` CLI subcommands.
-- Hooks TextChanged events, maps undo-tree sequences to Toolpath steps.

local M = {}

-- Per-buffer state: { session_path, last_seq }
local buf_state = {}

-- Resolved path to the `path` binary (set via setup or found on $PATH)
local path_bin = "path"

-- Default actor (overridable per :ToolpathStart call)
local default_actor = nil

-- Actor definitions JSON string (pre-encoded at setup time)
local actor_def_json = nil

-- Optional Path metadata
local default_title = nil
local default_source = nil

-- Session directory (required for auto mode, optional for manual)
local default_session_dir = nil

-- ── Helpers ──────────────────────────────────────────────────────────────

local function get_actor(override)
  return override or default_actor or ("human:" .. (vim.env.USER or "unknown"))
end

local function get_buffer_text(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  return table.concat(lines, "\n") .. "\n"
end

local function run_cmd(args, stdin_text)
  local cmd = { path_bin, "track", unpack(args) }
  local result = vim.system(cmd, {
    stdin = stdin_text,
    text = true,
    timeout = 5000,
  }):wait()

  if result.code ~= 0 then
    local stderr = result.stderr or ""
    vim.notify("[toolpath] command failed: " .. stderr, vim.log.levels.ERROR)
    return nil
  end

  return vim.trim(result.stdout or "")
end

--- Build a map of seq → parent_seq from undotree().entries.
--- The entries list is the current undo path; each entry's `alt` field
--- holds branches that were replaced at that point.
local function build_parent_map(entries, parent_seq, map)
  map = map or {}
  parent_seq = parent_seq or 0
  for _, entry in ipairs(entries) do
    map[entry.seq] = parent_seq
    if entry.alt then
      -- Alt branches fork from the same parent as this entry
      build_parent_map(entry.alt, parent_seq, map)
    end
    parent_seq = entry.seq
  end
  return map
end

--- Walk up the undo tree parent chain from `seq` until we find a seq
--- that has a recorded step (is in step_seqs) or reach 0 (initial state).
local function find_step_ancestor(parent_map, seq, step_seqs)
  local cur = seq
  while cur and cur > 0 do
    local parent = parent_map[cur]
    if parent == nil then return 0 end
    if step_seqs[parent] or parent == 0 then
      return parent
    end
    cur = parent
  end
  return 0
end

-- ── Core operations ──────────────────────────────────────────────────────

local function on_text_changed(bufnr)
  local state = buf_state[bufnr]
  if not state then return end
  if state.replaying then return end

  local tree = vim.fn.undotree()
  local cur_seq = tree.seq_cur or 0
  local seq_last = tree.seq_last or 0

  -- Only act when the undo sequence actually changes
  if cur_seq == state.last_seq then return end

  local is_new_edit = (seq_last > state.last_seq_last)
  local prev_seq = state.last_seq
  state.last_seq = cur_seq
  state.last_seq_last = seq_last

  if is_new_edit then
    -- Check for intermediate undo entries (TextChanged batched > 1 entry)
    local gap = cur_seq - prev_seq
    if gap > 1 then
      state.replaying = true
      local parent_map = build_parent_map(tree.entries)
      for seq = prev_seq + 1, cur_seq - 1 do
        vim.cmd("silent! undo " .. seq)
        local content = get_buffer_text(bufnr)
        run_cmd({
          "step",
          "--session", state.session_path,
          "--seq", tostring(seq),
          "--parent-seq", tostring(parent_map[seq] or prev_seq),
        }, content)
        state.step_seqs[seq] = true
      end
      -- Restore to current seq
      vim.cmd("silent! undo " .. cur_seq)
      state.replaying = false
    end

    -- Record the current edit
    local content = get_buffer_text(bufnr)
    local result = run_cmd({
      "step",
      "--session", state.session_path,
      "--seq", tostring(cur_seq),
      "--parent-seq", tostring(prev_seq),
    }, content)
    state.step_seqs[cur_seq] = true

    if result and result ~= "skip" then
      vim.notify("[toolpath] " .. result, vim.log.levels.DEBUG)
    end
  else
    -- Navigation (undo/redo/mundo): cache content and inherit step mapping
    -- so branches from this point wire to the correct parent step.
    local parent_map = build_parent_map(tree.entries)
    local ancestor = find_step_ancestor(parent_map, cur_seq, state.step_seqs)

    local visit_args = {
      "visit",
      "--session", state.session_path,
      "--seq", tostring(cur_seq),
      "--inherit-from", tostring(ancestor),
    }
    run_cmd(visit_args, get_buffer_text(bufnr))
  end
end

--- @param actor_override string|nil
--- @param quiet boolean|nil  suppress notifications (used by auto mode)
function M.start(actor_override, quiet)
  local bufnr = vim.api.nvim_get_current_buf()
  if buf_state[bufnr] then
    if not quiet then
      vim.notify("[toolpath] already tracking this buffer", vim.log.levels.WARN)
    end
    return
  end

  local file = vim.api.nvim_buf_get_name(bufnr)
  if file == "" then return end

  -- Skip special buffers
  local bt = vim.bo[bufnr].buftype
  if bt ~= "" then return end

  local actor = get_actor(actor_override)
  local content = get_buffer_text(bufnr)

  local init_args = { "init", "--file", file, "--actor", actor }
  if actor_def_json then
    table.insert(init_args, "--actor-def")
    table.insert(init_args, actor_def_json)
  end
  if default_title then
    table.insert(init_args, "--title")
    table.insert(init_args, default_title)
  end
  if default_source then
    table.insert(init_args, "--source")
    table.insert(init_args, default_source)
  end
  if default_session_dir then
    table.insert(init_args, "--session-dir")
    table.insert(init_args, default_session_dir)
  end

  local session_path = run_cmd(init_args, content)
  if not session_path then return end

  local tree = vim.fn.undotree()
  buf_state[bufnr] = {
    session_path = session_path,
    last_seq = tree.seq_cur or 0,
    last_seq_last = tree.seq_last or 0,
    step_seqs = {},    -- seqs that have recorded steps (for ancestor lookup)
    replaying = false, -- guard against re-entrancy during gap replay
  }

  -- Set up autocommands for this buffer
  local group = vim.api.nvim_create_augroup("ToolpathTrack_" .. bufnr, { clear = true })

  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = group,
    buffer = bufnr,
    callback = function() on_text_changed(bufnr) end,
  })

  vim.api.nvim_create_autocmd({ "BufUnload", "VimLeavePre" }, {
    group = group,
    buffer = bufnr,
    callback = function() M.stop(bufnr) end,
    once = true,
  })

  if not quiet then
    vim.notify("[toolpath] tracking started: " .. session_path, vim.log.levels.INFO)
  end
end

function M.stop(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local state = buf_state[bufnr]
  if not state then return end

  run_cmd({ "close", "--session", state.session_path, "--pretty" })

  -- Clean up
  pcall(vim.api.nvim_del_augroup_by_name, "ToolpathTrack_" .. bufnr)
  buf_state[bufnr] = nil
  vim.notify("[toolpath] tracking stopped", vim.log.levels.INFO)
end

function M.note(intent)
  local bufnr = vim.api.nvim_get_current_buf()
  local state = buf_state[bufnr]
  if not state then
    vim.notify("[toolpath] not tracking this buffer", vim.log.levels.WARN)
    return
  end

  run_cmd({ "note", "--session", state.session_path, "--intent", intent })
  vim.notify("[toolpath] noted: " .. intent, vim.log.levels.INFO)
end

function M.export(output_file)
  local bufnr = vim.api.nvim_get_current_buf()
  local state = buf_state[bufnr]
  if not state then
    vim.notify("[toolpath] not tracking this buffer", vim.log.levels.WARN)
    return
  end

  local args = { "export", "--session", state.session_path, "--pretty" }
  local result = run_cmd(args)
  if not result then return end

  if output_file and output_file ~= "" then
    local f = io.open(output_file, "w")
    if f then
      f:write(result .. "\n")
      f:close()
      vim.notify("[toolpath] exported to " .. output_file, vim.log.levels.INFO)
    else
      vim.notify("[toolpath] failed to write " .. output_file, vim.log.levels.ERROR)
    end
  else
    -- Open in a new scratch buffer
    vim.cmd("new")
    local new_buf = vim.api.nvim_get_current_buf()
    vim.bo[new_buf].buftype = "nofile"
    vim.bo[new_buf].filetype = "json"
    local lines = vim.split(result, "\n")
    vim.api.nvim_buf_set_lines(new_buf, 0, -1, false, lines)
  end
end

-- ── Setup ────────────────────────────────────────────────────────────────

--- Configure the plugin.
---@param opts table
---   - bin: string — path to the `path` binary
---   - actor: string — default actor (e.g. "human:alex")
---   - actors: table — actor definitions, keyed by actor string, e.g.:
---       { ["human:alex"] = { name = "Alex", identities = {{ system = "email", id = "alex@example.com" }} } }
---   - title: string — default Path title (e.g. "Editing session")
---   - source: string — default Path source (e.g. "neovim")
---   - record: table — where to write session files
---       { dir = "~/.local/share/toolpath" }                          — record all files
---       { dir = "~/.local/share/toolpath", pattern = "*.rs" }        — only matching files
---       { dir = "~/.local/share/toolpath", auto = false }            — manual :ToolpathStart only
function M.setup(opts)
  opts = opts or {}
  if opts.bin then path_bin = opts.bin end
  if opts.actor then default_actor = opts.actor end
  if opts.actors then
    actor_def_json = vim.json.encode(opts.actors)
  end
  if opts.title then default_title = opts.title end
  if opts.source then default_source = opts.source end

  if opts.record then
    if type(opts.record) ~= "table" or not opts.record.dir then
      vim.notify("[toolpath] record requires { dir = '...' }", vim.log.levels.ERROR)
      return
    end
    default_session_dir = vim.fn.expand(opts.record.dir)
    vim.fn.mkdir(default_session_dir, "p")
    if opts.record.auto ~= false then
      local pattern = opts.record.pattern or "*"
      vim.api.nvim_create_autocmd("BufReadPost", {
        group = vim.api.nvim_create_augroup("ToolpathRecord", { clear = true }),
        pattern = pattern,
        callback = function() M.start(nil, true) end,
      })
    end
  end
end

return M
