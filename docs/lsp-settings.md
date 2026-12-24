# SQL Tools Service settings

Pass these settings in `lsp_settings` when calling `setup()`. The plugin
merges them with its [defaults](configuration.md#defaults) and sends the
result to SQL Tools Service. The examples below cover selected
[service settings](https://github.com/microsoft/sqltoolsservice/blob/6.0.20261214.1/src/Microsoft.SqlTools.ServiceLayer/SqlContext/SqlToolsSettingsValues.cs).

## Formatting and query defaults

The managed release uses ScriptDom for both document and range formatting.
Move `format.keywordCasing` to `format.options.keywordCasing`. The old flat
formatter fields and `enablePreviewFormatter` no longer control LSP
formatting. Keyword casing also affects IntelliSense suggestions. See
[ScriptDom options](https://github.com/microsoft/sqltoolsservice/blob/6.0.20261214.1/src/Microsoft.SqlTools.LanguageService/Formatter/SqlFormatterOptions.cs)
for the full list.

SQLCMD mode stays off by default. The plugin omits the per-request
`sqlCmdMode` override, so execution follows `query.isSqlCmdMode`.

The service displays and exports `uniqueidentifier` values in uppercase by
default. In the highlighted Orders row, `OriginalText` keeps the lowercase
`varchar` value. Casting it to `uniqueidentifier` produces the uppercase
GUID shown in `Identifier`.

<p align="center">
  <img src="assets/uniqueidentifier-casing.png" alt="ScriptDom-formatted SQL above a result grid comparing original text and uppercase GUIDs" width="1000">
</p>

To use lowercase keywords and GUIDs, set the following options.

```lua
require("sqlserver").setup({
  lsp_settings = {
    format = { options = { keywordCasing = "Lowercase" } },
    query = { displayUniqueIdentifierInUppercase = false },
  },
})
```

## Settings reference

```lua
return {
 --- Detailed IntelliSense settings
 intelliSense = {
  --- A flag determining if IntelliSense is enabled
  enableIntellisense = true,

  --- A flag determining if suggestions are enabled
  enableSuggestions = true,

  --- A flag determining if built-in suggestions should be lowercase
  lowerCaseSuggestions = false,

  --- A flag determining if diagnostics are enabled
  enableErrorChecking = true,

  --- A flag determining if quick info is enabled
  enableQuickInfo = true,
 },
 query = {
  --- The configured batch separator
  batchSeparator = "GO",

  --- Maximum number of characters to store in temp file for long character fields and binary fields
  maxCharsToStore = 65535,

  --- Maximum number of characters to store in temp file for XML columns
  maxXmlCharsToStore = 2097152,

  --- Options for returning execution plans when executing queries
  executionPlanOptions = {
   --- Setting to return the actual execution plan as XML
   includeActualExecutionPlanXml = false,

   --- Setting to return the estimated execution plan as XML
   includeEstimatedExecutionPlanXml = false,
  },

  --- Determines if bit columns will be rendered as "1"/"0" or "true"/"false"
  displayBitAsNumber = true,

  rowCount = 0,
  textSize = 2147483647,
  executionTimeout = 0,
  noCount = false,
  noExec = false,
  parseOnly = false,
  arithAbort = true,

  --- Whether NULL concatenation yields NULL
  concatNullYieldsNull = true,

  statisticsTime = false,
  statisticsIO = false,
  xactAbortOn = false,

  --- Transaction isolation level for query execution
  --- Possible values: "READ UNCOMMITTED", "READ COMMITTED", "REPEATABLE READ", "SNAPSHOT", "SERIALIZABLE"
  transactionIsolationLevel = "READ UNCOMMITTED",

  --- Deadlock priority level
  --- Possible values: "LOW", "NORMAL", "HIGH"
  deadlockPriority = "Normal",

  lockTimeout = -1,
  queryGovernorCostLimit = 0,

  ansiDefaults = false,
  quotedIdentifier = true,
  ansiNullDefaultOn = true,
  implicitTransactions = false,
  cursorCloseOnCommit = false,
  ansiPadding = true,
  ansiWarnings = true,
  ansiNulls = true,

  --- Setting to return the actual execution plan as XML
  includeActualExecutionPlanXml = false,

  --- Setting to return the estimated execution plan as XML
  includeEstimatedExecutionPlanXml = false,

  isSqlCmdMode = false,
  displayUniqueIdentifierInUppercase = true,

  --- Whether Always Encrypted Parameterization is enabled
  isAlwaysEncryptedParameterizationEnabled = false,
 },

 format = {
  options = {
   --- Possible values are "Uppercase", "Lowercase" and "PascalCase".
   keywordCasing = "Uppercase",
   multilineSelectElementsList = true,
   alignColumnDefinitionFields = true,
  },
 },

 --- SQL Tools Service settings used while loading Object Explorer nodes.
 objectExplorer = {
  --- Number of seconds to wait before fail create session request with timeout error
  createSessionTimeout = 45,

  --- Number of seconds to wait before fail expand request with timeout error
  expandTimeout = 45,

  --- Moves Schema to the top level of OE and then move schema-bound nodes under it
  groupBySchema = false,
 },

 --- NOTE: This plugin has no table designer yet so the
 --- following options will have no effect!
 tableDesigner = {
  --- Whether the database model should be preloaded to make the initial launch quicker
  preloadDatabaseModel = false,

  --- Whether the table designer should allow disabling and re-enabling DDL triggers during publish
  allowDisableAndReenableDdlTriggers = true,
 },

 piiLogging = false,
}
```
