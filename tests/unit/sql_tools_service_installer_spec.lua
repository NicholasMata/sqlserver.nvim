local downloader = require("sqlserver.adapters.sql_tools_service.installer")

local T = MiniTest.new_set()

T["The managed release resolves every supported native archive"] = function()
  local version = "6.0.20261214.1"
  assert(require("sqlserver.config.defaults").tools_version == version)
  for _, asset in ipairs({
    { "Linux", "x64", "linux-x64-net10.0.tar.gz" },
    { "Linux", "arm64", "linux-arm64-net10.0.tar.gz" },
    { "OSX", "x64", "osx-x64-net10.0.tar.gz" },
    { "OSX", "arm64", "osx-arm64-net10.0.tar.gz" },
    { "Windows", "x64", "win-x64-net10.0.zip" },
    { "Windows", "arm64", "win-arm64-net10.0.zip" },
    { "Windows", "x86", "win-x86-net10.0.zip" },
  }) do
    local release = downloader.get_release(nil, asset[1], asset[2])
    local filename = "Microsoft.SqlTools.ServiceLayer-" .. asset[3]
    assert(release.filename == filename)
    assert(
      release.url == "https://github.com/microsoft/sqltoolsservice/releases/download/" .. version .. "/" .. filename
    )
  end
end

T["SQL Tools Service releases should be explicit and validated"] = require("tests.helpers").async(function()
  local release = downloader.get_release("1.2.3", "Linux", "x64")
  assert(release.version == "1.2.3")
  assert(release.filename == "Microsoft.SqlTools.ServiceLayer-linux-x64-net10.0.tar.gz")
  assert(release.url == "https://github.com/microsoft/sqltoolsservice/releases/download/1.2.3/" .. release.filename)

  local ok, err = pcall(downloader.get_release, "bad/version", "Linux", "x64")
  assert(not ok and tostring(err):find("tools_version", 1, true))

  ok, err = pcall(downloader.get_release, "1.2.3", "Plan9", "x64")
  assert(not ok and tostring(err):find("operating system Plan9", 1, true))

  ok, err = pcall(downloader.get_release, "1.2.3", "Linux", "x86")
  assert(not ok and tostring(err):find("architecture x86 on Linux", 1, true))

  if jit.os == "Windows" then
    return
  end

  local test_dir = vim.fn.tempname()
  local function make_archive(name, executable_contents)
    local source_dir = vim.fs.joinpath(test_dir, name)
    local archive = vim.fs.joinpath(test_dir, name .. ".tar.gz")
    vim.fn.mkdir(source_dir, "p")
    vim.fn.writefile(executable_contents, vim.fs.joinpath(source_dir, "MicrosoftSqlToolsServiceLayer"))
    local packed = vim.system({ "tar", "-czf", archive, "-C", source_dir, "." }, { text = true }):wait()
    assert(packed.code == 0, packed.stderr)
    return archive
  end

  vim.fn.mkdir(test_dir, "p")
  local fresh_archive = make_archive("fresh", { "#!/bin/sh", "echo fresh" })
  local installed, install_error = downloader.download_tools_async({ url = "file://" .. fresh_archive }, test_dir)
  assert(installed, install_error)
  local executable = vim.fs.joinpath(test_dir, "sqltools", "MicrosoftSqlToolsServiceLayer")
  assert(vim.fn.executable(executable) == 1, "A fresh managed install should be executable")
  assert(vim.fn.readfile(executable)[2] == "echo fresh")

  local upgrade_archive = make_archive("upgrade", { "#!/bin/sh", "echo upgraded" })
  installed, install_error = downloader.download_tools_async({ url = "file://" .. upgrade_archive }, test_dir)
  assert(installed, install_error)
  assert(vim.fn.readfile(executable)[2] == "echo upgraded", "An upgrade should replace the managed install")
  assert(#vim.fn.glob(vim.fs.joinpath(test_dir, "sqltools.previous-*"), false, true) == 0)

  local source_dir = vim.fs.joinpath(test_dir, "archive")
  local target_dir = vim.fs.joinpath(test_dir, "sqltools")
  local archive = vim.fs.joinpath(test_dir, "invalid.tar.gz")
  vim.fn.mkdir(source_dir, "p")
  vim.fn.mkdir(target_dir, "p")
  vim.fn.writefile({ "working" }, vim.fs.joinpath(target_dir, "existing-install"))
  vim.fn.writefile({ "not the service" }, vim.fs.joinpath(source_dir, "unexpected-file"))

  local packed = vim.system({ "tar", "-czf", archive, "-C", source_dir, "." }, { text = true }):wait()
  assert(packed.code == 0, packed.stderr)

  installed, install_error = downloader.download_tools_async({ url = "file://" .. archive }, test_dir)
  assert(not installed)
  assert(install_error:find("expected executable", 1, true))
  assert(vim.fn.filereadable(vim.fs.joinpath(target_dir, "existing-install")) == 1)
  assert(#vim.fn.glob(vim.fs.joinpath(test_dir, "sqltools.installing-*"), false, true) == 0)

  vim.fn.delete(test_dir, "rf")
end)

return T
