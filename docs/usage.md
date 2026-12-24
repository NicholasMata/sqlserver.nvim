# Usage

`sqlserver.nvim` commands use the form `:SQLServer <command>`. When
`keymap_prefix` is configured, the mappings below are added after that prefix.
Command completion includes only actions valid for the current workspace state.

## Workspace layout

<p align="center">
  <img src="assets/workspace-layout-annotated.png" alt="Annotated sqlserver.nvim query and result workspace" width="800">
</p>

| Label | Term | Meaning |
| --- | --- | --- |
| 1 | Query buffer | Editable `sql` buffer that owns its connection, active execution, and retained result history |
| 2 | Workspace winbar | Neovim's built-in per-window bar showing the connected server, database, and current state |
| 3 | Result view | Reusable Neovim window displaying one `sqlserver-result` buffer at a time |
| 4 | Result winbar | Identifies the source query and the active execution and result-set positions |
| 5 | Column header | Real first buffer row; a non-focusable sticky copy remains visible when this row scrolls away |

A buffer owns text and plugin state; a window displays a buffer. Query and
result buffers remain tied together even when either buffer is hidden or shown
in a different window. One query execution can produce several result sets, and
each result set has its own result buffer. A retained sequence of those
executions is the query buffer's result history.

The result winbar always shows an eye icon beside the query filename: `󰈈` when
its source query is visible in the current tab, or `󰈉` when it is hidden,
including when it is open in another tab. Switching icons keeps the winbar
spacing stable.
The eye-off icon uses `SqlServerSourceHidden`, which defaults to `DiagnosticWarn`.
Override it with the normal Neovim highlight API, for example:

```lua
vim.api.nvim_set_hl(0, "SqlServerSourceHidden", { fg = "#d7a65f" })
```

`:SQLServer ShowQuery` (or `<keymap_prefix>o` from a result buffer) focuses the
source query if it is already visible. If its original window now shows another
buffer, ShowQuery switches that window back to the query and focuses it. The
other buffer stays loaded. If the original window has closed, it restores the
query opposite the preferred result split: above the results when `splitbelow`
is enabled, or below when it is disabled. The global split preference, other
windows, result buffers, and execution history are preserved.

## SQL buffer workflow

| Vim Mode | Mapping | Command | Behavior |
| --- | --- | --- | --- |
| Normal | `<keymap_prefix>n` | `NewQuery` | Open a new SQL query buffer |
| Normal | `<keymap_prefix>d` | `NewDefaultQuery` | Open a query using the `default` connection profile |
| Normal | `<keymap_prefix>e` | `EditConnections` | Edit connection profiles |
| Normal | `<keymap_prefix>c` | `Connect` | Connect the current query buffer |
| Normal | `<keymap_prefix>R` | `Reconnect` | Retry the query buffer's previous connection |
| Normal | `<keymap_prefix>q` | `Disconnect` | Disconnect the current query buffer |
| Normal | `<keymap_prefix>s` | `SwitchDatabase` | Change database on the connected server |
| Normal | `<keymap_prefix>x` | `ExecuteQuery` | Execute the statement under the cursor |
| Visual | `<keymap_prefix>x` | `ExecuteQuery` | Execute the selected text |
| Normal | `<keymap_prefix>X` | `ExecuteBuffer` | Execute the complete buffer |
| Normal | `<keymap_prefix>l` | `CancelOperation` | Cancel the active query or object script |
| Normal | `<keymap_prefix>v` | `ShowResults` | Reopen the active retained execution |
| Normal | `<keymap_prefix>f` | `Find` | Build a query for a selected database object |
| Normal | `<keymap_prefix>o` | `ObjectDefinition` | Open a selected database object's definition |
| Normal | `<keymap_prefix>b` | `ObjectExplorer` | Browse database objects in a hierarchical Snacks sidebar |
| Normal | `<keymap_prefix>r` | `RefreshCache` | Refresh object and IntelliSense metadata |
| Normal | `<keymap_prefix>a` | `Activity` | Toggle workspace activity |
| Normal | `<keymap_prefix>i` | `ConnectionInfo` | Show connection and server information |
| Normal | — | `Jobs` | Inspect read-only SQL Agent jobs and their details |
| Normal | — | `Alerts` | Inspect all visible SQL Agent alerts |

If a disconnected query is executed, the plugin attempts to use the connection
profile named `default`. Current-statement parsing is delegated to SQL Tools
Service.

