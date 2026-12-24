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

T["Edit Data reviews in an unconnected scratch popup and returns without applying"] = helpers.async(function()
  local source = integration.new_query_buffer()
  integration.connect(source, "TestDbA")
  local bufnr = show(source, query(source, "SELECT ID, Name, Notes FROM dbo.EditReview WHERE ID = 1"))
  local edit_view = require("sqlserver.edit_data.ui")
  local edit_win = vim.api.nvim_get_current_win()
  local lines_before = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local function press(key, mode)
    vim.fn.maparg(key, mode or "n", false, true).callback()
  end
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  press("]c")
  local position = vim.api.nvim_win_get_cursor(0)
  local function cell_column()
    vim.cmd.redraw()
    return vim.fn.screenpos(edit_win, position[1], position[2] + 1).col
  end
  local original_column = cell_column()
  assert(original_column > 0)
  eq(vim.wo[edit_win].signcolumn, "yes")
  press("i")
  assert(
    vim.wait(30000, function()
      return vim.api.nvim_get_current_buf() ~= bufnr
    end, 10),
    "Inline editor did not open"
  )
  assert(edit_view.is_open(bufnr))
  eq(cell_column(), original_column)
  eq(vim.api.nvim_win_get_buf(edit_win), bufnr)
  eq(vim.api.nvim_get_current_line(), "First")
  local function pending(count)
    assert(
      vim.wait(10000, function()
        return view.render_winbar(bufnr):find(count .. " pending", 1, true)
      end, 10),
      "Incorrect pending row count"
    )
    eq(cell_column(), original_column)
  end
  eq(vim.api.nvim_win_get_config(0).relative, "win")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Inline" })
  press("<CR>", "i")
  pending(1)
  eq(vim.api.nvim_get_current_win(), edit_win)
  assert(vim.api.nvim_get_current_line():find("Inline", 1, true))
  press("u")
  pending(0)
  press("<CR>")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Inline" })
  press("<CR>", "i")
  pending(1)
  press("gs")
  assert(
    vim.wait(30000, function()
      return vim.api.nvim_get_current_buf() ~= bufnr
    end, 10),
    "SQL review buffer did not open"
  )
  local review_bufnr = vim.api.nvim_get_current_buf()
  eq(vim.bo.buftype, "nofile")
  eq(vim.bo.syntax, "sql")
  eq(vim.wo.winbar, "")
  local title = vim.api.nvim_win_get_config(0).title[1][1]
  assert(title:find("Review 1 change · TestDbA.dbo.EditReview", 1, true), title)
  assert(vim.bo.readonly and not vim.bo.modifiable)
  assert(not require("sqlserver.workspace.registry").get(review_bufnr))
  local lines = vim.api.nvim_buf_get_lines(review_bufnr, 0, -1, false)
  assert(lines[1]:find("UPDATE [dbo].[EditReview] SET [Name] = N'Inline' WHERE ([ID] = 1)", 1, true))
  eq(vim.api.nvim_win_get_config(0).relative, "editor")
  press("q")
  eq(vim.api.nvim_get_current_buf(), bufnr)
  assert(not vim.api.nvim_buf_is_valid(review_bufnr))
  pending(1)
  local select = vim.ui.select
  local choice
  vim.ui.select = function(_, opts, done)
    assert(opts.prompt:find("Discard changes", 1, true))
    done(choice)
  end
  local ok, err = pcall(function()
    press("q")
    pending(1)
    assert(edit_view.is_open(bufnr))
    choice = "Discard changes"
    vim.cmd.SQLServer("CloseEditData")
  end)
  vim.ui.select = select
  assert(ok, err)
  assert(
    vim.wait(10000, function()
      return vim.api.nvim_get_current_buf() == bufnr and not edit_view.is_open(bufnr)
    end, 10),
    "Closing Edit Data did not restore the original result"
  )
  eq(vim.api.nvim_get_current_win(), edit_win)
  eq(vim.api.nvim_win_get_cursor(0), position)
  eq(cell_column(), original_column)
  eq(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), lines_before)
  eq(vim.fn.maparg("K", "n", false, true).desc, "Show SQL result column type")
  assert(vim.bo.readonly and not vim.bo.modifiable)
end)

