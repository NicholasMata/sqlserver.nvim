local clipboard = require("sqlserver.platform.clipboard")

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

T["Clipboard providers publish both formats in one call or report TSV only"] = function()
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
    vim.system = function(command, options)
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
      return {
        wait = function()
          return { code = 0 }
        end,
      }
    end
    local ok, err, formats = clipboard.copy_results(payload)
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
end

return T
