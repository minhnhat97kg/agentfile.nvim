-- lua/agentfile/commands.lua
-- User commands, keymaps and autocmds.
local chat = require("agentfile.chat")
local do_task = require("agentfile.do")
local project_search = require("agentfile.project_search")

local M = {}

local SUBCOMMANDS = { "add", "ask", "do", "open", "search", "stop", "undo" }

--- Completion for :Agentfile. The first word is a subcommand; add and open
--- complete file names after it. The cmdline may start with a range
--- ('<,'>Agentfile ...), so the command is found by its name.
---@param lead string
---@param cmdline string
---@return string[]
local function complete(lead, cmdline)
  local _, stop = cmdline:find("Agentfile%s+")
  if not stop then return {} end
  local head = cmdline:sub(stop + 1)
  if not head:find("%s") then
    return vim.tbl_filter(function(name) return vim.startswith(name, lead) end, SUBCOMMANDS)
  end
  local sub = head:match("^(%S+)")
  if sub == "open" then
    return vim.fn.getcompletion(lead, "file")
  end
  if sub == "add" then
    local words = vim.tbl_filter(function(w) return vim.startswith(w, lead) end, { "diff", "diag" })
    return vim.list_extend(words, vim.fn.getcompletion(lead, "file"))
  end
  return {}
end

function M.setup(opts)
  local api = require("agentfile")
  local group = vim.api.nvim_create_augroup("AgentfileAutoCmds", { clear = true })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    pattern = "*.agentfile",
    callback = function(ev)
      api.on_save(ev.buf)
    end
  })

  -- Any .agentfile file opened directly (not just via :Agentfile) gets the
  -- markdown filetype plus Agentfile features.
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile", "BufWinEnter" }, {
    group = group,
    pattern = "*.agentfile",
    callback = function(ev)
      chat.attach_agentfile_buffer(ev.buf)
    end
  })

  -- Backward compatibility for buffers already set to an older Agentfile
  -- filetype (e.g. agentfile.md from an existing config).
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = { "agentfile", "agentfile.md", "agentfile.markdown", "markdown.agentfile" },
    callback = function(ev)
      chat.attach_agentfile_buffer(ev.buf)
    end
  })

  -- Fix buffers that were opened before this plugin/config was loaded.
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if vim.api.nvim_buf_is_loaded(buf) and name:match("%.agentfile$") then
      chat.attach_agentfile_buffer(buf)
    end
  end

  -- Each subcommand gets its own args: args is the text after the word, with
  -- its spacing kept; fargs is the same words split on spaces.
  local subs = {
    -- Context: the selection with a range, else the current file, files, diff or diagnostics.
    add = function(a)
      if a.range > 0 then
        api.send_selection()
        return
      end
      local first = a.fargs[1]
      if first == nil then
        api.add_context()
      elseif first == "diff" then
        api.add_git_diff(a.fargs[2] == "staged")
      elseif first == "diag" then
        api.add_diagnostics()
      else
        api.add_context(a.fargs)
      end
    end,
    ask = function(a) do_task.ask(a) end,
    ["do"] = function(a) do_task.command(a) end,
    search = function(a) project_search.command(a) end,
    -- With a file: show that chat (never hide it). Without: pick a chat.
    open = function(a)
      local path = vim.trim(a.args)
      if path == "" then return chat.history() end
      api.open(path)
    end,
    undo = function() require("agentfile.undo").run(vim.api.nvim_get_current_buf()) end,
    stop = function()
      local buf = vim.api.nvim_get_current_buf()
      do_task.cancel(buf)
      project_search.cancel()
      api.cancel(buf)
    end,
  }

  -- :Agentfile [subcommand] [args] is the only user command. Without a
  -- subcommand it toggles the chat side panel.
  vim.api.nvim_create_user_command("Agentfile", function(args)
    local word, rest = (args.args or ""):match("^(%S*)%s*(.*)$")
    if word == "" then return api.toggle() end
    local sub = subs[word]
    if not sub then
      return vim.notify("[agentfile] unknown subcommand '" .. word .. "'. Use one of: "
        .. table.concat(SUBCOMMANDS, ", ") .. ".", vim.log.levels.WARN)
    end
    sub({ line1 = args.line1, line2 = args.line2, range = args.range, args = rest,
      fargs = vim.list_slice(args.fargs, 2) })
  end, { nargs = "*", range = true, complete = complete })

  -- Global keymaps: toggle the panel, add context (current file, or the
  -- selection in visual mode), and stop the running request.
  vim.keymap.set("n", "<leader>at", function() api.toggle() end,
    { silent = true, desc = "Toggle Agentfile side panel" })
  vim.keymap.set("n", "<leader>aa", function() api.add_context() end,
    { silent = true, desc = "Add current file to Agentfile chat" })
  vim.keymap.set("v", "<leader>aa", ":Agentfile add<CR>",
    { silent = true, desc = "Add selection to Agentfile chat" })
  vim.keymap.set("n", "<leader>ax", "<cmd>Agentfile stop<CR>",
    { silent = true, desc = "Stop Agentfile request" })
end

return M
