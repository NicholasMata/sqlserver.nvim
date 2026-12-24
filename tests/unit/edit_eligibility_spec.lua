local eligibility = require("sqlserver.edit_data.eligibility")
local metadata = require("sqlserver.adapters.sql_tools_service.edit_metadata")

local T = MiniTest.new_set()
local eq = MiniTest.expect.equality

T["A simple single-table SELECT resolves without base-table metadata"] = function()
  eq(assert(eligibility.parse("SELECT ID, Name, Age FROM dbo.Person WHERE ID = 1;")), {
    schema = "dbo",
    name = "Person",
    columns = { "ID", "Name", "Age" },
  })
  eq(assert(eligibility.parse("select Person.ID from Person")), { name = "Person", columns = { "ID" } })
end

T["Direct projections accept bracket escapes, comments, and literal filters"] = function()
  local sql = [=[
/* Outer /* nested SELECT INTO */ comment */
SELECT [føø].[x]]y].[User ID], [Name]
FROM [føø].[x]]y] -- ; GO SELECT 1
WHERE ([Name] = N'D''Angelo; SELECT 2'
    OR [User ID] IN (-1, +2, 3.5, .4, 5e-6))
  AND NOT ([User ID] BETWEEN 0x1 AND 8 OR [Name] IS NULL)
ORDER BY [User ID] DESC, [Name] ASC;
]=]
  eq(assert(eligibility.parse(sql)), {
    schema = "føø",
    name = "x]y",
    columns = { "User ID", "Name" },
  })
end

T["Unsupported and side-effecting query shapes return reasons"] = function()
  for _, sql in ipairs({
    "",
    "SELECT * FROM dbo.Person",
    "SELECT DISTINCT Age FROM dbo.Person",
    "SELECT TOP(1) Age FROM dbo.Person",
    "SELECT Age + 1 FROM dbo.Person",
    "SELECT Age AS A FROM dbo.Person",
    "SELECT ID, ID FROM dbo.Person",
    "SELECT ID INTO dbo.Other FROM dbo.Person",
    "SELECT ID IN/**/TO dbo.Other FROM dbo.Person",
    "SELECT ID FROM dbo.Person p",
    "SELECT ID FROM dbo.Person JOIN dbo.Age ON Person.ID = Age.ID",
    "SELECT ID FROM dbo.Person, dbo.Other",
    "SELECT ID FROM dbo.Person WITH (UPDLOCK)",
    "SELECT ID FROM dbo.Person OPTION (RECOMPILE)",
    "SELECT ID FROM dbo.Person ORDER BY ID OFFSET 2 ROWS",
    "SELECT ID FROM dbo.Person WHERE ID IN (SELECT ID FROM dbo.Other)",
    "SELECT ID FROM dbo.Person WHERE NAME = db.fn()",
    "SELECT ID FROM dbo.Person WHERE ID = 1 AND",
    "SELECT ID FROM dbo.Person WHERE (ID = 1",
    "SELECT ID FROM dbo.Person WHERE ID = 1)",
    "SELECT ID FROM dbo.Person WHERE ID = 1; DELETE FROM dbo.Person",
    "SELECT ID FROM dbo.Person; -- End\nSELECT ID FROM dbo.Other",
    "SELECT ID FROM dbo.Person\nGO 2",
    "SELECT ID FROM dbo.Person UNION SELECT ID FROM dbo.Other",
    "SELECT ID FROM OtherDb.dbo.Person",
    "SELECT ID FROM [#Temp]",
    "SELECT x.ID FROM dbo.Person",
    'SELECT "ID" FROM dbo.Person',
    "SELECT ID FROM dbo.Person /* unterminated",
    "SELECT ID FROM dbo.Person WHERE Name = N'unterminated",
    "WITH p AS (SELECT ID FROM dbo.Person) SELECT ID FROM p",
  }) do
    local target, reason = eligibility.parse(sql)
    assert(not target and type(reason) == "string" and reason ~= "", "Expected rejection for " .. sql)
  end
end

T["Catalog SQL brackets identifiers and doubles quotes in its Unicode literal"] = function()
  local target = assert(eligibility.parse("SELECT ID FROM [test's].[Pe]] ]]]"))
  local sql = metadata.query(target)
  assert(sql:find("OBJECT_ID(N'[test''s].[Pe]] ]]]', N'U')", 1, true))
  assert(sql:find("i.is_primary_key = 1 AND i.is_disabled = 0", 1, true))
  assert(metadata.query({ name = "Person" }):find("OBJECT_ID(N'[Person]', N'U')", 1, true))
end

local function cell(value)
  return { isNull = value == nil, displayValue = value and tostring(value) or "" }
end

local function key_row(schema, name, key, ordinal)
  local function units(value)
    return value and vim.str_utfindex(value, "utf-16")
  end
  return {
    cell(schema),
    cell(name),
    cell(key),
    cell(ordinal),
    cell(units(schema)),
    cell(units(name)),
    cell(units(key)),
  }
end

T["Catalog rows establish canonical names, declared keys, and verified absence of a key"] = function()
  eq(assert(metadata.from_rows({ key_row("føø", "Person", "😀 ID", 1), key_row("føø", "Person", "Part", 2) })), {
    schema = "føø",
    name = "Person",
    primary_key = { "😀 ID", "Part" },
  })
  eq(assert(metadata.from_rows({ key_row("dbo", "Person") })), {
    schema = "dbo",
    name = "Person",
    primary_key = {},
  })
end

T["Incomplete or inconsistent catalog rows cannot verify identity"] = function()
  local clipped = key_row("dbo", "Person", "I", 1)
  clipped[7] = cell(2)
  for _, rows in ipairs({
    {},
    { clipped },
    { key_row("dbo", "Person", "ID", 2) },
    { key_row("dbo", "Person", "ID", 1), key_row("dbo", "Other", "Part", 2) },
    { key_row("dbo", "Person", "ID", 1), key_row("dbo", "Person", "ID", 2) },
  }) do
    local resolved, reason = metadata.from_rows(rows)
    assert(not resolved and reason, "Unexpected verified metadata: " .. vim.inspect(rows))
  end
end

T["Existing rows require all declared key columns exactly once in edit results"] = function()
  local columns = { { name = "Name" }, { name = "ID" }, { name = "Part" } }
  eq(eligibility.capabilities({ "ID", "Part" }, columns), {
    insert = true,
    update = true,
    delete = true,
    primary_key = { "ID", "Part" },
  })

  for _, test in ipairs({
    { {}, columns },
    { { "ID", "Part" }, { columns[1], columns[2] } },
    { { "ID", "Part" }, { columns[2], columns[2], columns[3] } },
    { { "id" }, columns },
  }) do
    local capabilities = eligibility.capabilities(unpack(test))
    assert(capabilities.insert and not capabilities.update and not capabilities.delete and capabilities.reason)
  end
end

return T
