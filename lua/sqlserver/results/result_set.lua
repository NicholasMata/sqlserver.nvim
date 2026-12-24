local M = {}

---@class SqlServerResultProvenance
---@field sql? string
---@field source_bufnr integer
---@field connection? { server?: string, database?: string, user?: string, authenticationType?: string }
---@field connection_generation? integer
---@field execution_id? integer
---@field batch_index integer 0-based
---@field result_set_index integer 0-based
---@field batch_count integer
---@field result_set_count integer
---@field has_error boolean
---@field plan? "estimated"|"actual"

---@class SqlServerResultSet
---@field columns string[]
---@field column_metadata SqlServerResultColumn[]
---@field rows SqlServerResultCell[][]
---@field row_count integer
---@field duration_ms? number
---@field displayed_row_count integer
---@field truncated boolean
---@field locator table
---@field ordinal integer
---@field provenance? SqlServerResultProvenance

---@param opts { columns: string[], column_metadata?: SqlServerResultColumn[], rows: SqlServerResultCell[][], row_count: integer, duration_ms?: number, locator: table, ordinal?: integer, provenance?: SqlServerResultProvenance }
---@return SqlServerResultSet
function M.create(opts)
  assert(type(opts.columns) == "table", "Result columns are required")
  assert(type(opts.rows) == "table", "Result rows are required")
  assert(type(opts.row_count) == "number", "Result row count is required")
  assert(type(opts.locator) == "table", "Result locator is required")

  return {
    columns = vim.deepcopy(opts.columns),
    column_metadata = vim.deepcopy(opts.column_metadata or {}),
    rows = vim.deepcopy(opts.rows),
    row_count = opts.row_count,
    duration_ms = opts.duration_ms,
    displayed_row_count = #opts.rows,
    truncated = #opts.rows < opts.row_count,
    locator = vim.deepcopy(opts.locator),
    ordinal = opts.ordinal or 1,
    provenance = opts.provenance and vim.deepcopy(opts.provenance) or nil,
  }
end

---Visit cached rows and fetch the remaining pages without growing the grid.
---@param result SqlServerResultSet
---@param fetch_rows? fun(locator: table, columns: SqlServerResultColumn[]): SqlServerResultCell[][]
---@param visit fun(rows: SqlServerResultCell[][])
function M.each_page_async(result, fetch_rows, visit)
  local first = result.column_metadata[1]
  -- SQL Tools Service combines FOR JSON/XML chunks into one logical cell.
  local combined = first and first.aggregate_format
  if not result.truncated or (combined and result.locator.rowsCount >= result.row_count) then
    visit(result.rows)
    return
  end
  if not fetch_rows then
    error("The remaining rows are no longer available for copying", 0)
  end
  if combined then
    local locator = vim.tbl_extend("force", result.locator, { rowsCount = result.row_count })
    local rows = fetch_rows(locator, result.column_metadata)
    if #rows ~= 1 then
      error("Could not retrieve the complete result document", 0)
    end
    visit(rows)
    return
  end

  visit(result.rows)
  local offset = #result.rows
  while offset < result.row_count do
    local locator = vim.tbl_extend("force", result.locator, {
      rowsStartIndex = offset,
      rowsCount = math.min(1000, result.row_count - offset),
    })
    local page = fetch_rows(locator, result.column_metadata)
    if #page ~= locator.rowsCount then
      error("Could not retrieve all result rows for copying", 0)
    end
    visit(page)
    offset = offset + #page
  end
end

return M
