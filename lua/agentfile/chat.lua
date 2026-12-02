-- lua/agentfile/chat.lua
-- Chat file lifecycle: template, opening and attaching buffers.
local markers = require("agentfile.markers")
local budget = require("agentfile.budget")

local function facade()
  return require("agentfile")
end

local M = {}

--- Default template for a newly created chat buffer: an empty [me] block.
--- Defaults (host, model, limits) come from agentfile.config, not the file.
---@return string[]
function M.default_template()
  return { markers.format("me"), "" }
end

--- Make a buffer behave like an Agentfile chat: filetype markdown (so
--- markdown/rendering plugins work normally) plus Agentfile highlighting,
--- folding and keymaps.
---@param bufnr number
---@param skip_meter? boolean # leave the buffer text alone (a fresh template)
local function attach_agentfile_buffer(bufnr, skip_meter)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end

  if vim.bo[bufnr].filetype ~= "markdown" then
    vim.bo[bufnr].filetype = "markdown"
  end

  -- Frontmatter highlighting; block markers are drawn by agentfile.render.
  if vim.bo[bufnr].syntax ~= "agentfile" then
    vim.bo[bufnr].syntax = "agentfile"
  end

  -- Safe to call repeatedly: decorations and window options are re-applied.
  require("agentfile.ui").setup_buffer(bufnr)
  require("agentfile.file_ref").attach(bufnr)

  if not skip_meter then
    budget.update_context_marker(bufnr)
  end
end

--- Open (or focus) a chat buffer, creating the default template if needed.
---@param path? string
---@return number bufnr
function M.open(path)
  path = path or facade().last_chat_path or "chat.agentfile"
  facade().last_chat_path = path

  local target_full = vim.fn.fnamemodify(path, ":p")
  local target_buf = nil

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_buf_get_name(buf) == target_full then
      target_buf = buf
      break
    end
  end

  if target_buf then
    local win = vim.fn.bufwinid(target_buf)
    if win ~= -1 then
      vim.api.nvim_set_current_win(win)
    else
      vim.api.nvim_set_current_buf(target_buf)
    end
  else
    -- `hide` avoids E37 when the source buffer has unsaved changes.
    vim.cmd("hide edit " .. vim.fn.fnameescape(path))
    target_buf = vim.api.nvim_get_current_buf()
  end

  local lines = vim.api.nvim_buf_get_lines(target_buf, 0, -1, false)
  local fresh = #lines <= 1 and (lines[1] or "") == ""
  if fresh then
    local template = M.default_template()
    vim.api.nvim_buf_set_lines(target_buf, 0, -1, false, template)
    vim.api.nvim_win_set_cursor(0, { #template, 0 })
  end

  attach_agentfile_buffer(target_buf, fresh)

  return target_buf
end

--- Toggle side-panel chat window.
---@param path? string
function M.toggle(path)
  local ui = require("agentfile.ui")
  ui.toggle_chat(path)
end

M.attach_agentfile_buffer = attach_agentfile_buffer

return M
