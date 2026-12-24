local eligibility = require("sqlserver.edit_data.eligibility")
local sessions = require("sqlserver.edit_data.session")

local M = {}
local next_owner = 0

local function owner_uri()
  next_owner = next_owner + 1
  return ("sqlserver-edit-data://session/%d"):format(next_owner)
end

function M.create(opts)
  local entries = {}
  local manager = {}

  function manager.close(result_bufnr, session)
    local entry = entries[result_bufnr]
    if not entry or (session and entry.session ~= session) then
      return false
    end
    entries[result_bufnr] = nil
    if entry.control.cancel then
      entry.control.cancel()
    end
    if entry.autocmd then
      pcall(vim.api.nvim_del_autocmd, entry.autocmd)
    end
    if entry.on_close then
      pcall(entry.on_close)
    end
    coroutine.wrap(function()
      local dispose = entry.session and entry.session.dispose_async or entry.adapter.dispose_async
      local ok = pcall(dispose)
      if not ok then
        opts.record_error("Could not dispose the SQL Tools Service edit session")
      end
    end)()
    return true
  end

  function manager.close_all()
    for _, bufnr in ipairs(vim.tbl_keys(entries)) do
      manager.close(bufnr)
    end
  end

  function manager.cancel(result_bufnr)
    local entry = entries[result_bufnr]
    if not entry then
      return false
    end
    if entry.session then
      return entry.session.cancel_script()
    end
    return manager.close(result_bufnr)
  end

  function manager.start_async(result_bufnr, provenance, max_rows)
    assert(not entries[result_bufnr], "This result already has an edit session")
    assert(
      provenance.sql
        and provenance.batch_count == 1
        and provenance.result_set_count == 1
        and not provenance.has_error
        and not provenance.plan,
      "Edit Data requires a successful single-table SELECT with one result set and retained SQL"
    )
    local target, invalid = eligibility.parse(provenance.sql)
    assert(target, invalid)
    local params = opts.connection(provenance)
    local entry = { adapter = opts.create_adapter(owner_uri()), control = {} }
    entries[result_bufnr] = entry
    local function current()
      assert(entries[result_bufnr] == entry, "Edit Data setup cancelled")
      opts.connection(provenance)
    end
    local ok, result = pcall(function()
      entry.autocmd = vim.api.nvim_create_autocmd("BufWipeout", {
        buffer = result_bufnr,
        once = true,
        callback = function()
          entry.autocmd = nil
          manager.close(result_bufnr)
        end,
      })
      local connected = entry.adapter.connect_async(params, entry.control)
      assert(connected.database == provenance.connection.database, "The edit session connected to a different database")
      current()
      local resolved, reason = entry.adapter.resolve_target_async(target, entry.control)
      assert(resolved, reason)
      target = resolved
      current()
      local row_count = entry.adapter.initialize_async({
        schema = target.schema,
        name = target.name,
        sql = provenance.sql,
      }, entry.control)
      current()
      local initial = entry.adapter.subset_async(0, max_rows, entry.control)
      current()
      initial.row_count = row_count or initial.row_count
      local capabilities = eligibility.capabilities(target.primary_key, initial.columns)
      local function with_verified_target(control, apply)
        local live_params = opts.connection(provenance)
        local verifier = opts.create_adapter(owner_uri())
        local verified, verification_error = pcall(function()
          local verification_connection = verifier.connect_async(live_params, control)
          assert(
            verification_connection.database == provenance.connection.database,
            "The verification connection opened a different database"
          )
          local current_target, unavailable = verifier.resolve_target_async(target, control)
          assert(current_target, unavailable)
          current()
          assert(
            current_target.schema == target.schema
              and current_target.name == target.name
              and vim.deep_equal(current_target.primary_key, target.primary_key),
            "The target table or its primary key changed. Reopen Edit Data before continuing"
          )
          if apply then
            apply(verifier)
          end
        end)
        pcall(verifier.dispose_async)
        if not verified then
          error(verification_error, 0)
        end
      end
      entry.session = sessions.create(
        entry.adapter,
        target,
        provenance.connection.database,
        capabilities,
        initial,
        with_verified_target
      )
      return entry.session
    end)
    if not ok then
      if entries[result_bufnr] == entry then
        manager.close(result_bufnr)
      end
      error(result, 0)
    end
    return result
  end

  function manager.on_close(result_bufnr, session, callback)
    local entry = entries[result_bufnr]
    assert(entry and entry.session == session, "This edit session has closed")
    entry.on_close = callback
  end

  return manager
end

return M
