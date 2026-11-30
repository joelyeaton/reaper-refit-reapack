-- @description Reaper Refit: one-time setup
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Copyright (C) 2026 joelyeaton. Free software under the GNU GPL, version 3 or later (see LICENSE).
-- @about
--   Adds "Reaper Refit - Panel" and "Reaper Refit - Fit selected music item" to the Actions
--   list, checks for ReaImGui (needed by the panel), and sets up the analyzer's Python
--   environment (setup.sh) if it isn't there yet. Safe to run again.

local R = reaper
local TITLE = "Reaper Refit setup"
local dir = debug.getinfo(1, "S").source:match("^@(.*[/\\])")
local core = dofile(dir .. "refit_core.lua")

local lines = {}
local function say(fmt, ...)
  local msg = string.format(fmt, ...)
  lines[#lines + 1] = msg
  R.ShowConsoleMsg(msg .. "\n")
end

-- 1. actions
for _, name in ipairs({ "Reaper Refit - Panel.lua", "Reaper Refit - Fit selected music item.lua" }) do
  local id = R.AddRemoveReaScript(true, 0, dir .. name, true)
  say(id ~= 0 and "Added to the Actions list: %s" or "Couldn't add: %s", name:gsub("%.lua$", ""))
end

-- 2. ReaImGui (for the panel)
local has_imgui = R.ImGui_GetBuiltinPath ~= nil
if not has_imgui then
  say("ReaImGui isn't installed. The panel needs it (the quick action doesn't).")
end

-- 3. Python for the analyzer
local function finish(ok, msg)
  local text = table.concat(lines, "\n") .. "\n\n" .. msg
  if not has_imgui then
    text = text .. "\n\nNext: install ReaImGui. ReaPack's package browser will open; search \"ReaImGui\", "
      .. "install it and restart REAPER."
  end
  R.MB(text, TITLE, 0)
  if not has_imgui and R.ReaPack_BrowsePackages then R.ReaPack_BrowsePackages("ReaImGui") end
end

if core.python_ready() then
  say("Python environment: ready (%s)", core.python_path())
  finish(true, "All set. Open \"Reaper Refit - Panel\" from the Actions list (you can give it a shortcut or a toolbar button there).")
  return
end

local function run(opts)
  local job, err = core.start_setup(opts)
  if not job then finish(false, "Setup couldn't start: " .. tostring(err)); return end
  say("Setting up Python and the analysis libraries (usually under a minute)…")
  local last, shown = 0, ""
  local function poll()
    local st, msg = core.poll_setup(job)
    if st == "running" then
      if msg ~= "" and msg ~= shown and R.time_precise() - job.started - last >= 2 then
        last = R.time_precise() - job.started; shown = msg; say("  %s", msg)
      end
      R.defer(poll)
    elseif st == "done" then
      say("Python environment: ready")
      finish(true, "All set. Open \"Reaper Refit - Panel\" from the Actions list (you can give it a shortcut or a toolbar button there).")
    elseif st == "need_uv" then
      if R.MB(core.NEED_UV_TEXT .. "\n\nDownload it now?", TITLE, 4) == 6 then
        run({ install_uv = true })
      else
        finish(false, "Setup stopped: no Python. Run this action again when you're ready, or see the README (Setup).")
      end
    else
      say("Setup failed: %s", msg)
      finish(false, "Setup didn't finish. See the README (Setup) for doing it by hand.")
    end
  end
  R.defer(poll)
end
run()
