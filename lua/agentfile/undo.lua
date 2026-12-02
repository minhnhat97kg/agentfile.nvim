-- lua/agentfile/undo.lua
-- :AgentfileUndo. Each successful write_file/edit_file records the file's text
-- before and after; undo puts the "before" back, newest change first. A file
-- you changed since the agent did is left alone and reported.
local state = require("agentfile.state")
local tools = require("agentfile.tools")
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
    before = snap.before, after = read(snap.path),
  })
end

---@param bufnr number
function M.run(bufnr)
  local list = state.get(bufnr).undo or {}
  if #list == 0 then
    return vim.notify("[agentfile] Nothing to undo since your last message.", vim.log.levels.INFO)
  end
  local done, skipped = {}, {}
  for i = #list, 1, -1 do
    local c = list[i]
    local now = read(c.path)
    if now ~= c.after then
      skipped[#skipped + 1] = c.rel .. " (changed since)"
    elseif c.existed then
      tools.execute("write_file", { path = c.path, content = c.before }, function(ok)
        if not ok then skipped[#skipped + 1] = c.rel end
      end)
      done[#done + 1] = c.rel
    else
      local buf = vim.fn.bufnr(c.path)
      if buf ~= -1 then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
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
