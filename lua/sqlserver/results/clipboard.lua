local result_model = require("sqlserver.results.result_set")
local utils = require("sqlserver.utils")
local M = {}
local render_slice_ns = 16 * 1000000

local function escape_html(value)
  return tostring(value or "")
    :gsub("&", "&amp;")
    :gsub("<", "&lt;")
    :gsub(">", "&gt;")
    :gsub('"', "&quot;")
    :gsub("'", "&#39;")
    :gsub("\r\n", "\n")
    :gsub("\r", "\n")
    :gsub("\n", "<br>")
end

local function quote_tsv(value)
  if value:find('[\t\r\n"]') then
    return '"' .. value:gsub('"', '""') .. '"'
  end
  return value
end

---@param result_set SqlServerResultSet
---@param selection? SqlServerResultSelection
---@param fetch_rows? fun(locator: table, columns: SqlServerResultColumn[]): SqlServerResultCell[][]
function M.render_async(result_set, selection, fetch_rows)
  local first_column = selection and selection.column_start + 1 or 1
  local last_column = selection and selection.column_end + 1 or #result_set.columns
  local html = { "<table><thead>" }
  local tsv = {}
  local function append_row(row, header)
    local fields = {}
    local tag = header and "th" or "td"
    html[#html + 1] = "<tr>"
    for column = first_column, last_column do
      local cell = row[column]
      local value = header and cell or (cell and cell.display_value) or ""
      fields[#fields + 1] = quote_tsv(value)
      html[#html + 1] = "<" .. tag .. ">" .. escape_html(value) .. "</" .. tag .. ">"
    end
    html[#html + 1] = "</tr>"
    tsv[#tsv + 1] = table.concat(fields, "\t")
  end

  append_row(result_set.columns, true)
  html[#html + 1] = "</thead><tbody>"
  local count = 0
  local started = vim.uv.hrtime()
  local function append_rows(rows)
    local first = selection and selection.row_start + 1 or 1
    local last = selection and selection.row_end + 1 or #rows
    for row = first, last do
      append_row(rows[row], false)
      count = count + 1
      -- Let Neovim handle input while formatting large cached grids.
      if count % 100 == 0 and vim.uv.hrtime() - started >= render_slice_ns and coroutine.running() then
        utils.wait_for_schedule_async()
        started = vim.uv.hrtime()
      end
    end
  end

  if selection then
    append_rows(result_set.rows)
  else
    result_model.each_page_async(result_set, fetch_rows, append_rows)
  end
  html[#html + 1] = "</tbody></table>"
  return {
    html = table.concat(html),
    tsv = table.concat(tsv, "\n"),
    rows = count,
    columns = last_column - first_column + 1,
  }
end

---@param results SqlServerResultSet[]
---@param fetch_rows? fun(locator: table, columns: SqlServerResultColumn[]): SqlServerResultCell[][]
function M.render_execution_async(results, fetch_rows)
  local html, tsv = {}, {}
  local rows = 0
  for index, result in ipairs(results) do
    local table_data = M.render_async(result, nil, fetch_rows)
    local heading = "Result Set " .. index
    html[#html + 1] = "<h3>" .. heading .. "</h3>"
    html[#html + 1] = table_data.html
    tsv[#tsv + 1] = heading .. "\n" .. table_data.tsv
    rows = rows + table_data.rows
  end
  return {
    html = table.concat(html),
    tsv = table.concat(tsv, "\n\n"),
    rows = rows,
    result_sets = #results,
  }
end

return M
