local client = require("sqlserver.adapters.sql_tools_service.client")
local helpers = require("tests.helpers")
local installer = require("sqlserver.adapters.sql_tools_service.installer")

local T = MiniTest.new_set({
  hooks = {
    post_once = function()
      client.stop()
    end,
  },
})

T["managed SQL Tools Service installs from special-character paths"] = helpers.async(function()
  -- PowerShell treats spaces and ampersands as syntax when native command
  -- arguments are not preserved correctly. Exercise both the download archive
  -- and extraction destination with a path that requires proper quoting.
  local data_dir = vim.fn.tempname() .. " sqlserver.nvim & installer"
  local setup_complete = false
  local setup_error
  local stop_error

  vim.fn.mkdir(data_dir, "p")
  local ok, err = xpcall(function()
    require("sqlserver").setup({
      data_dir = data_dir,
      ui = { presenter = false, winbar = false },
    }, function(_, err)
      setup_error = err
      setup_complete = true
    end)

    assert(
      vim.wait(180000, function()
        return setup_complete
      end, 20),
      "SQL Tools Service installation timed out"
    )
    assert(not setup_error, setup_error)

    local executable = client.default_executable({ data_dir = data_dir })
    assert(vim.fn.filereadable(executable) == 1, "SQL Tools Service executable was not installed")
    assert(vim.fn.executable(executable) == 1, "SQL Tools Service file is not executable")

    local config_file = vim.fs.joinpath(data_dir, "config.json")
    local config = vim.json.decode(table.concat(vim.fn.readfile(config_file), "\n"))
    assert(config.tools_version == installer.default_version, "Installed SQL Tools Service version was not recorded")

    vim.cmd("enew")
    local bufnr = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_name(bufnr, vim.fn.tempname() .. ".sql")
    vim.bo[bufnr].filetype = "sql"
    local sql_client
    assert(
      vim.wait(60000, function()
        sql_client = vim.lsp.get_clients({ name = client.client_name, bufnr = bufnr })[1]
        return sql_client ~= nil
      end, 20),
      "SQL Tools Service did not attach to a SQL buffer"
    )
  end, debug.traceback)

  client.stop()
  if not vim.wait(30000, function()
    return #vim.lsp.get_clients({ name = client.client_name }) == 0
  end, 20) then
    stop_error = "SQL Tools Service client did not stop"
  end
  vim.fn.delete(data_dir, "rf")

  assert(ok, err)
  assert(not stop_error, stop_error)
end, 240000)

if vim.uv.os_uname().sysname == "Windows_NT" then
  T["Windows prepares one clipboard object with HTML and Unicode text"] = helpers.async(function()
    local system = vim.system
    -- Inspect the real WinForms object without replacing the user's clipboard.
    vim.system = function(command, opts, on_exit)
      local script, count = command[#command]:gsub(
        "%[Windows%.Forms%.Clipboard%]::SetDataObject[^\n]+",
        [[
        if ($item.GetData([Windows.Forms.DataFormats]::Html) -cne $result.html) { throw "HTML mismatch" }
        if ($item.GetData([Windows.Forms.DataFormats]::UnicodeText) -cne $result.tsv) { throw "TSV mismatch" }
        if (!$result.tsv.Contains([char]0x00e9)) { throw "UTF-8 mismatch" }
      ]]
      )
      assert(count == 1)
      command[#command] = script
      return system(command, opts, on_exit)
    end
    local ran, ok, err = pcall(require("sqlserver.platform.clipboard").copy_results_async, {
      html = "<table><tr><td>Montréal</td></tr></table>",
      tsv = "City\nMontréal",
    }, 10000)
    vim.system = system
    assert(ran, ok)
    assert(ok, err)
  end)
end

return T
