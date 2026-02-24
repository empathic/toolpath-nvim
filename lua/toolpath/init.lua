-- toolpath.nvim — Track Neovim editing history as Toolpath documents
--
-- Thin wrapper around `path track` CLI subcommands.
-- Hooks TextChanged events, maps undo-tree sequences to Toolpath steps.

local M = {}

M.version = "0.3.0"

-- Per-buffer state: { session_path, last_seq, async_queue, step_count, ... }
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

-- Session base directory and subdirectories
local default_session_dir = nil  -- base dir (e.g. ~/.local/share/toolpath)
local live_dir = nil             -- base/live — active session state files
local archive_dir = nil          -- base/archive — exported Path documents

-- Whether setup() has been called
M._setup_done = false

-- ── Helpers ──────────────────────────────────────────────────────────────

local function get_actor(override)
  return override or default_actor or ("human:" .. (vim.env.USER or "unknown"))
end

local function get_buffer_text(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  return table.concat(lines, "\n") .. "\n"
end

--- Synchronous CLI call. Used for init, close, note, export, and gap replay.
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

--- Asynchronous CLI call. Fires callback on_exit(stdout, ok) on the main loop.
local function run_cmd_async(args, stdin_text, on_exit)
  local cmd = { path_bin, "track", unpack(args) }
  vim.system(cmd, {
    stdin = stdin_text,
    text = true,
    timeout = 5000,
  }, function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        local stderr = result.stderr or ""
        vim.notify("[toolpath] command failed: " .. stderr, vim.log.levels.ERROR)
        if on_exit then on_exit(nil, false) end
      else
        local stdout = vim.trim(result.stdout or "")
        if on_exit then on_exit(stdout, true) end
      end
    end)
  end)
end

--- Enqueue an async CLI call on the per-buffer serial queue.
--- Items run one at a time; each waits for the previous to finish.
local function enqueue(bufnr, args, stdin_text, on_done)
  local state = buf_state[bufnr]
  if not state then return end

  table.insert(state.async_queue, { args = args, stdin = stdin_text, on_done = on_done })

  if state.queue_running then return end
  state.queue_running = true

  local function flush()
    local s = buf_state[bufnr]
    if not s then return end
    if #s.async_queue == 0 then
      s.queue_running = false
      return
    end
    local item = table.remove(s.async_queue, 1)
    run_cmd_async(item.args, item.stdin, function(stdout, ok)
      if item.on_done then item.on_done(stdout, ok) end
      flush()
    end)
  end

  flush()
end

--- Drain the async queue synchronously (used during stop).
local function drain_queue(bufnr)
  local state = buf_state[bufnr]
  if not state then return end
  for _, item in ipairs(state.async_queue) do
    run_cmd(item.args, item.stdin)
  end
  state.async_queue = {}
  state.queue_running = false
end

-- ── Git helpers ──────────────────────────────────────────────────────────

-- Cache: repo_root → { commit, branch, remote_url }
local git_cache = {}

--- Resolve the git repo root for a file directory. Returns nil if not in a repo.
local function get_repo_root(file_dir)
  local result = vim.system(
    { "git", "-C", file_dir, "rev-parse", "--show-toplevel" },
    { text = true }
  ):wait()
  if result.code ~= 0 then return nil end
  return vim.trim(result.stdout)
end

--- Refresh the git state cache for a repo root.
local function refresh_git_cache(repo_root)
  local head = vim.system(
    { "git", "-C", repo_root, "rev-parse", "HEAD" },
    { text = true }
  ):wait()
  if head.code ~= 0 then
    git_cache[repo_root] = nil
    return nil
  end

  local branch = vim.system(
    { "git", "-C", repo_root, "rev-parse", "--abbrev-ref", "HEAD" },
    { text = true }
  ):wait()

  local remote = vim.system(
    { "git", "-C", repo_root, "remote", "get-url", "origin" },
    { text = true }
  ):wait()

  git_cache[repo_root] = {
    commit = vim.trim(head.stdout),
    branch = (branch.code == 0) and vim.trim(branch.stdout) or nil,
    remote_url = (remote.code == 0) and vim.trim(remote.stdout) or nil,
  }
  return git_cache[repo_root]
