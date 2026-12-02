--[[----------------------------------------------------------------------------
  GOP Analyzer 2.1 - VLC 3.0 extension (no ffprobe or other tools needed)

  The extension reads the file of the video that is currently open in VLC
  (the container and the frame headers) and shows:
    - frame types I / P / B with their count, share and size (average, min, max),
    - the GOP structure (most common GOP, N, M, average GOP length),
    - the average video bitrate and the compression ratio,
  and automatically saves a CSV file with every frame next to the video
  (e.g. movie_ts_frames.csv for movie.ts). If the video folder is not
  writable, the CSV goes to the home folder. An existing file with the same
  name that was not created by this extension is never overwritten.
  While the extension window is open, every newly opened video is analysed
  in the same way.

  Supported formats:
    - MPEG-1 / MPEG-2 video in MPEG-PS (.mpg, .mpeg, .vob - DVD),
      in MPEG-TS (.ts, .mpg - DVB-C/T/S), in M2TS (.m2ts, .mts), in MKV
      and as an elementary stream (.m2v),
    - H.264 and HEVC (H.265) in MP4 / MOV (.mp4, .m4v, .mov) and in MKV.
  The format is detected from the file content, not from the extension.
  Not supported: H.264/HEVC in TS, VP8/VP9/AV1 (WebM), fragmented MP4, AVI.

  CSV columns: frame, time_s, type (I/P/B), size_bytes, size_kB, gop,
               gop_position, interlaced (1/0), tff (1/0)
  - frames are listed in display order (like ffprobe -show_frames),
  - size = coded frame in the elementary stream, without container
    headers - the same value as ffprobe pkt_size; 1 kB = 1000 bytes,
  - frames at the start of a recording that cannot be decoded (e.g. B-frames
    of an open GOP in a TV recording) are skipped exactly like FFmpeg does.

  Installation - copy this file to:
    Windows:  %APPDATA%\vlc\lua\extensions\
    macOS:    ~/Library/Application Support/org.videolan.vlc/lua/extensions/
    Linux:    ~/.local/share/vlc/lua/extensions/
  (create the lua/extensions folders if they do not exist), restart VLC
  and open View > GOP Analyzer (on macOS: VLC > Extensions).

  Why the extension does not show the type of the frame currently on screen:
  the playback time that VLC 3 gives to extensions runs ~0.5-0.8 s ahead of
  the displayed frame and does not change at all when stepping frame by frame
  (key E), so the displayed frame cannot be identified reliably.
------------------------------------------------------------------------------]]

local VERSION = "2.1"

function descriptor()
  return {
    title = "GOP Analyzer",
    version = VERSION,
    shortdesc = "GOP Analyzer",
    description = "Frame types (I/P/B) and sizes, GOP structure (N, M) and bitrate "
               .. "of the current video + CSV export. Reads the file directly, no ffprobe needed. "
               .. "Supports MPEG-1/2 video (.mpg, .vob, .ts, .m2ts, .m2v, .mkv) and H.264/HEVC in MP4/MOV/MKV.",
    capabilities = { "input-listener" }
  }
end

--------------------------------------------------------------------------------
-- Note: when VLC scans the extension list it loads this script without the
-- standard Lua libraries (math, string, os...), so no function may be called
-- at the top level. The libraries are bound in init(), called from activate().
--------------------------------------------------------------------------------

local floor, sbyte, ssub, sfind, sfmt, tconcat, tsort, mmax, mmin
local IS_WIN, SEP = false, "/"

local function init()
  floor, mmax, mmin = math.floor, math.max, math.min
  sbyte, ssub, sfind, sfmt = string.byte, string.sub, string.find, string.format
  tconcat, tsort = table.concat, table.sort
  IS_WIN = (package and package.config and package.config:sub(1, 1) == "\\")
           or (os and os.getenv and os.getenv("OS") == "Windows_NT") or false
  SEP = IS_WIN and "\\" or "/"
end

local COLORS = { I = "#d62728", P = "#1f5fbf", B = "#2a9d2a", ["?"] = "#888888" }
local TYPES = { "I", "P", "B", "?" }

--------------------------------------------------------------------------------
-- Formatting
--------------------------------------------------------------------------------

local function trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

local function dec(x, n)                         -- fixed number of decimals
  return sfmt("%." .. (n or 1) .. "f", x)
end

local function thousands(n)                      -- 71300 -> "71,300"
  local s = tostring(floor(n + 0.5))
  s = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
  return (s:gsub("^,", ""))
end

local function kb(bytes) return dec(bytes / 1000, 1) .. " kB" end

local function fmt_time(t)                       -- 215.6 -> "3:35.60"
  t = mmax(0, t or 0)
  local m = floor(t / 60)
  local s = t - 60 * m
  return sfmt("%d:%s%s", m, (s < 9.995) and "0" or "", dec(s, 2))
end

