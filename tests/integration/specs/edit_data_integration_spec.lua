local sqlserver = require("sqlserver")
local helpers = require("tests.helpers")
local integration = require("tests.helpers.integration")
local view = require("sqlserver.results.ui.view")

local T = MiniTest.new_set()
local eq = MiniTest.expect.equality

local function query(source, text)
  return integration.await(function(done)
    sqlserver.execute({ bufnr = source, scope = "buffer", text = text }, done)
  end)
end

local function show(source, result)
  view.show(result.result_sets, {
    results = { max_cell_width = 50, history_limit = 3 },
    open_results_in = function(bufnr)
      vim.api.nvim_set_current_buf(bufnr)
    end,
  }, source, result.dispose)
  return vim.api.nvim_get_current_buf()
end

local function edit(bufnr)
  return integration.await(function(done)
    sqlserver.edit_data({ bufnr = bufnr }, done)
  end)
end

local function change(session, action, opts)
  return integration.await(function(done)
    session.change(action, opts, done)
  end)
end

local function review(session)
  return integration.await(session.script)
end

T["Review mixed changes without altering query results or database rows"] = helpers.async(function()
  local source = integration.new_query_buffer()
  integration.connect(source, "TestDbA")
  local sql = "SELECT ID, Name, Notes FROM dbo.EditReview ORDER BY ID"
  local result = query(source, sql)
  local bufnr = show(source, result)
  local session = edit(bufnr)
  local rows = session.snapshot().rows
  eq(#rows, 2)
  change(session, "update", { row_id = rows[1].id, column_id = 1, value = "Grüße O'Neil" })
  local with_null = change(session, "update", { row_id = rows[1].id, column_id = 2 })
  assert(with_null.rows[1].cells[3].is_null)
  local null_script_ok, null_script_error = pcall(review, session)
  assert(not null_script_ok and tostring(null_script_error):find("did not preserve SQL NULL", 1, true))
  eq(session.snapshot(), with_null)
  change(session, "revert_cell", { row_id = rows[1].id, column_id = 2 })
  change(session, "delete", { row_id = rows[2].id })
  local inserted = change(session, "insert")
  local insert_id = inserted.rows[3].id
  eq(inserted.pending_count, 3)
  assert(not pcall(review, session), "An insert with missing required values must fail")
  eq(session.snapshot(), inserted)
  assert(not pcall(change, session, "update", { row_id = insert_id, column_id = 0, value = "not an integer" }))
  change(session, "update", { row_id = insert_id, column_id = 0, value = "3" })
  change(session, "update", { row_id = insert_id, column_id = 1, value = "Third" })
  local generated = review(session)
  eq(generated.database, "TestDbA")
  assert(generated.sql:find("UPDATE [dbo].[EditReview]", 1, true), generated.sql)
  assert(generated.sql:find("WHERE ([ID] = 1)", 1, true), generated.sql)
  assert(generated.sql:find("N'Grüße O''Neil'", 1, true), generated.sql)
  assert(generated.sql:find("INSERT INTO [dbo].[EditReview]", 1, true), generated.sql)
  assert(generated.sql:find("DELETE FROM [dbo].[EditReview] WHERE ([ID] = 2)", 1, true), generated.sql)

  local path = vim.fn.tempname() .. ".csv"
  integration.await(function(done)
    sqlserver.export_results({ bufnr = bufnr, path = path }, done)
  end)
  local csv = table.concat(vim.fn.readfile(path), "\n")
  vim.fn.delete(path)
  assert(csv:find("First", 1, true) and csv:find("Second", 1, true) and not csv:find("Third", 1, true))
  eq(result.result_sets[1].rows[1][2].display_value, "First")
  local fresh = query(source, sql)
  eq(fresh.result_sets[1].rows, result.result_sets[1].rows)
  fresh.dispose()
  change(session, "revert_cell", { row_id = rows[1].id, column_id = 1 })
  change(session, "update", { row_id = rows[1].id, column_id = 1, value = "Revert the row" })
  change(session, "revert_row", { row_id = rows[1].id })
  change(session, "revert_row", { row_id = rows[2].id })
  local clean = change(session, "revert_row", { row_id = insert_id })
  eq(clean.pending_count, 0)
  eq(#clean.rows, #rows)
  assert(session.close())
end)

T["Duplicate rows without a declared key are ineligible for update or delete"] = helpers.async(function()
  local source = integration.new_query_buffer()
  integration.connect(source, "TestDbA")
  local result = query(source, "SELECT ID, Name FROM dbo.EditEligibilityDuplicates")
  local bufnr = show(source, result)
  local session = edit(bufnr)
  local snapshot = session.snapshot()
  assert(snapshot.capabilities.insert and not snapshot.capabilities.update and not snapshot.capabilities.delete)
  local id = snapshot.rows[1].id
  assert(not pcall(change, session, "update", { row_id = id, column_id = 1, value = "Different" }))
  assert(not pcall(change, session, "delete", { row_id = id }))
  eq(snapshot, session.snapshot())
  assert(not pcall(review, session))
  integration.await(function(done)
    sqlserver.disconnect(source, done)
  end)
  assert(not session.close())
  assert(not pcall(edit, bufnr))
end)

T["Review checks composite key literals and revalidates the declared primary key"] = helpers.async(function()
  local source = integration.new_query_buffer()
  integration.connect(source, "TestDbA")
  local result = query(source, "SELECT TenantID, Code, Name FROM dbo.EditCompositeReview")
  local session = edit(show(source, result))
  change(session, "update", { row_id = session.snapshot().rows[1].id, column_id = 2, value = "Adjusted" })
  local generated = review(session)
  assert(generated.sql:find("[TenantID] = 1", 1, true), generated.sql)
  assert(generated.sql:find("[Code] = N'North'", 1, true), generated.sql)
  query(source, "ALTER TABLE dbo.EditCompositeReview DROP CONSTRAINT PK_EditCompositeReview")
  local ok, err = pcall(review, session)
  query(
    source,
    "ALTER TABLE dbo.EditCompositeReview ADD CONSTRAINT PK_EditCompositeReview PRIMARY KEY (TenantID, Code)"
  )
  assert(not ok and tostring(err):find("primary key changed", 1, true))
  eq(session.snapshot().pending_count, 1)
  session.close()
end)

T["Edit Data opens a connected SQL review buffer from the inline grid"] = helpers.async(function()
  local source = integration.new_query_buffer()
  integration.connect(source, "TestDbA")
  local bufnr = show(source, query(source, "SELECT ID, Name, Notes FROM dbo.EditReview WHERE ID = 1"))
  local edit_view = require("sqlserver.edit_data.ui")
  vim.cmd.SQLServer("EditData")
  assert(vim.wait(30000, edit_view.is_open, 10), "Edit Data did not open")
  local edit_bufnr = vim.api.nvim_get_current_buf()
  eq(vim.bo.filetype, "sqlserver-result")
  local old_select = vim.ui.select
  local old_input = vim.ui.input
  local ok, err = pcall(function()
    vim.api.nvim_win_set_cursor(0, { 4, 8 })
    vim.ui.input = function(opts, callback)
      eq(opts.prompt, "Name: ")
      callback("Inline")
    end
    vim.fn.maparg("<CR>", "n", false, true).callback()
    assert(
      vim.wait(10000, function()
        return vim.api.nvim_buf_get_lines(edit_bufnr, 0, 1, false)[1]:find("1 pending row", 1, true)
      end, 10),
      "Inline pending row was not rendered"
    )
    vim.ui.select = function(items, _, callback)
      assert(vim.tbl_contains(items, "Review generated SQL"))
      callback("Review generated SQL")
    end
    vim.fn.maparg("K", "n", false, true).callback()
    assert(
      vim.wait(30000, function()
        return vim.api.nvim_get_current_buf() ~= edit_bufnr
      end, 10),
      "SQL review buffer did not open"
    )
    local review_bufnr = vim.api.nvim_get_current_buf()
    eq(vim.bo.filetype, "sql")
    assert(vim.bo.modified and vim.bo.modifiable)
    eq(sqlserver.current_connection(review_bufnr).database, "TestDbA")
    local lines = vim.api.nvim_buf_get_lines(review_bufnr, 0, -1, false)
    assert(lines[1]:find("UPDATE [dbo].[EditReview] SET [Name] = N'Inline' WHERE ([ID] = 1)", 1, true))
    vim.api.nvim_set_current_win(vim.fn.bufwinid(edit_bufnr))
    vim.cmd.SQLServer("CloseEditData")
    assert(
      vim.wait(10000, function()
        return vim.api.nvim_get_current_buf() == bufnr and not vim.api.nvim_buf_is_valid(edit_bufnr)
      end, 10),
      "Closing Edit Data did not restore the original result"
    )
  end)
  vim.ui.select = old_select
  vim.ui.input = old_input
  assert(ok, err)
end)

return T
