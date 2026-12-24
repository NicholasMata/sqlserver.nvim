local tools_installer = require("sqlserver.adapters.sql_tools_service.installer")
local utils = require("sqlserver.utils")
local query_results = require("sqlserver.results.ui.view")
local result_export_view = require("sqlserver.results.ui.export")
local edit_data_view = require("sqlserver.edit_data.ui")
local query_selection = require("sqlserver.queries.selection")
local sql_keymaps = require("sqlserver.ui.keymaps")
local commands = require("sqlserver.ui.commands")
local default_opts = require("sqlserver.config.defaults")
local finder = require("sqlserver.objects.ui.picker")
local object_explorer = require("sqlserver.objects.ui.explorer")
local sql_tools_service = require("sqlserver.adapters.sql_tools_service.client")
local query_backend = require("sqlserver.adapters.sql_tools_service.query")
local agent_backend = require("sqlserver.adapters.sql_tools_service.agent")
local backend_proxy = require("sqlserver.adapters.sql_tools_service.backend_proxy")
local workspace_module = require("sqlserver.workspace")
local workspace_registry = require("sqlserver.workspace.registry")
local activity_stream = require("sqlserver.workspace.activity_stream").create({ on_error = utils.log_error })
local activity_ui = require("sqlserver.ui.activity")
local connection_info_ui = require("sqlserver.ui.connection_info")
local agent_tree = require("sqlserver.agent.explorer")
local ui_options = require("sqlserver.config.ui")
local status_ui = require("sqlserver.ui.status")
local generated_buffer = require("sqlserver.ui.generated_buffer")
local timeout_options = require("sqlserver.config.timeouts")
local result_options = require("sqlserver.config.results")
local connection_profiles = require("sqlserver.connections.profiles")
local public_api = require("sqlserver.api")

activity_stream.subscribe(function(workspace)
  if workspace.get_state and workspace.get_state() == workspace_module.states.disconnected then
    object_explorer.close(workspace.bufnr)
  end
end)

local joinpath = vim.fs.joinpath
local workspace_winbar_expression = "%{%v:lua.require'sqlserver.ui.status'.winbar()%}"
local result_winbar_expression = "%{%v:lua.require'sqlserver.results.ui.view'.winbar()%}"
local custom_presenter_unsubscribe
local pending_backends = {}
local workspace_clients = {}

local function apply_winbar(bufnr, opts)
  for _, winid in ipairs(vim.fn.win_findbuf(bufnr)) do
    local current = vim.api.nvim_get_option_value("winbar", { win = winid })
    local desired
    if opts.ui.presenter == "default" and opts.ui.winbar.enabled then
      if workspace_registry.get(bufnr) then
        desired = workspace_winbar_expression
      elseif query_results.is_result_buffer(bufnr) then
        desired = result_winbar_expression
      end
    end
    local current_is_sqlserver = current == workspace_winbar_expression or current == result_winbar_expression
    if desired then
      if not current_is_sqlserver then
        vim.w[winid].sqlserver_previous_winbar = current
      end
      vim.api.nvim_set_option_value("winbar", desired, { win = winid })
    elseif current_is_sqlserver then
      local previous = vim.w[winid].sqlserver_previous_winbar or ""
      vim.api.nvim_set_option_value("winbar", previous, { win = winid })
      vim.w[winid].sqlserver_previous_winbar = nil
    end
  end
end

-- creates the directory if it doesn't exist
local function make_directory(path)
  if vim.fn.isdirectory(path) == 0 then
    vim.fn.mkdir(path, "p")
  end
end

local function read_json_file(path)
  local file = io.open(path, "r")
  if not file then
    return {}
  end
  local content = file:read("*a")
  file:close()
  return vim.json.decode(content)
end

local function write_json_file(path, table)
  local file = io.open(path, "w")
  local text = vim.json.encode(table)
  if file then
    file:write(text)
    file:close()
  else
    error("Could not open file: " .. path, 0)
  end
end

local function clean_cache()
  local in_use_connections = {}
  for bufnr, workspace in workspace_registry.iter() do
    local connection = workspace.get_connection()
    if vim.api.nvim_buf_is_loaded(bufnr) and connection then
      table.insert(in_use_connections, connection)
    end
  end
  finder.delete_unused_cache(in_use_connections)
end

local function enable_lsp(opts)
  sql_tools_service.enable(opts, {
    on_query_message = function(message, is_error, owner_uri, error_selection)
      local workspace = workspace_registry.find_by_owner_uri(owner_uri)
      local is_cancellation_message = is_error
        and workspace
        and workspace.get_state() == workspace_module.states.cancelling
      if workspace then
        workspace.record_message(message, is_error and not is_cancellation_message, error_selection)
      end
      if is_cancellation_message then
        return
      end
      if is_error then
        utils.log_error(message)
      end
      opts.view_messages_in(message, is_error, error_selection)
    end,
    on_connection_changed = function(result)
      local workspace = workspace_registry.find_by_owner_uri(result.ownerUri)
      if not (result.connection and workspace) then
        return
      end

      coroutine.resume(coroutine.create(function()
        workspace.connection_changed_async(result)
        connection_info_ui.render(workspace.bufnr)
      end))

      clean_cache()
    end,
    on_attach = function(client, bufnr)
      local workspace = workspace_registry.get(bufnr)
      local proxy = pending_backends[bufnr]
      if workspace and proxy then
        proxy.bind(query_backend.create(bufnr, client, opts.timeouts))
        workspace.set_agent_backend(agent_backend.create(client, workspace))
        pending_backends[bufnr] = nil
        workspace_clients[bufnr] = client.id
        workspace.service_ready()
      elseif not workspace then
        local workspace = workspace_module.create({
          bufnr = bufnr,
          backend = query_backend.create(bufnr, client, opts.timeouts),
          objects = finder,
          activity_stream = activity_stream,
          agent_timeout = opts.timeouts.agent,
        })
        workspace.set_agent_backend(agent_backend.create(client, workspace))
        workspace_registry.attach(bufnr, workspace)
        workspace_clients[bufnr] = client.id
        apply_winbar(bufnr, opts)
      end
    end,
    on_exit = function(code, signal, exited_client_id)
      if code ~= 0 or signal ~= 0 then
        local message = string.format("SQL Tools Service stopped unexpectedly (exit %d, signal %d)", code, signal)
        for bufnr, client_id in pairs(workspace_clients) do
          local workspace = workspace_registry.get(bufnr)
          if workspace and client_id == exited_client_id then
            workspace.service_stopped(message)
            workspace_clients[bufnr] = nil
          end
        end
        for bufnr in pairs(pending_backends) do
          local workspace = workspace_registry.get(bufnr)
          if workspace then
            workspace.service_failed(message)
          end
        end
        utils.log_error(message)
      end
    end,
  })
end

