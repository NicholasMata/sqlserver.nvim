local utils = require("sqlserver.utils")
local result_cells = require("sqlserver.adapters.sql_tools_service.result_cells")
local result_column = require("sqlserver.results.column")

local qualified_name = require("sqlserver.objects.actions").qualified_name
local M = {}

local function failure(code, message)
  return setmetatable({ code = code, message = message }, {
    __tostring = function(err)
      return err.message
    end,
  })
end

local function invalid_response()
  error(failure("edit_invalid_response", "SQL Tools Service returned an invalid Edit Data response"), 0)
end

local function as_table(value)
  if type(value) ~= "table" then
    invalid_response()
  end
  return value
end

local function as_list(value)
  if not vim.islist(value) then
    invalid_response()
  end
  return value
end

local function as_id(value)
  if type(value) ~= "number" or value < 0 or value % 1 ~= 0 or value >= 2 ^ 53 then
    invalid_response()
  end
  return value
end

local function string_or_nil(value)
  return type(value) == "string" and value or nil
end

local function normalize_cell(raw, column, settings, is_deleted)
  as_table(raw)
  if type(raw.isNull) ~= "boolean" or type(raw.isDirty) ~= "boolean" then
    invalid_response()
  end
  -- Staged values bypass query storage. A deleted row marks every cell
  -- dirty but still contains the original cached values.
  local storage_column = (is_deleted or not raw.isDirty) and column or nil
  local cell = result_cells.normalize(raw, storage_column, settings)
  cell.is_dirty = raw.isDirty
  return cell
end

local row_states = { [0] = "clean", [1] = "inserted", [2] = "deleted", [3] = "updated" }

local function normalize_row(raw, columns, settings)
  as_table(raw)
  local state = row_states[raw.state]
  if not state then
    invalid_response()
  end
  local cells = {}
  for index, cell in ipairs(as_list(raw.cells)) do
    local column = state ~= "inserted" and columns[index] or nil
    cells[index] = normalize_cell(cell, column, settings, state == "deleted")
  end
  return { id = as_id(raw.id), state = state, cells = cells }
end

local function normalize_columns(raw, query_columns)
  local columns = {}
  for index, column in ipairs(as_list(raw)) do
    if type(column) ~= "table" or type(column.name) ~= "string" or type(column.isEditable) ~= "boolean" then
      invalid_response()
    end
    local metadata = query_columns[index] or {}
    local type_name = string_or_nil(column.dataTypeName) or metadata.type_name
    local kind = (type_name or ""):lower()
    local normalized = {
      id = index - 1,
      name = column.name,
      is_editable = column.isEditable
        and column.isIdentity ~= true
        and column.isComputed ~= true
        and column.isReadOnly ~= true
        and column.isAutoIncrement ~= true
        and not metadata.generated
        and kind ~= "timestamp"
        and kind ~= "rowversion",
      is_long = metadata.is_long or nil,
      type_name = type_name,
    }
    if type(column.isNullable) == "boolean" then
      normalized.is_nullable = column.isNullable
    elseif query_columns[index] then
      normalized.is_nullable = query_columns[index].nullable
    end
    columns[index] = normalized
  end
  return columns
end

local function normalize_cell_result(raw, column, settings)
  as_table(raw)
  if type(raw.isRowDirty) ~= "boolean" then
    invalid_response()
  end
  return { cell = normalize_cell(raw.cell, column, settings), is_row_dirty = raw.isRowDirty }
end

-- The pinned service interprets the exact string NULL as SQL NULL, and
-- interprets 'NULL' as the four-character text in string columns.
local function encode_value(value)
  if value == nil then
    return "NULL"
  end
  if type(value) ~= "string" then
    error(failure("edit_invalid_value", "Supply text or SQL NULL for the cell value"), 0)
  end
  if value == "'NULL'" then
    error(failure("edit_invalid_value", "SQL Tools Service cannot stage the exact quoted text 'NULL'"), 0)
  end
  return value == "NULL" and "'NULL'" or value
end

