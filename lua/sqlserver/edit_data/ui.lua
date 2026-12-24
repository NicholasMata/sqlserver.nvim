local windows = require("sqlserver.edit_data.windows")
local api = vim.api
local results = require("sqlserver.results.ui.view")
local utils = require("sqlserver.utils")

local M = {}
local views = {}
local namespace = api.nvim_create_namespace("sqlserver.edit_data")

local function render(view, snapshot)
  if not api.nvim_buf_is_loaded(view.bufnr) then
    return
  end
  view.snapshot = snapshot
  api.nvim_buf_clear_namespace(view.bufnr, namespace, 0, -1)
  view.mark = nil
  view.ranges = results.display_edits(view.bufnr, snapshot)
  local signs =
    { inserted = { "+", "DiagnosticOk" }, updated = { "~", "DiagnosticWarn" }, deleted = { "−", "DiagnosticError" } }
  for index, row in ipairs(snapshot.rows) do
    local sign = signs[row.state]
    if sign then
      api.nvim_buf_set_extmark(view.bufnr, namespace, index + 1, 0, {
        sign_text = sign[1],
        sign_hl_group = sign[2],
        line_hl_group = row.state == "inserted" and "DiffAdd"
          or row.state == "deleted" and "SqlServerEditDeleted"
          or nil,
      })
      for column, cell in ipairs(row.cells) do
        if row.state == "updated" and cell.is_dirty then
          local range = view.ranges[index + 2][column]
          api.nvim_buf_set_extmark(view.bufnr, namespace, index + 1, range.start_col, {
            end_col = range.end_col,
            hl_group = "DiffChange",
            priority = 150,
          })
        end
      end
    end
  end
end

local function selected_cell(view)
  local line, col = unpack(api.nvim_win_get_cursor(view.winid))
  local row = view.snapshot.rows[line - 2]
  if row then
    for index, range in ipairs(view.ranges[line]) do
      if col >= range.start_col and col < range.end_col then
        return row, view.snapshot.columns[index], row.cells[index], range
      end
    end
    return row
  end
end

local function highlight_cell(view)
  if view.mark then
    api.nvim_buf_del_extmark(view.bufnr, namespace, view.mark)
    view.mark = nil
  end
  local _, _, _, range = selected_cell(view)
  if range then
    local line = api.nvim_win_get_cursor(view.winid)[1]
    view.mark = api.nvim_buf_set_extmark(view.bufnr, namespace, line - 1, range.start_col, {
      end_col = range.end_col,
      hl_group = "Underlined",
      hl_mode = "combine",
      priority = 160,
    })
  end
end

local function focus(view, line, index)
  local range = view.ranges[line] and view.ranges[line][index]
  if line >= 3 and view.snapshot.rows[line - 2] and range then
    api.nvim_win_set_cursor(view.winid, { line, range.start_col })
    return true
  end
end

local function move(view, step)
  local line, col = unpack(api.nvim_win_get_cursor(view.winid))
  local ranges = view.ranges[line] or {}
  for i = 1, #ranges do
    local index = step > 0 and i or #ranges + 1 - i
    if (ranges[index].start_col - col) * step > 0 then
      return focus(view, line, index)
    end
  end
end

local function cell_value(cell)
  if not cell.is_null then
    return cell.invariant_value or cell.display_value
  end
end

