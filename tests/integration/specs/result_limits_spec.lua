local sqlserver = require("sqlserver")
local test_utils = require("tests.helpers.integration")
local utils = require("sqlserver.utils")

local T = MiniTest.new_set()

T["Query result limits should be visible and consistent"] = require("tests.helpers").async(function()
  local query_buffer = vim.api.nvim_get_current_buf()
  local query = [[
WITH Numbers AS (
  SELECT 1 AS Value
  UNION ALL
  SELECT Value + 1 FROM Numbers WHERE Value < 1050
)
SELECT Value, REPLICATE(N'x', 120) AS WideValue
FROM Numbers
ORDER BY Value
OPTION (MAXRECURSION 0);
]]
  vim.api.nvim_buf_set_lines(query_buffer, 0, -1, false, vim.split(query, "\n"))
  utils.wait_for_schedule_async()
  sqlserver.execute_buffer()

  local client = test_utils.get_sql_client(query_buffer)
  local _, err = utils.wait_for_notification_async(query_buffer, client, "query/complete", 30000)
  assert(not err, err and err.message or "Query completion timed out")
  test_utils.defer_async(2000)

  local result_buffer = test_utils.result_buffers(query_buffer)[1]
  assert(result_buffer, "The limited query result was not displayed")
  local rendered = table.concat(vim.api.nvim_buf_get_lines(result_buffer, 0, -1, false), "\n")
  assert(rendered:find("Showing 1000 of 1050 rows", 1, true), "The configured row limit was not reported")
  assert(rendered:find("…", 1, true), "The configured cell-width limit was not indicated")

  vim.api.nvim_set_current_buf(result_buffer)
  local clipboard = require("sqlserver.platform.clipboard")
  local original_copy = clipboard.copy_results_async
  local copied
  clipboard.copy_results_async = function(payload)
    copied = payload
    return true, nil, "HTML and TSV"
  end
  local ok, copy_error = pcall(function()
    vim.cmd("normal! 3GV")
    local selected, selection_error = require("sqlserver.results.ui.view").copy_results_async("selection")
    vim.cmd("normal! \27")
    assert(selected, selection_error)
    assert(copied.html:find("<th>Value</th><th>WideValue</th>", 1, true))
    assert(copied.html:find("<td>1</td>", 1, true) and not copied.html:find("<td>2</td>", 1, true))
    assert(copied.tsv == "Value\tWideValue\n1\t" .. string.rep("x", 120))
    copied = nil
    vim.cmd("SQLServer CopyResults")
    assert(
      vim.wait(10000, function()
        return copied ~= nil
      end),
      "CopyResults did not reach the clipboard"
    )
  end)
  clipboard.copy_results_async = original_copy
  assert(ok, copy_error)
  assert(copied.html:find("<th>Value</th><th>WideValue</th>", 1, true))
  local lines = vim.split(copied.tsv, "\n")
  assert(#lines == 1051 and lines[1] == "Value\tWideValue")
  assert(lines[1051] == "1050\t" .. string.rep("x", 120))
  local _, row_count = copied.html:gsub("<tr>", "")
  assert(row_count == 1051, "Expected a header and all 1050 rows")
  assert(copied.html:find("<td>1050</td><td>" .. string.rep("x", 120) .. "</td>", 1, true))
  assert(table.concat(vim.api.nvim_buf_get_lines(result_buffer, 0, -1, false), "\n") == rendered)

  vim.api.nvim_buf_delete(result_buffer, { force = true })
end)

return T