end

--- Normalize a git remote URL into a base-uri string.
--- "git@github.com:org/repo.git" → "github:org/repo"
--- "https://github.com/org/repo.git" → "github:org/repo"
--- Falls back to the raw URL if the pattern isn't recognized.
local function format_base_uri(remote_url)
  if not remote_url then return nil end

  -- SSH format: git@<host>:<org>/<repo>.git
  local host, path = remote_url:match("^git@([^:]+):(.+)$")
  if not host then
    -- HTTPS format: https://<host>/<org>/<repo>.git
    host, path = remote_url:match("^https?://([^/]+)/(.+)$")
  end

  if host and path then
    path = path:gsub("%.git$", "")
    local short = host:match("^([^.]+)%.")
    if short then
      return short .. ":" .. path
    end
    return host .. ":" .. path
  end

  return remote_url
end

--- Get cached git state for a file. Returns (state, repo_root) or (nil, nil).
local function get_git_state(file)
  local dir = vim.fn.fnamemodify(file, ":h")
  local root = get_repo_root(dir)
  if not root then return nil, nil end
  local state = git_cache[root] or refresh_git_cache(root)
  return state, root
end

--- Build the --source JSON string for a step call from cached git state.
local function build_source_json(repo_root)
  local state = git_cache[repo_root]
  if not state then return nil end
  local obj = { type = "git", revision = state.commit }
  if state.branch and state.branch ~= "HEAD" then
    obj.branch = state.branch
  end
  return vim.json.encode(obj)
end

--- Refresh all cached repos (called on FocusGained, ShellCmdPost).
local function refresh_all_git_caches()
  for root, _ in pairs(git_cache) do
    refresh_git_cache(root)
  end
end

-- ── Undo tree helpers ────────────────────────────────────────────────────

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

-- ── Buffer variable helpers ──────────────────────────────────────────────

local function set_buf_vars(bufnr, state)
  vim.b[bufnr].toolpath_tracking = true
  vim.b[bufnr].toolpath_session = state.session_path
  vim.b[bufnr].toolpath_actor = state.actor
  vim.b[bufnr].toolpath_steps = state.step_count
end

local function clear_buf_vars(bufnr)
  vim.b[bufnr].toolpath_tracking = nil
  vim.b[bufnr].toolpath_session = nil
  vim.b[bufnr].toolpath_actor = nil
  vim.b[bufnr].toolpath_steps = nil
end

-- ── Core operations ──────────────────────────────────────────────────────

