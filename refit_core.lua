-- YS Refit: shared core for the REAPER actions (panel and quick fit).
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Copyright (C) 2026 joelyeaton. Free software under the GNU GPL, version 3 or later (see LICENSE).
--
-- A "bed" is either a plain audio item or a refit chain: the items one refit produced,
-- tagged with P_EXT:ReaperRefit (chain id + settings) and grouped. Re-fitting a chain
-- rebuilds it from its first item, so take FX, volume, colour and the outer fades carry over.

local R = reaper
local core = {}

core.EXT = "ReaperRefit"                 -- ExtState section and P_EXT key
core.FADE_SHAPE_EQUAL_POWER = 7          -- REAPER shape 7: -3.0 dB at the midpoint (measured)
core.FADE_SHAPE_LINEAR = 0               -- REAPER shape 0: -6.0 dB at the midpoint (equal gain)
-- REAPER 7.82: setting D_FADE*DIR resets C_FADE*SHAPE to -1, so DIR is always set first.

local script_dir = debug.getinfo(1, "S").source:match("^@(.*[/\\])") or "./"
-- Two layouts: a checkout of the source repo (scripts in reaper/, analyzer in ../refit/,
-- Python in ../.venv), or a ReaPack install (everything in one folder, refit/ beside the
-- scripts, Python in REAPER's resource folder so updates never touch it).
local repo_dir = script_dir:gsub("[/\\]reaper[/\\]$", "/")
core.repo_dir = repo_dir
core.venv_dir = repo_dir ~= script_dir and repo_dir .. ".venv"
  or R.GetResourcePath() .. "/reaper-refit/venv"

-- section: preferred section length in bars (4, 8, 16, 32) or "long" (as few cuts as possible)
-- short:   for lengths shorter than the intro + ending: "fade" (fade out the end), "late"
--          (start later, keep the real ending) or "none" (ask)
-- keep:    "A-B", a part of the source (seconds) that must play whole, or "none"
-- avoid:   "from:to,..." jumps used by earlier versions ("Try another version"), or "none"
-- bpb:     beats per bar (4; 3 for 3/4; 2 for 6/8 felt in two)
-- ending:  shorter lengths: "auto" (fade out when the music has no clear beat), "cut", "fade"
core.DEFAULTS = { cuts = "auto", section = "long", xfade = "auto", snap = "beat", min_run_bars = 2,
  short = "none", keep = "none", avoid = "none", version = 1, bpb = 4, ending = "auto" }
core.SETTING_KEYS = { "cuts", "section", "xfade", "snap", "min_run_bars", "short", "keep", "avoid", "version",
  "bpb", "ending" }
core.SECTION_STOPS = { 4, 8, 16, 32, "long" }

-------------------------------------------------------------------------- small JSON decoder
function core.json_decode(s)
  local pos = 1
  local function ws() pos = s:find("[^ \t\r\n]", pos) or #s + 1 end
  local value
  local function str()
    local out, i = {}, pos + 1
    while true do
      local c = s:sub(i, i)
      if c == "" then error("unterminated string") end
      if c == '"' then pos = i + 1; return table.concat(out) end
      if c == "\\" then
        local n = s:sub(i + 1, i + 1)
        local map = { n = "\n", t = "\t", r = "\r", b = "\b", f = "\f", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
        if n == "u" then
          local cp = tonumber(s:sub(i + 2, i + 5), 16)
          if cp >= 0xD800 and cp <= 0xDBFF and s:sub(i + 6, i + 7) == "\\u" then
            local lo = tonumber(s:sub(i + 8, i + 11), 16)
            cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
            i = i + 6
          end
          out[#out + 1] = utf8.char(cp); i = i + 6
        else
          out[#out + 1] = map[n] or n; i = i + 2
        end
      else
        out[#out + 1] = c; i = i + 1
      end
    end
  end
  function value()
    ws()
    local c = s:sub(pos, pos)
    if c == "{" then
      local t = {}; pos = pos + 1; ws()
      if s:sub(pos, pos) == "}" then pos = pos + 1; return t end
      while true do
        ws(); local k = str(); ws()
        assert(s:sub(pos, pos) == ":", "expected ':'"); pos = pos + 1
        t[k] = value(); ws()
        local d = s:sub(pos, pos); pos = pos + 1
        if d == "}" then return t end
        assert(d == ",", "expected ','")
      end
    elseif c == "[" then
      local t = {}; pos = pos + 1; ws()
      if s:sub(pos, pos) == "]" then pos = pos + 1; return t end
      while true do
        t[#t + 1] = value(); ws()
        local d = s:sub(pos, pos); pos = pos + 1
        if d == "]" then return t end
        assert(d == ",", "expected ','")
      end
    elseif c == '"' then return str()
    elseif s:sub(pos, pos + 3) == "true" then pos = pos + 4; return true
    elseif s:sub(pos, pos + 4) == "false" then pos = pos + 5; return false
    elseif s:sub(pos, pos + 3) == "null" then pos = pos + 4; return nil
    else
      local num = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
      assert(num and #num > 0, "bad JSON at " .. pos)
      pos = pos + #num
      return tonumber(num)
    end
  end
  return value()
end

-------------------------------------------------------------------------- small helpers
function core.parse_time(s)
  s = (s or ""):gsub("%s", "")
  if s == "" then return nil end
  local v = 0
  for part in s:gmatch("[^:]+") do
    local n = tonumber(part); if not n then return nil end
    v = v * 60 + n
  end
  return v > 0 and v or nil
end

function core.fmt_time(t, decimals)
  local d = decimals or 3
  local sign = t < 0 and "-" or ""
  t = math.abs(t)
  local m = math.floor(t / 60)
  local s = t - m * 60
  if tonumber(string.format("%." .. d .. "f", s)) >= 60 then m, s = m + 1, 0 end
  return string.format("%s%d:%0" .. (d > 0 and (3 + d) or 2) .. "." .. d .. "f", sign, m, s)
end

local function shell_quote(p) return "'" .. tostring(p):gsub("'", "'\\''") .. "'" end
local function file_exists(p) local f = io.open(p, "r"); if f then f:close() end; return f ~= nil end
local function read_file(p) local f = io.open(p, "r"); if not f then return nil end; local t = f:read("a"); f:close(); return t end

local function serialize(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. tostring(t[k]) end
  return table.concat(parts, ";")
end

local function deserialize(s)
  local t = {}
  for k, v in (s or ""):gmatch("([^=;]+)=([^;]*)") do t[k] = tonumber(v) or v end
  return t
end

function core.copy_settings(s)
  local t = {}
  for k, v in pairs(core.DEFAULTS) do t[k] = v end
  for k, v in pairs(s or {}) do t[k] = v end
  return t
end

-------------------------------------------------------------------------- analyzer
function core.python_path()
  local py = R.GetExtState(core.EXT, "python")
  if py == "" then py = core.venv_dir .. "/bin/python" end
  return py
end

function core.python_ready()
  return file_exists(core.python_path())
end

--- Run setup.sh (Python environment for the analyzer) in the background.
--- opts.install_uv: allow downloading uv when there's no uv or Python on this Mac (ask first).
function core.start_setup(opts)
  local setup = core.repo_dir .. "setup.sh"
  if not file_exists(setup) then return nil, "setup.sh not found at:\n" .. setup end
  local d = R.GetResourcePath() .. "/reaper-refit"
  R.RecursiveCreateDirectory(d, 0)
  local log, done = d .. "/setup.log", d .. "/setup.done"
  os.remove(done)
  local env = "REFIT_TOOLS=" .. shell_quote(d .. "/tools")
  if opts and opts.install_uv then env = env .. " REFIT_INSTALL_UV=1" end
  os.execute("( " .. env .. " /bin/bash " .. shell_quote(setup) .. " " .. shell_quote(core.venv_dir) .. " > "
    .. shell_quote(log) .. " 2>&1; echo $? > " .. shell_quote(done) .. " ) &")
  return { log = log, done = done, started = R.time_precise() }
end

--- Returns "running", progress (the last line of the log), or "done", or "need_uv" (no uv or
--- Python found: ask, then start again with install_uv), or "error", message.
function core.poll_setup(job)
  local code = read_file(job.done)
  if not code then
    local logtext = read_file(job.log) or ""
    local last = logtext:match("([^\r\n]+)[\r\n]*$") or ""
    return "running", (last:gsub("^%s+", ""))
  end
  os.remove(job.done)
  if tonumber(code) == 0 and core.python_ready() then return "done" end
  if tonumber(code) == 3 then return "need_uv" end
  local logtext = read_file(job.log) or ""
  local msg = logtext:match("error: ([^\n]+)") or logtext:match("([^\n]+)%s*$") or "setup failed"
  return "error", msg .. "\n(full log: " .. job.log .. ")"
end

core.NEED_UV_TEXT = "YS Refit's beat analysis needs Python, and there's none on this Mac. "
  .. "It can download uv (a small Python installer from astral.sh, checked against its published "
  .. "checksum), which then fetches Python and the analysis libraries: about 150 MB in all. "
  .. "Everything goes in REAPER's resource folder (reaper-refit); nothing else on your Mac changes."

local job_seq = 0
local pruned = false
local function job_dir()
  local d = R.GetResourcePath() .. "/reaper-refit"
  R.RecursiveCreateDirectory(d, 0)
  if not pruned then
    -- files of jobs cancelled just before REAPER quit (nothing was left to tidy them)
    pruned = true
    os.execute("find " .. shell_quote(d) .. " -maxdepth 1 -name 'job-*' -mmin +60 -delete 2>/dev/null &")
  end
  return d
end

--- Build the analyzer command. mode = "info" or "fit". Returns cmd, out_json, log, done.
local function analyzer_command(path, mode, target, settings)
  local py, analyzer = core.python_path(), core.repo_dir .. "refit/analyzer.py"
  if not file_exists(py) then return nil, "Python not found at:\n" .. py .. "\n\nSee the README (setup)." end
  if not file_exists(analyzer) then return nil, "Analyzer not found at:\n" .. analyzer end
  job_seq = job_seq + 1
  local base = string.format("%s/job-%d-%d", job_dir(), math.floor(R.time_precise() * 1000) % 100000000, job_seq)
  local out, log, done = base .. ".json", base .. ".log", base .. ".done"
  local args = { shell_quote(py), shell_quote(analyzer), shell_quote(path), "--json", shell_quote(out), "--quiet" }
  local bpb = math.floor(tonumber(settings and settings.bpb) or 4)
  if bpb ~= 4 and bpb >= 2 and bpb <= 12 then args[#args + 1] = "--beats-per-bar " .. bpb end
  if mode == "info" then
    args[#args + 1] = "--info"
  else
    local s = core.copy_settings(settings)
    if s.ending == "cut" or s.ending == "fade" then args[#args + 1] = "--ending " .. s.ending end
    args[#args + 1] = string.format("--target %.6f", target)
    args[#args + 1] = "--cuts " .. tostring(s.cuts)
    if s.cuts == "auto" and tonumber(s.section) then
      args[#args + 1] = string.format("--section-bars %g", tonumber(s.section))
    end
    if s.xfade ~= "auto" and tonumber(s.xfade) then args[#args + 1] = string.format("--xfade %.4f", s.xfade) end
    args[#args + 1] = "--snap " .. (s.snap == "bar" and "bar" or "beat")
    args[#args + 1] = "--min-run-bars " .. math.max(1, math.floor(tonumber(s.min_run_bars) or 2))
    if s.short == "fade" or s.short == "late" then args[#args + 1] = "--short " .. s.short end
    if tostring(s.keep):match("^[%d.]+%-[%d.]+$") then args[#args + 1] = "--keep " .. s.keep end
    if tostring(s.avoid):match("^[%d:,]+$") then args[#args + 1] = "--avoid " .. s.avoid end
  end
  local extra = R.GetExtState(core.EXT, "args")
  if extra ~= "" then args[#args + 1] = extra end
  return table.concat(args, " "), out, log, done
end

local function collect(out, log)
  local text = read_file(out)
  local logtext = read_file(log) or ""
  if not text then
    -- the analyzer's last "error: ..." line, else the log's last line (not a whole traceback)
    local msg
    for m in logtext:gmatch("error: ([^\n]+)") do msg = m end
    if not msg then
      for line in logtext:gmatch("[^\n]+") do
        if line:match("%S") then msg = line:gsub("^%s+", "") end
      end
    end
    return nil, msg or "analyzer produced no output"
  end
  local ok, res = pcall(core.json_decode, text)
  if not ok then return nil, "could not read analyzer output: " .. tostring(res) end
  return res
end

--- Run the analyzer and wait (blocks REAPER while it runs).
function core.run_sync(path, mode, target, settings)
  local cmd, out, log = analyzer_command(path, mode, target, settings)
  if not cmd then return nil, out end
  os.execute(cmd .. " > " .. shell_quote(log) .. " 2>&1")
  local res, err = collect(out, log)
  os.remove(out); os.remove(log)
  return res, err
end

core.JOB_TIMEOUT = 600                  -- seconds; an analysis of a long bed takes about a minute

--- Start the analyzer in the background. Poll the returned job with core.poll(job); stop it
--- with core.cancel(job).
function core.start_async(path, mode, target, settings)
  local cmd, out, log, done = analyzer_command(path, mode, target, settings)
  if not cmd then return nil, out end
  local pid = done:gsub("%.done$", ".pid")
  os.execute("( " .. cmd .. " > " .. shell_quote(log) .. " 2>&1 & echo $! > " .. shell_quote(pid)
    .. "; wait $!; echo $? > " .. shell_quote(done) .. " ) &")
  return { out = out, log = log, done = done, pid = pid, started = R.time_precise(), mode = mode, target = target }
end

local function remove_job_files(job)
  os.remove(job.out); os.remove(job.log); os.remove(job.done)
  if job.pid then os.remove(job.pid) end
end

--- Stop a running analyzer job and remove its files.
function core.cancel(job)
  if not job or job.cancelled then return end
  job.cancelled = true
  local pid = tonumber((read_file(job.pid or "") or ""):match("%d+"))
  if pid then os.execute("kill " .. pid .. " 2>/dev/null") end
  -- the shell writes .done once the analyzer has gone; remove the files when it has
  local t0 = R.time_precise()
  local function tidy()
    if file_exists(job.done) or R.time_precise() - t0 > 10 then remove_job_files(job)
    else R.defer(tidy) end
  end
  tidy()
end

--- Returns "running", or "done", result, or "error", message. A job running longer than
--- core.JOB_TIMEOUT is stopped and reported as an error.
function core.poll(job)
  if not file_exists(job.done) then
    if R.time_precise() - job.started > (job.timeout or core.JOB_TIMEOUT) then
      core.cancel(job)
      return "error", string.format("The analysis took more than %s and was stopped.",
        core.fmt_time(job.timeout or core.JOB_TIMEOUT))
    end
    return "running"
  end
  local res, err = collect(job.out, job.log)
  remove_job_files(job)
  if res then return "done", res end
  return "error", err
end

-------------------------------------------------------------------------- beds and chains
local function get_meta(item)
  local ok, s = R.GetSetMediaItemInfo_String(item, "P_EXT:" .. core.EXT, "", false)
  if ok and s ~= "" then return deserialize(s) end
end

local function set_meta(item, meta)
  R.GetSetMediaItemInfo_String(item, "P_EXT:" .. core.EXT, meta and serialize(meta) or "", true)
end

local function source_file(take)
  local src = R.GetMediaItemTake_Source(take)
  local parent = R.GetMediaSourceParent(src)
  while parent do src = parent; parent = R.GetMediaSourceParent(src) end
  return R.GetMediaSourceFileName(src, "")
end

local function new_id()
  return string.format("%08x%04x", math.floor(R.time_precise() * 1000) % 0xffffffff, math.random(0, 0xffff))
end

--- A copied bed (duplicate, Alt-drag, copy and paste) keeps the chain id, so the items with
--- one id can be several beds. A bed is the run of touching items that contains `item`; a run
--- also ends where the item group changes or the piece number (`seg`) starts again. The same
--- piece number twice is a piece the user split (its second part carries on in the source
--- where the first part stops) or a copy placed flush after it (a one-piece bed, which isn't
--- grouped): a new run. `items` are sorted by position.
function core.run_of(items, item)
  local runs, run = {}, nil
  local prev_end, prev_group, prev_seg, prev_src_end
  for _, it in ipairs(items) do
    local pos = R.GetMediaItemInfo_Value(it, "D_POSITION")
    local len = R.GetMediaItemInfo_Value(it, "D_LENGTH")
    local group = R.GetMediaItemInfo_Value(it, "I_GROUPID")
    local take = R.GetActiveTake(it)
    local ofs = take and R.GetMediaItemTakeInfo_Value(take, "D_STARTOFFS") or 0
    local rate = take and R.GetMediaItemTakeInfo_Value(take, "D_PLAYRATE") or 1
    local m = get_meta(it)
    local seg = m and tonumber(m.seg)
    -- the next piece number continues a run across a gap: shortening a grouped bed by its
    -- right edge shrinks every piece, which leaves gaps between them
    local next_piece = seg and prev_seg and seg == prev_seg + 1
    local same_piece = seg and prev_seg and seg == prev_seg
    local split_part = same_piece and math.abs(ofs - prev_src_end) < 0.001
    if not run or (pos > prev_end + 0.01 and not next_piece) or group ~= prev_group
        or (seg and prev_seg and seg < prev_seg) or (same_piece and not split_part) then
      run = {}; runs[#runs + 1] = run
      prev_end = -math.huge
    end
    run[#run + 1] = it
    prev_end = math.max(prev_end, pos + len)
    prev_group, prev_seg, prev_src_end = group, seg, ofs + len * rate   -- source seconds
  end
  for _, r in ipairs(runs) do
    for _, it in ipairs(r) do if it == item then return r end end
  end
  return runs[1] or items
end

--- Describe the bed an item belongs to: { items, track, start, span, path, chain_id,
--- settings, built_length, name, error }.
function core.bed_from_item(item)
  if not item or not R.ValidatePtr2(0, item, "MediaItem*") then return nil, "no item" end
  local take = R.GetActiveTake(item)
  if not take or R.TakeIsMIDI(take) then return nil, "The selected item has no audio take." end
  local track = R.GetMediaItem_Track(item)
  local meta = get_meta(item)
  local items = { item }
  if meta and meta.id then
    items = {}
    for i = 0, R.CountTrackMediaItems(track) - 1 do
      local it = R.GetTrackMediaItem(track, i)
      local m = get_meta(it)
      if m and m.id == meta.id then items[#items + 1] = it end
    end
    table.sort(items, function(a, b)
      return R.GetMediaItemInfo_Value(a, "D_POSITION") < R.GetMediaItemInfo_Value(b, "D_POSITION")
    end)
    items = core.run_of(items, item)
  end
  local first, last = items[1], items[#items]
  local start = R.GetMediaItemInfo_Value(first, "D_POSITION")
  local span = R.GetMediaItemInfo_Value(last, "D_POSITION") + R.GetMediaItemInfo_Value(last, "D_LENGTH") - start
  local path = source_file(R.GetActiveTake(first))
  local _, name = R.GetSetMediaItemTakeInfo_String(R.GetActiveTake(first), "P_NAME", "", false)
  local saved
  if meta then
    saved = {}
    for _, k in ipairs(core.SETTING_KEYS) do saved[k] = meta[k] end
  end
  local shape = {}                       -- where each piece is: tells an end drag from a ripple
  for i, it in ipairs(items) do
    shape[i] = { R.GetMediaItemInfo_Value(it, "D_POSITION"), R.GetMediaItemInfo_Value(it, "D_LENGTH") }
  end
  local bed = {
    items = items, track = track, start = start, span = span, path = path, name = name, shape = shape,
    chain_id = meta and meta.id or nil, built_length = meta and tonumber(meta.len) or nil,
    meta = meta, settings = core.copy_settings(saved),
    target = meta and tonumber(meta.target) or span,
  }
  if math.abs(R.GetMediaItemTakeInfo_Value(R.GetActiveTake(first), "D_PLAYRATE") - 1) > 1e-9 then
    bed.error = "The item's playrate isn't 1.0. Reset it before refitting."
  elseif path == "" or not file_exists(path) then
    bed.error = "Can't find the item's source file."
  end
  return bed
end

--- If `bed`'s right edge was dragged since `before` (an earlier reading of it), the length
--- the user dragged it to; otherwise nil. A drag moves no piece and changes the last piece's
--- length. With item grouping on (REAPER's default) it changes every piece's length by the
--- same amount, except pieces REAPER stops at its smallest length when shortening, so the
--- smallest change is the drag. A ripple edit that moved pieces, a move of the whole bed, or
--- a trim of an earlier piece alone is something else.
function core.end_drag(before, bed)
  local a, b = before and before.shape, bed and bed.shape
  if not a or not b or #a ~= #b or #b == 0 then return nil end
  local eps, n = 1e-6, #b
  for i = 1, n do
    if math.abs(a[i][1] - b[i][1]) > eps then return nil end
  end
  local delta = b[n][2] - a[n][2]
  if math.abs(delta) <= eps then return nil end
  local others = false
  for i = 1, n - 1 do
    if math.abs(b[i][2] - a[i][2]) > eps then others = true end
  end
  if others then
    for i = 1, n do delta = math.min(delta, b[i][2] - a[i][2]) end
    for i = 1, n do       -- every piece moved by the drag, or stopped at REAPER's smallest length
      if math.abs(b[i][2] - a[i][2] - delta) > 1e-4 and b[i][2] > 0.05 then return nil end
    end
  end
  local span = a[n][1] + a[n][2] - a[1][1] + delta
  if span <= 0.05 then return nil end
  return span
end

--- Re-read a bed (its items may have changed). Returns nil if it no longer exists.
--- Undo/redo recreates items, so a refitted bed is found again by its chain id, not by the
--- item pointers it had.
function core.refresh_bed(bed)
  if bed.chain_id then
    -- the item with this id nearest where the bed started, on its track if it's still there:
    -- a copy of the bed elsewhere has the same id
    local best, best_d
    local same_track = R.ValidatePtr2(0, bed.track, "MediaTrack*")
    for i = 0, R.CountMediaItems(0) - 1 do
      local it = R.GetMediaItem(0, i)
      local m = get_meta(it)
      if m and m.id == bed.chain_id then
        local d = math.abs(R.GetMediaItemInfo_Value(it, "D_POSITION") - bed.start)
        if same_track and R.GetMediaItem_Track(it) ~= bed.track then d = d + 1e9 end
        if not best or d < best_d then best, best_d = it, d end
      end
    end
    return best and core.bed_from_item(best) or nil
  end
  for _, it in ipairs(bed.items) do
    if R.ValidatePtr2(0, it, "MediaItem*") then return core.bed_from_item(it) end
  end
end

local function strip_guids(chunk)
  return (chunk:gsub("\n%s*I?GUID [^\n]*", ""):gsub("\n%s*IID [^\n]*", ""):gsub("\n%s*<EXT.-\n%s*>", ""))
end

local function next_group_id()
  local maxg = 0
  for i = 0, R.CountMediaItems(0) - 1 do
    local g = R.GetMediaItemInfo_Value(R.GetMediaItem(0, i), "I_GROUPID")
    if g > maxg then maxg = g end
  end
  return maxg + 1
end

--- Crossfade shape for the edit into `seg`: linear where the analyzer found the two sides
--- strongly correlated (they'd swell under equal power), equal power otherwise.
local function edit_shape(seg)
  return seg.edit_shape == "linear" and core.FADE_SHAPE_LINEAR or core.FADE_SHAPE_EQUAL_POWER
end

local function set_fade(it, side, len, shape, dir)
  R.SetMediaItemInfo_Value(it, "D_FADE" .. side .. "LEN_AUTO", 0)
  R.SetMediaItemInfo_Value(it, "D_FADE" .. side .. "LEN", len)
  R.SetMediaItemInfo_Value(it, "D_FADE" .. side .. "DIR", dir)       -- before the shape (see top)
  R.SetMediaItemInfo_Value(it, "C_FADE" .. side .. "SHAPE", shape)
end

--- Replace the bed with the segments in `res` (analyzer output). `position` optionally moves
--- the bed. One undo step. Returns the new items.
local function join_jumps(res, fmt)
  local t = {}
  for _, j in ipairs(res and res.jumps or {}) do t[#t + 1] = fmt(j) end
  return #t > 0 and table.concat(t, ",") or "none"
end

--- The jumps of a fit as "from:to,..." (beats), "none" if it has none.
function core.jumps_string(res)
  return join_jumps(res, function(j) return string.format("%d:%d", j.from_beat, j.to_beat) end)
end

--- Each cut's rating as "s,o,r" (smooth / ok / rough), "none" if there are no cuts.
function core.quality_string(res)
  return join_jumps(res, function(j) return (j.quality or "ok"):sub(1, 1) end)
end

local QUALITY = { s = "smooth", o = "ok", r = "rough" }

--- The cuts of a bed: { { jump = "from:to", quality = "smooth"|"ok"|"rough" }, ... }, from the
--- fit just made (res) when it matches the bed, otherwise from what's stored on the bed.
function core.cut_info(bed, res)
  local n = #bed.items - 1
  local t = {}
  if res and res.mode == "fit" and #(res.jumps or {}) == n then
    for i, j in ipairs(res.jumps) do
      t[i] = { jump = string.format("%d:%d", j.from_beat, j.to_beat), quality = j.quality or "ok" }
    end
    return t
  end
  local m = bed.meta or {}
  local jumps, qs = {}, {}
  for j in tostring(m.cur or ""):gmatch("%d+:%d+") do jumps[#jumps + 1] = j end
  for q in tostring(m.q or ""):gmatch("[sor]") do qs[#qs + 1] = q end
  if #jumps ~= n then return {} end
  for i = 1, n do t[i] = { jump = jumps[i], quality = QUALITY[qs[i] or "o"] } end
  return t
end

-------------------------------------------------------------------------- selection
local MAX_SCAN = 500                     -- selected items looked at (a bed plus its speech)

--- The selected items (up to MAX_SCAN) and a key that changes when the selection does.
function core.selection()
  local n = R.CountSelectedMediaItems(0)
  local items, key = {}, { n }
  for i = 0, math.min(n, MAX_SCAN) - 1 do
    local it = R.GetSelectedMediaItem(0, i)
    items[#items + 1] = it
    key[#key + 1] = tostring(it)
  end
  return { n = n, items = items, key = table.concat(key, ",") }
end

--- Selected items that aren't part of the bed (the speech, say): start, end and count of
--- their combined span, or nil. `sel` is a core.selection() to reuse, if there is one.
function core.others_span(bed, sel)
  local mine = {}
  for _, it in ipairs(bed.items) do mine[tostring(it)] = true end
  local a, b, n = math.huge, -math.huge, 0
  for _, it in ipairs((sel or core.selection()).items) do
    if not mine[tostring(it)] and R.ValidatePtr2(0, it, "MediaItem*") then
      local pos = R.GetMediaItemInfo_Value(it, "D_POSITION")
      a, b, n = math.min(a, pos), math.max(b, pos + R.GetMediaItemInfo_Value(it, "D_LENGTH")), n + 1
    end
  end
  if n > 0 and b - a > 0.01 then return a, b, n end
end

--- The bed's own outer fades: read from the items the first time, then kept in the chain's
--- metadata (so a generated fade for a short length never replaces them).
local function outer_fades(bed)
  local m = bed.meta
  if m and m.fil then
    return { len = tonumber(m.fil), shape = tonumber(m.fis), dir = tonumber(m.fid) },
           { len = tonumber(m.fol), shape = tonumber(m.fos), dir = tonumber(m.fod) }
  end
  local first, last = bed.items[1], bed.items[#bed.items]
  return { len = R.GetMediaItemInfo_Value(first, "D_FADEINLEN"),
      shape = R.GetMediaItemInfo_Value(first, "C_FADEINSHAPE"), dir = R.GetMediaItemInfo_Value(first, "D_FADEINDIR") },
    { len = R.GetMediaItemInfo_Value(last, "D_FADEOUTLEN"),
      shape = R.GetMediaItemInfo_Value(last, "C_FADEOUTSHAPE"), dir = R.GetMediaItemInfo_Value(last, "D_FADEOUTDIR") }
end

--- Source position (seconds into the file) under timeline time `t`, or nil if `t` isn't on
--- the bed. In a crossfade, the incoming item counts.
function core.source_time(bed, t)
  for i = #bed.items, 1, -1 do
    local it = bed.items[i]
    local pos = R.GetMediaItemInfo_Value(it, "D_POSITION")
    if t >= pos - 1e-6 and t <= pos + R.GetMediaItemInfo_Value(it, "D_LENGTH") + 1e-6 then
      return R.GetMediaItemTakeInfo_Value(R.GetActiveTake(it), "D_STARTOFFS") + (t - pos), i
    end
  end
end

--- True if another item in the project (a copy of the bed) has the bed's chain id.
local function id_shared(bed)
  if not bed.chain_id then return false end
  local mine = {}
  for _, it in ipairs(bed.items) do mine[tostring(it)] = true end
  for i = 0, R.CountMediaItems(0) - 1 do
    local it = R.GetMediaItem(0, i)
    if not mine[tostring(it)] then
      local m = get_meta(it)
      if m and m.id == bed.chain_id then return true end
    end
  end
  return false
end

--- The bed's trim before its first refit (offset into the file and length), which restore
--- puts back. Kept in the chain's metadata like the outer fades.
local function original_trim(bed)
  local m = bed.meta
  local first = bed.items[1]
  if m and tonumber(m.olen) then return tonumber(m.ofs) or 0, tonumber(m.olen) end
  if m then
    -- a chain from before 0.6.0: its trim wasn't kept, and its first piece is just a piece.
    -- Restore used to give the whole file, so keep that.
    return 0, R.GetMediaSourceLength(R.GetMediaItemTake_Source(R.GetActiveTake(first)))
  end
  return R.GetMediaItemTakeInfo_Value(R.GetActiveTake(first), "D_STARTOFFS"),
    R.GetMediaItemInfo_Value(first, "D_LENGTH")
end

local function build(bed, res, settings, position, made)
  local first = bed.items[1]
  local _, chunk = R.GetItemStateChunk(first, "", false)
  chunk = strip_guids(chunk)
  local fin, fout = outer_fades(bed)
  local base = position or bed.start
  local segs = res.segments
  local s = core.copy_settings(settings)
  -- a copy keeps the id it was copied with; the first refit gives it its own
  local id = (bed.chain_id and not id_shared(bed)) and bed.chain_id or new_id()
  bed.chain_id = id
  local meta = { id = id, target = string.format("%.6f", res.target_duration),
    len = string.format("%.6f", res.result_duration),
    fil = fin.len, fis = fin.shape, fid = fin.dir, fol = fout.len, fos = fout.shape, fod = fout.dir,
    cur = core.jumps_string(res), q = core.quality_string(res) }
  meta.ofs, meta.olen = original_trim(bed)
  for _, k in ipairs(core.SETTING_KEYS) do meta[k] = s[k] end

  local group = next_group_id()
  for i, seg in ipairs(segs) do
    local it = R.AddMediaItemToTrack(bed.track)
    R.SetItemStateChunk(it, chunk, false)
    local tk = R.GetActiveTake(it)
    R.SetMediaItemInfo_Value(it, "D_POSITION", base + seg.position)
    R.SetMediaItemInfo_Value(it, "D_LENGTH", seg.length)
    R.SetMediaItemTakeInfo_Value(tk, "D_STARTOFFS", seg.source_offset)
    R.SetMediaItemInfo_Value(it, "B_LOOPSRC", 0)
    R.SetMediaItemInfo_Value(it, "I_GROUPID", #segs > 1 and group or 0)
    if i == 1 and res.mode == "late" then set_fade(it, "IN", seg.fade_in, 0, 0)       -- short click guard
    elseif i == 1 then set_fade(it, "IN", math.min(fin.len, seg.length / 2), fin.shape, fin.dir)
    else set_fade(it, "IN", seg.fade_in, edit_shape(seg), 0) end
    if i == #segs and res.mode == "fade" then set_fade(it, "OUT", seg.fade_out, 0, 0) -- musical fade-out
    elseif i == #segs then set_fade(it, "OUT", math.min(fout.len, seg.length / 2), fout.shape, fout.dir)
    else set_fade(it, "OUT", seg.fade_out, edit_shape(segs[i + 1]), 0) end
    meta.seg = i                       -- piece number: tells a copy pasted next to it apart
    set_meta(it, meta)
    made[#made + 1] = it
  end
  -- the copies carry the item's other takes, at the old offsets: keep only the active take
  if R.CountTakes(first) > 1 then
    local was = {}
    for i = 0, R.CountSelectedMediaItems(0) - 1 do was[#was + 1] = R.GetSelectedMediaItem(0, i) end
    R.SelectAllMediaItems(0, false)
    for _, it in ipairs(made) do R.SetMediaItemSelected(it, true) end
    R.Main_OnCommand(40131, 0)                    -- Take: Crop to active take in items
    R.SelectAllMediaItems(0, false)
    for _, it in ipairs(was) do
      if R.ValidatePtr2(0, it, "MediaItem*") then R.SetMediaItemSelected(it, true) end
    end
  end
  local keep_selected = R.IsMediaItemSelected(first)
  for _, it in ipairs(bed.items) do
    if R.ValidatePtr2(0, it, "MediaItem*") then R.DeleteTrackMediaItem(bed.track, it) end
  end
  if keep_selected then for _, it in ipairs(made) do R.SetMediaItemSelected(it, true) end end
end

--- Replace the bed with the segments in `res`. One undo step. Returns the new items, or nil
--- and a message if something went wrong (the bed is then left as it was).
function core.apply(bed, res, settings, position)
  local made = {}
  R.Undo_BeginBlock2(0)
  R.PreventUIRefresh(1)
  local ok, err = pcall(build, bed, res, settings, position, made)
  if not ok then
    for _, it in ipairs(made) do
      if R.ValidatePtr2(0, it, "MediaItem*") then R.DeleteTrackMediaItem(bed.track, it) end
    end
  end
  R.PreventUIRefresh(-1)
  R.UpdateArrange()
  if not ok then
    R.Undo_EndBlock2(0, "YS Refit: failed", -1)
    return nil, "Couldn't build the fitted bed: " .. tostring(err)
  end
  local segs = res.segments
  local what = res.mode == "fade" and "fade-out ending" or res.mode == "late" and "later start"
    or string.format("%d cut%s", #segs - 1, #segs == 2 and "" or "s")
  R.Undo_EndBlock2(0, string.format("YS Refit: %s, %s", core.fmt_time(res.result_duration), what), -1)
  return made
end

--- Put the bed back to one plain item, trimmed as it was before its first refit. One undo step.
function core.restore(bed)
  local first = bed.items[1]
  local fin, fout = outer_fades(bed)
  local fout_len, fout_shape, fout_dir = fout.len, fout.shape, fout.dir
  local ofs, olen = original_trim(bed)
  R.Undo_BeginBlock2(0)
  R.PreventUIRefresh(1)
  for i = #bed.items, 2, -1 do R.DeleteTrackMediaItem(bed.track, bed.items[i]) end
  R.SetMediaItemInfo_Value(first, "D_LENGTH", olen)
  R.SetMediaItemTakeInfo_Value(R.GetActiveTake(first), "D_STARTOFFS", ofs)
  R.SetMediaItemInfo_Value(first, "I_GROUPID", 0)
  set_fade(first, "IN", fin.len, fin.shape, fin.dir)
  set_fade(first, "OUT", fout_len, fout_shape, fout_dir)
  set_meta(first, nil)
  R.PreventUIRefresh(-1)
  R.UpdateArrange()
  R.Undo_EndBlock2(0, "YS Refit: restore original", -1)
  return first
end

return core
