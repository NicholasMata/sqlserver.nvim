local utils = require("sqlserver.utils")
local M = {}

-- A service change may complete synchronously (e.g. rejected input) or later.
-- Drive groups sequentially without nesting callbacks for each pasted cell.
local function change(session, action, opts)
  local thread = coroutine.running()
  local snapshot, failure
  session.change(action, opts, function(result, err)
    snapshot, failure = result, err
    if coroutine.status(thread) == "suspended" then
      utils.try_resume(thread)
    end
  end)
  if not snapshot and not failure then
    coroutine.yield()
  end
  if failure then
    error(failure, 0)
  end
  return snapshot
end

local function find_row(snapshot, id)
  for _, row in ipairs(snapshot.rows) do
    if row.id == id then
      return row
    end
  end
  error("The edited row is no longer available", 0)
end

local function check_cell(snapshot, row, op)
  local column = snapshot.columns[op.column_id + 1]
  assert(column and column.is_editable, "This column is read-only")
  if row then
    local cell = row.cells[op.column_id + 1]
    assert(row.state ~= "deleted", "Revert the row deletion before editing a cell")
    assert(row.state == "inserted" or snapshot.capabilities.update, "This result cannot update rows")
    assert(not cell.completeness or cell.completeness == "complete", "This cell's original value is incomplete")
  end
  assert(op.value ~= nil or column.is_nullable, "This column does not accept SQL NULL")
end

local function validate(snapshot, ops)
  for _, op in ipairs(ops) do
    if op.action == "insert" then
      assert(snapshot.capabilities.insert, "This result cannot insert rows")
      for _, value in ipairs(op.values or {}) do
        check_cell(snapshot, nil, value)
      end
    else
      local row = find_row(snapshot, op.row_id)
      if op.action == "update" then
        check_cell(snapshot, row, op)
      elseif op.action == "delete" then
        assert(snapshot.capabilities.delete, "This result cannot delete rows")
        assert(row.state == "clean", "Revert the pending row change before marking it for deletion")
      end
    end
  end
end

local function value_of(cell)
  if not cell.is_null then
    return cell.invariant_value or cell.display_value
  end
end

local function dirty_values(row)
  local values = {}
  for i, cell in ipairs(row.cells) do
    if cell.is_dirty then
      values[#values + 1] = { column_id = i - 1, value = value_of(cell) }
    end
  end
  return values
end

function M.create(session)
  local history = {}
  local undo, redo = {}, {}
  local busy = false
  -- Recreating an inserted row can assign a different service id. Its older
  -- history entries all share this reference, including entries on redo.
  local inserted = {}

  local function apply(snapshot, op, inverse)
    if op.action == "insert" then
      snapshot = change(session, "insert", {})
      local ref = op.ref or {}
      ref.id = snapshot.rows[#snapshot.rows].id
      inserted[ref.id] = ref
      -- Even a rejected value must remove the newly staged partial row.
      inverse[#inverse + 1] = { action = "revert_row", ref = ref }
      for _, value in ipairs(op.values or {}) do
        snapshot = change(session, "update", { row_id = ref.id, column_id = value.column_id, value = value.value })
      end
      return snapshot
    end

    local ref = op.ref or inserted[op.row_id] or { id = op.row_id }
    local row = find_row(snapshot, ref.id)
    local result = change(session, op.action, { row_id = ref.id, column_id = op.column_id, value = op.value })
    if op.action == "delete" then
      inverse[#inverse + 1] = { action = "revert_row", ref = ref }
    elseif op.action == "revert_row" then
      if row.state == "deleted" then
        inverse[#inverse + 1] = { action = "delete", ref = ref }
      elseif row.state == "inserted" then
        inserted[ref.id] = nil
        inverse[#inverse + 1] = { action = "insert", ref = ref, values = dirty_values(row) }
      else
        for _, value in ipairs(dirty_values(row)) do
          inverse[#inverse + 1] = { action = "update", ref = ref, column_id = value.column_id, value = value.value }
        end
      end
    else
      local previous = row.cells[op.column_id + 1]
      if previous.is_dirty then
        inverse[#inverse + 1] = { action = "update", ref = ref, column_id = op.column_id, value = value_of(previous) }
      elseif find_row(result, ref.id).cells[op.column_id + 1].is_dirty then
        inverse[#inverse + 1] = { action = "revert_cell", ref = ref, column_id = op.column_id }
      end
    end
    return result
  end

  local function run(ops, source, destination, callback)
    if busy then
      callback(nil, { code = "edit_busy", message = "Wait for the current edit to finish" })
      return
    end
    busy = true
    utils.try_resume(coroutine.create(function()
      local snapshot = session.snapshot()
      local inverse = {}
      local ok, err = pcall(function()
        if source then
          for i = #ops, 1, -1 do
            snapshot = apply(snapshot, ops[i], inverse)
          end
        else
          validate(snapshot, ops)
          for _, op in ipairs(ops) do
            snapshot = apply(snapshot, op, inverse)
          end
        end
      end)
      if ok then
        if source then
          table.remove(source)
        end
        if #inverse > 0 then
          destination[#destination + 1] = inverse
          if not source then
            redo = {}
          end
        end
      else
        -- Compensate only changes accepted in this group. Prior pending
        -- operations and both stacks survive a rejected paste or bulk edit.
        local restored = pcall(function()
          snapshot = session.snapshot()
          for i = #inverse, 1, -1 do
            snapshot = apply(snapshot, inverse[i], {})
          end
        end)
        if not restored then
          undo, redo = {}, {}
          snapshot = session.snapshot()
          err = {
            code = "edit_rollback_failed",
            message = "Could not restore all staged edits. Check the grid before continuing.",
          }
        elseif type(err) ~= "table" then
          err = { code = "edit_invalid_change", message = tostring(err) }
        end
      end
      busy = false
      callback(snapshot, err)
    end))
  end

  function history.change(ops, callback)
    run(ops, nil, undo, callback)
  end

  function history.undo(callback)
    run(undo[#undo] or {}, undo, redo, callback)
  end

  function history.redo(callback)
    run(redo[#redo] or {}, redo, undo, callback)
  end

  function history.busy()
    return busy
  end

  return history
end

return M
