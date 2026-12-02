-- lua/agentfile/tools/walk.lua
-- Directory walk shared by search, the @file menu and :AgentfileHistory. Hidden
-- and vendored directories are not entered at any depth, and a symlinked
-- directory is never followed (./result may point into /nix/store).
local M = {}
local uv = vim.uv or vim.loop

local SKIP_DIRS = { node_modules = true, venv = true }

---@param root string
---@param opts? table # { max_entries?: number, max_depth?: number }
---@return table[] # { { rel, type } } in no particular order
function M.list(root, opts)
  opts = opts or {}
  local max_entries, max_depth = opts.max_entries or 50000, opts.max_depth or 25
  local out, queue, head = {}, { { "", 1 } }, 1
  while queue[head] do
    local prefix, depth = queue[head][1], queue[head][2]
    head = head + 1
    local scan = uv.fs_scandir(root .. "/" .. prefix)
    while scan do
      local name, kind = uv.fs_scandir_next(scan)
      if not name then break end
      if name:sub(1, 1) ~= "." and not SKIP_DIRS[name] then
        local rel = prefix .. name
        out[#out + 1] = { rel, kind }
        if #out >= max_entries then return out end
        if kind == "directory" and depth < max_depth then
          queue[#queue + 1] = { rel .. "/", depth + 1 }
        end
      end
    end
  end
  return out
end

return M
