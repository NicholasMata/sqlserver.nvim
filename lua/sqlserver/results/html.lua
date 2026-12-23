local result_model = require("sqlserver.results.result_set")
local M = {}

local function escape(value)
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

---@param result_set SqlServerResultSet
---@param selection? SqlServerResultSelection
---@param fetch_rows? fun(locator: table, columns: SqlServerResultColumn[]): SqlServerResultCell[][]
function M.render_async(result_set, selection, fetch_rows)
  local first_column = selection and selection.column_start + 1 or 1
  local last_column = selection and selection.column_end + 1 or #result_set.columns
  local lines = { "<table>", "<thead><tr>" }
  for column = first_column, last_column do
    lines[#lines + 1] = "<th>" .. escape(result_set.columns[column]) .. "</th>"
  end
  lines[#lines + 1] = "</tr></thead><tbody>"

  local count = 0
  local function append_rows(rows)
    local first = selection and selection.row_start + 1 or 1
    local last = selection and selection.row_end + 1 or #rows
    for row = first, last do
      lines[#lines + 1] = "<tr>"
      for column = first_column, last_column do
        local cell = rows[row][column]
        lines[#lines + 1] = "<td>" .. escape(cell and cell.display_value or "") .. "</td>"
      end
      lines[#lines + 1] = "</tr>"
      count = count + 1
    end
  end

  if selection then
    append_rows(result_set.rows)
  else
    result_model.each_page_async(result_set, fetch_rows, append_rows)
  end
  lines[#lines + 1] = "</tbody></table>"
  return table.concat(lines, ""), { rows = count, columns = last_column - first_column + 1 }
end

return M
