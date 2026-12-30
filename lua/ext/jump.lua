-- Jump to "file:line[:col]" under the cursor.
-- Ambiguous file names go through a file picker, then the pane prompt.
local M = {}

M.use_fzf = true            -- file picker uses fzf-lua when available

--------------------------------------------------------------------------------
-- parsing
--------------------------------------------------------------------------------

local function looks_like_path(p)
  return p:sub(1, 1) == '/' or p:match('^%./') ~= nil or p:match('%.[%w]+$') ~= nil
end

-- Java/JVM frame: "at com.foo.Bar.baz(Bar.java:42)", JDK 9+ module form
-- "at java.base/java.lang.Thread.run(Thread.java:833)", Scala "Bar$.baz".
local function parse_frame(s)
  local file, lnum, col = s:match('%(([%w%._%-%$]+):(%d+):?(%d*)%)')
  if not file then return end
  local qual = s:match('at%s+([%w%._%$/]+)%s*%(')
  if qual then
    qual = qual:gsub('^[%w%.]+/', '') -- strip "java.base/" module prefix
  end
  return { file = file, qual = qual, lnum = tonumber(lnum), col = tonumber(col) or 1 }
end

local function parse_inline(s)
  local out = {}
  for path, lnum, col in s:gmatch('([%w%._%-%+~/@]+):(%d+):?(%d*)') do
    if looks_like_path(path) and not path:match('^%w+://') then
      table.insert(out, { file = path, lnum = tonumber(lnum), col = tonumber(col) or 1 })
    end
  end
  return out
end

-- every distinct "file:line" candidate on the line
function M.targets(line)
  line = line or vim.api.nvim_get_current_line()
  local out, seen = {}, {}
  local function add(t)
    local key = ('%s:%d:%d'):format(t.file, t.lnum, t.col)
    if not seen[key] then
      seen[key] = true
      table.insert(out, t)
    end
  end
  local frame = parse_frame(line)
  if frame then add(frame) end
  for _, t in ipairs(parse_inline(line)) do
    if not (frame and t.file == frame.file and t.lnum == frame.lnum) then add(t) end
  end
  return out
end

--------------------------------------------------------------------------------
-- resolving
--------------------------------------------------------------------------------

local function stat(p)
  return vim.uv.fs_stat(p) ~= nil
end

local function term_cwd()
  local tid = vim.b.terminal_job_id
  if not tid then return end
  local pid = vim.fn.jobpid(tid)
  if pid == 0 then return end
  return vim.uv.fs_readlink('/proc/' .. pid .. '/cwd')
end

local function roots()
  local list = { vim.fn.getcwd() }
  local t = term_cwd()
  if t then table.insert(list, t) end
  local git = vim.fs.root(vim.fn.getcwd(), '.git')
  if git then table.insert(list, git) end
  return list
end

-- relative paths to try, best first: package path (Java/Scala) then the literal
local function candidates(t)
  local out = {}
  if t.qual then
    local class = t.qual:match('^(.*)%.[%w_%$<>]+$') or t.qual
    local pkg = class:match('^(.*)%.')
    if pkg then
      table.insert(out, pkg:gsub('%.', '/') .. '/' .. vim.fs.basename(t.file))
    end
  end
  table.insert(out, t.file)
  return out
end

local function git_files(root)
  local files = vim.fn.systemlist({ 'git', '-C', root, 'ls-files', '-co', '--exclude-standard' })
  if vim.v.shell_error ~= 0 then return {} end
  return files
end

