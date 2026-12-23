local result_cell = require("sqlserver.results.cell")
local result_html = require("sqlserver.results.html")

local T = MiniTest.new_set()

T["HTML result rendering should include only selected cells"] = function()
  local html = result_html.render_async({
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

  assert(html:find("Name &amp; note", 1, true))
  assert(html:find("&lt;Ada&gt;<br>Lovelace", 1, true))
  assert(html:find("Grace &quot;Amazing&quot;", 1, true))
  assert(not html:find("Ignored", 1, true) and not html:find("hidden", 1, true))
  assert(not html:find("style=", 1, true), "Clipboard HTML should leave presentation to the destination")
end

T["Whole-result HTML fetches only missing rows without changing the grid"] = function()
  local result = require("sqlserver.results.result_set").create({
    columns = { "ID", "Name & note" },
    rows = { { result_cell.create({ display_value = "1" }), result_cell.create({ display_value = "<Ada>" }) } },
    row_count = 1002,
    locator = { rowsStartIndex = 0, rowsCount = 1, resultSetIndex = 2, _sqlserver_query_id = 3 },
  })
  local offsets = {}
  local html, copied = result_html.render_async(result, nil, function(locator)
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
  assert(copied.rows == 1002 and copied.columns == 2)
  assert(html:find("<th>ID</th><th>Name &amp; note</th>", 1, true))
  assert(html:find("<td>1</td><td>&lt;Ada&gt;</td>", 1, true))
  assert(html:find("<td>1002</td><td>Grace</td>", 1, true))
  local ok, err = pcall(result_html.render_async, result, nil, function()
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
  local html = result_html.render_async(result)
  assert(html:find("<th>Document</th>", 1, true) and html:find("<tbody></tbody>", 1, true))
  result.column_metadata = { { aggregate_format = "json" } }
  result.truncated = true
  result.row_count = 3
  result.locator.rowsCount = 2
  local document, copied = result_html.render_async(result, nil, function(locator)
    assert(locator.rowsCount == 3)
    return { { { display_value = "[1,2,3]" } } }
  end)
  assert(copied.rows == 1 and document:find("<td>[1,2,3]</td>", 1, true))
end

return T