The workspace winbar and activity stream show background phases such as
`Starting SQL Tools Service`, `Connecting`, `Loading database objects`,
`Executing query`, `Loading query results`, and `Rendering query results`.
Interactive prompts and object pickers do not start a timer; timing begins only
when backend work starts. Generated buffers are displayed after their contents
are ready, so the current window remains unchanged when preparation fails.

## Execution plans

Capture plans from a connected SQL query buffer:

| Command | Behavior |
| --- | --- |
| `EstimatedPlan` | Capture the statement under the cursor or current visual selection without executing SQL |
| `EstimatedPlanBuffer` | Capture the complete buffer without executing SQL |
| `ActualPlan` | Execute the statement or selection once and capture runtime plans alongside ordinary results |
| `ActualPlanBuffer` | Execute the complete buffer once with runtime plans |
| `ShowPlans` | Select and open a captured plan from the active retained execution |
| `ExportPlan` | Export the current plan, or select one from the active execution, as a `.sqlplan` file |

These commands have no default prefix mapping. Run them as
`:SQLServer EstimatedPlan`, for example, or map the corresponding functions
under `require("sqlserver").commands`. An actual capture executes the SQL,
including any writes; an estimated capture does not.
An explicit Ex range such as `:1,3SQLServer EstimatedPlan` captures those
complete lines. A visual mapping to `commands.estimated_plan` or
`commands.actual_plan` preserves the exact selection, including block mode.
SQL Server requires SHOWPLAN permission for the referenced databases.

Plan XML opens in a separate, read-only buffer with XML syntax highlighting.
Plan winbars use the same hidden-query `󰈉` indicator as result views;
`:SQLServer ShowQuery` also returns to the source from a retained plan.
`EstimatedPlan` and `EstimatedPlanBuffer` focus the first captured plan.
`ShowPlans` focuses the selected plan. Split placement follows Neovim's
`splitbelow` preference. Plan windows disable spell checking by default; use
`:setlocal spell` in a plan window to enable it.
After XML filetype settings load, the view uses Neovim's `gq` formatting
operator when `formatexpr` or `formatprg` is configured, including Neovim's
bundled XML `formatexpr` where available.
Without a configured formatter, the view shows raw XML. Formatters exposed
only through plugin commands or mappings must be connected to `formatexpr`
or `formatprg` to run automatically. Formatting applies only to the view;
snapshots and `.sqlplan` exports retain the original XML.
The winbar shows the source query and `Plan` or `Est. plan` on the left.
The right shows the position across all retained results and plans, followed
by the execution counter, such as `3 of 4  Execution 2/2`.
Actual capture initially shows ordinary rows when available; use `ShowPlans`
or `]r`/`[r` to move between result and XML buffers.
`NextExecution`/`PreviousExecution` also work from a plan buffer.
Plan buffers use the configured result shortcuts for next/previous execution,
returning to the source query, and removing the current buffer. The result
export shortcut (`<keymap_prefix>s`) exports the plan instead. WhichKey shows
these plan actions rather than query commands or table-cell actions. XML cursor
movement is unchanged; table-cell movement and export shortcuts do not apply.

An estimated document may contain multiple statements. Actual plans can
arrive as separate documents per executed statement, and each is selectable.
Some statements, such as PRINT and trivial constant SELECTs, may produce no
actual plan. A no-plan outcome is reported separately from permission or
retrieval errors; server messages remain in Activity.

Plans share the source buffer's bounded `results.history_limit` with table
results, including executions containing only plans. They remain viewable and
saveable after a new query replaces service-side results or the connection
is disconnected. Removing a plan buffer, evicting its execution, or deleting
the source clears its retained view.

`ExportPlan` suggests a filename using the source query, plan kind, and plan
number, such as `report-actual-plan-1.sqlplan`. Unnamed or unavailable sources
use `query` as the filename stem. It confirms replacement
of an existing file. Export writes the original captured XML as UTF-8 without
formatting, table serialization, or truncation, and never reruns SQL.
The notification shows the exported filename; `:messages` records the full
destination path.
Retrieval uses `timeouts.export`; query execution uses `timeouts.query`.
`CancelOperation` cancels execution or plan collection.

Operator trees, graphical viewing, and comparison are planned for 1.2.0.

## SQL Agent Jobs

Open `:SQLServer ObjectExplorer` from a connected SQL buffer and expand
`SQL Server Agent → Jobs`. `:SQLServer Jobs` opens the same explorer and
focuses the Jobs branch. Both commands require Snacks with its picker enabled.
The Agent branch sits under the server, beside Databases, even when the query
buffer is connected to a user database.

