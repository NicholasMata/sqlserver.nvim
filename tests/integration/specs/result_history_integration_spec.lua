local sqlserver = require("sqlserver")
local result_view = require("sqlserver.results.ui.view")
local test_utils = require("tests.helpers.integration")
local utils = require("sqlserver.utils")

local function execute_async(query_buffer, value)
  local query_window = vim.fn.win_findbuf(query_buffer)[1]
  if query_window then
    vim.api.nvim_set_current_win(query_window)
  else
    vim.api.nvim_win_set_buf(0, query_buffer)
  end
  vim.api.nvim_buf_set_lines(query_buffer, 0, -1, false, { ("SELECT %d AS Value;"):format(value) })
  utils.wait_for_schedule_async()
  sqlserver.execute_buffer()
  local client = test_utils.get_sql_client(query_buffer)
  local _, err = utils.wait_for_notification_async(query_buffer, client, "query/complete", 30000)
  assert(not err, err and err.message or "Query completion timed out")
  test_utils.defer_async(1000)
  return test_utils.result_buffers(query_buffer)[1]
end

local function contents(bufnr)
  return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

local T = MiniTest.new_set()

T["Repeated queries should retain navigable execution results"] = require("tests.helpers").async(function()
  local query_buffer = vim.api.nvim_get_current_buf()
  local first_result = execute_async(query_buffer, 101)
  assert(first_result and contents(first_result):find("101", 1, true))

  local second_result = execute_async(query_buffer, 202)
  assert(second_result and second_result ~= first_result)
  assert(contents(second_result):find("202", 1, true))
  assert(vim.api.nvim_buf_is_valid(first_result), "The second execution discarded the first result")
  local result_window = vim.fn.win_findbuf(second_result)[1]
  local winbar = vim.api.nvim_get_option_value("winbar", { win = result_window })
  assert(winbar:find("sqlserver.results.ui.view", 1, true), "The result window did not install its winbar")
  local rendered_winbar = require("sqlserver.results.ui.view").render_winbar(second_result)
  assert(rendered_winbar:find("1 row", 1, true))
  assert(rendered_winbar:find("1 of 1  Execution 2/2", 1, true))
  assert(rendered_winbar:find(" ms", 1, true), "The result winbar did not include SQL execution time")

  sqlserver.previous_execution()
  assert(vim.api.nvim_get_current_buf() == first_result)
  local first_provenance = result_view.provenance()
  assert(first_provenance.sql == "SELECT 101 AS Value;" and first_provenance.source_bufnr == query_buffer)
  first_provenance.sql = "changed"
  assert(result_view.provenance().sql == "SELECT 101 AS Value;")
  sqlserver.next_execution()
  assert(vim.api.nvim_get_current_buf() == second_result)
  local second_provenance = result_view.provenance()
  assert(second_provenance.sql == "SELECT 202 AS Value;")
  assert(first_provenance.execution_id ~= second_provenance.execution_id)

  vim.api.nvim_buf_delete(first_result, { force = true })
  vim.api.nvim_buf_delete(second_result, { force = true })
end)

return T
