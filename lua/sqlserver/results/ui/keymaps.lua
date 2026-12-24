local M = {}

local configured_suffixes = { "s", "n", "p", "d", "y", "Y", "o", "v", "V" }
local cell_navigation = true
local configured_prefix
local configured_handlers
local cell_motion_keys = { "h", "j", "k", "l" }
local cell_motion_descriptions = {
  ["Previous SQL result cell"] = true,
  ["Next SQL result row"] = true,
  ["Previous SQL result row"] = true,
  ["Next SQL result cell"] = true,
}

local function remove_cell_motions(bufnr)
  for _, mode in ipairs({ "n", "x" }) do
    local mappings = {}
    for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(bufnr, mode)) do
      mappings[mapping.lhs] = mapping
    end
    for _, key in ipairs(cell_motion_keys) do
      local mapping = mappings[key]
      if mapping and cell_motion_descriptions[mapping.desc] then
        pcall(vim.keymap.del, mode, key, { buffer = bufnr })
      end
    end
  end
end

local function attach_cell_motions(bufnr, view)
  remove_cell_motions(bufnr)
  if not cell_navigation then
    return
  end
  local motions = {
    { "h", view.previous_cell, "Previous SQL result cell" },
    { "j", view.next_row, "Next SQL result row" },
    { "k", view.previous_row, "Previous SQL result row" },
    { "l", view.next_cell, "Next SQL result cell" },
  }
  for _, motion in ipairs(motions) do
    vim.keymap.set("n", motion[1], function()
      motion[2](vim.v.count1)
    end, { buffer = bufnr, desc = motion[3] })
  end
end

function M.attach(bufnr)
  local view = require("sqlserver.results.ui.view")
  local mappings = {
    { "]r", view.next_result, "Next SQL result" },
    { "[r", view.previous_result, "Previous SQL result" },
    {
      "]c",
      function()
        view.next_column(vim.v.count1)
      end,
      "Next SQL result column",
    },
    {
      "[c",
      function()
        view.previous_column(vim.v.count1)
      end,
      "Previous SQL result column",
    },
    { "K", view.show_column_info, "Show SQL result column type" },
    { "yic", view.copy_cell, "Yank complete SQL result cell" },
  }
  for _, mapping in ipairs(mappings) do
    vim.keymap.set("n", mapping[1], mapping[2], { buffer = bufnr, desc = mapping[3] })
  end
  local function edit(mode, key, action, desc)
    vim.keymap.set(mode, key, function()
      local selection
      if mode == "x" then
        local err
        selection, err = view.visual_selection(true)
        vim.cmd("normal! \27")
        if not selection then
          vim.notify(err, vim.log.levels.WARN)
          return
        end
      end
      require("sqlserver").commands.edit_data_result(action, selection)
    end, { buffer = bufnr, desc = desc })
  end
  edit("n", "i", "edit", "Edit SQL result cell")
  edit("n", "<CR>", "enter", "Edit or inspect SQL result cell")
  edit("n", "o", "insert", "Insert SQL result row")
  edit("n", "yy", "duplicate", "Duplicate SQL result row")
  edit("n", "p", "paste", "Paste spreadsheet cells")
  edit("n", "dd", "delete", "Stage SQL row deletion")
  edit("n", "X", "null", "Set SQL result cell to NULL")
  edit("x", "c", "fill", "Set selected SQL result cells")
  edit("x", "X", "clear", "Set selected SQL result cells to NULL")
  edit("x", "d", "delete_rows", "Stage selected SQL rows for deletion")
  vim.keymap.set("x", "]c", function()
    view.next_column(vim.v.count1)
  end, { buffer = bufnr, desc = "Next SQL result column" })
  vim.keymap.set("x", "[c", function()
    view.previous_column(vim.v.count1)
  end, { buffer = bufnr, desc = "Previous SQL result column" })
  vim.keymap.set("x", "ic", view.select_cell, { buffer = bufnr, desc = "Select SQL result cell contents" })
  attach_cell_motions(bufnr, view)
end

function M.configure(opts)
  cell_navigation = opts.cell_navigation ~= false
  local view = require("sqlserver.results.ui.view")
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].filetype == "sqlserver-result" then
      attach_cell_motions(bufnr, view)
    end
  end
end

