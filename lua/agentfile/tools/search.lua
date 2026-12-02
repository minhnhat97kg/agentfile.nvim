-- lua/agentfile/tools/search.lua
local truncate = require("agentfile.tools.truncate")
local walk = require("agentfile.tools.walk")
local confine = require("agentfile.tools.confine")

local M = {}
local uv = vim.uv or vim.loop

local DEFAULT_MAX_RESULTS = 100
local DEFAULT_MAX_LISTED = 500
local DEFAULT_MAX_FILES = 2000
local MAX_FILE_BYTES = 1024 * 1024

local function normalize_root(path)
  path = type(path) == "string" and path or "."
  if path == "" then
    path = "."
  end
  local full = vim.fn.fnamemodify(vim.fn.expand(path), ":p")
  full = full:gsub("[/\\]+$", "")
  if full == "" then
    full = "/"
  end
  return vim.fs.normalize(full)
end

local function display_path(path)
  local rel = vim.fn.fnamemodify(path, ":.")
  return rel ~= "" and rel or path
end

--- Files and directories below root matching pattern. With `confine` (a real
--- directory), anything resolving outside it, or named .env, is left out.
local function expand_glob(root, pattern, confine_root)
  if vim.fn.isdirectory(root) == 0 then
    return vim.fn.filereadable(root) == 1 and confine.allowed(root, confine_root) and { root } or {}
  end

  -- `*.lua` means "any file named *.lua below the root", matching what users
  -- expect from a search tool. Patterns with a slash are used as-is.
  if not pattern:find("[/\\]") then
    pattern = "**/" .. pattern
  end
  local ok, matcher = pcall(vim.glob.to_lpeg, pattern)
  if not ok then return {} end

  local out = {}
  for _, entry in ipairs(walk.list(root)) do
    local full = root .. "/" .. entry[1]
    if matcher:match(entry[1]) and confine.allowed(full, confine_root)
      and (vim.fn.filereadable(full) == 1 or vim.fn.isdirectory(full) == 1) then
      out[#out + 1] = full
    end
  end
  table.sort(out)
  return out
end

local function read_lines(path)
  local stat = uv.fs_stat(path)
  if not stat or stat.type ~= "file" or stat.size > MAX_FILE_BYTES then
    return nil
  end

  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local data = file:read("*a")
  file:close()
  if not data or data:find("\0", 1, true) then
    return nil
  end
  return vim.split(data, "\n", { plain = true })
end

local function result_text(header, lines, footer, context)
  local text = table.concat(lines, "\n")
  if footer and footer ~= "" then
    text = text .. "\n" .. footer
  end
  text = header .. "\n" .. text
  return truncate.text(text, {
    max_chars = truncate.budget(context and context.config),
    hint = "Narrow the pattern or path, add a glob, or lower max_results.",
  })
end

--- Run ripgrep and return compact `path:line: text` results.
local function rg_grep(pattern, args, root, cb, context)
  local max_results = math.max(1, tonumber(args.max_results) or DEFAULT_MAX_RESULTS)
  local context_lines = math.max(0, tonumber(args.context_lines) or 0)

  local cmd = {
    "rg", "--json", "--color", "never",
    "--max-columns", "300", "--max-filesize", "1M",
    "--max-count", tostring(math.max(5, math.min(50, max_results))),
  }
  if args.case_sensitive == true then
    table.insert(cmd, "-s")
  elseif args.case_sensitive == false then
    table.insert(cmd, "-i")
  else
    table.insert(cmd, "--smart-case")
  end
  if args.fixed_strings == true then
    table.insert(cmd, "-F")
  end
  if context_lines > 0 then
    table.insert(cmd, "-C")
    table.insert(cmd, tostring(context_lines))
  end
  if args.glob then
    table.insert(cmd, "-g")
    table.insert(cmd, args.glob)
  end
  table.insert(cmd, "--")
  table.insert(cmd, pattern)
  table.insert(cmd, root)

  local timeout = tonumber(args.timeout_ms) or 30000
  local ok, err = pcall(function()
    vim.system(cmd, {
      text = true,
      cwd = vim.fn.getcwd(),
      timeout = timeout,
    }, function(res)
      vim.schedule(function()
        if res.code == 1 then
          cb(true, string.format("No matches for %q in %s", pattern, display_path(root)))
          return
        end
        if res.code == 124 then
          cb(false, string.format("Error: search timed out after %dms", timeout))
          return
        end
        if res.code ~= 0 then
          local msg = (res.stderr or ""):gsub("%s+$", "")
          if msg == "" then msg = "ripgrep exited with code " .. tostring(res.code) end
          cb(false, "Error: search failed: " .. msg)
          return
        end

        local lines = {}
        local matches = 0
        local truncated = false
        for line in (res.stdout or ""):gmatch("[^\n]+") do
          local decoded_ok, data = pcall(vim.json.decode, line)
          if decoded_ok and type(data) == "table"
            and (data.type == "match" or data.type == "context") then
            local d = data.data or {}
            local path = type(d.path) == "table" and d.path.text or nil
            local lnum = tonumber(d.line_number)
            local text = type(d.lines) == "table" and d.lines.text or ""
            -- ripgrep does not follow symlinks; this also drops any path that
            -- resolves outside the confined directory or is a .env file.
            if path and lnum and confine.allowed(path, context and context.confine) then
              if data.type == "match" then
                matches = matches + 1
              end
              if matches <= max_results or data.type == "context" then
                text = text:gsub("\r?\n$", "")
                local sep = data.type == "match" and ":" or "-"
                lines[#lines + 1] = string.format("%s%s%d%s %s", display_path(path), sep, lnum, sep, text)
              else
                truncated = true
              end
            end
          end
        end

        local footer = string.format("[%d match(es)%s]", matches,
          truncated and (", truncated at " .. max_results) or "")
        cb(true, result_text("Search: " .. pattern .. " in " .. display_path(root), lines, footer, context))
      end)
    end)
  end)
  if not ok then
    cb(false, "Error: could not run ripgrep: " .. tostring(err))
  end
end

--- Fallback search used when ripgrep is not installed.
local function lua_grep(pattern, args, root, cb, context)
  local max_results = math.max(1, tonumber(args.max_results) or DEFAULT_MAX_RESULTS)
  local context_lines = math.max(0, tonumber(args.context_lines) or 0)
  local files = expand_glob(root, args.glob or "**/*", context and context.confine)
  local fixed = args.fixed_strings == true
  local case_sensitive = args.case_sensitive
  if case_sensitive == nil then
    case_sensitive = pattern:find("%u") ~= nil
  end

  local regex = nil
  if not fixed then
    local ok, compiled = pcall(vim.regex, (case_sensitive and "\\C" or "\\c") .. pattern)
    if not ok then
      return cb(false, "Error: invalid regex pattern: " .. tostring(compiled))
    end
    regex = compiled
  end

  local needle = case_sensitive and pattern or pattern:lower()
  local out = {}
  local matches = 0
  local scanned = 0
  local truncated = false

  for _, file in ipairs(files) do
    if scanned >= DEFAULT_MAX_FILES then
      truncated = true
      break
    end
    if vim.fn.filereadable(file) == 1 then
      scanned = scanned + 1
      local lines = read_lines(file)
      if lines then
        local shown = {}
        for i, line in ipairs(lines) do
          local hit
          if fixed then
            local haystack = case_sensitive and line or line:lower()
            hit = haystack:find(needle, 1, true) ~= nil
          else
            hit = regex:match_str(line) ~= nil
          end
          if hit then
            matches = matches + 1
            local from = math.max(1, i - context_lines)
            local to = math.min(#lines, i + context_lines)
            for j = from, to do
              if not shown[j] then
                shown[j] = true
                local sep = j == i and ":" or "-"
                out[#out + 1] = string.format("%s%s%d%s %s", display_path(file), sep, j, sep, lines[j])
              end
            end
          end
          if matches >= max_results then
            truncated = true
            break
          end
        end
      end
    end
    if matches >= max_results then
      break
    end
  end

  local footer = string.format("[%d match(es) in %d file(s)%s]",
    matches, scanned, truncated and ", truncated" or "")
  cb(true, result_text("Search: " .. pattern .. " in " .. display_path(root), out, footer, context))
end

--- List files or directories matching args.glob.
local function list_files(args, root, cb, context)
  local kind = args.type or "file"
  if kind ~= "file" and kind ~= "dir" and kind ~= "all" then
    return cb(false, "Error: type must be 'file', 'dir', or 'all'")
  end
  local max_results = math.max(1, tonumber(args.max_results) or DEFAULT_MAX_LISTED)
  local pattern = args.glob or "**/*"

  local out = {}
  for _, path in ipairs(expand_glob(root, pattern, context and context.confine)) do
    local is_dir = vim.fn.isdirectory(path) == 1
    if kind == "all" or (kind == "dir") == is_dir then
      out[#out + 1] = display_path(path)
    end
    if #out >= max_results then break end
  end

  local footer = string.format("[%d %s%s]", #out, kind == "dir" and "dir(s)" or "file(s)",
    #out >= max_results and ", truncated at " .. max_results or "")
  if #out == 0 then out = { "(no matches)" } end
  cb(true, result_text(string.format("Glob: %s in %s (%s)", pattern, display_path(root), kind), out, footer, context))
end

local KNOWN_ARGS = {
  pattern = true, glob = true, path = true, type = true, case_sensitive = true,
  fixed_strings = true, context_lines = true, max_results = true, timeout_ms = true,
}

--- One tool for both jobs: a non-empty pattern searches file contents (glob
--- filters files); without a pattern, files matching glob are listed.
---@param args table
---@param cb function(success: boolean, result: string)
---@param context? table
function M.search(args, cb, context)
  -- A misspelled key (query, text, ...) must not silently turn into "list every file".
  local unknown = {}
  for key in pairs(args) do
    if not KNOWN_ARGS[key] then unknown[#unknown + 1] = tostring(key) end
  end
  if #unknown > 0 then
    table.sort(unknown)
    return cb(false, "Error: unknown argument '" .. unknown[1] .. "' for @search. "
      .. 'Use pattern (regex for file contents), glob, path, e.g. @search({"pattern": "login", "glob": "*.lua"}).')
  end
  if context and context.confine then
    local why = confine.refuse_path(args.path or ".", context.confine) or confine.refuse_glob(args.glob)
    if why then return cb(false, "Error: " .. why) end
  end
  local root = normalize_root(args.path)
  if vim.fn.isdirectory(root) == 0 and vim.fn.filereadable(root) == 0 then
    return cb(false, "Error: search path not found: " .. tostring(args.path))
  end

  args = vim.tbl_extend("force", args, {})
  if type(args.glob) ~= "string" or args.glob == "" then args.glob = nil end
  local pattern = args.pattern
  if type(pattern) ~= "string" or pattern == "" then
    return list_files(args, root, cb, context)
  elseif vim.fn.executable("rg") == 1 then
    return rg_grep(pattern, args, root, cb, context)
  end
  return lua_grep(pattern, args, root, cb, context)
end

return M
