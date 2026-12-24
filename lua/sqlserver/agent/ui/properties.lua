local inspector = require("sqlserver.agent.inspector")
local labels = require("sqlserver.agent.labels")
local status = require("sqlserver.agent.ui.status")

local M = {}

local function value_highlight(mark)
  local value = mark.value:lower()
  if mark.label == "Enabled" or mark.label == "Enable" then
    return value == "yes" and "SqlServerJobEnabled" or "SqlServerJobDisabled"
  end
  if mark.label == "Execution" then
    if value == "executing" or value == "completing" then
      return "SqlServerJobRunning"
    elseif value == "queued" or value:find("waiting", 1, true) or value == "between_retries" then
      return "SqlServerJobWaiting"
    elseif value == "suspended" then
      return "SqlServerJobSuspended"
    elseif value == "idle" then
      return "SqlServerJobIdle"
    end
  end
  if mark.label == "Last outcome" then
    return status.outcome(value)
  end
end

local function fit_float(bufnr, win, anchor, title, footer)
  local origin, available = 0, vim.o.columns
  if anchor and vim.api.nvim_win_is_valid(anchor) and vim.api.nvim_win_get_width(anchor) >= 40 then
    origin = vim.api.nvim_win_get_position(anchor)[2]
    available = vim.api.nvim_win_get_width(anchor)
  end
  local width = math.max(1, math.min(88, available - 4))
  local max_height = math.max(1, vim.o.lines - vim.o.cmdheight - 4)
  local config = {
    relative = "editor",
    row = 0,
    col = origin + math.max(0, math.floor((available - width - 2) / 2)),
    width = width,
    height = 1,
    border = "rounded",
    title = title,
    title_pos = "center",
    footer = footer,
    footer_pos = "center",
  }
  if win then
    vim.api.nvim_win_set_config(win, config)
  else
    win = vim.api.nvim_open_win(bufnr, true, vim.tbl_extend("force", config, { style = "minimal" }))
    vim.wo[win].wrap = true
    vim.wo[win].linebreak = true
    vim.wo[win].breakindent = true
  end
  config.height = math.min(vim.api.nvim_win_text_height(win, {}).all, max_height)
  config.row = math.max(0, math.floor((max_height - config.height) / 2))
  vim.api.nvim_win_set_config(win, config)
  return win
end

