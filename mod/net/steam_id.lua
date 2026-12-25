-- net/steam_id.lua: the one Steam ID string -> uint64 parser (TASK-051).
--
-- tonumber() loses precision on 64-bit ids, so the value is built digit by
-- digit in uint64 arithmetic with an overflow check. No loadstring (security
-- L-1). transport, steam_lobby and steam_messages all use it.

local M = {}

local ffi_ok, ffi = pcall(require, "ffi")

local MAX_DIGITS = 20       -- 2^64 - 1 has 20 digits
local MAX_TEXT_LEN = 64     -- parse_text input cap, before trimming

-- Decimal digits only (no sign, space or suffix) -> uint64 cdata, or nil.
function M.parse(s)
  s = tostring(s or "")
  if not ffi_ok or #s > MAX_DIGITS or not s:match("^%d+$") then return nil end
  local max = ffi.new("uint64_t", -1)          -- 2^64 - 1
  local v = ffi.new("uint64_t", 0)
  for i = 1, #s do
    local d = s:byte(i) - 48
    if v > (max - d) / 10 then return nil end  -- next step would overflow
    v = v * 10 + d
  end
  return v
end

-- As parse, but also takes spaces around the digits and the "ULL" / "LL"
-- suffix that tostring() gives a uint64 cdata (the steam modules' input).
function M.parse_text(s)
  if s == nil then return nil end
  s = tostring(s)
  if #s > MAX_TEXT_LEN then return nil end
  s = s:match("^%s*(.-)%s*$"):gsub("U?LL$", "")
  return M.parse(s)
end

return M
