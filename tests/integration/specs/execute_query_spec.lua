local sqlserver = require("sqlserver")
local utils = require("sqlserver.utils")
local test_utils = require("tests.helpers.integration")

local T = MiniTest.new_set()

T["Execute query should run the statement under the cursor"] = require("tests.helpers").async(function()
  vim.api.nvim_buf_set_lines(0, 0, -1, false, {
    "SELECT * FROM TestDbA.dbo.Person WHERE ID = 1;",
    "SELECT * FROM TestDbA.dbo.Person WHERE ID = 2;",
  })
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  utils.wait_for_schedule_async()
  sqlserver.execute_query()
  local client = test_utils.get_sql_client(0)
  local buf = vim.api.nvim_get_current_buf()

  local _, err = utils.wait_for_notification_async(buf, client, "query/complete", 30000)
  if err then
    error(err.message)
  end

  test_utils.defer_async(2000)

  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  local results = table.concat(lines, "\n")
  assert(results:find("Amy"), "SQL query results do not contain the selected statement's row")
  assert(not results:find("Bob"), "SQL query executed more than the statement under the cursor")
  assert(lines[1]:find("󰎠  ID", 1, true), "Non-null integer metadata did not render its type icon")
  assert(lines[1]:find("󰀬ˀ Name", 1, true), "Nullable text metadata did not render its icon and marker")
  local provenance = require("sqlserver.results.ui.view").provenance()
  assert(provenance.sql == "SELECT * FROM TestDbA.dbo.Person WHERE ID = 2", vim.inspect(provenance))
  assert(provenance.source_bufnr == buf and provenance.connection.database == vim.env.DbDatabase)
  vim.cmd("bdelete")
end)

T["Document selection retains exact SQL with UTF-16 columns"] = require("tests.helpers").async(function()
  local buf = vim.api.nvim_get_current_buf()
  local prefix = "SELECT N'😀'; "
  local sql = "SELECT 42 AS Value;"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { prefix .. sql .. " SELECT 99;" })
  local start_column = vim.str_utfindex(prefix, "utf-16")
  local execution = test_utils.await(function(callback)
    sqlserver.execute({
      bufnr = buf,
      request = {
        kind = "selection",
        range = { startLine = 0, startColumn = start_column, endLine = 0, endColumn = start_column + #sql },
      },
    }, callback)
  end)
  local result = execution.result_sets[1]
  assert(#execution.result_sets == 1 and result.rows[1][1].display_value == "42")
  assert(result.provenance.sql == sql and result.provenance.source_bufnr == buf)
end)

T["Statement provenance preserves same-line and multiline Unicode SQL"] = require("tests.helpers").async(function()
  local buf = vim.api.nvim_get_current_buf()
  local prefix = "SELECT N'😀'; "
  local first_line = "SELECT N'💡' AS Value"
  local second_line = "  WHERE 1 = 1"
  local function execute(lines)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.api.nvim_win_set_cursor(0, { 1, #prefix })
    return test_utils.await(function(callback)
      sqlserver.execute({ bufnr = buf }, callback)
    end).result_sets[1]
  end
  local same_line = execute({ prefix .. first_line .. "; SELECT 99;" })
  assert(same_line.provenance.sql == first_line, vim.inspect(same_line.provenance))
  assert(same_line.rows[1][1].display_value == "💡")
  local multi_line = execute({ prefix .. first_line, second_line .. "; SELECT 99;" })
  assert(multi_line.provenance.sql == first_line .. "\r\n" .. second_line, vim.inspect(multi_line.provenance))
  assert(multi_line.rows[1][1].display_value == "💡")
end)

return T