local function ensure_sql_buffer_name(bufnr)
  if vim.api.nvim_buf_get_name(bufnr) ~= "" then
    return false
  end

  vim.api.nvim_buf_set_name(bufnr, vim.fs.abspath(("untitled-%d.sql"):format(bufnr)))
  vim.b[bufnr].is_temp_name = true
  return true
end

local function set_auto_commands(opts)
  vim.api.nvim_create_augroup("AutoNameSQL", { clear = true })

  -- Reset the buffer to the file name upon saving
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = "AutoNameSQL",
    pattern = "*.sql",
    callback = function(args)
      local buf = args.buf
      if vim.b[buf].is_temp_name then
        local written_name = vim.fn.fnamemodify(vim.fn.expand("<afile>"), ":t")

        vim.cmd("file " .. written_name)
        vim.b[buf].is_temp_name = nil
      end
    end,
  })

  local function configure_sql_buffer(bufnr)
    ensure_sql_buffer_name(bufnr)
    if not workspace_registry.get(bufnr) then
      local proxy = backend_proxy.create(utils.lsp_file_uri(bufnr))
      pending_backends[bufnr] = proxy
      workspace_registry.attach(
        bufnr,
        workspace_module.create({
          bufnr = bufnr,
          backend = proxy,
          objects = finder,
          activity_stream = activity_stream,
          service_pending = true,
          agent_timeout = opts.timeouts.agent,
        })
      )
      apply_winbar(bufnr, opts)
    end
    for option, value in pairs(opts.sql_buffer_options or {}) do
      vim.api.nvim_set_option_value(option, value, { buf = bufnr })
    end
  end

  vim.api.nvim_create_autocmd("FileType", {
    group = "AutoNameSQL",
    pattern = "sql",
    callback = function(args)
      configure_sql_buffer(args.buf)
    end,
  })

  -- FileType may already have fired when setup() is called from an SQL buffer.
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].filetype == "sql" then
      configure_sql_buffer(bufnr)
    end
  end

  -- Release the SQL Tools Service connection and object cache with the buffer.
  vim.api.nvim_create_autocmd("BufDelete", {
    group = "AutoNameSQL",
    callback = function(args)
      object_explorer.close(args.buf)
      local workspace = workspace_registry.detach(args.buf)
      pending_backends[args.buf] = nil
      workspace_clients[args.buf] = nil
      if workspace then
        coroutine.resume(coroutine.create(function()
          workspace.dispose_async()
          clean_cache()
        end))
      end
    end,
  })

  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = "AutoNameSQL",
    callback = function(args)
      apply_winbar(args.buf, opts)
    end,
  })
end

local plugin_opts

local sqlserver_window
local show_results_buffer_options = {
  current_window = function(bufnr)
    vim.api.nvim_set_option_value("buflisted", true, { buf = bufnr })
    vim.api.nvim_set_current_buf(bufnr)
  end,
  split = function(bufnr)
    local original_window = vim.api.nvim_get_current_win()

    -- open a split if we haven't done already
    if
      not (sqlserver_window and vim.api.nvim_win_is_valid(sqlserver_window)) or sqlserver_window == original_window
    then
      vim.cmd("split")
      sqlserver_window = vim.api.nvim_get_current_win()
    end

    vim.api.nvim_set_option_value("buflisted", true, { buf = bufnr })
    vim.api.nvim_win_set_buf(sqlserver_window, bufnr)
    vim.api.nvim_set_current_win(original_window)
  end,
  vsplit = function(bufnr)
    local original_window = vim.api.nvim_get_current_win()

    -- open a split if we haven't done already
    if
      not (sqlserver_window and vim.api.nvim_win_is_valid(sqlserver_window)) or sqlserver_window == original_window
    then
      vim.cmd("vsplit")
      sqlserver_window = vim.api.nvim_get_current_win()
    end

    vim.api.nvim_set_option_value("buflisted", true, { buf = bufnr })
    vim.api.nvim_win_set_buf(sqlserver_window, bufnr)
    vim.api.nvim_set_current_win(original_window)
  end,
}

-- If the open_results_in is a string, sets it to the appropriate function
local function set_show_results_option(opts)
  if type(opts.open_results_in) == "string" and show_results_buffer_options[opts.open_results_in] then
    opts.open_results_in = show_results_buffer_options[opts.open_results_in]
  elseif type(opts.open_results_in) == "function" then
    return
  else
    utils.log_error(
      vim.inspect(opts.open_results_in)
        .. " is not a valid option for open_results_in. Must be one of: "
        .. table.concat(vim.tbl_keys(show_results_buffer_options), ", ")
        .. ", or a function"
    )
  end
end

local message_buffer
local message_buffer_error_ns = vim.api.nvim_create_namespace("sqlserver_error_highlight")
local clear_message_buffer = function()
  if message_buffer and vim.api.nvim_buf_is_valid(message_buffer) then
    vim.api.nvim_set_option_value("modifiable", true, { buf = message_buffer })
    vim.api.nvim_buf_set_lines(message_buffer, 0, -1, false, {})
    vim.api.nvim_set_option_value("modifiable", false, { buf = message_buffer })
  end
end

local view_message_options = {
  activity = function() end,
  notification = function(message, is_error)
    if not is_error then
      utils.log_info(message)
    end
  end,
  buffer = function(message, is_error)
    if not (message_buffer and vim.api.nvim_buf_is_valid(message_buffer)) then
      message_buffer = vim.api.nvim_create_buf(false, false)
      vim.api.nvim_buf_set_name(message_buffer, "sql messages")
      vim.api.nvim_set_option_value("buftype", "nofile", { buf = message_buffer })
      vim.api.nvim_set_option_value("bufhidden", "hide", { buf = message_buffer })
      vim.api.nvim_set_option_value("swapfile", false, { buf = message_buffer })
      vim.api.nvim_set_option_value("readonly", true, { buf = message_buffer })
      vim.api.nvim_set_option_value("modifiable", false, { buf = message_buffer })
      plugin_opts.open_results_in(message_buffer)
    end
    -- Append a line at the end
    local lines = vim.api.nvim_buf_line_count(message_buffer)
    vim.api.nvim_set_option_value("modifiable", true, { buf = message_buffer })
    local message_lines = vim.split(message:gsub("\r", ""), "\n")
    vim.api.nvim_buf_set_lines(message_buffer, lines, lines, false, message_lines)

    -- Apply the 'Error' highlight group to the line
    if is_error then
      vim.api.nvim_buf_set_extmark(message_buffer, message_buffer_error_ns, lines, 0, {
        end_row = lines + #message_lines,
        hl_group = "Error",
      })
    end

    vim.api.nvim_set_option_value("modifiable", false, { buf = message_buffer })
  end,
}

