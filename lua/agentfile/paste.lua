-- lua/agentfile/paste.lua
-- Pasted context: files, selections, LSP diagnostics and git diff sent into the chat.
local tool_result = require("agentfile.tool_result")
local transcript = require("agentfile.transcript")
local chat = require("agentfile.chat")
local append_chat_lines = transcript.append_chat_lines

local function facade()
  return require("agentfile")
end

local M = {}

local MAX_SELECTION_LINES = 200

local MAX_CONTEXT_LINES = 200

local MAX_CONTEXT_FILES = 20

local MAX_CONTEXT_BYTES = 512 * 1024

--- Build a fenced snippet for a file/context entry.
---@param display string
---@param ft string
---@param lines string[]
---@param truncated? boolean
---@return string[]
local function make_file_snippet(display, ft, lines, truncated)
  local lang = (ft or ""):match("^[^%.]+") or "text"
  if lang == "" then
    lang = "text"
  end

  local header = string.format("File: `%s`", display)
  if truncated then
    header = header .. string.format(" (first %d lines)", MAX_CONTEXT_LINES)
  end

  local out = { header, "" }
  vim.list_extend(out, tool_result.context_lines(lines, lang))
  return out
end

--- Find a loaded buffer with the given full path.
---@param full_path string
---@return number|nil
local function find_buffer_by_name(full_path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_buf_get_name(buf) == full_path then
      return buf
    end
  end
  return nil
end

--- Add one or more files as context to the chat buffer.
--- With no paths, the current buffer is used (including unsaved changes).
--- Globs are supported, e.g. `require("agentfile").add_context({ "lua/**/*.lua" })`.
---@param paths? string[]|string
---@return number added
function M.add_context(paths)
  if type(paths) == "string" then
    paths = vim.split(paths, "%s+", { trimempty = true })
  end
  paths = paths or {}

  local chat_path = facade().last_chat_path or "chat.agentfile"
  local chat_full = vim.fn.fnamemodify(chat_path, ":p")
  local src_buf = vim.api.nvim_get_current_buf()

  local snippets = {}
  local skipped = {}
  local seen = {}
  local file_count = 0

  local function add_snippet(display, ft, lines)
    if file_count >= MAX_CONTEXT_FILES then
      return
    end
    if #lines > MAX_CONTEXT_LINES then
      lines = vim.list_slice(lines, 1, MAX_CONTEXT_LINES)
      vim.list_extend(snippets, make_file_snippet(display, ft, lines, true))
    else
      vim.list_extend(snippets, make_file_snippet(display, ft, lines, false))
    end
    file_count = file_count + 1
  end

  if #paths == 0 then
    -- Current buffer: include in-memory content so unsaved work is sent.
    local name = vim.api.nvim_buf_get_name(src_buf)
    if name == chat_full then
      vim.notify("[agentfile] Current buffer is already the chat buffer.", vim.log.levels.WARN)
      return 0
    end
    local display = name ~= "" and vim.fn.fnamemodify(name, ":.") or "[No Name]"
    local lines = vim.api.nvim_buf_get_lines(src_buf, 0, -1, false)
    add_snippet(display, vim.bo[src_buf].filetype, lines)
  else
    -- Expand globs
    local expanded = {}
    for _, path in ipairs(paths) do
      if path:find("[*?[]") then
        local matches = vim.fn.glob(path, false, true)
        if #matches == 0 then
          table.insert(skipped, path .. " (no matches)")
        else
          vim.list_extend(expanded, matches)
        end
      else
        table.insert(expanded, path)
      end
    end

    for _, path in ipairs(expanded) do
      if file_count >= MAX_CONTEXT_FILES then
        table.insert(skipped, string.format("(limit: only %d files)", MAX_CONTEXT_FILES))
        break
      end

      local full = vim.fn.fnamemodify(path, ":p")
      if full == chat_full then
        table.insert(skipped, path .. " (chat buffer)")
      elseif not seen[full] then
        seen[full] = true
        local display = vim.fn.fnamemodify(full, ":.")
        local size = vim.fn.getfsize(full)

        if vim.fn.filereadable(full) == 0 then
          table.insert(skipped, path .. " (not readable)")
        elseif vim.fn.isdirectory(full) == 1 then
          table.insert(skipped, path .. " (directory)")
        elseif size > MAX_CONTEXT_BYTES then
          table.insert(skipped, path .. " (larger than 512KB)")
        else
          local lines
          local src = find_buffer_by_name(full)
          if src then
            lines = vim.api.nvim_buf_get_lines(src, 0, -1, false)
          else
            lines = vim.fn.readfile(full, "", MAX_CONTEXT_LINES + 1)
          end

          if not lines then
            table.insert(skipped, path .. " (could not read)")
          elseif table.concat(lines, "\n"):find("%z") then
            table.insert(skipped, path .. " (binary file)")
          else
            local ft = vim.filetype.match({ filename = full }) or vim.fn.fnamemodify(full, ":e")
            add_snippet(display, ft, lines)
          end
        end
      end
    end
  end

  if #snippets == 0 then
    local reason = #skipped > 0 and (": " .. table.concat(skipped, ", ")) or ""
    vim.notify("[agentfile] No context files added" .. reason, vim.log.levels.WARN)
    return 0
  end

  local chat_buf = chat.open(chat_path)
  append_chat_lines(chat_buf, snippets)

  local added = file_count

  local msg = string.format("[agentfile] Added %d file(s) as context.", added)
  if #skipped > 0 then
    msg = msg .. " Skipped: " .. table.concat(skipped, ", ")
  end
  vim.notify(msg, vim.log.levels.INFO)
  return added
end

--- Add the current visual selection to the chat as a fenced snippet.
function M.send_selection()
  local src_buf = vim.api.nvim_get_current_buf()
  local start_line = vim.fn.getpos("'<")[2]
  local end_line = vim.fn.getpos("'>")[2]

  if start_line == 0 or end_line == 0 then
    vim.notify("[agentfile] No visual selection found.", vim.log.levels.WARN)
    return
  end
  if start_line > end_line then
    start_line, end_line = end_line, start_line
  end

  local total_lines = end_line - start_line + 1
  local selected = vim.api.nvim_buf_get_lines(src_buf, start_line - 1, end_line, false)

  if #selected > MAX_SELECTION_LINES then
    selected = vim.list_slice(selected, 1, MAX_SELECTION_LINES)
    table.insert(selected, string.format("... [truncated: %d more lines]", total_lines - MAX_SELECTION_LINES))
  end

  local full_name = vim.api.nvim_buf_get_name(src_buf)
  local display_name = full_name ~= "" and vim.fn.fnamemodify(full_name, ":.") or "[No Name]"
  local ft = vim.bo[src_buf].filetype
  local lang = (ft:match("^[^%.]+") or "text")

  local insert_lines = {}
  table.insert(insert_lines, string.format("File: `%s` (lines %d-%d)", display_name, start_line, end_line))
  table.insert(insert_lines, "")
  vim.list_extend(insert_lines, tool_result.context_lines(selected, lang))

  local chat_path = facade().last_chat_path or "chat.agentfile"
  local chat_buf = chat.open(chat_path)
  append_chat_lines(chat_buf, insert_lines)
end

--- Ingest LSP diagnostics into chat.
---@param bufnr? number
function M.add_diagnostics(bufnr)
  local context_extra = require("agentfile.context_extra")
  local text = context_extra.get_diagnostics(bufnr)
  local chat_buf = chat.open()
  append_chat_lines(chat_buf, vim.split(text, "\n", { plain = true }))
  vim.notify("[agentfile] Added LSP diagnostics to chat.", vim.log.levels.INFO)
end

--- Ingest Git diff into chat.
---@param staged_only? boolean
function M.add_git_diff(staged_only)
  local context_extra = require("agentfile.context_extra")
  local text = context_extra.get_git_diff(staged_only)
  local chat_buf = chat.open()
  append_chat_lines(chat_buf, vim.split(text, "\n", { plain = true }))
  vim.notify("[agentfile] Added Git diff to chat.", vim.log.levels.INFO)
end

return M
