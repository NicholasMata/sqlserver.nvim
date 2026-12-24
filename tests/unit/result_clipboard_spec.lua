local result_cell = require("sqlserver.results.cell")
local result_clipboard = require("sqlserver.results.clipboard")

local T = MiniTest.new_set()

T["HTML and TSV rendering should include only selected cells"] = function()
  local copied = result_clipboard.render_async({
    columns = { "ID", "Name & note", "Ignored" },
    rows = {
      {
        result_cell.create({ display_value = "1" }),
        result_cell.create({ display_value = "<Ada>\nLovelace" }),
        result_cell.create({ display_value = "hidden" }),
      },
      {
        result_cell.create({ display_value = "2" }),
        result_cell.create({ display_value = 'Grace "Amazing"' }),
        result_cell.create({ display_value = "hidden" }),
      },
    },
  }, {
    row_start = 0,
    row_end = 1,
    column_start = 1,
    column_end = 1,
  })

  assert(copied.tsv == 'Name & note\n"<Ada>\nLovelace"\n"Grace ""Amazing"""')
  assert(copied.html:find("Name &amp; note", 1, true))
  assert(copied.html:find("&lt;Ada&gt;<br>Lovelace", 1, true))
  assert(copied.html:find("Grace &quot;Amazing&quot;", 1, true))
  assert(not copied.html:find("Ignored", 1, true) and not copied.html:find("hidden", 1, true))
  assert(not copied.html:find("style=", 1, true), "Clipboard HTML should leave presentation to the destination")
end

T["Whole-result copying fetches only missing rows without changing the grid"] = function()
  local result = require("sqlserver.results.result_set").create({
    columns = { "ID", "Name & note" },
    rows = { { result_cell.create({ display_value = "1" }), result_cell.create({ display_value = "<Ada>" }) } },
    row_count = 1002,
    locator = { rowsStartIndex = 0, rowsCount = 1, resultSetIndex = 2, _sqlserver_query_id = 3 },
  })
  local offsets = {}
  local copied = result_clipboard.render_async(result, nil, function(locator)
    assert(locator.resultSetIndex == 2 and locator._sqlserver_query_id == 3)
    table.insert(offsets, locator.rowsStartIndex)
    local rows = {}
    for i = 1, locator.rowsCount do
      rows[i] = { { display_value = tostring(locator.rowsStartIndex + i) }, { display_value = "Grace" } }
    end
    return rows
  end)
  assert(vim.deep_equal(offsets, { 1, 1001 }))
  assert(#result.rows == 1 and result.locator.rowsStartIndex == 0 and result.locator.rowsCount == 1)
  assert(copied.tsv:find("ID\tName & note\n1\t<Ada>\n2\tGrace", 1, true))
  assert(copied.tsv:sub(-10) == "1002\tGrace")
  assert(copied.rows == 1002 and copied.columns == 2)
  assert(copied.html:find("<th>ID</th><th>Name &amp; note</th>", 1, true))
  assert(copied.html:find("<td>1</td><td>&lt;Ada&gt;</td>", 1, true))
  assert(copied.html:find("<td>1002</td><td>Grace</td>", 1, true))
  local ok, err = pcall(result_clipboard.render_async, result, nil, function()
    return {}
  end)
  assert(not ok and err:find("Could not retrieve all", 1, true))
end

T["Empty results copy headers and combined documents copy one logical row"] = function()
  local result = require("sqlserver.results.result_set").create({
    columns = { "Document" },
    rows = {},
    row_count = 0,
    locator = {},
  })
  local copied = result_clipboard.render_async(result)
  assert(copied.html:find("<th>Document</th>", 1, true) and copied.html:find("<tbody></tbody>", 1, true))
  assert(copied.tsv == "Document")
  result.column_metadata = { { aggregate_format = "json" } }
  result.truncated = true
  result.row_count = 3
  result.locator.rowsCount = 2
  local copied = result_clipboard.render_async(result, nil, function(locator)
    assert(locator.rowsCount == 3)
    return { { { display_value = "[1,2,3]" } } }
  end)
  assert(copied.tsv == "Document\n[1,2,3]")
  assert(copied.rows == 1 and copied.html:find("<td>[1,2,3]</td>", 1, true))
end

T["TSV quotes tabs, line breaks and quotes while preserving empty fields"] = function()
  local copied = result_clipboard.render_async({
    columns = { "A\tB", "C", "D" },
    rows = { { { display_value = 'a"b\r\nc' }, { display_value = "😀\t&" }, { display_value = "" } } },
  }, { row_start = 0, row_end = 0, column_start = 0, column_end = 2 })
  assert(copied.tsv == '"A\tB"\tC\tD\n"a""b\r\nc"\t"😀\t&"\t')
  assert(copied.html:find("a&quot;b<br>c", 1, true))
end

T["Execution copy keeps different headers, empty sets and paged rows in order"] = function()
  local create = require("sqlserver.results.result_set").create
  local empty = create({ columns = { "A & B" }, rows = {}, row_count = 0, locator = {} })
  local paged = create({
    columns = { "ID", "Note" },
    rows = { { { display_value = "1" }, { display_value = "<one>" } } },
    row_count = 2,
    locator = { batchIndex = 1, resultSetIndex = 0, rowsCount = 1 },
  })
  local copied = result_clipboard.render_execution_async({ empty, paged }, function(locator)
    assert(locator.batchIndex == 1 and locator.resultSetIndex == 0 and locator.rowsStartIndex == 1)
    return { { { display_value = "2" }, { display_value = "two\nlines" } } }
  end)
  assert(copied.rows == 2 and copied.result_sets == 2)
  assert(copied.tsv == 'Result Set 1\nA & B\n\nResult Set 2\nID\tNote\n1\t<one>\n2\t"two\nlines"')
  assert(copied.html:find("<h3>Result Set 1</h3><table><thead><tr><th>A &amp; B</th>", 1, true))
  assert(copied.html:find("</table><h3>Result Set 2</h3><table><thead><tr><th>ID</th><th>Note</th>", 1, true))
  assert(copied.html:find("<td>two<br>lines</td>", 1, true))
end

return T