Expand Jobs to load the job list, then press `<CR>` on a job to open its
inspector. The scrollable Job Properties window has Overview, Steps,
Schedules, and Linked alerts sections. Press `1`–`4` or `h`/`l` to switch
sections, `[`/`]` to move between entries, and `q` to return to Object
Explorer. Property names are muted, entry headings have an accent color, and
status values are colored. Press `K` on a job and choose **View history** to
filter runs.
Press `<CR>` on a run to close the picker and read its step messages in a
scrollable float. Field names are muted, step headings have an accent color,
and run and step outcomes are colored. `q` returns to Object Explorer. A
never-run job reports `No history` and stays in Object Explorer.

Enabled and disabled jobs use `󰄬` and `󰅙`; unknown state uses `?`. The icons
can be colored through `SqlServerJobEnabled`, `SqlServerJobDisabled`, and
`SqlServerJobUnknown`. A second icon shows the current execution state:
running, waiting, suspended, or idle. Its colors use `SqlServerJobRunning`,
`SqlServerJobWaiting`, `SqlServerJobSuspended`, and `SqlServerJobIdle`.
The properties window uses those same groups for status values and
`SqlServerJobPropertyLabel` and `SqlServerJobPropertyHeading` for field names
and entry headings. The run window uses `SqlServerJobHistoryLabel` and
`SqlServerJobHistoryHeading` for field names and step headings;
outcomes use Neovim's diagnostic status colors.

Press `K` on SQL Server Agent, Jobs, or a job for contextual read-only
actions. Press `r` on Jobs to refresh the list, or on a job to refresh its
details. Existing content remains visible if a refresh fails. Empty,
unavailable-Agent, permission, timeout, and request-failure states are shown
when the service provides enough evidence to distinguish them. No mutating
Agent actions are available.

`:SQLServer Alerts` focuses the sibling Alerts branch. Expand it to list all
visible alerts, including alerts without a job. Press `<CR>` on an alert to
inspect its enabled state, type, trigger condition, associated job, and
available occurrence and response details. `K` offers inspection, refresh,
and copying its name. `r` refreshes the list or selected alert; open alert
properties remain visible during a pending or failed refresh. `q` closes the
properties window. Listing resources does not establish Agent service status.

