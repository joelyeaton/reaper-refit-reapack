-- @description YS Refit: fit the selected music item to a length (quick dialog)
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Copyright (C) 2026 joelyeaton. Free software under the GNU GPL, version 3 or later (see LICENSE).
-- @about
--   Select a music item (or any item of a bed you've already refitted). With other items also
--   selected (the speech, say), the bed is fitted under them: moved to the first one's start
--   and ending with the last. With a time selection it's fitted to that instead. A small
--   dialog shows which item is the music and the length it will get, so you can check or
--   change both (long sections = as few cuts as possible; or about 32, 16, 8 or 4 bars
--   between cuts). When several items are selected, the music is a refitted bed, else an item
--   on a track named Music, Bed, MX or Score, else the longest item. The fit runs in the
--   background; REAPER stays usable. For drag-to-resize, use the panel. One undo step.

local R = reaper
local TITLE = "YS Refit"
local dir = debug.getinfo(1, "S").source:match("^@(.*[/\\])")
local core = dofile(dir .. "refit_core.lua")

--- Fit `item`'s bed to `target` seconds, waiting for the analyzer. Returns new items,
--- analyzer result; or nil, error.
local function fit(item, target, settings, position)
  local bed, err = core.bed_from_item(item)
  if not bed then return nil, err end
  if bed.error then return nil, bed.error end
  local res, aerr = core.run_sync(bed.path, "fit", target, settings)
  if not res then return nil, aerr end
  local made, perr = core.apply(bed, res, settings, position)
  if not made then return nil, perr end
  return made, res
end

--- The same, in the background: calls done(made, res) or done(nil, error) later. The bed is
--- found again when the analysis ends, in case it was edited meanwhile.
local function fit_async(bed, target, settings, position, done)
  local job, err = core.start_async(bed.path, "fit", target, settings)
  if not job then return done(nil, err) end
  local function wait()
    local st, res = core.poll(job)
    if st == "running" then R.defer(wait); return end
    if st ~= "done" then return done(nil, res) end
    local now = core.refresh_bed(bed)
    if not now then return done(nil, "The music item was deleted while it was being fitted.") end
    local made, perr = core.apply(now, res, settings, position)
    if not made then return done(nil, perr) end
    done(made, res)
  end
  R.defer(wait)
end

local MUSIC_TRACK = { "music", "bed", "mx", "score", "song" }

local function music_track(item)
  local _, name = R.GetTrackName(R.GetMediaItem_Track(item))
  name = name:lower()
  for _, w in ipairs(MUSIC_TRACK) do
    if name:find("%f[%a]" .. w) then return true end
  end
  return false
end

--- The music among the selected items: a refitted bed if one is selected, else an item on a
--- music track, else the longest.
local function pick_bed_item(sel)
  local best, best_score
  for _, it in ipairs(sel.items) do
    local _, ext = R.GetSetMediaItemInfo_String(it, "P_EXT:" .. core.EXT, "", false)
    if ext ~= "" then return it end
    local score = R.GetMediaItemInfo_Value(it, "D_LENGTH") + (music_track(it) and 1e6 or 0)
    if not best or score > best_score then best, best_score = it, score end
  end
  return best
end

local function describe(bed)
  local _, track = R.GetTrackName(bed.track)
  local name = (bed.name ~= "" and bed.name or "the selected item")
  return string.format("%s (track %s)", name, track)
end

local function report(res, target)
  if res.weak_beat and res.mode == "fade" and target >= (res.min_duration or 0) then
    R.ShowConsoleMsg(TITLE .. ": this music has no clear beat, so it fades out instead of cutting. "
      .. "To cut anyway, untick \"Shorten it with a fade-out\" in the panel.\n")
  end
  R.ShowConsoleMsg(string.format("%s: %s -> %s (target %s, %+.3fs), %s, %.0f BPM\n", TITLE,
    core.fmt_time(res.source_duration), core.fmt_time(res.result_duration), core.fmt_time(target),
    res.result_duration - target, res.mode == "fade" and "fade-out ending" or res.mode == "late"
    and "starts later" or string.format("%d cut(s)", res.cuts), res.tempo_bpm))
end

--- quiet (the tests): no dialogs, waits for the fit and returns made, res.
local function main(quiet)
  local sel = core.selection()
  if sel.n < 1 then R.MB("Select a music item to refit.", TITLE, 0); return end
  local item = pick_bed_item(sel)
  local bed, err = core.bed_from_item(item)
  if not bed then R.MB(err, TITLE, 0); return end
  if bed.error then R.MB(bed.error, TITLE, 0); return end
  local settings = bed.settings
  local ts, te = R.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
  local oa, ob = core.others_span(bed, sel)
  local target, position, from
  if oa then
    target, position, from = ob - oa, oa, "under the other selected items"
    settings.avoid, settings.version = "none", 1
  elseif te - ts > 0.01 then
    target, position, from = te - ts, ts, string.format("the time selection, %s-%s",
      core.fmt_time(ts), core.fmt_time(te))
  else
    target = bed.target
  end
  if not quiet then
    -- always show what will happen: which item is the music, and the length (a time
    -- selection left over from earlier would otherwise refit the bed without a word)
    local ok, input = R.GetUserInputs(TITLE .. ": " .. describe(bed), 2,
      "Length (s or m:ss),Sections (long / 32 / 16 / 8 / 4 bars),extrawidth=120",
      core.fmt_time(target) .. "," .. tostring(settings.section))
    if not ok then return end
    local len_s, sec_s = input:match("^([^,]*),([^,]*)$")
    local typed = core.parse_time(len_s)
    if not typed then R.MB("Couldn't read that length. Use seconds (95.5) or m:ss (1:35.5).", TITLE, 0); return end
    target = typed
    sec_s = (sec_s or ""):gsub("%s", ""):gsub("bars?$", ""):lower()
    local section
    if sec_s == "" or sec_s == "long" then section = "long"
    elseif tonumber(sec_s) and tonumber(sec_s) >= 1 then section = tonumber(sec_s)
    else R.MB("Sections should be 'long' or a number of bars, like 8.", TITLE, 0); return end
    if section ~= settings.section then settings.section, settings.cuts = section, "auto" end
    if not from then settings.avoid, settings.version = "none", 1 end
  end
  if quiet then
    local made, res = fit(item, target, settings, position)
    return made, res
  end

  local offered = false
  local function finished(made, res)
    if not made and tostring(res):find("intro and ending together") and settings.short ~= "fade"
        and settings.short ~= "late" then
      local pick = R.MB(tostring(res) .. ".\n\nYes: fade out the end (exactly this length).\n"
        .. "No: start later and keep the real ending (to about half a bar).", TITLE, 3)
      if pick == 2 then return end                             -- Cancel
      settings.short = pick == 6 and "fade" or "late"
      return fit_async(bed, target, settings, position, finished)
    end
    if not made then R.MB(tostring(res), TITLE .. " – error", 0); return end
    if res.rough_cuts and res.rough_cuts > 0 and res.clean_length and not offered then
      offered = true
      local n = res.rough_cuts
      local yes = R.MB(string.format("At this length %d join%s a rough match. %s has none.\n\n"
        .. "Fit to %s instead?", n, n == 1 and " is" or "s are", core.fmt_time(res.clean_length),
        core.fmt_time(res.clean_length)), TITLE, 4)
      if yes == 6 then
        target = res.clean_length
        bed = core.bed_from_item(made[1]) or bed
        return fit_async(bed, target, settings, position, finished)
      end
    end
    report(res, target)
  end
  fit_async(bed, target, settings, position, finished)
end

ReaperRefit = { main = main, fit = fit, fit_async = fit_async, pick_bed_item = pick_bed_item, core = core }
if not REAPER_REFIT_NO_MAIN then main() end
