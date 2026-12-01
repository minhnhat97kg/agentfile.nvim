local t = require("tests.minimal_init")
local loop = require("agentfile.loop")

local function ctx(step, blocks)
  return {
    config = {},
    agent = { enabled = true, max_steps = 4 },
    buf_state = { agent_steps = step or 1, format_errors = 0 },
    blocks = blocks or {},
  }
end

t.run("prompt augment reports the step and the final step", function()
  local first = loop.prompt_augment(ctx(1))
  t.assert_true(first:find("Agent step 1 of 4", 1, true) ~= nil, "reports step")

  local final = loop.prompt_augment(ctx(4))
  t.assert_true(final:find("This is your FINAL step", 1, true) ~= nil, "flags final step")
end)

t.run("prompt augment adds the recovery nudge after a failed tool", function()
  local failed = loop.prompt_augment(ctx(2, { { role = "result", status = "error" } }))
  t.assert_true(failed:find("The last tool call failed", 1, true) ~= nil, "failed tool nudge")

  local ok = loop.prompt_augment(ctx(2, { { role = "result", status = "ok" } }))
  t.assert_true(ok:find("The last tool call failed", 1, true) == nil, "no nudge after success")
end)

t.run("sequential runs calls in order and stops on a non-continue decision", function()
  local seen = {}
  local finished = false
  loop.run_sequential({ { name = "a" }, { name = "b" }, { name = "c" } }, function(call, cb)
    seen[#seen + 1] = call.name
    cb(call.name == "b" and "done" or "continue")
  end, function()
    finished = true
  end)
  t.assert_eq(seen, { "a", "b" }, "stops after the decision that is not continue")
  t.assert_true(not finished, "finish is not called when the batch ends early")

  seen = {}
  finished = false
  loop.run_sequential({ { name = "x" }, { name = "y" } }, function(call, cb)
    seen[#seen + 1] = call.name
    cb("continue")
  end, function()
    finished = true
  end)
  t.assert_eq(seen, { "x", "y" }, "all calls run in order")
  t.assert_true(finished, "finish is called after the last call")
end)