local function service_failure(label, detail, method)
  local lower = type(detail) == "string" and detail:lower() or ""
  if method == "edit/revertRow" and lower:find("given row id does not have pending update", 1, true) then
    return failure("edit_no_pending_update", "This row has no pending edit to revert")
  end
  if method == "edit/updateCell" then
    local value_error
    if lower:find("^invalid format for") or lower:find("^allowed values for boolean columns") then
      value_error = "Check the value's format and column type"
    elseif lower:find("^null is not allowed for this column") then
      value_error = "The column does not allow SQL NULL"
    elseif lower:find("is too large to fit in column of type", 1, true) then
      value_error = "The value does not fit in the column"
    elseif lower:find("was either too large or too small for", 1, true) then
      value_error = "The value is outside the column's range"
    end
    if value_error then
      return failure("edit_value_rejected", value_error)
    end
  end
  local reason
  if lower:find("format", 1, true) then
    reason = "Check the value's format and column type"
  elseif lower:find("null", 1, true) and lower:find("allow", 1, true) then
    reason = "The column does not allow SQL NULL"
  elseif lower:find("length", 1, true) or lower:find("too large", 1, true) then
    reason = "The value does not fit in the column"
  elseif
    lower:find("required", 1, true)
    or lower:find("missing", 1, true)
    or lower:find("was not given a value", 1, true)
  then
    reason = "Check that required values are present"
  end
  local message = "Could not " .. label
  return failure("edit_request_failed", reason and (message .. ". " .. reason) or message)
end

