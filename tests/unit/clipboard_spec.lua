local clipboard = require("sqlserver.platform.clipboard")

local async = require("tests.helpers").async
local T = MiniTest.new_set()

T["Windows HTML clipboard payload should contain valid byte offsets"] = function()
  local fragment = "<table><tr><td>😀</td></tr></table>"
  local payload = clipboard.cf_html(fragment)
  local start_html = tonumber(payload:match("StartHTML:(%d+)"))
  local end_html = tonumber(payload:match("EndHTML:(%d+)"))
  local start_fragment = tonumber(payload:match("StartFragment:(%d+)"))
  local end_fragment = tonumber(payload:match("EndFragment:(%d+)"))

  assert(payload:sub(start_html + 1, start_html + 6) == "<html>")
  assert(end_html == #payload)
  assert(payload:sub(start_fragment + 1, end_fragment) == fragment)
end

T["Clipboard providers publish both formats in one call or report TSV only"] = async(function()
  local original_system, uname, executable = vim.system, vim.uv.os_uname, vim.fn.executable
  local payload = { html = "<table>😀</table>", tsv = "Name\tCity\n😀\tMontréal" }
  local function check(system, program, fallback)
    local calls = 0
    vim.uv.os_uname = function()
      return { sysname = system }
    end
    vim.fn.executable = function(name)
      return name == program and 1 or 0
    end
    vim.system = function(command, options, on_exit)
      calls = calls + 1
      assert(command[1] == program)
      assert(not table.concat(command, " "):find("😀", 1, true))
      if fallback then
        assert(options.stdin == payload.tsv)
      else
        local item = vim.json.decode(options.stdin)
        assert(item.tsv == payload.tsv)
        assert(item.html == (system == "Windows_NT" and clipboard.cf_html(payload.html) or payload.html))
      end
      on_exit({ code = 0, signal = 0 })
      return {}
    end
    local ok, err, formats = clipboard.copy_results_async(payload, 1000)
    assert(ok and calls == 1, err)
    assert(formats:find(fallback and "TSV only" or "HTML and TSV", 1, true))
  end
  local ok, err = pcall(function()
    check("Darwin", "osascript")
    check("Windows_NT", "powershell.exe")
    check("Linux", "copyq")
    check("Linux", "wl-copy", true)
    check("Linux", "xclip", true)
  end)
  vim.system, vim.uv.os_uname, vim.fn.executable = original_system, uname, executable
  assert(ok, err)
end)

T["Clipboard failures are actionable and never expose provider output"] = async(function()
  local system, uname, encode = vim.system, vim.uv.os_uname, vim.json.encode
  local payload = { html = "<table/>", tsv = "Value" }
  vim.uv.os_uname = function()
    return { sysname = "Darwin" }
  end
  local function check(reason)
    local ok, err = clipboard.copy_results_async(payload, 1000)
    assert(not ok and err:find(reason, 1, true), err)
    assert(not err:find("private", 1, true))
  end
  local ok, err = pcall(function()
    vim.system = function(_, _, on_exit)
      on_exit({ code = 0, signal = 9, stderr = "private" })
      return {}
    end
    check("signal 9")
    vim.system = function(_, _, on_exit)
      on_exit({ code = 1, signal = 0, stderr = "private" })
      return {}
    end
    check("exit 1")
    vim.system = function()
      error("private")
    end
    check("Could not start")
    vim.json.encode = function()
      error("private")
    end
    check("Could not encode")
  end)
  vim.system, vim.uv.os_uname, vim.json.encode = system, uname, encode
  assert(ok, err)
end)

T["Slow clipboard helpers yield, time out once and ignore a late success"] = async(function()
  local system, uname = vim.system, vim.uv.os_uname
  local exited, killed, responsive
  vim.uv.os_uname = function()
    return { sysname = "Darwin" }
  end
  vim.system = function(_, _, on_exit)
    exited = on_exit
    vim.schedule(function()
      responsive = true
    end)
    return {
      kill = function(_, signal)
        killed = signal
      end,
    }
  end
  local ran, ok, err = pcall(clipboard.copy_results_async, { html = "<table/>", tsv = "a" }, 25)
  vim.system, vim.uv.os_uname = system, uname
  assert(ran and not ok and err:find("timed out", 1, true), err)
  assert(responsive and killed == 9)
  exited({ code = 0, signal = 0 })
  local co = coroutine.running()
  vim.schedule(function()
    coroutine.resume(co, "next task")
  end)
  assert(coroutine.yield() == "next task", "Late clipboard callback resumed the caller again")
end, 2000)

return T
