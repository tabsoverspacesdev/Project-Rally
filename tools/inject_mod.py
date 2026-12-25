#!/usr/bin/env python3
"""Install, check or remove the co-op mod in a game exe.

Usage (run with --help for the JSON fields and exit codes):
    python tools/inject_mod.py "<exe>"            install or update
    python tools/inject_mod.py "<exe>" --status   one JSON line
    python tools/inject_mod.py "<exe>" --remove   restore vanilla

Install writes the boot stub (tools/stub/main.lua) as the exe's main.lua and moves
the game's own main.lua bytecode to mod/_game_main.lua (TASK-198); it reads no
game source. --text-patch keeps the old mode, which patches tools/game_src/main.lua,
for one release.
"""

import argparse
import contextlib
import hashlib
import io
import json
import os
import re
import shutil
import struct
import sys
import tempfile
import zipfile
import zlib
from pathlib import Path
from typing import BinaryIO, Callable

SCRIPT_DIR = Path(__file__).parent
PROJECT_DIR = SCRIPT_DIR.parent
MOD_DIR = PROJECT_DIR / "mod"
DECOMPILED_DIR = PROJECT_DIR / "decompiled" / "kr1"

STEAM_LUA_ZIP_PATH = "all-desktop/platform_services_steam.lua"
LUAJIT_BYTECODE_MAGIC = b"\x1bLJ"

# The 2026-08-13 game update ships a Steam SDK 1.58+ steam_api.dll that has no
# SteamAPI_Init export; the game's own code now calls SteamAPI_InitFlat(char[1024])
# and treats 0 (k_ESteamAPIInitResult_OK) as success. The decompiled copy predates
# that, so it is patched to use InitFlat when the DLL exports it.
_STEAM_CDEF_ANCHOR = "bool SteamAPI_Init();"
_STEAM_CDEF_PATCH = (
    "typedef int32 ESteamAPIInitResult;\\n"
    "    ESteamAPIInitResult SteamAPI_InitFlat(char *pOutErrMsg);\\n"
    "    bool SteamAPI_Init();"
)
_STEAM_INIT_ANCHOR = "\t\tself.inited = lib.SteamAPI_Init()\n"
_STEAM_INIT_PATCH = '''\t\t-- MP mod (TASK-009): new steam_api.dll exports SteamAPI_InitFlat, not SteamAPI_Init
\t\tlocal has_init_flat = pcall(function()
\t\t\treturn lib.SteamAPI_InitFlat
\t\tend)

\t\tif has_init_flat then
\t\t\tlocal err_msg = ffi.new("char[?]", 1024)

\t\t\tself.inited = lib.SteamAPI_InitFlat(err_msg) == 0

\t\t\tif not self.inited then
\t\t\t\tlog.error("SteamAPI_InitFlat() failed: %s", ffi.string(err_msg))
\t\t\tend
\t\telse
\t\t\tself.inited = lib.SteamAPI_Init()
\t\tend
'''


def patch_steam_init(src: str) -> str | None:
    """Patch the decompiled platform_services_steam.lua for the new Steam init API.

    Args:
        src: Decompiled Lua source (BOM stripped, LF line endings).

    Returns:
        Patched source, or None if an anchor is missing (file layout changed).
    """
    if src.count(_STEAM_CDEF_ANCHOR) != 1 or src.count(_STEAM_INIT_ANCHOR) != 1:
        return None
    src = src.replace(_STEAM_CDEF_ANCHOR, _STEAM_CDEF_PATCH)
    return src.replace(_STEAM_INIT_ANCHOR, _STEAM_INIT_PATCH)


# main.lua: built from the game's real 2026-08 main.lua, decompiled from
# `Kingdom Rush.vanilla.exe` by tools/extract_main_lua.py (provenance in
# main.lua.source.json), plus only the mod's hook lines below.
GAME_SRC_DIR = SCRIPT_DIR / "game_src"
MAIN_LUA_SOURCE = GAME_SRC_DIR / "main.lua"
MAIN_LUA_PROVENANCE = GAME_SRC_DIR / "main.lua.source.json"

# Mod init + present() overlay go right after this line: main_globals is loaded
# (inside the game's debug_eval fallback) and KR_OS is set.
_MAIN_HOOK_ANCHOR = "KR_OS = love.system.getOS()"
_KEYPRESSED_ANCHOR = "function love.keypressed(key, scancode, isrepeat)\n"
_TEXTINPUT_ANCHOR = "function love.textinput(t)\n"

# Stub mode (TASK-198, the default). The exe's main.lua becomes STUB_MAIN_LUA, which
# runs the game's own main.lua bytecode from GAME_MAIN_ENTRY, the present() overlay
# from OVERLAY_ENTRY, then the mod. The stub's source lives in tools/stub (the repo
# path); the entry names are inside the exe's zip. Nothing under tools/game_src or
# decompiled/ is read.
STUB_DIR = SCRIPT_DIR / "stub"
STUB_MAIN_LUA = STUB_DIR / "main.lua"
STUB_OVERLAY_LUA = STUB_DIR / "overlay.lua"
GAME_MAIN_ENTRY = "mod/_game_main.lua"
OVERLAY_ENTRY = "mod/boot/overlay.lua"
# TASK-258: the build's version file, generated into the exe (never into the repo's
# mod/ tree). The launcher (StubInstall.cs) writes the same bytes; see version_lua_bytes.
VERSION_ENTRY = "mod/version.lua"
DEV_VERSION = "dev"                 # the injector's v; the launcher writes its X.Y.Z
VERSION_RE = re.compile(r"[0-9A-Za-z.-]{1,16}")   # what mod/net/version_check.lua takes
BUILD_HASH_HEX = 12                 # b and g: this many lowercase hex characters
# Pin names of the two stub files, as the launcher's BuildInfo.PayloadPins has them.
STUB_MAIN_PIN = "stub/main.lua"
STUB_OVERLAY_PIN = "stub/overlay.lua"
# W17B-07: PNG assets packed raw next to mod/**.lua and pinned in build_id like them.
# Only flat mod/assets/<lowercase a-z 0-9 _>.png is taken; anything else under
# mod/assets, and any PNG elsewhere in mod/, refuses the install.
ASSETS_DIR_NAME = "assets"   # under MOD_DIR, read at call time (tests patch MOD_DIR)
ASSET_ENTRY_RE = re.compile(r"mod/assets/[a-z0-9_]+\.png")   # fullmatch on the entry name
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"   # the 8-byte PNG file signature
# The largest shop sheet is about 1.2 MiB; 4 MiB leaves room and keeps a stray huge
# file out of the exe and out of memory.
MAX_ASSET_BYTES = 4 * 1024 * 1024
# sha256 of the game's own main.lua bytecode in every build install accepts. KR1,
# Frontiers and Origins ship the same main.lua (docs/GAME_INTERNALS.md "Stub
# installer"), so one hash covers all three; main_globals.lua tells them apart.
KNOWN_MAIN_LUA_SHA256 = frozenset({
    # 2026-08-13 update, 20,379 bytes, the same in KR1, Frontiers and Origins
    "351ed141a4c29daf74a46e1768a90b89c6bc6bb962fe1d7b8981bb11a989dc70",
})


class InstallRefused(Exception):
    """The exe can't take a stub install; the message says why and what to do."""


class AssetRefused(InstallRefused, ValueError):
    """A file under mod/assets (or a PNG elsewhere in mod/) is not a packable asset.

    A ValueError too, so status reports it through ZIP_READ_ERRORS instead of crashing.
    """


# Never inject into or restore over these: the vanilla copy is the only source for
# tools/extract_main_lua.py, and a backup is a restore source.
_PROTECTED_SUFFIXES = (".vanilla.exe", ".exe.backup")


def is_protected_target(exe_path: Path) -> bool:
    """Return True if exe_path is a vanilla copy or a backup that must never be written.

    Args:
        exe_path: Target path given on the command line.

    Returns:
        True if the name ends in `.vanilla.exe` or `.exe.backup` (case-insensitive).
    """
    return exe_path.name.lower().endswith(_PROTECTED_SUFFIXES)


