local object_actions = require("sqlserver.objects.actions")

local M = {}

---Resolve the original name under the edit connection's database and login.
---A catalog lookup for an unqualified name follows SQL Server name resolution
---instead of choosing an arbitrary matching schema or assuming dbo.
---@param target SqlServerEditTarget
---@return string
function M.query(target)
  local name_literal = object_actions.qualified_name(target):gsub("'", "''")
  return ([[
SELECT s.name, t.name, c.name, ic.key_ordinal,
       DATALENGTH(s.name) / 2, DATALENGTH(t.name) / 2, DATALENGTH(c.name) / 2
FROM sys.tables AS t
JOIN sys.schemas AS s ON s.schema_id = t.schema_id
LEFT JOIN sys.indexes AS i
  ON i.object_id = t.object_id AND i.is_primary_key = 1 AND i.is_disabled = 0
LEFT JOIN sys.index_columns AS ic
  ON ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.key_ordinal > 0
LEFT JOIN sys.columns AS c
  ON c.object_id = ic.object_id AND c.column_id = ic.column_id
WHERE t.object_id = OBJECT_ID(N'%s', N'U') AND t.is_ms_shipped = 0
ORDER BY ic.key_ordinal;
]]):format(name_literal)
end

local function value(cell)
  if type(cell) == "table" and not cell.isNull and not cell.is_null then
    local text = cell.invariantCultureDisplayValue or cell.invariant_value
    if type(text) ~= "string" then
      text = cell.displayValue or cell.display_value
    end
    if type(text) == "string" then
      return text
    end
  end
end

local function is_null(cell)
  return type(cell) == "table" and (cell.isNull == true or cell.is_null == true)
end

local function identifier(cell, length_cell)
  local name = value(cell)
  if name and name ~= "" and vim.str_utfindex(name, "utf-16") == tonumber(value(length_cell)) then
    return name
  end
end

---Normalize a complete catalog result. Check lengths so user-configured
---service storage limits cannot turn a clipped name into a trusted key.
---@param rows table[]
---@return {schema: string, name: string, primary_key: string[]}?, string?
function M.from_rows(rows)
  if type(rows) ~= "table" or #rows == 0 then
    return nil, "The query target could not be verified as a user table in the source database"
  end
  local resolved
  local seen = {}
  local malformed = "SQL Tools Service did not return complete and consistent Edit Data table metadata"
  for index, row in ipairs(rows) do
    if type(row) ~= "table" or #row ~= 7 then
      return nil, malformed
    end
    local schema = identifier(row[1], row[5])
    local name = identifier(row[2], row[6])
    if not schema or not name or (resolved and (resolved.schema ~= schema or resolved.name ~= name)) then
      return nil, malformed
    end
    resolved = resolved or { schema = schema, name = name, primary_key = {} }
    if #rows == 1 and is_null(row[3]) and is_null(row[4]) and is_null(row[7]) then
      return resolved
    end
    local key = identifier(row[3], row[7])
    if not key or seen[key] or tonumber(value(row[4])) ~= index then
      return nil, malformed
    end
    seen[key] = true
    resolved.primary_key[index] = key
  end
  return resolved
end

return M
