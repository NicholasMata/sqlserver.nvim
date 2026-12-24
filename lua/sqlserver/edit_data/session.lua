local script = require("sqlserver.edit_data.script")

local M = {}

local uncertain_errors = {
  edit_cancelled = true,
  edit_invalid_response = true,
  edit_request_failed = true,
  edit_timeout = true,
}

function M.create(adapter, target, database, capabilities, initial, with_verified_target)
  local columns = {}
  for _, column in ipairs(initial.columns) do
    columns[column.id] = column
  end
  local rows = initial.rows
  local incomplete_keys = {}
  if capabilities.update or capabilities.delete then
    local keys = {}
    for _, name in ipairs(target.primary_key) do
      keys[name] = true
    end
    for _, row in ipairs(rows) do
      for index, column in ipairs(initial.columns) do
        local cell = row.cells[index]
        if keys[column.name] and (cell.is_null or (cell.completeness and cell.completeness ~= "complete")) then
          incomplete_keys[row.id] = true
        end
      end
    end
  end
  -- set_cell replaces individual cells. Keep the original cell references
  -- independently of edits and reversions, without copying their values.
  local originals = {}
  for _, row in ipairs(rows) do
    originals[row.id] = vim.list_slice(row.cells)
  end
  local pending = {}
  local active, approved, applied
  local closed = false
  local uncertain
  local session = {}

  function session.snapshot()
    return vim.deepcopy({
      columns = initial.columns,
      rows = rows,
      row_count = initial.row_count or #initial.rows,
      pending_count = vim.tbl_count(pending),
      capabilities = capabilities,
      target = { schema = target.schema, name = target.name },
      database = database,
    })
  end

  local function mark_uncertain()
    uncertain = {
      code = "edit_state_uncertain",
      message = "Could not verify the service's pending edits. Close and reopen Edit Data.",
    }
    error(uncertain, 0)
  end

  local function run(callback, mutates)
    assert(not closed, "This edit session has closed")
    assert(not applied, "These changes have already been applied")
    assert(not active, "Wait for the current Edit Data operation")
    if uncertain then
      error(uncertain, 0)
    end
    if mutates then
      approved = nil
    end
    local control = {}
    active = control
    local ok, result = pcall(callback, control)
    active = nil
    if closed and not control.applying then
      error("This edit session has closed", 0)
    end
    if control.cancelled then
      error({ code = "cancelled", message = "SQL review cancelled" }, 0)
    end
    if not ok then
      if mutates and type(result) == "table" and uncertain_errors[result.code] then
        mark_uncertain()
      end
      error(result, 0)
    end
    return result
  end

  local function find_row(id)
    for index, row in ipairs(rows) do
      if row.id == id then
        return row, index
      end
    end
    error("Choose a row from this edit session", 0)
  end

  local function find_cell(row, column_id)
    local column = columns[column_id]
    local cell = column and row.cells[column_id + 1]
    assert(cell, "Choose a cell from this edit session")
    return cell, column
  end

  local function set_cell(row, column_id, response)
    row.cells[column_id + 1] = response.cell
    if row.state ~= "inserted" then
      row.state = response.is_row_dirty and "updated" or "clean"
      pending[row.id] = response.is_row_dirty and "updated" or nil
    end
  end

  local function update_cell(row, opts, control)
    local ok, result = pcall(adapter.update_cell_async, row.id, opts.column_id, opts.value, control)
    if ok then
      set_cell(row, opts.column_id, result)
      return
    end
    -- The pinned service may create an empty update entry before rejecting
    -- a value. A clean row had no other edits to preserve.
    if not closed and row.state == "clean" and type(result) == "table" and result.code == "edit_value_rejected" then
      local cleared, reverted = pcall(adapter.revert_row_async, row.id, control)
      if cleared then
        if not (reverted and reverted.id == row.id and reverted.state == "clean") then
          mark_uncertain()
        end
      elseif not (type(reverted) == "table" and reverted.code == "edit_no_pending_update") then
        mark_uncertain()
      end
    end
    error(result, 0)
  end

  function session.action_async(action, opts)
    opts = opts or {}
    return run(function(control)
      if action == "insert" then
        assert(capabilities.insert, capabilities.reason or "This result cannot insert rows")
        local result = adapter.create_row_async(control)
        rows[#rows + 1] = result.row
        pending[result.row.id] = "inserted"
        return session.snapshot()
      end
      local row, index = find_row(opts.row_id)
      if action == "update" then
        local cell, column = find_cell(row, opts.column_id)
        assert(row.state ~= "deleted", "Revert the row deletion before editing a cell")
        assert(row.state == "inserted" or capabilities.update, capabilities.reason or "This result is read-only")
        assert(not incomplete_keys[row.id], "This row's original primary key value is incomplete")
        assert(column.is_editable, "This column is read-only")
        assert(cell.completeness == nil or cell.completeness == "complete", "This cell's original value is incomplete")
        assert(opts.value == nil or type(opts.value) == "string", "Use a string value or nil for SQL NULL")
        assert(opts.value ~= nil or column.is_nullable, "This column does not accept SQL NULL")
        update_cell(row, opts, control)
      elseif action == "delete" then
        assert(capabilities.delete, capabilities.reason or "This result cannot delete rows")
        assert(not incomplete_keys[row.id], "This row's original primary key value is incomplete")
        assert(row.state == "clean", "Revert the pending row change before marking it for deletion")
        adapter.delete_row_async(row.id, control)
        row.state = "deleted"
        pending[row.id] = "deleted"
      elseif action == "revert_cell" then
        local cell = find_cell(row, opts.column_id)
        assert(row.state ~= "deleted" and cell.is_dirty, "This cell has no pending edit to revert")
        set_cell(row, opts.column_id, adapter.revert_cell_async(row.id, opts.column_id, control))
      elseif action == "revert_row" then
        assert(pending[row.id], "This row has no pending edit to revert")
        local reverted = adapter.revert_row_async(row.id, control)
        if reverted then
          rows[index] = reverted
        else
          table.remove(rows, index)
        end
        pending[row.id] = nil
      else
        error("Unknown Edit Data action", 0)
      end
      return session.snapshot()
    end, true)
  end

  function session.script_async()
    return run(function(control)
      assert(next(pending), "There are no pending edits to script")
      control.script = true
      local statements = adapter.script_async(control)
      if control.cancelled then
        error({ code = "cancelled", message = "SQL review cancelled" }, 0)
      end
      local expected_nulls = {}
      for _, row in ipairs(rows) do
        if row.state == "inserted" or row.state == "updated" then
          for index, cell in ipairs(row.cells) do
            if cell.is_dirty and cell.is_null then
              local nulls = expected_nulls[row.state] or {}
              local name = initial.columns[index].name
              nulls[name] = (nulls[name] or 0) + 1
              expected_nulls[row.state] = nulls
            end
          end
        end
      end
      local sql, reason, predicates = script.validate(statements, target, database, pending, expected_nulls)
      assert(sql, reason)
      local guard
      if #predicates > 0 then
        local expected = {}
        for id, kind in pairs(pending) do
          if kind ~= "inserted" then
            local cells = assert(originals[id], "Missing original row for the pending change")
            for _, cell in ipairs(cells) do
              assert(
                not cell.completeness or cell.completeness == "complete",
                "Cannot check concurrent changes with incomplete original cells. Select complete columns and rerun the query."
              )
            end
            expected[#expected + 1] = cells
          end
        end
        guard = { target = target, columns = initial.columns, rows = expected, predicates = predicates }
        with_verified_target(control)
      end
      approved = { sql = sql, statements = vim.deepcopy(statements), guard = guard }
      return { sql = sql, database = database }
    end)
  end

  function session.apply_async(reviewed_sql)
    return run(function(control)
      assert(approved and approved.sql == reviewed_sql, "Edits changed. Review the current changes before applying.")
      local statements, guard = approved.statements, approved.guard
      approved = nil
      with_verified_target(control, function(verifier)
        if guard then
          verifier.check_originals_async(guard, control)
          assert(not closed, "This edit session has closed")
        end
        control.applying = true
        local ok, err = pcall(verifier.apply_async, statements, control)
        if not ok then
          if type(err) == "table" and err.code == "edit_apply_unknown" then
            uncertain = err
          end
          error(err, 0)
        end
        applied = true
      end)
      assert(applied, "The changes could not be applied")
      return #statements
    end)
  end

  function session.cancel_script()
    if not (active and active.script) then
      return false
    end
    active.cancelled = true
    if active.cancel then
      active.cancel()
    end
    return true
  end

  function session.dispose_async()
    if closed then
      return
    end
    closed = true
    if active and active.cancel then
      active.cancel()
    end
    adapter.dispose_async()
  end

  return session
end

return M