-- if the view_messages_in option is a string, sets it to the appropriate function
local function set_view_message_option(opts)
  if type(opts.view_messages_in) == "string" and view_message_options[opts.view_messages_in] then
    opts.view_messages_in = view_message_options[opts.view_messages_in]
  elseif type(opts.view_messages_in) == "function" then
    return
  else
    utils.log_error(
      vim.inspect(opts.view_messages_in)
        .. " is not a valid option for view_messages_in. Must be one of: "
        .. table.concat(vim.tbl_keys(view_message_options), ", ")
        .. ", or a function"
    )
  end
end

local function setup_async(opts)
  opts = opts or {}
  opts = vim.tbl_deep_extend("keep", opts or {}, default_opts)
  if opts.ui.height ~= nil then
    error("ui.height has been replaced by ui.activity.height", 0)
  end
  if type(opts.results.sticky_header) ~= "boolean" then
    error("results.sticky_header must be true or false", 0)
  end
  if type(opts.results.highlight_current_cell) ~= "boolean" then
    error("results.highlight_current_cell must be true or false", 0)
  end
  if
    type(opts.results.history_limit) ~= "number"
    or opts.results.history_limit < 1
    or opts.results.history_limit % 1 ~= 0
  then
    error("results.history_limit must be a positive integer", 0)
  end
  opts.results.column_icons = result_options.normalize_column_icons(opts.results.column_icons)
  opts.results.cell_navigation = result_options.normalize_cell_navigation(opts.results.cell_navigation)
  opts.timeouts = timeout_options.normalize(opts.timeouts)
  opts.ui.object_picker = ui_options.normalize_object_picker(opts.ui.object_picker)
  opts.ui.object_explorer = ui_options.normalize_object_explorer(opts.ui.object_explorer)
  opts.ui.activity = ui_options.normalize_activity(opts.ui.activity)
  opts.ui.connection_info = ui_options.normalize_connection_info(opts.ui.connection_info)
  finder.setup(opts.timeouts, opts.ui.object_picker)
  query_results.setup(opts.results)
  opts.ui.winbar = ui_options.normalize_winbar(opts.ui.winbar)
  opts.connections_file = opts.connections_file or joinpath(opts.data_dir, "connections.json")
  set_show_results_option(opts)
  set_view_message_option(opts)
  if custom_presenter_unsubscribe then
    custom_presenter_unsubscribe()
    custom_presenter_unsubscribe = nil
  end
  local activity_opts = vim.tbl_extend("force", vim.deepcopy(opts.ui.activity), {
    native_progress = opts.ui.native_progress,
  })
  activity_ui.setup(activity_opts)
  connection_info_ui.setup(opts.ui.connection_info, activity_stream)
  if opts.ui.presenter == "default" then
    status_ui.setup(opts.ui.winbar)
    activity_ui.setup(activity_opts, activity_stream)
  elseif type(opts.ui.presenter) == "function" then
    custom_presenter_unsubscribe = activity_stream.subscribe(opts.ui.presenter)
  elseif opts.ui.presenter ~= false then
    error("ui.presenter must be 'default', false, or a function", 0)
  end

  make_directory(opts.data_dir)

  -- if the opts specify a tools file path, don't download.
  if opts.tools_file then
    if vim.fn.filereadable(opts.tools_file) == 0 then
      error("SQL Tools Service executable was not found at " .. opts.tools_file, 0)
    end
    if vim.fn.executable(opts.tools_file) == 0 then
      error("SQL Tools Service file is not executable: " .. opts.tools_file, 0)
    end
  else
    local config_file = joinpath(opts.data_dir, "config.json")
    local config = read_json_file(config_file)
    local release = tools_installer.get_release(opts.tools_version)
    local tools_file = sql_tools_service.default_executable(opts)

    -- download if it's a first time setup or the last downloaded is old
    if
      vim.fn.filereadable(tools_file) == 0
      or vim.fn.executable(tools_file) == 0
      or config.tools_version ~= release.version
    then
      local downloaded, err = tools_installer.download_tools_async(release, opts.data_dir)
      if not downloaded then
        error("Could not install SQL Tools Service: " .. (err or "unknown error"), 0)
      end
      config.tools_version = release.version
      config.last_downloaded_from = nil
      write_json_file(config_file, config)
    end
  end

  set_auto_commands(opts)
  enable_lsp(opts)
  for bufnr in workspace_registry.iter() do
    apply_winbar(bufnr, opts)
  end

  plugin_opts = opts
  public_api.configure(opts)
end

local edit_connections = function(opts)
  if vim.fn.filereadable(opts.connections_file) == 0 then
    utils.log_info("Connections json file not found. Creating...")
    local default_connections = [=[
{
  "Example (edit this)": {
    "server": "localhost",
    "database": "master",
    "authenticationType" : "SqlLogin",
    "user" : "Admin",
    "password" : "Your_Password",
    "trustServerCertificate" : true
  }
}
]=]
    vim.fn.writefile(vim.split(default_connections, "\n"), opts.connections_file)
  end
  vim.cmd.edit(opts.connections_file)
end

local function get_connections(opts)
  return connection_profiles.load(opts.connections_file)
end

local function prepare_connection(profile, name)
  local connection = connection_profiles.resolve(profile, name)
  if connection.promptForPassword then
    connection.password = vim.fn.inputsecret("password for " .. (connection.server or ""))
  end
  connection_profiles.validate(connection, name)
  return connection
end

local function await_public(invoke)
  local co = coroutine.running()
  local completed = false
  local result
  local api_err
  invoke(function(value, err)
    completed = true
    result = value
    api_err = err
    if coroutine.status(co) == "suspended" then
      coroutine.resume(co)
    end
  end)
  if not completed then
    coroutine.yield()
  end
  if api_err then
    error(api_err.message, 0)
  end
  return result
end

local function switch_database_async(buf)
  if buf == nil then
    buf = vim.api.nvim_get_current_buf()
  end
  local workspace = workspace_registry.get(buf)
  if not workspace then
    error("No SQL Server lsp is attached. Create a new query or open an exising one.", 0)
  end
  if workspace.get_state() ~= workspace_module.states.connected then
    error("You need to connect first", 0)
  end

  local db = utils.ui_select_async(workspace.list_databases_async(), { prompt = "Choose database" })
  utils.safe_assert(db, "No database chosen")
  object_explorer.close(buf)

  -- get the connect params first, because they get set
  -- to nil when we disconnect
  local connect_params = workspace.get_connect_params()
  -- disconnect, change the database and connect again
  workspace.disconnect_async()

  connect_params.connection.options.database = db
  await_public(function(callback)
    public_api.connect(connect_params.connection.options, { bufnr = workspace.bufnr }, callback)
  end)
end

local connect_async = function(opts, workspace)
  local json = get_connections(opts)
  if not json then
    edit_connections(opts)
    return false
  end

  local con_name = utils.ui_select_async(vim.tbl_keys(json), { prompt = "Choose connection" })
  if not con_name then
    utils.log_info("No connection chosen")
    return false
  end

  local con = prepare_connection(json[con_name], con_name)

  await_public(function(callback)
    public_api.connect(con, { bufnr = workspace.bufnr, profile_name = con_name }, callback)
  end)

  if con.promptForDatabase then
    switch_database_async()
  end
  return true