---@return table[] list of { path, lnum, col }
local function resolve(t)
  local out, seen = {}, {}
  local function add(p)
    local key = p .. ':' .. t.lnum
    if not seen[key] then
      seen[key] = true
      table.insert(out, { path = p, lnum = t.lnum, col = t.col })
    end
  end
  local all_roots = roots()
  -- tier 1: the path exists as written / under a known root
  for _, c in ipairs(candidates(t)) do
    if c:sub(1, 1) == '/' then
      if stat(c) then add(vim.fs.normalize(c)) end
    else
      for _, r in ipairs(all_roots) do
        local p = vim.fs.normalize(vim.fs.joinpath(r, c))
        if stat(p) then add(p) end
      end
    end
  end
  if #out > 0 then return out end
  -- tier 2: suffix match against the repo file list
  local root = all_roots[#all_roots]
  local files = git_files(root)
  for _, c in ipairs(candidates(t)) do
    local suffix = '/' .. c
    local hits = {}
    for _, f in ipairs(files) do
      if f == c or f:sub(-#suffix) == suffix then table.insert(hits, f) end
    end
    table.sort(hits, function(a, b) return #a < #b end)
    for _, f in ipairs(hits) do
      add(vim.fs.normalize(vim.fs.joinpath(root, f)))
    end
  end
  return out
end

M.resolve = resolve

--------------------------------------------------------------------------------
-- prompts
--------------------------------------------------------------------------------

-- builtin dialog, one keypress selects: :h confirm()
-- "The letter after the '&' is the shortcut key for that choice"
-- returns the chosen 1-based index, or nil
function M.ask(prompt, labels)
  local choices = {}
  for i, label in ipairs(labels) do
    choices[i] = ('&%s %s'):format(string.char(64 + i), label)
  end
  local n = vim.fn.confirm(prompt, table.concat(choices, '\n'))
  if n and n > 0 and n <= #labels then return n end
end

--- pick one of { path, lnum, col }; calls on_choice(choice) or on_choice(nil)
function M.pick_file(choices, on_choice)
  local entries, by_entry = {}, {}
  for _, c in ipairs(choices) do
    local entry = ('%s:%d'):format(vim.fn.fnamemodify(c.path, ':~:.'), c.lnum)
    if by_entry[entry] then entry = ('%s:%d'):format(c.path, c.lnum) end
    table.insert(entries, entry)
    by_entry[entry] = c
  end
  local ok, fzf = M.use_fzf and pcall(require, 'fzf-lua')
  if not ok then
    local n = M.ask('jump to:', entries)
    on_choice(n and by_entry[entries[n]] or nil)
    return
  end
  fzf.fzf_exec(entries, {
    prompt = 'jump> ',
    actions = {
      ['default'] = function(selected)
        on_choice(selected and selected[1] and by_entry[selected[1]] or nil)
      end,
    },
  })
end

--------------------------------------------------------------------------------
-- opening
--------------------------------------------------------------------------------

local function show(win, path, lnum, col)
  local ok, err = pcall(vim.api.nvim_win_call, win, function()
    vim.cmd('edit ' .. vim.fn.fnameescape(path))
    local max = vim.api.nvim_buf_line_count(0)
    vim.api.nvim_win_set_cursor(0, { math.min(lnum, max), col - 1 })
    vim.cmd('normal! zz')
  end)
  if not ok then
    vim.notify('jump: ' .. tostring(err), vim.log.levels.WARN)
    return
  end
  vim.api.nvim_set_current_win(win)
end

local function show_new(path, lnum, col, vertical)
  vim.cmd(vertical and 'vsplit' or 'split')
  show(vim.api.nvim_get_current_win(), path, lnum, col)
end

-- a floating terminal (floaterm) would sit on top of the picker and the target
-- pane, so get it out of the way once the current line has been captured
local function hide_floaterm()
  if vim.bo.buftype ~= 'terminal' then return end
  if vim.api.nvim_win_get_config(0).relative == '' then return end
  if vim.fn.exists(':FloatermHide') ~= 2 then return end
  pcall(vim.cmd, 'FloatermHide')
end

--------------------------------------------------------------------------------
-- window picker: a letter in every window's statusline, one keypress to pick
-- (same mechanism as nvim-tree's actions.open_file.window_picker)
--------------------------------------------------------------------------------

-- no 'v'/'s' here: those are reserved for the new-split actions
local PICKER_CHARS = 'ABCDEFGHIJKLMNOPQRST'

--- one keypress; nil on cancel
function M.get_key()
  local ok, key = pcall(vim.fn.getcharstr)
  if not ok or key == nil or key == '' then return nil end
  return key
end

local function selectable_wins()
  local wins = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local cfg = vim.api.nvim_win_get_config(w)
    if cfg.relative == '' and cfg.focusable then table.insert(wins, w) end
  end
  -- letters read left to right, top to bottom
  table.sort(wins, function(a, b)
    local pa, pb = vim.api.nvim_win_get_position(a), vim.api.nvim_win_get_position(b)
    if pa[1] ~= pb[1] then return pa[1] < pb[1] end
    return pa[2] < pb[2]
  end)
  return wins
end

--- pick a window; returns a winid, 'vsplit', 'split', or nil on cancel
function M.pick_window()
  local wins = selectable_wins()
  if #wins == 0 then return nil end
  if #wins == 1 then return wins[1] end
  if #wins > #PICKER_CHARS then
    vim.notify(('jump: %d windows, only %d picker keys'):format(#wins, #PICKER_CHARS), vim.log.levels.WARN)
    return nil
  end

  local saved, win_char, win_map = {}, {}, {}
  for i, w in ipairs(wins) do
    local ch = PICKER_CHARS:sub(i, i)
    win_char[w] = ch
    win_map[ch] = w
    saved[w] = {
      statusline = vim.api.nvim_get_option_value('statusline', { win = w }),
      winhl = vim.api.nvim_get_option_value('winhl', { win = w }),
    }
  end

  local laststatus = vim.o.laststatus
  local hl = vim.fn.hlexists('NvimTreeWindowPicker') == 1 and 'NvimTreeWindowPicker' or 'PmenuSel'
  for w, ch in pairs(win_char) do
    vim.api.nvim_set_option_value('statusline', ('%%=%s%%='):format(ch), { win = w })
    vim.api.nvim_set_option_value('winhl', ('StatusLine:%s,StatusLineNC:%s'):format(hl, hl), { win = w })
  end
  vim.o.laststatus = 2
  vim.cmd('redraw')
  print('Pick window: (v = vertical split, s = split)')

  local key = M.get_key()

  for w, opts in pairs(saved) do
    if vim.api.nvim_win_is_valid(w) then
      vim.api.nvim_set_option_value('statusline', opts.statusline, { win = w })
      vim.api.nvim_set_option_value('winhl', opts.winhl, { win = w })
    end
  end
  vim.o.laststatus = laststatus
  vim.cmd('redraw')
  print('')

  if not key then return nil end
  key = key:upper()
  if key == 'V' then return 'vsplit' end
  if key == 'S' then return 'split' end
  return win_map[key]
end

function M.ask_pane(path, lnum, col)
  -- already visible: just go there
  for _, w in ipairs(selectable_wins()) do
    if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)) == path then
      show(w, path, lnum, col)
      return
    end
  end
  local choice = M.pick_window()
  if choice == nil then return end
  if choice == 'vsplit' then
    show_new(path, lnum, col, true)
  elseif choice == 'split' then
    show_new(path, lnum, col, false)
  else
    show(choice, path, lnum, col)
  end
end

function M.jump()
  local targets = M.targets()
  if #targets == 0 then
    vim.notify('jump: no file:line under cursor', vim.log.levels.WARN)
    return
  end
  local choices, seen = {}, {}
  for _, t in ipairs(targets) do
    for _, c in ipairs(resolve(t)) do
      local key = c.path .. ':' .. c.lnum
      if not seen[key] then
        seen[key] = true
        table.insert(choices, c)
      end
    end
  end
  if #choices == 0 then
    local names = vim.tbl_map(function(t) return t.file end, targets)
    vim.notify('jump: cannot resolve ' .. table.concat(names, ', '), vim.log.levels.WARN)
    return
  end
  -- after resolution (it may read the terminal's cwd), before any prompt
  hide_floaterm()
  local function go(choice)
    if choice then M.ask_pane(choice.path, choice.lnum, choice.col) end
  end
  if #choices == 1 then
    go(choices[1])
  else
    M.pick_file(choices, go)
  end
end

--------------------------------------------------------------------------------
-- keymaps
--------------------------------------------------------------------------------

vim.keymap.set({ 'n', 'x' }, '<leader>jj', M.jump,
  { desc = 'Jump to file:line under cursor (pick file and pane)' })

-- also usable straight from a floaterm/terminal buffer
vim.keymap.set({ 'n', 't' }, '<M-j>', M.jump,
  { desc = 'Jump to file:line under cursor (pick file and pane)' })

return M
