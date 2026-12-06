local utils = require("sqlserver.utils")

local M = {}

M.default_version = "6.0.20260902.1"

local platforms = {
  Windows = { arm64 = "win-arm64-net10.0.zip", x64 = "win-x64-net10.0.zip", x86 = "win-x86-net10.0.zip" },
  Linux = { arm64 = "linux-arm64-net10.0.tar.gz", x64 = "linux-x64-net10.0.tar.gz" },
  OSX = { arm64 = "osx-arm64-net10.0.tar.gz", x64 = "osx-x64-net10.0.tar.gz" },
}

function M.get_release(version, os, arch)
  version = version or M.default_version
  os = os or jit.os
  arch = arch or jit.arch
  if type(version) ~= "string" or not version:match("^[%w%.%-]+$") then
    error("tools_version must contain only letters, numbers, periods, and hyphens", 0)
  end
  if not platforms[os] then
    error("SQL Tools Service does not support operating system " .. tostring(os), 0)
  end
  local artifact = platforms[os][arch]
  if not artifact then
    error(string.format("SQL Tools Service does not support architecture %s on %s", tostring(arch), os), 0)
  end
  local filename = "Microsoft.SqlTools.ServiceLayer-" .. artifact
  return {
    version = version,
    filename = filename,
    url = string.format("https://github.com/microsoft/sqltoolsservice/releases/download/%s/%s", version, filename),
  }
end

function M.get_tools_download_url()
  return M.get_release().url
end

local function run_async(command, opts)
  local co = coroutine.running()
  opts = vim.tbl_extend("force", { text = true }, opts or {})
  vim.system(command, opts, function(result)
    vim.schedule(function()
      utils.try_resume(co, result)
    end)
  end)
  return coroutine.yield()
end

local function run_powershell_async(script, env)
  return run_async({ "powershell", "-NoProfile", "-Command", script }, { env = env })
end

local function remove(path)
  if vim.fn.isdirectory(path) == 1 or vim.fn.filereadable(path) == 1 then
    vim.fn.delete(path, "rf")
  end
end

local function command_error(command, result)
  local detail = vim.trim(result.stderr or "")
  if detail == "" then
    detail = "process exited with code " .. tostring(result.code)
  end
  return string.format("%s failed: %s", command, detail)
end