end

local function prepare_query_async(name, lines)
  -- The language server requires all files to have a unique name.
  local transaction = generated_buffer.create({ listed = true })
  local buf = transaction.bufnr
  local prepared, client_or_error = pcall(function()
    if name then
      vim.api.nvim_buf_set_name(buf, vim.fs.abspath(name))
    else
      ensure_sql_buffer_name(buf)
    end
    vim.b[buf].is_temp_name = true
    vim.api.nvim_set_option_value("filetype", "sql", { buf = buf })

    if lines then
      transaction.set_lines(lines)
    end

    local client = sql_tools_service.wait_for_attach_async(buf, plugin_opts.timeouts.lsp_attach)
    if not client then
      local workspace = workspace_registry.get(buf)
      if workspace then
        workspace.service_failed("SQL Tools Service failed to attach")
      end
      error("SQL Tools Service failed to attach to the query buffer", 0)
    end
    return client
  end)
  if not prepared then
    transaction.rollback()
    error(client_or_error, 0)
  end
  return transaction, client_or_error
end

local function new_query_async(name)
  local transaction, client = prepare_query_async(name)
  transaction.commit()
  return transaction.bufnr, client
end

local function refresh_after_apply(bufnr, count)
  local message = ("Applied %d %s"):format(count, count == 1 and "change" or "changes")
  local provenance = query_results.provenance(bufnr)
  local source = provenance and workspace_registry.get(provenance.source_bufnr)
  if not source or not pcall(source.get_edit_connection, provenance) then
    utils.log_error(message .. ". The source connection changed. Rerun the query to refresh results.")
    return
  end
  public_api.execute(
    { bufnr = provenance.source_bufnr, scope = "buffer", text = provenance.sql },
    function(execution, err)
      if
        not execution
        or execution.cancelled
        or execution.summary.has_error
        or #execution.result_sets ~= 1
        or not query_results.replace_result(bufnr, execution)
      then
        if execution and execution.dispose then
          execution.dispose()
        end
        utils.log_error(message .. ". Results could not be refreshed. " .. (err and err.message or "Rerun the query."))
        return
      end
      utils.log_info(message)
    end
  )
end

local function sanitized_definition_name(object)
  local qualified_name = object.schema and object.schema ~= "" and (object.schema .. "." .. object.name) or object.name
  return (qualified_name:gsub('[<>:"/\\|?*%c]', "_")) .. ".sql"
end

local function buffer_named(name)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":t") == name then
      if vim.api.nvim_buf_is_loaded(bufnr) then
        return bufnr
      end

      -- :bdelete and :bunload can leave a valid buffer handle and its name
      -- behind. It is no longer reusable, and retaining the name would also
      -- prevent the replacement buffer from claiming it.
      pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
    end
  end
  return nil
end

local function focus_buffer(bufnr)
  local windows = vim.fn.win_findbuf(bufnr)
  if #windows > 0 then
    vim.api.nvim_set_current_win(windows[1])
  else
    vim.api.nvim_set_current_buf(bufnr)
  end
end

local function unique_definition_name(name)
  if not buffer_named(name) then
    return name
  end
  local stem = name:gsub("%.sql$", "")
  local index = 2
  while buffer_named(string.format("%s (%d).sql", stem, index)) do
    index = index + 1
  end
  return string.format("%s (%d).sql", stem, index)
end

local function open_object_definition_async(source_workspace, item)
  local name = sanitized_definition_name(item.object)
  local existing = buffer_named(name)
  if existing then
    local choice = utils.ui_select_async({ "Use existing buffer", "Open another buffer" }, {
      prompt = name .. " already exists",
    })
    if choice == "Use existing buffer" then
      focus_buffer(existing)
      return existing
    elseif choice ~= "Open another buffer" then
      return nil
    end
    name = unique_definition_name(name)
  end

  local connect_params = source_workspace.get_connect_params()
  local connection = connect_params and connect_params.connection and connect_params.connection.options or {}
  local transaction = prepare_query_async(name, vim.split(item.script, "\n"))
  local bufnr = transaction.bufnr
  local prepared, prepare_error = pcall(function()
    local definition_workspace = workspace_registry.get(bufnr)
    definition_workspace.connect_async(connect_params)
    vim.b[bufnr].sqlserver_object = {
      server = connection.server,
      database = connection.database,
      id = item.object.id,
      schema = item.object.schema,
      name = item.object.name,
      type = item.object.type,
    }
  end)
  if not prepared then
    transaction.rollback()
    error(prepare_error, 0)
  end
  focus_buffer(source_workspace.bufnr)
  transaction.commit()
  return transaction.bufnr
end

local function new_default_query_async(opts)
  utils.wait_for_schedule_async()

  local connections = get_connections(opts)
  if not (connections and connections.default) then
    utils.log_info("Add a connection called 'default'")
    edit_connections(opts)
    return
  end
  local connection = prepare_connection(connections.default, "default")

  local transaction = prepare_query_async()
  local buf = transaction.bufnr
  local workspace = workspace_registry.get(buf)
  if not workspace then
    error("CRITICAL: Lsp attached without a SQL workspace")
  end

  local prepared, prepare_error = pcall(function()
    await_public(function(callback)
      public_api.connect(
        connection,
        { bufnr = workspace.bufnr, profile_name = "default", refresh_objects = not connection.promptForDatabase },
        callback
      )
    end)

    if connection.promptForDatabase then
      switch_database_async(buf)
    end
  end)
  if not prepared then
    transaction.rollback()
    error(prepare_error, 0)
  end
  transaction.commit()
end

--- If the current buffer is empty, put the query into this buffer. Otherwise,
--- Open a new buffer with the same connection and put the query there
local function insert_query_into_buffer(query, source_workspace)
  local source_bufnr = source_workspace and source_workspace.bufnr or vim.api.nvim_get_current_buf()
  if
    vim.api.nvim_buf_is_valid(source_bufnr)
    and vim.trim(table.concat(vim.api.nvim_buf_get_lines(source_bufnr, 0, -1, false))) == ""
  then
    focus_buffer(source_bufnr)
    vim.api.nvim_buf_set_lines(source_bufnr, 0, 0, false, vim.split(query, "\n"))
    return source_bufnr
  end

  local workspace = source_workspace or workspace_registry.get()
  if not workspace then
    error("Connect to a database first", 0)
  end

  local connect_params = workspace.get_connect_params()
  local transaction = prepare_query_async(nil, vim.split(query, "\n"))
  local buf = transaction.bufnr
  local connected, connection_error = pcall(function()
    workspace = workspace_registry.get(buf)
    workspace.connect_async(connect_params)
  end)
  if not connected then
    transaction.rollback()
    error(connection_error, 0)
  end
  focus_buffer(source_workspace.bufnr)
  transaction.commit()
  return transaction.bufnr
