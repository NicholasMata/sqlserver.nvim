local renderer = require("sqlserver.results.ui.renderer")
local sticky_header = require("sqlserver.results.ui.sticky_header")
local column_info = require("sqlserver.results.ui.column_info")
local result_selection = require("sqlserver.results.selection")
local result_clipboard = require("sqlserver.results.clipboard")
local clipboard = require("sqlserver.platform.clipboard")
local result_winbar = require("sqlserver.results.ui.winbar")
local result_source = require("sqlserver.results.ui.source")

local M = {}
local namespace = vim.api.nvim_create_namespace("sqlserver-results")
local current_cell_namespace = vim.api.nvim_create_namespace("sqlserver-result-current-cell")
local sources = {}
local result_sessions = {}
local next_execution_id = 1
local last_source_buffer
local highlight_current_cell = false
local cell_navigation_wrap = true

local highlight_links = {
  SqlServerResultHeader = "Title",
  SqlServerResultBorder = "NonText",
  SqlServerResultNull = "Comment",
  SqlServerSourceHidden = "DiagnosticWarn",
  SqlServerResultTruncated = "DiagnosticWarn",
  SqlServerResultCurrentCell = "Search",
  SqlServerResultTypeText = "String",
  SqlServerResultTypeNumber = "Number",
  SqlServerResultTypeBoolean = "Boolean",
  SqlServerResultTypeTemporal = "Type",
  SqlServerResultTypeJson = "Special",
  SqlServerResultTypeUuid = "Constant",
  SqlServerResultTypeBinary = "NonText",
  SqlServerResultTypeUnknown = "Identifier",
  SqlServerResultNullable = "DiagnosticHint",
}

local function define_highlights()
  for group, link in pairs(highlight_links) do
    vim.api.nvim_set_hl(0, group, { default = true, link = link })
  end
end

function M.setup(opts)
  define_highlights()
  highlight_current_cell = opts ~= nil and opts.highlight_current_cell == true
  local navigation = opts and opts.cell_navigation or { enabled = true, wrap = true }
  if type(navigation) ~= "table" then
    navigation = { enabled = navigation ~= false, wrap = true }
  end
  cell_navigation_wrap = navigation.wrap ~= false
  require("sqlserver.results.ui.keymaps").configure({ cell_navigation = navigation.enabled })
  sticky_header.setup({ enabled = opts == nil or opts.sticky_header ~= false })
  local group = vim.api.nvim_create_augroup("SqlServerResultHighlights", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = define_highlights })
  vim.api.nvim_create_autocmd({ "BufEnter", "CursorMoved", "ModeChanged", "WinEnter" }, {
    group = group,
    callback = function(args)
      M.refresh_current_cell(args.buf)
    end,
  })
  for bufnr in pairs(result_sessions) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_clear_namespace(bufnr, current_cell_namespace, 0, -1)
    end
  end
end

local function delete_execution(execution)
  if execution.dispose then
    execution.dispose()
    execution.dispose = nil
  end
  for _, bufnr in ipairs(execution.buffers) do
    result_sessions[bufnr] = nil
    if vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_delete(bufnr, { force = true })
    end
  end
end

local function clear_source(source_bufnr)
  local source = sources[source_bufnr]
  if not source then
    return
  end
  sources[source_bufnr] = nil
  if last_source_buffer == source_bufnr then
    last_source_buffer = nil
  end
  for _, execution in ipairs(source.executions) do
    delete_execution(execution)
  end
end

function M.clear(source_bufnr)
  if source_bufnr then
    clear_source(source_bufnr)
    return
  end
  for _, bufnr in ipairs(vim.tbl_keys(sources)) do
    clear_source(bufnr)
  end
end

local function source_for_buffer(bufnr, use_last_source)
  local result = result_sessions[bufnr]
  if result then
    return result.source_bufnr
  end
  if sources[bufnr] then
    return bufnr
  end
  return use_last_source and last_source_buffer or nil
end

local function valid_buffer(execution)
  local preferred = execution.buffers[execution.active_result]
  if preferred and vim.api.nvim_buf_is_valid(preferred) then
    return preferred
  end
  for index, bufnr in ipairs(execution.buffers) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      execution.active_result = index
      return bufnr
    end
  end
end

