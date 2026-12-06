local renderer = require("sqlserver.results.ui.renderer")
local utils = require("sqlserver.utils")

local M = {}
local views = {}
local namespace = vim.api.nvim_create_namespace("sqlserver.edit_data")

local function render(view, snapshot)
  if not vim.api.nvim_buf_is_valid(view.bufnr) then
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
  local title = ("Edit %s.%s · %d pending %s · K for actions"):format(
    target.schema,
    target.name,
    snapshot.pending_count,
    snapshot.pending_count == 1 and "row" or "rows"
  )
  local lines = { title }
  vim.list_extend(lines, result.lines)
  if snapshot.capabilities.reason then
    lines[#lines + 1] = snapshot.capabilities.reason
  end
  if view.hidden_rows > 0 then
    lines[#lines + 1] = ("Showing the first %d original rows"):format(view.original_rows)
  end
  vim.bo[view.bufnr].readonly = false
  vim.bo[view.bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(view.bufnr, 0, -1, false, lines)
  vim.bo[view.bufnr].modifiable = false
  vim.bo[view.bufnr].readonly = true
  vim.api.nvim_buf_clear_namespace(view.bufnr, namespace, 0, -1)
  for _, decoration in ipairs(result.decorations) do
    local highlight = decoration.end_col == -1 and { line_hl_group = decoration.highlight }
      or { end_col = decoration.end_col, hl_group = decoration.highlight }
    vim.api.nvim_buf_set_extmark(view.bufnr, namespace, decoration.line + 1, decoration.start_col, highlight)
  end
  vim.api.nvim_buf_set_extmark(view.bufnr, namespace, 0, 0, { line_hl_group = "SqlServerResultHeader" })
  local labels = { inserted = " + Insert", updated = " ~ Update", deleted = " − Delete" }
  for index, row in ipairs(snapshot.rows) do
    if labels[row.state] then
      local line = index + 2
      vim.api.nvim_buf_set_extmark(view.bufnr, namespace, line, 0, {
        line_hl_group = row.state == "inserted" and "DiffAdd" or nil,
        virt_text = { { labels[row.state], "Comment" } },
        virt_text_pos = "eol",
      })
      for column, cell in ipairs(row.cells) do
        if row.state == "deleted" or (row.state == "updated" and cell.is_dirty) then
          local range = view.ranges[index + 2][column]
          vim.api.nvim_buf_set_extmark(view.bufnr, namespace, line, range.start_col, {
            end_col = range.end_col,
            hl_group = row.state == "deleted" and "SqlServerEditDeleted" or "DiffChange",
            priority = 150,
          })
        end
      end
    end
  end
end

local function selected_cell(view)
  local cursor = vim.api.nvim_win_get_cursor(0)
  local row = view.snapshot.rows[cursor[1] - 3]
  if not row then
    return
  end
  for index, range in ipairs(view.ranges[cursor[1] - 1]) do
    if cursor[2] >= range.start_col and cursor[2] < range.end_col then
      return row, view.snapshot.columns[index], row.cells[index]
    end
  end
  return row
end

local function change(view, action, row, column, value)
  view.session.change(action, {
    row_id = row and row.id,
    column_id = column and column.id,
    value = value,
  }, function(snapshot, err)
    if snapshot then
      render(view, snapshot)
    elseif views[view.bufnr] and err then
      utils.log_error(err.message)
    end
  end)
end

local function can_edit(view, row, column, cell)
  return row
    and column
    and column.is_editable
    and row.state ~= "deleted"
    and (row.state == "inserted" or view.snapshot.capabilities.update)
    and (cell.completeness == nil or cell.completeness == "complete")
end

local function input(view, row, column, cell)
  if not can_edit(view, row, column, cell) then
    utils.log_error("Choose an editable cell")
    return
  end
  vim.ui.input({
    prompt = column.name .. ": ",
    default = not cell.is_null and (cell.invariant_value or cell.display_value) or "",
  }, function(value)
    if value ~= nil and views[view.bufnr] then
      change(view, "update", row, column, value)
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
      input(view, row, column, cell)
    end)
    if column.is_nullable then
      add("Set cell to SQL NULL", function()
        change(view, "update", row, column, nil)
      end)
    end
  end
  if view.snapshot.capabilities.insert then
    add("Insert row", function()
      change(view, "insert")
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

function M.open(result_bufnr, session, opts)
  local winid = vim.fn.bufwinid(result_bufnr)
  if winid == -1 then
    session.close()
    return false
  end
  local bufnr = vim.api.nvim_create_buf(false, true)
  local initial = session.snapshot()
  local view = {
    bufnr = bufnr,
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
      for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
        if vim.api.nvim_buf_is_valid(result_bufnr) and vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_win_set_buf(win, result_bufnr)
        end
      end
      if vim.api.nvim_buf_is_valid(bufnr) then
        vim.api.nvim_buf_delete(bufnr, { force = true })
      end
    end)
  end)
  local ok, err = pcall(function()
    vim.api.nvim_set_hl(0, "SqlServerEditDeleted", { default = true, strikethrough = true, fg = "Red" })
    vim.api.nvim_buf_set_name(bufnr, ("sqlserver-edit-data://result/%d"):format(result_bufnr))
    vim.bo[bufnr].filetype = "sqlserver-result"
    vim.bo[bufnr].bufhidden = "wipe"
    render(view, initial)
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = bufnr,
      once = true,
      callback = session.close,
    })
    vim.keymap.set("n", "K", function()
      actions(view)
    end, { buffer = bufnr, desc = "Edit Data actions" })
    vim.keymap.set("n", "<CR>", function()
      input(view, selected_cell(view))
    end, { buffer = bufnr, desc = "Edit cell" })
    vim.keymap.set("n", "q", session.close, { buffer = bufnr, desc = "Close Edit Data" })
    vim.api.nvim_win_set_buf(winid, bufnr)
    if vim.api.nvim_get_current_win() == winid and #initial.rows > 0 then
      vim.api.nvim_win_set_cursor(winid, { 4, 0 })
    end
  end)
  if not ok then
    session.close()
    error(err, 0)
  end
  return true
end

function M.is_open(bufnr)
  return views[bufnr or vim.api.nvim_get_current_buf()] ~= nil
end

function M.cancel()
  local view = views[vim.api.nvim_get_current_buf()]
  return view and view.session.cancel() or false
end

function M.close()
  local view = views[vim.api.nvim_get_current_buf()]
  return view and view.session.close() or false
end

return M
