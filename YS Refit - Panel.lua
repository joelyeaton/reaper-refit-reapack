-- @description YS Refit: panel (length, section length, drag-to-resize)
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Copyright (C) 2026 joelyeaton. Free software under the GNU GPL, version 3 or later (see LICENSE).
-- @about
--   A small dockable panel for fitting music beds to a length.
--   Select a music bed, type a length (or nudge it a bar either way, or use the time
--   selection), and choose the section length: Long keeps as few cuts as possible, Short
--   makes more cuts for more variety. The bed is rebuilt as you go, one undo step per change.
--   While the panel is open you can also just drag the end of a refitted bed.
--   Needs the ReaImGui extension (ReaPack › ReaTeam Extensions › ReaImGui).

local R = reaper
local TITLE = "YS Refit"
-- The window's title bar. "###" fixes ImGui's id for the window, so the title can change
-- without losing the saved size. (Docking is restored from our own extstate, dock_id.)
local WINDOW_TITLE = "Reaper Refit by Yeaton Studios###YS Refit"

if not R.ImGui_GetBuiltinPath then
  R.MB("The YS Refit panel needs the free ReaImGui extension.\n\n" ..
    "ReaPack's package browser will open next, filtered to ReaImGui. " ..
    "Right-click it › Install, click Apply, then restart REAPER.\n\n" ..
    "(The quick \"Fit selected music item\" action works without it.)", TITLE, 0)
  if R.ReaPack_BrowsePackages then R.ReaPack_BrowsePackages("ReaImGui") end
  return
end

package.path = R.ImGui_GetBuiltinPath() .. "/?.lua"
local ImGui = require "imgui" "0.9"
local dir = debug.getinfo(1, "S").source:match("^@(.*[/\\])")
local core = dofile(dir .. "refit_core.lua")
local fmt = core.fmt_time

-------------------------------------------------------------------------- state
local function pref(key, default)
  local v = R.GetExtState(core.EXT, key)
  if v == "" then return default end
  return v == "1"
end
local function set_pref(key, v) R.SetExtState(core.EXT, key, v and "1" or "0", true) end

local S = {
  bed = nil,              -- current bed (see core.bed_from_item)
  sel_item = nil,         -- last selected item seen
  settings = core.copy_settings(),
  target = 0,             -- seconds
  target_text = "",
  infos = {},             -- path -> analyzer info, or { job = ... } while analysing
  job = nil,              -- running fit job
  queued = nil,           -- { target, position } waiting for the running job
  position = nil,         -- move the bed here on the next apply (time selection)
  result = nil,           -- last analyzer fit result (this session)
  message = nil, error = nil,
  follow_drag = pref("follow_drag", true),
  docked = false,         -- is the window in a REAPER docker (read each frame)
  dock_id = 0,            -- which one (negative = REAPER docker), remembered between runs
  dock_request = nil,     -- dock id to move to on the next frame (0 = float)
  wheel_fit_at = nil,     -- scrolling on Length: fit once the wheel has been still a moment
  ask_short = false,      -- the length is too short and no short-length choice is set yet
  state_count = R.GetProjectStateChangeCount(0),
  ignore_state_until = 0,
}

-- reopen in the docker it was last in
local saved_dock = tonumber(R.GetExtState(core.EXT, "dock_id")) or 0
if saved_dock < 0 then S.dock_request = saved_dock end

local ctx = ImGui.CreateContext(TITLE)
-- a toolbar button lights while the panel is open; running the action again closes it
if R.set_action_options then R.set_action_options(1 | 4) end
R.atexit(function()
  if R.set_action_options then R.set_action_options(8) end
  -- closing the panel stops its analyses (they'd otherwise finish with no one to read them)
  if S.job then core.cancel(S.job) end
  for _, i in pairs(S.infos) do if i.job then core.cancel(i.job) end end
end)
-- Two text sizes: BODY for labels and notes, CTRL for every control (the length field, all
-- buttons, the slider), so all controls share one text size and one height.
local BODY = ImGui.CreateFont("sans-serif", 13)
local CTRL = ImGui.CreateFont("sans-serif", 14)
ImGui.Attach(ctx, BODY)
ImGui.Attach(ctx, CTRL)

local PAD_X, PAD_Y = 8, 6                 -- frame padding
local SPACING = 6                         -- between items on a row and between rows
local GAP = 4                             -- extra space before each section
local ROW_H, SQ = 26, 40                  -- control height and small-button width (set per frame)

-- Colours (0xRRGGBBAA). Blue is kept for the main action (Go, and the other buttons that fit
-- the bed: time selection, under the speech, the clean length) and for ticks. Everything
-- else is a quiet grey, so the next step stands out.
local ACCENT, ACCENT_HOVER, ACCENT_ACTIVE = 0x2F6FD6FF, 0x3F80E6FF, 0x285FBBFF
local THEME = {
  { ImGui.Col_Button, 0x2C3038FF }, { ImGui.Col_ButtonHovered, 0x383D47FF }, { ImGui.Col_ButtonActive, 0x434A56FF },
  { ImGui.Col_FrameBg, 0x1B1E23FF }, { ImGui.Col_FrameBgHovered, 0x22262CFF }, { ImGui.Col_FrameBgActive, 0x272C33FF },
  { ImGui.Col_Border, 0x3C424CFF },
  { ImGui.Col_SliderGrab, 0x5A6272FF }, { ImGui.Col_SliderGrabActive, 0x6E7788FF },
  { ImGui.Col_CheckMark, 0x6A9CF0FF },
  { ImGui.Col_Header, 0x2C3038FF }, { ImGui.Col_HeaderHovered, 0x383D47FF }, { ImGui.Col_HeaderActive, 0x434A56FF },
  { ImGui.Col_TextSelectedBg, 0x2F6FD680 },
}

--- Draw `label` in the middle of the last item. ImGui centres the text's line box, and this
--- font's capitals sit low in it, so they're lifted to look centred.
local function centred_label(label)
  local x1, y1 = ImGui.GetItemRectMin(ctx)
  local x2, y2 = ImGui.GetItemRectMax(ctx)
  local tw, th = ImGui.CalcTextSize(ctx, label)
  local lift = math.floor(ImGui.GetFontSize(ctx) * 0.08 + 0.5) / 2     -- about 4% of the size
  local dl = ImGui.GetWindowDrawList(ctx)
  ImGui.DrawList_PushClipRect(dl, x1, y1, x2, y2, true)
  ImGui.DrawList_AddText(dl, math.floor(x1 + (x2 - x1 - tw) / 2 + 0.5), y1 + (y2 - y1 - th) / 2 - lift,
    ImGui.GetColor(ctx, ImGui.Col_Text), label)
  ImGui.DrawList_PopClipRect(dl)
end

local function push_primary()
  ImGui.PushStyleColor(ctx, ImGui.Col_Button, ACCENT)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonHovered, ACCENT_HOVER)
  ImGui.PushStyleColor(ctx, ImGui.Col_ButtonActive, ACCENT_ACTIVE)
  ImGui.PushStyleColor(ctx, ImGui.Col_Border, ACCENT)
  ImGui.PushStyleColor(ctx, ImGui.Col_Text, 0xFFFFFFFF)