T["Edit Data keeps Enter inspection on a read-only result"] = helpers.async(function()
  local source = integration.new_query_buffer()
  integration.connect(source, "TestDbA")
  local buf = show(source, query(source, "SELECT 42 AS Answer"))
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.fn.maparg("<CR>", "n", false, true).callback()
  assert(vim.wait(10000, function()
    return vim.b.sqlserver_cell_info ~= nil
  end, 10))
  assert(not require("sqlserver.edit_data.ui").is_open(buf))
  assert(not vim.bo.modifiable)
  vim.cmd.SQLServer("CloseCellInspector")
  eq(vim.api.nvim_get_current_buf(), buf)
end)

T["Edit Data applies a reviewed change and refreshes the original grid"] = helpers.async(function()
  local source = integration.new_query_buffer()
  integration.connect(source, "TestDbA")
  local setup = query(
    source,
    [[DROP TABLE IF EXISTS dbo.ApplyGrid;
    CREATE TABLE dbo.ApplyGrid(ID int PRIMARY KEY, Label nvarchar(30) NOT NULL);
    INSERT dbo.ApplyGrid VALUES(1,N'Original'),(2,N'Other');]]
  )
  setup.dispose()
  local buf = show(source, query(source, "SELECT ID, Label FROM dbo.ApplyGrid ORDER BY ID"))
  local win = vim.api.nvim_get_current_win()
  local before = view.provenance(buf).execution_id
  local function press(key)
    vim.fn.maparg(key, "n", false, true).callback()
  end
  vim.api.nvim_win_set_cursor(win, { 3, 0 })
  press("dd")
  assert(vim.wait(20000, function()
    return view.render_winbar(buf):find("1 pending", 1, true)
  end))
  press("gs")
  assert(vim.wait(20000, function()
    return vim.api.nvim_get_current_buf() ~= buf
  end))
  press("<C-s>")
  assert(
    vim.wait(20000, function()
      return view.provenance(buf).execution_id ~= before
    end, 20),
    vim.fn.execute("messages")
  )
  eq(vim.api.nvim_get_current_win(), win)
  eq(vim.api.nvim_get_current_buf(), buf)
  assert(not require("sqlserver.edit_data.ui").is_open(buf))
  eq(vim.api.nvim_buf_line_count(buf), 3)
  assert(vim.api.nvim_buf_get_lines(buf, 2, 3, false)[1]:find("Other", 1, true))
  local check = query(source, "SELECT ID FROM dbo.ApplyGrid")
  eq(#check.result_sets[1].rows, 1)
  check.dispose()
  query(source, "DROP TABLE dbo.ApplyGrid").dispose()
end)

T["Edit Data rolls back a failed batch and preserves staged changes"] = helpers.async(function()
  local source = integration.new_query_buffer()
  integration.connect(source, "TestDbA")
  query(
    source,
    [[DROP TABLE IF EXISTS dbo.ApplyRollback;
    CREATE TABLE dbo.ApplyRollback(ID int PRIMARY KEY, Qty int CHECK (Qty > 0));
    INSERT dbo.ApplyRollback VALUES(1,10),(2,20);]]
  ).dispose()
  local sql = "SELECT ID, Qty FROM dbo.ApplyRollback ORDER BY ID"
  local session = edit(show(source, query(source, sql)))
  local rows = session.snapshot().rows
  for i, value in ipairs({ "5", "-1" }) do
    change(session, "update", { row_id = rows[i].id, column_id = 1, value = value })
  end
  local approved = review(session)
  local ok, err = pcall(integration.await, function(done)
    session._apply(approved.sql, done)
  end)
  assert(not ok and tostring(err):find("rolled back", 1, true), tostring(err))
  eq(session.snapshot().pending_count, 2)
  local check = query(source, sql)
  eq(check.result_sets[1].rows[1][2].display_value, "10")
  check.dispose()
  session.close()
  query(source, "DROP TABLE dbo.ApplyRollback").dispose()
end)

T["Edit Data rejects concurrent changes before applying any staged edits"] = helpers.async(function()
  local source = integration.new_query_buffer()
  integration.connect(source, "TestDbA")
  query(
    source,
    [[DROP TABLE IF EXISTS dbo.EditConflict;
    CREATE TABLE dbo.EditConflict(ID int PRIMARY KEY, Qty int, Notes nvarchar(40));
    INSERT dbo.EditConflict VALUES(1,10,NULL),(2,20,N'initial');]]
  ).dispose()
  local sql = "SELECT ID, Qty, Notes FROM dbo.EditConflict ORDER BY ID"
  local session = edit(show(source, query(source, sql)))
  local rows = session.snapshot().rows
  change(session, "update", { row_id = rows[1].id, column_id = 1, value = "50" })
  change(session, "delete", { row_id = rows[2].id })
  local approved = review(session)
  query(source, "UPDATE dbo.EditConflict SET Notes = N'changed elsewhere' WHERE ID = 2").dispose()
  local ok, err = pcall(integration.await, function(done)
    session._apply(approved.sql, done)
  end)
  assert(not ok and tostring(err):find("changed or was removed", 1, true), tostring(err))
  eq(session.snapshot().pending_count, 2)
  local check = query(source, sql)
  eq(check.result_sets[1].rows[1][2].display_value, "10")
  eq(check.result_sets[1].rows[2][3].display_value, "changed elsewhere")
  check.dispose()
  session.close()
  query(source, "DROP TABLE dbo.EditConflict").dispose()
end)

T["Edit Data groups visual changes, paste and duplicate with undo and redo"] = helpers.async(function()
  local source = integration.new_query_buffer()
  integration.connect(source, "TestDbA")
  query(
    source,
    [[DROP TABLE IF EXISTS dbo.EditBulk;
    CREATE TABLE dbo.EditBulk(ID int IDENTITY PRIMARY KEY, Label nvarchar(50), Qty int, Total AS Qty*2);
    INSERT dbo.EditBulk VALUES(N'Alpha',1),(N'Beta',2);]]
  ).dispose()
  local sql = "SELECT ID, Label, Qty, Total FROM dbo.EditBulk ORDER BY ID"
  local buf = show(source, query(source, sql))
  local function press(key, mode)
    vim.fn.maparg(key, mode or "n", false, true).callback()
  end
  local function pending(n)
    assert(
      vim.wait(15000, function()
        return view.render_winbar(buf):find(n .. " pending", 1, true)
      end, 10),
      vim.fn.execute("messages")
    )
  end
  local function line(index)
    return vim.api.nvim_buf_get_lines(buf, index + 1, index + 2, false)[1]
  end
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  press("yy")
  pending(1)
  assert(line(3):find("Alpha", 1, true), line(3))
  press("u")
  pending(0)
  eq(vim.api.nvim_buf_line_count(buf), 4)
  press("<C-r>")
  pending(1)
  assert(line(3):find("Alpha", 1, true), line(3))
  press("u")
  pending(0)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  press("]c")
  vim.cmd("normal! vj")
  press("c", "x")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Shared" })
  press("<CR>", "i")
  pending(2)
  for i = 1, 2 do
    assert(line(i):find("Shared", 1, true), line(i))
  end
  press("u")
  pending(0)
  assert(line(1):find("Alpha", 1, true) and line(2):find("Beta", 1, true))
  vim.cmd("normal! 3GVj")
  press("d", "x")
  pending(2)
  press("u")
  pending(0)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  press("]c")
  local saved = vim.fn.getreginfo("a")
  vim.fn.setreg("a", "Green\t5\r\nBlue\t6\r\n")
  vim.cmd('normal "ap')
  vim.fn.setreg("a", saved)
  pending(2)
  assert(line(1):find("Green", 1, true) and line(2):find("Blue", 1, true))
  press("u")
  pending(0)
  press("<C-r>")
  pending(2)
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  press("yy")
  pending(3)
  press("u")
  pending(2)
  press("<C-r>")
  pending(3)
  press("gs")
  assert(
    vim.wait(20000, function()
      return vim.api.nvim_get_current_buf() ~= buf
    end),
    vim.fn.execute("messages")
  )
  local before = view.provenance(buf).execution_id
  press("<C-s>")
  assert(
    vim.wait(20000, function()
      return view.provenance(buf).execution_id ~= before
    end),
    vim.fn.execute("messages")
  )
  local check = query(source, sql)
  local rows = check.result_sets[1].rows
  eq(rows[1][2].display_value, "Green")
  eq(rows[2][3].display_value, "6")
  eq(rows[2][4].display_value, "12")
  eq(#rows, 3)
  eq(rows[3][2].display_value, "Green")
  eq(rows[3][4].display_value, "10")
  check.dispose()
  query(source, "DROP TABLE dbo.EditBulk").dispose()
end)

return T