end

local function open_object_query_async(source_workspace, item)
  local buf = insert_query_into_buffer(item.script, source_workspace)
  local query_workspace = workspace_registry.get(buf)
  if plugin_opts.execute_generated_select_statements and item.execute_immediately then
    clear_message_buffer()
    await_public(function(api_callback)
      public_api.execute({
        bufnr = query_workspace.bufnr,
        text = item.script,
        scope = "buffer",
        _present = function(execution)
          return query_results.show(execution.result_sets, plugin_opts, query_workspace.bufnr, execution.dispose)
        end,
      }, api_callback)
    end)
  end
  return buf
end

local function backup_database_async(workspace)
  if workspace.get_state() ~= workspace_module.states.connected then
    error("Connect to a database first", 0)
  end
  local connect_params = workspace.get_connect_params()
  if
    not (
      connect_params
      and connect_params.connection
      and connect_params.connection.options
      and connect_params.connection.options.database
    )
  then
    error("No connection found", 0)
  end
  local database = connect_params.connection.options.database
  local dir = vim.fs.joinpath(vim.fn.getcwd(), database .. ".bak")
  local query = string.format(
    [[BACKUP DATABASE [%s]
-- Change to your backup location
TO DISK = N'%s'
WITH 
INIT, -- Remove if not overwriting
STATS = 25]],
    database,
    dir
  )

  insert_query_into_buffer(query)
end

local function restore_database_async(workspace)
  if workspace.get_state() ~= workspace_module.states.connected then
    error("Connect to a server first", 0)
  end

  local file = vim.fn.input("Enter .bak file path:", "", "file")
  if not file or file == "" then
    error("No file chosen", 0)
  end

  local internal_files = utils.get_query_result_async(
    workspace.execute_async({ kind = "buffer", text = "RESTORE FILELISTONLY FROM DISK = '" .. file .. "'" })
  )

  local headers = utils.get_query_result_async(
    workspace.execute_async({ kind = "buffer", text = "RESTORE HEADERONLY FROM DISK = '" .. file .. "'" })
  )[1]

  local database = headers.DatabaseName

  local size = tonumber(headers.BackupSize)
  local stats = 25
  if size <= 2000000000 then -- <= 2GB
    stats = 25
  else
    stats = 10
  end

  local data_path = utils.get_query_result_async(workspace.execute_async({
    kind = "buffer",
    text = "SELECT SERVERPROPERTY('InstanceDefaultDataPath') AS DefaultDataPath",
  }))[1].DefaultDataPath

  local moves = vim
    .iter(internal_files)
    :map(function(file)
      return "MOVE N'"
        .. file.LogicalName
        .. "' TO N'"
        .. vim.fs.joinpath(data_path, vim.fs.basename(file.PhysicalName))
        .. "',"
    end)
    :join("\n")

  local query = string.format(
    [[-- WARNING: Read and understand this before executing!
USE [master]
ALTER DATABASE [%s] SET SINGLE_USER WITH ROLLBACK IMMEDIATE -- drop connections
RESTORE DATABASE [%s] FROM  DISK = N'%s' WITH
FILE = 1,
%s
REPLACE, -- overwrite existing
STATS = %s
ALTER DATABASE [%s] SET MULTI_USER]],
    database,
    database,
    file,
    moves,
    stats,
    database
  )

  insert_query_into_buffer(query)
end

local function connect_to_default(workspace, opts)
  utils.wait_for_schedule_async()

  local connections = get_connections(opts)
  if not (connections and connections.default) then
    utils.log_info("Add a connection called 'default'")
    edit_connections(opts)
    return
  end

  local connection = prepare_connection(connections.default, "default")

  await_public(function(callback)
    public_api.connect(
      connection,
      { bufnr = workspace.bufnr, profile_name = "default", refresh_objects = false },
      callback
    )
  end)

  if connection.promptForDatabase then
    switch_database_async()
  end
end

local function export_to_file_async(result_info, selection, extension, file, notify, result_bufnr)
  local subset_params = result_info.subset_params
  local existing = vim.uv.fs_stat(file)
  if existing and existing.type ~= "file" then
    utils.log_error("Export path exists and is not a file: " .. file)
    return
  end
  if existing then
    local choice = utils.ui_select_async({ "Overwrite", "Cancel" }, {
      prompt = "Export file already exists. Replace it?",
    })
    if choice ~= "Overwrite" then
      return
    end
  end

  local presenter
  if notify == false then
    presenter = function(path, format)
      if not (result_bufnr and vim.api.nvim_buf_is_valid(result_bufnr)) then
        return false
      end
      local current_info = vim.b[result_bufnr].query_result_info
      if
        not current_info
        or current_info.execution_id ~= result_info.execution_id
        or current_info.result_ordinal ~= result_info.result_ordinal
      then
        return false
      end
      return result_export_view.open(path, format, result_info)
    end
  end

  await_public(function(callback)
    public_api.export_results({
      result_set = { locator = subset_params },
      path = file,
      format = extension,
      selection = selection,
      _present = presenter,
    }, callback)
  end)

  if notify ~= false then
    utils.log_info("Exported query results to " .. file)
  end
end

local function save_excel_results_async(result_info, selection)
  local file = utils.ui_input_async({
    prompt = "Export Excel filename: ",
    completion = "file",
  })
  if file == nil then
    return
  end
  if file == "" then
    utils.log_error("Enter a filename to export the query results")
    return
  end
  if file:lower():sub(-5) ~= ".xlsx" then
    utils.log_error("Excel export filename must end with .xlsx")
    return
  end
  export_to_file_async(result_info, selection, "xlsx", file)
end

local function open_text_results_async(result_info, selection, format, result_bufnr)
  result_export_view.with_temporary_file(format, function(path)
    export_to_file_async(result_info, selection, format, path, false, result_bufnr)
  end)
end

local function export_query_results_async(result_info, selection, result_bufnr)
  utils.wait_for_schedule_async()
  local format = utils.ui_select_async({ "csv", "json", "xml", "xlsx" }, {
    prompt = "Open query results as:",
    format_item = function(item)
      return item == "xlsx" and "Excel (.xlsx)" or item:upper()
    end,
  })
  if not format then
    return
  end
  if format == "xlsx" then
    save_excel_results_async(result_info, selection)
  else
    open_text_results_async(result_info, selection, format, result_bufnr)
  end
end

