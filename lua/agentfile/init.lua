-- lua/agentfile/init.lua
-- Public API. The work lives in the modules next to this file; this file wires
-- them together so require("agentfile") keeps the same functions.
local tools = require("agentfile.tools")
local markers = require("agentfile.markers")
local ui = require("agentfile.ui")
local chat = require("agentfile.chat")
local budget = require("agentfile.budget")
local transcript = require("agentfile.transcript")
local paste = require("agentfile.paste")
local send = require("agentfile.send")
local approval = require("agentfile.approval")
local config = require("agentfile.config")
local commands = require("agentfile.commands")

local M = {}

M.register_tool = tools.register
M.last_chat_path = "chat.agentfile"

M.default_template = chat.default_template
M.open = chat.open
M.toggle = chat.toggle

M.add_context = paste.add_context
M.send_selection = paste.send_selection
M.add_diagnostics = paste.add_diagnostics
M.add_git_diff = paste.add_git_diff

M.update_context_marker = budget.update_context_marker
M.show_error = transcript.show_error

M.send = send.send
M.cancel = send.cancel
M.on_save = send.on_save

M.handle_tool_calls = approval.handle_tool_calls
M.approve_tool = approval.approve_tool
M.reject_tool = approval.reject_tool

--- Setup defaults, markers, UI and autocmds/keymaps/commands.
--- `defaults` (or `config`) sets the defaults every chat file inherits.
function M.setup(opts)
  opts = opts or {}
  config.set_user(opts.defaults or opts.config)
  markers.setup(opts.markers)
  ui.setup(opts.ui)
  commands.setup(opts)
end

return M