local function esc(s)
  return (tostring(s or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

local function pct(c, total)
  if total == 0 then return "0%" end
  return (dec(100 * c / total, 1):gsub("%.0$", "")) .. "%"
end

local function sorted_counts(tbl)                -- {value = count} -> sorted list
  local list = {}
  for v, c in pairs(tbl) do list[#list + 1] = { v = v, c = c } end
  tsort(list, function(a, b)
    if a.c ~= b.c then return a.c > b.c end
    return tostring(a.v) < tostring(b.v)
  end)
  return list
end

--------------------------------------------------------------------------------
-- Bytes and bits (Lua 5.1 has no bitwise operators)
--------------------------------------------------------------------------------

local function bits(b, shift, width) return floor(b / 2 ^ shift) % 2 ^ width end
local function u16(s, i) local a, b = sbyte(s, i, i + 1); return a * 256 + b end
local function u32(s, i)
  local a, b, c, d = sbyte(s, i, i + 3)
  return ((a * 256 + b) * 256 + c) * 256 + d
end
local function s32(s, i)
  local v = u32(s, i)
  if v >= 2147483648 then v = v - 4294967296 end
  return v
end

-- bit reader (Exp-Golomb codes for H.264/HEVC)
local function br_new(s) return { s = s, p = 0, n = #s * 8 } end
local function br_bit(r)
  if r.p >= r.n then r.err = true; return 0 end
  local b = sbyte(r.s, floor(r.p / 8) + 1)
  local v = floor(b / 2 ^ (7 - r.p % 8)) % 2
  r.p = r.p + 1
  return v
end
local function br_bits(r, n)
  local v = 0
  for _ = 1, n do v = v * 2 + br_bit(r) end
  return v
end
local function br_ue(r)
  local z = 0
  while br_bit(r) == 0 do
    z = z + 1
    if z > 31 or r.err then r.err = true; return 0 end
  end
  return 2 ^ z - 1 + br_bits(r, z)
end
local function br_se(r)
  local k = br_ue(r)
  if k % 2 == 1 then return (k + 1) / 2 end
  return -k / 2
end
local function unescape(s) return (s:gsub("%z%z\3", "\0\0")) end   -- remove emulation prevention bytes

--------------------------------------------------------------------------------
-- MPEG-1/2 video: elementary stream
--   picture 00 00 01 00, sequence B3, extension B5, GOP B8
--------------------------------------------------------------------------------

local M2V_NEED = { [0x00] = 2, [0xB3] = 4, [0xB5] = 5, [0xB8] = 4 }   -- bytes needed after the code
local M2V_TYPE = { [1] = "I", [2] = "P", [3] = "B" }

local function m2v_new() return { carry = "", carry_off = 0, pics = {}, field_open = false } end

local function m2v_code(p, code, s, i, off)       -- i = first byte after the start code
  if code == 0x00 then                             -- picture header
    local pic = { start = p.pending or off, ty = M2V_TYPE[bits(sbyte(s, i + 1), 3, 3)] or "?",
                  sync = p.hdr, closed = p.closed, prog = 1, tff = 0 }
    p.pending, p.hdr = nil, false
    p.pics[#p.pics + 1] = pic
    p.cur = pic
  elseif code == 0xB3 or code == 0xB8 then         -- sequence / GOP header belongs to the next picture
    if not p.pending then p.pending = off end
    p.hdr = true
    if code == 0xB3 then
      if not p.seq then
        local b0, b1, b2, b3 = sbyte(s, i, i + 3)
        p.seq = { w = b0 * 16 + floor(b1 / 16), h = (b1 % 16) * 256 + b2,
                  ar = floor(b3 / 16), frc = b3 % 16 }
      end
    else
      p.closed = bits(sbyte(s, i + 3), 6, 1) == 1  -- closed_gop
    end
  elseif code == 0xB5 then                         -- MPEG-2 extensions
    local b0, b1, b2, b3, b4 = sbyte(s, i, i + 4)
    local id = floor(b0 / 16)
    if id == 1 then                                -- sequence extension
      if not p.sext then
        p.sext = { pl = (b0 % 16) * 16 + floor(b1 / 16), prog = bits(b1, 3, 1) }
      end
    elseif id == 8 and p.cur then                  -- picture coding extension
      local pic, ps = p.cur, b2 % 4                -- ps: 1 top field, 2 bottom field, 3 frame
      if ps == 3 then
        pic.tff, pic.prog = floor(b3 / 128), floor(b4 / 128)
        p.field_open = false
      elseif p.field_open then                     -- second field: merged into the first one
        p.pics[#p.pics] = nil
        p.cur = p.pics[#p.pics]
        p.field_open = false
      else
        pic.tff, pic.prog = (ps == 1) and 1 or 0, 0
        p.field_open = true
      end
    end
  end
end

local function m2v_feed(p, data)
  local s = p.carry .. data
  local base, n = p.carry_off, #s
  local i, keep = 1, nil
  while true do
    local j = sfind(s, "\0\0\1", i, true)
    if not j then break end
    if j + 3 > n then keep = j; break end
    local code = sbyte(s, j + 3)
    local need = M2V_NEED[code]
    if need then
      if j + 3 + need > n then keep = j; break end
      m2v_code(p, code, s, j + 4, base + j - 1)
    end
    i = j + 3
  end
  keep = keep or mmax(i, n - 2)
  p.carry = ssub(s, keep)
  p.carry_off = base + keep - 1
end

-- sizes, skipping of undecodable frames (like FFmpeg) and display order
local function m2v_finish(p)
  local total, pics = p.carry_off + #p.carry, p.pics
  for k = 1, #pics do
    local nx = pics[k + 1]
    pics[k].size = (nx and nx.start or total) - pics[k].start
  end
  local last, nxt, sync = false, false, false
  local kept, skipped = {}, 0
  for k = 1, #pics do
    local pic = pics[k]
    if pic.sync then sync = true end
    local skip = (pic.ty == "B" and not last and not pic.closed)
    if not skip then
      if pic.ty == "I" then sync = true end
      if pic.ty == "P" and not nxt and not sync then skip = true end
    end
    if skip then
      skipped = skipped + 1
    else
      if pic.ty ~= "B" then last = nxt or (pic.ty ~= "I"); nxt = true end
      kept[#kept + 1] = pic
    end
  end
  local out, held = {}, nil                        -- an I/P frame is displayed when the next I/P arrives
  for k = 1, #kept do
    local pic = kept[k]
    if pic.ty == "B" then
      out[#out + 1] = pic
    else
      if held then out[#out + 1] = held end
      held = pic
    end
  end
  if held then out[#out + 1] = held end
  return out, skipped
end

--------------------------------------------------------------------------------
-- MPEG-PS (DVD .vob, .mpg)
--------------------------------------------------------------------------------

local CHUNK = 1048576

local function ps_parse(f, fsize, feed, progress)
  local buf, pos, eof, done = "", 1, false, 0
  local function fill(n)
    while #buf - pos + 1 < n do
      if eof then return false end
      local d = f:read(CHUNK)
      if not d or #d == 0 then eof = true; return false end
      done = done + #d
      buf = ssub(buf, pos) .. d
      pos = 1
      progress(done, fsize)
    end
    return true
  end
  local vid, batch, nb = nil, {}, 0
  local function flush() if nb > 0 then feed(tconcat(batch)); batch, nb = {}, 0 end end
  while fill(4) do
    local a, b, c, id = sbyte(buf, pos, pos + 3)
    if a == 0 and b == 0 and c == 1 and id >= 0xB9 then
      if id == 0xBA then                             -- pack header
        if not fill(14) then break end
        if floor(sbyte(buf, pos + 4) / 64) == 1 then
          pos = pos + 14 + sbyte(buf, pos + 13) % 8  -- MPEG-2
        else
          pos = pos + 12                             -- MPEG-1
        end
      elseif id == 0xB9 then                         -- program end
        pos = pos + 4
      else                                           -- PES / system header
        if not fill(6) then break end
        local len = u16(buf, pos + 4)
        local whole = fill(6 + len)
        local e = mmin(pos + 6 + len, #buf + 1)      -- index after the packet
        if not vid and id >= 0xE0 and id <= 0xEF then vid = id end
        if id == vid then
          local q = pos + 6
          if floor(sbyte(buf, q) / 64) == 2 then     -- MPEG-2 PES header
            q = q + 3 + sbyte(buf, q + 2)
          else                                       -- MPEG-1 PES header
            while q < e and sbyte(buf, q) == 0xFF do q = q + 1 end
            local x = sbyte(buf, q) or 0
            if floor(x / 64) == 1 then q = q + 2; x = sbyte(buf, q) or 0 end
            if floor(x / 16) == 2 then q = q + 5
            elseif floor(x / 16) == 3 then q = q + 10
            else q = q + 1 end
          end
          if q < e then
            nb = nb + 1; batch[nb] = ssub(buf, q, e - 1)
            if nb >= 64 then flush() end
          end
        end
        pos = e
        if not whole then break end
      end
    else                                             -- lost sync
      local j = sfind(buf, "\0\0\1", pos + 1, true)
      if j then
        pos = j
      else
        pos = mmax(pos, #buf - 2)
        if not fill(#buf - pos + 2) then break end
      end
    end
  end
  flush()
  return vid ~= nil
end

--------------------------------------------------------------------------------
-- MPEG-TS / M2TS (DVB)
--------------------------------------------------------------------------------

local TS_VIDEO = { [0x01] = "mpeg2", [0x02] = "mpeg2", [0x80] = "mpeg2",
                   [0x1B] = "H.264", [0x24] = "HEVC", [0x10] = "MPEG-4", [0xEA] = "VC-1",
                   [0x42] = "AVS", [0x33] = "VVC" }

local function ts_parse(f, fsize, start, stride, feed, progress)
  local pre = stride - 188
  local pmts, vpid, vtype = {}, nil, nil
  local early, early_n = {}, 0                       -- video seen before the PMT
  local batch, nb = {}, 0
  local scrambled, vpk = 0, 0
  local function flush() if nb > 0 then feed(tconcat(batch)); batch, nb = {}, 0 end end
  local function psi(buf, ps, pe)                    -- start and end of the section data
    local q = ps + 1 + sbyte(buf, ps)
    if q + 2 > pe then return nil end
    local slen = (sbyte(buf, q + 1) % 16) * 256 + sbyte(buf, q + 2)
    return q, mmin(q + 2 + slen, pe + 1) - 4         -- without CRC
  end
  f:seek("set", start)
  local rest, done = "", start
  while true do
    local d = f:read(stride * 5000)
    if not d or #d == 0 then break end
    done = done + #d
    local buf = rest .. d
    local n = #buf
    local o = 1
    while o + stride - 1 <= n do
      local s = o + pre                              -- sync byte 0x47
      if sbyte(buf, s) ~= 0x47 then
        local j = s
        repeat
          j = sfind(buf, "G", j + 1, true)
        until not j or (j - pre >= 1 and (j + stride > n or sbyte(buf, j + stride) == 0x47))
        if not j then o = n + 1 - stride; break end
        o = j - pre
      else
        local b1, b2, b3 = sbyte(buf, s + 1, s + 3)
        local pid = (b1 % 32) * 256 + b2
        local afc = bits(b3, 4, 2)
        if (afc == 1 or afc == 3) and b1 < 128 then  -- has payload, no transport error
          local ps = s + 4
          if afc == 3 then ps = ps + 1 + sbyte(buf, s + 4) end
          local pe = s + 187
          if ps <= pe then
            local pusi = bits(b1, 6, 1) == 1
            if pid == vpid then
              if b3 >= 64 then
                scrambled = scrambled + 1
              else
                vpk = vpk + 1
                if pusi and pe - ps >= 8 and sbyte(buf, ps) == 0 and sbyte(buf, ps + 1) == 0
                   and sbyte(buf, ps + 2) == 1 then
                  ps = ps + 9 + sbyte(buf, ps + 8)   -- skip the PES header
                end
                if ps <= pe then
                  nb = nb + 1; batch[nb] = ssub(buf, ps, pe)
                  if nb >= 256 then flush() end
                end
              end
            elseif not vpid then
              if pid == 0 and pusi then                -- PAT
                local q, e = psi(buf, ps, pe)
                if q and sbyte(buf, q) == 0 then
                  for k = q + 8, e - 3, 4 do
                    if u16(buf, k) ~= 0 then pmts[(sbyte(buf, k + 2) % 32) * 256 + sbyte(buf, k + 3)] = true end
                  end
                end
              elseif pmts[pid] and pusi then           -- PMT
                local q, e = psi(buf, ps, pe)
                if q and sbyte(buf, q) == 2 then
                  local k = q + 12 + (sbyte(buf, q + 10) % 16) * 256 + sbyte(buf, q + 11)
                  while k + 4 <= e do
                    local st = sbyte(buf, k)
                    local epid = (sbyte(buf, k + 1) % 32) * 256 + sbyte(buf, k + 2)
                    if TS_VIDEO[st] then vpid, vtype = epid, TS_VIDEO[st]; break end
                    k = k + 5 + (sbyte(buf, k + 3) % 16) * 256 + sbyte(buf, k + 4)
                  end
                  if vpid then
                    if vtype ~= "mpeg2" then return false, vtype end
                    for _, chunk in ipairs(early[vpid] or {}) do nb = nb + 1; batch[nb] = chunk end
                    early = nil
                    flush()
                  end
                end
              elseif early_n < 200000 and b3 < 64 then  -- keep video PES that arrive before the PMT
                local lst = early[pid]
                if pusi and sbyte(buf, ps) == 0 and sbyte(buf, ps + 1) == 0 and sbyte(buf, ps + 2) == 1
                   and sbyte(buf, ps + 3) >= 0xE0 and sbyte(buf, ps + 3) <= 0xEF and pe - ps >= 8 then
                  lst = lst or {}
                  early[pid] = lst
                  ps = ps + 9 + sbyte(buf, ps + 8)
                end
                if lst and ps <= pe then
                  lst[#lst + 1] = ssub(buf, ps, pe)
                  early_n = early_n + 1
                end
              end
            end
          end
        end
        o = o + stride
      end
    end
    rest = ssub(buf, o)
    progress(done, fsize)
  end
  flush()
  if not vpid then return false, "PMT" end
  if vpk == 0 and scrambled > 0 then return false, "encrypted" end
  return true
end

--------------------------------------------------------------------------------
-- MP4 / MOV with H.264 / HEVC
--------------------------------------------------------------------------------

local MP4_TOP = { ftyp = true, moov = true, mdat = true, free = true, skip = true,
                  wide = true, pnot = true, uuid = true }
local H264_SLICE = { [0] = "P", [1] = "B", [2] = "I", [3] = "P", [4] = "I" }   -- SP->P, SI->I
local H264_PROFILE = { [66] = "Baseline", [77] = "Main", [88] = "Extended", [100] = "High",
                       [110] = "High 10", [122] = "High 4:2:2", [244] = "High 4:4:4" }

local function boxes(s, i, j)                        -- iterates over the boxes in s[i..j]
  return function()
    if not i or i + 7 > j then return nil end
    local size, typ, hdr = u32(s, i), ssub(s, i + 4, i + 7), 8
    if size == 1 then
      size, hdr = u32(s, i + 8) * 4294967296 + u32(s, i + 12), 16
    elseif size == 0 then
      size = j - i + 1
    end
    if size < hdr or i + size - 1 > j then i = nil; return nil end
    local a = i
    i = i + size
    return typ, a + hdr, a + size - 1
  end
end

local function child(s, i, j, name)
  if not i then return nil end
  for typ, a, b in boxes(s, i, j) do
    if typ == name then return a, b end
  end
  return nil
end

-- reads frame_mbs_only_flag from the SPS (false = frames may be interlaced)
local function h264_frame_mbs_only(sps)
  local r = br_new(unescape(ssub(sps, 2)))
  local profile = br_bits(r, 8)
  br_bits(r, 16); br_ue(r)
  if profile == 100 or profile == 110 or profile == 122 or profile == 244 or profile == 44
     or profile == 83 or profile == 86 or profile == 118 or profile == 128 or profile == 138
     or profile == 139 or profile == 134 or profile == 135 then
    local chroma = br_ue(r)
    if chroma == 3 then br_bit(r) end
    br_ue(r); br_ue(r); br_bit(r)
    if br_bit(r) == 1 then                           -- scaling matrix
      for i = 1, (chroma ~= 3) and 8 or 12 do
        if br_bit(r) == 1 then
          local last, nxt = 8, 8
          for _ = 1, (i <= 6) and 16 or 64 do
            if nxt ~= 0 then nxt = (last + br_se(r) + 256) % 256 end
            if nxt ~= 0 then last = nxt end
          end
        end
      end
    end
  end
  br_ue(r)                                           -- log2_max_frame_num_minus4
  local poc = br_ue(r)
  if poc == 0 then
    br_ue(r)
  elseif poc == 1 then
    br_bit(r); br_se(r); br_se(r)
    for _ = 1, br_ue(r) do br_se(r) end
  end
  br_ue(r); br_bit(r); br_ue(r); br_ue(r)
  local fmo = br_bit(r)
  if r.err then return nil end
  return fmo == 1
end

-- H.264 slice type; i = first byte after the 1-byte NAL header
local function h264_slice_type(s, i)
  local r = br_new(unescape(ssub(s, i, i + 31)))
  br_ue(r)                                           -- first_mb_in_slice
  local st = br_ue(r)
  if r.err then return "?" end
  return H264_SLICE[st % 5] or "?"
end

-- HEVC slice type; i = first byte after the 2-byte NAL header, nt = NAL type
local HEVC_SLICE = { [0] = "B", [1] = "P", [2] = "I" }
local function hevc_slice_type(s, i, nt, extra)
  local r = br_new(unescape(ssub(s, i, i + 31)))
  if br_bit(r) ~= 1 then return "?" end             -- first_slice_segment_in_pic_flag
  if nt >= 16 and nt <= 23 then br_bit(r) end        -- no_output_of_prior_pics_flag
  br_ue(r)                                           -- slice_pic_parameter_set_id
  for _ = 1, extra do br_bit(r) end                  -- slice_reserved_flag[]
  local st = br_ue(r)
  if r.err then return "?" end
  return HEVC_SLICE[st] or "?"
end

-- frame type from length-prefixed NAL units (MKV: the whole block is in memory)
local function nal_frame_type(s, cfg)
  local pos, n, ls = 1, #s, cfg.lsize
  for _ = 1, 256 do
    if pos + ls > n then return "?" end
    local len = 0
    for q = pos, pos + ls - 1 do len = len * 256 + sbyte(s, q) end
    local h = pos + ls
    if cfg.hevc then
      local nt = floor(sbyte(s, h) / 2) % 64
      if nt < 32 then return hevc_slice_type(s, h + 2, nt, cfg.extra) end
    else
      local nt = sbyte(s, h) % 32
      if nt == 1 or nt == 5 then return h264_slice_type(s, h + 1) end
    end
    if len <= 0 then return "?" end
    pos = h + len
  end
  return "?"
end

-- the same for MP4: reads only the NAL headers from the file
local function mp4_sample_type(f, off, size, cfg)
  local pos, ls = 0, cfg.lsize
  for _ = 1, 256 do
    if pos + ls + 2 > size then return "?" end
    f:seek("set", off + pos)
    local h = f:read(ls + 34)
    if not h or #h < ls + 3 then return "?" end
    local len = 0
    for q = 1, ls do len = len * 256 + sbyte(h, q) end
    if cfg.hevc then
      local nt = floor(sbyte(h, ls + 1) / 2) % 64
      if nt < 32 then return hevc_slice_type(h, ls + 3, nt, cfg.extra) end
    else
      local nt = sbyte(h, ls + 1) % 32
      if nt == 1 or nt == 5 then return h264_slice_type(h, ls + 2) end
    end
    if len <= 0 then return "?" end
    pos = pos + ls + len
  end
  return "?"
end

-- avcC (H.264) -> codec configuration
local function parse_avcc(s, a)
  local cfg = { hevc = false, lsize = 4, extra = 0, codec = "H.264" }
  if not a or not sbyte(s, a + 5) then return cfg end
  cfg.lsize = sbyte(s, a + 4) % 4 + 1
  local prof, lvl = sbyte(s, a + 1), sbyte(s, a + 3)
  cfg.profile = (H264_PROFILE[prof] or ("profile " .. prof)) .. "@" .. dec(lvl / 10, 1)
  if sbyte(s, a + 5) % 32 > 0 then
    local fmo = h264_frame_mbs_only(ssub(s, a + 8, a + 7 + u16(s, a + 6)))
    if fmo == true then cfg.interlace = "progressive"
    elseif fmo == false then cfg.interlace = "may be interlaced (PAFF/MBAFF)" end
    cfg.progressive = fmo
  end
  return cfg
end

-- hvcC (HEVC) -> codec configuration (num_extra_slice_header_bits from the PPS)
local HEVC_PROFILE = { [1] = "Main", [2] = "Main 10", [3] = "Main Still Picture", [4] = "RExt" }
local function parse_hvcc(s, a)
  local cfg = { hevc = true, lsize = 4, extra = 0, codec = "HEVC (H.265)",
                progressive = true, interlace = "progressive" }   -- like ffprobe (interlaced_frame=0)
  if not a or not sbyte(s, a + 22) then return cfg end
  cfg.lsize = sbyte(s, a + 21) % 4 + 1
  cfg.profile = (HEVC_PROFILE[sbyte(s, a + 1) % 32] or "?") .. "@"
                .. dec(sbyte(s, a + 12) / 30, 1)
  local q = a + 23
  for _ = 1, sbyte(s, a + 22) do
    local nt, cnt = sbyte(s, q) % 64, u16(s, q + 1)
    q = q + 3
    for _ = 1, cnt do
      local len = u16(s, q)
      if nt == 34 and len > 2 then                   -- PPS
        local r = br_new(unescape(ssub(s, q + 4, q + 1 + len)))
        br_ue(r); br_ue(r); br_bit(r); br_bit(r)
        local ex = br_bits(r, 3)
        if not r.err then cfg.extra = ex end
      end
      q = q + 2 + len
    end
  end
  return cfg
end

local function mp4_parse(f, progress)
  -- find the top-level moov box
  local pos, moov = 0, nil
  while true do
    f:seek("set", pos)
    local h = f:read(16)
    if not h or #h < 8 then break end
    local size, typ, hdr = u32(h, 1), ssub(h, 5, 8), 8
    if size == 1 and #h >= 16 then
      size, hdr = u32(h, 9) * 4294967296 + u32(h, 13), 16
    end
    if typ == "moov" then
      if size == 0 then f:seek("set", pos + hdr); moov = f:read("*a")
      else f:seek("set", pos + hdr); moov = f:read(size - hdr) end
      break
    end
    if size < hdr then break end
    pos = pos + size
  end
  if not moov then return nil, "No 'moov' box found in the MP4/MOV file." end

  -- first video track
  local M = moov
  for typ, a, b in boxes(M, 1, #M) do
    if typ == "trak" then
      local ma, mb = child(M, a, b, "mdia")
      local ha = child(M, ma, mb, "hdlr")
      if ha and ssub(M, ha + 8, ha + 11) == "vide" then
        local da = child(M, ma, mb, "mdhd")
        local ts = (sbyte(M, da) == 1) and u32(M, da + 20) or u32(M, da + 12)
        local ia, ib = child(M, ma, mb, "minf")
        local sa, sb = child(M, ia, ib, "stbl")
        if not sa then return nil, "The video track has no sample table (stbl)." end

        local stsd = child(M, sa, sb, "stsd")
        local E = stsd + 8
        local fmt = ssub(M, E + 4, E + 7)
        local cfg
        if fmt == "avc1" or fmt == "avc3" then
          cfg = parse_avcc(M, child(M, E + 86, E + u32(M, E) - 1, "avcC"))
        elseif fmt == "hvc1" or fmt == "hev1" then
          cfg = parse_hvcc(M, child(M, E + 86, E + u32(M, E) - 1, "hvcC"))
        else
          return nil, "Codec '" .. fmt .. "' in MP4 is not supported (only H.264 and HEVC)."
        end
        local info = { codec = cfg.codec, profile = cfg.profile, interlace = cfg.interlace,
                       progressive = cfg.progressive, container = "MP4/MOV",
                       width = u16(M, E + 32), height = u16(M, E + 34) }

        -- sample sizes
        local za = child(M, sa, sb, "stsz")
        if not za then return nil, "Unsupported sample size table (stz2) or fragmented MP4." end
        local fixed, cnt = u32(M, za + 4), u32(M, za + 8)
        if cnt == 0 then return nil, "The video track has no samples (fragmented MP4 is not supported)." end
        local sizes = {}
        for k = 1, cnt do sizes[k] = (fixed ~= 0) and fixed or u32(M, za + 8 + 4 * k) end

        -- chunk offsets
        local coff, wide = {}, false
        local oa = child(M, sa, sb, "stco")
        if not oa then oa = child(M, sa, sb, "co64"); wide = true end
        for k = 1, u32(M, oa + 4) do
          coff[k] = wide and (u32(M, oa + 8 + 8 * (k - 1)) * 4294967296 + u32(M, oa + 12 + 8 * (k - 1)))
                         or u32(M, oa + 8 + 4 * (k - 1))
        end
        local ca2 = child(M, sa, sb, "stsc")
        local runs = {}
        for k = 1, u32(M, ca2 + 4) do
          local q = ca2 + 8 + 12 * (k - 1)
          runs[k] = { first = u32(M, q), spc = u32(M, q + 4) }
        end
        local soff, k = {}, 1
        for e = 1, #runs do
          local last = runs[e + 1] and (runs[e + 1].first - 1) or #coff
          for c = runs[e].first, last do
            local off = coff[c]
            for _ = 1, runs[e].spc do
              if k > cnt then break end
              soff[k] = off; off = off + sizes[k]; k = k + 1
            end
          end
        end

        -- timestamps: DTS from stts, CTS = DTS + ctts
        local dts, delta = {}, {}
        local ta = child(M, sa, sb, "stts")
        local t, k2 = 0, 1
        for e = 1, u32(M, ta + 4) do
          local q = ta + 8 + 8 * (e - 1)
          local c, dl = u32(M, q), u32(M, q + 4)
          delta[dl] = (delta[dl] or 0) + c
          for _ = 1, c do
            if k2 > cnt then break end
            dts[k2] = t; t = t + dl; k2 = k2 + 1
          end
        end
        for q = k2, cnt do dts[q] = t end
        local cts = {}
        for q = 1, cnt do cts[q] = dts[q] end
        local xa = child(M, sa, sb, "ctts")
        if xa then
          local k3 = 1
          for e = 1, u32(M, xa + 4) do
            local q = xa + 8 + 8 * (e - 1)
            local c, o = u32(M, q), s32(M, q + 4)
            for _ = 1, c do
              if k3 > cnt then break end
              cts[k3] = dts[k3] + o; k3 = k3 + 1
            end
          end
        end
        local dl = sorted_counts(delta)[1]
        info.fps = (dl and dl.v > 0) and (ts / dl.v) or 25

        -- edit list: FFmpeg does not output frames before the start of the edit
        local media_start = nil
        local ea, eb = child(M, a, b, "edts")
        local la = child(M, ea, eb, "elst")
        if la then
          local v, n = sbyte(M, la), u32(M, la + 4)
          for e = 1, n do
            local mt
            if v == 1 then
              local q = la + 8 + 20 * (e - 1)
              mt = u32(M, q + 8) * 4294967296 + u32(M, q + 12)
              if mt >= 2 ^ 63 then mt = -1 end
            else
              mt = s32(M, la + 8 + 12 * (e - 1) + 4)
            end
            if mt >= 0 then media_start = mt; break end
          end
        end

        -- frame types
        local types = {}
        for q = 1, cnt do
          types[q] = mp4_sample_type(f, soff[q], sizes[q], cfg)
          if q % 200 == 0 then progress(q, cnt, true) end
        end

        -- display order
        local idx, skipped = {}, 0
        for q = 1, cnt do
          if media_start and cts[q] < media_start then skipped = skipped + 1
          else idx[#idx + 1] = q end
        end
        tsort(idx, function(x, y)
          if cts[x] ~= cts[y] then return cts[x] < cts[y] end
          return x < y
        end)
        local d = { types = {}, sizes = {}, inter = {}, tff = {}, t = {}, info = info, skipped = skipped }
        local c0 = idx[1] and cts[idx[1]] or 0
        for n = 1, #idx do
          local q = idx[n]
          d.types[n], d.sizes[n], d.t[n] = types[q], sizes[q], (cts[q] - c0) / ts
          if info.progressive == true then d.inter[n], d.tff[n] = false, false end
        end
        return d
      end
    end
  end
  return nil, "No video track found in the file."
end

--------------------------------------------------------------------------------
-- Matroska / MKV (EBML)
--------------------------------------------------------------------------------

local function ebml_id(s, i)
  local b = sbyte(s, i)
  if not b then return nil end
  local len = (b >= 128 and 1) or (b >= 64 and 2) or (b >= 32 and 3) or (b >= 16 and 4)
  if not len or i + len - 1 > #s then return nil end
  local v = 0
  for k = i, i + len - 1 do v = v * 256 + sbyte(s, k) end
  return v, i + len
end

local function ebml_size(s, i)                       -- -1 = unknown size
  local b = sbyte(s, i)
  if not b or b == 0 then return nil end
  local len, mask = 1, 128
  while b < mask do len = len + 1; mask = mask / 2 end
  if i + len - 1 > #s then return nil end
  local v = b - mask
  local ones = (v == mask - 1)
  for k = i + 1, i + len - 1 do
    local x = sbyte(s, k)
    v = v * 256 + x
    if x ~= 255 then ones = false end
  end
  return ones and -1 or v, i + len
end

local function ebml_children(s, i, j)
  return function()
    if not i or i > j then return nil end
    local id, p = ebml_id(s, i)
    if not id then i = nil; return nil end
    local sz, q = ebml_size(s, p)
    if not sz then i = nil; return nil end
    if sz < 0 or q + sz - 1 > j then sz = j - q + 1 end
    i = q + sz
    return id, q, q + sz - 1
  end
end

local function ebml_uint(s, a, b)
  local v = 0
  for k = a, b do v = v * 256 + sbyte(s, k) end
  return v
end

local M2V_FPS = { 24000 / 1001, 24, 25, 30000 / 1001, 30, 50, 60000 / 1001, 60 }
local M2V_DAR = { [1] = "1:1", [2] = "4:3", [3] = "16:9", [4] = "2.21:1" }
local M2V_PROF = { [1] = "High", [2] = "Spatial", [3] = "SNR", [4] = "Main", [5] = "Simple" }
local M2V_LEVEL = { [4] = "High", [6] = "High-1440", [8] = "Main", [10] = "Low" }

local MKV_CODEC = { ["V_MPEG4/ISO/AVC"] = "h264", ["V_MPEGH/ISO/HEVC"] = "hevc",
                    ["V_MPEG2"] = "mpeg2", ["V_MPEG1"] = "mpeg2" }

-- first video track from the Tracks element
local function mkv_tracks(s)
  for id, a, b in ebml_children(s, 1, #s) do
    if id == 0xAE then                               -- TrackEntry
      local t = {}
      for cid, ca, cb in ebml_children(s, a, b) do
        if cid == 0xD7 then t.num = ebml_uint(s, ca, cb)
        elseif cid == 0x83 then t.type = ebml_uint(s, ca, cb)
        elseif cid == 0x86 then t.codec = (ssub(s, ca, cb):gsub("%z+$", ""))
        elseif cid == 0x63A2 then t.priv = ssub(s, ca, cb)
        elseif cid == 0x23E383 then t.dur = ebml_uint(s, ca, cb)
        elseif cid == 0xE0 then                      -- Video
          for vid, va, vb in ebml_children(s, ca, cb) do
            if vid == 0xB0 then t.w = ebml_uint(s, va, vb)
            elseif vid == 0xBA then t.h = ebml_uint(s, va, vb)
            elseif vid == 0x9A then t.interlaced = ebml_uint(s, va, vb) end
          end
        elseif cid == 0x6D80 then                    -- ContentEncodings
          for _, ea, eb in ebml_children(s, ca, cb) do
            for xid, xa, xb in ebml_children(s, ea, eb) do
              if xid == 0x5034 then                  -- ContentCompression
                t.comp_algo = 0
                for zid, za, zb in ebml_children(s, xa, xb) do
                  if zid == 0x4254 then t.comp_algo = ebml_uint(s, za, zb)
                  elseif zid == 0x4255 then t.strip = ssub(s, za, zb) end
                end
              elseif xid == 0x5035 then
                t.encrypted = true
              end
            end
          end
        end
      end
      if t.type == 1 then return t end
    end
  end
  return nil
end

-- Segment, Cluster and BlockGroup are not skipped; their children are read
-- directly (this also works with unknown sizes, e.g. live recordings)
local MKV_ENTER = { [0x18538067] = true, [0x1F43B675] = true, [0xA0] = true }

local function mkv_parse(f, fsize, progress)
  local buf, pos, eof, done = "", 1, false, 0
  local function fill(n)
    while #buf - pos + 1 < n do
      if eof then return false end
      local d = f:read(CHUNK)
      if not d or #d == 0 then eof = true; return false end
      done = done + #d
      buf = ssub(buf, pos) .. d
      pos = 1
      progress(done, fsize)
    end
    return true
  end
  local function skip(n)                             -- skips n bytes (no seek, safe above 2 GB)
    local avail = #buf - pos + 1
    if n <= avail then pos = pos + n; return true end
    n = n - avail
    buf, pos = "", 1
    while n > 0 do
      local d = f:read(mmin(n, CHUNK))
      if not d or #d == 0 then eof = true; return false end
      done = done + #d
      n = n - #d
      progress(done, fsize)
    end
    return true
  end

  local trk, cfg, m2, strip = nil, nil, nil, ""
  local scale, ctc = 1000000, 0
  local fr = {}
  f:seek("set", 0)
  while fill(2) do
    fill(12)
    local id, p = ebml_id(buf, pos)
    local sz, q
    if id then sz, q = ebml_size(buf, p) end
    if not sz then                                   -- damaged data: resync on the next Cluster
      local j = sfind(buf, "\31\67\182\117", pos + 1, true)
      if j then
        pos = j
      else
        pos = mmax(pos, #buf - 3)
        if not fill(#buf - pos + 2) then break end
      end
    else
      pos = q
      if MKV_ENTER[id] or sz < 0 then
        -- child elements are handled in the next iterations
      elseif id == 0x1654AE6B then                   -- Tracks
        if not fill(sz) then break end
        trk = mkv_tracks(ssub(buf, pos, pos + sz - 1))
        pos = pos + sz
        if not trk then return nil, "No video track found in the MKV file." end
        local kind = MKV_CODEC[trk.codec]
        if not kind then
          return nil, "Codec '" .. tostring(trk.codec) .. "' in MKV is not supported "
                   .. "(supported: H.264, HEVC, MPEG-1/2)."
        end
        if trk.encrypted then return nil, "The MKV video track is encrypted." end
        if trk.comp_algo and trk.comp_algo ~= 3 then
          return nil, "The MKV video track uses zlib/lzo content compression, which is not supported."
        end
        strip = trk.strip or ""
        if kind == "h264" then
          cfg = parse_avcc(trk.priv or "", trk.priv and 1)
        elseif kind == "hevc" then
          cfg = parse_hvcc(trk.priv or "", trk.priv and 1)
        else
          cfg = { mpeg2 = true }
          if trk.priv then
            local p0 = m2v_new()
            m2v_feed(p0, trk.priv .. "\0\0\0\0\0\0\0\0")
            if p0.seq then m2 = { seq = p0.seq, sext = p0.sext } end
          end
        end
      elseif id == 0x1549A966 then                   -- Info
        if not fill(sz) then break end
        for cid, ca, cb in ebml_children(buf, pos, pos + sz - 1) do
          if cid == 0x2AD7B1 then scale = ebml_uint(buf, ca, cb) end
        end
        pos = pos + sz
      elseif id == 0xE7 then                         -- Cluster timestamp
        if not fill(sz) then break end
        ctc = ebml_uint(buf, pos, pos + sz - 1)
        pos = pos + sz
      elseif (id == 0xA3 or id == 0xA1) and trk then -- SimpleBlock / Block
        if not fill(sz) then break end
        local tn, d0 = ebml_size(buf, pos)           -- track number
        if tn == trk.num then
          local rel = u16(buf, d0)
          if rel >= 32768 then rel = rel - 65536 end
          local data = strip .. ssub(buf, d0 + 3, pos + sz - 1)
          local frm = { t = (ctc + rel) * scale / 1e9, size = #data, k = #fr + 1 }
          if cfg.mpeg2 then
            local p2 = m2v_new()
            m2v_feed(p2, data .. "\0\0\0\0\0\0\0\0")
            local pic = p2.pics[1]
            frm.ty = pic and pic.ty or "?"
            if pic then frm.prog, frm.tff = pic.prog, pic.tff end
            if p2.seq and not m2 then m2 = { seq = p2.seq } end
            if p2.sext and m2 and not m2.sext then m2.sext = p2.sext end
          else
            frm.ty = nal_frame_type(data, cfg)
          end
          fr[#fr + 1] = frm
        end
        pos = pos + sz
      else
        if not skip(sz) then break end
      end
    end
  end

  if not trk then return nil, "No Tracks element found in the MKV file." end
  if #fr == 0 then return nil, "No video frames found in the MKV file." end
  tsort(fr, function(x, y)                           -- display order = by PTS
    if x.t ~= y.t then return x.t < y.t end
    return x.k < y.k
  end)

  local n = #fr
  local fps = (trk.dur and trk.dur > 0) and (1e9 / trk.dur)
              or ((n > 1 and fr[n].t > fr[1].t) and ((n - 1) / (fr[n].t - fr[1].t)) or 25)
  local info = { container = "Matroska (MKV)", width = trk.w, height = trk.h, fps = fps }
  local d = { types = {}, sizes = {}, inter = {}, tff = {}, t = {}, info = info, skipped = 0 }
  local progseq = true
  if cfg.mpeg2 then
    local sext = m2 and m2.sext
    info.codec = sext and "MPEG-2" or "MPEG-1"
    progseq = (not sext) or sext.prog == 1
    if sext and m2.seq then info.dar = M2V_DAR[m2.seq.ar] end
    if sext and sext.pl < 128 then
      info.profile = (M2V_PROF[bits(sext.pl, 4, 3)] or "?") .. "@" .. (M2V_LEVEL[sext.pl % 16] or "?")
    end
  else
    info.codec, info.profile, info.interlace = cfg.codec, cfg.profile, cfg.interlace
  end
  local n_int, n_tff = 0, 0
  for k = 1, n do
    local x = fr[k]
    d.types[k], d.sizes[k], d.t[k] = x.ty, x.size, x.t - fr[1].t
    if cfg.mpeg2 then
      d.inter[k] = (x.prog == 0) and not progseq
      d.tff[k] = x.tff == 1
      if d.inter[k] then
        n_int = n_int + 1
        if d.tff[k] then n_tff = n_tff + 1 end
      end
    elseif cfg.progressive == true then
      d.inter[k], d.tff[k] = false, false
    end
  end
  if cfg.mpeg2 then
    if n_int > n / 2 then
      info.interlace = (n_tff >= n_int / 2) and "interlaced, TFF" or "interlaced, BFF"
    else
      info.interlace = "progressive"
    end
  end
  return d
end

--------------------------------------------------------------------------------
-- Format detection and file reading
--------------------------------------------------------------------------------

local function parse_file(path, progress)
  local f = vlc.io.open(path, "rb")
  if not f then return nil, "Cannot open the file: " .. path end
  local okz, fsize = pcall(function() return f:seek("end", 0) end)
  if not okz or not fsize or fsize <= 0 then fsize = nil end
  f:seek("set", 0)
  local head = f:read(65536) or ""

  local kind, start, stride
  if MP4_TOP[ssub(head, 5, 8)] then
    kind = "mp4"
  elseif ssub(head, 1, 4) == "\26\69\223\163" then
    kind = "mkv"
  else
    for o = 1, 192 do
      if sbyte(head, o) == 0x47 then
        if sbyte(head, o + 188) == 0x47 and sbyte(head, o + 376) == 0x47 and sbyte(head, o + 564) == 0x47 then
          kind, start, stride = "ts", o - 1, 188; break
        end
        if sbyte(head, o + 192) == 0x47 and sbyte(head, o + 384) == 0x47 and sbyte(head, o + 576) == 0x47 then
          kind, start, stride = "ts", o - 5, 192
          if start < 0 then start = start + 192 end
          break
        end
      end
    end
    if not kind then
      if sfind(head, "\0\0\1\186", 1, true) then kind = "ps"
      elseif ssub(head, 1, 4) == "\0\0\1\179" then kind = "es" end
    end
  end
  if not kind then
    f:close()
    return nil, "Unknown file format. Supported: MPEG-PS (.mpg, .vob), MPEG-TS (.ts), "
             .. "M2TS, MPEG-2 ES (.m2v), MP4/MOV and MKV with H.264/HEVC."
  end

  if kind == "mp4" or kind == "mkv" then
    local ok2, d, err
    if kind == "mp4" then ok2, d, err = pcall(mp4_parse, f, progress)
    else ok2, d, err = pcall(mkv_parse, f, fsize, progress) end
    f:close()
    if not ok2 then return nil, "Error while reading the file: " .. tostring(d) end
    return d, err
  end

  local p = m2v_new()
  local function feed(data) m2v_feed(p, data) end
  local ok, why = true, nil
  local container
  f:seek("set", 0)
  if kind == "ps" then
    container = "MPEG-PS"
    ok = ps_parse(f, fsize, feed, progress)
    if not ok then why = "No video stream found in the MPEG-PS file." end
  elseif kind == "ts" then
    container = (stride == 192) and "M2TS" or "MPEG-TS"
    local r
    ok, r = ts_parse(f, fsize, start, stride, feed, progress)
    if not ok then
      if r == "PMT" then why = "No PMT with a video stream found in the MPEG-TS file."
      elseif r == "encrypted" then why = "The video stream in the MPEG-TS file is scrambled."
      else why = "The video in this TS file is " .. r .. " - only MPEG-1/2 video is supported in TS "
                 .. "(H.264 and HEVC only in MP4/MOV/MKV)." end
    end
  else
    container = "MPEG-2 ES"
    local done = 0
    while true do
      local d = f:read(CHUNK)
      if not d or #d == 0 then break end
      done = done + #d
      feed(d)
      progress(done, fsize)
    end
  end
  f:close()
  if not ok then return nil, why end
  if #p.pics == 0 then return nil, "No MPEG-1/2 video frames found." end

  local frames, skipped = m2v_finish(p)
  local seq, sext = p.seq or {}, p.sext
  local fps = M2V_FPS[seq.frc or 3] or 25
  local info = { container = container, width = seq.w, height = seq.h, fps = fps,
                 dar = sext and M2V_DAR[seq.ar] or nil }
  if sext then
    info.codec = "MPEG-2"
    local pl = sext.pl
    if pl < 128 then
      info.profile = (M2V_PROF[bits(pl, 4, 3)] or "?") .. "@" .. (M2V_LEVEL[pl % 16] or "?")
    elseif pl == 0x82 or pl == 0x85 then
      info.profile = "4:2:2"
    end
  else
    info.codec = "MPEG-1"
  end
  local d = { types = {}, sizes = {}, inter = {}, tff = {}, t = {}, info = info, skipped = skipped }
  local progseq = (not sext) or sext.prog == 1
  local n_int, n_tff = 0, 0
  for k = 1, #frames do
    local pic = frames[k]
    d.types[k], d.sizes[k], d.t[k] = pic.ty, pic.size, (k - 1) / fps
    d.inter[k] = (pic.prog == 0) and not progseq
    d.tff[k] = pic.tff == 1
    if d.inter[k] then
      n_int = n_int + 1
      if d.tff[k] then n_tff = n_tff + 1 end
    end
  end
  if n_int > #frames / 2 then
    info.interlace = (n_tff >= n_int / 2) and "interlaced, TFF" or "interlaced, BFF"
  else
    info.interlace = "progressive"
  end
  return d
end

--------------------------------------------------------------------------------
-- Statistics
--------------------------------------------------------------------------------

local function analyze(d)
  local n = #d.types
  local r = { n = n, d = d, info = d.info, skipped = d.skipped or 0 }
  r.fps = d.info.fps or 25
  r.duration = n / r.fps                     -- duration = frame count / frame rate

  r.st = {}
  for _, ty in ipairs(TYPES) do r.st[ty] = { c = 0, sum = 0 } end
  local total = 0
  for i = 1, n do
    local e, sz = r.st[d.types[i]], d.sizes[i]
    e.c, e.sum = e.c + 1, e.sum + sz
    if not e.min or sz < e.min then e.min = sz end
    if not e.max or sz > e.max then e.max = sz end
    total = total + sz
  end
  r.total_bytes = total
  r.bitrate_kbps = (r.duration > 0) and (total * 8 / r.duration / 1000) or 0

  -- GOP = from an I-frame up to (not including) the next I-frame
  local gs = {}
  for i = 1, n do if d.types[i] == "I" then gs[#gs + 1] = i end end
  r.gop_starts = gs
  r.lead = (gs[1] or (n + 1)) - 1
  r.tail = gs[#gs] and (n - gs[#gs] + 1) or 0
  r.gop_idx, r.gop_pos = {}, {}
  local k = 0
  for i = 1, n do
    if gs[k + 1] == i then k = k + 1 end
    r.gop_idx[i] = k
    r.gop_pos[i] = (k > 0) and (i - gs[k] + 1) or i
  end
  local Ncount, patcount, sumN = {}, {}, 0
  r.n_gop = mmax(0, #gs - 1)
  for g = 1, r.n_gop do
    local a, b = gs[g], gs[g + 1] - 1
    local N = b - a + 1
    Ncount[N] = (Ncount[N] or 0) + 1
    sumN = sumN + N
    local pat = tconcat(d.types, "", a, b)
    patcount[pat] = (patcount[pat] or 0) + 1
  end
  r.N_list = sorted_counts(Ncount)
  r.pat_list = sorted_counts(patcount)
  r.avg_N = (r.n_gop > 0) and (sumN / r.n_gop) or nil

  -- M = distance between consecutive reference frames (I or P)
  local Mcount, last = {}, nil
  for i = 1, n do
    local ty = d.types[i]
    if ty == "I" or ty == "P" then
      if last then Mcount[i - last] = (Mcount[i - last] or 0) + 1 end
      last = i
    end
  end
  r.M_list = sorted_counts(Mcount)
  return r
end

--------------------------------------------------------------------------------
-- Path of the current file
--------------------------------------------------------------------------------

local function current_item()
  local ok, item = pcall(function() return vlc.input.item() end)
  if ok then return item end
  return nil
end

local function uri_to_path(uri)
  if not uri or not uri:match("^file://") then return nil end
  local p = vlc.strings.decode_uri(uri)
  p = p:gsub("^file://", "")
  p = p:gsub("^localhost/", "/")
  if IS_WIN then
    if p:match("^/%a:") then
      p = p:sub(2)
    elseif not p:match("^%a:") then
      p = "//" .. p                                -- UNC path \\server\share
    end
    p = p:gsub("/", "\\")
  end
  return p
end

local function current_path()
  local item = current_item()
  if not item then return nil end
  return uri_to_path(item:uri()), item
end

local function basename(p) return (p:match("([^/\\]+)$") or p) end

--------------------------------------------------------------------------------
-- Summary (HTML)
--------------------------------------------------------------------------------

local function type_html(ty)
  return '<b><font color="' .. COLORS[ty] .. '">' .. ty .. '</font></b>'
end

local function list_text(list, total, max_items)
  local parts = {}
  for i = 1, mmin(#list, max_items) do
    parts[#parts + 1] = tostring(list[i].v) .. " (" .. pct(list[i].c, total) .. ")"
  end
  if #list > max_items then parts[#parts + 1] = "…" end
  return tconcat(parts, ", ")
end

local function short_pattern(pat)
  if #pat <= 60 then return pat end
  return pat:sub(1, 57) .. "…"
end

local function summary_html(r, name)
  local h, info = {}, r.info
  local function add(...) for _, s in ipairs({ ... }) do h[#h + 1] = s end end

  add("<b>", esc(name), "</b><br>")
  add(esc(info.codec or "?"), info.profile and (" (" .. esc(info.profile) .. ")") or "",
      ", ", tostring(info.width or "?"), " × ", tostring(info.height or "?"))
  if info.dar then add(", DAR ", info.dar) end
  add(", ", (dec(r.fps, 2):gsub("%.00$", "")), " fps, ",
      esc(info.interlace or "interlacing unknown"), " · ", esc(info.container or ""), "<br>")
  add("length: ", thousands(r.n), " frames = ", fmt_time(r.duration),
      " &nbsp;·&nbsp; average video bitrate: <b>", thousands(r.bitrate_kbps), " kbit/s</b>")
  if info.width and info.height and r.bitrate_kbps > 0 then
    add(" &nbsp;·&nbsp; compression ratio vs. raw 4:2:0: ",
        dec(info.width * info.height * 12 * r.fps / 1000 / r.bitrate_kbps, 1))
  end
  add("<br>")

  add('<table border="1" cellspacing="0" cellpadding="3">')
  add("<tr><th>type</th><th>count</th><th>share</th><th>average size</th>",
      "<th>min</th><th>max</th></tr>")
  for _, ty in ipairs(TYPES) do
    local e = r.st[ty]
    if e.c > 0 then
      add("<tr><td align=center>", type_html(ty), "</td>",
          "<td align=right>", thousands(e.c), "</td>",
          "<td align=right>", pct(e.c, r.n), "</td>",
          "<td align=right><b>", kb(e.sum / e.c), "</b></td>",
          "<td align=right>", kb(e.min), "</td>",
          "<td align=right>", kb(e.max), "</td></tr>")
    end
  end
  add("</table><br>")

  if r.n_gop > 0 then
    local pl, pt = r.pat_list, r.n_gop
    add("<b>GOPs:</b> ", thousands(r.n_gop), " complete")
    if r.lead > 0 or r.tail > 0 then
      add(" <i>(excluded: ", tostring(r.lead), " frames before the first I-frame, ",
          tostring(r.tail), " in the last GOP)</i>")
    end
    add("<br>most common GOP: <b>", esc(short_pattern(pl[1].v)), "</b> (",
        pct(pl[1].c, pt), " of GOPs)")
    if pl[2] then
      add(", next: ", esc(short_pattern(pl[2].v)), " (", pct(pl[2].c, pt), ")")
    end
    add("<br>N (GOP length): <b>", list_text(r.N_list, pt, 5), "</b>",
        " &nbsp;·&nbsp; average GOP length: ", dec(r.avg_N, 1), " frames<br>")
  else
    add("<b>GOPs:</b> the video contains less than one complete GOP (",
        tostring(#r.gop_starts), " I-frames).<br>")
  end
  local mtotal = 0
  for _, e in ipairs(r.M_list) do mtotal = mtotal + e.c end
  if mtotal > 0 then
    add("M (distance between I/P frames): <b>", list_text(r.M_list, mtotal, 4), "</b><br>")
  end
  if r.skipped > 0 then
    add("<i>Skipped: ", tostring(r.skipped),
        " frames at the start that cannot be decoded (same as ffprobe).</i><br>")
  end
  add("<small>1 kB = 1000 bytes; size = coded frame without container headers</small>")
  return tconcat(h)
end

--------------------------------------------------------------------------------
-- Export CSV
--------------------------------------------------------------------------------

local CSV_HEADER = "frame,time_s,type,size_bytes,size_kB,gop,gop_position,interlaced,tff"

-- nil = no such file, true = CSV written by this extension, false = some other file
local function is_our_csv(path)
  local f = vlc.io.open(path, "rb")
  if not f then return nil end
  local first = f:read("*l") or ""
  f:close()
  return trim(first) == CSV_HEADER
end

local function free_csv_path(base)                 -- never overwrites other files
  local p, k = base .. "_frames.csv", 2
  while is_our_csv(p) == false do
    p = base .. "_frames_" .. k .. ".csv"
    k = k + 1
  end
  return p
end

local function flag(v)
  if v == nil then return "" end
  return v and "1" or "0"
end

local function export_csv(r, path)
  local f = vlc.io.open(path, "wb")
  if not f then return false end
  local d = r.d
  local buf = { CSV_HEADER .. "\r\n" }
  for i = 1, r.n do
    buf[#buf + 1] = sfmt("%d,%s,%s,%d,%s,%d,%d,%s,%s\r\n",
      i, dec(d.t[i] - d.t[1], 3), d.types[i], d.sizes[i], dec(d.sizes[i] / 1000, 3),
      r.gop_idx[i], r.gop_pos[i], flag(d.inter[i]), flag(d.tff[i]))
    if #buf >= 500 then f:write(tconcat(buf)); buf = {} end
  end
  local ok = f:write(tconcat(buf))
  f:close()
  return ok ~= false
end

-- movie.ts -> movie_ts_frames.csv (the extension is kept so movie.ts and movie.mp4 do not collide)
local function csv_base(video)
  local stem, ext = video:match("^(.*)%.([^%.\\/]+)$")
  if stem then return stem .. "_" .. ext end
  return video
end

local function auto_export(r, video)               -- next to the video, otherwise in the home folder
  local p = free_csv_path(csv_base(video))
  if export_csv(r, p) then return p end
  local ok, home = pcall(function() return vlc.config.homedir() end)
  if ok and home then
    p = free_csv_path(home .. SEP .. csv_base(basename(video)))
    if export_csv(r, p) then return p end
  end
  return nil
end

--------------------------------------------------------------------------------
-- GUI
--------------------------------------------------------------------------------

local dlg, ui = nil, {}
local result, last_path, pending_overwrite = nil, nil, nil

local function status(text)
  if ui.status then ui.status:set_text(text) end
  if dlg then dlg:update() end
end

local function keep_alive()
  if vlc.keep_alive then pcall(vlc.keep_alive) end
end

local function on_analyze()
  local path, item = current_path()
  if not path then
    status("No local video file is open.<br>Open a video and click Analyze.")
    return
  end
  last_path = path
  result = nil
  ui.summary:set_text("<i>Analyzing " .. esc(basename(path)) .. " ...</i>")
  status("Reading the file...")
  keep_alive()

  local ok, d, err = pcall(parse_file, path, function(done, total, samples)
    if samples then
      status("Reading frames... " .. thousands(done) .. " / " .. thousands(total))
    elseif total then
      status("Reading the file... " .. floor(100 * done / total) .. "%")
    else
      status("Reading the file... " .. thousands(done / 1048576) .. " MB")
    end
    keep_alive()
  end)
  keep_alive()
  if not ok then d, err = nil, "Error while reading the file: " .. tostring(d) end
  if not d or #d.types == 0 then
    ui.summary:set_text("<b>Error:</b> " .. esc(err or "no frames found."))
    status("Analysis failed.")
    return
  end

  result = analyze(d)
  result.path = path
  local name = (item and item:name()) or basename(path)
  ui.summary:set_text(summary_html(result, name))
  pending_overwrite = nil
  local csv = auto_export(result, path)
  if csv then
    ui.csv:set_text(csv)
    status("Done: " .. thousands(result.n) .. " frames. CSV saved to:<br>" .. esc(csv))
  else
    status("Done: " .. thousands(result.n) .. " frames.<br>The CSV could not be saved - enter a path and click Export CSV.")
  end
end

local function on_export()
  if not result then status("Run the analysis first."); return end
  local path = trim(ui.csv:get_text())
  if path == "" then status("Enter a path for the CSV file."); return end
  if is_our_csv(path) == false and pending_overwrite ~= path then
    pending_overwrite = path
    status("The file already exists.<br>Click Export CSV again to overwrite it.")
    return
  end
  pending_overwrite = nil
  if export_csv(result, path) then
    status("Saved (" .. thousands(result.n) .. " rows):<br>" .. esc(path))
  else
    status("Could not write " .. esc(path))
  end
end

local function on_close() vlc.deactivate() end

local function build_dialog()
  dlg = vlc.dialog("GOP Analyzer " .. VERSION)
  ui.summary = dlg:add_label("<i>Open a video and click Analyze.</i><br><small>Supported: "
    .. "MPEG-1/2 video in .mpg / .vob / .ts / .m2ts / .m2v / .mkv and H.264 / HEVC in .mp4 / .mov / .mkv</small>", 1, 1, 5, 1)
  dlg:add_label("CSV:", 1, 2, 1, 1)
  ui.csv = dlg:add_text_input("", 2, 2, 3, 1)
  dlg:add_button("Export CSV", on_export, 5, 2, 1, 1)
  ui.status = dlg:add_label("", 1, 3, 3, 1)
  dlg:add_button("Analyze", on_analyze, 4, 3, 1, 1)
  dlg:add_button("Close", on_close, 5, 3, 1, 1)
  dlg:show()
end

--------------------------------------------------------------------------------
-- VLC hooks
--------------------------------------------------------------------------------

function activate()
  init()
  build_dialog()
  if current_path() then on_analyze() end
end

function deactivate()
  if dlg then dlg:delete() end
  dlg, ui, result, last_path = nil, {}, nil, nil
end

function close()
  vlc.deactivate()
end

-- when another video is opened, the analysis (and CSV) runs automatically
function input_changed()
  if not dlg then return end
  local path = current_path()
  if path and path ~= last_path then on_analyze() end
end
