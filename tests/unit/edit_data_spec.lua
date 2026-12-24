local script = require("sqlserver.edit_data.script")
local sessions = require("sqlserver.edit_data.session")
local eligibility = require("sqlserver.edit_data.eligibility")

local T = MiniTest.new_set()
local eq = MiniTest.expect.equality

local target = { schema = "dbo", name = "Workers", primary_key = { "ID", "Team" } }

T["Validates generated scripts while preserving service SQL"] = function()
  local statements = {
    "INSERT INTO [dbo].[Workers]([ID]) VALUES (-1)",
    "UPDATE [dbo].[Workers] SET [Name] = N'Example '' WHERE fake' WHERE ([ID] = 2) AND ([Team] = N'North')",
    "DELETE FROM [dbo].[Workers] WHERE ([ID] = 3) AND ([Team] = N'South')",
  }
  local reviewed, _, predicates = script.validate(statements, target, "Sample", { "inserted", "updated", "deleted" })
  eq(reviewed, table.concat(statements, ";\n\n") .. ";")
  eq(predicates, { " ([ID] = 2) AND ([Team] = N'North')", " ([ID] = 3) AND ([Team] = N'South')" })
  local decimal = "UPDATE [dbo].[Workers] SET [Pay] = CAST(13.45 AS MONEY) "
    .. "WHERE ([ID] = CAST(2.00 AS DECIMAL(10, 2))) AND ([Team] = N'North')"
  assert(script.validate({ decimal }, target, "Sample", { "updated" }))
end

T["Rejects scripts that do not constrain every verified key on the correct table"] = function()
  local delete = "DELETE FROM [dbo].[Workers] WHERE "
  for _, sql in ipairs({
    delete .. "([ID] = 1)",
    delete .. "([ID] = 1) OR ([Team] = N'A')",
    delete .. "([ID] = 1) AND ([Team] = N'A'); DELETE FROM [dbo].[Workers]",
    delete .. "([ID] = 1) AND ([Other] = N'A')",
    delete .. "([ID] = 1) AND ([Team] = [Team])",
    "DELETE FROM [Other].[dbo].[Workers] WHERE ([ID] = 1) AND ([Team] = N'A')",
    "UPDATE [dbo].[Workers] SET [Name] = 'A' WHERE ([ID] = 1) AND ([Team] = N'A')",
  }) do
    assert(not script.validate({ sql }, target, "Sample", { "deleted" }), sql)
  end
  local no_key = { schema = "dbo", name = "Workers", primary_key = {} }
  assert(not script.validate({ delete .. "([ID] = 1)" }, no_key, "Sample", { "deleted" }))
  assert(script.validate({ "INSERT INTO [dbo].[Workers] DEFAULT VALUES" }, no_key, "Sample", { "inserted" }))
  assert(not script.validate({}, target, "Sample", { "deleted" }))
end

T["Distinguishes SQL NULL from text and empty strings in generated scripts"] = function()
  local prefix = "UPDATE [dbo].[Workers] SET [Name] = "
  local predicate = " WHERE ([ID] = 2) AND ([Team] = N'A')"
  local expected = { updated = { Name = 1 } }
  for _, value in ipairs({ "N''", "N'NULL'" }) do
    assert(not script.validate({ prefix .. value .. predicate }, target, "Sample", { "updated" }, expected))
  end
  assert(script.validate({ prefix .. "NULL" .. predicate }, target, "Sample", { "updated" }, expected))
  local insert = "INSERT INTO [dbo].[Workers]([ID], [Name]) VALUES (3, NULL)"
  assert(script.validate({ insert }, target, "Sample", { "inserted" }, { inserted = { Name = 1 } }))
  assert(not script.validate({ insert }, target, "Sample", { "inserted" }))
end

T["Keeps inserts available for key types the pinned service cannot script faithfully"] = function()
  for _, type_name in ipairs({ "decimal", "numeric", "money", "smallmoney", "datetimeoffset" }) do
    local capabilities = eligibility.capabilities({ "ID" }, { { name = "ID", type_name = type_name } })
    assert(capabilities.insert and not capabilities.update and not capabilities.delete and capabilities.reason)
  end
end

