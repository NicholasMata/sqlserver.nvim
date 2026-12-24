local integration = require("tests.helpers.integration")
local edit_data = require("sqlserver.adapters.sql_tools_service.edit_data")
local sessions = require("sqlserver.edit_data.session")
local registry = require("sqlserver.workspace.registry")
local utils = require("sqlserver.utils")
local async = require("tests.helpers").async

local T = MiniTest.new_set()

local function source_rows(client, owner_uri)
  local result, err = utils.lsp_request_async(client, "query/subset", {
    ownerUri = owner_uri,
    batchIndex = 0,
    resultSetIndex = 0,
    rowsStartIndex = 0,
    rowsCount = 2,
  })
  assert(result and not err, err and err.message)
  return result.resultSubset.rows
end

T["Edit Data stages and scripts mixed changes on a separate owner"] = async(function()
  local bufnr = integration.new_query_buffer()
  integration.connect(bufnr, "TestDbA")
  local workspace = assert(registry.get(bufnr))
  local client = assert(integration.get_sql_client(bufnr))
  local session = edit_data.create(client, bufnr, workspace.owner_uri, workspace.owner_uri .. "-edit", {
    edit_data = 30000,
  })
  local query = "SELECT ID, Name, Age FROM dbo.Person WHERE ID IN (1, 2) ORDER BY ID"
  local export_path = vim.fs.joinpath(vim.fn.stdpath("cache"), "edit-source.csv")
  vim.fn.mkdir(vim.fn.fnamemodify(export_path, ":h"), "p")

  local ok, err = pcall(function()
    local completed = assert(workspace.execute_async({ kind = "buffer", text = query }))
    local original = source_rows(client, workspace.owner_uri)
    assert(original[1][2].displayValue == "Bob")

    MiniTest.expect.equality(session.connect_async(workspace.get_connect_params()).database, "TestDbA")
    local target = assert(session.resolve_target_async({ name = "Person" }))
    MiniTest.expect.equality(target, { schema = "dbo", name = "Person", primary_key = { "ID" } })
    target.sql = query
    MiniTest.expect.equality(session.initialize_async(target), 2)
    local subset = session.subset_async(0, 10)
    MiniTest.expect.equality(subset.row_count, 2)
    MiniTest.expect.equality(subset.columns[1].name, "ID")
    MiniTest.expect.equality(subset.columns[1].is_editable, false)
    MiniTest.expect.equality(subset.columns[2].is_editable, true)
    MiniTest.expect.equality(subset.columns[2].is_nullable, true)
    MiniTest.expect.equality(subset.rows[1].state, "clean")

    local row = subset.rows[1]
    local name, age = subset.columns[2], subset.columns[3]
    local controller = sessions.create(session, target, "TestDbA", { update = true }, subset)
    local update_ok, value_error = pcall(controller.action_async, "update", {
      row_id = row.id,
      column_id = age.id,
      value = "not an integer",
    })
    MiniTest.expect.equality(update_ok, false)
    MiniTest.expect.equality(value_error.code, "edit_value_rejected")
    MiniTest.expect.equality(controller.snapshot().pending_count, 0)
    MiniTest.expect.equality(session.script_async(), {})
    MiniTest.expect.equality(session.update_cell_async(row.id, name.id, nil).cell.is_null, true)
    MiniTest.expect.equality(session.update_cell_async(row.id, name.id, "NULL").cell.is_null, false)
    MiniTest.expect.equality(session.revert_cell_async(row.id, name.id).cell.display_value, "Bob")
    MiniTest.expect.equality(session.update_cell_async(row.id, name.id, "Bøb").cell.display_value, "Bøb")
    local created = session.create_row_async().row
    local reverted = session.revert_row_async(created.id)
    MiniTest.expect.equality(reverted, nil)
    created = session.create_row_async().row
    assert(session.update_cell_async(created.id, name.id, "New row").cell.is_dirty)
    assert(session.update_cell_async(created.id, age.id, "35").cell.is_dirty)
    session.delete_row_async(subset.rows[2].id)
    local scripts = session.script_async()
    MiniTest.expect.equality(#scripts, 3)
    local script = table.concat(scripts, "\n")
    assert(script:find("INSERT INTO [dbo].[Person]", 1, true), script)
    assert(script:find("UPDATE [dbo].[Person] SET [Name] = N'Bøb' WHERE ([ID] = 1)", 1, true), script)
    assert(script:find("DELETE FROM [dbo].[Person] WHERE ([ID] = 2)", 1, true), script)

    MiniTest.expect.equality(source_rows(client, workspace.owner_uri), original)
    workspace.export_result_async({
      ownerUri = workspace.owner_uri,
      batchIndex = 0,
      resultSetIndex = 0,
      rowsCount = 2,
      _sqlserver_query_id = completed._sqlserver_query_id,
    }, export_path, "csv")
    assert(table.concat(vim.fn.readfile(export_path), "\n"):find("Bob", 1, true))
    workspace.execute_async({ kind = "buffer", text = query })
    MiniTest.expect.equality(source_rows(client, workspace.owner_uri), original)
  end)
  session.dispose_async()
  vim.uv.fs_unlink(export_path)
  assert(ok, tostring(err))
  local _, disposed_error = utils.lsp_request_async(client, "edit/subset", {
    ownerUri = session.owner_uri,
    rowStartIndex = 0,
    rowCount = 1,
  })
  assert(disposed_error, "The service must release disposed Edit Data sessions")
  local databases, connection_error =
    utils.lsp_request_async(client, "connection/listdatabases", { ownerUri = session.owner_uri })
  assert(connection_error or not databases or not databases.databaseNames, "The edit owner must be disconnected")
end)

return T
