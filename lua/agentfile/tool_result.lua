-- Markdown envelope for tool data. A delimiter longer than every backtick run
-- in the output prevents nested files/fences from ending the envelope early.
local M = {}

--- Fence long enough that no backtick run inside `text` can close it.
---@param text string
---@return string
local function fence_for(text)
  local size = 3
  for run in text:gmatch("`+") do
    size = math.max(size, #run + 1)
  end
  return string.rep("`", size)
end

function M.lines(text)
  text = tostring(text or "")
  local fence = fence_for(text)
  local lines = { fence .. "agentfile-result" }
  vim.list_extend(lines, vim.split(text, "\n", { plain = true }))
  lines[#lines + 1] = fence
  return lines
end

--- Wrap pasted external content (files, selections, diffs, diagnostics) in a
--- literal envelope. The parser treats it as data: no markers, heredocs or
--- tool calls are read from inside it.
---@param lines string[]
---@param lang? string
---@return string[]
function M.context_lines(lines, lang)
  local fence = fence_for(table.concat(lines, "\n"))
  lang = (lang or ""):gsub("[^%w_+%-]", "")
  local out = { fence .. lang .. " agentfile-context" }
  vim.list_extend(out, lines)
  out[#out + 1] = fence
  return out
end

return M