local function change(view, action, row, column, value, after, undo)
  local opts = { row_id = row and row.id, column_id = column and column.id, value = value }
  view.session.change(action, opts, function(snapshot, err)
    if views[view.bufnr] ~= view then
      return
    end
    if not snapshot then
      utils.log_error(err.message)
      return
    end
    local history = view.history
    if undo then
      table.remove(history)
    elseif action == "insert" then
      table.insert(history, { action = "revert_row", row_id = snapshot.rows[#snapshot.rows].id })
    elseif action == "delete" then
      table.insert(history, { action = "revert_row", row_id = row.id })
    elseif action == "update" then
      local previous = row.cells[column.id + 1]
      table.insert(history, {
        action = previous.is_dirty and "update" or "revert_cell",
        row_id = row.id,
        column = column,
        value = previous.is_dirty and cell_value(previous) or nil,
      })
    else
      view.history = vim.tbl_filter(function(item)
        return item.row_id ~= row.id or (column and (not item.column or column.id ~= item.column.id))
      end, history)
    end
    render(view, snapshot)
    if api.nvim_get_current_buf() ~= view.bufnr or api.nvim_get_current_win() ~= view.winid then
      return
    end
    if row and column then
      for i, current in ipairs(snapshot.rows) do
        if current.id == row.id then
          focus(view, i + 2, column.id + 1)
        end
      end
    end
    highlight_cell(view)
    if after then
      after()
    end
  end)
end

local function undo(view)
  local last = view.history[#view.history]
  if last then
    change(view, last.action, { id = last.row_id }, last.column, last.value, nil, true)
  end
end

local function can_edit(snapshot, row, column, cell)
  return row
    and column
    and column.is_editable
    and row.state ~= "deleted"
    and (row.state == "inserted" or snapshot.capabilities.update)
    and (cell.completeness == nil or cell.completeness == "complete")
end

local function input(view)
  local row, column, cell, range = selected_cell(view)
  if not can_edit(view.snapshot, row, column, cell) then
    utils.log_error("Choose an editable cell")
    return
  end
  local line = api.nvim_win_get_cursor(view.winid)[1]
  local text = api.nvim_buf_get_lines(view.bufnr, line - 1, line, false)[1]
  local width = vim.fn.strdisplaywidth(text:sub(range.start_col + 1, range.end_col))
  view.input = windows.input(view.winid, line, range.start_col, width, cell_value(cell) or "", function(value, step)
    change(view, "update", row, column, value, function()
      if step ~= 0 and move(view, step) then
        input(view)
      end
    end)
  end)
end

local function insert(view)
  change(view, "insert", nil, nil, nil, function()
    for i, column in ipairs(view.snapshot.columns) do
      if column.is_editable and focus(view, #view.snapshot.rows + 2, i) then
        input(view)
        return
      end
    end
  end)
end

local function applying(view)
  if view.applying then
    utils.log_info("Waiting for SQL Server to confirm the changes")
    return true
  end
  return false
end

local function review(view)
  view.session.script(function(result, err)
    if views[view.bufnr] ~= view then
      return
    end
    if err then
      utils.log_error(err.message)
      return
    end
    if api.nvim_get_current_buf() ~= view.bufnr then
      return
    end
    if view.review_win and api.nvim_win_is_valid(view.review_win) then
      api.nvim_win_close(view.review_win, true)
    end
    view.review_win = windows.review(result.sql, function()
      if views[view.bufnr] ~= view then
        return
      end
      view.applying = true
      view.session._apply(result.sql, function(count, apply_error)
        view.applying = false
        if apply_error then
          utils.log_error(apply_error.message)
          return
        end
        vim.schedule(function()
          view.refresh(view.bufnr, count)
        end)
      end)
    end)
  end)
end

local function actions(view)
  local row, column, cell = selected_cell(view)
  local items = {}
  local handlers = {}
  local function add(label, action)
    items[#items + 1] = label
    handlers[label] = action
  end
  if can_edit(view.snapshot, row, column, cell) then
    add("Edit cell", function()
      input(view)
    end)
    if column.is_nullable then
      add("Set cell to SQL NULL", function()
        change(view, "update", row, column, nil)
      end)
    end
  end
  if view.snapshot.capabilities.insert then
    add("Insert row", function()
      insert(view)
    end)
  end
  if row and row.state == "clean" and view.snapshot.capabilities.delete then
    add("Mark row for deletion", function()
      change(view, "delete", row)
    end)
  end
  if cell and cell.is_dirty and row.state ~= "deleted" then
    add("Revert cell", function()
      change(view, "revert_cell", row, column)
    end)
  end
  if row and row.state ~= "clean" then
    add("Revert row", function()
      change(view, "revert_row", row)
    end)
  end
  if view.snapshot.pending_count > 0 then
    add("Review generated SQL", function()
      review(view)
    end)
  end
  add("Close Edit Data", view.session.close)
  vim.ui.select(items, { prompt = "Edit Data" }, function(choice)
    if choice and views[view.bufnr] == view and not applying(view) then
      handlers[choice]()
    end
  end)
end

function M.perform(action)
  local view = views[api.nvim_get_current_buf()]
  if not view or not action or applying(view) then
    return
  end
  view.winid = api.nvim_get_current_win()
  local row, column, cell = selected_cell(view)
  if action == "insert" then
    insert(view)
  elseif action == "delete" then
    if row then
      change(view, row.state == "inserted" and "revert_row" or "delete", row)
    end
  elseif action == "null" then
    if can_edit(view.snapshot, row, column, cell) and column.is_nullable then
      change(view, "update", row, column)
    else
      utils.log_error("Choose an editable, nullable cell")
    end
  elseif action == "enter" and not can_edit(view.snapshot, row, column, cell) then
    require("sqlserver").commands.inspect_result_cell()
  else
    input(view)
  end
end

local function mappings(view)
  local function map(key, desc, fn)
    local previous = vim.fn.maparg(key, "n", false, true)
    view.maps[key] = previous.buffer == 1 and previous or false
    vim.keymap.set("n", key, function()
      if applying(view) then
        return
      end
      view.winid = api.nvim_get_current_win()
      fn(view)
    end, { buffer = view.bufnr, desc = desc })
  end
  map("K", "Edit Data actions", actions)
  map("u", "Undo staged change", undo)
  map("gs", "Review generated SQL", review)
  map("<C-s>", "Review generated SQL", review)
  map("<Tab>", "Next cell", function()
    move(view, 1)
  end)
  map("<S-Tab>", "Previous cell", function()
    move(view, -1)
  end)
  map("q", "Discard staged changes", function()
    view.session.close()
  end)
end

local function restore(view)
  local buf = view.bufnr
  if view.input and api.nvim_win_is_valid(view.input) then
    api.nvim_win_close(view.input, true)
  end
  if view.review_win and api.nvim_win_is_valid(view.review_win) then
    api.nvim_win_close(view.review_win, true)
  end
  if views[buf] ~= view then
    return
  end
  views[buf] = nil
  if not api.nvim_buf_is_loaded(buf) then
    return
  end
  vim.b[buf].sqlserver_edit_data = nil
  if view.cursor_event then
    api.nvim_del_autocmd(view.cursor_event)
  end
  api.nvim_buf_call(buf, function()
    for key, previous in pairs(view.maps) do
      pcall(vim.keymap.del, "n", key, { buffer = buf })
      if previous then
        vim.fn.mapset("n", false, previous)
      end
    end
  end)
  api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  results.display_edits(buf)
  if api.nvim_win_is_valid(view.winid) and api.nvim_win_get_buf(view.winid) == buf then
    api.nvim_win_call(view.winid, function()
      vim.fn.winrestview(view.original_position)
    end)
  end
end

local function same_row(original, current)
  if not current or not original or #original ~= #current.cells then
    return false
  end
  for i, cell in ipairs(original) do
    local fresh = current.cells[i]
    if
      cell_value(cell) ~= cell_value(fresh)
      or (cell.completeness and cell.completeness ~= "complete")
      or (fresh.completeness and fresh.completeness ~= "complete")
    then
      return false
    end
  end
  return true
end

function M.open(bufnr, session, opts)
  if
    api.nvim_get_current_buf() ~= bufnr
    or api.nvim_get_current_win() ~= opts.winid
    or not vim.deep_equal(api.nvim_win_get_cursor(0), opts.cursor)
  then
    session.close()
    return false
  end
  local initial = session.snapshot()
  local line = opts.cursor[1]
  local column, original = results.edit_position(bufnr, opts.cursor)
  if opts.action == "enter" then
    local row = initial.rows[line - 2]
    if not can_edit(initial, row, initial.columns[column], row and row.cells[column]) then
      session.close()
      require("sqlserver").commands.inspect_result_cell()
      return false
    end
  end
  local view = {
    bufnr = bufnr,
    winid = opts.winid,
    session = session,
    refresh = opts.refresh,
    maps = {},
    history = {},
    original_position = vim.fn.winsaveview(),
  }
  views[bufnr] = view
  session._on_close(function()
    vim.schedule(function()
      restore(view)
    end)
  end)
  local ok, err = pcall(function()
    api.nvim_set_hl(0, "SqlServerEditDeleted", {
      default = true,
      strikethrough = true,
      bg = vim.o.background == "dark" and "#452932" or "#ffe1e3",
      fg = vim.o.background == "dark" and "#ef818a" or "#aa263c",
    })
    vim.b[bufnr].sqlserver_edit_data = true
    render(view, initial)
    mappings(view)
    if not column or not focus(view, line, column) then
      focus(view, 3, 1)
    end
    highlight_cell(view)
    view.cursor_event = api.nvim_create_autocmd("CursorMoved", {
      buffer = bufnr,
      callback = function()
        view.winid = api.nvim_get_current_win()
        highlight_cell(view)
      end,
    })
    if opts.action and opts.action ~= "insert" and not same_row(original, initial.rows[line - 2]) then
      vim.notify("The result changed. Check the refreshed row and repeat the edit.", vim.log.levels.WARN)
      return
    end
    M.perform(opts.action)
  end)
  if not ok then
    session.close()
    error(err, 0)
  end
  return true
end

function M.is_open(bufnr)
  return views[bufnr or api.nvim_get_current_buf()] ~= nil
end

function M.cancel()
  local view = views[api.nvim_get_current_buf()]
  return view and view.session.cancel() or false
end

function M.close()
  local view = views[api.nvim_get_current_buf()]
  if view and applying(view) then
    return true
  end
  return view and view.session.close() or false
end

return M