local function prune_source(source)
  local active = source.executions[source.active_execution]
  for index = #source.executions, 1, -1 do
    if not valid_buffer(source.executions[index]) then
      delete_execution(table.remove(source.executions, index))
    end
  end
  source.active_execution = #source.executions
  for index, execution in ipairs(source.executions) do
    if execution == active then
      source.active_execution = index
      break
    end
  end
end

local function active_execution(source)
  prune_source(source)
  local execution = source.executions[source.active_execution]
  if execution and valid_buffer(execution) then
    return execution
  end
  for index = #source.executions, 1, -1 do
    execution = source.executions[index]
    if valid_buffer(execution) then
      source.active_execution = index
      return execution
    end
  end
end

local function execution_index(source, target)
  for index, execution in ipairs(source.executions) do
    if execution == target then
      return index
    end
  end
end

local function result_position(execution, target_index)
  local position
  local count = 0
  for index, bufnr in ipairs(execution.buffers) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      count = count + 1
      if index == target_index then
        position = count
      end
    end
  end
  return position, count
end

local function write_grid(bufnr, rendered)
  vim.api.nvim_buf_clear_namespace(bufnr, namespace, 0, -1)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, rendered.lines)
  for _, decoration in ipairs(rendered.decorations) do
    local extmark = decoration.end_col == -1 and { line_hl_group = decoration.highlight }
      or { end_col = decoration.end_col, hl_group = decoration.highlight }
    extmark.priority = decoration.priority
    vim.api.nvim_buf_set_extmark(bufnr, namespace, decoration.line, decoration.start_col, extmark)
  end
  sticky_header.attach(
    bufnr,
    rendered.lines[1] or "",
    vim.tbl_filter(function(decoration)
      return decoration.line == 0
    end, rendered.decorations)
  )
end

