-- lua/agentfile/commands.lua
-- User commands, keymaps and autocmds.
local chat = require("agentfile.chat")
local do_task = require("agentfile.do")
local project_search = require("agentfile.project_search")

local M = {}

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

  -- :Agentfile [file] toggles the chat side panel.
  vim.api.nvim_create_user_command("Agentfile", function(args)
    api.toggle(args.args ~= "" and args.args or nil)
  end, { nargs = "?", complete = "file" })

  -- :AgentfileAdd [diff [staged] | diag | files...] adds context to the chat.
  -- With a visual range, the selection is added as a snippet.
  vim.api.nvim_create_user_command("AgentfileAdd", function(args)
    if args.range > 0 then
      api.send_selection()
      return
    end
    local first = args.fargs[1]
    if first == nil then
      api.add_context()
    elseif first == "diff" then
      api.add_git_diff(args.fargs[2] == "staged")
    elseif first == "diag" then
      api.add_diagnostics()
    else
      api.add_context(args.fargs)
    end
  end, { nargs = "*", range = true, complete = "file" })

  -- :[range]AgentfileDo [task] sends the range to the chat; the chat's answer replaces it.
  vim.api.nvim_create_user_command("AgentfileDo", function(args)
    do_task.command(args)
  end, { nargs = "*", range = true })

  -- :AgentfileSearch [question] lets the model search the project; the hits go to the quickfix list.
  vim.api.nvim_create_user_command("AgentfileSearch", function(args)
    project_search.command(args)
  end, { nargs = "*" })

  -- :AgentfileHistory picks a chat file (*.agentfile) below the working directory.
  vim.api.nvim_create_user_command("AgentfileHistory", function()
    local files = vim.fn.glob("**/*.agentfile", false, true)
    table.sort(files, function(a, b) return vim.fn.getftime(a) > vim.fn.getftime(b) end)
    if #files == 0 then
      return vim.notify("[agentfile] No .agentfile chats found here.", vim.log.levels.INFO)
    end
    vim.ui.select(files, { prompt = "Agentfile chat" }, function(choice)
      if choice then api.toggle(choice) end
    end)
  end, {})

  -- :AgentfileUndo restores the files the agent changed since your last message.
  vim.api.nvim_create_user_command("AgentfileUndo", function()
    require("agentfile.undo").run(vim.api.nvim_get_current_buf())
  end, {})

  vim.api.nvim_create_user_command("AgentfileStop", function()
    local buf = vim.api.nvim_get_current_buf()
    do_task.cancel(buf)
    project_search.cancel()
    api.cancel(buf)
  end, {})

  -- Global keymaps: toggle the panel, add context (current file, or the
  -- selection in visual mode), and stop the running request.
  vim.keymap.set("n", "<leader>at", function() api.toggle() end,
    { silent = true, desc = "Toggle Agentfile side panel" })
  vim.keymap.set("n", "<leader>aa", function() api.add_context() end,
    { silent = true, desc = "Add current file to Agentfile chat" })
  vim.keymap.set("v", "<leader>aa", ":AgentfileAdd<CR>",
    { silent = true, desc = "Add selection to Agentfile chat" })
  vim.keymap.set("n", "<leader>ax", "<cmd>AgentfileStop<CR>",
    { silent = true, desc = "Stop Agentfile request" })
end

return M