---Creates a one-use server-side session for an owner URI reserved by the workspace.
---Every operation runs in a coroutine. The workspace disposes sessions on failure.
function M.create(client, bufnr, source_owner_uri, owner_uri, timeouts)
  assert(type(owner_uri) == "string" and owner_uri ~= "" and owner_uri ~= source_owner_uri)
  timeouts = timeouts or {}
  local timeout = timeouts.edit_data
  if timeout == nil then
    timeout = timeouts.connection
  end
  if timeout == nil then
    timeout = 10000
  end

  local pending_cancel
  local connect_sent, connected, query_running, query_exists, initialize_sent, initialized, disposed
  local query_columns = {}
  local settings = result_cells.settings(client)

  -- Install the listener before sending the request. The service may send
  -- a notification before the acknowledgement, including for fast failures.
  local function request(method, params, label, opts)
    opts = opts or {}
    if (disposed and not opts.cleanup) or pending_cancel then
      error(failure("edit_unavailable", "Edit Data session is closed or busy"), 0)
    end
    local thread = assert(coroutine.running(), "Edit Data requests require a coroutine")
    local control = opts.control
    local notification = opts.notification
    local received_response, response, received_event, event
    local handler, request_id, timer
    local finished = false
    local function complete(result, err)
      if finished then
        return
      end
      finished = true
      if timer then
        timer:stop()
        timer:close()
      end
      if handler then
        utils.unregister_lsp_handler(client, notification, handler)
      end
      if control then
        control.cancel = nil
      end
      pending_cancel = nil
      vim.schedule(function()
        if coroutine.status(thread) == "suspended" then
          utils.try_resume(thread, result, err)
        end
      end)
    end
    local function cancel(reason)
      if finished then
        return false
      end
      local err = reason == "timeout" and failure("edit_timeout", "Timed out while trying to " .. label)
        or failure("edit_cancelled", "Edit Data request cancelled")
      complete(nil, err)
      if request_id and not received_response and client.cancel_request then
        pcall(client.cancel_request, client, request_id)
      end
      return true
    end
    local function finish_if_ready()
      if received_response and (not notification or received_event) then
        complete(notification and event or response)
      end
    end
    pending_cancel = cancel
    if control then
      control.cancel = cancel
    end
    if notification then
      handler = function(err, result)
        if type(result) == "table" and result.ownerUri == owner_uri then
          if err then
            complete(nil, service_failure(label, err.message))
          else
            received_event, event = true, result
            finish_if_ready()
          end
        end
      end
      utils.register_lsp_handler(client, notification, handler)
    end
    local request_timeout = opts.cleanup and 2000 or timeout
    if request_timeout then
      timer = vim.uv.new_timer()
      timer:start(
        request_timeout,
        0,
        vim.schedule_wrap(function()
          cancel("timeout")
        end)
      )
    end
    params.ownerUri = owner_uri
    local ok, sent, id = pcall(client.request, client, method, params, function(err, result)
      if err or result == false then
        complete(nil, service_failure(label, err and err.message, method))
      else
        received_response, response = true, result
        finish_if_ready()
      end
    end, bufnr)
    if not ok then
      complete(nil, service_failure(label))
    elseif not sent then
      complete(nil, failure("edit_request_not_sent", "Could not " .. label))
    end
    request_id = id
    local result, err = coroutine.yield()
    if err then
      error(err, 0)
    end
    if disposed and not opts.cleanup then
      error(failure("edit_cancelled", "Edit Data session closed"), 0)
    end
    return result
  end

  local function edit_request(method, params, label, control)
    if not initialized then
      error(failure("edit_unavailable", "Open an Edit Data session first"), 0)
    end
    return request("edit/" .. method, params, label, { control = control })
  end

  local function cleanup(method, label)
    return pcall(request, method, {}, label, { cleanup = true })
  end

  local session = { owner_uri = owner_uri }

  function session.connect_async(params, control)
    if connect_sent or disposed then
      error(failure("edit_unavailable", "Edit Data session already used"), 0)
    end
    connect_sent = true
    local result = request("connection/connect", vim.deepcopy(params), "connect the Edit Data session", {
      notification = "connection/complete",
      control = control,
    })
    if string_or_nil(result.errorMessage) or not string_or_nil(result.connectionId) then
      error(service_failure("connect the Edit Data session", result.errorMessage), 0)
    end
    connected = true
    return { database = string_or_nil((result.connectionSummary or {}).databaseName) }
  end

  function session.resolve_target_async(target, control)
    if not connected or query_running or query_exists or initialize_sent then
      error(failure("edit_unavailable", "Cannot resolve a table for this Edit Data session"), 0)
    end
    local metadata = require("sqlserver.adapters.sql_tools_service.edit_metadata")
    local sql = metadata.query(target)
    query_exists, query_running = true, true
    local complete = request("query/executeString", { query = sql }, "find the target table", {
      notification = "query/complete",
      control = control,
    })
    query_running = false
    local batches = as_list(complete.batchSummaries)
    local batch = #batches == 1 and batches[1]
    local summaries = batch and not batch.hasError and as_list(batch.resultSetSummaries)
    local summary = summaries and #summaries == 1 and summaries[1]
    if not summary then
      error(service_failure("find the target table"), 0)
    end
    local row_count = as_id(summary.rowCount)
    local rows = {}
    if row_count > 0 then
      local result = request("query/subset", {
        batchIndex = 0,
        resultSetIndex = 0,
        rowsStartIndex = 0,
        rowsCount = row_count,
      }, "read the target table metadata", { control = control })
      rows = as_list(as_table(as_table(result).resultSubset).rows)
      if #rows ~= row_count then
        invalid_response()
      end
    end
    request("query/dispose", {}, "release the table metadata", { control = control })
    query_exists = false
    return metadata.from_rows(rows)
  end

  local checking, locked = false, false

  -- Compare the same projection using the same service representation, so
  -- no culture-dependent values have to be re-encoded as SQL literals.
  -- Include every key column, making each original tuple unique.
  local function row_key(cells)
    local values = {}
    for i, cell in ipairs(cells) do
      values[i] = cell.is_null and vim.NIL or cell.display_value
    end
    return vim.json.encode(values)
  end

  function session.check_originals_async(guard, control)
    assert(connected and not query_exists and not initialize_sent and not disposed and not locked)
    local names = vim.tbl_map(function(column)
      return qualified_name({ name = column.name })
    end, guard.columns)
    local sql = ([[
SET NOCOUNT ON; SET XACT_ABORT ON;
BEGIN TRANSACTION;
CREATE TABLE #SqlServerEditGuard (marker bit);
SELECT %s FROM %s WITH (UPDLOCK, HOLDLOCK)
WHERE (%s);]]):format(
      table.concat(names, ", "),
      qualified_name(guard.target),
      table.concat(guard.predicates, ") OR (")
    )
    query_exists, query_running = true, true
    checking = true
    local complete = request(
      "query/executeString",
      { query = sql },
      "check for concurrent changes",
      { notification = "query/complete", control = control }
    )
    query_running = false
    local batches = as_list(complete.batchSummaries)
    local summaries = #batches == 1 and not batches[1].hasError and as_list(batches[1].resultSetSummaries)
    if not summaries or #summaries ~= 1 then
      error(service_failure("check for concurrent changes"), 0)
    end
    local function conflict()
      error(
        failure(
          "edit_conflict",
          "A row changed or was removed since editing began. Nothing was applied. Refresh the query before retrying."
        ),
        0
      )
    end
    if summaries[1].rowCount ~= #guard.rows then
      conflict()
    end
    local result = request(
      "query/subset",
      { batchIndex = 0, resultSetIndex = 0, rowsStartIndex = 0, rowsCount = #guard.rows },
      "check the original row values",
      { control = control }
    )
    local actual = as_list(as_table(as_table(result).resultSubset).rows)
    if #actual ~= #guard.rows then
      invalid_response()
    end
    local expected = {}
    for _, cells in ipairs(guard.rows) do
      expected[row_key(cells)] = true
    end
    for _, row in ipairs(actual) do
      local cells = {}
      if #as_list(row) ~= #guard.columns then
        invalid_response()
      end
      for index, raw in ipairs(row) do
        if type(as_table(raw).isNull) ~= "boolean" or (not raw.isNull and type(raw.displayValue) ~= "string") then
          invalid_response()
        end
        cells[index] = result_cells.normalize(raw, guard.columns[index], settings)
        if cells[index].completeness ~= "complete" then
          conflict()
        end
      end
      local key = row_key(cells)
      if not expected[key] then
        conflict()
      end
      expected[key] = nil
    end
    request("query/dispose", {}, "release the comparison results", { control = control })
    query_exists, locked = false, true
  end

  -- Run the approved statements on the isolated connection that just
  -- verified the target. Never publish this batch as a user query.
  function session.apply_async(statements, control)
    assert(connected and not query_exists and not initialize_sent and not disposed)
    local begin = locked
        and [[
      IF @@TRANCOUNT <> 1 OR OBJECT_ID(N'tempdb..#SqlServerEditGuard') IS NULL
        THROW 51001, 'The original row locks were lost. Refresh the result.', 1;
    ]]
      or "BEGIN TRANSACTION;"
    local batch = { "SET NOCOUNT ON; SET XACT_ABORT ON; BEGIN TRY", begin }
    for _, statement in ipairs(statements) do
      batch[#batch + 1] = statement .. ";"
      batch[#batch + 1] = "IF @@ROWCOUNT <> 1 THROW 51000, 'Expected exactly one affected row. Refresh the result.', 1;"
    end
    batch[#batch + 1] = [[
      COMMIT TRANSACTION;
      SELECT N'committed' AS EditOutcome, N'' AS EditMessage;
    END TRY
    BEGIN CATCH
      IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
      SELECT N'rolled back' AS EditOutcome, ERROR_MESSAGE() AS EditMessage;
    END CATCH;]]
    query_exists, query_running = true, true
    local ok, outcome, message = pcall(function()
      local complete = request("query/executeString", { query = table.concat(batch, "\n") }, "apply reviewed changes", {
        notification = "query/complete",
        control = control,
      })
      query_running = false
      local batches = as_list(complete.batchSummaries)
      local summaries = #batches == 1 and not batches[1].hasError and as_list(batches[1].resultSetSummaries)
      local last = summaries and summaries[#summaries]
      if not last or last.rowCount ~= 1 then
        invalid_response()
      end
      local result = request("query/subset", {
        batchIndex = 0,
        resultSetIndex = #summaries - 1,
        rowsStartIndex = 0,
        rowsCount = 1,
      }, "confirm the outcome of the edits", { control = control })
      local row = result.resultSubset.rows[1]
      return row[1].displayValue, row[2].displayValue
    end)
    if ok and outcome == "committed" then
      checking = false
      return
    end
    if ok and outcome == "rolled back" and type(message) == "string" then
      checking = false
      error(failure("edit_rolled_back", "Changes rolled back: " .. message), 0)
    end
    if not ok and type(outcome) == "table" and outcome.code == "edit_request_not_sent" and query_running then
      error(outcome, 0)
    end
    error(
      failure(
        "edit_apply_unknown",
        "Could not confirm whether changes committed. Check the database and rerun the query before retrying."
      ),
      0
    )
  end

  function session.initialize_async(target, control)
    if not connected or initialize_sent or query_exists or disposed then
      error(failure("edit_unavailable", "Cannot initialize this Edit Data session"), 0)
    end
    local handler, row_count
    handler = function(_, complete)
      if type(complete) == "table" and complete.ownerUri == owner_uri then
        local batch = (complete.batchSummaries or {})[1]
        local summary = batch and (batch.resultSetSummaries or {})[1]
        if summary then
          row_count = summary.rowCount
          if vim.islist(summary.columnInfo) then
            query_columns = vim.tbl_map(function(raw)
              local column = result_column.from_protocol(raw)
              column.generated = raw.isComputed == true
                or raw.isIdentity == true
                or raw.isAutoIncrement == true
                or raw.isExpression == true
                or raw.isReadOnly == true
              return column
            end, summary.columnInfo)
          end
        end
      end
    end
    utils.register_lsp_handler(client, "query/complete", handler)
    initialize_sent, query_exists = true, true
    local ok, result = pcall(request, "edit/initialize", {
      filters = vim.empty_dict(),
      objectType = "Table",
      objectName = target.name,
      schemaName = target.schema,
      queryString = target.sql,
    }, "initialize Edit Data", { notification = "edit/sessionReady", control = control })
    utils.unregister_lsp_handler(client, "query/complete", handler)
    if not ok then
      error(result, 0)
    end
    if result.success ~= true then
      error(service_failure("initialize Edit Data", result.message), 0)
    end
    initialized = true
    return row_count and as_id(row_count) or nil
  end

  function session.subset_async(start_index, count, control)
    local result = as_table(edit_request("subset", {
      rowStartIndex = start_index,
      rowCount = count,
    }, "load editable rows", control))
    local rows = vim.tbl_map(function(row)
      return normalize_row(row, query_columns, settings)
    end, as_list(result.subset))
    local columns = normalize_columns(result.columnInfo, query_columns)
    if #rows ~= result.rowCount then
      invalid_response()
    end
    for _, row in ipairs(rows) do
      if #row.cells ~= #columns then
        invalid_response()
      end
    end
    for index, column in ipairs(query_columns) do
      if not columns[index] or columns[index].name ~= column.name then
        invalid_response()
      end
    end
    return { rows = rows, columns = columns, row_count = #rows }
  end

  function session.update_cell_async(row_id, column_id, value, control)
    local result = edit_request("updateCell", {
      rowId = row_id,
      columnId = column_id,
      newValue = encode_value(value),
    }, "stage the cell update", control)
    return normalize_cell_result(result, query_columns[column_id + 1], settings)
  end

  function session.create_row_async(control)
    local result = as_table(edit_request("createRow", {}, "stage a new row", control))
    local row = normalize_row(result.row, query_columns, settings)
    -- A fresh insert marks even generated/default cells dirty. Only user
    -- changes should be replayed on redo or checked as explicit SQL NULL.
    for _, cell in ipairs(row.cells) do
      cell.is_dirty = false
    end
    local defaults = {}
    for index, value in ipairs(as_list(result.defaultValues)) do
      defaults[index - 1] = string_or_nil(value)
    end
    if result.newRowId ~= row.id or row.state ~= "inserted" then
      invalid_response()
    end
    return { row = row, defaults = defaults }
  end

  function session.delete_row_async(row_id, control)
    as_table(edit_request("deleteRow", { rowId = row_id }, "stage the row deletion", control))
  end

  function session.revert_cell_async(row_id, column_id, control)
    local result = edit_request("revertCell", {
      rowId = row_id,
      columnId = column_id,
    }, "revert the cell", control)
    return normalize_cell_result(result, query_columns[column_id + 1], settings)
  end

  function session.revert_row_async(row_id, control)
    local result = as_table(edit_request("revertRow", { rowId = row_id }, "revert the row", control))
    if result.row == nil or result.row == vim.NIL then
      return nil
    end
    return normalize_row(result.row, query_columns, settings)
  end

  function session.script_async(control)
    local result = as_table(edit_request("script", {}, "generate the review SQL", control))
    for _, script in ipairs(as_list(result.scripts)) do
      if type(script) ~= "string" or not script:find("%S") then
        invalid_response()
      end
    end
    return result.scripts
  end

  function session.dispose_async()
    if disposed then
      return false
    end
    disposed = true
    if pending_cancel then
      pending_cancel()
    end
    if initialize_sent then
      if not initialized then
        cleanup("edit/cancel", "cancel Edit Data initialization")
      end
      cleanup("edit/dispose", "dispose the Edit Data session")
    elseif query_running then
      cleanup("query/cancel", "cancel the isolated query")
    end
    if query_exists then
      cleanup("query/dispose", "release the Edit Data results")
    end
    if checking then
      -- Explicitly release preflight locks on conflicts, cancellation and
      -- malformed replies, even if the service pools the connection.
      pcall(request, "query/executeString", {
        query = "IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;",
      }, "release the original row locks", { cleanup = true, notification = "query/complete" })
      cleanup("query/dispose", "release the rollback results")
    end
    if connect_sent then
      -- Leaving the connection type unset closes every connection for the
      -- isolated URI and cancels any outstanding connection attempt.
      cleanup("connection/disconnect", "disconnect the Edit Data session")
    end
    return true
  end

  return session
end

return M
