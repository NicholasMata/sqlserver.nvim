local edit_data = require("sqlserver.adapters.sql_tools_service.edit_data")
local helpers = require("tests.helpers")
local T = MiniTest.new_set()

local source = "file:///query.sql"
local owner = "file:///edit-session.sql"
local target = { schema = "dbo", name = "Person", sql = "SELECT ID, Name FROM dbo.Person" }
local connect_params = { ownerUri = source, connection = { options = { database = "TestDbA" } } }

local function client(responses)
  local requests = {}
  local fake = { handlers = {}, requests = requests, cancelled = {} }
  function fake:request(method, params, callback)
    requests[#requests + 1] = { method = method, params = params }
    assert(params.ownerUri == owner)
    if responses[method] then
      responses[method](self, callback)
    else
      callback(nil, {})
    end
    return true, #requests
  end
  function fake:cancel_request(request_id)
    self.cancelled[#self.cancelled + 1] = request_id
  end
  function fake:emit(method, payload)
    if self.handlers[method] then
      self.handlers[method](nil, payload)
    end
  end
  return fake
end

local function ready_connect(fake, callback)
  fake:emit("connection/complete", {
    ownerUri = owner,
    connectionId = "edit-connection",
    connectionSummary = { databaseName = "TestDbA" },
  })
  callback(nil, true)
end

local function emit_ready(fake)
  fake:emit("query/complete", {
    ownerUri = owner,
    batchSummaries = { { resultSetSummaries = { { rowCount = 1 } } } },
  })
  fake:emit("edit/sessionReady", { ownerUri = owner, success = true })
end

local function cell(value, is_null, is_dirty)
  return { displayValue = value, invariantCultureDisplayValue = value, isNull = is_null, isDirty = is_dirty }
end

T["filters notification owners and normalizes session rows and responses"] = helpers.async(function()
  local fake = client({
    ["connection/connect"] = ready_connect,
    ["edit/initialize"] = function(server, callback)
      server:emit("edit/sessionReady", { ownerUri = source, success = false })
      emit_ready(server)
      callback(nil, {})
    end,
    ["edit/subset"] = function(_, callback)
      callback(nil, {
        rowCount = 1,
        subset = { { id = 7, state = 3, cells = { cell("NULL", true, true) } } },
        columnInfo = { { name = "Name", isEditable = true, isNullable = false, dataTypeName = "nvarchar" } },
      })
    end,
    ["edit/createRow"] = function(_, callback)
      callback(nil, {
        newRowId = 12,
        row = { id = 12, state = 1, cells = { cell("default", false, false) } },
        defaultValues = { "(N'default')" },
      })
    end,
    ["edit/updateCell"] = function(_, callback)
      callback(nil, { cell = cell("NULL", true, true), isRowDirty = true })
    end,
    ["edit/revertCell"] = function(_, callback)
      callback(nil, { cell = cell("original", false, false), isRowDirty = false })
    end,
    ["edit/revertRow"] = function(_, callback)
      callback(nil, { row = vim.NIL })
    end,
    ["edit/script"] = function(_, callback)
      callback(nil, { scripts = { "UPDATE [dbo].[Person] SET [Name] = NULL WHERE ([ID] = 1)" } })
    end,
  })
  local session = edit_data.create(fake, 0, source, owner)
  MiniTest.expect.equality(session.connect_async(connect_params), { database = "TestDbA" })
  MiniTest.expect.equality(connect_params.ownerUri, source)
  MiniTest.expect.equality(session.initialize_async(target), 1)
  MiniTest.expect.equality(fake.requests[2].params, {
    filters = vim.empty_dict(),
    ownerUri = owner,
    objectType = "Table",
    objectName = "Person",
    schemaName = "dbo",
    queryString = target.sql,
  })

  local subset = session.subset_async(0, 10)
  MiniTest.expect.equality(fake.requests[3].params, { ownerUri = owner, rowStartIndex = 0, rowCount = 10 })
  MiniTest.expect.equality(subset.columns[1], {
    id = 0,
    name = "Name",
    is_editable = true,
    is_nullable = false,
    type_name = "nvarchar",
  })
  MiniTest.expect.equality(subset.rows[1], {
    id = 7,
    state = "updated",
    cells = {
      { display_value = "NULL", invariant_value = "NULL", is_null = true, is_dirty = true, completeness = "complete" },
    },
  })

  MiniTest.expect.equality(session.create_row_async().defaults[0], "(N'default')")
  MiniTest.expect.equality(session.update_cell_async(7, 0, nil).cell.is_null, true)
  session.update_cell_async(7, 0, "NULL")
  MiniTest.expect.equality(fake.requests[5].params, { ownerUri = owner, rowId = 7, columnId = 0, newValue = "NULL" })
  MiniTest.expect.equality(fake.requests[6].params.newValue, "'NULL'")
  MiniTest.expect.equality(session.revert_cell_async(7, 0).is_row_dirty, false)
  MiniTest.expect.equality(session.revert_row_async(12), nil)
  session.delete_row_async(7)
  MiniTest.expect.equality(#session.script_async(), 1)
  MiniTest.expect.equality(session.dispose_async(), true)
  MiniTest.expect.equality(session.dispose_async(), false)
  local methods = vim.tbl_map(function(record)
    return record.method
  end, fake.requests)
  MiniTest.expect.equality(
    { unpack(methods, #methods - 2) },
    { "edit/dispose", "query/dispose", "connection/disconnect" }
  )
  MiniTest.expect.equality(vim.tbl_contains(methods, "edit/commit"), false)
  MiniTest.expect.equality(next(fake.custom_handlers["edit/sessionReady"]), nil)
  MiniTest.expect.equality(next(fake.custom_handlers["query/complete"]), nil)
end)

T["cancels pending initialization and ignores late replies"] = helpers.async(function()
  local acknowledge
  local fake = client({
    ["connection/connect"] = ready_connect,
    ["edit/initialize"] = function(_, callback)
      acknowledge = callback
    end,
  })
  local session = edit_data.create(fake, 0, source, owner)
  session.connect_async(connect_params)
  local error_code
  local control = {}
  local thread = coroutine.create(function()
    local ok, err = pcall(session.initialize_async, target, control)
    assert(not ok)
    error_code = err.code
  end)
  assert(coroutine.resume(thread))
  assert(control.cancel)
  session.dispose_async()
  fake:emit("edit/sessionReady", { ownerUri = owner, success = true })
  acknowledge(nil, {})
  MiniTest.expect.equality(error_code, "edit_cancelled")
  MiniTest.expect.equality(control.cancel, nil)
  MiniTest.expect.equality(fake.cancelled, { 2 })
  MiniTest.expect.equality(fake.requests[3].method, "edit/cancel")
  MiniTest.expect.equality(fake.requests[4].method, "edit/dispose")
end)

T["times out when the readiness notification is missing"] = helpers.async(function()
  local fake = client({ ["connection/connect"] = ready_connect })
  local session = edit_data.create(fake, 0, source, owner, { edit_data = 10 })
  session.connect_async(connect_params)
  local ok, err = pcall(session.initialize_async, target)
  MiniTest.expect.equality(ok, false)
  MiniTest.expect.equality(err.code, "edit_timeout")
  MiniTest.expect.equality(next(fake.custom_handlers["edit/sessionReady"]), nil)
  session.dispose_async()
end)

T["preserves the storage completeness of original values only"] = helpers.async(function()
  local fake = client({
    ["connection/connect"] = ready_connect,
    ["edit/initialize"] = function(server, callback)
      server:emit("query/complete", {
        ownerUri = owner,
        batchSummaries = {
          {
            resultSetSummaries = {
              {
                rowCount = 3,
                columnInfo = { { columnName = "Body", dataTypeName = "nvarchar", isLong = true, allowDBNull = true } },
              },
            },
          },
        },
      })
      server:emit("edit/sessionReady", { ownerUri = owner, success = true })
      callback(nil, {})
    end,
    ["edit/subset"] = function(_, callback)
      callback(nil, {
        rowCount = 3,
        subset = {
          { id = 0, state = 0, cells = { cell("abc😀", false, false) } },
          { id = 1, state = 3, cells = { cell("larger content", false, true) } },
          { id = 2, state = 2, cells = { cell("abc😀", false, true) } },
        },
        columnInfo = { { name = "Body", isEditable = true, dataTypeName = "nvarchar" } },
      })
    end,
    ["edit/revertCell"] = function(_, callback)
      callback(nil, { cell = cell("abc😀", false, false), isRowDirty = false })
    end,
  })
  fake.config = { settings = { mssql = { query = { maxCharsToStore = 5 } } } }
  local session = edit_data.create(fake, 0, source, owner)
  session.connect_async(connect_params)
  session.initialize_async(target)
  local subset = session.subset_async(0, 3)
  local rows = subset.rows
  MiniTest.expect.equality(rows[1].cells[1].completeness, "possibly_truncated")
  MiniTest.expect.equality(rows[1].cells[1].limit, 5)
  MiniTest.expect.equality(rows[2].cells[1].completeness, "complete")
  MiniTest.expect.equality(rows[3].cells[1].completeness, "possibly_truncated")
  MiniTest.expect.equality(subset.columns[1].is_nullable, true)
  MiniTest.expect.equality(session.revert_cell_async(1, 0).cell.completeness, "possibly_truncated")
  session.dispose_async()
end)

T["does not expose sensitive service errors or malformed scripts"] = helpers.async(function()
  local invalid = false
  local fake = client({
    ["connection/connect"] = ready_connect,
    ["edit/initialize"] = function(server, callback)
      callback(nil, {})
      emit_ready(server)
    end,
    ["edit/script"] = function(_, callback)
      if invalid then
        callback(nil, { scripts = { vim.NIL } })
      else
        callback({ message = "Could not convert sensitive input [secret]" })
      end
    end,
  })
  local session = edit_data.create(fake, 0, source, owner)
  session.connect_async(connect_params)
  session.initialize_async(target)
  local ok, err = pcall(session.script_async)
  MiniTest.expect.equality(ok, false)
  MiniTest.expect.equality(tostring(err), "Could not generate the review SQL")
  invalid = true
  ok, err = pcall(session.script_async)
  MiniTest.expect.equality(ok, false)
  MiniTest.expect.equality(err.code, "edit_invalid_response")
  session.dispose_async()
end)

T["Apply requires a confirmed outcome after submitting the transaction"] = helpers.async(function()
  local fake = client({
    ["connection/connect"] = ready_connect,
    ["query/executeString"] = function(server, callback)
      server:emit("query/complete", { ownerUri = owner, batchSummaries = { { resultSetSummaries = {} } } })
      callback(nil, {})
    end,
  })
  local session = edit_data.create(fake, 0, source, owner)
  session.connect_async(connect_params)
  local ok, err = pcall(session.apply_async, { "DELETE FROM [dbo].[Person] WHERE ([ID] = 1)" }, {})
  MiniTest.expect.equality(ok, false)
  MiniTest.expect.equality(err.code, "edit_apply_unknown")
  session.dispose_async()
end)

T["Guard compares complete rows independent of result order and keeps its lock through apply"] = helpers.async(
  function()
    local submitted = {}
    local fake = client({
      ["connection/connect"] = ready_connect,
      ["query/executeString"] = function(server, callback)
        local sql = server.requests[#server.requests].params.query
        submitted[#submitted + 1] = sql
        server:emit("query/complete", {
          ownerUri = owner,
          batchSummaries = { { resultSetSummaries = { { rowCount = #submitted == 1 and 2 or 1 } } } },
        })
        callback(nil, {})
      end,
      ["query/subset"] = function(_, callback)
        local values = #submitted == 1
            and {
              { cell("2", false, false), cell("NULL", true, false) },
              { cell("1", false, false), cell("NULL", false, false) },
            }
          or { { cell("committed", false, false), cell("", false, false) } }
        callback(nil, { resultSubset = { rows = values } })
      end,
    })
    local session = edit_data.create(fake, 0, source, owner)
    session.connect_async(connect_params)
    session.check_originals_async({
      target = target,
      columns = { { name = "ID" }, { name = "Name]" } },
      predicates = { " ([ID] = 1)", " ([ID] = 2)" },
      rows = {
        { { display_value = "1" }, { display_value = "NULL", is_null = false } },
        { { display_value = "2" }, { is_null = true } },
      },
    }, {})
    session.apply_async(
      { "DELETE FROM [dbo].[Person] WHERE ([ID] = 1)", "DELETE FROM [dbo].[Person] WHERE ([ID] = 2)" },
      {}
    )
    assert(submitted[1]:find("SELECT [ID], [Name]]] FROM [dbo].[Person] WITH (UPDLOCK, HOLDLOCK)", 1, true))
    assert(submitted[1]:find("([ID] = 1)", 1, true))
    assert(submitted[1]:find("([ID] = 2)", 1, true))
    assert(submitted[2]:find("@@TRANCOUNT <> 1", 1, true))
    assert(submitted[2]:find("#SqlServerEditGuard", 1, true))
    session.dispose_async()
    MiniTest.expect.equality(#submitted, 2)
  end
)

T["Guard rejects changes between NULL and literal text and rolls back before disconnect"] = helpers.async(function()
  local submitted = {}
  local fake = client({
    ["connection/connect"] = ready_connect,
    ["query/executeString"] = function(server, callback)
      submitted[#submitted + 1] = server.requests[#server.requests].params.query
      server:emit(
        "query/complete",
        { ownerUri = owner, batchSummaries = { { resultSetSummaries = { { rowCount = 1 } } } } }
      )
      callback(nil, {})
    end,
    ["query/subset"] = function(_, callback)
      callback(nil, { resultSubset = { rows = { { cell("1", false, false), cell("NULL", false, false) } } } })
    end,
  })
  local session = edit_data.create(fake, 0, source, owner)
  session.connect_async(connect_params)
  local ok, err = pcall(session.check_originals_async, {
    target = target,
    columns = { { name = "ID" }, { name = "Name" } },
    predicates = { " ([ID] = 1)" },
    rows = { { { display_value = "1" }, { display_value = "NULL", is_null = true } } },
  }, {})
  MiniTest.expect.equality(ok, false)
  MiniTest.expect.equality(err.code, "edit_conflict")
  session.dispose_async()
  assert(submitted[2]:find("ROLLBACK TRANSACTION", 1, true))
end)

T["Generated columns remain read-only even when edit metadata reports them as editable"] = helpers.async(function()
  local fake = client({
    ["connection/connect"] = ready_connect,
    ["edit/initialize"] = function(server, callback)
      callback(nil, {})
      server:emit("query/complete", {
        ownerUri = owner,
        batchSummaries = {
          {
            resultSetSummaries = {
              {
                rowCount = 0,
                columnInfo = {
                  { columnName = "ID", isIdentity = true },
                  { columnName = "Label", isExpression = true },
                  { columnName = "Version", dataTypeName = "timestamp" },
                },
              },
            },
          },
        },
      })
      server:emit("edit/sessionReady", { ownerUri = owner, success = true })
    end,
    ["edit/subset"] = function(_, callback)
      callback(nil, {
        rowCount = 0,
        subset = {},
        columnInfo = {
          { name = "ID", isEditable = true },
          { name = "Label", isEditable = true },
          {
            name = "Version",
            isEditable = true,
          },
        },
      })
    end,
  })
  local session = edit_data.create(fake, 0, source, owner)
  session.connect_async(connect_params)
  session.initialize_async(target)
  local subset = session.subset_async(0, 3)
  for _, column in ipairs(subset.columns) do
    MiniTest.expect.equality(column.is_editable, false)
  end
  session.dispose_async()
end)

return T