end

--- A button in the control font, ROW_H tall, label centred. `w` 0 or nil fits the label, -1
--- fills the row. `primary` makes it blue: the main thing to do.
local function button(label, w, primary)
  ImGui.PushFont(ctx, CTRL)
  if not w or w == 0 then w = select(1, ImGui.CalcTextSize(ctx, label)) + 3 * PAD_X end
  if primary then push_primary() end
  local pressed = ImGui.Button(ctx, "##" .. label, w, ROW_H)
  centred_label(label)
  if primary then ImGui.PopStyleColor(ctx, 5) end
  ImGui.PopFont(ctx)
  return pressed
end

-------------------------------------------------------------------------- helpers
-- analyses are per file and beats per bar (the bar lines depend on it)
local function ikey(path)
  return path .. "|" .. tostring(S.settings and S.settings.bpb or 4)
end

local function info_for(path)
  local i = S.infos[ikey(path)]
  if i and not i.job then return i end
end

local function analysing(path)
  local i = S.infos[ikey(path)]
  return i and i.job ~= nil
end

local function start_info(path)
  if S.infos[ikey(path)] or not core.python_ready() then return end
  local job, err = core.start_async(path, "info", nil, S.settings)
  if not job then S.error = err; return end
  S.infos[ikey(path)] = { job = job }
end

local function set_target(t)
  S.target = t
  S.target_text = fmt(t)
end

local function load_bed(bed)
  -- the same bed again (re-selected, or re-read after a fit); a copy has the same chain id
  -- but sits somewhere else
  local same = S.bed and bed.chain_id and S.bed.chain_id == bed.chain_id
    and S.bed.track == bed.track and math.abs(S.bed.start - bed.start) < 0.01
  S.bed = bed
  if not same then
    S.settings = bed.settings
    set_target(bed.target)
    S.result, S.message, S.error, S.position, S.queued = nil, nil, bed.error, nil, nil
    S.ask_short, S.note = false, nil
  end
  if not bed.error then start_info(bed.path) end
end

local MIN_LENGTH = 2

--- The length is shorter than the bed's intro and ending together.
local function too_short(target)
  local info = S.bed and info_for(S.bed.path)
  return info and info.min_duration and target < info.min_duration - (info.beat_seconds or 0) / 2
end

local function request_fit(target, position, opts)
  if not S.bed or S.bed.error then return end
  S.error = nil
  S.ask_short = false
  if too_short(target) and S.settings.short ~= "fade" and S.settings.short ~= "late" then
    S.ask_short = true                       -- the panel asks how to handle it
    S.message = nil
    return
  end
  if S.job or analysing(S.bed.path) then
    S.queued = { target = target, position = position, opts = opts }
    return
  end
  local job, err = core.start_async(S.bed.path, "fit", target, S.settings)
  if not job then S.error = err; return end
  job.position = position
  job.variant = opts and opts.variant
  job.swap, job.prev_avoid = opts and opts.swap, opts and opts.prev_avoid
  S.job = job
  S.message = "Fitting…"
end

--- Stop the running fit (and any queued one); the bed stays as it is.
local function cancel_fit()
  if S.job then core.cancel(S.job) end
  S.job, S.queued, S.message = nil, nil, nil
  S.note = "Fit cancelled."
  if S.bed then set_target(S.result and S.result.target_duration or S.bed.span) end
end

--- A new length or setting starts from the best version again.
local function first_version()
  S.settings.avoid = "none"
  S.settings.version = 1
  S.note = nil
end

local function settings_changed()
  first_version()
  if S.bed then request_fit(S.target) end
end

--- Beats per bar: the bar lines move, so the bed is analysed again (once) and re-fitted.
local function set_bpb(n)
  S.settings.bpb = n
  if S.bed then start_info(S.bed.path) end
  settings_changed()
end

--- Re-fit to the nearest length the analyzer found with no rough join.
local function use_clean_length()
  local t = S.result and S.result.clean_length
  if not t then return end
  first_version(); set_target(t); request_fit(S.target)
end

--- "Try another version": avoid the jumps of every version so far.
local fit_under_selected                     -- defined with the selection helpers below

local function cut_info(bed) return core.cut_info(bed, S.result) end

--- Re-fit with one cut swapped for the next-best (other cuts may move to keep the length).
local function swap_cut(i)
  local cuts = cut_info(S.bed)
  if not cuts[i] or S.job then return end
  local all = {}
  for k, c in ipairs(cuts) do all[k] = c.jump end
  local prev = S.settings.avoid
  S.settings.avoid = prev ~= "none" and (prev .. "," .. cuts[i].jump) or cuts[i].jump
  request_fit(S.target, nil, { variant = table.concat(all, ","), swap = true, prev_avoid = prev })