local function on_text_changed(bufnr)
  local state = buf_state[bufnr]
  if not state then return end

  local tree = vim.fn.undotree()
  local cur_seq = tree.seq_cur or 0
  local seq_last = tree.seq_last or 0

  -- Only act when the undo sequence actually changes
  if cur_seq == state.last_seq then return end

  local is_new_edit = (seq_last > state.last_seq_last)
  local prev_seq = state.last_seq
  state.last_seq = cur_seq
  state.last_seq_last = seq_last

  -- Build --source arg from cached git state
  local source_json = state.repo_root and build_source_json(state.repo_root)

  if is_new_edit then
    -- Check for intermediate undo entries (TextChanged batched > 1 entry)
    local gap = cur_seq - prev_seq
    if gap > 1 then
      local parent_map = build_parent_map(tree.entries)
      -- Clone undo tree to hidden scratch buffer to avoid modifying tracked buffer
      local undo_tmp = vim.fn.tempname()
      local ok_wundo = pcall(vim.cmd, "wundo! " .. vim.fn.fnameescape(undo_tmp))
      if ok_wundo then
        local orig_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
        local scratch = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(scratch, 0, -1, false, orig_lines)
        local ok_rundo = pcall(function()
          vim.api.nvim_buf_call(scratch, function()
            vim.cmd("silent rundo " .. vim.fn.fnameescape(undo_tmp))
          end)
        end)
        if ok_rundo then
          local saved_ei = vim.o.eventignore
          vim.o.eventignore = "all"
          for seq = prev_seq + 1, cur_seq - 1 do
            vim.api.nvim_buf_call(scratch, function()
              vim.cmd("silent! undo " .. seq)
            end)
            local content = get_buffer_text(scratch)
            local step_args = {
              "step",
              "--session", state.session_path,
              "--seq", tostring(seq),
              "--parent-seq", tostring(parent_map[seq] or prev_seq),
            }
            if source_json then
              table.insert(step_args, "--source")
              table.insert(step_args, source_json)
            end
            run_cmd(step_args, content)
            state.step_seqs[seq] = true
            state.step_count = state.step_count + 1
          end
          vim.o.eventignore = saved_ei
        end
        vim.api.nvim_buf_delete(scratch, { force = true })
      end
      os.remove(undo_tmp)
    end

    -- Record the current edit (async)
    local content = get_buffer_text(bufnr)
    local step_args = {
      "step",
      "--session", state.session_path,
      "--seq", tostring(cur_seq),
      "--parent-seq", tostring(prev_seq),
    }
    if source_json then
      table.insert(step_args, "--source")
      table.insert(step_args, source_json)
    end
    enqueue(bufnr, step_args, content, function(stdout, ok)
      if not buf_state[bufnr] then return end
      if ok and stdout and stdout ~= "skip" then
        vim.notify("[toolpath] " .. stdout, vim.log.levels.DEBUG)
      end
    end)
    state.step_seqs[cur_seq] = true
    state.step_count = state.step_count + 1
    vim.b[bufnr].toolpath_steps = state.step_count
  else
    -- Navigation (undo/redo/mundo): cache content and inherit step mapping
    local parent_map = build_parent_map(tree.entries)
    local ancestor = find_step_ancestor(parent_map, cur_seq, state.step_seqs)

    enqueue(bufnr, {
      "visit",
      "--session", state.session_path,
      "--seq", tostring(cur_seq),
      "--inherit-from", tostring(ancestor),
    }, get_buffer_text(bufnr))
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

  -- Resolve git state for VCS anchoring
  local git_state, repo_root = get_git_state(file)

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
  if live_dir then
    table.insert(init_args, "--session-dir")
    table.insert(init_args, live_dir)
  end

  -- VCS anchoring: --base-uri and --base-ref
  if git_state then
    local base_uri = format_base_uri(git_state.remote_url)
    if base_uri then
      table.insert(init_args, "--base-uri")
      table.insert(init_args, base_uri)
    end
    table.insert(init_args, "--base-ref")
    table.insert(init_args, git_state.commit)
  end

  local session_path = run_cmd(init_args, content)
  if not session_path then return end

  local tree = vim.fn.undotree()
  buf_state[bufnr] = {
    session_path = session_path,
    actor = actor,
    repo_root = repo_root,    -- nil if file is not in a git repo
    last_seq = tree.seq_cur or 0,
    last_seq_last = tree.seq_last or 0,
    step_seqs = {},     -- seqs with recorded steps; seq 0 pending CLI root-step support
    step_count = 0,     -- total steps recorded in this session
    async_queue = {},   -- serial queue for async CLI calls
    queue_running = false,
  }

  -- TODO(cli): Once `init` creates a root step at seq 0, enable:
  -- buf_state[bufnr].step_seqs[0] = true

  set_buf_vars(bufnr, buf_state[bufnr])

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

  -- Delete augroup first to stop new events from firing
  pcall(vim.api.nvim_del_augroup_by_name, "ToolpathTrack_" .. bufnr)

  -- Drain any pending async work before closing
  drain_queue(bufnr)

  local result = run_cmd({ "close", "--session", state.session_path, "--pretty" })

  -- Archive the exported Path document (skip if no edits were made)
  if result and result ~= "" and archive_dir and state.step_count > 0 then
    local file = vim.api.nvim_buf_get_name(bufnr)
    local basename = vim.fn.fnamemodify(file, ":t") or "unknown"
    local timestamp = os.date("%Y%m%dT%H%M%S")
    local archive_path = archive_dir .. "/" .. basename .. "." .. timestamp .. ".path.json"
    local f = io.open(archive_path, "w")
    if f then
      f:write(result .. "\n")
      f:close()
    else
      vim.notify("[toolpath] failed to write archive: " .. archive_path, vim.log.levels.ERROR)
    end
  end

  -- Clean up
  clear_buf_vars(bufnr)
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