The equivalent `list_jobs`, `job_details`, and `list_alerts` callback APIs
work without Snacks; see the [public API](public-api.md#sql-agent-jobs).

## Result view workflow

Every SQL source buffer retains its own recent successful executions in memory.
Each execution can contain one or more `sqlserver-result` buffers, displayed in
a reusable results window. Unless noted otherwise, these mappings run from a
result buffer:

<p align="center">
  <img src="assets/result-cell-navigation.png" alt="Result view with semantic cell navigation" width="1000">
</p>

Column headers use colored Nerd Font icons to identify text, number, boolean,
temporal, JSON, UUID, binary, and unknown SQL type families. These icons are
display-only: column names, copied values, and exported data remain unchanged.
Nullable columns add a compact `ˀ` marker beside the type icon.
Disable or customize them with `results.column_icons`. When spell checking is
enabled, result values remain checked while the column header is excluded.

| Vim Mode | Mapping | Command | Behavior |
| --- | --- | --- | --- |
| Normal | `h` / `l` | — | Move to the previous or next cell, wrapping between columns |
| Normal | `j` / `k` | — | Move within the same column on the next or previous row |
| Normal | `]r` | `NextResult` | Show the next result set in the execution |
| Normal | `[r` | `PreviousResult` | Show the previous result set in the execution |
| Normal | `<keymap_prefix>n` | `NextExecution` | Show the next retained execution |
| Normal | `<keymap_prefix>p` | `PreviousExecution` | Show the previous retained execution |
| Normal | `<keymap_prefix>o` | `ShowQuery` | Focus or restore the source query |
| Normal, Visual | `]c` | — | Move to the next result column |
| Normal, Visual | `[c` | — | Move to the previous result column |
| Normal | `i` / `<CR>` | `EditData` | Edit a cell in place. Enter inspects read-only cells |
| Normal | `<keymap_prefix>v` | `InspectCell` | Inspect the selected cell in a focused float |
| Normal | `<keymap_prefix>V` | `InspectCellBuffer` | Open the selected cell in a regular read-only buffer |
| Normal | — | `InspectCellXml` / `InspectCellJson` | Inspect with an explicit XML or JSON filetype |
| Normal | `K` | — | Inspect column metadata or show actions while editing |
| Normal | `<keymap_prefix>y` | `CopyResults` | Copy the current result set with headers as HTML and TSV |
| Normal | `<keymap_prefix>Y` | `CopyExecutionResults` | Copy all result sets from this execution as HTML and TSV |
| Normal | `yic` | `CopyResultCell` | Yank the complete value under the cursor |
| Normal | `<keymap_prefix>d` | `RemoveResult` | Remove the current result after confirmation |
| Normal | `<keymap_prefix>s` | `ExportQueryResults` | Export the complete result set |
| Visual | `<keymap_prefix>s` | `ExportQueryResults` | Export the selected rows and columns |
| Visual | `<keymap_prefix>y` | — | Copy the selected cells with headers as HTML and TSV |
| Normal | `vic` | — | Select the current cell's rendered contents |

Normal-mode cell motions accept Vim counts, keep the current column while
moving between rows, and skip the rendered header divider. Vertical movement
stops at the header or final data row; horizontal movement wraps to match
`[c` and `]c`. Visual-mode `h`, `j`, `k`, and `l` retain native text selection;
use Visual `[c` and `]c` to jump between columns while selecting cells. Arrow
keys retain native character and line movement. Set
`results.cell_navigation = false` to leave Normal-mode `h`, `j`, `k`, and `l`
unmapped.

`yic` reads from the result model, so it preserves complete multiline values
even when the displayed cell is truncated. It follows normal Vim register
selection: use `"+yic` for the system clipboard, `"*yic` for the primary
selection, or a prefix such as `"ayic` for a named register. Plain `yic` uses
the unnamed register and follows the user's `clipboard` option.

Use `<keymap_prefix>v` or `:SQLServer InspectCell` to inspect any cell in a
read-only float. Enter also inspects cells that cannot be edited. Use normal text movement and scrolling; `q` or Escape closes
it and restores the originating cell when that result window still exists.
`<keymap_prefix>o` opens the same value in a regular buffer, preserving its current presentation
and cursor. From the results grid, use `<keymap_prefix>V` or
`:SQLServer InspectCellBuffer` to open directly in a regular buffer. Both paths
use `open_results_in`, including custom presenters and Vim split direction preferences. These listed
buffers remain available after closing their window; `q` or Escape deletes
them. If presentation reuses an existing window, closing restores its previous
buffer and view instead of closing that window. Both views support normal
Visual selection and yank commands.
The title shows the column and row. Use `:SQLServer CellInfo`
for the source query, execution, result, full status, and key reference.
A status line appears only for NULL/empty values, availability warnings, or
formatting/validation problems.
The float sizes to the displayed content, including wrapped lines, with a
minimum viewport of 72 columns by 8 rows when space permits. It grows to at
most 90% of the editor width and available height, including its border, and
stays above the command area when resizing. Larger values scroll within that
limit. It closes when its result or source is removed from retained history. Regular cell buffers follow the same ownership.
Spell checking is disabled in both views.

Inside either cell view, the plugin-prefix menu shows only cell actions: `f`
toggles raw/formatted when available and `o` opens a float in a regular buffer.
Native Vim keys remain
unmapped except `q` and Escape for closing. Without a configured prefix, use
`:SQLServer ToggleCellFormat`, `:SQLServer OpenCellBuffer`,
`:SQLServer CellInfo`, and `:SQLServer CloseCellInspector`.

Ordinary values use `text`. Native XML/JSON metadata selects the corresponding
filetype; valid JSON objects and arrays in text columns are detected. Text that
looks like XML, malformed JSON, and ambiguous JSON scalars remain plain text.
The service's first-row JSON hint does not force later text cells to use JSON.
Use `:SQLServer InspectCellXml` or `:SQLServer InspectCellJson` to select a
format explicitly. XML validation is left to configured tools; malformed XML
remains accessible as raw content.

XML/JSON presentation uses the buffer's configured `formatexpr` or `formatprg`
through Neovim's formatting operator. No formatter is required. A failed
formatter restores raw content; `<keymap_prefix>f` toggles between the original and the cached
formatted display in either view without rerunning the formatter. Use `yic`
from the results grid to copy the complete original, including Unicode,
newlines, and trailing newlines, regardless of presentation. SQL NULL has no
textual original and produces feedback instead of copying a misleading string; empty strings
copy as empty strings, and explicit JSON `null` remains distinct from SQL NULL.

Grid clipping (`max_cell_width`) colors only the trailing `…` warning marker
and does not clip retained values. The pinned
service's storage limits are separate: long text and binary default to 65,535
UTF-16 code units / bytes, and native XML to 2,097,152 UTF-16 code units. Values
at those limits are conservatively marked potentially truncated, including
values whose actual length happens to equal the limit. Discarded content cannot
be recovered through the service's stored results. Copying a complete original
is refused for these values. Top-level `FOR JSON` / `FOR XML` text results join
multiple stored chunks and can exceed these scalar limits while remaining
complete. Custom limits small enough to clip individual chunks still produce
a warning. Native `FOR XML TYPE` values retain the scalar XML limit.
`FOR JSON` documents retain JSON filetype above the 1 MiB detection limit,
with explicit feedback that validation and formatting were skipped.
Inspection never executes SQL or fetches an
expired locator; complete retained values work after newer queries and
disconnects. Binary inspection shows the service's representation (usually
hex), without decoding bytes. Inspection is limited to 8 MiB per value and
formatting/JSON validation to 1 MiB, with explicit feedback when skipped.

