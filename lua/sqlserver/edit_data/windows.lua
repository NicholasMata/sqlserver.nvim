local api = vim.api
local M = {}

local function centered(width, height)
  width = math.max(1, math.min(width, vim.o.columns - 4))
  height = math.max(1, math.min(height, vim.o.lines - 4))
  return {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height - 2) / 2),
    col = math.floor((vim.o.columns - width - 2) / 2),
  }
end

local function floating(buf, layout, opts, cleanup)
  local win = api.nvim_open_win(
    buf,
    true,
    vim.tbl_extend("force", layout(), {
      style = "minimal",
      border = "rounded",
      title_pos = "center",
      footer_pos = "center",
    }, opts)
  )
  local resize = api.nvim_create_autocmd("VimResized", {
    callback = function()
      api.nvim_win_set_config(win, layout())
    end,
  })
  api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      api.nvim_del_autocmd(resize)
      if cleanup then
        cleanup()
      end
    end,
  })
  return win
end

function M.grid(buf)
  local win = floating(buf, function()
    return centered(math.floor(vim.o.columns * 0.9), math.floor(vim.o.lines * 0.9))
  end, {
    title = " Edit Data ",
    footer = " i edit   o insert   dd delete   X NULL   u undo   gs review   K actions   q close ",
    zindex = 50,
  })
  vim.wo[win].wrap = false
  vim.wo[win].signcolumn = "yes"
  vim.wo[win].cursorline = true
  return win
end

function M.review(buf)
  local function layout()
    local width = math.max(1, math.floor(vim.o.columns * 0.72))
    local height = 2
    for _, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
      height = height + math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / width))
    end
    return centered(width, math.min(height, math.floor(vim.o.lines * 0.7)))
  end
  local win = floating(buf, layout, {
    title = " Review generated SQL ",
    footer = " q back to grid  ·  :SQLServer ExecuteBuffer to run ",
    zindex = 60,
  }, function()
    if api.nvim_buf_is_valid(buf) then
      pcall(vim.keymap.del, "n", "q", { buffer = buf })
    end
  end)
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.keymap.set("n", "q", function()
    api.nvim_win_hide(win)
  end, { buffer = buf, desc = "Hide SQL review" })
  return win
end

function M.input(parent, line, col, width, value, accept)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(value, "\n", { plain = true }))
  local win = api.nvim_open_win(buf, true, {
    relative = "win",
    win = parent,
    bufpos = { line - 1, col },
    row = 0,
    col = 0,
    width = math.min(api.nvim_win_get_width(parent), math.max(width, 8, vim.fn.strdisplaywidth(value) + 1)),
    height = math.min(5, api.nvim_buf_line_count(buf)),
    style = "minimal",
    zindex = 70,
  })
  vim.wo[win].winhighlight = "NormalFloat:PmenuSel,Normal:PmenuSel"
  vim.wo[win].wrap = false
  vim.wo[win].winbar = ""
  local function finish(step)
    local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    vim.cmd.stopinsert()
    api.nvim_win_close(win, true)
    if step then
      accept(text, step)
    end
  end
  for key, step in pairs({ ["<Esc>"] = false, ["<CR>"] = 0, ["<Tab>"] = 1, ["<S-Tab>"] = -1 }) do
    vim.keymap.set({ "i", "n" }, key, function()
      finish(step)
    end, { buffer = buf })
  end
  api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    once = true,
    callback = function()
      vim.schedule(function()
        if api.nvim_win_is_valid(win) then
          api.nvim_win_close(win, true)
        end
      end)
    end,
  })
  vim.cmd.startinsert({ bang = true })
  return win
end

return M
