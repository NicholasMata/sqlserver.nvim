local result_cell = require("sqlserver.results.cell")

local M = {}

function M.settings(client)
  return (((client.config or {}).settings or {}).mssql or {}).query or {}
end

function M.normalize(cell, column, settings, aggregate)
  column = column or {}
  local type_name = (column.type_name or ""):lower()
  local is_xml = column.is_xml or type_name == "xml"
  local is_binary = type_name == "image" or type_name:find("binary", 1, true)
  local limit = is_xml and (settings.maxXmlCharsToStore or 2097152) or (settings.maxCharsToStore or 65535)
  local display = type(cell.displayValue) == "string" and cell.displayValue or ""
  local length = is_binary and math.max(0, (#display - 2) / 2) or vim.str_utfindex(display, "utf-16")

  -- The pinned service does not flag cache-clipped cells. Even an exact fit
  -- at the storage boundary may be incomplete. FOR JSON/XML aggregates are
  -- an exception because the server emits chunks of up to 2033 UTF-16 units.
  local uncertain = (aggregate or column.is_long)
    and not cell.isNull
    and length >= limit
    and (not aggregate or limit <= 2033)
  return result_cell.create({
    completeness = uncertain and "possibly_truncated" or "complete",
    limit = uncertain and limit or nil,
    display_value = display,
    invariant_value = cell.invariantCultureDisplayValue ~= vim.NIL and cell.invariantCultureDisplayValue or nil,
    is_null = cell.isNull,
  })
end

return M
