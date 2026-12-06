local labels = require("sqlserver.agent.labels")

local M = {}

local function display(value)
  if value == nil or value == "" then
    return "Unknown"
  end
  if type(value) == "boolean" then
    return value and "Yes" or "No"
  end
  return tostring(value)
end

local function lines(fields)
  local result, marks = {}, {}
  for _, field in ipairs(fields) do
    local value = display(field[2])
    local parts = vim.split(value, "\n", { plain = true })
    local line = field[1] .. ": " .. parts[1]
    marks[#marks + 1] = {
      line = #result,
      label_end = #field[1] + 1,
      outcome = field[3],
      outcome_start = field[3] and #line - #display(field[3]) or nil,
      outcome_end = field[3] and #line or nil,
      heading = field[4],
    }
    result[#result + 1] = line
    for index = 2, #parts do
      result[#result + 1] = parts[index]
    end
  end
  return table.concat(result, "\n"), marks
end

local function property_lines(fields, label_width)
  local result, marks = {}, {}
  for _, field in ipairs(fields) do
    if field[2] ~= nil and field[2] ~= "" then
      local value = display(field[2])
      local line = #result
      local value_start
      if value:find("\n", 1, true) then
        result[#result + 1] = field[1] .. ":"
        vim.list_extend(result, vim.split(value, "\n", { plain = true }))
      else
        local padding = label_width and math.max(1, label_width - #field[1]) or 1
        value_start = #field[1] + 1 + padding
        result[#result + 1] = field[1] .. ":" .. string.rep(" ", padding) .. value
      end
      marks[#marks + 1] =
        { line = line, label = field[1], value = value, label_end = #field[1] + 1, value_start = value_start }
    end
  end
  return result, marks
end

local function entry(label, fields, label_width)
  local result, marks = property_lines(fields, label_width)
  return { label = label:gsub("[%c]", " "), lines = result, marks = marks }
end

function M.properties(job, data)
  local overview = {
    entry("Status", {
      { "Enabled", job.enabled },
      { "Execution", job.execution_status },
      { "Current step", job.current_step },
    }, 17),
    entry("Run activity", {
      { "Last outcome", job.last_run_outcome },
      { "Last run", job.last_run_at or "—" },
      { "Next run", job.next_run_at or "—" },
    }, 17),
    entry("Details", {
      { "Owner", job.owner },
      { "Category", job.category },
      { "Description", job.description },
    }, 17),
  }
  local steps = {}
  for index, step in ipairs(data.steps or {}) do
    steps[#steps + 1] = entry(("Step %d · %s"):format(step.id or index, display(step.name)), {
      { "Name", step.name },
      { "Subsystem", step.subsystem },
      { "Database", step.database },
      { "Server", step.server },
      { "Proxy", step.proxy },
      { "Retry attempts", step.retry_attempts },
      { "Retry interval", step.retry_interval },
      { "Command", step.command },
    }, 17)
  end
  local schedules = {}
  for _, schedule in ipairs(data.schedules or {}) do
    schedules[#schedules + 1] = entry("Schedule · " .. display(schedule.name), {
      { "Name", schedule.name },
      { "Enabled", schedule.enabled },
      { "Frequency", schedule.frequency },
      { "Start time", schedule.active_start_time },
      { "End time", schedule.active_end_time },
      { "Start date", schedule.active_start_date },
      { "End date", schedule.active_end_date },
    }, 17)
  end
  local alerts = {}
  for _, alert in ipairs(data.linked_alerts or {}) do
    alerts[#alerts + 1] = entry("Linked alert · " .. display(alert.name), {
      { "Name", alert.name },
      { "Type", labels.alert_type(alert.type) },
      { "Enabled", alert.enabled },
      { "Description", alert.event_description_keyword },
    }, 17)
  end
  return {
    { label = "Overview", entries = overview },
    { label = "Steps", entries = steps },
    { label = "Schedules", entries = schedules },
    { label = "Linked alerts", entries = alerts },
  }
end

function M.alert_properties(alert)
  return {
    entry("Trigger", {
      { "Database", alert.database },
      { "Severity", labels.severity(alert.severity) },
      { "Error number", alert.message_id ~= 0 and alert.message_id or nil },
      { "Message text", alert.event_description_keyword },
      { "Performance condition", alert.performance_condition },
      { "Namespace", alert.wmi_event_namespace },
      { "Query", alert.wmi_event_query },
    }, 17),
    entry("Response", {
      { "Execute job", alert.job_name or (alert.job_id and "Name unavailable" or "No job configured") },
      { "Notify operators", display(alert.has_notification) },
    }, 17),
    entry("Activity", {
      { "Occurrences", alert.occurrence_count or "—" },
      { "Last alert", alert.last_occurrence_at or "—" },
      { "Last response", alert.last_response_at or "—" },
    }, 17),
    entry("More properties", {
      { "ID", alert.id },
      { "Category", alert.category },
      { "Event source", alert.event_source },
      { "Job ID", alert.job_id },
      { "Count reset", alert.count_reset_at },
      { "Delay between responses (seconds)", alert.delay_between_responses },
      { "Additional notification message to send", alert.notification_message },
      { "Include alert error text in", labels.notification_methods(alert.include_event_description) },
    }),
  }
end

function M.history(data)
  local result = {}
  for index, run in ipairs(data.histories or {}) do
    local fields = {
      { "Run", run.run_at },
      { "Outcome", run.outcome, run.outcome },
      { "Duration", run.duration },
      { "Message", run.message },
    }
    for step_index, step in ipairs(run.steps or {}) do
      fields[#fields + 1] = {
        ("Step %d"):format(step.id or step_index),
        ("%s · %s"):format(display(step.name), display(step.outcome)),
        step.outcome,
        true,
      }
      if step.message then
        fields[#fields + 1] = { ("Step %d message"):format(step.id or step_index), step.message }
      end
    end
    local detail, marks = lines(fields)
    result[#result + 1] = {
      text = ("%s · %s · %s"):format(display(run.run_at), display(run.outcome), display(run.duration)),
      label = ("%s · %s · %s"):format(display(run.run_at), display(run.outcome), display(run.duration)),
      run_at = display(run.run_at),
      detail = detail,
      marks = marks,
    }
  end
  return result
end

return M