ZIP_LOCAL_MAGIC = b"PK\x03\x04"
# Everything zipfile raises on a damaged or hostile archive (S162-2): bad headers
# or CRCs (BadZipFile), bad deflate data (zlib.error), unknown compression
# (NotImplementedError), encrypted entries (RuntimeError), bad fields (ValueError),
# short files (EOFError), missing entries (KeyError).
ZIP_READ_ERRORS = (OSError, zipfile.BadZipFile, zlib.error, NotImplementedError,
                   RuntimeError, ValueError, EOFError, KeyError)
# main.lua, main_globals.lua, version.lua and the Steam module are read whole.
# The real main.lua is 20,379 bytes of bytecode and about 33 KB once hooked; 1 MiB
# leaves room and stops a crafted entry from inflating hundreds of MB (S162-3).
MAX_SMALL_ENTRY = 1024 * 1024
# replace_exe's temp names: `<stem>.` + mkstemp's 8 random characters
# (tempfile._RandomNameSequence: a-z, 0-9, _) + this suffix.
_TEMP_SUFFIX = ".mpwrite.tmp"
_TEMP_RANDOM_PART = r"[a-z0-9_]{8}"


def read_small_entry(archive: zipfile.ZipFile, name: str) -> bytes:
    """Read a zip entry that must be small, checking its size before inflating it.

    Args:
        archive: The archive.
        name: Entry name.

    Returns:
        The entry's bytes (zipfile checks the CRC).

    Raises:
        ValueError: The entry claims more than MAX_SMALL_ENTRY bytes.
        KeyError: No such entry.
    """
    size = archive.getinfo(name).file_size
    if size > MAX_SMALL_ENTRY:
        raise ValueError(f"{name} is {size} bytes, over the {MAX_SMALL_ENTRY}-byte limit")
    return archive.read(name)


def target_problem(exe_path: Path, writing: bool) -> str | None:
    """Return why exe_path must not be used as the game exe, or None (S162-4).

    Windows opens `x.vanilla.exe.`, `x.vanilla.exe ` and `x.vanilla.exe::$DATA`
    as the vanilla copy itself, and a link or hard link can point the exe name
    at another file, so the name check alone isn't enough.

    Args:
        exe_path: Path from the command line.
        writing: True for install, which must not write through a hard link.

    Returns:
        A reason to refuse, or None. A missing exe is left for the caller to report.
    """
    name = exe_path.name
    if ":" in name or name != name.rstrip(". "):
        return "the name ends in a dot or space or names a stream; give the exe's real name"
    if is_protected_target(exe_path):
        return "it is a vanilla copy or backup"
    try:
        real = exe_path.resolve(strict=True)
        if is_protected_target(real):
            return "it links to a vanilla copy or backup"
        vanilla = vanilla_copy_path(real)
        if vanilla.exists() and os.path.samefile(real, vanilla):
            return "it is the same file as its vanilla copy"
        if writing and real.stat().st_nlink > 1:
            return "it is a hard link to another file; give the game's own exe"
    except (OSError, RuntimeError):
        return None
    return None


def remove_stale_temps(exe_path: Path) -> None:
    """Delete temp files a killed install or remove left next to the exe (S162-5).

    Only regular files whose names are exactly what replace_exe creates are deleted.

    Args:
        exe_path: The game exe (resolved).
    """
    pattern = re.compile(re.escape(exe_path.stem + ".") + _TEMP_RANDOM_PART
                         + re.escape(_TEMP_SUFFIX))
    try:
        entries = list(exe_path.parent.iterdir())
    except OSError:
        return
    for path in entries:
        if pattern.fullmatch(path.name) and path.is_file() and not path.is_symlink():
            try:
                path.unlink()
                print(f"  Deleted a temp file left by an interrupted run: {path.name}")
            except OSError as exc:
                print(f"  WARNING: could not delete {path.name}: {exc}")


def replace_exe(exe_path: Path, write: Callable[[BinaryIO], None]) -> bool:
    """Write a new exe to a temp file next to it, then swap it in.

    The exe is never left half-written (a killed run leaves the old exe and a
    temp file that the next run deletes), a hard link to the exe is never
    written through, and the temp file is deleted on any failure (a running
    game locks its exe).

    Args:
        exe_path: The exe to replace.
        write: Writes the full new exe to the open temp file.

    Returns:
        True if the exe was replaced.
    """
    tmp: Path | None = None
    try:
        fd, tmp_name = tempfile.mkstemp(dir=exe_path.parent, prefix=exe_path.stem + ".",
                                        suffix=_TEMP_SUFFIX)
        tmp = Path(tmp_name)
        with os.fdopen(fd, "wb") as f:
            write(f)
        os.replace(tmp, exe_path)
        return True
    except OSError as exc:
        print(f"ERROR: could not write {exe_path} ({exc}). Is the game running? "
              "Nothing was changed.")
        return False
    finally:
        if tmp is not None and tmp.exists():
            tmp.unlink()