T["Failed scripting preserves pending edits and snapshots stay independent"] = function()
  local verification_count = 0
  local failure = true
  local session = sessions.create(
    {
      update_cell_async = function(id, column, value)
        eq({ id, column }, { 5, 0 })
        if value == "invalid" then
          error("Cannot convert the value")
        end
        return { cell = { display_value = value, is_dirty = true }, is_row_dirty = true }
      end,
      revert_cell_async = function()
        return { cell = { display_value = "Original" }, is_row_dirty = false }
      end,
      script_async = function()
        if failure then
          error("Could not generate SQL")
        end
        return { "UPDATE [dbo].[Workers] SET [Name] = N'Edited' WHERE ([ID] = 2) AND ([Team] = N'A')" }
      end,
      dispose_async = function() end,
    },
    target,
    "Sample",
    { update = true },
    {
      columns = { { id = 0, name = "Name", is_editable = true } },
      rows = { { id = 5, state = "clean", cells = { { display_value = "Original" } } } },
    },
    function()
      verification_count = verification_count + 1
    end
  )
  local before = session.snapshot()
  eq(pcall(session.action_async, "update", { row_id = 5, column_id = 0, value = "invalid" }), false)
  eq(session.snapshot(), before)
  local updated = session.action_async("update", { row_id = 5, column_id = 0, value = "Edited" })
  eq(updated.pending_count, 1)
  eq(before.rows[1].cells[1].display_value, "Original")
  eq(pcall(session.script_async), false)
  eq(session.snapshot(), updated)
  failure = false
  assert(session.script_async().sql:find("Edited", 1, true))
  eq(verification_count, 1)
  local reverted = session.action_async("revert_cell", { row_id = 5, column_id = 0 })
  eq(reverted, before)
  session.dispose_async()
  eq(pcall(session.script_async), false)
end

T["Reconciles a rejected update on a clean row and blocks uncertain mutations"] = function()
  local updates = 0
  local reverted
  local row = { id = 5, state = "clean", cells = { { display_value = "Original" } } }
  local session = sessions.create(
    {
      update_cell_async = function()
        updates = updates + 1
        if updates == 1 then
          error({ code = "edit_value_rejected", message = "Invalid value" }, 0)
        elseif updates == 3 then
          error({ code = "edit_timeout" }, 0)
        end
        return { cell = { display_value = "Edited", is_dirty = true }, is_row_dirty = true }
      end,
      revert_row_async = function(id)
        reverted = id
        return vim.deepcopy(row)
      end,
    },
    target,
    "Sample",
    { update = true },
    {
      columns = { { id = 0, name = "Name", is_editable = true } },
      rows = { row },
    }
  )
  local update = { row_id = 5, column_id = 0, value = "Edited" }
  local ok, err = pcall(session.action_async, "update", update)
  eq(ok, false)
  eq(err.code, "edit_value_rejected")
  eq(reverted, 5)
  eq(session.snapshot().pending_count, 0)

  local pending = session.action_async("update", update)
  eq(pending.pending_count, 1)
  ok, err = pcall(session.action_async, "update", update)
  eq(ok, false)
  eq(err.code, "edit_state_uncertain")
  eq(session.snapshot(), pending)
  ok, err = pcall(session.script_async)
  eq(ok, false)
  eq(err.code, "edit_state_uncertain")
end

T["Apply consumes a verified review once and blocks retries after an uncertain write"] = function()
  local writes = 0
  local statement = "DELETE FROM [dbo].[Workers] WHERE ([ID] = 1) AND ([Team] = N'A')"
  local adapter = {
    delete_row_async = function() end,
    revert_row_async = function()
      return { id = 1, state = "clean", cells = {} }
    end,
    script_async = function()
      return { statement }
    end,
    check_originals_async = function() end,
    apply_async = function(statements)
      eq(statements, { statement })
      writes = writes + 1
      error({ code = "edit_apply_unknown", message = "No confirmation" }, 0)
    end,
  }
  local session = sessions.create(adapter, target, "Sample", { delete = true }, {
    columns = {},
    rows = { { id = 1, state = "clean", cells = {} } },
  }, function(_, apply)
    if apply then
      apply(adapter)
    end
  end)
  session.action_async("delete", { row_id = 1 })
  local review = session.script_async()
  eq(pcall(session.apply_async, review.sql .. " "), false)
  session.action_async("revert_row", { row_id = 1 })
  session.action_async("delete", { row_id = 1 })
  eq(pcall(session.apply_async, review.sql), false)
  eq(writes, 0)
  review = session.script_async()
  local ok, err = pcall(session.apply_async, review.sql)
  eq(ok, false)
  eq(err.code, "edit_apply_unknown")
  eq(pcall(session.script_async), false)
  eq(pcall(session.apply_async, review.sql), false)
  eq(writes, 1)
  eq(session.snapshot().pending_count, 1)
end

return T
