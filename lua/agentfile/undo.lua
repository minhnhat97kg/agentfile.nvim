-- lua/agentfile/undo.lua
-- :Agentfile undo. Each successful write_file/edit_file records the file's text
-- before and after; undo puts the "before" back, newest change first. A file
-- you changed since the agent did is left alone and reported.
local buffers = require("agentfile.buffers")
local state = require("agentfile.state")
local tools = require("agentfile.tools")
local fs = require("agentfile.tools.fs")
local M = {}

local function read(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local text = f:read("*all") or ""
  f:close()
  return text
end

--- Call after a successful change, with the snapshot taken before it.
function M.record(buf_state, snap)
  buf_state.undo = buf_state.undo or {}
  table.insert(buf_state.undo, {
    path = snap.path, rel = snap.rel, existed = snap.existed,
    -- The buffer text when the file is open, so unsaved edits come back too.
    before = snap.text, after = read(snap.path),
  })
end

---@param bufnr number
function M.run(bufnr)
  if vim.b[bufnr].agentfile_chat ~= true then
    bufnr = buffers.find(require("agentfile").last_chat_path) or bufnr
  end
  if state.get(bufnr).status ~= "idle" then
    return vim.notify("[agentfile] The agent is still running. Stop it before undoing.", vim.log.levels.WARN)
  end
  local list = state.get(bufnr).undo or {}
  if #list == 0 then
    return vim.notify("[agentfile] Nothing to undo since your last message.", vim.log.levels.INFO)
  end
  local done, skipped = {}, {}
  for i = #list, 1, -1 do
    local c = list[i]
    local now = read(c.path)
    local open_buf = fs.buffer_for(c.path)
    if now ~= c.after or (open_buf and vim.bo[open_buf].modified) then
      skipped[#skipped + 1] = c.rel .. " (changed since)"
    elseif c.existed then
      tools.execute("write_file", { path = c.path, content = c.before }, function(ok)
        table.insert(ok and done or skipped, c.rel)
      end)
    else
      local buf = buffers.find(c.path)
      if buf then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
      vim.fn.delete(c.path)
      done[#done + 1] = c.rel .. " (deleted)"
    end
  end
  state.get(bufnr).undo = {}
  local msg = "[agentfile] Restored: " .. (#done > 0 and table.concat(done, ", ") or "nothing")
  if #skipped > 0 then msg = msg .. ". Left alone: " .. table.concat(skipped, ", ") end
  vim.notify(msg, #skipped > 0 and vim.log.levels.WARN or vim.log.levels.INFO)
end

return M
