-- net/name_filter.lua: the one player-name filter (TASK-563, S531-1).
--
-- No requires and no state, so UI and coop modules can use it without
-- loading transport or Steam. Built from steam_lobby.lua's valid_utf8 and
-- is_valid_name (S258S-1) and transport.lua's strip_invisible (S313R-1).
--
--   valid_utf8(s)       well-formed UTF-8 (no overlongs, surrogates, > U+10FFFF)
--   is_valid_name(s)    non-empty string, not "[unknown]", no C0/DEL, valid UTF-8
--   strip_invisible(s)  s (valid UTF-8) without DROP code points
--   cut_chars(s, n)     at most n characters of s (valid UTF-8)
--   has_visible(s)      s holds something other than spaces and MARKS
--   sanitize(raw, fallback, max_chars)  the name to show, or fallback

local M = {}

M.MARKS_MAX = 2          -- combining marks (MARKS) kept in a row
M.BYTES_PER_CHAR = 8     -- with max_chars: longer raw input is refused unread
M.MAX_BYTES = 256        -- without max_chars: longer raw input is refused unread (S563A-3)

-- Second-byte range for a lead byte where UTF-8 narrows it: no overlongs
-- (E0, F0), no surrogates (ED), nothing past U+10FFFF (F4).
local UTF8_SECOND = {
  [0xE0] = { 0xA0, 0xBF }, [0xED] = { 0x80, 0x9F },
  [0xF0] = { 0x90, 0xBF }, [0xF4] = { 0x80, 0x8F },
}

-- True when s is well-formed UTF-8 (lua51 has no utf8 library).
local function valid_utf8(s)
  local i, n = 1, #s
  while i <= n do
    local c = s:byte(i)
    local len
    if c < 0x80 then len = 1
    elseif c >= 0xC2 and c <= 0xDF then len = 2
    elseif c >= 0xE0 and c <= 0xEF then len = 3
    elseif c >= 0xF0 and c <= 0xF4 then len = 4
    else return false end
    if i + len - 1 > n then return false end
    for k = i + 1, i + len - 1 do
      local b = s:byte(k)
      local lo, hi = 0x80, 0xBF
      if k == i + 1 and UTF8_SECOND[c] then lo, hi = UTF8_SECOND[c][1], UTF8_SECOND[c][2] end
      if b < lo or b > hi then return false end
    end
    i = i + len
  end
  return true
end
M.valid_utf8 = valid_utf8

