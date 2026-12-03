-- lua/agentfile/oneshot.lua
-- Shared pieces of one-off model requests that have no chat buffer
-- (:Agentfile search): notices, the last chat's header, the
-- config and host trust gate, and starting/killing a stream.
local buffers = require("agentfile.buffers")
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
  local buf = buffers.find(path)
  if buf then return vim.api.nvim_buf_get_lines(buf, 0, -1, false) end
  if vim.fn.filereadable(path) == 1 then return vim.fn.readfile(path) end
  return {}
end

--- Config for a one-off request, built from the last chat's header. The
--- header's host is judged exactly like a send from the chat: nothing (token
--- included) goes to a host the user has not confirmed.
---@return table|nil config, string|nil refusal
function M.request_config()
  local header = parser.parse_frontmatter(chat_lines())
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
