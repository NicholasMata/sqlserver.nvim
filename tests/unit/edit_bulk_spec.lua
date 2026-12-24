local bulk = require("sqlserver.edit_data.bulk")
local T = MiniTest.new_set()
local eq = MiniTest.expect.equality

local function snapshot()
  local function row(id)
    return {
      id = id,
      state = "clean",
      cells = {
        { display_value = tostring(id) },
        { display_value = "1,50", invariant_value = "1.50" },
        { display_value = "NULL", is_null = true },
        { display_value = "Generated" },
      },
    }
  end
  return {
    columns = {
      { id = 0, name = "ID", is_editable = true },
      { id = 1, name = "Cost", is_editable = true, is_nullable = false },
      { id = 2, name = "Label", is_editable = true, is_nullable = true },
      { id = 3, name = "Computed", is_editable = false },
    },
    capabilities = { insert = true, update = true, delete = true, primary_key = { "ID" } },
    rows = { row(31), row(86) },
    row_count = 2,
  }
end

local selected = { row_start = 0, row_end = 1, column_start = 1, column_end = 2 }

local function rejected(ops, err)
  eq(ops, nil)
  assert(type(err) == "string" and #err > 0)
end

T["Duplicate uses complete non-key values, preserving invariant text and SQL NULL"] = function()
  local data = snapshot()
  local before = vim.deepcopy(data)
  eq(bulk.duplicate(data, 1), {
    { action = "insert", values = { { column_id = 1, value = "1.50" }, { column_id = 2 } } },
  })
  eq(data, before)
  data.rows[1].cells[2].completeness = "possibly_truncated"
  data.rows[1].cells[3].is_null = false
  eq(bulk.duplicate(data, 1), { { action = "insert", values = { { column_id = 2, value = "NULL" } } } })
  data.capabilities.primary_key = { "ID", "Label" }
  rejected(bulk.duplicate(data, 1))
  data.rows[2].state = "deleted"
  rejected(bulk.duplicate(data, 2))
  data.capabilities.insert = false
  rejected(bulk.duplicate(data, 1))
end

T["Visual fill and delete target stable row identifiers and zero-based column ids"] = function()
  local data = snapshot()
  eq(bulk.fill(data, selected, "42"), {
    { action = "update", row_id = 31, column_id = 1, value = "42" },
    { action = "update", row_id = 31, column_id = 2, value = "42" },
    { action = "update", row_id = 86, column_id = 1, value = "42" },
    { action = "update", row_id = 86, column_id = 2, value = "42" },
  })
  eq(bulk.delete(data, selected), { { action = "delete", row_id = 31 }, { action = "delete", row_id = 86 } })
  rejected(bulk.fill(data, selected, nil))
  eq(
    bulk.fill(data, { row_start = 1, row_end = 1, column_start = 2, column_end = 2 }, nil),
    { { action = "update", row_id = 86, column_id = 2 } }
  )
  data.rows[2].state = "updated"
  rejected(bulk.delete(data, selected))
  data.rows[2].state = "deleted"
  rejected(bulk.fill(data, selected, "0"))
  rejected(bulk.delete(data, { row_start = 1, row_end = 5, column_start = 1, column_end = 2 }))
end

T["Paste preserves quoted tabs, escaped quotes, multiline text, blanks and literal NULL"] = function()
  eq(bulk.parse('1\t"Grüße\t""world""\n😀"\r\n2\t\r\n'), { { "1", 'Grüße\t"world"\n😀' }, { "2", "" } })
  eq(bulk.parse("\ta\r\tb\r"), { { "", "a" }, { "", "b" } })
  eq(bulk.parse('""\t'), { { "", "" } })
  eq(bulk.paste(snapshot(), 2, 2, "3\tNULL\r\n4\t\r\n"), {
    { action = "update", row_id = 86, column_id = 1, value = "3" },
    { action = "update", row_id = 86, column_id = 2, value = "NULL" },
    { action = "insert", values = { { column_id = 1, value = "4" }, { column_id = 2, value = "" } } },
  })
end

T["Paste rejects malformed fields, ragged rows and out-of-range rectangles"] = function()
  for _, text in ipairs({ "", '"open', '"a"b', "a\tb\nc", "a\nb\tc" }) do
    rejected(bulk.parse(text))
  end
  local data = snapshot()
  rejected(bulk.paste(data, 1, 4, "X\tY"))
  rejected(bulk.paste(data, 0, 1, "X"))
  rejected(bulk.paste(data, 4, 1, "X"))
  data.capabilities.insert = false
  rejected(bulk.paste(data, 2, 2, "1\n2"))
  data.capabilities.insert = true
  data.row_count = 3
  rejected(bulk.paste(data, 2, 2, "1\n2"))
  data.rows[3] = { id = 93, state = "inserted", cells = vim.deepcopy(data.rows[1].cells) }
  rejected(bulk.paste(data, 3, 2, "1\n2"))
end

T["Bulk edits reject unsafe targets before staging any values"] = function()
  local data = snapshot()
  data.columns[1].is_editable = false
  rejected(bulk.paste(data, 1, 1, "123"))
  rejected(bulk.paste(data, 1, 3, "A\tB"))
  data.rows[2].cells[2].completeness = "unavailable"
  rejected(bulk.paste(data, 1, 2, "1\n2"))
  rejected(bulk.fill(data, selected, "1"))
  data.rows[2].cells[1].completeness = "possibly_truncated"
  rejected(bulk.delete(data, selected))
  rejected(bulk.paste(data, 1, 3, "A\nB"))
  data.capabilities.update = false
  rejected(bulk.paste(data, 1, 2, "12"))
  data.rows[1].state = "inserted"
  eq(bulk.paste(data, 1, 2, "12"), { { action = "update", row_id = 31, column_id = 1, value = "12" } })
end

return T
