local api = vim.api
local ui = require("sqlserver.edit_data.ui")
local eq = MiniTest.expect.equality
local T = MiniTest.new_set()

local function press(key, mode)
  vim.fn.maparg(key, mode or "n", false, true).callback()
end

T["Grid keeps cell coordinates and undoes repeated updates in reverse order"] = function()
  local source = api.nvim_get_current_buf()
  local row =
    { id = 42, state = "clean", cells = { { display_value = "東京" }, { display_value = "Tea", is_dirty = false } } }
  local snapshot = {
    target = { schema = "dbo", name = "Products" },
    columns = { { id = 0, name = "City" }, { id = 1, name = "Name", is_editable = true, is_nullable = true } },
    rows = { row },
    row_count = 1,
    pending_count = 0,
    capabilities = { update = true },
  }
  local changes = {}
  local close
  local function current()
    return vim.deepcopy(snapshot)
  end
  local session = {
    snapshot = current,
    _on_close = function(fn)
      close = fn
    end,
    close = function()
      close()
    end,
    change = function(action, opts, done)
      table.insert(changes, { action, opts })
      local dirty = action == "update"
      row.state = dirty and "updated" or "clean"
      snapshot.pending_count = dirty and 1 or 0
      row.cells[2] = { display_value = opts.value or "Tea", is_null = dirty and opts.value == nil, is_dirty = dirty }
      done(current())
    end,
  }
  assert(ui.open(source, session, { max_cell_width = 40 }))
  local grid = api.nvim_get_current_buf()
  local ok, err = pcall(function()
    local config = api.nvim_win_get_config(0)
    eq(config.relative, "editor")
    eq(config.width, math.floor(vim.o.columns * 0.9))
    eq(api.nvim_buf_get_lines(grid, 0, 1, false)[1]:sub(1, 4), "City")
    press("l")
    press("i")
    eq(api.nvim_get_current_line(), "Tea")
    press("<Esc>", "i")
    eq(#changes, 0)
    eq(api.nvim_get_current_buf(), grid)
    press("X")
    press("i")
    eq(api.nvim_get_current_line(), "")
    api.nvim_buf_set_lines(0, 0, -1, false, { "Coffee" })
    press("<CR>", "i")
    press("u")
    press("u")
    local null = { row_id = 42, column_id = 1 }
    eq(changes, {
      { "update", null },
      { "update", { row_id = 42, column_id = 1, value = "Coffee" } },
      { "update", null },
      { "revert_cell", null },
    })
    press("u")
    eq(#changes, 4)
    press("q")
  end)
  if ui.is_open(grid) then
    session.close()
  end
  assert(vim.wait(1000, function()
    return not api.nvim_buf_is_valid(grid)
  end))
  eq(api.nvim_get_current_buf(), source)
  assert(ok, err)
end

return T
