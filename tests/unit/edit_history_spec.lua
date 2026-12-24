local history = require("sqlserver.edit_data.history")
local sessions = require("sqlserver.edit_data.session")
local eq = MiniTest.expect.equality
local T = MiniTest.new_set()

local function row(id, state)
  return { id = id, state = state or "clean", cells = { { display_value = "Original" }, { display_value = "0" } } }
end

local function fixture()
  local next_id = 10
  local adapter = {
    update_cell_async = function(_, _, value)
      if value == "invalid" then
        error({ code = "edit_value_rejected", message = "Invalid value" }, 0)
      end
      return { is_row_dirty = true, cell = { is_dirty = true, is_null = value == nil, display_value = value or "NULL" } }
    end,
    revert_cell_async = function(id, col)
      return { is_row_dirty = false, cell = row(id).cells[col + 1] }
    end,
    create_row_async = function()
      next_id = next_id + 1
      return { row = row(next_id, "inserted") }
    end,
    delete_row_async = function() end,
    revert_row_async = function(id)
      if id < 10 then
        return row(id)
      end
    end,
  }
  local session = sessions.create(
    adapter,
    { schema = "dbo", name = "Inventory", primary_key = {} },
    "Demo",
    { insert = true, update = true, delete = true },
    {
      columns = {
        { id = 0, name = "Name", is_editable = true, is_nullable = true },
        { id = 1, name = "Stock", is_editable = true, is_nullable = false },
      },
      rows = { row(1), row(2) },
    }
  )
  local api = { snapshot = session.snapshot, calls = 0 }
  function api.change(action, opts, done)
    api.calls = api.calls + 1
    vim.schedule(function()
      local ok, result = pcall(session.action_async, action, opts)
      if ok then
        done(result)
      else
        done(nil, result)
      end
    end)
  end
  return history.create(api), api
end

local function run(h, action, ops)
  local snapshot, err
  local function done(result, failure)
    snapshot, err = result, failure
  end
  if ops then
    h.change(ops, done)
  else
    h[action](done)
  end
  assert(vim.wait(1000, function()
    return not h.busy()
  end, 5))
  assert(snapshot, err and err.message)
  return snapshot, err
end

local function update(id, value, col)
  return { action = "update", row_id = id, column_id = col or 0, value = value }
end

T["Undo and redo preserve a group, including repeated edits and SQL NULL"] = function()
  local h, api = fixture()
  local before = api.snapshot()
  local changed = run(h, "change", { update(1, "Apple"), update(1, nil), update(2, "Pear") })
  eq(changed.pending_count, 2)
  assert(changed.rows[1].cells[1].is_null)
  eq(run(h, "undo"), before)
  eq(run(h, "redo"), changed)
  eq(run(h, "undo"), before)
  local divergent = run(h, "change", { update(2, "Lemon") })
  eq(run(h, "redo"), divergent)
end

T["Redo rebinds edits to a recreated row and can restore a discarded insert"] = function()
  local h = fixture()
  local inserted = run(
    h,
    "change",
    { { action = "insert", values = { { column_id = 0, value = "Copy" }, { column_id = 1, value = "3" } } } }
  )
  local first = inserted.rows[3]
  eq(first.cells[1].display_value, "Copy")
  run(h, "change", { update(first.id, "Renamed") })
  run(h, "undo")
  eq(#run(h, "undo").rows, 2)
  local second = run(h, "redo").rows[3]
  assert(second.id ~= first.id)
  eq(second.cells, first.cells)
  eq(run(h, "redo").rows[3].cells[1].display_value, "Renamed")
  eq(#run(h, "change", { { action = "revert_row", row_id = second.id } }).rows, 2)
  eq(run(h, "undo").rows[3].cells[1].display_value, "Renamed")
  eq(run(h, "undo").rows[3].cells, first.cells)
end

T["An invalid paste restores earlier edits and removes partial inserts"] = function()
  local h = fixture()
  local before = run(h, "change", { update(1, "Previous") })
  local restored, err = run(h, "change", {
    update(1, "Replacement"),
    update(2, "Temporary"),
    { action = "insert", values = { { column_id = 0, value = "New" }, { column_id = 1, value = "invalid" } } },
  })
  eq(err.code, "edit_value_rejected")
  eq(restored, before)
  eq(run(h, "undo").pending_count, 0)
end

T["Invalid cells are caught before staging and overlapping input is refused"] = function()
  local h, api = fixture()
  local _, err = run(h, "change", { update(1, "Temporary"), update(2, nil, 1) })
  eq(err.code, "edit_invalid_change")
  eq(api.calls, 0)
  local deletes = { { action = "delete", row_id = 1 }, { action = "delete", row_id = 2 } }
  local changed
  h.change(deletes, function(snapshot)
    changed = snapshot
  end)
  assert(h.busy())
  h.undo(function(_, failure)
    err = failure
  end)
  eq(err.code, "edit_busy")
  assert(vim.wait(1000, function()
    return not h.busy()
  end, 5))
  eq(changed.pending_count, 2)
  eq(run(h, "undo").pending_count, 0)
  eq(run(h, "redo"), changed)
end

return T
