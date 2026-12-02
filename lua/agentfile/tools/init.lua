-- lua/agentfile/tools/init.lua
local fs = require("agentfile.tools.fs")
local shell = require("agentfile.tools.shell")
local search = require("agentfile.tools.search")

local M = {}

local registry = {}

--- Register a tool in the registry
---@param name string
---@param spec table # { description: string, parameters: table, is_dangerous: boolean, run: function(args, cb), hidden?: boolean }
function M.register(name, spec)
  registry[name] = spec
end

--- Get a registered tool spec
---@param name string
---@return table|nil
function M.get(name)
  return registry[name]
end

--- Whether a tool requires approval (writes files, runs commands, ...).
---@param name string
---@return boolean
function M.is_dangerous(name)
  local spec = registry[name]
  return spec ~= nil and spec.is_dangerous == true
end

--- Enforce a safe tool batch policy.
---
--- Read-only calls may be batched, but at most one file-modifying/command call
--- per turn. A batch that silently runs two edits is hard to audit and easy to
--- apply in the wrong order; asking the model to split the turn keeps the
--- transcript honest.
---@param calls table[] # { name = string, ... }
---@return boolean ok, string|nil error
function M.validate_batch(calls)
  local dangerous = {}
  local has_done = false
  for _, call in ipairs(calls or {}) do
    if call.name == "done" then
      has_done = true
    end
    if M.is_dangerous(call.name) then
      dangerous[#dangerous + 1] = call.name
    end
  end

  if has_done and #calls > 1 then
    return false, "@done must be the only tool call in its turn."
  end
  if #dangerous > 1 then
    return false, string.format(
      "Only one file-modifying or command tool is allowed per turn; got %d (%s). "
        .. "Run the first one, inspect its result, then continue.",
      #dangerous, table.concat(dangerous, ", ")
    )
  end
  return true, nil
end

--- Render one registry entry as a compact prompt line.
---@param name string
---@param spec table
---@return string
local function schema_line(name, spec)
  local params = {}
  for param, desc in pairs(spec.parameters or {}) do
    params[#params + 1] = string.format("%s (%s)", param, tostring(desc))
  end
  table.sort(params)
  local param_text = #params > 0 and table.concat(params, ", ") or "none"
  local line = string.format("- @%s: %s\n  params: %s", name, spec.description or "", param_text)
  if spec.example then
    line = line .. "\n  Example: " .. spec.example
  end
  return line
end

--- Generate system prompt documentation for requested skills/tools
---@param skill_names? string[]
---@return string
function M.get_schema_prompt(skill_names)
  local list = {}
  local requested_set = nil
  if skill_names and #skill_names > 0 then
    requested_set = {}
    for _, name in ipairs(skill_names) do
      requested_set[name] = true
    end
  end

  for name, spec in pairs(registry) do
    if not spec.hidden and (not requested_set or requested_set[name]) then
      table.insert(list, schema_line(name, spec))
    end
  end

  table.sort(list)

  return [[AVAILABLE TOOLS:
]] .. table.concat(list, "\n") .. [[

TOOL CALLING RULES:
1. Start a line with @tool_name({"param": "value"}). No code fences or quotes around it; the closing ")" is required.
2. Call tools yourself; never ask the user to run commands.
3. Several read-only calls per turn are fine; at most ONE @write_file, @edit_file or @run_command per turn.
4. If a tool fails, read the error and change your approach; never repeat the same failing call.
5. For multi-line text use a heredoc instead of JSON escapes. The body is the content (write_file), the replacement (edit_file) or the command (run_command):
   @write_file({"path": "src/main.go"}) <<'EOF'
   package main
   EOF
6. Answer questions in plain text. Call @done({"summary": "..."}) alone, only after you changed files or ran commands.]]
end

--- Execute a tool by name
---@param name string
---@param args table
---@param cb function(success: boolean, result: string)
---@param context? table # execution context, e.g. active chat path
function M.execute(name, args, cb, context)
  local spec = registry[name]
  if not spec then
    return cb(false, "Error: Unknown tool @" .. tostring(name))
  end

  local ok, err = pcall(spec.run, args, cb, context)
  if not ok then
    cb(false, "Execution error: " .. tostring(err))
  end
end

-- Register built-in tools
M.register("read_file", {
  description = "Read file contents with optional start_line and end_line",
  parameters = { path = "string", start_line = "number (optional)", end_line = "number (optional)" },
  example = '@read_file({"path": "src/main.rs", "start_line": 1, "end_line": 50})',
  is_dangerous = false,
  run = fs.read_file
})

M.register("write_file", {
  description = "Write full content to a file. Prefer a heredoc body for multi-line content: @write_file({\"path\": \"x\"}) <<'EOF' ... EOF",
  parameters = { path = "string", content = "string (or heredoc body)" },
  example = '@write_file({"path": "notes.txt", "content": "Hello World\\nSecond line"})',
  is_dangerous = true,
  run = fs.write_file
})

M.register("edit_file", {
  description = "Replace target substring with replacement. Target must be unique unless occurrence/replace_all is given; otherwise prefer write_file. Multi-line replacement: @edit_file({\"path\":\"x\",\"target\":\"old\"}) <<'EOF' ... EOF",
  parameters = { path = "string", target = "string", replacement = "string (or heredoc body)", occurrence = "number (optional, 1-based)", replace_all = "boolean (optional)" },
  example = '@edit_file({"path": "config.json", "target": "\\"debug\\": false", "replacement": "\\"debug\\": true"})',
  is_dangerous = true,
  run = fs.edit_file
})

M.register("list_files", {
  description = "List directory entries with paths ready to use in read_file/list_files; use recursive=true to walk a small tree",
  parameters = {
    path = "string (optional, defaults to .)",
    recursive = "boolean (optional, default false)",
    max_depth = "number (optional, default 3)",
    max_entries = "number (optional, default 500)",
  },
  example = '@list_files({"path": ".", "recursive": true, "max_depth": 2})',
  is_dangerous = false,
  run = fs.list_files
})

M.register("search", {
  description = "Search file contents with a regex (pattern), or list files by glob when pattern is omitted. Results are path:line: text",
  parameters = {
    pattern = "string (optional; regex, omit to list files)",
    glob = "string (optional, e.g. *.lua)",
    path = "string (optional, defaults to .)",
    fixed_strings = "boolean (optional, literal text)",
    context_lines = "number (optional)",
    max_results = "number (optional, default 100)",
  },
  example = '@search({"pattern": "tool_calls", "path": "lua", "glob": "*.lua"})',
  is_dangerous = false,
  run = search.search
})

M.register("run_command", {
  description = "Run a shell command and capture stdout/stderr. Multi-line script: @run_command <<'EOF' ... EOF",
  parameters = {
    command = "string (or heredoc body)",
    cwd = "string (optional)",
    timeout_ms = "number (optional, default 120000)",
  },
  example = '@run_command({"command": "cargo test"})',
  is_dangerous = true,
  run = shell.run_command
})

M.register("done", {
  description = "Mark the work complete, alone, after you changed files or ran commands. Never use it to answer a question",
  parameters = { summary = "string (optional, what changed and how it was verified)" },
  example = '@done({"summary": "Fixed the parser and ran the test suite."})',
  is_dangerous = false,
  run = function(args, cb)
    local summary = tostring(args.summary or "")
    cb(true, summary ~= "" and summary or "Task marked complete.")
  end
})

return M
