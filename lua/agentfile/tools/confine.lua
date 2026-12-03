-- lua/agentfile/tools/confine.lua
-- Path rules for tools that run without a user in the loop (:Agentfile search).
-- Such a run passes context.confine = the real working directory. Every path a
-- tool reads or reports must then resolve (symlinks included) to inside that
-- directory, and no .env file may be read, listed or matched.
local uv = vim.uv or vim.loop

local M = {}

--- A .env file name: ".env" or ".env.<anything>".
---@param name string
---@return boolean
function M.is_env_name(name)
  -- Case-insensitive: macOS and Windows filesystems treat ".ENV" as ".env".
  name = name:lower()
  return name == ".env" or name:sub(1, 5) == ".env."
end

--- Real path of p. Symlinks are resolved in the longest existing prefix, so a
--- path that does not exist yet still resolves through its parents.
---@param p string
---@return string|nil
function M.resolve(p)
  local tail = {}
  local cur = p
  while cur ~= "" do
    local real = uv.fs_realpath(cur)
    if real then
      local base = real == "/" and "" or real
      if #tail == 0 then return real end
      return base .. "/" .. table.concat(tail, "/")
    end
    local parent, base = cur:match("^(.*)/([^/]*)$")
    if not parent or base == "" then break end
    table.insert(tail, 1, base)
    cur = parent == "" and "/" or parent
  end
  return nil
end

local function inside(real, root)
  local prefix = root:sub(-1) == "/" and root or (root .. "/")
  return real == root or real:sub(1, #prefix) == prefix
end

--- Whether an existing path may be reported: inside root (symlinks resolved),
--- and neither its own name nor any part of its real path is a .env file.
---@param path string
---@param root? string # real working directory; nil allows everything
---@return boolean
function M.allowed(path, root)
  if not root then return true end
  if M.is_env_name(path:match("[^/\\]*$") or "") then return false end
  local real = uv.fs_realpath(path)
  if not real or not inside(real, root) then return false end
  for seg in real:sub(#root + 2):gmatch("[^/]+") do
    if M.is_env_name(seg) then return false end
  end
  return true
end

--- Why a path argument is refused, or nil when it may be used.
---@param value any # the raw argument
---@param root string # real working directory
---@return string|nil
function M.refuse_path(value, root)
  if type(value) ~= "string" or value == "" then return "a path is required" end
  if value:find("\0", 1, true) then return "the path contains a NUL byte" end
  -- Characters that vim.fn.expand() or wildcards would rewrite.
  if value:find("[%$%%#<%*%?%[%]{}~`]") then
    return "'" .. value .. "' has characters that are not allowed in a path"
  end
  if value:match("^[/\\]") or value:match("^%a:[/\\]") then
    return "absolute paths are not allowed: " .. value
  end
  for seg in value:gmatch("[^/\\]+") do
    if seg == ".." then return "'..' is not allowed in a path" end
    if M.is_env_name(seg) then return ".env files are not allowed" end
  end
  local real = M.resolve(root .. "/" .. value)
  if not real then return "the path could not be resolved: " .. value end
  if not inside(real, root) then return "the path is outside the working directory: " .. value end
  for seg in real:sub(#root + 2):gmatch("[^/]+") do
    if M.is_env_name(seg) then return ".env files are not allowed" end
  end
  return nil
end

--- Why a glob (a search pattern for file names) is refused, or nil.
---@param pattern any
---@return string|nil
function M.refuse_glob(pattern)
  if pattern == nil or pattern == "" then return nil end
  if type(pattern) ~= "string" then return "glob must be a string" end
  if pattern:find("\0", 1, true) then return "the glob contains a NUL byte" end
  if pattern:match("^[/\\~$]") or pattern:match("^%a:[/\\]") then
    return "absolute globs are not allowed: " .. pattern
  end
  for seg in pattern:gmatch("[^/\\]+") do
    if seg == ".." then return "'..' is not allowed in a glob" end
  end
  -- Conservative: any mention of ".env" is refused, including ".env*" and "*.env".
  if pattern:lower():find(".env", 1, true) then return ".env files are not allowed" end
  return nil
end

return M