--- Annotate a step with intent, source, and/or refs.
---@param opts table
---   - step: string|nil — step ID to annotate (default: head)
---   - intent: string|nil — intent text
---   - source: table|nil — vcsSource object (e.g. { type = "git", revision = "abc123" })
---   - refs: table[]|nil — array of ref objects (e.g. {{ rel = "issue", href = "..." }})
function M.annotate(opts)
  opts = opts or {}
  local bufnr = vim.api.nvim_get_current_buf()
  local state = buf_state[bufnr]
  if not state then
    vim.notify("[toolpath] not tracking this buffer", vim.log.levels.WARN)
    return
  end

  local args = { "annotate", "--session", state.session_path }

  if opts.step then
    table.insert(args, "--step")
    table.insert(args, opts.step)
  end
  if opts.intent then
    table.insert(args, "--intent")
    table.insert(args, opts.intent)
  end
  if opts.source then
    table.insert(args, "--source")
    table.insert(args, vim.json.encode(opts.source))
  end
  if opts.refs then
    for _, ref in ipairs(opts.refs) do
      table.insert(args, "--ref")
      table.insert(args, vim.json.encode(ref))
    end
  end

  run_cmd(args)

  if opts.intent then
    vim.notify("[toolpath] annotated: " .. opts.intent, vim.log.levels.INFO)
  else
    vim.notify("[toolpath] step annotated", vim.log.levels.INFO)
  end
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

-- ── Public utilities ─────────────────────────────────────────────────────

--- Return a short string for use in statusline components.
--- Returns "" when not tracking, "[toolpath: N steps]" when active.
function M.statusline()
  local bufnr = vim.api.nvim_get_current_buf()
  local state = buf_state[bufnr]
  if not state then return "" end
  return "[toolpath: " .. state.step_count .. " steps]"
end

--- Print current session info via vim.notify.
function M.status()
  local bufnr = vim.api.nvim_get_current_buf()
  local state = buf_state[bufnr]
  if not state then
    vim.notify("[toolpath] not tracking this buffer", vim.log.levels.WARN)
    return
  end
  local tree = vim.fn.undotree()
  local lines = {
    "[toolpath] status",
    "  session:  " .. state.session_path,
    "  actor:    " .. state.actor,
    "  steps:    " .. state.step_count,
    "  undo seq: " .. (tree.seq_cur or 0),
    "  version:  " .. M.version,
  }
  if state.repo_root then
    local gs = git_cache[state.repo_root]
    if gs then
      table.insert(lines, "  vcs:      " .. gs.commit:sub(1, 12)
        .. (gs.branch and (" (" .. gs.branch .. ")") or ""))
    end
  end
  vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO)
end

--- Internal accessor: resolved binary path (used by health check).
function M._get_bin()
  return path_bin
end

--- Internal accessor: base session directory (used by health check).
function M._get_session_dir()
  return default_session_dir
end

--- Internal accessor: live session directory.
function M._get_live_dir()
  return live_dir
end

--- Internal accessor: archive directory.
function M._get_archive_dir()
  return archive_dir
end

-- ── Setup ────────────────────────────────────────────────────────────────