def load_main_lua_source(source_zip: zipfile.ZipFile, source_path: Path,
                         exe_path: Path) -> str | None:
    """Read the stored 2026 main.lua and check it still matches the game.

    If the source exe's main.lua is still the game's bytecode, its sha256 must
    match the one recorded at extraction; otherwise the game was updated and the
    stored source is stale (the 2021 copy caused the TASK-009 limit_fps crash).

    Args:
        source_zip: The source exe's embedded archive.
        source_path: The exe the archive was read from (the clean game on a mismatch).
        exe_path: The injection target (names the vanilla copy in the recovery steps).

    Returns:
        main.lua source (BOM stripped, LF line endings), or None on error.
    """
    try:
        src = MAIN_LUA_SOURCE.read_text(encoding="utf-8")
        recorded = json.loads(MAIN_LUA_PROVENANCE.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        print(f"ERROR: cannot read {MAIN_LUA_SOURCE.name} or its provenance: {exc}")
        return None
    if "main.lua" in source_zip.namelist():
        try:
            exe_main = read_small_entry(source_zip, "main.lua")
        except ZIP_READ_ERRORS as exc:
            print(f"ERROR: cannot read main.lua from {source_path}: {exc}")
            return None
        if (exe_main.startswith(LUAJIT_BYTECODE_MAGIC) and hashlib.sha256(exe_main).hexdigest()
                != recorded.get("main_lua_bytecode_sha256")):
            vanilla = exe_path.with_name(exe_path.stem + ".vanilla.exe")
            print("ERROR: the game's main.lua differs from tools/game_src/main.lua "
                  "(game updated?). Nothing was written. To update the stored source:\n"
                  f"  1. Move the old vanilla copy aside: {vanilla}\n"
                  f"  2. Copy the clean exe {source_path} to {vanilla}\n"
                  f'  3. Run: python tools/extract_main_lua.py "{vanilla}"\n'
                  f'  4. Re-inject: python tools/inject_mod.py "{exe_path}"')
            return None
    src = src.lstrip("\ufeff")
    for anchor in (_MAIN_HOOK_ANCHOR, _KEYPRESSED_ANCHOR, _TEXTINPUT_ANCHOR):
        if src.count(anchor) != 1:
            print(f"ERROR: main.lua hook anchor not found exactly once: {anchor.strip()}")
            return None
    return src


def save_vanilla_copy(exe_path: Path, exe_zip: zipfile.ZipFile) -> None:
    """Save `<name>.vanilla.exe` once, from an exe that has never been injected.

    Never overwrites an existing copy. The copy is only a safety net; injection
    still reads the current exe, so a Steam update is never masked by a stale copy.

    Args:
        exe_path: The game exe about to be overwritten.
        exe_zip: The exe's embedded archive (to check for mod/ entries).
    """
    vanilla = exe_path.with_name(exe_path.stem + ".vanilla.exe")
    if any(n.startswith("mod/") for n in exe_zip.namelist()):
        if not vanilla.exists():
            print("  No vanilla copy saved: exe already contains mod/ files")
        return
    if vanilla.exists():
        if vanilla.stat().st_size != exe_path.stat().st_size:
            print(f"  WARNING: {vanilla.name} differs from this clean exe (game updated?); "
                  "kept the existing copy")
        return
    shutil.copy2(exe_path, vanilla)
    print(f"  Saved vanilla copy: {vanilla}")


def add_main_lua_hooks(main_lua: str) -> str:
    """Add the mod's init, present() overlay, key and text input hooks to main.lua.

    Args:
        main_lua: main.lua source from load_main_lua_source.

    Returns:
        The hooked main.lua source the injector packs into the exe.
    """
    # 1. Add mod initialization near the top (after main_globals and KR_OS)
    init_code = '''
-- MP Mod: Initialize (global so overlay can access it)
_kr_mp = nil
pcall(function()
    local f = io.open("_mp_mod_loaded.txt", "w")
    if f then f:write("MP mod loaded at " .. os.date()); f:close() end
    -- TASK-259: mod/init.lua must come from the exe, like main.lua (a save
    -- folder file can come first); mod/init.lua guards every later mod file.
    local rd = love.filesystem.getRealDirectory
    local src, own = rd and rd("main.lua"), rd and rd("mod/init.lua")
    if src and own and src ~= own then
        local r = io.open("_mp_mod_loaded.txt", "a")
        if r then r:write("\\nrefused mod/init.lua: not from the exe"); r:close() end
        -- No mod, so no guard: refuse every later mod.* require (the overlay).
        table.insert(package.loaders, 2, function(n)
            if type(n) == "string" and n:sub(1, 4) == "mod." then
                return function() error("refused " .. n .. ": mod not started", 0) end
            end
        end)
        return
    end
    _kr_mp = require("mod.init")
    _kr_mp:start()
end)
'''

    if '_kr_mp' not in main_lua:
        # Insert after the KR_OS line (main_globals already loaded)
        main_lua = main_lua.replace(_MAIN_HOOK_ANCHOR, _MAIN_HOOK_ANCHOR + init_code)
        print("  Added mod initialization")

    # 1b. Hook love.graphics.present() to draw overlay (using 0-255 color range for older Love2D)
    # Always re-inject (strip old hook if present, then add fresh one)
    if '_mp_original_present' in main_lua:
        # Remove old hook by stripping from marker to end-marker
        old_start = main_lua.find('\n-- MP Mod: Dynamic overlay')
        old_end = main_lua.find("return _mp_original_present()\nend\n")
        if old_start >= 0 and old_end >= 0 and old_end > old_start:
            old_end = old_end + len("return _mp_original_present()\nend\n")
            main_lua = main_lua[:old_start] + main_lua[old_end:]
            print("  Stripped old present() hook for re-injection")
    if '_mp_original_present' not in main_lua:
        # The overlay's source is tools/stub/overlay.lua, shared with stub mode
        # (TASK-198); this mode inserts its text after the anchor line.
        overlay_text = STUB_OVERLAY_LUA.read_text(encoding="utf-8")
        overlay_hook = "\n" + overlay_text.replace("\r\n", "\n")
        main_lua = main_lua.replace(_MAIN_HOOK_ANCHOR, _MAIN_HOOK_ANCHOR + overlay_hook)
        print("  Added overlay via present() hook")

    # 1c. Hook love.update from present() - keeps trying until it works
    # This ensures we hook it regardless of when love.update is defined

    # 2. Inject key handling into love.keypressed
    key_handler = '''
	-- MP Mod: Handle multiplayer keys
	if _kr_mp then
		if _kr_mp:handle_key(key) then return end
	end

'''

    if '_kr_mp:handle_key' not in main_lua:
        # Insert at start of love.keypressed function body
        main_lua = main_lua.replace(
            'function love.keypressed(key, scancode, isrepeat)\n',
            'function love.keypressed(key, scancode, isrepeat)\n' + key_handler
        )
        print("  Added key handler to love.keypressed")

    # 2a. Inject text input handling into love.textinput
    textinput_handler = '''
	-- MP Mod: Handle text input for lobby
	if _kr_mp and _kr_mp.handle_textinput then
		if _kr_mp:handle_textinput(t) then return end
	end

'''
    if '_kr_mp:handle_textinput' not in main_lua and 'function love.textinput' in main_lua:
        main_lua = main_lua.replace(
            'function love.textinput(t)\n',
            'function love.textinput(t)\n' + textinput_handler
        )
        print("  Added text input handler to love.textinput")

    # 2b. Mouse click handling is now done dynamically in the present() hook
    # (love.mousepressed is defined after main_globals, so static hook doesn't work)
    return main_lua


def inject_mod(exe_path: Path, text_patch: bool = False) -> bool:
    """Install or update the mod in exe_path.

    Args:
        exe_path: The game exe.
        text_patch: Use the old text-patch mode (reads tools/game_src and decompiled/).

    Returns:
        True if the exe now holds the current mod.
    """
    problem = target_problem(exe_path, writing=True)
    if problem:
        print(f"ERROR: refusing to inject into {exe_path}: {problem}")
        return False
    if not exe_path.exists():
        print(f"ERROR: File not found: {exe_path}")
        return False
    exe_path = exe_path.resolve()
    remove_stale_temps(exe_path)
    if text_patch:
        return _inject_text_patch(exe_path)
    return _inject_stub(exe_path)


def _inject_text_patch(exe_path: Path) -> bool:
    """The old install (kept for one release): hooks patched into tools/game_src/main.lua.

    Args:
        exe_path: The game exe (checked and resolved by inject_mod).

    Returns:
        True if the exe was written.
    """
    backup_path = exe_path.with_suffix(".exe.backup")
    source_path = backup_path if backup_path.exists() else exe_path

    print(f"Reading {source_path}...")
    data = source_path.read_bytes()

    zip_start = data.find(b'PK\x03\x04')
    if zip_start == -1:
        print("ERROR: Could not find zip header")
        return False

    love_binary = data[:zip_start]
    zip_data = data[zip_start:]

    try:
        old_zip = zipfile.ZipFile(io.BytesIO(zip_data), 'r')
    except zipfile.BadZipFile:
        print("ERROR: Invalid zip data")
        return False

    # Read the game's real main.lua (decompiled 2026-08 source) and add the hook lines
    main_lua = load_main_lua_source(old_zip, source_path, exe_path)
    if main_lua is None:
        return False
    try:
        main_lua = add_main_lua_hooks(main_lua)
    except OSError as exc:
        print(f"ERROR: cannot read {STUB_OVERLAY_LUA}: {exc}. Nothing was written.")
        return False

    # platform_services_steam.lua
    # If the source exe still has the game's own compiled copy, keep it: it always
    # matches the game's own steam_api.dll. If an earlier injection replaced it with
    # plain text (decompiled copy or a stub), ship the decompiled copy patched for
    # the new SteamAPI_InitFlat API (falls back to SteamAPI_Init on old DLLs).
    steam_lua_path = DECOMPILED_DIR / "all-desktop" / "platform_services_steam.lua"
    steam_lua = None
    shipped_steam = None
    if STEAM_LUA_ZIP_PATH in old_zip.namelist():
        shipped_steam = old_zip.read(STEAM_LUA_ZIP_PATH)
    if shipped_steam is not None and shipped_steam.startswith(LUAJIT_BYTECODE_MAGIC):
        print("  Keeping the game's own platform_services_steam.lua (compiled original)")
    elif steam_lua_path.exists():
        steam_lua = steam_lua_path.read_text(encoding='utf-8', errors='replace')
        # Remove BOM if present
        if steam_lua.startswith('\ufeff'):
            steam_lua = steam_lua[1:]
        steam_lua = patch_steam_init(steam_lua)
        if steam_lua is None:
            print("ERROR: decompiled platform_services_steam.lua changed; "
                  "SteamAPI_InitFlat patch anchors not found")
            return False
        print("  Shipping decompiled platform_services_steam.lua patched for SteamAPI_InitFlat")

    # Verify steam_api_new.dll exists (loaded separately by mod for ISteamNetworkingMessages)
    game_dir = exe_path.parent
    new_dll = game_dir / "steam_api_new.dll"
    if new_dll.exists():
        print(f"  steam_api_new.dll present ({new_dll.stat().st_size} bytes) — used for SDR networking")
    else:
        print("  WARNING: steam_api_new.dll not found — SDR networking will be unavailable")
    if not steam_lua_path.exists():
        print("  WARNING: Could not find original platform_services_steam.lua")

    # Director.lua - no longer patching, using present() hook instead
    director_lua = None

    # Create new zip
    print("Creating modded archive...")
    new_zip_buffer = io.BytesIO()

    with zipfile.ZipFile(new_zip_buffer, 'w', zipfile.ZIP_DEFLATED) as new_zip:
        for item in old_zip.infolist():
            if item.filename == 'main.lua':
                new_zip.writestr('main.lua', main_lua.encode('utf-8'))
            elif item.filename == 'all-desktop/platform_services_steam.lua' and steam_lua:
                new_zip.writestr(item.filename, steam_lua.encode('utf-8'))
            elif item.filename == 'all/director.lua' and director_lua:
                new_zip.writestr(item.filename, director_lua.encode('utf-8'))
            elif item.filename.startswith('mod/'):
                continue
            else:
                new_zip.writestr(item, old_zip.read(item.filename))

        print("Adding mod files:")
        for mod_file in MOD_DIR.rglob('*.lua'):
            rel_path = 'mod/' + str(mod_file.relative_to(MOD_DIR)).replace('\\', '/')
            print(f"  + {rel_path}")
            new_zip.writestr(rel_path, mod_file.read_bytes())

    if source_path == exe_path:
        save_vanilla_copy(exe_path, old_zip)
    else:
        exe_bytes = exe_path.read_bytes()
        with zipfile.ZipFile(io.BytesIO(exe_bytes[exe_bytes.find(b'PK\x03\x04'):])) as exe_zip:
            save_vanilla_copy(exe_path, exe_zip)
    old_zip.close()

    print("Writing modded exe...")

    def write_modded(f: BinaryIO) -> None:
        f.write(love_binary)
        f.write(new_zip_buffer.getvalue())

    # Temp file + os.replace (S162-4, S171-3): a killed or failed write leaves the old exe.
    if not replace_exe(exe_path, write_modded):
        return False

    print()
    print("=" * 55)
    print(" SUCCESS! Mod injected!")
    print("=" * 55)
    print()
    print("Keys: F7=status, F8=Player1, F9=Player2, F10=disconnect")
    print()
    return True


# --- Status and remove (TASK-162) -------------------------------------------
# Works for any of the three games: the exe, its vanilla copy and the packed
# main.lua are found the same way (docs/research/game-detection-and-porting.md:
# the engine and main.lua are byte-identical in KR1, Frontiers and Origins).

STATE_INSTALLED = "installed"
STATE_NOT_INSTALLED = "not_installed"
STATE_OUT_OF_DATE = "out_of_date"
STATE_ERROR = "error"

VANILLA_MISSING = "missing"
VANILLA_MATCHES = "matches"   # directory says same build; remove still checks every byte
VANILLA_STALE = "stale"       # older build (or broken): remove rebuilds instead

_MOD_PREFIX = "mod/"
# tools/patch_multi_instance.py swaps this constant in version.lua (same length);
# a patched exe is still the same build as its vanilla copy.
_VERSION_ENTRY = "version.lua"
_VERSION_RELEASE_CONST = b"\x0cRELEASE"
_VERSION_DEBUG_CONST = b"\x0cDEBUGGG"
_GAME_GLOBALS_ENTRY = "main_globals.lua"
# Provenance key for the compiled Steam module's sha256. Not recorded yet, so a
# vanilla copy can only supply the module when the exe still has its own (S162-1).
_STEAM_SHA_KEY = "platform_services_steam_bytecode_sha256"
_STEAM_VERIFY_HINT = ("Use Steam: right-click the game > Properties > Installed Files > "
                      "Verify integrity of game files.")

# Zip record signatures and fixed sizes (PKWARE APPNOTE 4.3), for the layout check.
_SIG_CENTRAL = b"PK\x01\x02"
_SIG_DESCRIPTOR = b"PK\x07\x08"
_SIG_ZIP64_END = b"PK\x06\x06"
_SIG_ZIP64_LOCATOR = b"PK\x06\x07"
_SIG_END = b"PK\x05\x06"
_LOCAL_HEADER_SIZE = 30
_CENTRAL_HEADER_SIZE = 46
_DESCRIPTOR_SIZE = 12          # crc + sizes, after the optional signature
_ZIP64_END_FIXED = 12          # signature + the 8-byte size field that excludes them
_ZIP64_LOCATOR_SIZE = 20
_END_RECORD_SIZE = 22
_FLAG_DATA_DESCRIPTOR = 0x08


def vanilla_copy_path(exe_path: Path) -> Path:
    """Return the `<name>.vanilla.exe` path save_vanilla_copy writes for exe_path."""
    return exe_path.with_name(exe_path.stem + ".vanilla.exe")


def _stub_size(archive: zipfile.ZipFile) -> int:
    """Return the size of the Love PE stub in front of the archive.

    zipfile stores absolute file offsets for a zip appended to other data, so
    the first local header offset is where the stub ends.
    """
    return min((info.header_offset for info in archive.infolist()), default=0)


def _read_stub(path: Path, archive: zipfile.ZipFile) -> bytes:
    """Read the bytes before the archive without reading the whole exe."""
    with path.open("rb") as f:
        return f.read(_stub_size(archive))


def _has_mod(archive: zipfile.ZipFile) -> bool:
    """Return True if the archive holds mod files or a hooked main.lua."""
    names = archive.namelist()
    if any(n.startswith(_MOD_PREFIX) for n in names):
        return True
    return "main.lua" in names and b"_kr_mp" in read_small_entry(archive, "main.lua")


def _detect_game(archive: zipfile.ZipFile) -> str | None:
    """Return KR_GAME ("kr1", "kr2" or "kr3") from main_globals.lua, or None."""
    if _GAME_GLOBALS_ENTRY not in archive.namelist():
        return None
    found = set(re.findall(rb"kr[1-3]", read_small_entry(archive, _GAME_GLOBALS_ENTRY)))
    return found.pop().decode("ascii") if len(found) == 1 else None


def _recorded_sha(key: str) -> str | None:
    """Return a sha256 recorded in main.lua.source.json, or None."""
    try:
        recorded = json.loads(MAIN_LUA_PROVENANCE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    value = recorded.get(key) if isinstance(recorded, dict) else None
    return value if isinstance(value, str) else None


def _is_recorded(data: bytes, key: str) -> bool:
    """Return True if data is LuaJIT bytecode whose sha256 is the one recorded under key."""
    recorded = _recorded_sha(key)
    return (recorded is not None and data.startswith(LUAJIT_BYTECODE_MAGIC)
            and hashlib.sha256(data).hexdigest() == recorded)


def _is_known_main(data: bytes) -> bool:
    """Return True if data is the game's own main.lua bytecode of a known build."""
    return (data.startswith(LUAJIT_BYTECODE_MAGIC)
            and hashlib.sha256(data).hexdigest() in KNOWN_MAIN_LUA_SHA256)


def _original_main_lua(archive: zipfile.ZipFile) -> bytes | None:
    """Return the archive's main.lua if it is the game's original bytecode of a known build."""
    if "main.lua" not in archive.namelist():
        return None
    data = read_small_entry(archive, "main.lua")
    return data if _is_known_main(data) else None


def _version_bytes(archive: zipfile.ZipFile) -> bytes | None:
    """Return version.lua with the multi-instance patch undone, or None if absent."""
    if _VERSION_ENTRY not in archive.namelist():
        return None
    return read_small_entry(archive, _VERSION_ENTRY).replace(_VERSION_DEBUG_CONST,
                                                             _VERSION_RELEASE_CONST)


def _vanilla_state(exe_path: Path, exe_archive: zipfile.ZipFile) -> str:
    """Compare the vanilla copy with the exe's game build, from the zip directories.

    This is the quick check --status reports. It trusts the CRC and size the
    copy's directory claims; remove_mod checks every byte before restoring.

    Args:
        exe_path: The game exe.
        exe_archive: The exe's archive (opened by the caller).

    Returns:
        VANILLA_MISSING, VANILLA_MATCHES or VANILLA_STALE.
    """
    vanilla = vanilla_copy_path(exe_path)
    if not vanilla.is_file():
        return VANILLA_MISSING
    try:
        with zipfile.ZipFile(vanilla) as van:
            if _has_mod(van) or _original_main_lua(van) is None:
                return VANILLA_STALE
            if _read_stub(vanilla, van) != _read_stub(exe_path, exe_archive):
                return VANILLA_STALE

            def build_entries(archive: zipfile.ZipFile) -> dict[str, tuple[int, int]]:
                return {i.filename: (i.CRC, i.file_size) for i in archive.infolist()
                        if not i.filename.startswith(_MOD_PREFIX)
                        and i.filename not in ("main.lua", _VERSION_ENTRY)}

            exe_entries = build_entries(exe_archive)
            van_entries = build_entries(van)
            # An old injection replaced the Steam module with text; then the copy's
            # module can't match it here, and remove checks it against a recorded hash.
            if STEAM_LUA_ZIP_PATH in exe_entries and not read_small_entry(
                    exe_archive, STEAM_LUA_ZIP_PATH).startswith(LUAJIT_BYTECODE_MAGIC):
                exe_entries.pop(STEAM_LUA_ZIP_PATH)
                if van_entries.pop(STEAM_LUA_ZIP_PATH, None) is None:
                    return VANILLA_STALE
            if van_entries != exe_entries:
                return VANILLA_STALE
            if _version_bytes(van) != _version_bytes(exe_archive):
                return VANILLA_STALE
    except ZIP_READ_ERRORS:
        return VANILLA_STALE
    return VANILLA_MATCHES


def _is_tight_archive(data: bytes, archive: zipfile.ZipFile) -> bool:
    """Return True if data is exactly stub + local entries + central directory + end record.

    Rejects gaps between entries, hidden bytes and anything after the end record,
    so a byte-checked copy holds nothing the check didn't see (S162-1).

    Args:
        data: The whole file.
        archive: The same bytes opened with zipfile.

    Returns:
        True if every byte after the stub belongs to a zip record.
    """
    infos = sorted(archive.infolist(), key=lambda i: i.header_offset)
    start_dir = getattr(archive, "start_dir", None)
    if not infos or start_dir is None:
        return False
    pos = infos[0].header_offset
    for info in infos:
        if info.header_offset != pos or data[pos:pos + 4] != ZIP_LOCAL_MAGIC:
            return False
        name_len, extra_len = struct.unpack_from("<HH", data, pos + 26)
        pos += _LOCAL_HEADER_SIZE + name_len + extra_len + info.compress_size
        if info.flag_bits & _FLAG_DATA_DESCRIPTOR:
            if data[pos:pos + 4] == _SIG_DESCRIPTOR:
                pos += 4
            pos += _DESCRIPTOR_SIZE
    if pos != start_dir:
        return False
    for _ in infos:
        if data[pos:pos + 4] != _SIG_CENTRAL:
            return False
        name_len, extra_len, comment_len = struct.unpack_from("<HHH", data, pos + 28)
        pos += _CENTRAL_HEADER_SIZE + name_len + extra_len + comment_len
    if data[pos:pos + 4] == _SIG_ZIP64_END:
        pos += _ZIP64_END_FIXED + struct.unpack_from("<Q", data, pos + 4)[0]
        if data[pos:pos + 4] != _SIG_ZIP64_LOCATOR:
            return False
        pos += _ZIP64_LOCATOR_SIZE
    if data[pos:pos + 4] != _SIG_END or pos + _END_RECORD_SIZE > len(data):
        return False
    comment_len = struct.unpack_from("<H", data, pos + 20)[0]
    return pos + _END_RECORD_SIZE + comment_len == len(data)


def _same_build_bytes(van: zipfile.ZipFile, exe_archive: zipfile.ZipFile) -> bool:
    """Return True if every entry of the copy is the exe's entry, byte for byte.

    zipfile checks each CRC while reading. main.lua must be the recorded original,
    version.lua is compared with the multi-instance patch undone, and the Steam
    module must equal the exe's (or, if an old injection replaced it with text,
    be the recorded compiled original).

    Args:
        van: The vanilla copy's archive.
        exe_archive: The exe's archive.

    Returns:
        True if the copy is this build's original game.
    """
    names = van.namelist()
    exe_names = [n for n in exe_archive.namelist() if not n.startswith(_MOD_PREFIX)]
    if (len(names) != len(set(names)) or len(exe_names) != len(set(exe_names))
            or set(names) != set(exe_names) or _original_main_lua(van) is None):
        return False
    for name in names:
        if name == "main.lua":
            continue
        if name == _VERSION_ENTRY:
            if _version_bytes(van) != _version_bytes(exe_archive):
                return False
            continue
        van_bytes = van.read(name)
        exe_bytes = exe_archive.read(name)
        if van_bytes == exe_bytes:
            continue
        if not (name == STEAM_LUA_ZIP_PATH and not exe_bytes.startswith(LUAJIT_BYTECODE_MAGIC)
                and _is_recorded(van_bytes, _STEAM_SHA_KEY)):
            return False
    return True


def _verified_vanilla_bytes(exe_path: Path, exe_archive: zipfile.ZipFile) -> bytes | None:
    """Read the vanilla copy once; return its bytes if it is exactly this build's original.

    The bytes returned are the ones checked, so the file can't be swapped between
    the check and the restore (S162-1).

    Args:
        exe_path: The game exe.
        exe_archive: The exe's archive.

    Returns:
        The copy's full bytes, or None if any check fails.
    """
    try:
        data = vanilla_copy_path(exe_path).read_bytes()
        with zipfile.ZipFile(io.BytesIO(data)) as van:
            if any(n.startswith(_MOD_PREFIX) for n in van.namelist()):
                return None
            if data[:_stub_size(van)] != _read_stub(exe_path, exe_archive):
                return None
            if not _is_tight_archive(data, van) or not _same_build_bytes(van, exe_archive):
                return None
    except ZIP_READ_ERRORS:
        return None
    return data


def _stub_out_of_date_reason(archive: zipfile.ZipFile) -> str | None:
    """Return why an exe differs from what a stub install would write now, or None.

    Args:
        archive: The installed exe's archive.

    Returns:
        A short reason, or None if the mod files, the stub and the moved bytecode are current.
    """
    names = set(archive.namelist())
    if GAME_MAIN_ENTRY not in names:
        return "installed by the old text-patch mode"
    wanted = _mod_files()
    packed = ({n for n in names if n.startswith(_MOD_PREFIX)}
              - {GAME_MAIN_ENTRY, OVERLAY_ENTRY, VERSION_ENTRY})
    if packed != set(wanted) or OVERLAY_ENTRY not in names or VERSION_ENTRY not in names:
        return "mod file list differs"
    for name, path in wanted.items():
        # Size first, so a huge claimed entry is never inflated (S162-3).
        if (archive.getinfo(name).file_size != path.stat().st_size
                or archive.read(name) != path.read_bytes()):
            return f"{name} differs"
    if read_small_entry(archive, OVERLAY_ENTRY) != STUB_OVERLAY_LUA.read_bytes():
        return f"{OVERLAY_ENTRY} differs"
    if read_small_entry(archive, "main.lua") != STUB_MAIN_LUA.read_bytes():
        return "main.lua stub differs"
    game_main = read_small_entry(archive, GAME_MAIN_ENTRY)
    if not _is_known_main(game_main):
        return f"{GAME_MAIN_ENTRY} is not a known game build"
    mod_bytes = {name: path.read_bytes() for name, path in wanted.items()}
    b = build_id(stub_payload_pins(STUB_MAIN_LUA.read_bytes(), STUB_OVERLAY_LUA.read_bytes(),
                                   mod_bytes))
    if read_small_entry(archive, VERSION_ENTRY) != version_lua_bytes(DEV_VERSION, b,
                                                                     game_id(game_main)):
        return f"{VERSION_ENTRY} differs"
    return None


def _out_of_date_reason(archive: zipfile.ZipFile, exe_path: Path,
                        text_patch: bool = False) -> str | None:
    """Return why an installed exe differs from what install would write now, or None.

    Args:
        archive: The installed exe's archive.
        exe_path: The exe (only passed through to load_main_lua_source).
        text_patch: Compare with the old text-patch mode's output instead of the stub's.

    Returns:
        A short reason, or None if the mod files and main.lua are current.
    """
    if not text_patch:
        return _stub_out_of_date_reason(archive)
    packed = {n for n in archive.namelist() if n.startswith(_MOD_PREFIX)}
    wanted = {_MOD_PREFIX + p.relative_to(MOD_DIR).as_posix(): p for p in MOD_DIR.rglob("*.lua")}
    if packed != set(wanted):
        return "mod file list differs"
    for name, path in wanted.items():
        # Size first, so a huge claimed entry is never inflated (S162-3).
        if (archive.getinfo(name).file_size != path.stat().st_size
                or archive.read(name) != path.read_bytes()):
            return f"{name} differs"
    # Read first: a damaged main.lua raises here and status reports an error.
    installed_main = read_small_entry(archive, "main.lua")
    with contextlib.redirect_stdout(io.StringIO()):
        source = load_main_lua_source(archive, exe_path, exe_path)
        expected = add_main_lua_hooks(source).encode("utf-8") if source is not None else None
    if expected is None:
        return "cannot build main.lua (tools/game_src missing?)"
    if installed_main != expected:
        return "main.lua hooks differ"
    return None


def get_status(exe_path: Path, text_patch: bool = False) -> dict[str, object]:
    """Describe the mod's state in one game exe, for --status.

    Args:
        exe_path: The game exe.
        text_patch: Judge against the old text-patch mode instead of the stub install.

    Returns:
        A JSON-ready dict: state (installed / not_installed / out_of_date / error),
        exe, game (KR_GAME or null), compatible (install would accept this build),
        vanilla_copy (missing / matches / stale), and detail (reason text or null).
    """
    status: dict[str, object] = {"state": STATE_ERROR, "exe": str(exe_path), "game": None,
                                 "compatible": False, "vanilla_copy": VANILLA_MISSING,
                                 "detail": None}
    problem = target_problem(exe_path, writing=False)
    if problem:
        status["detail"] = problem
        return status
    try:
        exe_path = exe_path.resolve()
        with zipfile.ZipFile(exe_path) as archive:
            status["game"] = _detect_game(archive)
            status["vanilla_copy"] = _vanilla_state(exe_path, archive)
            if not text_patch:
                if _has_mod(archive):
                    reason = _stub_out_of_date_reason(archive)
                    status["state"] = STATE_OUT_OF_DATE if reason else STATE_INSTALLED
                    status["detail"] = reason
                else:
                    status["state"] = STATE_NOT_INSTALLED
                try:
                    _stub_inputs(archive, exe_path)   # the checks install makes
                    status["compatible"] = True
                except InstallRefused as exc:
                    status["detail"] = status["detail"] or str(exc)
            elif _has_mod(archive):
                status["compatible"] = True
                reason = _out_of_date_reason(archive, exe_path, text_patch=True)
                status["state"] = STATE_OUT_OF_DATE if reason else STATE_INSTALLED
                status["detail"] = reason
            else:
                status["state"] = STATE_NOT_INSTALLED
                # Same check install makes (also accepts a rebuilt plain-text main.lua).
                with contextlib.redirect_stdout(io.StringIO()):
                    source = load_main_lua_source(archive, exe_path, exe_path)
                status["compatible"] = source is not None
                if not status["compatible"]:
                    status["detail"] = "main.lua differs from tools/game_src (game updated?)"
    except FileNotFoundError:
        status["state"] = STATE_ERROR
        status["detail"] = "file not found"
    except ZIP_READ_ERRORS as exc:
        status["state"] = STATE_ERROR
        status["detail"] = f"cannot read the exe: {exc}"
    return status


def remove_mod(exe_path: Path) -> bool:
    """Restore the vanilla game into exe_path, or refuse with a clear error.

    1. Vanilla copy of the same build, checked byte for byte: write those bytes back.
    2. Otherwise rebuild: drop mod/ files, put back the original main.lua bytecode
       (from the exe's mod/_game_main.lua after a stub install, else from the
       vanilla copy, when its hash is a known build's; main.lua is the same in
       every build) or else the stored decompiled source with no hooks, and undo
       the multi-instance patch. Refuse if the original Steam module can't be put
       back. A stub install never reads tools/game_src or decompiled/ here.

    Args:
        exe_path: The game exe.

    Returns:
        True if the exe is now vanilla (or already was), False if refused or failed.
    """
    problem = target_problem(exe_path, writing=False)
    if problem:
        print(f"ERROR: refusing to restore over {exe_path}: {problem}")
        return False
    if not exe_path.is_file():
        print(f"ERROR: File not found: {exe_path}")
        return False
    exe_path = exe_path.resolve()
    remove_stale_temps(exe_path)
    vanilla = vanilla_copy_path(exe_path)
    vanilla_bytes = None
    exe_main = None
    try:
        with zipfile.ZipFile(exe_path) as archive:
            if not _has_mod(archive):
                print(f"Not installed: {exe_path.name} has no mod files. Nothing to remove.")
                return True
            names = archive.namelist()
            if GAME_MAIN_ENTRY in names:
                candidate = read_small_entry(archive, GAME_MAIN_ENTRY)
                exe_main = candidate if _is_known_main(candidate) else None
            steam_is_text = (STEAM_LUA_ZIP_PATH in names and not read_small_entry(
                archive, STEAM_LUA_ZIP_PATH).startswith(LUAJIT_BYTECODE_MAGIC))
            vanilla_state = _vanilla_state(exe_path, archive)
            if vanilla_state == VANILLA_MATCHES:
                vanilla_bytes = _verified_vanilla_bytes(exe_path, archive)
                if vanilla_bytes is None:
                    vanilla_state = VANILLA_STALE
                    print(f"  {vanilla.name} failed the byte-for-byte check; not using it")
    except ZIP_READ_ERRORS as exc:
        print(f"ERROR: cannot read {exe_path}: {exc}. Nothing was changed.")
        return False

    if vanilla_bytes is not None:
        if not replace_exe(exe_path, lambda f: f.write(vanilla_bytes)):
            return False
        print(f"Removed the mod: restored {vanilla.name} (exact copy of this game build).")
        return True

    try:
        data = exe_path.read_bytes()
    except OSError as exc:
        print(f"ERROR: cannot read {exe_path}: {exc}. Nothing was changed.")
        return False
    zip_start = data.find(ZIP_LOCAL_MAGIC)
    van_main = None
    van_steam = None
    # Only read the copy for what the exe can't supply itself.
    if vanilla_state == VANILLA_STALE and (exe_main is None or steam_is_text):
        try:
            with zipfile.ZipFile(vanilla) as van:
                van_main = _original_main_lua(van)
                if steam_is_text and STEAM_LUA_ZIP_PATH in van.namelist():
                    candidate = read_small_entry(van, STEAM_LUA_ZIP_PATH)
                    if _is_recorded(candidate, _STEAM_SHA_KEY):
                        van_steam = candidate
        except ZIP_READ_ERRORS:
            pass
    main_note = "the original main.lua bytecode from the vanilla copy"
    main_lua = van_main
    if exe_main is not None:
        main_note = f"the original main.lua bytecode from {GAME_MAIN_ENTRY}"
        main_lua = exe_main
    if main_lua is None:
        try:
            main_text = MAIN_LUA_SOURCE.read_text(encoding="utf-8").lstrip("\ufeff")
            main_lua = main_text.encode("utf-8")
        except OSError as exc:
            print(f"ERROR: no vanilla copy of main.lua and cannot read {MAIN_LUA_SOURCE}: {exc}. "
                  f"Nothing was changed. {_STEAM_VERIFY_HINT}")
            return False
        main_note = "the decompiled main.lua source with no mod hooks"

    try:
        with zipfile.ZipFile(io.BytesIO(data[zip_start:])) as old_zip:
            steam = None
            if STEAM_LUA_ZIP_PATH in old_zip.namelist():
                steam = old_zip.read(STEAM_LUA_ZIP_PATH)
            if steam is not None and not steam.startswith(LUAJIT_BYTECODE_MAGIC):
                if van_steam is None:
                    print(f"ERROR: the exe holds a replaced {STEAM_LUA_ZIP_PATH} and no vanilla "
                          f"copy has the recorded original. Nothing was changed. "
                          f"{_STEAM_VERIFY_HINT}")
                    return False
                steam = van_steam
            new_zip_buffer = io.BytesIO()
            with zipfile.ZipFile(new_zip_buffer, 'w', zipfile.ZIP_DEFLATED) as new_zip:
                for item in old_zip.infolist():
                    if item.filename.startswith(_MOD_PREFIX):
                        continue
                    if item.filename == 'main.lua':
                        new_zip.writestr('main.lua', main_lua)
                    elif item.filename == STEAM_LUA_ZIP_PATH:
                        new_zip.writestr(item.filename, steam)
                    elif item.filename == _VERSION_ENTRY:
                        new_zip.writestr(item, _version_bytes(old_zip))
                    else:
                        new_zip.writestr(item, old_zip.read(item.filename))
    except ZIP_READ_ERRORS as exc:
        print(f"ERROR: cannot read {exe_path}: {exc}. Nothing was changed. {_STEAM_VERIFY_HINT}")
        return False

    def write_rebuilt(f: BinaryIO) -> None:
        f.write(data[:zip_start])
        f.write(new_zip_buffer.getvalue())

    if not replace_exe(exe_path, write_rebuilt):
        return False
    why = ("no vanilla copy" if vanilla_state == VANILLA_MISSING
           else f"{vanilla.name} is not this game build's original")
    print(f"Removed the mod: rebuilt {exe_path.name} without mod files ({why}); main.lua is "
          f"{main_note}. The game runs as vanilla, but the exe is not byte-identical. "
          f"For an exact copy: {_STEAM_VERIFY_HINT}")
    return True


# --- Stub install (TASK-198) -------------------------------------------------
# Reads only the exe, its vanilla copy, mod/ and tools/stub. The C# port in the
# launcher (TASK-197 step 1) must write the same entries: main.lua from
# tools/stub/main.lua, mod/boot/overlay.lua from tools/stub/overlay.lua, and
# mod/_game_main.lua, the game's own main.lua bytes.

def _asset_files() -> dict[str, Path]:
    """Return {entry name: file} for the PNG assets in mod/assets, sorted by name.

    Raises:
        AssetRefused: a link, folder or non-PNG under mod/assets, a name outside
            mod/assets/[a-z0-9_]+.png, a file over MAX_ASSET_BYTES or without the
            PNG signature, or a PNG anywhere else in mod/.
    """
    assets = MOD_DIR / ASSETS_DIR_NAME
    for path in MOD_DIR.rglob("*"):
        if path.suffix.lower() == ".png" and path.parent != assets:
            raise AssetRefused(f"{path} is a PNG outside mod/assets; move it or remove it")
    if not assets.exists() and not assets.is_symlink():
        return {}
    if assets.is_symlink() or assets.is_junction() or not assets.is_dir():
        raise AssetRefused(f"{assets} must be a plain folder, not a link")
    root = assets.resolve()
    files: dict[str, Path] = {}
    for path in sorted(assets.iterdir()):
        name = _MOD_PREFIX + path.relative_to(MOD_DIR).as_posix()
        if path.is_symlink() or path.is_junction() or not path.is_file():
            raise AssetRefused(f"{name} must be a plain file, not a link or folder")
        if not ASSET_ENTRY_RE.fullmatch(name) or path.resolve().parent != root:
            raise AssetRefused(f"{name}: mod/assets takes only [a-z0-9_]+.png files")
        size = path.stat().st_size
        if size > MAX_ASSET_BYTES:
            raise AssetRefused(f"{name} is {size} bytes, over the {MAX_ASSET_BYTES}-byte limit")
        with path.open("rb") as f:
            if f.read(len(PNG_SIGNATURE)) != PNG_SIGNATURE:
                raise AssetRefused(f"{name} does not start with the PNG signature")
        files[name] = path
    return files


def _mod_files() -> dict[str, Path]:
    """Return {entry name: file} for mod/**.lua and the mod/assets PNGs (W17B-07).

    Leaves out the names install writes itself.

    Raises:
        AssetRefused: from _asset_files.
    """
    files = {_MOD_PREFIX + p.relative_to(MOD_DIR).as_posix(): p
             for p in sorted(MOD_DIR.rglob("*.lua"))}
    for reserved in (GAME_MAIN_ENTRY, OVERLAY_ENTRY, VERSION_ENTRY):
        files.pop(reserved, None)
    files.update(_asset_files())
    return files


def build_id(pins: dict[str, bytes]) -> str:
    """Return the build hash b over an install's payload (TASK-258).

    The launcher computes the same value from BuildInfo.PayloadPins.

    Args:
        pins: {pin path: file bytes as packed}. Paths use "/" ("mod/...",
            "stub/main.lua", "stub/overlay.lua"); mod/version.lua is left out.

    Returns:
        The first 12 lowercase hex of SHA-256 over, for each pin sorted by path in
        byte order: the path, LF, the file's lowercase hex SHA-256, LF.
    """
    lines = []
    for path in sorted((p for p in pins if p != VERSION_ENTRY), key=lambda p: p.encode("utf-8")):
        lines.append(f"{path}\n{hashlib.sha256(pins[path]).hexdigest()}\n")
    return hashlib.sha256("".join(lines).encode("utf-8")).hexdigest()[:BUILD_HASH_HEX]


def game_id(game_main: bytes) -> str:
    """Return g: the first 12 lowercase hex of the game's own main.lua bytecode SHA-256."""
    return hashlib.sha256(game_main).hexdigest()[:BUILD_HASH_HEX]


def version_lua_bytes(version: str, b: str, g: str) -> bytes:
    """Return mod/version.lua's exact bytes (TASK-258).

    UTF-8, no BOM, one line and a final LF:
    return {v = "<v>", b = "<b>", g = "<g>"}

    Args:
        version: v, 1-16 of [0-9A-Za-z.-].
        b: The build hash (build_id).
        g: The game hash (game_id).

    Raises:
        ValueError: v, b or g has a shape the mod would not take.
    """
    if not VERSION_RE.fullmatch(version):
        raise ValueError(f"version {version!r} is not 1-16 of [0-9A-Za-z.-]")
    for name, value in (("b", b), ("g", g)):
        if not re.fullmatch(rf"[0-9a-f]{{{BUILD_HASH_HEX}}}", value):
            raise ValueError(f"{name} {value!r} is not {BUILD_HASH_HEX} lowercase hex")
    return f'return {{v = "{version}", b = "{b}", g = "{g}"}}\n'.encode("utf-8")


def stub_payload_pins(stub_main: bytes, overlay: bytes,
                      mod_bytes: dict[str, bytes]) -> dict[str, bytes]:
    """Return the pins of a stub install: the two stub files and the mod files.

    Args:
        stub_main: tools/stub/main.lua as packed (the exe's main.lua).
        overlay: tools/stub/overlay.lua as packed (mod/boot/overlay.lua).
        mod_bytes: {entry name: bytes} of the mod/**.lua files packed.
    """
    pins = {STUB_MAIN_PIN: stub_main, STUB_OVERLAY_PIN: overlay}
    pins.update(mod_bytes)
    return pins


def _vanilla_main_lua(exe_path: Path) -> bytes | None:
    """Return the vanilla copy's main.lua if it is a known build's original bytecode."""
    vanilla = vanilla_copy_path(exe_path)
    if not vanilla.is_file():
        return None
    try:
        with zipfile.ZipFile(vanilla) as van:
            return _original_main_lua(van)
    except ZIP_READ_ERRORS:
        return None


def _stub_inputs(archive: zipfile.ZipFile, exe_path: Path) -> tuple[bytes, str]:
    """Check the exe can take a stub install; return the original main.lua and the game.

    The original is the exe's main.lua on a clean exe, mod/_game_main.lua on a stub
    install (update), or the vanilla copy's main.lua after an old text-patch install.

    Args:
        archive: The exe's archive.
        exe_path: The game exe (names the vanilla copy).

    Returns:
        (main.lua bytecode of a known build, KR_GAME).

    Raises:
        InstallRefused: Unknown game or build, a replaced Steam module, or no original.
        KeyError, ValueError and the other ZIP_READ_ERRORS: a damaged archive.
    """
    names = archive.namelist()
    if len(names) != len(set(names)) or "main.lua" not in names:
        raise InstallRefused("the exe's archive has no main.lua or repeats an entry. "
                             + _STEAM_VERIFY_HINT)
    game = _detect_game(archive)
    if game is None:
        raise InstallRefused("cannot tell which game this is (main_globals.lua)")
    if STEAM_LUA_ZIP_PATH in names and not read_small_entry(
            archive, STEAM_LUA_ZIP_PATH).startswith(LUAJIT_BYTECODE_MAGIC):
        raise InstallRefused(f"{STEAM_LUA_ZIP_PATH} is not the game's own compiled copy. "
                             f"Verify the game files in Steam, then install again. "
                             f"{_STEAM_VERIFY_HINT}")
    main = read_small_entry(archive, "main.lua")
    if main.startswith(LUAJIT_BYTECODE_MAGIC):
        if _is_known_main(main):
            return main, game
        raise InstallRefused("Game updated: its main.lua is not a known build; "
                             "co-op waits for a matching version")
    if GAME_MAIN_ENTRY in names:
        saved = read_small_entry(archive, GAME_MAIN_ENTRY)
        if _is_known_main(saved):
            return saved, game
        raise InstallRefused(f"{GAME_MAIN_ENTRY} is not a known build's main.lua. "
                             + _STEAM_VERIFY_HINT)
    van_main = _vanilla_main_lua(exe_path)
    if van_main is not None:
        return van_main, game
    raise InstallRefused("main.lua is text (left by the old text-patch install) and no "
                         "vanilla copy holds the original. " + _STEAM_VERIFY_HINT)


def _inject_stub(exe_path: Path) -> bool:
    """Install or update with the boot stub; never reads tools/game_src or decompiled/.

    Writes main.lua = tools/stub/main.lua, mod/_game_main.lua = the game's own
    main.lua bytes, mod/boot/overlay.lua = tools/stub/overlay.lua and mod/**.lua.
    Every other entry is copied; nothing is written when a check fails.

    Args:
        exe_path: The game exe (checked and resolved by inject_mod).

    Returns:
        True if the exe was written.
    """
    print(f"Reading {exe_path}...")
    try:
        data = exe_path.read_bytes()
        stub_main = STUB_MAIN_LUA.read_bytes()
        overlay = STUB_OVERLAY_LUA.read_bytes()
    except OSError as exc:
        print(f"ERROR: cannot read the exe or tools/stub: {exc}. Nothing was written.")
        return False
    new_zip_buffer = io.BytesIO()
    try:
        with zipfile.ZipFile(io.BytesIO(data)) as old_zip:
            game_main, game = _stub_inputs(old_zip, exe_path)
            print(f"  Game: {game}; main.lua is a known build (sha256 "
                  f"{hashlib.sha256(game_main).hexdigest()[:12]}...)")
            love_binary = data[:_stub_size(old_zip)]
            with zipfile.ZipFile(new_zip_buffer, "w", zipfile.ZIP_DEFLATED) as new_zip:
                for item in old_zip.infolist():
                    if item.filename.startswith(_MOD_PREFIX):
                        continue
                    if item.filename == "main.lua":
                        new_zip.writestr("main.lua", stub_main)
                    else:
                        new_zip.writestr(item, old_zip.read(item.filename))
                new_zip.writestr(GAME_MAIN_ENTRY, game_main)
                new_zip.writestr(OVERLAY_ENTRY, overlay)
                print("Adding mod files:")
                mod_bytes = {name: path.read_bytes() for name, path in _mod_files().items()}
                for name, body in mod_bytes.items():
                    print(f"  + {name}")
                    new_zip.writestr(name, body)
                b = build_id(stub_payload_pins(stub_main, overlay, mod_bytes))
                new_zip.writestr(VERSION_ENTRY,
                                 version_lua_bytes(DEV_VERSION, b, game_id(game_main)))
                print(f"  + {VERSION_ENTRY} (v={DEV_VERSION} b={b} g={game_id(game_main)})")
            try:
                save_vanilla_copy(exe_path, old_zip)
            except OSError as exc:
                print(f"ERROR: could not save the vanilla copy: {exc}. Nothing was written.")
                return False
    except InstallRefused as exc:
        print(f"ERROR: {exc}. Nothing was written.")
        return False
    except ZIP_READ_ERRORS as exc:
        print(f"ERROR: cannot read {exe_path} or a mod file: {exc}. Nothing was written.")
        return False

    print("Writing modded exe...")

    def write_modded(f: BinaryIO) -> None:
        f.write(love_binary)
        f.write(new_zip_buffer.getvalue())

    if not replace_exe(exe_path, write_modded):
        return False
    print()
    print("=" * 55)
    print(" SUCCESS! Mod injected (boot stub)!")
    print("=" * 55)
    print()
    print("Keys: F7=status, F8=Player1, F9=Player2, F10=disconnect")
    print()
    return True


EXIT_OK = 0
EXIT_FAILED = 1
EXIT_USAGE = 2   # argparse's own exit code for bad arguments

_CLI_EPILOG = """\
modes:
  (default)  install or update the mod in EXE: main.lua becomes the boot stub
             (tools/stub/main.lua) and the game's own main.lua bytecode moves to
             mod/_game_main.lua. Refuses a main.lua hash it doesn't know.
  --text-patch  with install or --status: the old mode (patches
             tools/game_src/main.lua; needs the decompiled game). Kept for one
             release, then deleted.
  --status   print one JSON line: {"state": "installed" | "not_installed" |
             "out_of_date" | "error", "exe", "game": "kr1" | "kr2" | "kr3" | null,
             "compatible", "vanilla_copy": "missing" | "matches" | "stale", "detail"}
             (vanilla_copy "matches" is from the zip directory; --remove then
             checks every byte before trusting the copy)
  --remove   restore the vanilla game: writes <name>.vanilla.exe back when every
             byte checks out as this build, else rebuilds the exe without the mod;
             refuses when it can't restore. Install and remove write a temp file
             and swap it in, so a killed run never leaves a half-written exe.

exit codes:
  0  done (install/remove succeeded, already vanilla, or status printed)
  1  refused or failed (message says why; for --status, state is "error")
  2  bad arguments
"""


def main(argv: list[str] | None = None) -> int:
    """Run the injector CLI.

    Args:
        argv: Arguments without the program name (default sys.argv[1:]).

    Returns:
        EXIT_OK, EXIT_FAILED or EXIT_USAGE (see the help text).
    """
    parser = argparse.ArgumentParser(
        description="Install, check or remove the co-op mod in a game exe "
                    "(KR1, Frontiers or Origins).",
        epilog=_CLI_EPILOG, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("exe", type=Path, help="the game exe, e.g. .../<game>/<game>.exe")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--status", action="store_true", help="print the mod state as JSON")
    mode.add_argument("--remove", action="store_true", help="restore the vanilla game")
    parser.add_argument("--text-patch", action="store_true",
                        help="old install mode (tools/game_src), kept for one release")
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return EXIT_OK if exc.code == 0 else EXIT_USAGE
    if args.status:
        status = get_status(args.exe, text_patch=args.text_patch)
        print(json.dumps(status))
        return EXIT_FAILED if status["state"] == STATE_ERROR else EXIT_OK
    if args.remove:
        return EXIT_OK if remove_mod(args.exe) else EXIT_FAILED
    return EXIT_OK if inject_mod(args.exe, text_patch=args.text_patch) else EXIT_FAILED


if __name__ == "__main__":
    sys.exit(main())