-- A name the mod may show or log: a non-empty string, not Steam's
-- "[unknown]", valid UTF-8 (Love's printf raises on bad UTF-8) and with no
-- control characters (a newline fakes extra lines). S258S-1.
local function is_valid_name(s)
  return type(s) == "string" and s ~= "" and s ~= "[unknown]" and not s:find("%c")
    and valid_utf8(s)
end
M.is_valid_name = is_valid_name

-- Code points dropped from a name (S313R-1, S531-1): C1 controls, soft
-- hyphen, bidi marks and controls, zero-width and format characters, line and
-- paragraph separators, Hangul fillers, variation selectors, BOM, interlinear
-- annotation and tag characters; S563A-1 blanks: Ogham space mark, Khmer
-- inherent vowels, Mongolian free variation selectors, medium math space,
-- Braille blank, object replacement, musical formatting. Inclusive ranges.
M.DROP = {
  { 0x80, 0x9F }, { 0xAD, 0xAD }, { 0x61C, 0x61C }, { 0x115F, 0x1160 }, { 0x180E, 0x180E },
  { 0x200B, 0x200F }, { 0x2028, 0x202E }, { 0x2060, 0x206F }, { 0x3164, 0x3164 },
  { 0xFE00, 0xFE0F }, { 0xFEFF, 0xFEFF }, { 0xFFA0, 0xFFA0 }, { 0xFFF9, 0xFFFB },
  { 0xE0000, 0xE007F },
  { 0x1680, 0x1680 }, { 0x17B4, 0x17B5 }, { 0x180B, 0x180D }, { 0x205F, 0x205F },
  { 0x2800, 0x2800 }, { 0xFFFC, 0xFFFC }, { 0x1D173, 0x1D17A },
}

-- Combining mark blocks (S563A-2), inclusive: a run of them is cut to
-- MARKS_MAX, and they alone are not visible.
M.MARKS = {
  { 0x300, 0x36F }, { 0x1AB0, 0x1AFF }, { 0x1DC0, 0x1DFF }, { 0x20D0, 0x20FF },
  { 0xFE20, 0xFE2F },
}

local function in_ranges(ranges, cp)
  for _, r in ipairs(ranges) do
    if cp >= r[1] and cp <= r[2] then return true end
  end
  return false
end

-- The code point at byte i of s (valid UTF-8) and its length in bytes.
local function code_point(s, i)
  local c = s:byte(i)
  local len = (c < 0x80 and 1) or (c < 0xE0 and 2) or (c < 0xF0 and 3) or 4
  local cp = c
  if len == 2 then cp = c % 0x20
  elseif len == 3 then cp = c % 0x10
  elseif len == 4 then cp = c % 0x08 end
  for k = i + 1, i + len - 1 do cp = cp * 64 + s:byte(k) % 0x40 end
  return cp, len
end

-- s (valid UTF-8) without the DROP code points and with runs of combining
-- marks cut to MARKS_MAX. A dropped code point leaves the run count alone.
local function strip_invisible(s)
  local out, i, marks = {}, 1, 0
  while i <= #s do
    local cp, len = code_point(s, i)
    if not in_ranges(M.DROP, cp) then
      local mark = in_ranges(M.MARKS, cp)
      marks = mark and marks + 1 or 0
      if marks <= M.MARKS_MAX then out[#out + 1] = s:sub(i, i + len - 1) end
    end
    i = i + len
  end
  return table.concat(out)
end
M.strip_invisible = strip_invisible

-- At most n UTF-8 characters of s (s is valid UTF-8 here).
local function cut_chars(s, n)
  local count, i = 0, 1
  while i <= #s do
    count = count + 1
    if count > n then return s:sub(1, i - 1) end
    local c = s:byte(i)
    i = i + ((c < 0x80 and 1) or (c < 0xE0 and 2) or (c < 0xF0 and 3) or 4)
  end
  return s
end
M.cut_chars = cut_chars

-- True when s (valid UTF-8) holds more than spaces (ASCII, no-break U+00A0,
-- U+2000-U+200A, ideographic U+3000) and MARKS (S563A-1).
local function has_visible(s)
  local rest = s:gsub("\194\160", ""):gsub("\226\128[\128-\138]", "")
    :gsub("\227\128\128", ""):gsub("%s", "")
  local i = 1
  while i <= #rest do
    local cp, len = code_point(rest, i)
    if not in_ranges(M.MARKS, cp) then return true end
    i = i + len
  end
  return false
end
M.has_visible = has_visible

-- The name to show for raw, or fallback (any value, nil too): refused when
-- max_chars is given but not a number, or raw is over max_chars *
-- BYTES_PER_CHAR bytes (MAX_BYTES without max_chars), or not is_valid_name;
-- then stripped of invisible code points, cut to max_chars characters when
-- given, and refused when nothing visible is left.
function M.sanitize(raw, fallback, max_chars)
  if max_chars ~= nil and type(max_chars) ~= "number" then return fallback end
  local cap = max_chars and max_chars * M.BYTES_PER_CHAR or M.MAX_BYTES
  if type(raw) == "string" and #raw > cap then return fallback end
  if not is_valid_name(raw) then return fallback end
  local s = strip_invisible(raw)
  if max_chars then s = cut_chars(s, max_chars) end
  if not has_visible(s) or not is_valid_name(s) then return fallback end
  return s
end

return M
