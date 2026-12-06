local eligibility = require("sqlserver.edit_data.eligibility")
local metadata = require("sqlserver.adapters.sql_tools_service.edit_metadata")
local helpers = require("tests.helpers")
local integration = require("tests.helpers.integration")
local utils = require("sqlserver.utils")

local T = MiniTest.new_set()
local eq = MiniTest.expect.equality

local function resolve(bufnr, sql)
  local target = assert(eligibility.parse(sql))
  local client = integration.get_sql_client(bufnr)
  local owner = utils.lsp_file_uri(bufnr)
  local response, err = utils.lsp_request_async(client, "query/executeString", {
    ownerUri = owner,
    query = metadata.query(target),
  }, bufnr)
  assert(response and not err, err and err.message)
  local completed = assert(utils.wait_for_notification_async(bufnr, client, "query/complete", 30000))
  local batch = completed.batchSummaries[1]
  assert(not batch.hasError, "Catalog query failed")
  local row_count = batch.resultSetSummaries[1].rowCount
  local rows = {}
  if row_count > 0 then
    rows = assert(utils.lsp_request_async(client, "query/subset", {
      ownerUri = owner,
      batchIndex = 0,
      resultSetIndex = 0,
      rowsStartIndex = 0,
      rowsCount = row_count,
    })).resultSubset.rows
  end
  assert(utils.lsp_request_async(client, "query/dispose", { ownerUri = owner }))
  return metadata.from_rows(rows)
end

T["Only declared primary keys identify existing rows"] = helpers.async(function()
  local bufnr = integration.new_query_buffer()
  integration.connect(bufnr, "TestDbA")

  eq(assert(resolve(bufnr, "SELECT ID, Name, Age FROM Person WHERE ID = 1")), {
    schema = "dbo",
    name = "Person",
    primary_key = { "ID" },
  })
  local composite = assert(resolve(bufnr, "SELECT ID FROM dbo.EditEligibilityComposite"))
  eq(composite.primary_key, { "TenantID", "ID" })
  local missing_key = eligibility.capabilities(composite.primary_key, { { name = "ID" } })
  assert(not missing_key.update and not missing_key.delete)

  local duplicates = assert(resolve(bufnr, "SELECT ID, Name FROM dbo.EditEligibilityDuplicates"))
  eq(duplicates.primary_key, {})
  local no_key = eligibility.capabilities(duplicates.primary_key, { { name = "ID" }, { name = "Name" } })
  assert(no_key.insert and not no_key.update and not no_key.delete)
  eq(assert(resolve(bufnr, "SELECT ID FROM dbo.EditEligibilityUnique")).primary_key, {})
end)

T["A view cannot resolve as a base table"] = helpers.async(function()
  local bufnr = integration.new_query_buffer()
  integration.connect(bufnr, "TestDbB")
  local resolved, reason = resolve(bufnr, "SELECT ID FROM dbo.CarView")
  assert(not resolved and reason)
end)

return T
