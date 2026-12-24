local windows = require("sqlserver.edit_data.windows")
local api = vim.api
local renderer = require("sqlserver.results.ui.renderer")
local utils = require("sqlserver.utils")

local M = {}
local views = {}
local namespace = api.nvim_create_namespace("sqlserver.edit_data")

local function render(view, snapshot)
  if not api.nvim_buf_is_valid(view.bufnr) then
    return
  end
  view.snapshot = snapshot
  local columns, rows = {}, {}
  for index, column in ipairs(snapshot.columns) do
    columns[index] = column.name
  end
  for index, row in ipairs(snapshot.rows) do
    rows[index] = vim.tbl_map(function(cell)
      return {
        display_value = cell.is_null and "NULL" or cell.display_value,
        is_null = cell.is_null,
      }
    end, row.cells)
  end
  local result = renderer.render({
    columns = columns,
    rows = rows,
    column_metadata = {},
  }, { max_cell_width = view.max_cell_width })
  view.ranges = result.cell_ranges
  local target = snapshot.target
  local title = ("%s.%s"):format(target.schema, target.name):gsub("%%", "%%%%")
  vim.wo[view.winid].winbar = (" %%#Title#%s  %%#WinBar# %d rows %%=%%#DiagnosticWarn# %d pending %s  "):format(
    title,
    #snapshot.rows,
    snapshot.pending_count,
    snapshot.pending_count == 1 and "row" or "rows"
  )
  local lines = result.lines
  if snapshot.capabilities.reason then
    lines[#lines + 1] = snapshot.capabilities.reason
  end
  if view.hidden_rows > 0 then
    lines[#lines + 1] = ("Showing the first %d original rows"):format(view.original_rows)
  end
  vim.bo[view.bufnr].readonly = false
  vim.bo[view.bufnr].modifiable = true
  api.nvim_buf_set_lines(view.bufnr, 0, -1, false, lines)
  vim.bo[view.bufnr].modifiable = false
  vim.bo[view.bufnr].readonly = true
  api.nvim_buf_clear_namespace(view.bufnr, namespace, 0, -1)
  view.mark = nil
  for _, decoration in ipairs(result.decorations) do
    local highlight = decoration.end_col == -1 and { line_hl_group = decoration.highlight }
      or { end_col = decoration.end_col, hl_group = decoration.highlight }
    api.nvim_buf_set_extmark(view.bufnr, namespace, decoration.line, decoration.start_col, highlight)
  end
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
    if not views[view.bufnr] then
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
    if api.nvim_get_current_win() ~= view.winid then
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

local function can_edit(view, row, column, cell)
  return row
    and column
    and column.is_editable
    and row.state ~= "deleted"
    and (row.state == "inserted" or view.snapshot.capabilities.update)
    and (cell.completeness == nil or cell.completeness == "complete")
end

local function input(view)
  local row, column, cell, range = selected_cell(view)
  if not can_edit(view, row, column, cell) then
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

local function review(view)
  view.session.script(function(result, err)
    if not views[view.bufnr] then
      return
    end
    if err then
      utils.log_error(err.message)
    else
      view.review(result.sql, view.result_bufnr, view.bufnr)
    end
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
  if can_edit(view, row, column, cell) then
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
    if choice and views[view.bufnr] then
      handlers[choice]()
    end
  end)
end

local function mappings(view)
  local function map(keys, desc, fn)
    for _, key in ipairs(keys) do
      vim.keymap.set("n", key, fn, { buffer = view.bufnr, desc = desc })
    end
  end
  map({ "K" }, "Edit Data actions", function()
    actions(view)
  end)
  map({ "i", "<CR>" }, "Edit cell", function()
    input(view)
  end)
  map({ "o" }, "Insert row", function()
    insert(view)
  end)
  map({ "dd" }, "Mark row for deletion", function()
    local row = selected_cell(view)
    if row then
      change(view, row.state == "inserted" and "revert_row" or "delete", row)
    end
  end)
  map({ "X" }, "Set SQL NULL", function()
    local row, column, cell = selected_cell(view)
    if can_edit(view, row, column, cell) and column.is_nullable then
      change(view, "update", row, column)
    else
      utils.log_error("Choose an editable, nullable cell")
    end
  end)
  map({ "u" }, "Undo staged change", function()
    undo(view)
  end)
  map({ "gs", "<C-s>" }, "Review generated SQL", function()
    review(view)
  end)
  map({ "l", "<Tab>", "]c" }, "Next cell", function()
    move(view, 1)
  end)
  map({ "h", "<S-Tab>", "[c" }, "Previous cell", function()
    move(view, -1)
  end)
  map({ "q" }, "Close Edit Data", view.session.close)
end

function M.open_review(edit_bufnr, buf)
  local view = views[edit_bufnr]
  if view.review_win and api.nvim_win_is_valid(view.review_win) then
    api.nvim_win_hide(view.review_win)
  end
  view.review_win = windows.review(buf)
  return view.review_win
end

function M.open(result_bufnr, session, opts)
  local winid = vim.fn.bufwinid(result_bufnr)
  if winid == -1 then
    session.close()
    return false
  end
  local bufnr = api.nvim_create_buf(false, true)
  local initial = session.snapshot()
  local view = {
    bufnr = bufnr,
    history = {},
    result_bufnr = result_bufnr,
    session = session,
    review = opts.review,
    max_cell_width = opts.max_cell_width,
    original_rows = #initial.rows,
    hidden_rows = initial.row_count - #initial.rows,
  }
  views[bufnr] = view
  session._on_close(function()
    views[bufnr] = nil
    vim.schedule(function()
      if view.input and api.nvim_win_is_valid(view.input) then
        api.nvim_win_close(view.input, true)
      end
      if view.review_win and api.nvim_win_is_valid(view.review_win) then
        api.nvim_win_hide(view.review_win)
      end
      if api.nvim_buf_is_valid(bufnr) then
        api.nvim_buf_delete(bufnr, { force = true })
      end
    end)
  end)
  local ok, err = pcall(function()
    api.nvim_set_hl(0, "SqlServerEditDeleted", {
      default = true,
      strikethrough = true,
      bg = vim.o.background == "dark" and "#452932" or "#ffe1e3",
      fg = vim.o.background == "dark" and "#ef818a" or "#aa263c",
    })
    api.nvim_buf_set_name(bufnr, ("sqlserver-edit-data://result/%d"):format(result_bufnr))
    vim.b[bufnr].sqlserver_edit_data = true
    vim.bo[bufnr].filetype = "sqlserver-result"
    vim.bo[bufnr].bufhidden = "wipe"
    view.winid = windows.grid(bufnr)
    render(view, initial)
    api.nvim_create_autocmd("BufWipeout", {
      buffer = bufnr,
      once = true,
      callback = session.close,
    })
    mappings(view)
    focus(view, 3, 1)
    highlight_cell(view)
    api.nvim_create_autocmd("CursorMoved", {
      buffer = bufnr,
      callback = function()
        if api.nvim_get_current_win() == view.winid then
          highlight_cell(view)
        end
      end,
    })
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
  return view and view.session.close() or false
end

return M
