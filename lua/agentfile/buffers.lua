-- lua/agentfile/buffers.lua
local M = {}

--- Loaded buffer of a file, by exact full path (vim.fn.bufnr matches patterns).
---@param path any
---@return number|nil
function M.find(path)
  if type(path) ~= "string" or path == "" then return nil end
  local full = vim.fn.fnamemodify(path, ":p")
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_buf_get_name(buf) == full then
      return buf
    end
  end
  return nil
end

return M