end

local function try_another()
  local bed = S.bed
  local cur = S.result and core.jumps_string(S.result) or (bed.meta and bed.meta.cur) or "none"
  if cur == "none" then
    S.message = "This length needs no cuts, so there's only one version."
    return
  end
  local avoid = S.settings.avoid ~= "none" and (S.settings.avoid .. "," .. cur) or cur
  S.settings.avoid = avoid
  request_fit(S.target, nil, { variant = cur })
end

-- After our own edits the project state count moves; don't mistake that for a user drag.
local function note_own_edit()
  S.state_count = R.GetProjectStateChangeCount(0)
end

local function poll_jobs()
  for path, i in pairs(S.infos) do
    if i.job then
      local st, res = core.poll(i.job)
      if st == "done" then S.infos[path] = res
      elseif st == "error" then S.infos[path] = { failed = true }; S.error = res end
    end
  end
  if S.job then
    local st, res = core.poll(S.job)
    if st ~= "running" then
      local job = S.job
      S.job = nil
      if st == "done" and job.swap and core.jumps_string(res) == job.variant then
        S.settings.avoid = job.prev_avoid           -- nothing changed: leave the bed as it is
        S.message = nil
        S.note = "There's no other good cut near there."
      elseif st == "done" and job.variant and core.jumps_string(res) == job.variant then
        -- nothing different left within the quality limit: back to the best version
        first_version()
        S.message = nil
        S.note = "No other good versions at this length, so this is the best one again."
        request_fit(S.target)
      elseif st == "done" then
        local bed = S.bed and core.refresh_bed(S.bed)
        if bed then
          if job.variant then S.settings.version = (tonumber(S.settings.version) or 1) + 1; S.note = nil end
          local made, perr = core.apply(bed, res, S.settings, job.position)
          note_own_edit()
          S.result = made and res or nil
          S.message, S.error = nil, perr
          local fresh = core.refresh_bed(bed) or bed
          for i = 0, R.CountSelectedMediaItems(0) - 1 do
            local it = R.GetSelectedMediaItem(0, i)
            local b = core.bed_from_item(it)
            if b and b.chain_id then fresh = b; break end
          end
          S.bed = fresh
          S.sel_item = core.selection().key
        end
      else
        S.error, S.message = res, nil
      end
    end
  end
  if S.queued and not S.job and not (S.bed and analysing(S.bed.path)) then
    local q = S.queued
    S.queued = nil
    request_fit(q.target, q.position, q.opts)
  end
end

--- Fit the bed to the span of the other selected items and line it up with them.
fit_under_selected = function()
  local a, b = core.others_span(S.bed)            -- fresh: the selection may have just changed
  if not a then return false end
  first_version(); set_target(b - a); request_fit(S.target, a)
  return true
end

local function watch_project()
  -- selection: the bed stays while any of its items is still selected, so other items (the
  -- speech) can be added to the selection; otherwise the first selected item is the bed
  S.sel = core.selection()                   -- once per frame; the drawing code reuses it
  local key = S.sel.key
  if key ~= S.sel_item then
    S.sel_item = key
    local keep = false
    if S.bed then
      for _, it in ipairs(S.bed.items) do
        if R.ValidatePtr2(0, it, "MediaItem*") and R.IsMediaItemSelected(it) then keep = true; break end
      end
    end
    local sel = R.GetSelectedMediaItem(0, 0)
    if not keep and sel then
      local bed = core.bed_from_item(sel)
      if bed then load_bed(bed) end
    end
  end
  -- drag-to-resize: a new user edit (not an undo) changed a refitted bed's length
  local count = R.GetProjectStateChangeCount(0)
  if count ~= S.state_count then
    S.state_count = count
    if S.bed and not S.job then
      local before = S.bed
      local bed = core.refresh_bed(S.bed)
      if not bed then S.bed = nil; S.sel_item = nil; return end   -- reload from the selection
      S.bed = bed
      local last_undo = R.Undo_CanUndo2(0) or ""
      local user_edit = R.Undo_CanRedo2(0) == nil and not (last_undo:find("^YS Refit") or last_undo:find("^Reaper Refit"))
      -- only a drag of the bed's right edge: a ripple edit elsewhere that moves the bed's
      -- pieces (and so changes its length) leaves it alone
      local dragged = S.follow_drag and user_edit and bed.chain_id and bed.built_length
        and core.end_drag(before, bed)
      if dragged and math.abs(dragged - bed.built_length) > 0.005 then
        set_target(dragged)
        request_fit(dragged)
      end
    end
  end
end

-------------------------------------------------------------------------- drawing
local PALETTE = { 0x4C9BE8FF, 0xE8A33DFF, 0x5DBB7AFF, 0xC46FD6FF, 0xE06666FF, 0x4FC1C1FF, 0xB8B04AFF, 0x8C8CF0FF }