local function attach_configured(prefix, handlers, bufnr)
  local is_plan = vim.b[bufnr].sqlserver_plan_info ~= nil
  local previous_prefix = vim.b[bufnr].sqlserver_result_keymap_prefix
  if previous_prefix and previous_prefix ~= prefix then
    for _, suffix in ipairs(configured_suffixes) do
      pcall(vim.keymap.del, "n", previous_prefix .. suffix, { buffer = bufnr })
    end
    pcall(vim.keymap.del, "x", previous_prefix .. "s", { buffer = bufnr })
    pcall(vim.keymap.del, "x", previous_prefix .. "y", { buffer = bufnr })
  end

  local mappings = {
    { "n", handlers.next_execution, "Next SQL execution" },
    { "p", handlers.previous_execution, "Previous SQL execution" },
    { "d", handlers.remove_result, "Remove SQL result" },
    { "o", handlers.show_query, "Show source SQL query" },
  }
  if is_plan then
    table.insert(mappings, { "s", handlers.export_plan, "Export SQL execution plan" })
  else
    table.insert(mappings, { "y", handlers.copy_results, "Copy SQL result as HTML and TSV" })
    table.insert(mappings, { "Y", handlers.copy_execution_results, "Copy all SQL execution results as HTML and TSV" })
    table.insert(mappings, { "v", handlers.inspect_result_cell, "Inspect SQL result cell" })
    table.insert(mappings, { "V", handlers.inspect_result_cell_buffer, "Open SQL result cell in buffer" })
    table.insert(mappings, { "s", handlers.export_query_results, "Export SQL result" })
  end
  for _, mapping in ipairs(mappings) do
    vim.keymap.set("n", prefix .. mapping[1], mapping[2], { buffer = bufnr, desc = mapping[3] })
  end
  if not is_plan then
    vim.keymap.set("x", prefix .. "s", function()
      handlers.export_query_results({ selection = true })
    end, { buffer = bufnr, desc = "Export selected SQL result cells" })
    vim.keymap.set("x", prefix .. "y", handlers.copy_result_selection, {
      buffer = bufnr,
      desc = "Copy selected SQL result cells as HTML and TSV",
    })
  end
  vim.b[bufnr].sqlserver_result_keymap_prefix = prefix
end

function M.attach_plan(bufnr)
  if configured_prefix then
    attach_configured(configured_prefix, configured_handlers, bufnr)
  end
end

function M.setup(prefix, handlers)
  configured_prefix = prefix
  configured_handlers = handlers
  local group = vim.api.nvim_create_augroup("sqlserver-result-keymaps", { clear = true })
  if not prefix then
    return
  end
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "sqlserver-result",
    callback = function(args)
      attach_configured(prefix, handlers, args.buf)
    end,
  })
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_valid(bufnr)
      and (vim.bo[bufnr].filetype == "sqlserver-result" or vim.b[bufnr].sqlserver_plan_info ~= nil)
    then
      attach_configured(prefix, handlers, bufnr)
    end
  end
end

function M.which_key_items(handlers)
  return {
    { "y", handlers.copy_results, desc = "Copy Results as HTML and TSV" },
    { "Y", handlers.copy_execution_results, desc = "Copy Execution Results as HTML and TSV" },
    { "v", handlers.inspect_result_cell, desc = "Inspect Cell" },
    { "V", handlers.inspect_result_cell_buffer, desc = "Open Cell in Buffer" },
    { "s", handlers.export_query_results, desc = "Export Query Result", icon = { icon = "", color = "green" } },
    { "n", handlers.next_execution, desc = "Next Execution" },
    { "p", handlers.previous_execution, desc = "Previous Execution" },
    { "o", handlers.show_query, desc = "Show Query" },
    { "d", handlers.remove_result, desc = "Remove Result", icon = { icon = "󰆴", color = "red" } },
  }
end

function M.which_key_plan_items(handlers)
  return {
    { "s", handlers.export_plan, desc = "Export Plan", icon = { icon = "", color = "green" } },
    { "n", handlers.next_execution, desc = "Next Execution" },
    { "p", handlers.previous_execution, desc = "Previous Execution" },
    { "o", handlers.show_query, desc = "Show Query" },
    { "d", handlers.remove_result, desc = "Remove Plan", icon = { icon = "󰆴", color = "red" } },
  }
end

function M.which_key_visual_items(handlers)
  return {
    {
      "s",
      function()
        handlers.export_query_results({ selection = true })
      end,
      desc = "Export Selected Cells",
      icon = { icon = "", color = "green" },
    },
    {
      "y",
      handlers.copy_result_selection,
      desc = "Copy Selected Cells as HTML and TSV",
    },
  }
end

return M
