-- lua/agentfile/trust.lua
-- Trust gates before a chat sends anything: unknown hosts and auto_run_tools.
local transcript = require("agentfile.transcript")

-- Gates judge the chat file's own header against the user's setup() defaults.
-- Built-in defaults never count as user consent.
local function user_defaults()
  return require("agentfile.config").user or {}
end

local M = {}

-- Hosts the user confirmed for this Neovim session.
-- shortcut: trust lasts one session, persist it if the prompt gets annoying.
local trusted_hosts = {}

-- auto_run_tools answers per chat file, true = confirmed, false = declined.
local auto_run_answers = {}

---@param host string
---@return string
local function normalize_host(host)
  return (tostring(host or ""):gsub("/+$", ""))
end

--- Loopback means the authority is exactly localhost, 127.0.0.1 or [::1],
--- optionally with a port. localhost@evil.com and localhost.evil.com are not.
---@param host string
---@return boolean
local function is_loopback_host(host)
  local authority = host:match("^https?://([^/?#]*)")
  if not authority then return false end
  for _, name in ipairs({ "localhost", "127%.0%.0%.1", "%[::1%]" }) do
    if authority:match("^" .. name .. "$") or authority:match("^" .. name .. ":%d+$") then
      return true
    end
  end
  return false
end

--- Whether a file host may receive data: known hosts pass silently, any other
--- host asks the user once per session. Writes nothing into any buffer.
---@param file_host? string
---@return boolean
local function host_trusted(file_host)
  if file_host == nil then return true end
  local host = normalize_host(file_host)
  if trusted_hosts[host] then return true end
  local defaults_host = user_defaults().host
  if defaults_host and host == normalize_host(defaults_host) then return true end
  if host == "https://api.openai.com/v1" or is_loopback_host(host) then return true end

  local choice = vim.fn.confirm(string.format(
    "Agentfile: this chat file sends to %s. Chat content, the API token and env values from this file will be sent there. Trust this host?",
    host
  ), "&No\n&Yes", 1)
  if choice == 2 then
    trusted_hosts[host] = true
    return true
  end
  return false
end

--- Chat gate: ask before a chat file sends its chat content and API token to a
--- host the user did not configure in the plugin setup. A refusal is shown as an
--- error block in the chat buffer. Returns true when allowed.
---@param bufnr number
---@param file_host? string
---@return boolean
local function confirm_host(bufnr, file_host)
  if host_trusted(file_host) then return true end
  transcript.show_error(bufnr, string.format("Host %s is not trusted. Nothing was sent.", normalize_host(file_host)))
  return false
end

--- A chat file may enable auto_run_tools, but only with the user's OK, asked
--- once per file for the session. Declining turns it off for this file.
---@param bufnr number
---@param file_config table
---@param config table # merged config, mutated when declined
local function confirm_auto_run(bufnr, file_config, config)
  if file_config.auto_run_tools ~= true or user_defaults().auto_run_tools == true then
    return
  end
  local path = vim.api.nvim_buf_get_name(bufnr)
  local key = path ~= "" and path or ("buffer " .. bufnr)
  if auto_run_answers[key] == nil then
    local choice = vim.fn.confirm(
      "Agentfile: this chat file sets auto_run_tools: true, so model tool calls (including commands and file writes) run without asking. Allow it?",
      "&No\n&Yes", 1)
    auto_run_answers[key] = choice == 2
  end
  if not auto_run_answers[key] then
    config.auto_run_tools = false
  end
end

M.host_trusted = host_trusted
M.confirm_host = confirm_host
M.confirm_auto_run = confirm_auto_run

return M