-- The retained result and its export locator always describe the execution.
-- Only the displayed rows and navigation coordinates change while editing.
function M.display_edits(bufnr, snapshot)
  local session = result_sessions[bufnr]
  if not session or not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end
  local result = session.result_set
  if snapshot then
    assert(#snapshot.columns == #result.columns, "The result columns changed. Run the query again.")
    for index, column in ipairs(snapshot.columns) do
      assert(column.name == result.columns[index], "The result columns changed. Run the query again.")
    end
    local rows = {}
    for i, row in ipairs(snapshot.rows) do
      rows[i] = row.cells
    end
    session.original_edit_rows = session.original_edit_rows or #rows
    local hidden = math.max(0, snapshot.row_count - session.original_edit_rows)
    session.pending_count = snapshot.pending_count
    result = vim.tbl_extend("force", result, {
      rows = rows,
      displayed_row_count = #rows,
      row_count = #rows + hidden,
      truncated = hidden > 0,
    })
    session.edit_result = result
  else
    session.original_edit_rows = nil
    session.edit_result = nil
    session.pending_count = nil
  end
  local rendered = renderer.render(result, session.render_options)
  if snapshot and snapshot.capabilities.reason then
    table.insert(rendered.lines, snapshot.capabilities.reason)
  end
  session.cell_ranges = rendered.cell_ranges
  vim.bo[bufnr].readonly = false
  vim.bo[bufnr].modifiable = true
  write_grid(bufnr, rendered)
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true
  vim.schedule(sticky_header.refresh)
  M.refresh_current_cell(bufnr)
  return rendered.cell_ranges
end

-- A reviewed edit targets one result. Replace its retained rows and locator
-- together so copy, export and subsequent edits all use the refreshed query.
function M.replace_result(bufnr, execution)
  local session = result_sessions[bufnr]
  if not session or session.edit_result or not vim.api.nvim_buf_is_loaded(bufnr) then
    return false
  end
  local result = execution.result_sets[1]
  local previous = session.execution.dispose
  session.execution.dispose = execution.dispose
  session.result_set = result
  session.provenance = vim.deepcopy(result.provenance)
  local info = vim.b[bufnr].query_result_info
  info.subset_params = result.locator
  vim.b[bufnr].query_result_info = info
  M.display_edits(bufnr)
  if previous then
    previous()
  end
  return true
end

function M.retained_row(bufnr, index)
  local session = result_sessions[bufnr]
  return session and session.result_set and session.result_set.rows[index]
end

function M.edit_position(bufnr, cursor)
  local session = result_sessions[bufnr]
  local ranges = session and session.cell_ranges[cursor[1]]
  local row = ranges and session.result_set.rows[cursor[1] - 2]
  if row then
    for i, range in ipairs(ranges) do
      if cursor[2] >= range.start_col and cursor[2] < range.end_col then
        return i, row
      end
    end
  end
end

function M.is_result_buffer(bufnr)
  return result_sessions[bufnr or vim.api.nvim_get_current_buf()] ~= nil
end

---@param bufnr? integer
---@return SqlServerResultProvenance?
function M.provenance(bufnr)
  local session = result_sessions[bufnr or vim.api.nvim_get_current_buf()]
  return session and session.provenance and vim.deepcopy(session.provenance) or nil
end

function M.render_winbar(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local session = result_sessions[bufnr]
  if not session then
    return ""
  end
  local source = sources[session.source_bufnr]
  if not source then
    return ""
  end
  prune_source(source)
  local execution = execution_index(source, session.execution)
  local result, result_count = result_position(session.execution, session.result_index)
  if not (execution and result) then
    return ""
  end
  local source_name = vim.api.nvim_buf_get_name(session.source_bufnr)
  source_name = source_name ~= "" and vim.fn.fnamemodify(source_name, ":t") or "[No Name]"
  local result_set = session.result_set
  if session.plan then
    return result_winbar.source_label(source_name, result_source.visible(session.source_bufnr))
      .. string.format(
        "  %s%%=%d of %d  Execution %d/%d ",
        session.plan.kind == "estimated" and "Est. plan" or "Plan",
        result,
        result_count,
        execution,
        #source.executions
      )
  end
  if session.edit_result then
    return result_winbar.source_label(source_name, result_source.visible(session.source_bufnr))
      .. ("  %d rows  %%#DiagnosticWarn#%d pending %s%%*%%=K actions   gs review   q discard "):format(
        #session.edit_result.rows,
        session.pending_count,
        session.pending_count == 1 and "row" or "rows"
      )
  end
  return result_winbar.render({
    source_name = source_name,
    source_visible = result_source.visible(session.source_bufnr),
    execution = execution,
    execution_count = #source.executions,
    result = result,
    result_count = result_count,
    displayed_rows = result_set.displayed_row_count,
    total_rows = result_set.row_count,
    duration_ms = result_set.duration_ms,
  })
end

function M.winbar()
  return M.render_winbar()
end

function M.show_query()
  local session = result_sessions[vim.api.nvim_get_current_buf()]
  local source = session and sources[session.source_bufnr]
  if not source then
    return false
  end
  local previous_window = source.query_window
  if previous_window and vim.api.nvim_win_is_valid(previous_window) then
    if result_sessions[vim.api.nvim_win_get_buf(previous_window)] then
      previous_window = nil
    end
  end
  local shown, winid = result_source.show(source.bufnr, previous_window)
  if shown then
    source.query_window = winid
  end
  return shown
end

function M.has_results(bufnr)
  local use_last_source = bufnr == nil
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local source = sources[source_for_buffer(bufnr, use_last_source)]
  return source ~= nil and active_execution(source) ~= nil
end

local function result_window(source)
  for _, execution in ipairs(source.executions) do
    for _, bufnr in ipairs(execution.buffers) do
      local windows = vim.api.nvim_buf_is_valid(bufnr) and vim.fn.win_findbuf(bufnr) or {}
      if #windows > 0 then
        return windows[1]
      end
    end
  end
end

local function display_buffer(source, bufnr, open_results_in)
  source.query_window = result_source.window(source.bufnr) or source.query_window
  local windows = vim.fn.win_findbuf(bufnr)
  local existing_window = result_window(source)
  if #windows > 0 then
    vim.api.nvim_set_current_win(windows[1])
  elseif existing_window then
    vim.api.nvim_win_set_buf(existing_window, bufnr)
    vim.api.nvim_set_current_win(existing_window)
  else
    open_results_in(bufnr)
  end
end

function M.show_results(open_results_in, bufnr)
  local use_last_source = bufnr == nil
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local source = sources[source_for_buffer(bufnr, use_last_source)]
  local execution = source and active_execution(source) or nil
  local result_buffer = execution and valid_buffer(execution) or nil
  if not result_buffer then
    return false
  end
  last_source_buffer = source.bufnr
  display_buffer(source, result_buffer, open_results_in)
  return true
end

local function select_result(offset)
  local session = result_sessions[vim.api.nvim_get_current_buf()]
  if not session then
    return false
  end
  local buffers = session.execution.buffers
  local indices = {}
  local current_index
  for index, bufnr in ipairs(buffers) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      table.insert(indices, index)
      if index == session.result_index then
        current_index = #indices
      end
    end
  end
  if #indices < 2 or not current_index then
    return false
  end
  local index = indices[((current_index - 1 + offset) % #indices) + 1]
  local bufnr = buffers[index]
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  session.execution.active_result = index
  vim.api.nvim_win_set_buf(0, bufnr)
  return true
end

function M.next_result()
  return select_result(1)
end

function M.previous_result()
  return select_result(-1)
end

local function current_column(ranges, cursor_col)
  local column = 1
  for index, range in ipairs(ranges) do
    if cursor_col < range.start_col then
      break
    end
    column = index
  end
  return column
end

local function cell_at(ranges, cursor_col)
  for index, range in ipairs(ranges) do
    if cursor_col >= range.start_col and cursor_col < range.end_col then
      return index
    end
  end
end

local function visual_mode()
  local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
  return mode == "v" or mode == "V" or mode == "\22" or mode == "s" or mode == "S" or mode == "\19"
end

function M.refresh_current_cell(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  vim.api.nvim_buf_clear_namespace(bufnr, current_cell_namespace, 0, -1)
  if not highlight_current_cell or bufnr ~= vim.api.nvim_get_current_buf() or visual_mode() then
    return false
  end
  local session = result_sessions[bufnr]
  if not session then
    return false
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  if cursor[1] == 2 then
    return false
  end
  local ranges = session.cell_ranges and session.cell_ranges[cursor[1]]
  local column = ranges and cell_at(ranges, cursor[2]) or nil
  if not column then
    return false
  end
  local range = ranges[column]
  local highlight_start = range.start_col - (column > 1 and 1 or 0)
  local highlight_end = range.end_col + (column < #ranges and 1 or 0)
  vim.api.nvim_buf_set_extmark(bufnr, current_cell_namespace, cursor[1] - 1, highlight_start, {
    end_col = highlight_end,
    hl_group = "SqlServerResultCurrentCell",
    hl_mode = "combine",
    priority = 120,
  })
  return true
end

local function move_column(offset, count)
  local bufnr = vim.api.nvim_get_current_buf()
  local session = result_sessions[bufnr]
  if not session then
    return false
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  local ranges = session.cell_ranges and session.cell_ranges[cursor[1]]
  if not ranges or #ranges == 0 then
    return false
  end
  if #ranges < 2 then
    return false
  end
  local column = current_column(ranges, cursor[2])
  local target
  if cell_navigation_wrap then
    target = ((column - 1 + offset * (count or 1)) % #ranges) + 1
  else
    target = math.max(1, math.min(#ranges, column + offset * (count or 1)))
    if target == column then
      return false
    end
  end
  vim.api.nvim_win_set_cursor(0, { cursor[1], ranges[target].start_col })
  M.refresh_current_cell(bufnr)
  return true
end

local function navigable_rows(session)
  local rows = {}
  for line, ranges in ipairs(session.cell_ranges or {}) do
    if line ~= 2 and ranges and #ranges > 0 then
      rows[#rows + 1] = line
    end
  end
  return rows
end

local function move_row(offset, count)
  local bufnr = vim.api.nvim_get_current_buf()
  local session = result_sessions[bufnr]
  if not session then
    return false
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  local current_ranges = session.cell_ranges and session.cell_ranges[cursor[1]]
  if not current_ranges or cursor[1] == 2 or #current_ranges == 0 then
    return false
  end
  local rows = navigable_rows(session)
  local row_index = vim.fn.index(rows, cursor[1]) + 1
  if row_index == 0 then
    return false
  end
  local target_index = math.max(1, math.min(#rows, row_index + offset * (count or 1)))
  if target_index == row_index then
    return false
  end
  local column = current_column(current_ranges, cursor[2])
  local target_ranges = session.cell_ranges[rows[target_index]]
  local target = target_ranges[math.min(column, #target_ranges)]
  vim.api.nvim_win_set_cursor(0, { rows[target_index], target.start_col })
  M.refresh_current_cell(bufnr)
  return true
end

function M.next_column(count)
  return move_column(1, count)
end

function M.previous_column(count)
  return move_column(-1, count)
end

function M.next_cell(count)
  return move_column(1, count)
end

function M.previous_cell(count)
  return move_column(-1, count)
end

function M.next_row(count)
  return move_row(1, count)
end

function M.previous_row(count)
  return move_row(-1, count)
end

function M.show_column_info()
  local bufnr = vim.api.nvim_get_current_buf()
  local session = result_sessions[bufnr]
  if not session then
    return false
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  local ranges = session.cell_ranges and session.cell_ranges[cursor[1]]
  if not ranges or #ranges == 0 then
    return false
  end
  local index = current_column(ranges, cursor[2])
  local metadata = (session.result_set.column_metadata or {})[index] or {}
  vim.lsp.util.open_floating_preview(column_info.lines(metadata), "sql", {
    border = "rounded",
    focus_id = "sqlserver-result-column-info",
  })
  return true
end

function M.inspect_cell(opts)
  opts = opts or {}
  if opts.display and opts.display ~= "float" and opts.display ~= "buffer" then
    error({ code = "invalid_argument", message = "Cell display must be float or buffer" }, 0)
  end
  local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
  local session = result_sessions[bufnr]
  if not session or session.plan then
    error({ code = "cell_not_found", message = "Move the cursor to a query result cell" }, 0)
  end
  if bufnr ~= vim.api.nvim_get_current_buf() and (not opts.row or not opts.column) then
    error({ code = "invalid_argument", message = "Supply row and column when inspecting another result buffer" }, 0)
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  local ranges = session.cell_ranges and session.cell_ranges[cursor[1]]
  local row_index = opts.row or (cursor[1] - 2)
  local column_index = opts.column or (ranges and current_column(ranges, cursor[2]))
  local row = (session.edit_result or session.result_set).rows[row_index]
  local cell = row and column_index and row[column_index]
  if not cell then
    error({ code = "cell_not_found", message = "Move the cursor to a query result cell" }, 0)
  end
  local metadata = (session.result_set.column_metadata or {})[column_index]
  local snapshot = require("sqlserver.results.inspection").create(cell, metadata, opts.format)
  return require("sqlserver.results.ui.inspection").open(snapshot, {
    source_bufnr = session.source_bufnr,
    result_bufnr = bufnr,
    execution_id = session.execution.id,
    result = session.result_set.ordinal,
    row = row_index,
    column = column_index,
    column_name = session.result_set.columns[column_index],
  }, vim.tbl_extend("force", opts, { open_results_in = session.open_results_in }))
end

function M.copy_cell()
  local bufnr = vim.api.nvim_get_current_buf()
  local session = result_sessions[bufnr]
  if not session or session.plan then
    return false
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  local row_index = cursor[1] - 2
  local row = (session.edit_result or session.result_set).rows[row_index]
  local ranges = session.cell_ranges and session.cell_ranges[cursor[1]]
  if not row or not ranges or #ranges == 0 then
    return false
  end
  local cell = row[current_column(ranges, cursor[2])]
  if not cell then
    return false
  end
  local register = vim.v.register ~= "" and vim.v.register or '"'
  local snapshot = require("sqlserver.results.inspection").create(cell)
  local copied, message = require("sqlserver.results.inspection").copy(snapshot, register)
  if not copied then
    vim.notify(message, vim.log.levels.WARN)
  end
  return true
end

function M.select_cell()
  local bufnr = vim.api.nvim_get_current_buf()
  local session = result_sessions[bufnr]
  if not session then
    return false
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  local ranges = session.cell_ranges and session.cell_ranges[cursor[1]]
  if not ranges or cursor[1] == 2 or #ranges == 0 then
    return false
  end
  local range = ranges[current_column(ranges, cursor[2])]
  if range.end_col <= range.start_col then
    return false
  end
  local end_col = range.start_col
  if range.content_end_col > range.start_col then
    local line = vim.api.nvim_get_current_line()
    local content = line:sub(range.start_col + 1, range.content_end_col)
    end_col = range.start_col + vim.fn.byteidx(content, vim.fn.strchars(content) - 1)
  end
  vim.cmd("normal! \27")
  vim.api.nvim_win_set_cursor(0, { cursor[1], range.start_col })
  vim.cmd("normal! v")
  vim.api.nvim_win_set_cursor(0, { cursor[1], end_col })
  return true
end

function M.visual_selection(use_displayed_rows)
  local session = result_sessions[vim.api.nvim_get_current_buf()]
  if not session or session.plan then
    return nil, "Go to a query result buffer to export a selection"
  end
  if session.edit_result and not use_displayed_rows then
    return nil, "Close Edit Data before exporting a selection from the original result"
  end
  local anchor = vim.fn.getpos("v")
  local cursor = vim.fn.getpos(".")
  local mode = vim.fn.mode(1)
  return result_selection.create(
    session.edit_result or session.result_set,
    session.cell_ranges,
    { line = anchor[2], col = math.max(anchor[3] - 1, 0) },
    { line = cursor[2], col = math.max(cursor[3] - 1, 0) },
    mode
  )
end

local function execution_results(execution)
  local results = {}
  for _, bufnr in ipairs(execution.buffers) do
    local retained = result_sessions[bufnr]
    if retained and retained.result_set and vim.api.nvim_buf_is_valid(bufnr) then
      results[#results + 1] = retained.result_set
    end
  end
  return results
end

local function copy_results_async(scope, fetch_rows, timeout)
  local bufnr = vim.api.nvim_get_current_buf()
  local session = result_sessions[bufnr]
  if not session or session.plan then
    return false, "Go to a query result buffer to copy results"
  end
  local copied
  if scope == "execution" then
    local results = execution_results(session.execution)
    copied = result_clipboard.render_execution_async(results, fetch_rows)
    -- A result may have been removed while waiting for another page.
    if #execution_results(session.execution) ~= #results then
      return false, "The execution's results changed while copying"
    end
  else
    local selection
    if scope == "selection" then
      local err
      selection, err = M.visual_selection(true)
      if not selection then
        return false, err
      end
    end
    local result = selection and session.edit_result or session.result_set
    copied = result_clipboard.render_async(result, selection, fetch_rows)
  end
  if result_sessions[bufnr] ~= session then
    return false, "The query result is no longer available"
  end
  local ok, clipboard_error, formats = clipboard.copy_results_async(copied, timeout)
  if not ok then
    return false, clipboard_error
  end
  return true,
    nil,
    { rows = copied.rows, columns = copied.columns, result_sets = copied.result_sets, formats = formats }
end

local copying = false

---@param scope "selection"|"result"|"execution"
---@param timeout? integer|false
function M.copy_results_async(scope, fetch_rows, timeout)
  if copying then
    return false, "A result copy is already in progress"
  end
  copying = true
  local completed, ok, err, copied = pcall(copy_results_async, scope, fetch_rows, timeout)
  copying = false
  if not completed then
    local reason = tostring(ok)
    if reason:find("memory", 1, true) or reason:find("overflow", 1, true) then
      return false, "The results may be too large to copy. Try copying fewer rows or exporting the results."
    end
    return false, "Could not prepare results for copying. " .. reason
  end
  return ok, err, copied
end

local function select_execution(offset, open_results_in)
  local current_buffer = vim.api.nvim_get_current_buf()
  local source_bufnr = source_for_buffer(current_buffer, true)
  local source = sources[source_bufnr]
  if not source then
    return false
  end
  prune_source(source)
  if #source.executions < 2 then
    return false
  end
  local index = ((source.active_execution - 1 + offset) % #source.executions) + 1
  local execution = source.executions[index]
  local bufnr = valid_buffer(execution)
  if not bufnr then
    return false
  end
  source.active_execution = index
  last_source_buffer = source_bufnr
  if result_sessions[current_buffer] then
    vim.api.nvim_win_set_buf(0, bufnr)
    return true
  end
  display_buffer(source, bufnr, open_results_in)
  return true
end

function M.next_execution(open_results_in)
  return select_execution(1, open_results_in)
end

function M.previous_execution(open_results_in)
  return select_execution(-1, open_results_in)
end

function M.can_remove_result(bufnr)
  return result_sessions[bufnr or vim.api.nvim_get_current_buf()] ~= nil
end

local function leave_empty_result_window(winid, source_bufnr)
  if not vim.api.nvim_win_is_valid(winid) then
    return
  end
  local tabpage = vim.api.nvim_win_get_tabpage(winid)
  if #vim.api.nvim_tabpage_list_wins(tabpage) > 1 then
    vim.api.nvim_win_close(winid, true)
  elseif vim.api.nvim_buf_is_valid(source_bufnr) then
    vim.api.nvim_win_set_buf(winid, source_bufnr)
  end
end

function M.remove_result(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local session = result_sessions[bufnr]
  local source = session and sources[session.source_bufnr] or nil
  if not source then
    return false
  end
  local execution = session.execution
  local execution_position = execution_index(source, execution)
  if not execution_position then
    return false
  end

  local windows = vim.fn.win_findbuf(bufnr)
  table.remove(execution.buffers, session.result_index)
  result_sessions[bufnr] = nil
  for index, result_buffer in ipairs(execution.buffers) do
    result_sessions[result_buffer].result_index = index
  end

  local replacement_buffer
  if #execution.buffers > 0 then
    execution.active_result = math.min(session.result_index, #execution.buffers)
    source.active_execution = execution_position
    replacement_buffer = valid_buffer(execution)
  else
    if execution.dispose then
      execution.dispose()
      execution.dispose = nil
    end
    table.remove(source.executions, execution_position)
    source.active_execution = math.min(execution_position, #source.executions)
    local replacement_execution = source.executions[source.active_execution]
    replacement_buffer = replacement_execution and valid_buffer(replacement_execution) or nil
  end

  for _, winid in ipairs(windows) do
    if replacement_buffer and vim.api.nvim_win_is_valid(winid) then
      vim.api.nvim_win_set_buf(winid, replacement_buffer)
    else
      leave_empty_result_window(winid, source.bufnr)
    end
  end
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end
  if #source.executions == 0 and last_source_buffer == source.bufnr then
    last_source_buffer = nil
  end
  return true
end

local function ensure_source(source_bufnr)
  local source = sources[source_bufnr]
  if source then
    return source
  end
  source = { bufnr = source_bufnr, executions = {}, active_execution = 0 }
  sources[source_bufnr] = source
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = source_bufnr,
    once = true,
    callback = function()
      clear_source(source_bufnr)
    end,
  })
  return source
end

local function result_buffer_name(execution_id, ordinal, include_ordinal)
  local suffix = include_ordinal and (" " .. ordinal) or ""
  return ("sqlserver-results://execution/%d/results%s.sqlresult"):format(execution_id, suffix)
end

---@param result_sets SqlServerResultSet[]
---@param opts table
---@param source_bufnr? integer
---@param dispose? fun(): boolean
function M.show(result_sets, opts, source_bufnr, dispose, plans)
  result_sets = result_sets or {}
  plans = plans or {}
  if #result_sets == 0 and #plans == 0 then
    return false
  end
  source_bufnr = source_bufnr or vim.api.nvim_get_current_buf()
  assert(vim.api.nvim_buf_is_valid(source_bufnr), "Result source buffer is no longer valid")
  define_highlights()

  local prepared = {}
  for index, result_set in ipairs(result_sets) do
    prepared[index] = {
      result_set = result_set,
      rendered = renderer.render(result_set, {
        max_cell_width = opts.results.max_cell_width,
        column_icons = opts.results.column_icons,
      }),
    }
  end

  local source = ensure_source(source_bufnr)
  local execution = {
    id = next_execution_id,
    source_bufnr = source_bufnr,
    buffers = {},
    active_result = 1,
    dispose = dispose,
    plans = vim.deepcopy(plans),
  }
  next_execution_id = next_execution_id + 1

  for index, prepared_result in ipairs(prepared) do
    local result_set = prepared_result.result_set
    local rendered = prepared_result.rendered
    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(
      bufnr,
      result_buffer_name(execution.id, result_set.ordinal, #result_sets > 1 or result_set.ordinal > 1)
    )
    vim.api.nvim_set_option_value("buflisted", true, { buf = bufnr })
    vim.api.nvim_set_option_value("buftype", "nofile", { buf = bufnr })
    vim.api.nvim_set_option_value("bufhidden", "hide", { buf = bufnr })
    vim.api.nvim_set_option_value("swapfile", false, { buf = bufnr })
    write_grid(bufnr, rendered)
    vim.b[bufnr].query_result_info = {
      subset_params = result_set.locator,
      source_bufnr = source_bufnr,
      execution_id = execution.id,
      result_ordinal = result_set.ordinal,
    }
    vim.api.nvim_set_option_value("filetype", "sqlserver-result", { buf = bufnr })
    vim.api.nvim_set_option_value("readonly", true, { buf = bufnr })
    vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
    result_sessions[bufnr] = {
      source_bufnr = source_bufnr,
      open_results_in = opts.open_results_in,
      execution = execution,
      result_index = index,
      cell_ranges = rendered.cell_ranges,
      render_options = { max_cell_width = opts.results.max_cell_width, column_icons = opts.results.column_icons },
      result_set = result_set,
      provenance = result_set.provenance and vim.deepcopy(result_set.provenance) or nil,
    }
    vim.api.nvim_create_autocmd("BufEnter", {
      buffer = bufnr,
      callback = function()
        local current_source = sources[source_bufnr]
        local current_session = result_sessions[bufnr]
        if not (current_source and current_session) then
          return
        end
        current_source.active_execution = execution_index(current_source, current_session.execution)
          or current_source.active_execution
        current_session.execution.active_result = current_session.result_index
        last_source_buffer = source_bufnr
      end,
    })
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = bufnr,
      once = true,
      callback = function()
        result_sessions[bufnr] = nil
        vim.schedule(function()
          local current_source = sources[source_bufnr]
          if current_source then
            prune_source(current_source)
          end
        end)
      end,
    })
    table.insert(execution.buffers, bufnr)
  end

  local plan_transactions = {}
  local plans_ok, plans_error = pcall(function()
    for _, plan in ipairs(execution.plans) do
      local transaction = require("sqlserver.plans.ui").prepare(plan)
      plan_transactions[#plan_transactions + 1] = transaction
      local bufnr = transaction.bufnr
      table.insert(execution.buffers, bufnr)
      result_sessions[bufnr] = {
        source_bufnr = source_bufnr,
        execution = execution,
        result_index = #execution.buffers,
        plan = plan,
      }
      vim.api.nvim_create_autocmd("BufEnter", {
        buffer = bufnr,
        callback = function()
          local current_source = sources[source_bufnr]
          local session = result_sessions[bufnr]
          if current_source and session then
            current_source.active_execution = execution_index(current_source, execution)
              or current_source.active_execution
            execution.active_result = session.result_index
            last_source_buffer = source_bufnr
          end
        end,
      })
      vim.api.nvim_create_autocmd("BufWipeout", {
        buffer = bufnr,
        once = true,
        callback = function()
          result_sessions[bufnr] = nil
          vim.schedule(function()
            if sources[source_bufnr] then
              prune_source(sources[source_bufnr])
            end
          end)
        end,
      })
    end
  end)
  if not plans_ok then
    for _, transaction in ipairs(plan_transactions) do
      transaction.rollback()
    end
    delete_execution(execution)
    error(plans_error, 0)
  end

  table.insert(source.executions, execution)
  source.active_execution = #source.executions
  last_source_buffer = source_bufnr

  local displayed, display_error = pcall(display_buffer, source, execution.buffers[1], opts.open_results_in)
  if not displayed then
    table.remove(source.executions)
    source.active_execution = #source.executions
    for _, transaction in ipairs(plan_transactions) do
      transaction.rollback()
    end
    delete_execution(execution)
    error(display_error, 0)
  end
  for _, transaction in ipairs(plan_transactions) do
    transaction.commit(function() end)
  end
  local history_limit = opts.results.history_limit or 10
  while #source.executions > history_limit do
    delete_execution(table.remove(source.executions, 1))
    source.active_execution = source.active_execution - 1
  end
  M.refresh_current_cell(execution.buffers[1])
  return true
end

function M.execution_plans(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local session = result_sessions[bufnr]
  local source = sources[source_for_buffer(bufnr, false)]
  local execution = session and session.execution or source and active_execution(source)
  local plans = {}
  for _, bufnr in ipairs(execution and execution.buffers or {}) do
    local retained = result_sessions[bufnr]
    if retained and retained.plan and vim.api.nvim_buf_is_valid(bufnr) then
      plans[#plans + 1] = vim.deepcopy(retained.plan)
    end
  end
  return plans
end

function M.show_plan(ordinal, open_results_in)
  local source = sources[source_for_buffer(vim.api.nvim_get_current_buf(), false)]
  local execution = source and active_execution(source)
  if not execution then
    return false
  end
  for _, bufnr in ipairs(execution.buffers) do
    local session = result_sessions[bufnr]
    if session and session.plan and session.plan.ordinal == ordinal then
      display_buffer(source, bufnr, open_results_in)
      return true
    end
  end
  return false
end

return M