--- Two strips: the source with the parts in use, and the result in timeline order.
local function draw_map(bed)
  local items = bed.items
  local src_len = R.GetMediaSourceLength(R.GetMediaItemTake_Source(R.GetActiveTake(items[1])))
  if src_len <= 0 then return end
  local w = select(1, ImGui.GetContentRegionAvail(ctx))
  local dl = ImGui.GetWindowDrawList(ctx)
  local h, gap = 16, 22
  local label_w = 64
  local bar_w = math.max(40, w - label_w)
  local span = math.max(bed.span, 0.001)
  local x0, y0 = ImGui.GetCursorScreenPos(ctx)
  local bg = 0x80808040
  local dim = ImGui.GetColor(ctx, ImGui.Col_TextDisabled)
  local ty = (h - ImGui.GetTextLineHeight(ctx)) / 2
  ImGui.DrawList_AddText(dl, x0, y0 + ty, dim, "Original")
  ImGui.DrawList_AddText(dl, x0, y0 + gap + ty, dim, "Fitted")
  local bx = x0 + label_w
  ImGui.DrawList_AddRectFilled(dl, bx, y0, bx + bar_w, y0 + h, bg, 3)
  ImGui.DrawList_AddRectFilled(dl, bx, y0 + gap, bx + bar_w * math.min(1, span / math.max(span, src_len)), y0 + gap + h, bg, 3)
  local scale = bar_w / math.max(span, src_len)
  local hovered
  for i, it in ipairs(items) do
    local col = PALETTE[(i - 1) % #PALETTE + 1]
    local offs = R.GetMediaItemTakeInfo_Value(R.GetActiveTake(it), "D_STARTOFFS")
    local len = R.GetMediaItemInfo_Value(it, "D_LENGTH")
    local pos = R.GetMediaItemInfo_Value(it, "D_POSITION") - bed.start
    local sx1, sx2 = bx + offs / src_len * bar_w, bx + math.min(src_len, offs + len) / src_len * bar_w
    local rx1, rx2 = bx + pos * scale, bx + (pos + len) * scale
    ImGui.DrawList_AddRectFilled(dl, sx1, y0 + 2, math.max(sx1 + 1, sx2), y0 + h - 2, col, 2)
    ImGui.DrawList_AddRectFilled(dl, rx1, y0 + gap + 2, math.max(rx1 + 1, rx2), y0 + gap + h - 2, col, 2)
    if ImGui.IsMouseHoveringRect(ctx, sx1, y0, sx2, y0 + h) or ImGui.IsMouseHoveringRect(ctx, rx1, y0 + gap, rx2, y0 + gap + h) then
      hovered = string.format("Section %d: plays source %s – %s at %s", i, fmt(offs, 1), fmt(offs + len, 1), fmt(pos, 1))
    end
  end
  local ka, kb = tostring(S.settings.keep):match("^([%d.]+)%-([%d.]+)$")
  if ka then
    local k1, k2 = bx + tonumber(ka) / src_len * bar_w, bx + tonumber(kb) / src_len * bar_w
    ImGui.DrawList_AddRect(dl, k1, y0, math.max(k1 + 2, k2), y0 + h, 0xFFFFFFFF, 2, 0, 2)
    if ImGui.IsMouseHoveringRect(ctx, k1, y0, k2, y0 + h) then
      hovered = string.format("Kept whole: %s – %s", fmt(tonumber(ka), 1), fmt(tonumber(kb), 1))
    end
  end
  -- a dot under each cut, coloured by how well it joins; click one to try another cut there
  local cuts = cut_info(bed)
  local my, rdot = y0 + gap + h + 7, 4
  local QCOL = { smooth = 0x5DBB7AFF, ok = 0xE8A33DFF, rough = 0xE06666FF }
  local clicked
  for i = 2, #items do
    local c = cuts[i - 1]
    if c then
      local it = items[i]
      local at = R.GetMediaItemInfo_Value(it, "D_POSITION") - bed.start + R.GetMediaItemInfo_Value(it, "D_FADEINLEN")
      local cx = bx + at * scale
      local over = ImGui.IsMouseHoveringRect(ctx, cx - 7, my - 7, cx + 7, my + 7)
      ImGui.DrawList_AddCircleFilled(dl, cx, my, over and rdot + 1.5 or rdot, QCOL[c.quality] or QCOL.ok)
      if over then
        hovered = string.format("Cut %d at %s · %s join\nClick to try a different cut here", i - 1, fmt(at, 1), c.quality)
        if ImGui.IsMouseClicked(ctx, 0) and ImGui.IsWindowHovered(ctx) then clicked = i - 1 end
      end
    end
  end
  ImGui.Dummy(ctx, w, gap + h + 14)
  if hovered then ImGui.SetTooltip(ctx, hovered) end
  if clicked then swap_cut(clicked) end
end

--- A section heading: the same gap above every section, then a dim label.
local function heading(text)
  ImGui.Dummy(ctx, 0, GAP)
  ImGui.TextDisabled(ctx, text)
end

local function help(text)
  ImGui.SameLine(ctx)
  ImGui.TextDisabled(ctx, "(?)")
  if ImGui.IsItemHovered(ctx) then ImGui.SetTooltip(ctx, text) end
end

local function tooltip(text)
  if ImGui.IsItemHovered(ctx, ImGui.HoveredFlags_AllowWhenDisabled) then ImGui.SetTooltip(ctx, text) end
end

--- Put the bed back to one plain item.
local function restore_original()
  local plain = core.restore(S.bed)
  note_own_edit()
  S.result, S.note, S.ask_short = nil, nil, false
  S.bed = core.bed_from_item(plain)
  S.sel_item = nil
  set_target(S.bed.span)
end

--- A button with a drawn "reset" arrow (a circle with an arrowhead), so it doesn't depend on
--- the font having an arrow symbol.
local function reset_button(id, w)
  local pressed = ImGui.Button(ctx, id, w, ROW_H)
  local x1, y1 = ImGui.GetItemRectMin(ctx)
  local x2, y2 = ImGui.GetItemRectMax(ctx)
  local dl = ImGui.GetWindowDrawList(ctx)
  local col = ImGui.GetColor(ctx, ImGui.Col_Text)
  local r = (y2 - y1) * 0.22
  local cx, cy = (x1 + x2) / 2, (y1 + y2) / 2 + r * 0.1   -- the arrowhead makes it look high
  local top = -math.pi / 2
  ImGui.DrawList_PathArcTo(dl, cx, cy, r, top + 0.35, top + 2 * math.pi - 0.9, 24)
  ImGui.DrawList_PathStroke(dl, col, ImGui.DrawFlags_None, 2)
  local ax, ay, a = cx, cy - r, r * 0.5               -- arrowhead at the top, pointing left
  ImGui.DrawList_AddTriangleFilled(dl, ax - a, ay, ax + a * 0.3, ay - a, ax + a * 0.3, ay + a, col)
  return pressed
end

--- A button with a drawn minus or plus, centred exactly (the font's signs sit low).
local function sign_button(id, w, plus)
  local pressed = ImGui.Button(ctx, id, w, ROW_H)
  local x1, y1 = ImGui.GetItemRectMin(ctx)
  local x2, y2 = ImGui.GetItemRectMax(ctx)
  local dl = ImGui.GetWindowDrawList(ctx)
  local col = ImGui.GetColor(ctx, ImGui.Col_Text)
  local cx, cy = (x1 + x2) / 2, (y1 + y2) / 2
  local a = math.floor((y2 - y1) * 0.2 + 0.5)
  ImGui.DrawList_AddLine(dl, cx - a, cy, cx + a, cy, col, 1.5)
  if plus then ImGui.DrawList_AddLine(dl, cx, cy - a, cx, cy + a, col, 1.5) end
  return pressed
end

local function section_index(section)
  for i, v in ipairs(core.SECTION_STOPS) do
    if tostring(v) == tostring(section) then return i end
  end
  return #core.SECTION_STOPS
end

local function section_label(i)
  local v = core.SECTION_STOPS[i]
  if v == "long" then return "Long: as few cuts as possible" end
  return string.format("About %d bars between cuts", v)
end

--- One-time setup, shown instead of everything else until the analyzer's Python exists. It
--- starts by itself; if there's no Python on this Mac it asks before downloading uv.
local function start_setup(opts)
  local job, err = core.start_setup(opts)
  S.setup, S.setup_error, S.setup_need_uv, S.setup_progress = job, err, false, ""
end

local function setup_frame()
  if S.setup then
    local st, msg = core.poll_setup(S.setup)
    if st == "done" then
      S.setup, S.infos, S.error = nil, {}, nil
      S.bed, S.sel_item = nil, nil                       -- reload the selected bed
      return false
    elseif st == "running" then
      if msg ~= "" then S.setup_progress = msg end
    elseif st == "need_uv" then
      S.setup, S.setup_need_uv = nil, true
    else
      S.setup, S.setup_error = nil, msg
    end
  end
  if core.python_ready() and not S.setup then return false end
  if not S.setup and not S.setup_tried then             -- first time: just start
    S.setup_tried = true
    start_setup()
  end
  heading("One-time setup")
  if S.setup_need_uv then
    ImGui.TextWrapped(ctx, core.NEED_UV_TEXT)
    ImGui.Dummy(ctx, 0, 2)
    if button("Download and set up", -1, true) then start_setup({ install_uv = true }) end
  elseif S.setup then
    ImGui.TextWrapped(ctx, "Getting the beat analysis ready (Python and a few libraries). "
      .. "This happens once and usually takes under a minute.")
    ImGui.Dummy(ctx, 0, 2)
    ImGui.BeginDisabled(ctx, true)
    button(string.format("Setting up… %d s", math.floor(R.time_precise() - S.setup.started)), -1)
    ImGui.EndDisabled(ctx)
    if S.setup_progress and S.setup_progress ~= "" then ImGui.TextDisabled(ctx, S.setup_progress) end
  else
    ImGui.TextWrapped(ctx, "The beat analysis isn't set up yet.")
    ImGui.Dummy(ctx, 0, 2)
    if button("Try again", -1, true) then start_setup() end
  end
  if S.setup_error then
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, 0xE06666FF)
    ImGui.TextWrapped(ctx, S.setup_error)
    ImGui.PopStyleColor(ctx)
  end
  return true
end

local function frame()
  if setup_frame() then return end
  local bed = S.bed
  if not bed then
    ImGui.Dummy(ctx, 0, GAP)
    ImGui.Text(ctx, "Select a music bed on the timeline.")
    ImGui.TextDisabled(ctx, "Then type a length here, or just drag the bed's end.")
    return
  end
  local info = info_for(bed.path)

  -- what's selected
  local name = bed.name ~= "" and bed.name or bed.path:match("[^/\\]+$") or "?"
  ImGui.Text(ctx, name)
  if info then
    ImGui.TextDisabled(ctx, string.format("%s original · %.0f BPM", fmt(info.source_duration, 1), info.tempo_bpm))
  elseif analysing(bed.path) then
    local i = S.infos[ikey(bed.path)]
    ImGui.TextDisabled(ctx, string.format("Finding the beats… %d s (only the first time)",
      math.floor(R.time_precise() - i.job.started)))
  else
    ImGui.TextDisabled(ctx, " ")
  end
  if bed.error then
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, 0xE06666FF)
    ImGui.TextWrapped(ctx, bed.error)
    ImGui.PopStyleColor(ctx)
    return
  end
  if info and info.weak_beat then
    -- pads, ambient, rubato: cuts can't land on a beat, so shorter lengths fade out
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, 0xE8A33DFF)
    ImGui.TextWrapped(ctx, "This music has no clear beat, so cuts may be heard.")
    ImGui.PopStyleColor(ctx)
    local cf, fade = ImGui.Checkbox(ctx, "Shorten it with a fade-out instead", S.settings.ending ~= "cut")
    if cf then S.settings.ending = fade and "auto" or "cut"; settings_changed() end
    help("Plays from the start and fades out at the length. Longer lengths still use cuts.")
  end

  -- length ----------------------------------------------------------------------------
  heading("Length")
  local w = select(1, ImGui.GetContentRegionAvail(ctx))
  ImGui.PushFont(ctx, CTRL)
  ImGui.SetNextItemWidth(ctx, w - 2 * SQ - 2 * SPACING)
  -- No EnterReturnsTrue: with it, ReaImGui keeps the typed text to itself until Enter, so
  -- clicking Go (or anywhere else) dropped what was typed. Without it the text is live.
  local _, txt = ImGui.InputText(ctx, "##len", S.target_text, ImGui.InputTextFlags_AutoSelectAll)
  ImGui.PopFont(ctx)
  local typing = ImGui.IsItemActive(ctx)
  if typing then S.target_text = txt end
  local function fit_typed(text)
    local t = core.parse_time(text)
    if t and t >= MIN_LENGTH then first_version(); set_target(t); request_fit(S.target)
    else S.target_text = fmt(S.target) end
  end
  -- Enter, Tab or a click elsewhere ends the edit. Escape puts the old text back: no fit then.
  if ImGui.IsItemDeactivatedAfterEdit(ctx) then
    local t = core.parse_time(txt)
    if t and math.abs(t - S.target) < 0.0005 then S.target_text = fmt(S.target)
    else fit_typed(txt); S.typed_at = R.time_precise() end
  end
  local over_length = ImGui.IsItemHovered(ctx)
  tooltip("Type a length, like 1:45 or 105, then click Go or press Enter. Or scroll over it to change it a bar at a time.")
  ImGui.SameLine(ctx)
  -- pressing Go ends the edit first, which already fitted: don't fit the same length twice
  if button("Go", SQ, true) and not (S.typed_at and R.time_precise() - S.typed_at < 1) then
    fit_typed(S.target_text)
  end
  tooltip("Fit the bed to this length")
  ImGui.SameLine(ctx)
  ImGui.BeginDisabled(ctx, not bed.chain_id or S.job ~= nil)
  if reset_button("##restore", SQ) then restore_original() end
  ImGui.EndDisabled(ctx)
  tooltip(bed.chain_id and "Restore original: put the bed back to one plain item" or "Restore original (nothing to restore yet)")

  -- a bar either way, and another version at the same length
  local bar = info and info.bar_seconds
  ImGui.BeginDisabled(ctx, not bar)
  if sign_button("##shorter", SQ, false) then first_version(); set_target(math.max(MIN_LENGTH, S.target - bar)); request_fit(S.target) end
  over_length = over_length or ImGui.IsItemHovered(ctx)
  tooltip(bar and string.format("One bar shorter (%.2f s)", bar) or "One bar shorter")
  ImGui.SameLine(ctx)
  if sign_button("##longer", SQ, true) then first_version(); set_target(S.target + bar); request_fit(S.target) end
  over_length = over_length or ImGui.IsItemHovered(ctx)
  tooltip(bar and string.format("One bar longer (%.2f s)", bar) or "One bar longer")
  ImGui.EndDisabled(ctx)
  ImGui.SameLine(ctx)
  local can_vary = bed.chain_id and not S.job and not (S.result and S.result.mode ~= "fit")
  ImGui.BeginDisabled(ctx, not can_vary)
  if button("Try another version", -1) then try_another() end
  ImGui.EndDisabled(ctx)
  tooltip("Same length, different cuts. Undo goes back to the previous version.")
  -- scroll over the length: a bar per notch, fitted once the wheel stops
  local wheel = ImGui.GetMouseWheel(ctx)
  if bar and over_length and not typing and wheel ~= 0 then
    local notches = wheel > 0 and math.max(1, math.floor(wheel + 0.5)) or math.min(-1, math.ceil(wheel - 0.5))
    first_version()
    set_target(math.max(MIN_LENGTH, S.target + notches * bar))
    S.wheel_fit_at = R.time_precise() + 0.4
  end

  -- a time selection is another way to give the length: offered only while there is one
  local ts, te = R.GetSet_LoopTimeRange2(0, false, false, 0, 0, false)
  if te - ts >= 0.01 then
    if button(string.format("Use time selection (%s)", fmt(te - ts, 1)), -1, true) then
      first_version(); set_target(te - ts); request_fit(S.target, ts)
    end
    tooltip("Fit the bed to the time selection and move it to the selection's start")
  end
  local oa, ob, on = core.others_span(bed, S.sel)
  if oa then
    if button(string.format("Fit under selected item%s (%s)", on == 1 and "" or "s", fmt(ob - oa, 1)), -1, true) then
      fit_under_selected()
    end
    tooltip("Fit the bed to the span of the other selected items (the speech, say) and line it up with them")
  end

  -- too short for the real intro and ending: ask once how to handle it
  if S.ask_short then
    ImGui.Dummy(ctx, 0, 2)
    ImGui.TextWrapped(ctx, string.format("%s is shorter than this bed's intro and ending together (%s).",
      fmt(S.target, 1), fmt(info.min_duration, 1)))
    local half = (w - SPACING) / 2
    if button("Fade out the end", half, true) then S.settings.short = "fade"; request_fit(S.target) end
    tooltip("Play from the start and fade out, ending exactly at this length")
    ImGui.SameLine(ctx)
    if button("Start later", half, true) then S.settings.short = "late"; request_fit(S.target) end
    tooltip("Start on a later bar line and keep the real ending (accurate to about half a bar)")
  end

  -- sections ----------------------------------------------------------------------------
  heading("Sections")
  local idx = section_index(S.settings.section)
  ImGui.SetNextItemWidth(ctx, -1)
  ImGui.PushFont(ctx, CTRL)
  local changed, v = ImGui.SliderInt(ctx, "##sections", idx, 1, #core.SECTION_STOPS, section_label(idx),
    ImGui.SliderFlags_NoInput)
  ImGui.PopFont(ctx)
  if changed then S.settings.section = core.SECTION_STOPS[v]; S.settings.cuts = "auto" end
  if ImGui.IsItemDeactivatedAfterEdit(ctx) then settings_changed() end
  local l, r = "Short: more cuts, more variety", "Long: fewer cuts"
  local x0 = ImGui.GetCursorPosX(ctx)
  ImGui.TextDisabled(ctx, l)
  ImGui.SameLine(ctx, x0 + math.max(0, w - select(1, ImGui.CalcTextSize(ctx, r))))
  ImGui.TextDisabled(ctx, r)
  if S.settings.cuts ~= "auto" then
    ImGui.TextWrapped(ctx, string.format("Fixed at %s cuts by the quick action. Move the slider to change it.", tostring(S.settings.cuts)))
  end

  -- keep a part (e.g. the hook) whole
  ImGui.Dummy(ctx, 0, 2)
  local ka, kb = tostring(S.settings.keep):match("^([%d.]+)%-([%d.]+)$")
  if ka then
    local btn = "Don't keep"
    local bw = 2 * SQ + SPACING
    local x0, y = ImGui.GetCursorPosX(ctx), ImGui.GetCursorPosY(ctx)
    ImGui.SetCursorPosY(ctx, y + (ROW_H - ImGui.GetTextLineHeight(ctx)) / 2)
    ImGui.Text(ctx, string.format("Keeping %s – %s of the original", fmt(tonumber(ka), 1), fmt(tonumber(kb), 1)))
    ImGui.SameLine(ctx, x0 + w - bw)
    ImGui.SetCursorPosY(ctx, y)
    if button(btn, bw) then S.settings.keep = "none"; settings_changed() end
  else
    local s0, s1 = math.max(ts, bed.start), math.min(te, bed.start + bed.span)
    local usable = te - ts > 0.01 and s1 - s0 > 0.5
    ImGui.BeginDisabled(ctx, not usable)
    if button("Keep the selected part", -1) then
      local a, ia = core.source_time(bed, s0 + 1e-4)
      local b, ib = core.source_time(bed, s1 - 1e-4)
      if not a or not b then
        S.error = "Select a part of the bed to keep."
      elseif ia ~= ib then
        S.error = "That selection crosses a cut. Select a part inside one section, or restore the original first."
      else
        S.settings.keep = string.format("%.3f-%.3f", a, b)
        settings_changed()
      end
    end
    ImGui.EndDisabled(ctx)
    tooltip(usable and "Keep this part (the hook, say) whole: the fit never cuts inside it"
      or "Make a time selection over the part of the bed you want to keep whole")
  end

  -- result ------------------------------------------------------------------------------
  heading("Result")
  if bed.chain_id then draw_map(bed) end
  if S.message then
    local secs = S.job and R.time_precise() - S.job.started or 0
    ImGui.TextDisabled(ctx, secs >= 2 and string.format("%s %d s", S.message, math.floor(secs)) or S.message)
    if S.job and secs >= 2 then
      ImGui.SameLine(ctx)
      if ImGui.SmallButton(ctx, "Cancel") then cancel_fit() end
      tooltip("Stop this fit; the bed stays as it is")
    end
  elseif S.result then
    local res = S.result
    local what = res.mode == "fade" and "fade-out ending" or res.mode == "late" and "starts later"
      or string.format("%d cut%s", res.cuts, res.cuts == 1 and "" or "s")
    ImGui.Text(ctx, string.format("%s · %s", fmt(res.result_duration), what))
    local details = {}
    local off = res.result_duration - res.target_duration
    if math.abs(off) >= 0.001 then
      details[#details + 1] = string.format(res.mode == "late" and "%+.2f s: starts on a bar line"
        or "%+.2f s: cuts land on the beat", off)
    end
    local ver = tonumber(S.settings.version) or 1
    if ver > 1 then details[#details + 1] = "version " .. ver end
    -- Sections asks for more cuts than the fit made: more would loop the same passage
    local info_now = info_for(bed.path)
    if res.mode == "fit" and res.section_bars and info_now and info_now.bar_seconds then
      local want = math.floor(res.target_duration / (res.section_bars * info_now.bar_seconds) + 0.5) - 1
      if want - res.cuts >= 3 and res.cuts < want * 0.6 then
        details[#details + 1] = "fewer cuts than Sections asks for: more would repeat the same passages"
      end
    end
    local rough = 0
    for _, j in ipairs(res.jumps or {}) do if j.quality == "rough" then rough = rough + 1 end end
    if rough > 0 then
      details[#details + 1] = string.format("%d rough join%s: click a red dot to swap it", rough, rough == 1 and "" or "s")
    end
    if #details > 0 then
      ImGui.PushStyleColor(ctx, ImGui.Col_Text, (ImGui.GetStyleColor(ctx, ImGui.Col_TextDisabled)))
      ImGui.TextWrapped(ctx, table.concat(details, " · "))
      ImGui.PopStyleColor(ctx)
    end
    -- no clean path reaches this length: offer the nearest one that has no rough join
    if rough > 0 and res.clean_length then
      if button(string.format("Use %s: no rough joins", fmt(res.clean_length)), 0, true) then
        use_clean_length()
      end
      help("The nearest length where every join is a good match. It moves the bed's end.")
    end
  elseif bed.chain_id then
    ImGui.Text(ctx, string.format("%s · %d cut%s", fmt(bed.span), #bed.items - 1, #bed.items == 2 and "" or "s"))
  else
    ImGui.TextDisabled(ctx, "Not refitted yet. Type a length or drag the bed's end.")
  end
  if S.note then ImGui.TextWrapped(ctx, S.note) end
  if S.error then
    ImGui.PushStyleColor(ctx, ImGui.Col_Text, 0xE06666FF)
    ImGui.TextWrapped(ctx, S.error)
    ImGui.PopStyleColor(ctx)
  end

  -- everything else, out of the way
  ImGui.Dummy(ctx, 0, GAP)
  if S.open_options then ImGui.SetNextItemOpen(ctx, true); S.open_options = nil end   -- tests
  if ImGui.CollapsingHeader(ctx, "Options") then
    local cdk, dk = ImGui.Checkbox(ctx, "Dock in REAPER's docker", S.docked)
    if cdk then S.dock_request = dk and (S.dock_id < 0 and S.dock_id or -1) or 0 end
    help("Puts the panel in a REAPER docker, like the Mixer. You can also drag the title bar onto a docker. It reopens where you left it.")
    local cd, fd = ImGui.Checkbox(ctx, "Re-fit when I drag the bed's end", S.follow_drag)
    if cd then S.follow_drag = fd; set_pref("follow_drag", fd) end
    help("While this panel is open, drag the right edge of a refitted bed. It re-fits to the new length when you let go.")
    local SHORT = { { "none", "Ask" }, { "fade", "Fade out the end" }, { "late", "Start later, keep the ending" } }
    local cur = 1
    for i, o in ipairs(SHORT) do if o[1] == S.settings.short then cur = i end end
    ImGui.Text(ctx, "Very short lengths")
    help("For lengths shorter than the bed's intro and ending together.")
    ImGui.SetNextItemWidth(ctx, -1)
    if ImGui.BeginCombo(ctx, "##short", SHORT[cur][2]) then
      for i, o in ipairs(SHORT) do
        if ImGui.Selectable(ctx, o[2], i == cur) and i ~= cur then
          S.settings.short = o[1]
          if too_short(S.target) then settings_changed() end
        end
      end
      ImGui.EndCombo(ctx)
    end
    local BPB = { { 4, "4 (most music)" }, { 3, "3 (3/4, waltz)" }, { 2, "2 (6/8 or 12/8 felt in two)" },
      { 6, "6 (6/8 felt in six)" }, { 5, "5" }, { 7, "7" } }
    local bcur = 1
    for i, o in ipairs(BPB) do if o[1] == (tonumber(S.settings.bpb) or 4) then bcur = i end end
    ImGui.Text(ctx, "Beats per bar")
    help("Where the bar lines fall. Cuts land on them, and Sections counts them.")
    ImGui.SetNextItemWidth(ctx, -1)
    if ImGui.BeginCombo(ctx, "##bpb", BPB[bcur][2]) then
      for i, o in ipairs(BPB) do
        if ImGui.Selectable(ctx, o[2], i == bcur) and i ~= bcur then set_bpb(o[1]) end
      end
      ImGui.EndCombo(ctx)
    end
    local cb, keep = ImGui.Checkbox(ctx, "Keep bars intact", S.settings.snap == "bar")
    if cb then S.settings.snap = keep and "bar" or "beat"; settings_changed() end
    help("Never drop or add a beat. The length is then accurate to half a bar instead of half a beat.")
    local xauto = S.settings.xfade == "auto"
    local cx, xa = ImGui.Checkbox(ctx, "Automatic crossfade length", xauto)
    if cx then S.settings.xfade = xa and "auto" or 0.5; settings_changed() end
    help("About one beat, kept between 0.3 and 0.6 s.")
    if not xauto then
      ImGui.SetNextItemWidth(ctx, -1)
      local cxf, xf = ImGui.SliderDouble(ctx, "##xf", tonumber(S.settings.xfade) or 0.5, 0.05, 1.5, "Crossfade %.2f s")
      if cxf then S.settings.xfade = xf end
      if ImGui.IsItemDeactivatedAfterEdit(ctx) then settings_changed() end
    end
  end
  if S.scroll_bottom then ImGui.SetScrollHereY(ctx, 1.0); S.scroll_bottom = nil end   -- tests
end

-------------------------------------------------------------------------- main loop
local function loop()
  poll_jobs()
  watch_project()
  if S.wheel_fit_at and R.time_precise() >= S.wheel_fit_at then
    S.wheel_fit_at = nil
    request_fit(S.target)
  end
  ImGui.SetNextWindowSize(ctx, 380, 470, ImGui.Cond_FirstUseEver)
  -- never smaller than usable, even if a saved size is tiny (seen after dock/undock in tests)
  ImGui.SetNextWindowSizeConstraints(ctx, 300, 240, 10000, 10000)
  if S.dock_request then ImGui.SetNextWindowDockID(ctx, S.dock_request); S.dock_request = nil end
  ImGui.PushFont(ctx, BODY)
  ImGui.PushStyleColor(ctx, ImGui.Col_WindowBg, ImGui.GetStyleColor(ctx, ImGui.Col_WindowBg) | 0xFF)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_WindowPadding, 12, 10)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FramePadding, PAD_X, PAD_Y)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_ItemSpacing, SPACING, SPACING)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FrameRounding, 4)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_GrabRounding, 4)
  ImGui.PushStyleVar(ctx, ImGui.StyleVar_FrameBorderSize, 1)
  for _, c in ipairs(THEME) do ImGui.PushStyleColor(ctx, c[1], c[2]) end
  local visible, open = ImGui.Begin(ctx, WINDOW_TITLE, true)
  if visible then
    local id = ImGui.GetWindowDockID(ctx)
    S.docked = ImGui.IsWindowDocked(ctx) and id < 0
    local remember = S.docked and id or 0
    if remember ~= tonumber(R.GetExtState(core.EXT, "dock_id") or "") then
      R.SetExtState(core.EXT, "dock_id", tostring(remember), true)
    end
    if S.docked then S.dock_id = id end
    -- the height ImGui gives the length field, measured inside the window (its font scale
    -- is known only here), so buttons on the same row match it
    ImGui.PushFont(ctx, CTRL)
    ROW_H = ImGui.GetFrameHeight(ctx)
    SQ = math.floor(ROW_H * 1.5 + 0.5)
    ImGui.PopFont(ctx)
    frame()
    ImGui.End(ctx)
  end
  ImGui.PopStyleColor(ctx, #THEME)
  ImGui.PopStyleVar(ctx, 6)
  ImGui.PopStyleColor(ctx)
  ImGui.PopFont(ctx)
  if REAPER_REFIT_PANEL_HOOK then
    REAPER_REFIT_PANEL_HOOK(S, { request_fit = request_fit, set_target = set_target, core = core,
      try_another = try_another, settings_changed = settings_changed, first_version = first_version,
      swap_cut = swap_cut, cut_info = cut_info, fit_under_selected = fit_under_selected,
      start_setup = start_setup, use_clean_length = use_clean_length, cancel_fit = cancel_fit,
      info_for = info_for, set_bpb = set_bpb })
  end
  if open and not S.quit then R.defer(loop) end
end

R.defer(loop)