In contrast, `vic` selects only the rendered text, without column padding or
separators; an empty cell selects its first padding space because Visual mode
cannot represent a zero-width selection. The result buffer remains read-only,
so `vic` is for selection, not editing.

The default `true` value is equivalent to `{ wrap = true }`; use
`results.cell_navigation = { wrap = false }` to stop `h`, `l`, `[c`, and `]c`
at the first and last columns instead.

Set `results.highlight_current_cell = true` to highlight the current semantic
cell, including header cells. The opt-in highlight is hidden during Visual mode
so it does not obscure the selected range. It includes the padding beside each
cell while leaving the vertical separators unhighlighted. By default,
`SqlServerResultCurrentCell` links to `Search`; customize it through the normal
Neovim highlight API:

```lua
vim.api.nvim_set_hl(0, "SqlServerResultCurrentCell", { link = "CursorColumn" })
```

For a more subdued highlight, link it to `CursorColumn`. Some color schemes
give `CursorColumn` and `CursorLine` the same background, which makes that
combination indistinguishable while result row highlighting is enabled.
Result windows disable Neovim's `list` option so alignment padding does not
appear as trailing-whitespace markers; other windows retain their own setting.

### Edit Data

Move to a result cell and press `i` or Enter to edit it. You can also start
with `o`, `yy`, `dd`, `X`, `p`, or a Visual selection. The first edit starts an isolated
SQL Tools Service session in the existing results grid. Use `:SQLServer EditData` to start
the session without changing a value.

The source query must still use the connection and database that produced
the result. The service reruns the retained SELECT. If the selected row
changes, check the refreshed data and repeat the action on the intended row.

This query can open Edit Data when `ID` is the table's primary key.

```sql
SELECT ID, Name, Age FROM dbo.Person WHERE ID = 1;
```

Edit Data supports a single SELECT with named columns from one user table in
the current database. Optional WHERE filters may compare direct columns and
literal values. ORDER BY may reference direct columns. Use brackets around
identifiers that need delimiters, and match the spelling in FROM when
qualifying a column. Edit Data reports an eligibility error for wildcards,
TOP, DISTINCT, aliases, computed projections, joins, subqueries, hints, and
multiple statements or result sets.

The results winbar counts pending rows. The grid reserves space for row
markers from the start so columns stay aligned while editing. A `~` marks
an update, `+` marks an insert, and `−` marks a deletion.
Changed cells are highlighted and deleted values appear struck through.

| Key | Action |
| --- | --- |
| `h` / `l` or Shift-Tab / Tab | Move between cells |
| `j` / `k` | Move between rows |
| `i` or Enter | Edit the current value in place |
| `o` | Append a row and edit its first writable cell |
| `yy` | Duplicate a row, leaving generated columns and primary keys for the service or user to supply |
| `p` | Paste tab-separated values from the system clipboard starting at this cell |
| `dd` | Mark an unchanged row for deletion or discard a new row |
| `X` | Set a nullable cell to SQL NULL |
| Visual `c` | Enter one value for all selected cells |
| Visual `X` | Set all selected nullable cells to SQL NULL |
| Visual `d` | Mark all selected rows for deletion |
| `u` / Ctrl-R | Undo or redo one staged action, including a whole paste or selection |
| `K` | Open actions, including reverting a cell or an entire row |
| `gs` or Ctrl-S | Generate and review SQL |
| `q` | Leave editing and restore the original results. Confirm before discarding pending changes |

