local M = {}

local function optional_string(value)
  if type(value) == "string" and value ~= "" then
    return value
  end
end

local function normalize_identity(summary)
  if type(summary) ~= "table" then
    return nil
  end

  local normalized = vim.tbl_extend("force", {}, summary)
  normalized.userName = optional_string(summary.userName)
  normalized.serverName = optional_string(summary.serverName)
  normalized.databaseName = optional_string(summary.databaseName)
  return normalized
end

local function normalize_server_info(server)
  if type(server) ~= "table" then
    return nil
  end

  local normalized = vim.tbl_extend("force", {}, server)
  -- These optional fields are used in conditions and string concatenation
  -- by Connection Information.
  if server.isCloud == vim.NIL then
    normalized.isCloud = nil
  end
  if server.physicalMemoryInMB == vim.NIL then
    normalized.physicalMemoryInMB = nil
  end
  return normalized
end

function M.normalize_completion(result)
  if type(result) ~= "table" then
    return nil
  end

  local normalized = vim.tbl_extend("force", {}, result)
  normalized.connectionSummary = normalize_identity(result.connectionSummary)
  normalized.serverInfo = normalize_server_info(result.serverInfo)
  return normalized
end

function M.normalize_change(result)
  if type(result) ~= "table" then
    return nil
  end

  local normalized = vim.tbl_extend("force", {}, result)
  normalized.connection = normalize_identity(result.connection)
  return normalized
end

return M