function M.download_tools_async(release, data_folder)
  if type(release) == "string" then
    release = { url = release, filename = release:match("[^/]+$") }
  end
  release.filename = release.filename or release.url:match("[^/]+$")

  local suffix = string.format("%d-%d", vim.fn.getpid(), vim.uv.hrtime())
  local target = vim.fs.joinpath(data_folder, "sqltools")
  local staging = vim.fs.joinpath(data_folder, "sqltools.installing-" .. suffix)
  local backup = vim.fs.joinpath(data_folder, "sqltools.previous-" .. suffix)
  local archive = vim.fs.joinpath(data_folder, "sqltools.download-" .. suffix .. "-" .. release.filename)
  local executable = vim.fs.joinpath(
    staging,
    jit.os == "Windows" and "MicrosoftSqlToolsServiceLayer.exe" or "MicrosoftSqlToolsServiceLayer"
  )

  remove(staging)
  remove(backup)
  local made_staging = vim.fn.mkdir(staging, "p")
  if jit.os == "Windows" then
    io.stderr:write(
      ("INSTALL PROBE staging=%q mkdir=%d exists=%d path_length=%d\n"):format(
        staging,
        made_staging,
        vim.fn.isdirectory(staging),
        #staging
      )
    )
  end
  utils.log_info("Downloading SQL Tools Service...")

  local download
  if jit.os == "Windows" then
    download = run_powershell_async(
      "$ProgressPreference='SilentlyContinue'; "
        .. "Invoke-WebRequest -Uri $env:SQLSERVER_NVIM_DOWNLOAD_URI "
        .. "-OutFile $env:SQLSERVER_NVIM_DOWNLOAD_ARCHIVE",
      {
        SQLSERVER_NVIM_DOWNLOAD_URI = release.url,
        SQLSERVER_NVIM_DOWNLOAD_ARCHIVE = archive,
      }
    )
  else
    download = run_async({ "curl", "-fsSL", release.url, "-o", archive })
  end
  if download.code ~= 0 then
    remove(staging)
    remove(archive)
    return false, command_error("SQL Tools Service download", download)
  end

  local extract
  if jit.os == "Windows" then
    extract = run_powershell_async(
      "$ErrorActionPreference='Stop'; "
        .. "Add-Type -AssemblyName System.IO.Compression.FileSystem; "
        .. "[IO.Compression.ZipFile]::ExtractToDirectory("
        .. "$env:SQLSERVER_NVIM_DOWNLOAD_ARCHIVE, $env:SQLSERVER_NVIM_INSTALL_STAGING)",
      {
        SQLSERVER_NVIM_DOWNLOAD_ARCHIVE = archive,
        SQLSERVER_NVIM_INSTALL_STAGING = staging,
      }
    )
  else
    extract = run_async({ "tar", "-xzf", archive, "-C", staging })
  end
  if jit.os == "Windows" then
    local children = vim.fn.isdirectory(staging) == 1 and vim.fn.readdir(staging) or {}
    local first_entries = vim.list_slice(children, 1, 12)
    local expected_name = vim.fs.basename(executable)
    io.stderr:write(
      ("INSTALL PROBE archive=%q bytes=%d path_length=%d\n"):format(archive, vim.fn.getfsize(archive), #archive)
    )
    io.stderr:write(
      ("INSTALL PROBE extraction exit=%d stdout=%q stderr=%q\n"):format(
        extract.code,
        extract.stdout or "",
        extract.stderr or ""
      )
    )
    io.stderr:write(
      ("INSTALL PROBE after extraction exists=%d entries=%d first=%s listed_exe=%s readable=%d uv_stat=%s\n"):format(
        vim.fn.isdirectory(staging),
        #children,
        vim.json.encode(first_entries),
        tostring(vim.list_contains(children, expected_name)),
        vim.fn.filereadable(executable),
        tostring(vim.uv.fs_stat(executable) ~= nil)
      )
    )
    local zip = run_powershell_async(
      [[
      $ErrorActionPreference = 'Stop'
      Add-Type -AssemblyName System.IO.Compression.FileSystem
      $zip = [IO.Compression.ZipFile]::OpenRead($env:SQLSERVER_NVIM_DOWNLOAD_ARCHIVE)
      try {
        $entries = @($zip.Entries | Where-Object { $_.Name -eq 'MicrosoftSqlToolsServiceLayer.exe' })
        Write-Output ('ZIP entries=' + $zip.Entries.Count)
        $entries | ForEach-Object { Write-Output ('ZIP executable=' + $_.FullName) }
      } finally {
        $zip.Dispose()
      }
    ]],
      { SQLSERVER_NVIM_DOWNLOAD_ARCHIVE = archive }
    )
    io.stderr:write(
      ("INSTALL PROBE zip exit=%d stdout=%q stderr=%q\n"):format(zip.code, zip.stdout or "", zip.stderr or "")
    )
    io.stderr:flush()
  end
  remove(archive)
  if extract.code ~= 0 then
    remove(staging)
    return false, command_error("SQL Tools Service extraction", extract)
  end
  if vim.fn.filereadable(executable) == 0 then
    remove(staging)
    return false, "SQL Tools Service archive did not contain the expected executable"
  end
  if jit.os ~= "Windows" then
    local chmod = run_async({ "chmod", "u+x", executable })
    if chmod.code ~= 0 then
      remove(staging)
      return false, command_error("Making SQL Tools Service executable", chmod)
    end
  end

  if vim.fn.isdirectory(target) == 1 then
    local moved, move_error = vim.uv.fs_rename(target, backup)
    if not moved then
      remove(staging)
      return false, "Could not preserve the existing SQL Tools Service install: " .. tostring(move_error)
    end
  end
  local installed, install_error = vim.uv.fs_rename(staging, target)
  if not installed then
    if vim.fn.isdirectory(backup) == 1 then
      vim.uv.fs_rename(backup, target)
    end
    remove(staging)
    return false, "Could not activate SQL Tools Service: " .. tostring(install_error)
  end
  remove(backup)
  utils.log_info("SQL Tools Service installed successfully")
  return true
end

return M