While editing a value, use Ctrl-U to clear the text before the cursor.
Enter stages the value and Esc cancels the cell edit. Tab and Shift-Tab
stage it and continue editing in the adjacent column.

To change a column across two rows, move to the first cell, press `vj`
then `c`, type the new value and press Enter. Visual edits use the rectangle
between the first and last selected cells. Visual `d` affects whole rows.
Undo the existing changes on a row before marking it for deletion.

For spreadsheet paste, copy a rectangle **without headers**. Press `p` on
the upper-left destination cell. Use a named register such as `"ap` to
paste from register `a`. Quoted tabs, line breaks and escaped quotes are
supported. An empty field is empty text and `NULL` is literal text. Use
`X` for a database null. Paste can append rows beyond the last result
when all rows are displayed. It rejects uneven rows, read-only targets
and values extending past the final column.

Duplicate copies the complete writable non-key values. If the table
uses a manually assigned key, fill in the new key before review.
Ctrl-R replays an undone gesture until you stage another change.

Cell inspection, `yic`, and Visual-mode copying use the displayed values.
Full-result copies and exports use the original execution. Close the edit
session before exporting a Visual selection from the original result.

A declared primary key must be present in the fresh results to update or delete
existing rows. The pinned service cannot reliably script `decimal`, `numeric`,
`money`, `smallmoney`, or `datetimeoffset` key values. Inserts remain available
when the service supports them.

Press `gs` to review the generated statements in a read-only popup. The
title shows the change count, database, schema, and table. The popup
has no connection, winbar, or results of its own. Press `q` to go
back with your edits staged. To change a value, edit it in the grid and
open a new review.

**Ctrl-S in the review writes to the database.** Apply rechecks the source
connection, target table, and declared primary key, then sends the reviewed
statements together in one transaction on an isolated connection. Each
statement must affect exactly one row. Before updating or deleting, the
plugin locks the matching rows and compares the selected columns against
their values when editing began. If a row was removed or a value changed,
nothing is applied. Rerun the query and review the latest data.

This check uses complete values returned by SQL Tools Service. It cannot
detect changes confined to omitted columns. Include a `rowversion` column
in the SELECT when available to detect changes anywhere in a row.

After a commit the plugin clears staged edits and reruns the retained
SELECT in the same result buffer. A refresh failure does not undo the
commit. Rerun the query to see the latest data. If SQL Server rolls back
the batch, correct the staged changes and review again. If the outcome
cannot be confirmed, check the database and rerun the query before retrying.

<p align="center">
  <img src="assets/edit-data-review.png" alt="Review of four updates and one duplicate in InventoryDemo.dbo.TrailStock" width="1000">
</p>

SQL Tools Service can script an explicit SQL NULL in a text column as an
empty string. Edit Data rejects that script and keeps the changes staged so
you can revert the affected cell before trying again.

