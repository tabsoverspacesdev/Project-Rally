-- Writes a whole small file without writing through a planted link
-- (TASK-385 r2, security S385-1 / S384-2(d), the S288-1 shape).
--
-- love.filesystem.write opens the name with fopen "wb": a hard link or a
-- symbolic link planted at that name gets its target truncated. Here the
-- text goes to a brand-new temp file in the same folder (CREATE_NEW, so a
-- name that already exists, link or not, is refused), and MoveFileExW then
-- puts that file under the real name (REPLACE_EXISTING). A replace swaps the
-- directory entry: a linked target keeps its bytes. The reader sees the old
-- file or the new one, never half of one.
-- A temp file left by a failed write stays (nothing is ever deleted); the
-- next write takes the next free temp name.
--
-- Windows only (the game is); elsewhere every write fails (fail closed).
-- Never throws. No path is logged or returned.
local M = {}

M.MAX_BYTES = 4096
M.TEMP_TRIES = 8

local GENERIC_WRITE = 0x40000000
local CREATE_NEW = 1
local FILE_ATTRIBUTE_NORMAL = 0x80
local MOVEFILE_REPLACE_EXISTING = 0x1
local MOVEFILE_WRITE_THROUGH = 0x8
local CP_UTF8 = 65001
local MAX_WIDE = 1024

local CDEF = [[
int MultiByteToWideChar(unsigned int cp, unsigned long flags, const char *s, int n,
  uint16_t *w, int wn);
void *CreateFileW(const uint16_t *name, unsigned long access, unsigned long share,
  void *sa, unsigned long disposition, unsigned long flags, void *tmpl);
int WriteFile(void *h, const void *buf, unsigned long n, unsigned long *written, void *ov);
int CloseHandle(void *h);
int MoveFileExW(const uint16_t *from, const uint16_t *to, unsigned long flags);
]]

local api = nil   -- {ffi, C} once loaded
M.seq = 0         -- temp names used by this process

local function load_api()
  if api then return api end
  local ok_f, ffi = pcall(require, "ffi")
  if not ok_f or ffi.os ~= "Windows" then return nil, "not windows" end
  local ok_c, err = pcall(ffi.cdef, CDEF)
  if not ok_c then return nil, "cdef: " .. tostring(err):sub(1, 60) end
  api = { ffi = ffi, C = ffi.C }
  return api
end

local function wide(a, s)
  local buf = a.ffi.new("uint16_t[?]", MAX_WIDE)
  local n = a.C.MultiByteToWideChar(CP_UTF8, 0, s, -1, buf, MAX_WIDE)
  if n <= 0 then return nil end
  return buf
end

local function invalid(a, h)
  return h == nil or a.ffi.cast("intptr_t", h) == -1
end

-- A new temp file under dir with text in it: its wide name, or nil, why.
local function write_temp(a, dir, name, text)
  for _ = 1, M.TEMP_TRIES do
    M.seq = M.seq + 1
    local tmp = wide(a, string.format("%s/%s.%d-%d.tmp", dir, name, os.time(), M.seq))
    if not tmp then return nil, "bad name" end
    local h = a.C.CreateFileW(tmp, GENERIC_WRITE, 0, nil, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nil)
    if not invalid(a, h) then
      local done = a.ffi.new("unsigned long[1]")
      local ok = a.C.WriteFile(h, text, #text, done, nil) ~= 0 and done[0] == #text
      a.C.CloseHandle(h)
      if not ok then return nil, "write failed" end
      return tmp
    end
  end
  return nil, "no temp file"
end

local function do_write(dir, name, text)
  if type(dir) ~= "string" or dir == "" then return nil, "no folder" end
  if type(name) ~= "string" or not name:match("^[%w_]+%.txt$") then return nil, "bad name" end
  if type(text) ~= "string" or #text > M.MAX_BYTES then return nil, "bad text" end
  local a, why = load_api()
  if not a then return nil, why end
  local target = wide(a, dir .. "/" .. name)
  if not target then return nil, "bad name" end
  local tmp, twhy = write_temp(a, dir, name, text)
  if not tmp then return nil, twhy end
  if a.C.MoveFileExW(tmp, target, MOVEFILE_REPLACE_EXISTING + MOVEFILE_WRITE_THROUGH) == 0 then
    return nil, "replace failed"
  end
  return true
end

-- Writes text as dir/name (name: letters, digits, _ and .txt). true, or
-- nil, why.
function M.write(dir, name, text)
  local ok, res, why = pcall(do_write, dir, name, text)
  if not ok then return nil, "error" end
  return res, why
end

return M
