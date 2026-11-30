-- @description Reaper Refit: fit the selected music item to a length (quick dialog)
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Copyright (C) 2026 joelyeaton. Free software under the GNU GPL, version 3 or later (see LICENSE).
-- @about
--   Select a music item (or any item of a bed you've already refitted). With a time selection
--   the bed is fitted to it and moved to its start; otherwise a small dialog asks for the
--   length and the section length (long = as few cuts as possible; or about 32, 16, 8 or 4
--   bars between cuts). For drag-to-resize, use "Reaper Refit - Panel.lua". One undo step.

local R = reaper
local TITLE = "Reaper Refit"
local dir = debug.getinfo(1, "S").source:match("^@(.*[/\\])")
local core = dofile(dir .. "refit_core.lua")

--- Fit `item`'s bed to `target` seconds. Returns new items, analyzer result; or nil, error.
local function fit(item, target, settings, position)
  local bed, err = core.bed_from_item(item)
  if not bed then return nil, err end
  if bed.error then return nil, bed.error end
  local res, aerr = core.run_sync(bed.path, "fit", target, settings)
  if not res then return nil, aerr end
  return core.apply(bed, res, settings, position), res
end

local function main(quiet)
  if R.CountSelectedMediaItems(0) < 1 then R.MB("Select a music item to refit.", TITLE, 0); return end
  local item = R.GetSelectedMediaItem(0, 0)
  local bed, err = core.bed_from_item(item)
  if not bed then R.MB(err, TITLE, 0); return end
  local settings = bed.settings
  local ts, te = R.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
  local target, position
  if te - ts > 0.01 then
    target, position = te - ts, ts
  else
    local ok, input = R.GetUserInputs(TITLE, 2,
      "Length (s or m:ss),Sections (long / 32 / 16 / 8 / 4 bars),extrawidth=60",
      core.fmt_time(bed.target) .. "," .. tostring(settings.section))
    if not ok then return end
    local len_s, sec_s = input:match("^([^,]*),([^,]*)$")
    target = core.parse_time(len_s)
    if not target then R.MB("Couldn't read that length. Use seconds (95.5) or m:ss (1:35.5).", TITLE, 0); return end
    sec_s = (sec_s or ""):gsub("%s", ""):gsub("bars?$", ""):lower()
    if sec_s == "" or sec_s == "long" then settings.section = "long"
    elseif tonumber(sec_s) and tonumber(sec_s) >= 1 then settings.section = tonumber(sec_s)
    else R.MB("Sections should be 'long' or a number of bars, like 8.", TITLE, 0); return end
    settings.cuts = "auto"
    settings.avoid, settings.version = "none", 1
  end
  local made, res = fit(item, target, settings, position)
  if not made and tostring(res):find("intro and ending together") and settings.short ~= "fade" and settings.short ~= "late" then
    local pick = R.MB(tostring(res) .. ".\n\nYes: fade out the end (exactly this length).\n"
      .. "No: start later and keep the real ending (to about half a bar).", TITLE, 3)
    if pick == 2 then return end                               -- Cancel
    settings.short = pick == 6 and "fade" or "late"
    made, res = fit(item, target, settings, position)
  end
  if not made then R.MB(tostring(res), TITLE .. " – error", 0); return end
  if quiet then return made, res end
  R.ShowConsoleMsg(string.format("%s: %s -> %s (target %s, %+.3fs), %s, %.0f BPM\n", TITLE,
    core.fmt_time(res.source_duration), core.fmt_time(res.result_duration), core.fmt_time(target),
    res.result_duration - target, res.mode == "fade" and "fade-out ending" or res.mode == "late"
    and "starts later" or string.format("%d cut(s)", res.cuts), res.tempo_bpm))
end

ReaperRefit = { main = main, fit = fit, core = core }
if not REAPER_REFIT_NO_MAIN then main() end