Use `:SQLServer CancelEditData` to cancel script generation and keep pending
changes. Press `q` in the grid or run `:SQLServer CloseEditData` to close
the session. With pending edits, choose **Keep editing** or **Discard changes**. See the [Edit Data Lua API](public-api.md#edit-data) for
automation.

### Result history

Executing again activates a new execution without deleting older result
buffers. `results.history_limit` controls how many executions are retained for
each source buffer. Deleting the source buffer discards its complete history.

### Result winbar

The result winbar identifies the source SQL buffer and shows the current
execution, result-set position, row count, and elapsed time reported by SQL
Tools Service. For example, `query.sql  42 rows  38 ms` appears on the left,
while `1 of 2  Execution 2/4` stays anchored on the right. This position counts
both table results and plans when an execution contains both. A limited result
uses `100 of 10,000 rows` to distinguish displayed rows from the complete row
count. The time belongs to the SQL batch that produced the result, so results
from the same batch show the same time.

### Removing results

Removing a result selects the nearest remaining result. Removing the final
result in an execution removes that execution; removing the final retained
result also closes the results view.

### Columns and sticky header

Column inspection displays compact types such as `varchar(100) NULL` or
`decimal(12, 2) NOT NULL`, plus source-object metadata when SQL Tools Service
provides it. The sticky header keeps column names visible while scrolling and
can be disabled with `results.sticky_header = false`.

### Copying and exporting

In a result grid, run `:SQLServer CopyResults` or press `<keymap_prefix>y`
in Normal mode to copy the current result set. In Visual mode, the same
mapping copies only the selected cells. Both include column headers and
use stored values even when the grid clips the displayed text.

To copy every retained result set from the same execution, run
`:SQLServer CopyExecutionResults` or press `<keymap_prefix>Y` in Normal mode
from any of its grids. Tables appear in execution order with headings
such as **Result Set 1** and **Result Set 2**. Each table includes its own
column headers, even when it has no rows. TSV separates tables with a
blank line. Removed results, execution plans, and messages are excluded.

One clipboard item contains rich HTML and plain text with
tab-separated values (TSV). The receiving app chooses the format.
Use **Paste as plain text** in a rich-text prompt to request TSV.
Fields containing tabs, quotes, or line breaks are enclosed in double
quotes, with embedded quotes doubled.

macOS and Windows use the system clipboard directly. On Linux, install
and start [CopyQ](https://copyq.readthedocs.io/en/latest/scripting-api.html#copy)
for both formats. Without CopyQ installed, `wl-copy` or `xclip` copies
TSV only. The notification reports which formats were copied.

When a result exceeds `results.max_rows`, both commands read the remaining
rows from SQL Tools Service without rerunning SQL. If any required rows
are unavailable, the entire copy stops and leaves the clipboard unchanged.
The clipboard helper runs asynchronously. Wait for the copy notification
before pasting or starting another result copy. The default write timeout
is 10 seconds. Set `timeouts.clipboard` in milliseconds or use `false` to
disable it. The timeout starts after formatting.

There is no plugin size limit. Both formats must fit in memory and on
the system clipboard. If a write fails or times out, the previous
clipboard contents may already have changed. For very large results,
select fewer rows or use `:SQLServer ExportQueryResults`.

CSV, JSON, and XML exports open as modified, unsaved buffers. Edit them if
needed and use Neovim's normal `:write` command to save them. Binary Excel
`.xlsx` exports ask for a destination and write directly. Visual exports use
the rectangular range covered by the selection; linewise selections include
every column. Result mappings that use `keymap_prefix` are omitted when no
prefix is configured. Export progress covers SQL Tools Service serialization
and buffer preparation; successful text exports rely on the opened buffer and
do not produce an additional notification.

### Limits and value fidelity

When the configured row limit is reached, the buffer reports how many rows are
shown. Cell-width truncation affects only the rendered table. Database `NULL`
remains distinct from the string `"NULL"`, and Unicode, decimal, datetime,
binary, and invariant-culture values are preserved when SQL Tools Service
provides them.

### SQL errors and batches

Successful result sets are retained when another batch raises an error. Empty
result slots from failed batches are omitted, but surviving buffer names retain
their execution ordinal; if the first batch fails and the second succeeds, the
buffer is named `results 2.sqlresult`. Every SQL Server error also produces a
Neovim error notification.

Statements without a `GO` separator execute as one SQL Server batch. A
batch-terminating error may prevent later statements from running. Use `GO` to
run later statements as independent batches; the plugin does not silently
split T-SQL because that would change variable, transaction, temporary-table,
and other batch semantics.

### Cancellation and cleanup

An intentional cancellation remains in progress until SQL Tools Service
reports completion, after which the connected buffer can execute again. A
query timeout also requests server-side cancellation but leaves the workspace
disconnected because execution state cannot be confirmed. Use `Reconnect`
before running another query.

Connection, authentication, TLS, unreachable-server, timeout, and service
failures have distinct secret-safe messages. Detailed redacted diagnostics are
retained in activity history. Deleting a SQL buffer disposes its connection;
leaving Neovim stops plugin-owned SQL Tools Service clients.

## Activity view

| Vim Mode | Mapping | Command | Behavior |
| --- | --- | --- | --- |
| Normal | `q` | — | Close the activity view |

The Activity view contains chronological plugin operations, progress, SQL
messages, warnings, and errors. Connection metadata is kept in its own view so
the activity stream remains focused on what is happening.

A mixed query outcome uses a warning state while each underlying SQL error
remains an error; an error-only execution uses the failed state.
Each activity row includes its source, such as `Object Explorer · ApplicationDb
› Tables › dbo.Person › Columns · Loading` or `Query · Query completed`,
so concurrent asynchronous work remains distinguishable. Object Explorer
activity uses tree breadcrumbs while the winbar deliberately keeps the compact
`Loading database object` status.

## Connection information

Run `:SQLServer ConnectionInfo` from a connected SQL buffer to open a reusable,
read-only view of the current connection and the server metadata reported by
SQL Tools Service.

<p align="center">
  <img src="assets/connection-information.png" alt="SQL Server Connection Information view" width="1000">
</p>

| Vim Mode | Mapping | Command | Description |
| --- | --- | --- | --- |
| Normal | `r` | — | Refresh the view from the latest workspace connection state |
| Normal | `q` | — | Close the connection information view |
| Normal | `?` | — | Show the connection information mappings |

The view includes the resolved username, server, database, SQL Server session
ID, SQL Tools Service connection ID, supported-version status, server version,
edition, engine information, and available host details. It never displays a
password, access token, or connection string. Non-applicable server fields are
omitted, empty values render as `—`, and a visible view updates when connection
state changes.

## Language features

SQL Tools Service attaches through Neovim's standard LSP client, so existing
completion, diagnostics, hover, signature-help, definition, and formatting
integrations continue to work. Neovim identifies the client as `mssql_ls` in
LSP status and health output. For example:

```lua
vim.keymap.set("n", "K", vim.lsp.buf.hover)
vim.keymap.set("n", "gd", vim.lsp.buf.definition)
vim.keymap.set("i", "<C-s>", vim.lsp.buf.signature_help)
vim.keymap.set("n", "<leader>f", function()
  vim.lsp.buf.format({ async = true })
end)
```

Schema-aware results become available after connection and IntelliSense
readiness. `:SQLServer RefreshCache` rebuilds both object and IntelliSense
metadata for the current connection.

## Object workflow

The object picker searches a snapshot of tables, views, stored procedures,
scalar functions, and table-valued functions in the connected database. Its
actions are invoked from the SQL buffer and are listed in the SQL buffer
workflow table above.

Generated table and view queries execute immediately by default. Procedure
calls are inserted but never executed automatically because they may have side
effects. Definitions use `CREATE` scripting and open in dedicated editable SQL
buffers named `<schema>.<object>.sql`. If that name is already open, choose to
use the existing visible or hidden buffer, or create a numbered buffer such as
`dbo.Person (2).sql`. A deleted buffer is generated again without a collision
prompt.
Individual-node refresh and generic `ALTER`/`DROP` actions are outside the 1.0
scope.

When `snacks.nvim` is installed with its picker enabled,
`:SQLServer ObjectExplorer` opens a persistent, lazily loaded sidebar for the
current connection. See [Object Explorer](object-explorer.md) for its hierarchy,
mappings, search and cancellation behavior, contextual actions, supported
scope, screenshot, and configuration.

## Command reference

| Command | Purpose |
| --- | --- |
| `Activity` | Toggle workspace activity |
| `ConnectionInfo` | Show connection and server information |
| `Jobs` | Inspect read-only SQL Agent jobs and their details |
| `Alerts` | Inspect all visible SQL Agent alerts |
| `Connect` | Connect the current query buffer |
| `Reconnect` | Retry the query buffer's previous connection |
| `Disconnect` | Disconnect the current query buffer |
| `ExecuteQuery` | Execute the statement under the cursor or selected text |
| `ExecuteBuffer` | Execute the complete buffer |
| `CancelOperation` | Cancel the active query or object script |
| `CancelQuery` | Compatibility alias for `CancelOperation` |
| `NewQuery` | Open a query buffer |
| `NewDefaultQuery` | Open a query using the `default` profile |
| `SwitchDatabase` | Change database on the current server |
| `Find` | Build a runnable query for a database object |
| `ObjectDefinition` | Script a database object's definition |
| `ObjectExplorer` | Browse the current database in a hierarchical Snacks sidebar |
| `RefreshCache` | Refresh metadata and IntelliSense caches |
| `EditConnections` | Edit connection profiles |
| `ExportQueryResults` | Export the current result set |
| `EditData` | Start editing in the existing results grid |
| `CancelEditData` | Cancel script generation and keep pending edits |
| `CloseEditData` | Close the edit session and discard pending edits |
| `ShowResults` | Focus or reopen the current SQL buffer's active execution |
| `NextResult` | Display the next result set |
| `PreviousResult` | Display the previous result set |
| `NextExecution` | Display the next retained execution |
| `PreviousExecution` | Display the previous retained execution |
| `RemoveResult` | Remove the current result set and any execution it leaves empty |
| `CopyResults` | Copy the current result set with headers as HTML and TSV |
| `CopyExecutionResults` | Copy all retained result sets for the current execution as HTML and TSV |
| `CopyResultCell` | Copy the complete value under the cursor from a result set |
| `BackupDatabase` | Insert a database backup command |
| `RestoreDatabase` | Insert a database restore command |

See [Configuration](configuration.md) for setup options and UI customization,
and [Public Lua API](public-api.md) for UI-independent automation.
