-- Plan the full selection before asking SQL Tools Service to stage any edits.
local M = {}

local function complete(cell)
  return cell and (not cell.completeness or cell.completeness == "complete")
end

local function key_columns(snapshot)
  local keys = {}
  for _, name in ipairs(snapshot.capabilities.primary_key or {}) do
    keys[name] = true
  end
  return keys
end

local function check_row(snapshot, row, keys, action)
  if row.state == "inserted" and action == "update" then
    return
  end
  if not snapshot.capabilities[action] then
    return snapshot.capabilities.reason or "This result does not support that operation"
  end
  if row.state == "deleted" or (action == "delete" and row.state ~= "clean") then
    return "Revert pending changes before deleting or editing these rows"
  end
  for index, column in ipairs(snapshot.columns) do
    if keys[column.name] and (not complete(row.cells[index]) or row.cells[index].is_null) then
      return "The selection contains an incomplete primary key"
    end
  end
end

function M.duplicate(snapshot, row_index)
  local row = snapshot.rows[row_index]
  if not snapshot.capabilities.insert then
    return nil, "This result cannot insert rows"
  end
  if not row or row.state == "deleted" then
    return nil, "Choose a row that is not marked for deletion"
  end
  local keys = key_columns(snapshot)
  local values = {}
  for index, column in ipairs(snapshot.columns) do
    local cell = row.cells[index]
    if column.is_editable and not keys[column.name] and complete(cell) then
      local value
      if not cell.is_null then
        value = cell.invariant_value or cell.display_value
      elseif not column.is_nullable then
        return nil, "Cannot duplicate SQL NULL into " .. column.name
      end
      values[#values + 1] = { column_id = column.id, value = value }
    end
  end
  if #values == 0 then
    return nil, "No complete editable values to duplicate"
  end
  return { { action = "insert", values = values } }
end

local function valid_range(first, last, count)
  return type(first) == "number"
    and type(last) == "number"
    and first % 1 == 0
    and last % 1 == 0
    and first >= 0
    and first <= last
    and last < count
end

local function valid_selection(snapshot, selection)
  return selection
    and valid_range(selection.row_start, selection.row_end, #snapshot.rows)
    and valid_range(selection.column_start, selection.column_end, #snapshot.columns)
end

function M.delete(snapshot, selection)
  if not valid_selection(snapshot, selection) then
    return nil, "Select only result rows"
  end
  local ops, keys = {}, key_columns(snapshot)
  for i = selection.row_start + 1, selection.row_end + 1 do
    local row = snapshot.rows[i]
    local reason = check_row(snapshot, row, keys, "delete")
    if reason then
      return nil, reason
    end
    ops[#ops + 1] = { action = "delete", row_id = row.id }
  end
  return ops
end

-- Quoted spreadsheet fields can span rows and encode a quote as two quotes.
-- Only separators outside a quoted field determine the rectangle.
function M.parse(text)
  if type(text) ~= "string" or text == "" then
    return nil, "No spreadsheet data to paste"
  end
  local rows, fields, pos = {}, {}, 1
  while true do
    local value
    if text:sub(pos, pos) == '"' then
      local start = pos + 1
      local closing = text:find('"', start, true)
      while closing and text:sub(closing + 1, closing + 1) == '"' do
        closing = text:find('"', closing + 2, true)
      end
      if not closing or text:sub(closing + 1, closing + 1):find("[^\t\r\n]") then
        return nil, "Invalid quoted spreadsheet field"
      end
      value = text:sub(start, closing - 1):gsub('""', '"')
      pos = closing + 1
    else
      local stop = text:find("[\t\r\n]", pos) or #text + 1
      value = text:sub(pos, stop - 1)
      pos = stop
    end
    fields[#fields + 1] = value
    if text:sub(pos, pos) == "\t" then
      pos = pos + 1
    else
      if rows[1] and #fields ~= #rows[1] then
        return nil, "Spreadsheet rows must contain the same number of columns"
      end
      rows[#rows + 1] = fields
      fields = {}
      pos = pos + (text:sub(pos, pos + 1) == "\r\n" and 2 or 1)
      if pos > #text then
        return rows
      end
    end
  end
end

local function rectangle(snapshot, top, left, height, width, value_at)
  local ops, keys = {}, key_columns(snapshot)
  for i = 1, height do
    local row = snapshot.rows[top + i - 1]
    local insert
    if row then
      local reason = check_row(snapshot, row, keys, "update")
      if reason then
        return nil, reason
      end
    else
      insert = { action = "insert", values = {} }
      ops[#ops + 1] = insert
    end
    for j = 1, width do
      local index = left + j - 1
      local column = snapshot.columns[index]
      if not column.is_editable then
        return nil, column.name .. " is read-only"
      end
      if row and not complete(row.cells[index]) then
        return nil, "The selection contains an incomplete value in " .. column.name
      end
      local value = value_at(i, j)
      if value == nil and not column.is_nullable then
        return nil, column.name .. " does not allow SQL NULL"
      end
      if insert then
        insert.values[j] = { column_id = column.id, value = value }
      else
        ops[#ops + 1] = { action = "update", row_id = row.id, column_id = column.id, value = value }
      end
    end
  end
  return ops
end

function M.fill(snapshot, selection, value)
  if not valid_selection(snapshot, selection) then
    return nil, "Select only result cells"
  end
  if value ~= nil and type(value) ~= "string" then
    return nil, "Supply text or SQL NULL for the selection"
  end
  local height = selection.row_end - selection.row_start + 1
  local width = selection.column_end - selection.column_start + 1
  return rectangle(snapshot, selection.row_start + 1, selection.column_start + 1, height, width, function()
    return value
  end)
end

function M.paste(snapshot, row_index, column_index, text)
  local rows, err = M.parse(text)
  if not rows then
    return nil, err
  end
  if type(row_index) ~= "number" or row_index % 1 ~= 0 or row_index < 1 or row_index > #snapshot.rows + 1 then
    return nil, "Choose a starting row for the paste"
  end
  local width = #rows[1]
  if
    type(column_index) ~= "number" or not valid_range(column_index - 1, column_index + width - 2, #snapshot.columns)
  then
    return nil, "The paste extends beyond the result columns"
  end
  if row_index + #rows - 1 > #snapshot.rows then
    if not snapshot.capabilities.insert then
      return nil, "The paste requires inserting rows, which this result does not support"
    end
    local original_rows = 0
    for _, row in ipairs(snapshot.rows) do
      if row.state ~= "inserted" then
        original_rows = original_rows + 1
      end
    end
    if snapshot.row_count > original_rows then
      return nil, "The paste extends into rows outside the displayed result"
    end
  end
  return rectangle(snapshot, row_index, column_index, #rows, width, function(i, j)
    return rows[i][j]
  end)
end

return M