function M.open(job, data, on_close, anchor)
  local pages = inspector.properties(job, data)
  local page_index, entry_index = 1, 1
  local bufnr = vim.api.nvim_create_buf(false, true)
  local win
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].filetype = "sqlserver-job-properties"
  local namespace = vim.api.nvim_create_namespace("sqlserver-agent-properties")
  vim.api.nvim_set_hl(0, "SqlServerJobPropertyLabel", { default = true, link = "Comment" })
  vim.api.nvim_set_hl(0, "SqlServerJobPropertyHeading", { default = true, link = "Function" })

  local function render()
    local tabs, spans, column = {}, {}, 2
    for index, page in ipairs(pages) do
      local tab = ("%d %s"):format(index, page.label)
      if index > 1 then
        tab = tab .. (" (%d)"):format(#page.entries)
      end
      spans[index] = { column, column + #tab }
      tabs[#tabs + 1] = tab
      column = column + #tab + 3
    end
    local page = pages[page_index]
    local content = { "", "  " .. job.name:gsub("[%c]", " "), "", "  " .. table.concat(tabs, "   ") }
    local headings, fields = {}, {}
    local entries = page_index == 1 and page.entries or { page.entries[entry_index] }
    for _, item in ipairs(entries) do
      if #item.lines > 0 or page_index > 1 then
        content[#content + 1] = ""
        headings[#headings + 1] = #content
        local title = page_index == 1 and item.label:upper() or item.label
        if page_index > 1 and #page.entries > 1 then
          title = title .. ("  (%d/%d)"):format(entry_index, #page.entries)
        end
        content[#content + 1] = "  " .. title
        local start = #content
        for _, line in ipairs(item.lines) do
          content[#content + 1] = "  " .. line
        end
        for _, mark in ipairs(item.marks) do
          fields[#fields + 1] = { row = start + mark.line, mark = mark }
        end
      end
    end
    if #entries == 0 then
      vim.list_extend(content, { "", "  No " .. page.label:lower() })
    end
    content[#content + 1] = ""
    vim.bo[bufnr].modifiable = true
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, content)
    vim.bo[bufnr].modifiable = false
    vim.api.nvim_buf_clear_namespace(bufnr, namespace, 0, -1)
    for index, span in ipairs(spans) do
      vim.api.nvim_buf_set_extmark(bufnr, namespace, 3, span[1], {
        end_col = span[2],
        hl_group = index == page_index and "Title" or "Comment",
      })
    end
    vim.api.nvim_buf_set_extmark(bufnr, namespace, 1, 2, { end_col = #content[2], hl_group = "Title" })
    for _, row in ipairs(headings) do
      vim.api.nvim_buf_set_extmark(bufnr, namespace, row, 2, {
        end_col = #content[row + 1],
        hl_group = "SqlServerJobPropertyHeading",
      })
    end
    for _, field in ipairs(fields) do
      local row, mark = field.row, field.mark
      vim.api.nvim_buf_set_extmark(bufnr, namespace, row, 2, {
        end_col = mark.label_end + 2,
        hl_group = "SqlServerJobPropertyLabel",
      })
      local group = value_highlight(mark)
      if group and mark.value_start then
        vim.api.nvim_buf_set_extmark(bufnr, namespace, row, mark.value_start + 2, {
          end_col = #content[row + 1],
          hl_group = group,
        })
      end
    end
    local footer = page_index > 1 and #page.entries > 1 and " 1–4 / h/l Sections · [/] Entries · q Close "
      or " 1–4 / h/l Sections · q Close "
    win = fit_float(bufnr, win, anchor, " Job Properties ", footer)
    vim.api.nvim_win_set_cursor(win, { 1, 0 })
  end

  local function select_page(index)
    page_index = math.max(1, math.min(#pages, index))
    entry_index = 1
    render()
  end

  local function select_entry(offset)
    local count = #pages[page_index].entries
    if page_index > 1 and count > 0 then
      entry_index = (entry_index - 1 + offset) % count + 1
      render()
    end
  end

  local function close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  for index = 1, #pages do
    vim.keymap.set("n", tostring(index), function()
      select_page(index)
    end, { buffer = bufnr, silent = true })
  end
  vim.keymap.set("n", "h", function()
    select_page(page_index - 1)
  end, { buffer = bufnr, silent = true })
  vim.keymap.set("n", "l", function()
    select_page(page_index + 1)
  end, { buffer = bufnr, silent = true })
  vim.keymap.set("n", "[", function()
    select_entry(-1)
  end, { buffer = bufnr, silent = true })
  vim.keymap.set("n", "]", function()
    select_entry(1)
  end, { buffer = bufnr, silent = true })
  vim.keymap.set("n", "q", close, { buffer = bufnr, silent = true })
  vim.keymap.set("n", "<Esc>", close, { buffer = bufnr, silent = true })
  render()
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      if on_close then
        vim.schedule(on_close)
      end
    end,
  })
  vim.cmd("stopinsert")
  return win
end

function M.open_alert(alert, on_close, anchor)
  local sections = inspector.alert_properties(alert)
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].filetype = "sqlserver-alert-properties"
  local namespace = vim.api.nvim_create_namespace("sqlserver-agent-properties")
  local expanded = false
  local win

  local function render()
    local name = alert.name:gsub("[%c]", " ")
    local state = alert.enabled == true and "Enabled"
      or alert.enabled == false and "Disabled"
      or "Enabled state unknown"
    local kind = labels.alert_type(alert.type)
    local content = { "", "  " .. name, "  " .. state .. (kind and (" · " .. kind) or "") }
    local headings, fields = {}, {}
    for index, section in ipairs(sections) do
      if index < #sections or expanded then
        content[#content + 1] = ""
        headings[#headings + 1] = #content
        content[#content + 1] = "  " .. section.label:upper()
        local start = #content
        for _, line in ipairs(section.lines) do
          content[#content + 1] = "  " .. line
        end
        for _, mark in ipairs(section.marks) do
          fields[#fields + 1] = { start + mark.line, mark.label_end + 2 }
        end
        if #section.lines == 0 then
          content[#content + 1] = "  No details reported"
        end
      end
    end
    content[#content + 1] = ""

    vim.bo[bufnr].modifiable = true
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, content)
    vim.bo[bufnr].modifiable = false
    vim.api.nvim_buf_clear_namespace(bufnr, namespace, 0, -1)
    vim.api.nvim_buf_set_extmark(bufnr, namespace, 1, 2, { end_col = #content[2], hl_group = "Title" })
    for _, row in ipairs(headings) do
      vim.api.nvim_buf_set_extmark(bufnr, namespace, row, 2, { end_col = #content[row + 1], hl_group = "Title" })
    end
    for _, field in ipairs(fields) do
      vim.api.nvim_buf_set_extmark(bufnr, namespace, field[1], 2, { end_col = field[2], hl_group = "Comment" })
    end

    local footer = expanded and " d Less properties · q Close " or " d More properties · q Close "
    win = fit_float(bufnr, win, anchor, " Alert Properties ", footer)
    vim.api.nvim_win_set_cursor(win, { 2, 0 })
    vim.api.nvim_win_call(win, function()
      vim.fn.winrestview({ topline = 1 })
    end)
  end

  render()
  vim.keymap.set("n", "d", function()
    expanded = not expanded
    render()
    if expanded then
      vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(bufnr) - #sections[#sections].lines - 1, 0 })
    end
  end, { buffer = bufnr, desc = "Toggle more alert properties" })
  vim.keymap.set("n", "q", "<Cmd>close<CR>", { buffer = bufnr })
  vim.keymap.set("n", "<Esc>", "<Cmd>close<CR>", { buffer = bufnr })
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      if on_close then
        vim.schedule(on_close)
      end
    end,
  })
  vim.cmd("stopinsert")
  return win
end

return M