--- Configure the plugin.
---@param opts table
---   - bin: string — path to the `path` binary
---   - actor: string — default actor (e.g. "human:alex")
---   - actors: table — actor definitions, keyed by actor string
---   - title: string — default Path title (e.g. "Editing session")
---   - source: string — default Path source (e.g. "neovim")
---   - record: table — where to write session files
---       { dir = "~/.local/share/toolpath" }
---       { dir = "~/.local/share/toolpath", pattern = "*.rs" }
---       { dir = "~/.local/share/toolpath", auto = false }
function M.setup(opts)
  opts = opts or {}

  -- Neovim version gate
  if vim.fn.has("nvim-0.10") ~= 1 then
    vim.notify("[toolpath] requires Neovim >= 0.10", vim.log.levels.ERROR)
    return
  end

  -- Validate config types (Neovim 0.10+ positional form)
  vim.validate("opts.bin", opts.bin, "string", true)
  vim.validate("opts.actor", opts.actor, "string", true)
  vim.validate("opts.actors", opts.actors, "table", true)
  vim.validate("opts.title", opts.title, "string", true)
  vim.validate("opts.source", opts.source, "string", true)
  vim.validate("opts.record", opts.record, "table", true)

  if opts.bin then path_bin = opts.bin end
  if opts.actor then default_actor = opts.actor end
  if opts.actors then
    actor_def_json = vim.json.encode(opts.actors)
  end
  if opts.title then default_title = opts.title end
  if opts.source then default_source = opts.source end

  -- Check that the binary is actually available
  if vim.fn.executable(path_bin) ~= 1 then
    vim.notify(
      "[toolpath] binary not found: " .. path_bin .. " — tracking will not work",
      vim.log.levels.WARN
    )
  end

  if opts.record then
    if type(opts.record) ~= "table" or not opts.record.dir then
      vim.notify("[toolpath] record requires { dir = '...' }", vim.log.levels.ERROR)
      return
    end

    vim.validate("opts.record.dir", opts.record.dir, "string")
    vim.validate("opts.record.auto", opts.record.auto, "boolean", true)
    vim.validate("opts.record.pattern", opts.record.pattern, "string", true)

    default_session_dir = vim.fn.expand(opts.record.dir)
    live_dir = default_session_dir .. "/live"
    archive_dir = default_session_dir .. "/archive"
    vim.fn.mkdir(live_dir, "p")
    vim.fn.mkdir(archive_dir, "p")

    -- Emit a README so the directory is self-documenting
    local readme_path = default_session_dir .. "/README.md"
    if not vim.uv.fs_stat(readme_path) then
      local f = io.open(readme_path, "w")
      if f then
        f:write(table.concat({
          "# Toolpath session data",
          "",
          "This directory is managed by [toolpath.nvim](https://github.com/empathic/toolpath-nvim).",
          "",
          "## Structure",
          "",
          "- **`live/`** — Active session state files. These are temporary working",
          "  files used while tracking is in progress. Safe to delete if stale",
          "  (e.g. after a crash).",
          "",
          "- **`archive/`** — Exported Path documents (JSON). Each file is a",
          "  complete Toolpath Path capturing the full editing history of a",
          "  session: every edit, every undo branch, with diffs, actors, and",
          "  timestamps.",
          "",
          "  Filenames follow the pattern: `<filename>.<timestamp>.path.json`",
          "",
        }, "\n"))
        f:close()
      end
    end

    if opts.record.auto ~= false then
      local pattern = opts.record.pattern or "*"
      vim.api.nvim_create_autocmd("BufReadPost", {
        group = vim.api.nvim_create_augroup("ToolpathRecord", { clear = true }),
        pattern = pattern,
        callback = function() M.start(nil, true) end,
      })
    end
  end

  -- Refresh git caches when Neovim regains focus or a shell command completes
  -- (catches commits made in external terminals or via :! commands)
  local git_group = vim.api.nvim_create_augroup("ToolpathGit", { clear = true })
  vim.api.nvim_create_autocmd({ "FocusGained", "ShellCmdPost" }, {
    group = git_group,
    callback = refresh_all_git_caches,
  })

  M._setup_done = true
end

-- Exported for testing only. Not part of the public API.
M._internals = {
  format_base_uri = format_base_uri,
  build_parent_map = build_parent_map,
  find_step_ancestor = find_step_ancestor,
}

return M
