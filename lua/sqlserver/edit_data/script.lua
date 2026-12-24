local M = {}
local sql_null = {}
local decimal_types = { decimal = true, numeric = true, money = true, smallmoney = true }

local function quoted(sql, index, delimiter)
  local parts = {}
  while true do
    local closing = sql:find(delimiter, index, true)
    if not closing then
      return
    end
    parts[#parts + 1] = sql:sub(index, closing - 1)
    if sql:sub(closing + 1, closing + 1) ~= delimiter then
      return table.concat(parts), closing + 1
    end
    parts[#parts + 1] = delimiter
    index = closing + 2
  end
end

-- Recognize the pinned service's DML. Keep the original SQL verbatim for review.
local function tokenize(sql)
  local tokens = {}
  local index = 1
  while index <= #sql do
    local char = sql:sub(index, index)
    local next_char = sql:sub(index + 1, index + 1)
    if char:match("%s") then
      index = index + 1
    elseif char == "[" or char == "'" or (char:upper() == "N" and next_char == "'") then
      local identifier = char == "["
      local value, finish = quoted(sql, index + (char:upper() == "N" and 2 or 1), identifier and "]" or "'")
      if not finish then
        return
      end
      tokens[#tokens + 1] = { kind = identifier and "identifier" or "literal", value = value }
      index = finish
    else
      local hex = sql:match("^0[xX]%x*", index)
      local value = hex or sql:match("^[+-]?%d*%.?%d+[eE][+-]?%d+", index) or sql:match("^[+-]?%d*%.?%d+", index)
      local kind = hex and "literal" or "numeric"
      if not value then
        value = sql:match("^[%a]+", index) or sql:match("^[().,=;]", index)
        kind = value
      end
      if not value then
        return
      end
      tokens[#tokens + 1] = { kind = kind:upper(), value = value, start = index }
      index = index + #value
    end
  end
  return tokens
end

local function parse(sql, target, database, primary_key)
  local tokens = tokenize(sql)
  if not tokens then
    return
  end
  local index = 1
  local function take(kind)
    local token = tokens[index]
    if token and token.kind:lower() == kind then
      index = index + 1
      return token.value
    end
  end
  local function scalar()
    if not take("cast") then
      return take("literal") or take("numeric")
    end
    local number = take("(") and take("numeric")
    local type_token = number and take("as") and tokens[index]
    local type_name = type_token and type_token.kind:lower()
    if not decimal_types[type_name] then
      return
    end
    take(type_name)
    if take("(") and not (take("numeric") and take(",") and take("numeric") and take(")")) then
      return
    end
    return take(")") and number
  end
  local function literal()
    return (take("null") and sql_null) or scalar()
  end
  local function list(item)
    local value = item()
    if not value then
      return
    end
    local values = { value }
    while take(",") do
      value = item()
      if not value then
        return
      end
      values[#values + 1] = value
    end
    return values
  end
  local function identifier()
    return take("identifier")
  end

  local kind
  if take("update") then
    kind = "updated"
  elseif take("delete") and take("from") then
    kind = "deleted"
  elseif take("insert") and take("into") then
    kind = "inserted"
  else
    return
  end
  local schema = identifier()
  if not take(".") then
    return
  end
  local name = identifier()
  if take(".") then
    if schema ~= database then
      return
    end
    schema, name = name, identifier()
  end
  if schema ~= target.schema or name ~= target.name then
    return
  end

  local null_columns = {}
  local predicate_start
  if kind == "inserted" then
    if take("default") then
      if not take("values") then
        return
      end
    else
      local columns = take("(") and list(identifier)
      local values = columns and take(")") and take("values") and take("(") and list(literal)
      if not values or #values ~= #columns or not take(")") then
        return
      end
      for index, value in ipairs(values) do
        if value == sql_null then
          null_columns[#null_columns + 1] = columns[index]
        end
      end
    end
  else
    if take("with") and not (take("(") and take("snapshot") and take(")")) then
      return
    end
    if
      kind == "updated"
      and not (
        take("set")
        and list(function()
          local column = identifier()
          local value = column and take("=") and literal()
          if value == sql_null then
            null_columns[#null_columns + 1] = column
          end
          return value
        end)
      )
    then
      return
    end
    if #primary_key == 0 or not take("where") then
      return
    end
    -- Keep only the validated predicate, including the service's exact literals.
    -- A text value may itself contain the words WHERE or AND.
    predicate_start = tokens[index - 1].start + #"where"
    local remaining = {}
    for _, name in ipairs(primary_key) do
      remaining[name] = true
    end
    repeat
      if not take("(") then
        return
      end
      local column
      if take("convert") then
        if not (take("(") and take("varbinary") and take("(") and take("max") and take(")") and take(",")) then
          return
        end
        column = identifier()
        if not take(")") then
          return
        end
      else
        column = identifier()
      end
      if not (remaining[column] and take("=") and scalar() and take(")")) then
        return
      end
      remaining[column] = nil
    until not take("and")
    if next(remaining) then
      return
    end
  end
  take(";")
  if not tokens[index] then
    return kind, null_columns, predicate_start and sql:sub(predicate_start):gsub(";%s*$", "")
  end
end

function M.validate(statements, target, database, pending, expected_nulls)
  local expected = {}
  for _, kind in pairs(pending) do
    expected[kind] = (expected[kind] or 0) + 1
  end
  local observed_nulls, predicates = {}, {}
  for _, sql in ipairs(statements) do
    local kind, null_columns, predicate
    if type(sql) == "string" then
      kind, null_columns, predicate = parse(sql, target, database, target.primary_key)
    end
    if not kind or not expected[kind] then
      return nil, "The generated SQL does not match the target table, verified primary key, and pending edits"
    end
    if predicate then
      predicates[#predicates + 1] = predicate
    end
    expected[kind] = expected[kind] - 1
    if expected[kind] == 0 then
      expected[kind] = nil
    end
    for _, column in ipairs(null_columns) do
      local nulls = observed_nulls[kind] or {}
      nulls[column] = (nulls[column] or 0) + 1
      observed_nulls[kind] = nulls
    end
  end
  if next(expected) then
    return nil, "SQL Tools Service did not generate SQL for every pending edit"
  end
  if not vim.deep_equal(observed_nulls, expected_nulls or {}) then
    return nil, "SQL Tools Service did not preserve SQL NULL values in the generated script"
  end
  local reviewed = table.concat(
    vim.tbl_map(function(sql)
      return sql:match(";%s*$") and sql or (sql .. ";")
    end, statements),
    "\n\n"
  )
  return reviewed, nil, predicates
end

return M
