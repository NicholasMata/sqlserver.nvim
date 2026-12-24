local M = {}

local unsupported_key_types = {
  decimal = "The pinned SQL Tools Service cannot script decimal primary-key values",
  numeric = "The pinned SQL Tools Service cannot script numeric primary-key values",
  money = "The pinned SQL Tools Service cannot script money primary-key values",
  smallmoney = "The pinned SQL Tools Service cannot script smallmoney primary-key values",
  datetimeoffset = "SQL Tools Service can omit fractional seconds from datetimeoffset key values",
}

local comparisons = {
  ["="] = true,
  ["<>"] = true,
  ["!="] = true,
  ["<"] = true,
  [">"] = true,
  ["<="] = true,
  [">="] = true,
  ["!<"] = true,
  ["!>"] = true,
}

local function skip_comment(sql, start)
  local position, depth = start + 2, 1
  while depth > 0 do
    local boundary = sql:find("[*/]", position)
    if not boundary then
      return nil
    end
    local pair = sql:sub(boundary, boundary + 1)
    if pair == "/*" then
      depth, position = depth + 1, boundary + 2
    elseif pair == "*/" then
      depth, position = depth - 1, boundary + 2
    else
      position = boundary + 1
    end
  end
  return position
end

local function read_quoted(sql, start, delimiter)
  local chunks = {}
  local position = start + 1
  while true do
    local boundary = sql:find(delimiter, position, true)
    if not boundary then
      return nil
    end
    chunks[#chunks + 1] = sql:sub(position, boundary - 1)
    if sql:sub(boundary + 1, boundary + 1) ~= delimiter then
      return table.concat(chunks), boundary + 1
    end
    chunks[#chunks + 1] = delimiter
    position = boundary + 2
  end
end

local function tokenize(sql)
  local tokens = {}
  local position = 1
  local function add(kind, value, next_position)
    tokens[#tokens + 1] = { kind = kind, value = value }
    position = next_position
  end

  while position <= #sql do
    local char = sql:sub(position, position)
    local pair = sql:sub(position, position + 1)
    if char:match("%s") then
      position = position + 1
    elseif pair == "--" then
      position = sql:find("[\r\n]", position + 2) or #sql + 1
    elseif pair == "/*" then
      position = skip_comment(sql, position)
      if not position then
        return nil, "The query has an unterminated block comment"
      end
    elseif char == "[" or char == "'" or pair:upper() == "N'" then
      local start = pair:upper() == "N'" and position + 1 or position
      local value, next_position = read_quoted(sql, start, char == "[" and "]" or "'")
      if not next_position then
        return nil, "The query has an unterminated identifier or string"
      end
      add(char == "[" and "identifier" or "literal", value, next_position)
    elseif char:match("[a-zA-Z_]") then
      local word = sql:match("^[a-zA-Z_][a-zA-Z0-9_$#@]*", position)
      add("word", word, position + #word)
    elseif char:match("%d") or (char == "." and pair:match("^%.%d")) then
      local number = sql:match("^0[xX][0-9a-fA-F]+", position)
        or sql:match("^%d*%.?%d+[eE][+-]?%d+", position)
        or sql:match("^%d+%.?%d*", position)
        or sql:match("^%.%d+", position)
      add("number", number, position + #number)
    elseif #pair == 2 and comparisons[pair] then
      add("symbol", pair, position + 2)
    elseif char:match("[.,;()=<>+%-]") then
      add("symbol", char, position + 1)
    else
      return nil, "The query contains SQL syntax unsupported by Edit Data"
    end
  end
  return tokens
end

local reserved = {}
local keywords = [[
  ALL AND AS ASC BETWEEN BY CROSS DESC DISTINCT EXCEPT EXISTS FOR FROM FULL GO GROUP HAVING
  IN INNER INTERSECT INTO IS JOIN LEFT LIKE NOT NULL OFFSET ON OPTION OR ORDER OUTER RIGHT
  SELECT TOP UNION WHERE WITH
]]
for word in keywords:gmatch("%S+") do
  reserved[word] = true
end

---@class SqlServerEditTarget
---@field schema? string
---@field name string
---@field columns string[]

---Recognize the supported read-only query shape before it can be replayed by
---the service. A full T-SQL parser is unnecessary for this bounded grammar.
---@param sql string
---@return SqlServerEditTarget?, string?
function M.parse(sql)
  if type(sql) ~= "string" or sql:find("\0", 1, true) then
    return nil, "The executed SQL is unavailable or invalid"
  end
  local tokens, err = tokenize(sql)
  if not tokens then
    return nil, err
  end

  local cursor = 1
  local function take(kind, value)
    local token = tokens[cursor]
    if not token or token.kind ~= kind or (value and token.value:upper() ~= value) then
      return nil
    end
    cursor = cursor + 1
    return token.value
  end
  local function keyword(value)
    return take("word", value)
  end
  local function symbol(value)
    return take("symbol", value)
  end
  local function identifier()
    local token = tokens[cursor]
    if token and (token.kind == "identifier" or (token.kind == "word" and not reserved[token.value:upper()])) then
      cursor = cursor + 1
      if token.value ~= "" then
        return token.value
      end
    end
  end
  local function multipart()
    local parts = {}
    repeat
      local name = identifier()
      if not name then
        return nil
      end
      parts[#parts + 1] = name
    until #parts == 3 or not symbol(".")
    return parts
  end

  if not keyword("SELECT") then
    return nil, "Edit Data requires a single SELECT statement"
  end

  local projection = {}
  repeat
    local parts = multipart()
    if not parts then
      return nil, "Select named table columns without expressions, aliases, or wildcards"
    end
    projection[#projection + 1] = parts
  until not symbol(",")
  if not keyword("FROM") then
    return nil, "Select named table columns without expressions, aliases, or INTO"
  end
  local source = multipart()
  if not source or #source > 2 or source[#source]:sub(1, 1) == "#" then
    return nil, "Edit Data requires a base table in the current database"
  end
  local target = { schema = #source == 2 and source[1] or nil, name = source[#source], columns = {} }

  local function direct_column(parts)
    if not parts then
      return nil
    end
    -- Require exact spelling for qualifiers. SQL Server then resolves the
    -- column identifiers using the connected database's identifier collation.
    if #parts >= 2 and parts[#parts - 1] ~= target.name then
      return nil
    end
    if #parts == 3 and parts[1] ~= target.schema then
      return nil
    end
    return parts[#parts]
  end

  local seen = {}
  for _, parts in ipairs(projection) do
    local name = direct_column(parts)
    if not name or seen[name] then
      return nil, "Select distinct column names from the target table"
    end
    seen[name] = true
    target.columns[#target.columns + 1] = name
  end

  local function literal()
    if symbol("+") or symbol("-") then
      return take("number")
    end
    return take("literal") or take("number")
  end
  local function operand()
    return literal() or direct_column(multipart())
  end
  local function predicate()
    if not direct_column(multipart()) then
      return false
    end
    if keyword("IS") then
      keyword("NOT")
      return keyword("NULL")
    end
    local comparison = tokens[cursor]
    if comparison and comparison.kind == "symbol" and comparisons[comparison.value] then
      cursor = cursor + 1
      return operand()
    end
    keyword("NOT")
    if keyword("LIKE") then
      return literal()
    elseif keyword("BETWEEN") then
      return operand() and keyword("AND") and operand()
    elseif keyword("IN") and symbol("(") then
      repeat
        if not literal() then
          return false
        end
      until not symbol(",")
      return symbol(")")
    end
    return false
  end

  local function filter()
    local depth = 0
    repeat
      while true do
        if symbol("(") then
          depth = depth + 1
        elseif not keyword("NOT") then
          break
        end
      end
      if not predicate() then
        return false
      end
      while symbol(")") do
        depth = depth - 1
        if depth < 0 then
          return false
        end
      end
    until not (keyword("AND") or keyword("OR"))
    return depth == 0
  end

  if keyword("WHERE") and not filter() then
    return nil, "Edit Data supports WHERE filters with direct columns and literal values"
  end
  if keyword("ORDER") then
    if not keyword("BY") then
      return nil, "Edit Data requires ORDER BY columns from the target table"
    end
    repeat
      if not direct_column(multipart()) then
        return nil, "Edit Data requires ORDER BY columns from the target table"
      end
      if not keyword("ASC") then
        keyword("DESC")
      end
    until not symbol(",")
  end

  symbol(";")
  if tokens[cursor] then
    return nil, "Edit Data supports one table without aliases, joins, hints, or additional statements"
  end
  return target
end

---Permit changes to existing rows only when every declared key column is
---present exactly once in the service's fresh edit session.
---@param primary_key string[]
---@param edit_columns { name: string, type_name?: string }[]
---@return {insert: boolean, update: boolean, delete: boolean, primary_key: string[], reason?: string}
function M.capabilities(primary_key, edit_columns)
  local capabilities = { insert = true, update = false, delete = false, primary_key = vim.deepcopy(primary_key) }
  if #primary_key == 0 then
    capabilities.reason = "Updates and deletes require a declared primary key"
    return capabilities
  end

  local counts = {}
  local types = {}
  for _, column in ipairs(edit_columns) do
    counts[column.name] = (counts[column.name] or 0) + 1
    types[column.name] = column.type_name and column.type_name:lower()
  end
  for _, name in ipairs(primary_key) do
    if counts[name] ~= 1 then
      capabilities.reason = "Updates and deletes require every primary key column in the edit result"
      return capabilities
    end
    local reason = unsupported_key_types[types[name]]
    if reason then
      capabilities.reason = reason
      return capabilities
    end
  end
  capabilities.update = true
  capabilities.delete = true
  return capabilities
end

return M