local function capture_plan(kind, buffer, opts)
  local workspace = workspace_registry.get()
  if not workspace then
    utils.log_error("Open a connected SQL query buffer to capture an execution plan")
    return
  end
  utils.try_resume(coroutine.create(function()
    local request = opts and opts.request or (buffer and query_selection.buffer() or query_selection.current())
    if workspace.get_state() == workspace_module.states.disconnected then
      connect_to_default(workspace, plugin_opts)
    end
    clear_message_buffer()
    await_public(function(callback)
      public_api.execute({
        bufnr = workspace.bufnr,
        request = request,
        plan = kind,
        _present = function(execution)
          local shown =
            query_results.show(execution.result_sets, plugin_opts, workspace.bufnr, execution.dispose, execution.plans)
          if #execution.plans == 0 then
            utils.log_info("SQL Server returned no execution plan")
          elseif shown and kind == "estimated" then
            query_results.show_plan(execution.plans[1].ordinal, plugin_opts.open_results_in)
          end
          return shown
        end,
      }, callback)
    end)
  end))
end

local function choose_plan_async()
  local current = vim.b.sqlserver_plan
  local plans = query_results.execution_plans()
  if #plans == 0 and current then
    return current
  end
  if #plans == 0 then
    utils.log_error("This execution has no captured plans")
    return
  end
  if #plans == 1 then
    return plans[1]
  end
  return utils.ui_select_async(plans, {
    prompt = "Execution plan:",
    format_item = require("sqlserver.plans.snapshot").title,
  })
end

local function copy_results(scope)
  utils.try_resume(coroutine.create(function()
    local info = vim.b.query_result_info
    local workspace = info and workspace_registry.get(info.source_bufnr)
    local ok, err, copied = query_results.copy_results_async(
      scope,
      workspace and workspace.fetch_result_rows_async,
      plugin_opts.timeouts.clipboard
    )
    if not ok then
      utils.log_error(err)
      return
    end
    local rows = copied.rows .. (copied.rows == 1 and " row" or " rows")
    local summary
    if copied.result_sets then
      local sets = copied.result_sets .. (copied.result_sets == 1 and " result set" or " result sets")
      summary = sets .. " (" .. rows .. ")"
    else
      summary = rows .. " × " .. copied.columns .. (copied.columns == 1 and " column" or " columns")
    end
    utils.log_info(("Copied %s as %s"):format(summary, copied.formats))
  end))
end

