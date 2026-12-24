local utils = require("sqlserver.utils")
local M = {}

local start_marker = "<!--StartFragment-->"
local end_marker = "<!--EndFragment-->"

---@param fragment string
---@return string
function M.cf_html(fragment)
  local html = "<html><body>" .. start_marker .. fragment .. end_marker .. "</body></html>"
  local header_template = table.concat({
    "Version:0.9",
    "StartHTML:%010d",
    "EndHTML:%010d",
    "StartFragment:%010d",
    "EndFragment:%010d",
    "",
  }, "\r\n")
  local empty_header = header_template:format(0, 0, 0, 0)
  local _, start_end = html:find(start_marker, 1, true)
  local end_start = assert(html:find(end_marker, 1, true))
  local start_html = #empty_header
  local end_html = start_html + #html
  local start_fragment = start_html + start_end
  local end_fragment = start_html + end_start - 1
  return header_template:format(start_html, end_html, start_fragment, end_fragment) .. html
end

-- Keep data out of command arguments, including large tables and quoted SQL.
local mac_script = [[
  ObjC.import("AppKit")
  const data = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile
  const result = $.NSJSONSerialization.JSONObjectWithDataOptionsError(data, 0, null)
  const item = $.NSPasteboardItem.alloc.init
  if (!item.setStringForType(result.objectForKey("html"), $.NSPasteboardTypeHTML) ||
      !item.setStringForType(result.objectForKey("tsv"), $.NSPasteboardTypeString))
    throw Error("Could not prepare clipboard formats")
  const board = $.NSPasteboard.generalPasteboard
  board.clearContents
  if (!board.writeObjects($.NSArray.arrayWithObject(item))) throw Error("Could not copy results")
]]

local windows_script = [[
  $ErrorActionPreference = "Stop"
  Add-Type -AssemblyName System.Windows.Forms
  [Console]::InputEncoding = [Text.Encoding]::UTF8
  $result = [Console]::In.ReadToEnd() | ConvertFrom-Json
  $item = New-Object System.Windows.Forms.DataObject
  $item.SetData([Windows.Forms.DataFormats]::Html, $false, $result.html)
  $item.SetData([Windows.Forms.DataFormats]::UnicodeText, $false, $result.tsv)
  [Windows.Forms.Clipboard]::SetDataObject($item, $true)
]]

local copyq_script = [[
  var result = JSON.parse(str(input()))
  copy(mimeHtml, result.html, mimeText, result.tsv)
]]

local function provider(system_name)
  if system_name == "Darwin" then
    return { "osascript", "-l", "JavaScript", "-e", mac_script }
  end
  if system_name == "Windows_NT" then
    return { "powershell.exe", "-NoProfile", "-STA", "-Command", windows_script }
  end
  if vim.fn.executable("copyq") == 1 then
    return { "copyq", "eval", copyq_script }
  end
  -- These single-format tools would overwrite the first format on a second write.
  if vim.fn.executable("wl-copy") == 1 then
    return { "wl-copy", "--type", "text/plain;charset=utf-8" }, true
  end
  if vim.fn.executable("xclip") == 1 then
    return { "xclip", "-selection", "clipboard", "-t", "UTF8_STRING" }, true
  end
end

local function encode(payload, system_name)
  return vim.json.encode({
    html = system_name == "Windows_NT" and M.cf_html(payload.html) or payload.html,
    tsv = payload.tsv,
  })
end

local function write_async(command, contents, timeout)
  local co = coroutine.running()
  local timer
  local finished = false
  local function finish(result)
    if finished then
      return
    end
    finished = true
    if timer and not timer:is_closing() then
      timer:close()
    end
    utils.try_resume(co, result)
  end

  -- Provider diagnostics may contain query data. Keep them out of :messages.
  local started, process = pcall(vim.system, command, {
    stdin = contents,
    stdout = false,
    stderr = false,
  }, vim.schedule_wrap(finish))
  if not started then
    return false, "Could not start " .. command[1] .. ". Check that it is installed and executable."
  end
  if timeout then
    -- Bound the wait even when a helper ignores SIGTERM or never calls back.
    timer = vim.defer_fn(function()
      if not finished then
        pcall(process.kill, process, 9)
        finish(nil)
      end
    end, timeout)
  end
  local result = coroutine.yield()
  if not result then
    return false,
      ("Clipboard write timed out after %d ms. Increase timeouts.clipboard or export the results."):format(timeout)
  end
  if result.signal and result.signal ~= 0 then
    return false,
      ("%s was terminated by signal %d. Try copying fewer rows or exporting the results."):format(
        command[1],
        result.signal
      )
  end
  if result.code ~= 0 then
    return false,
      ("%s failed to copy results (exit %d). Check the clipboard provider, copy fewer rows, or export the results."):format(
        command[1],
        result.code
      )
  end
  return true
end

---@param payload { html: string, tsv: string }
---@param timeout integer|false
---@return boolean
---@return string? error
---@return string? formats
function M.copy_results_async(payload, timeout)
  local system_name = vim.uv.os_uname().sysname
  local command, plain_only = provider(system_name)
  if not command then
    return false, "Install and start CopyQ for HTML and TSV, or install wl-copy or xclip for TSV only"
  end
  local contents = payload.tsv
  if not plain_only then
    local ok, encoded = pcall(encode, payload, system_name)
    if not ok then
      return false, "Could not encode the clipboard data. Try copying fewer rows or exporting the results."
    end
    contents = encoded
  end
  local ok, err = write_async(command, contents, timeout)
  if not ok then
    return false, err
  end
  return true, nil, plain_only and "TSV only (use CopyQ for HTML)" or "HTML and TSV"
end

return M
