-- lua/agentfile/oneshot.lua
-- Shared pieces of one-off model requests that have no chat buffer
-- (:AgentfileSearch): notices, the last chat's header, the
-- config and host trust gate, and starting/killing a stream.
local client = require("agentfile.client")
local config_mod = require("agentfile.config")
local parser = require("agentfile.parser")
local trust = require("agentfile.trust")

local M = {}

function M.notify(msg, level)
  vim.notify("[agentfile] " .. msg, level or vim.log.levels.INFO)
end

--- Lines of the last used chat: from its loaded buffer, else from disk.
---@return string[]
local function chat_lines()
  local path = require("agentfile").last_chat_path or "chat.agentfile"
  local full = vim.fn.fnamemodify(path, ":p")
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_name(b) == full then
      return vim.api.nvim_buf_get_lines(b, 0, -1, false)
    end
  end
  if vim.fn.filereadable(full) == 1 then
    return vim.fn.readfile(full)
  end
  return {}
end

--- File header of the last used chat.
---@return table
function M.chat_header()
  return (parser.parse_frontmatter(chat_lines()))
end

--- Config for a one-off request, built from the last chat's header. The
--- header's host is judged exactly like a send from the chat: nothing (token
--- included) goes to a host the user has not confirmed.
---@return table|nil config, string|nil refusal
function M.request_config()
  local header = M.chat_header()
  local config = config_mod.resolve(header)
  if header.host ~= nil and not trust.host_trusted(header.host) then
    return nil, string.format("Host %s is not trusted. Nothing was sent.", tostring(header.host))
  end
  return config
end

--- Start one streamed request. Returns the job, or nil and the error text.
---@param config table
---@param messages table[]
---@param callbacks table
---@return table|nil job, string|nil err
function M.request(config, messages, callbacks)
  local ok, job = pcall(client.stream_chat, config, messages, callbacks)
  if not ok then return nil, tostring(job) end
  return job
end

--- Kill a job from M.request. Safe on nil.
---@param job table|nil
function M.kill(job)
  if job then pcall(function() job:kill(9) end) end
end

return M