local command_handlers
command_handlers = {
  estimated_plan = function(opts)
    capture_plan("estimated", false, opts)
  end,
  estimated_plan_buffer = function()
    capture_plan("estimated", true)
  end,
  actual_plan = function(opts)
    capture_plan("actual", false, opts)
  end,
  actual_plan_buffer = function()
    capture_plan("actual", true)
  end,
  show_plans = function()
    utils.try_resume(coroutine.create(function()
      local plan = choose_plan_async()
      if plan and not query_results.show_plan(plan.ordinal, plugin_opts.open_results_in) then
        await_public(function(callback)
          public_api.open_plan({ plan = plan }, callback)
        end)
      end
    end))
  end,
  export_plan = function()
    utils.try_resume(coroutine.create(function()
      local plan = vim.b.sqlserver_plan or choose_plan_async()
      if not plan then
        return
      end
      local path = utils.ui_input_async({
        prompt = "Export execution plan: ",
        default = require("sqlserver.plans.files").suggest_name(plan),
        completion = "file",
      })
      if not path or path == "" then
        return
      end
      path = vim.fn.fnamemodify(path, ":p")
      local overwrite = false
      local existing = vim.uv.fs_lstat(path)
      if existing then
        if existing.type ~= "file" then
          utils.log_error("Export path exists and is not a file: " .. path)
          return
        end
        overwrite = utils.ui_select_async(
          { "Overwrite", "Cancel" },
          { prompt = "Export file already exists. Replace it?" }
        ) == "Overwrite"
        if not overwrite then
          return
        end
      end
      await_public(function(callback)
        public_api.export_plan({ plan = plan, path = path, overwrite = overwrite }, callback)
      end)
      vim.api.nvim_echo({ { "Exported execution plan to " .. path } }, true, {})
      utils.log_info("Exported " .. vim.fn.fnamemodify(path, ":t"))
    end))
  end,
  new_query = function()
    utils.try_resume(coroutine.create(function()
      new_query_async()
    end))
  end,

  -- Look for the connection called "default", prompt to choose a database in that server,
  -- connect to that database and open a new buffer for querying (very useful!)
  new_default_query = function()
    utils.try_resume(coroutine.create(function()
      new_default_query_async(plugin_opts)
    end))
  end,

  -- Prompts for a database to switch to that is on the currently
  -- connected server
  switch_database = function(callback)
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server lsp is attached. Create a new query or open an exising one.")
      return
    end
    utils.try_resume(coroutine.create(function()
      switch_database_async()
      clean_cache()
      if callback then
        callback()
      end
    end))
  end,

  -- Connect the current buffer (you'll be prompted to choose a connection)
  connect = function()
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server lsp is attached. Create a new query or open an exising one.")
      return
    end
    utils.try_resume(coroutine.create(function()
      connect_async(plugin_opts, workspace)
    end))
  end,

  reconnect = function()
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server workspace is attached to this buffer")
      return
    end
    public_api.reconnect(workspace.bufnr, function(_, err)
      if err then
        utils.log_error(err.message)
      end
    end)
  end,

  edit_connections = function()
    edit_connections(plugin_opts)
  end,

  -- Rebuilds the sql object and intellisense cache
  refresh_cache = function()
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server lsp is attached. Create a new query or open an exising one.")
      return
    end
    if workspace.get_state() ~= workspace_module.states.connected then
      utils.log_error("You are currently " .. workspace.get_state())
      return
    end
    public_api.refresh_objects(workspace.bufnr, function(_, err)
      if err then
        utils.log_error(err.message)
      end
    end)

    -- refresh the intellisense cache, fire and forget
    local success, msg = pcall(function()
      workspace.rebuild_intellisense()
    end)
    if not success then
      utils.log_error(msg)
    end
  end,

  disconnect = function()
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server lsp is attached. Create a new query or open an exising one.")
      return
    end
    utils.try_resume(coroutine.create(function()
      await_public(function(callback)
        public_api.disconnect(workspace.bufnr, callback)
      end)
      object_explorer.close(workspace.bufnr)
      clean_cache()
    end))
  end,

  execute_query = function()
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server lsp is attached. Create a new query or open an exising one.")
      return
    end
    utils.try_resume(coroutine.create(function()
      local request = query_selection.current()
      if workspace.get_state() == workspace_module.states.disconnected then
        connect_to_default(workspace, plugin_opts)
      end
      clear_message_buffer()
      await_public(function(callback)
        public_api.execute({
          bufnr = workspace.bufnr,
          request = request,
          _present = function(execution)
            return query_results.show(execution.result_sets, plugin_opts, workspace.bufnr, execution.dispose)
          end,
        }, callback)
      end)
    end))
  end,

  execute_buffer = function()
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server lsp is attached. Create a new query or open an exising one.")
      return
    end
    utils.try_resume(coroutine.create(function()
      local request = query_selection.buffer()
      if workspace.get_state() == workspace_module.states.disconnected then
        connect_to_default(workspace, plugin_opts)
      end
      clear_message_buffer()
      await_public(function(callback)
        public_api.execute({
          bufnr = workspace.bufnr,
          request = request,
          _present = function(execution)
            return query_results.show(execution.result_sets, plugin_opts, workspace.bufnr, execution.dispose)
          end,
        }, callback)
      end)
    end))
  end,

  cancel_query = function()
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server lsp is attached. Create a new query or open an existing one.")
      return
    end
    public_api.cancel(workspace.bufnr, function(_, err)
      if err then
        utils.log_error(err.message)
      end
    end)
  end,

  status = status_ui.component,

  toggle_activity = function()
    if not activity_ui.is_enabled() then
      utils.log_error("The built-in SQL Server UI is disabled")
      return
    end
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server workspace is attached to this buffer")
      return
    end
    activity_ui.toggle(workspace)
  end,

  show_connection_info = function()
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server workspace is attached to this buffer")
      return
    end
    if workspace.get_state() ~= workspace_module.states.connected then
      utils.log_error("Connect before viewing connection information")
      return
    end
    connection_info_ui.show(workspace)
  end,

  show_jobs = function()
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server workspace is attached to this buffer")
      return
    end
    if workspace.get_state() ~= workspace_module.states.connected then
      utils.log_error("Connect before viewing SQL Agent jobs")
      return
    end
    command_handlers.object_explorer({ focus_target = "jobs" })
  end,
  show_alerts = function()
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server workspace is attached to this buffer")
      return
    end
    if workspace.get_state() ~= workspace_module.states.connected then
      utils.log_error("Connect before viewing SQL Agent alerts")
      return
    end
    command_handlers.object_explorer({ focus_target = "alerts" })
  end,

  backup_database = function()
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server lsp is attached. Create a new query or open an existing one.")
      return
    end
    utils.try_resume(coroutine.create(function()
      backup_database_async(workspace)
    end))
  end,

  restore_database = function()
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server lsp is attached. Create a new query or open an existing one.")
      return
    end
    utils.try_resume(coroutine.create(function()
      restore_database_async(workspace)
    end))
  end,

  export_query_results = function(opts)
    local result_bufnr = vim.api.nvim_get_current_buf()
    local result_info = vim.b.query_result_info
    if not result_info then
      utils.log_error("Go to a query result buffer to save results")
      return
    end
    local selection
    if opts and opts.selection then
      local selection_error
      selection, selection_error = query_results.visual_selection()
      if not selection then
        utils.log_error(selection_error)
        return
      end
    end
    utils.try_resume(coroutine.create(function()
      export_query_results_async(result_info, selection, result_bufnr)
    end))
  end,

  next_result = function()
    if not query_results.next_result() then
      utils.log_error("Go to a query result buffer with multiple results")
    end
  end,

  previous_result = function()
    if not query_results.previous_result() then
      utils.log_error("Go to a query result buffer with multiple results")
    end
  end,

  next_execution = function()
    if not query_results.next_execution(plugin_opts.open_results_in) then
      utils.log_error("No other query execution is available")
    end
  end,

  previous_execution = function()
    if not query_results.previous_execution(plugin_opts.open_results_in) then
      utils.log_error("No other query execution is available")
    end
  end,

  remove_result = function()
    local result_buffer = vim.api.nvim_get_current_buf()
    if not query_results.can_remove_result(result_buffer) then
      utils.log_error("Go to a query result buffer to remove a result")
      return
    end
    vim.ui.select({ "Remove", "Cancel" }, {
      prompt = "Remove this result?",
    }, function(choice)
      if choice == "Remove" and not query_results.remove_result(result_buffer) then
        utils.log_error("The query result is no longer available")
      end
    end)
  end,

  edit_data_result = function(action, selection)
    local bufnr = vim.api.nvim_get_current_buf()
    local paste
    if action == "paste" then
      local register = vim.v.register == '"' and "+" or vim.v.register
      local ok, text = pcall(vim.fn.getreg, register, 1)
      if not ok or text == "" then
        utils.log_error("No spreadsheet data in register " .. register)
        return
      end
      paste = text
    end
    if edit_data_view.is_open(bufnr) then
      return edit_data_view.perform(action, selection, paste)
    end
    local winid = vim.api.nvim_get_current_win()
    local cursor = vim.api.nvim_win_get_cursor(winid)
    if action and action ~= "insert" and not selection and not query_results.edit_position(bufnr, cursor) then
      utils.log_error("Choose a result cell")
      return
    end
    public_api.edit_data({ bufnr = bufnr }, function(session, err)
      if not session then
        if
          action == "enter"
          and vim.api.nvim_get_current_buf() == bufnr
          and vim.api.nvim_get_current_win() == winid
          and vim.deep_equal(vim.api.nvim_win_get_cursor(0), cursor)
        then
          return command_handlers.inspect_result_cell()
        end
        utils.log_error(err.message)
        return
      end
      local ok, view_error = pcall(edit_data_view.open, bufnr, session, {
        refresh = refresh_after_apply,
        selection = selection,
        paste = paste,
        action = action,
        winid = winid,
        cursor = cursor,
      })
      if not ok then
        session.close()
        utils.log_error(view_error)
      end
    end)
  end,

  close_edit_data = function()
    if not edit_data_view.close() then
      utils.log_error("No Edit Data view is open in this buffer")
    end
  end,

  cancel_edit_data_operation = function()
    if not edit_data_view.cancel() and not public_api.cancel_edit_data() then
      utils.log_info("There is no Edit Data operation to cancel")
    end
  end,

  inspect_result_cell = function(opts)
    public_api.inspect_cell(opts, function(_, err)
      if err then
        utils.log_error(err.message)
      end
    end)
  end,

  inspect_result_cell_buffer = function()
    public_api.inspect_cell({ display = "buffer" }, function(_, err)
      if err then
        utils.log_error(err.message)
      end
    end)
  end,

  inspect_result_cell_xml = function()
    public_api.inspect_cell({ format = "xml" }, function(_, err)
      if err then
        utils.log_error(err.message)
      end
    end)
  end,

  inspect_result_cell_json = function()
    public_api.inspect_cell({ format = "json" }, function(_, err)
      if err then
        utils.log_error(err.message)
      end
    end)
  end,

  copy_result_cell = function()
    if not query_results.copy_cell() then
      utils.log_error("Move the cursor to a query result cell")
    end
  end,

  copy_results = function()
    copy_results("result")
  end,

  copy_execution_results = function()
    copy_results("execution")
  end,

  copy_result_selection = function()
    copy_results("selection")
  end,

  show_query = function()
    if not query_results.show_query() then
      utils.log_error("Go to a query result buffer to show its source query")
    end
  end,
  show_results = function()
    local workspace = workspace_registry.get()
    local bufnr = workspace and workspace.bufnr or nil
    if not query_results.show_results(plugin_opts.open_results_in, bufnr) then
      utils.log_info("No query results are available")
    end
  end,

  object_explorer = function(options)
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server workspace is attached to this buffer")
      return
    end
    if workspace.get_state() ~= workspace_module.states.connected then
      utils.log_error("You are currently " .. workspace.get_state())
      return
    end
    if object_explorer.focus(workspace.bufnr, options and options.focus_target) then
      return
    end
    utils.try_resume(coroutine.create(function()
      local opened, session, root = pcall(workspace.open_object_explorer_async)
      if not opened then
        utils.log_error(tostring(session))
        return
      end
      if not session then
        return
      end
      root = agent_tree.attach(root, (workspace.get_connection() or {}).server)
      local picker, picker_error = object_explorer.open({
        bufnr = workspace.bufnr,
        root = root,
        focus_target = options and options.focus_target,
        picker = plugin_opts.ui.object_explorer,
        is_active = function()
          local state = workspace.get_state()
          return workspace_registry.get(workspace.bufnr) == workspace
            and (
              state == workspace_module.states.connected
              or state == workspace_module.states.executing
              or state == workspace_module.states.cancelling
            )
        end,
        on_close = function()
          workspace.close_object_explorer_session(session)
          workspace.close_agent_view("jobs")
          workspace.close_agent_view("alerts")
          workspace.close_agent_view("details")
        end,
        on_copy = function(text)
          vim.fn.setreg("+", text, "v")
        end,
        on_error = utils.log_error,
        on_cancel_details = function()
          workspace.cancel_agent_request("details")
        end,
        on_expand = function(node, force, callback)
          if node.agent_kind == "jobs" then
            public_api.list_jobs({ bufnr = workspace.bufnr }, callback)
            return
          end
          if node.agent_kind == "alerts" then
            public_api.list_alerts({ bufnr = workspace.bufnr }, callback)
            return
          end
          if node.agent_kind == "job" then
            public_api.job_details({ bufnr = workspace.bufnr, job = node.job }, callback)
            return
          end
          if node.agent_kind then
            callback(nil, { message = "This Agent node cannot be expanded" })
            return
          end
          utils.try_resume(coroutine.create(function()
            local ok, children = pcall(
              workspace.expand_object_explorer_async,
              session,
              node.nodePath,
              force,
              node.label,
              table.concat(node.path_labels or { node.label }, " › ")
            )
            if ok then
              callback(children)
            else
              callback(nil, {
                message = type(children) == "table" and (children.message or vim.inspect(children))
                  or tostring(children),
              })
            end
          end))
        end,
        on_query = function(object)
          public_api.script_object({ bufnr = workspace.bufnr, object = object, intent = "query" }, function(item, err)
            if err then
              utils.log_error(err.message)
              return
            end
            utils.try_resume(coroutine.create(function()
              open_object_query_async(workspace, item)
            end))
          end)
        end,
        on_definition = function(object)
          public_api.script_object(
            { bufnr = workspace.bufnr, object = object, intent = "definition" },
            function(item, err)
              if err then
                utils.log_error(err.message)
                return
              end
              utils.try_resume(coroutine.create(function()
                open_object_definition_async(workspace, item)
              end))
            end
          )
        end,
      })
      if not picker then
        workspace.close_object_explorer_session(session)
        utils.log_error(picker_error)
      end
    end))
  end,

  find_object = function(callback)
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server lsp is attached. Create a new query or open an exising one.")
      return
    end
    if workspace.get_state() ~= workspace_module.states.connected then
      utils.log_error("You are currently " .. workspace.get_state())
      return
    end

    if workspace.is_refreshing() and not workspace.has_object_cache() then
      workspace.record_message("Database objects are still refreshing", false)
      return
    end

    utils.try_resume(coroutine.create(function()
      local item = workspace.find_object_async("query")
      if not item then
        return
      end
      open_object_query_async(workspace, item)
      if callback then
        callback()
      end
    end))
  end,

  show_object_definition = function(callback)
    local workspace = workspace_registry.get()
    if not workspace then
      utils.log_error("No SQL Server lsp is attached. Create a new query or open an exising one.")
      return
    end
    if workspace.get_state() ~= workspace_module.states.connected then
      utils.log_error("You are currently " .. workspace.get_state())
      return
    end

    if workspace.is_refreshing() and not workspace.has_object_cache() then
      workspace.record_message("Database objects are still refreshing", false)
      return
    end

    utils.try_resume(coroutine.create(function()
      local item = workspace.find_object_async("definition")
      if not item then
        return
      end
      local definition_buffer = open_object_definition_async(workspace, item)
      if not definition_buffer then
        return
      end
      if callback then
        callback()
      end
    end))
  end,
}

command_handlers.cancel_operation = command_handlers.cancel_query

local M = {
  current_connection = public_api.current_connection,
  execute = public_api.execute,
  cancel = public_api.cancel,
  refresh_objects = public_api.refresh_objects,
  list_objects = public_api.list_objects,
  list_jobs = public_api.list_jobs,
  list_alerts = public_api.list_alerts,
  job_details = public_api.job_details,
  script_object = public_api.script_object,
  export_results = public_api.export_results,
  edit_data = public_api.edit_data,
  cancel_edit_data = public_api.cancel_edit_data,
  inspect_cell = public_api.inspect_cell,
  open_plan = public_api.open_plan,
  export_plan = public_api.export_plan,
  status = status_ui.component,
  commands = command_handlers,
}

for name, handler in pairs(command_handlers) do
  if M[name] == nil then
    M[name] = handler
  end
end

M.connect = function(profile, opts, callback)
  if profile == nil then
    return command_handlers.connect()
  end
  return public_api.connect(profile, opts, callback)
end

M.reconnect = function(bufnr, callback)
  if callback == nil then
    return command_handlers.reconnect()
  end
  return public_api.reconnect(bufnr, callback)
end

M.disconnect = function(bufnr, callback)
  if callback == nil then
    return command_handlers.disconnect()
  end
  return public_api.disconnect(bufnr, callback)
end

M.set_keymaps = function(prefix)
  sql_keymaps.set_keymaps(prefix, command_handlers)
end

---Subscribe to structured workspace activity events.
---@param subscriber fun(workspace: SqlServerWorkspace, event: SqlServerActivityEvent)
---@return fun unsubscribe
M.subscribe_activity = function(subscriber)
  return activity_stream.subscribe(subscriber)
end

M.setup = function(opts, callback)
  local setup = coroutine.create(function()
    local ok, err = xpcall(function()
      setup_async(opts)
      commands.setup(command_handlers)
      sql_keymaps.set_keymaps(plugin_opts.keymap_prefix, command_handlers)
    end, debug.traceback)

    if callback then
      callback(ok and true or nil, ok and nil or err)
    elseif not ok then
      error(err, 0)
    end
  end)
  utils.try_resume(setup)
end

return M
