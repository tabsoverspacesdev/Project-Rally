"""Tests for inject_mod.py install / --status / --remove (TASK-162, TASK-198).

Every test builds a fake fused exe (stub bytes + zip) in a temp dir and points the
injector's MOD_DIR, main.lua source, provenance, known hashes and boot stub at temp
files (the stub files are copies of the real tools/stub ones). No real game exe,
game folder or tools/game_src file is read or written.

Run: python tools/run_tests.py tools -p test_inject_mod.py
"""

import builtins
import contextlib
import hashlib
import io
import json
import os
import struct
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import inject_mod  # noqa: E402

STUB = b"MZ fake love stub " * 64
MAIN_BYTECODE = b"\x1bLJ\x02 fake original main.lua bytecode"
STEAM_BYTECODE = b"\x1bLJ\x02 fake steam module"
REAL_STUB_DIR = Path(__file__).resolve().parent / "stub"
# Same anchors the injector needs, nothing else from the game.
MAIN_SOURCE = ("\ufeffKR_OS = love.system.getOS()\n"
               "function love.keypressed(key, scancode, isrepeat)\nend\n"
               "function love.textinput(t)\nend\n")


def version_lua(build: str = "6.4.46", const: bytes = b"\x0cRELEASE") -> bytes:
    """Fake version.lua bytecode holding the build string and the build constant."""
    return b"\x1bLJ\x02 version " + build.encode() + b" " + const


def game_entries(game: str = "kr1", build: str = "6.4.46") -> dict[str, bytes]:
    """Entries of a fake clean game archive."""
    return {
        "main.lua": MAIN_BYTECODE,
        "main_globals.lua": b"\x1bLJ\x02 KR_GAME \x08" + game.encode() + b" \x0cdesktop",
        "version.lua": version_lua(build),
        inject_mod.STEAM_LUA_ZIP_PATH: STEAM_BYTECODE,
        f"{game}/data/level01.lua": b"level data " + build.encode(),
    }


def write_exe(path: Path, entries: dict[str, bytes], stub: bytes = STUB) -> bytes:
    """Write a fake fused exe and return its bytes."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
        for name, data in entries.items():
            zf.writestr(name, data)
    data = stub + buf.getvalue()
    path.write_bytes(data)
    return data


def read_entries(path: Path) -> dict[str, bytes]:
    """Return every entry of a fake exe's archive."""
    with zipfile.ZipFile(path) as zf:
        return {n: zf.read(n) for n in zf.namelist()}


class InjectorTestCase(unittest.TestCase):
    """Temp game folder plus patched injector paths."""

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.game_dir = self.root / "Kingdom Rush"
        self.game_dir.mkdir()
        self.exe = self.game_dir / "Kingdom Rush.exe"
        mod_dir = self.root / "mod"
        (mod_dir / "coop").mkdir(parents=True)
        (mod_dir / "init.lua").write_bytes(b"return {}\n")
        (mod_dir / "coop" / "gold.lua").write_bytes(b"local M = {}\nreturn M\n")
        self.mod_dir = mod_dir
        src_dir = self.root / "game_src"
        src_dir.mkdir()
        source = src_dir / "main.lua"
        source.write_text(MAIN_SOURCE, encoding="utf-8")
        provenance = src_dir / "main.lua.source.json"
        self.provenance = provenance
        provenance.write_text(json.dumps(
            {"main_lua_bytecode_sha256": hashlib.sha256(MAIN_BYTECODE).hexdigest()}),
            encoding="utf-8")
        stub_dir = self.root / "stub"
        stub_dir.mkdir()
        self.stub_main = stub_dir / "main.lua"
        self.stub_overlay = stub_dir / "overlay.lua"
        self.stub_main.write_bytes((REAL_STUB_DIR / "main.lua").read_bytes())
        self.stub_overlay.write_bytes((REAL_STUB_DIR / "overlay.lua").read_bytes())
        for name, value in (("MOD_DIR", mod_dir), ("MAIN_LUA_SOURCE", source),
                            ("MAIN_LUA_PROVENANCE", provenance),
                            ("DECOMPILED_DIR", self.root / "no_decompiled"),
                            ("STUB_MAIN_LUA", self.stub_main),
                            ("STUB_OVERLAY_LUA", self.stub_overlay),
                            ("KNOWN_MAIN_LUA_SHA256",
                             frozenset({hashlib.sha256(MAIN_BYTECODE).hexdigest()}))):
            patcher = mock.patch.object(inject_mod, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def run_quiet(self, fn, *args):
        """Call fn with stdout captured; return (result, output)."""
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            result = fn(*args)
        return result, out.getvalue()

    def install(self, exe: Path | None = None, text_patch: bool = False) -> None:
        ok, out = self.run_quiet(inject_mod.inject_mod, exe or self.exe, text_patch)
        self.assertTrue(ok, out)

    def status(self, exe: Path | None = None) -> dict:
        return inject_mod.get_status(exe or self.exe)

    def tearDown(self) -> None:
        left = [p.name for p in self.game_dir.iterdir()
                if p.name.endswith((".tmp", ".exe.backup"))]
        self.assertEqual(left, [], "temp or backup files left in the game folder")


class StatusTest(InjectorTestCase):

    def test_clean_exe_is_not_installed_and_compatible(self) -> None:
        write_exe(self.exe, game_entries())
        st = self.status()
        self.assertEqual(st["state"], "not_installed")
        self.assertTrue(st["compatible"])
        self.assertEqual(st["game"], "kr1")
        self.assertEqual(st["vanilla_copy"], "missing")

    def test_updated_game_is_not_compatible(self) -> None:
        entries = game_entries()
        entries["main.lua"] = b"\x1bLJ\x02 a newer main.lua"
        write_exe(self.exe, entries)
        st = self.status()
        self.assertEqual(st["state"], "not_installed")
        self.assertFalse(st["compatible"])

    def test_installed_then_out_of_date(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        st = self.status()
        self.assertEqual(st["state"], "installed", st)
        self.assertEqual(st["vanilla_copy"], "matches")
        (self.mod_dir / "coop" / "gold.lua").write_bytes(b"-- changed\nreturn {}\n")
        st = self.status()
        self.assertEqual(st["state"], "out_of_date")
        self.assertIn("gold.lua", st["detail"])
        (self.mod_dir / "coop" / "new.lua").write_bytes(b"return {}\n")
        self.assertEqual(self.status()["detail"], "mod file list differs")

    def test_hook_change_is_out_of_date(self) -> None:
        write_exe(self.exe, game_entries())
        self.install(text_patch=True)
        self.assertEqual(inject_mod.get_status(self.exe, True)["state"], "installed")
        with mock.patch.object(inject_mod, "add_main_lua_hooks", lambda s: s + "-- new hook\n"):
            st = inject_mod.get_status(self.exe, True)
        self.assertEqual(st["state"], "out_of_date")
        self.assertEqual(st["detail"], "main.lua hooks differ")
        st = self.status()   # the default stub mode wants a reinstall
        self.assertEqual((st["state"], st["detail"]),
                         ("out_of_date", "installed by the old text-patch mode"))
        self.assertTrue(st["compatible"], st)   # the vanilla copy holds the original

    def test_stub_change_is_out_of_date(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        self.assertEqual(self.status()["state"], "installed")
        self.stub_overlay.write_bytes(self.stub_overlay.read_bytes() + b"-- changed\n")
        self.assertEqual(self.status()["detail"], "mod/boot/overlay.lua differs")
        self.install()
        self.stub_main.write_bytes(self.stub_main.read_bytes() + b"-- changed\n")
        st = self.status()
        self.assertEqual((st["state"], st["detail"]), ("out_of_date", "main.lua stub differs"))

    def test_missing_and_broken_exe_are_errors(self) -> None:
        self.assertEqual(self.status()["state"], "error")
        self.exe.write_bytes(b"not a zip at all")
        st = self.status()
        self.assertEqual(st["state"], "error")
        self.assertIn("cannot read", st["detail"])

    def test_vanilla_copy_is_refused_as_target(self) -> None:
        vanilla = self.game_dir / "Kingdom Rush.vanilla.exe"
        write_exe(vanilla, game_entries())
        self.assertEqual(self.status(vanilla)["state"], "error")


class RemoveTest(InjectorTestCase):

    def test_remove_restores_exact_vanilla(self) -> None:
        original = write_exe(self.exe, game_entries())
        self.install()
        self.assertNotEqual(self.exe.read_bytes(), original)
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assertIn("exact copy", out)
        self.assertEqual(self.exe.read_bytes(), original)
        self.assertEqual(self.status()["state"], "not_installed")

    def test_remove_undoes_multi_instance_patch(self) -> None:
        original = write_exe(self.exe, game_entries())
        self.install()
        entries = read_entries(self.exe)
        entries["version.lua"] = version_lua(const=b"\x0cDEBUGGG")
        write_exe(self.exe, entries)
        self.assertEqual(self.status()["vanilla_copy"], "matches")
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assertEqual(self.exe.read_bytes(), original)

    def test_remove_without_vanilla_copy_rebuilds(self) -> None:
        clean = game_entries()
        write_exe(self.exe, clean)
        self.install()
        (self.game_dir / "Kingdom Rush.vanilla.exe").unlink()
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assertIn("not byte-identical", out)
        self.assertIn("mod/_game_main.lua", out)
        self.assertEqual(read_entries(self.exe), clean)   # the original bytecode is back
        self.assertTrue(self.exe.read_bytes().startswith(STUB))
        self.assertEqual(self.status()["state"], "not_installed")

    def test_remove_text_patch_without_vanilla_copy_rebuilds(self) -> None:
        clean = game_entries()
        write_exe(self.exe, clean)
        self.install(text_patch=True)
        (self.game_dir / "Kingdom Rush.vanilla.exe").unlink()
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assertIn("not byte-identical", out)
        self.assertIn("Verify integrity", out)
        entries = read_entries(self.exe)
        self.assertFalse(any(n.startswith("mod/") for n in entries))
        self.assertEqual(entries.pop("main.lua"), MAIN_SOURCE.lstrip("\ufeff").encode("utf-8"))
        clean.pop("main.lua")
        self.assertEqual(entries, clean)
        self.assertTrue(self.exe.read_bytes().startswith(STUB))
        st = inject_mod.get_status(self.exe, True)
        self.assertEqual(st["state"], "not_installed")
        self.assertTrue(st["compatible"], st)   # install accepts the rebuilt main.lua
        st = self.status()   # the stub install needs the original bytecode
        self.assertFalse(st["compatible"], st)
        self.assertIn("Verify integrity", st["detail"])
        self.install(text_patch=True)
        self.assertEqual(inject_mod.get_status(self.exe, True)["state"], "installed")

    def test_remove_with_stale_vanilla_uses_its_main_lua(self) -> None:
        write_exe(self.exe, game_entries(build="6.4.45"))
        self.install()   # saves the vanilla copy of the old build
        new_build = game_entries(build="6.4.46")
        write_exe(self.exe, new_build)   # Steam update
        self.install()
        self.assertEqual(self.status()["vanilla_copy"], "stale")
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assertIn("original main.lua bytecode", out)
        self.assertEqual(read_entries(self.exe), new_build)

    def test_remove_text_patch_with_stale_vanilla_uses_its_main_lua(self) -> None:
        write_exe(self.exe, game_entries(build="6.4.45"))
        self.install(text_patch=True)
        new_build = game_entries(build="6.4.46")
        write_exe(self.exe, new_build)
        self.install(text_patch=True)
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assertIn("bytecode from the vanilla copy", out)
        self.assertEqual(read_entries(self.exe), new_build)

    def test_remove_on_clean_exe_changes_nothing(self) -> None:
        original = write_exe(self.exe, game_entries())
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok)
        self.assertIn("Nothing to remove", out)
        self.assertEqual(self.exe.read_bytes(), original)

    def test_remove_refuses_protected_and_missing(self) -> None:
        vanilla = self.game_dir / "Kingdom Rush.vanilla.exe"
        original = write_exe(vanilla, game_entries())
        ok, out = self.run_quiet(inject_mod.remove_mod, vanilla)
        self.assertFalse(ok)
        self.assertIn("refusing", out)
        self.assertEqual(vanilla.read_bytes(), original)
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertFalse(ok)
        self.assertIn("not found", out)

    def test_remove_refuses_when_steam_module_cannot_be_restored(self) -> None:
        entries = game_entries()
        entries[inject_mod.STEAM_LUA_ZIP_PATH] = b"-- replaced plain text steam module"
        entries["mod/init.lua"] = b"return {}\n"
        before = write_exe(self.exe, entries)
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertFalse(ok)
        self.assertIn("Nothing was changed", out)
        self.assertEqual(self.exe.read_bytes(), before)

    def test_failed_write_leaves_exe_and_no_temp_file(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        before = self.exe.read_bytes()
        with mock.patch.object(inject_mod.os, "replace", side_effect=PermissionError("locked")):
            ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertFalse(ok)
        self.assertIn("Is the game running?", out)
        self.assertEqual(self.exe.read_bytes(), before)

    def test_unwritable_folder_refuses_cleanly(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        before = self.exe.read_bytes()
        with mock.patch.object(inject_mod.tempfile, "mkstemp",
                               side_effect=PermissionError("read-only folder")):
            ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
            code, _ = self.run_quiet(inject_mod.main, [str(self.exe), "--remove"])
        self.assertFalse(ok)
        self.assertEqual(code, 1)
        self.assertIn("could not write", out)
        self.assertEqual(self.exe.read_bytes(), before)

    def test_unreadable_exe_refuses_cleanly(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        (self.game_dir / "Kingdom Rush.vanilla.exe").unlink()   # forces the rebuild path
        before = self.exe.read_bytes()
        with mock.patch.object(inject_mod.Path, "read_bytes",
                               side_effect=PermissionError("locked")):
            ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
            code, _ = self.run_quiet(inject_mod.main, [str(self.exe), "--remove"])
        self.assertFalse(ok)
        self.assertEqual(code, 1)
        self.assertIn("cannot read", out)
        self.assertIn("Nothing was changed", out)
        self.assertEqual(self.exe.read_bytes(), before)

    def test_frontiers_exe_round_trip(self) -> None:
        exe = self.game_dir / "Kingdom Rush Frontiers.exe"
        original = write_exe(exe, game_entries(game="kr2"))
        self.install(exe)
        self.assertTrue((self.game_dir / "Kingdom Rush Frontiers.vanilla.exe").is_file())
        st = self.status(exe)
        self.assertEqual((st["state"], st["game"]), ("installed", "kr2"))
        ok, out = self.run_quiet(inject_mod.remove_mod, exe)
        self.assertTrue(ok, out)
        self.assertEqual(exe.read_bytes(), original)


class CliTest(InjectorTestCase):

    def test_status_prints_one_json_line(self) -> None:
        write_exe(self.exe, game_entries())
        code, out = self.run_quiet(inject_mod.main, [str(self.exe), "--status"])
        self.assertEqual(code, 0)
        lines = out.strip().splitlines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(json.loads(lines[0])["state"], "not_installed")

    def test_status_error_exits_1(self) -> None:
        code, out = self.run_quiet(inject_mod.main, [str(self.exe), "--status"])
        self.assertEqual(code, 1)
        self.assertEqual(json.loads(out)["state"], "error")

    def test_install_and_remove_exit_codes(self) -> None:
        original = write_exe(self.exe, game_entries())
        self.assertEqual(self.run_quiet(inject_mod.main, [str(self.exe)])[0], 0)
        self.assertEqual(self.status()["state"], "installed")
        self.assertEqual(self.run_quiet(inject_mod.main, [str(self.exe), "--remove"])[0], 0)
        self.assertEqual(self.exe.read_bytes(), original)

    def test_bad_arguments_exit_2(self) -> None:
        with contextlib.redirect_stderr(io.StringIO()):
            code, _ = self.run_quiet(inject_mod.main, [str(self.exe), "--status", "--remove"])
            self.assertEqual(code, 2)
            self.assertEqual(self.run_quiet(inject_mod.main, [])[0], 2)


def build_zip_exe(path: Path, entries: dict[str, bytes], compression: int = zipfile.ZIP_DEFLATED,
                  gap_after: str | None = None, trailing: bytes = b"") -> bytes:
    """Write a fake exe with options for hostile layouts; return its bytes.

    Args:
        path: Where to write.
        entries: Archive entries.
        compression: zipfile compression for every entry.
        gap_after: Put hidden bytes after this entry (offsets stay valid).
        trailing: Bytes appended after the end record.
    """
    buf = io.BytesIO()
    buf.write(STUB)
    with zipfile.ZipFile(buf, "w", compression) as zf:
        for name, data in entries.items():
            zf.writestr(name, data)
            if name == gap_after:
                buf.seek(0, io.SEEK_END)
                buf.write(b"hidden blob between entries")
                zf.start_dir = buf.tell()   # next entry goes after the blob
    data = buf.getvalue() + trailing
    path.write_bytes(data)
    return data


def set_method(data: bytes, name: str, method: int) -> bytes:
    """Return data with one entry's compression method field changed in both headers."""
    buf = bytearray(data)
    with zipfile.ZipFile(io.BytesIO(data)) as zf:
        struct.pack_into("<H", buf, zf.getinfo(name).header_offset + 8, method)
        pos = zf.start_dir
        for _ in zf.infolist():
            n, m, k = struct.unpack_from("<HHH", data, pos + 28)
            if data[pos + 46:pos + 46 + n].decode() == name:
                struct.pack_into("<H", buf, pos + 10, method)
            pos += 46 + n + m + k
    return bytes(buf)


UNKNOWN_COMPRESSION = 99   # no zipfile support: reading raises NotImplementedError


class VanillaTrustTest(InjectorTestCase):
    """S162-1: a planted or damaged vanilla copy is never restored as exact."""

    def vanilla(self) -> Path:
        return self.game_dir / "Kingdom Rush.vanilla.exe"

    def assert_rebuilt(self, out: str) -> None:
        self.assertNotIn("exact copy of this game build", out)
        self.assertIn("not byte-identical", out)
        entries = read_entries(self.exe)
        self.assertFalse(any(n.startswith("mod/") for n in entries))
        self.assertEqual(entries[inject_mod.STEAM_LUA_ZIP_PATH], STEAM_BYTECODE)

    def test_planted_text_steam_module_is_not_restored(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        planted = game_entries()
        planted[inject_mod.STEAM_LUA_ZIP_PATH] = b"-- planted plain text module"
        write_exe(self.vanilla(), planted)
        self.assertEqual(self.status()["vanilla_copy"], "stale")
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assert_rebuilt(out)

    def test_edited_entry_with_wrong_crc_is_not_restored(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        data = bytearray(build_zip_exe(self.vanilla(), game_entries(), zipfile.ZIP_STORED))
        at = data.index(b"level data 6.4.46")
        data[at] = ord("L")   # same size, CRC in the headers left as it was
        self.vanilla().write_bytes(bytes(data))
        self.assertEqual(self.status()["vanilla_copy"], "matches")   # directory looks fine
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assertIn("failed the byte-for-byte check", out)
        self.assert_rebuilt(out)

    def test_hidden_blob_between_entries_is_not_restored(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        build_zip_exe(self.vanilla(), game_entries(), gap_after="version.lua")
        self.assertEqual(self.status()["vanilla_copy"], "matches")
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assert_rebuilt(out)

    def test_bytes_after_end_record_are_not_restored(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        build_zip_exe(self.vanilla(), game_entries(), trailing=b"appended payload")
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assert_rebuilt(out)

    def test_copy_swapped_after_check_is_not_what_gets_written(self) -> None:
        original = write_exe(self.exe, game_entries())
        self.install()
        real_verify = inject_mod._verified_vanilla_bytes

        def verify_then_swap(*args):
            result = real_verify(*args)
            self.vanilla().write_bytes(b"swapped in after the check")
            return result

        with mock.patch.object(inject_mod, "_verified_vanilla_bytes", verify_then_swap):
            ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assertEqual(self.exe.read_bytes(), original)

    def text_steam_install(self) -> bytes:
        """An exe an old injector left with a text Steam module; returns the clean original."""
        original = write_exe(self.vanilla(), game_entries())
        entries = game_entries()
        entries[inject_mod.STEAM_LUA_ZIP_PATH] = b"-- old injector text module"
        entries["mod/init.lua"] = b"return {}\n"
        write_exe(self.exe, entries)
        return original

    def test_text_steam_restores_only_with_recorded_hash(self) -> None:
        original = self.text_steam_install()
        before = self.exe.read_bytes()
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertFalse(ok, out)   # no recorded hash: the copy's module can't be trusted
        self.assertIn("Nothing was changed", out)
        self.assertEqual(self.exe.read_bytes(), before)
        recorded = json.loads(self.provenance.read_text(encoding="utf-8"))
        recorded[inject_mod._STEAM_SHA_KEY] = hashlib.sha256(STEAM_BYTECODE).hexdigest()
        self.provenance.write_text(json.dumps(recorded), encoding="utf-8")
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assertEqual(self.exe.read_bytes(), original)

    def test_stale_copy_steam_module_needs_recorded_hash(self) -> None:
        write_exe(self.vanilla(), game_entries(build="6.4.45"))
        entries = game_entries()
        entries[inject_mod.STEAM_LUA_ZIP_PATH] = b"-- old injector text module"
        entries["mod/init.lua"] = b"return {}\n"
        before = write_exe(self.exe, entries)
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertFalse(ok, out)
        self.assertEqual(self.exe.read_bytes(), before)


class DamagedArchiveTest(InjectorTestCase):
    """S162-2 and S162-3: damaged or oversized entries give a clean error."""

    def test_status_on_damaged_main_lua_prints_json_error(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        self.exe.write_bytes(set_method(self.exe.read_bytes(), "main.lua", UNKNOWN_COMPRESSION))
        code, out = self.run_quiet(inject_mod.main, [str(self.exe), "--status"])
        self.assertEqual(code, 1)
        lines = out.strip().splitlines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(json.loads(lines[0])["state"], "error")

    def test_remove_on_damaged_entry_refuses(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        (self.game_dir / "Kingdom Rush.vanilla.exe").unlink()
        damaged = set_method(self.exe.read_bytes(), "kr1/data/level01.lua", UNKNOWN_COMPRESSION)
        self.exe.write_bytes(damaged)
        code, out = self.run_quiet(inject_mod.main, [str(self.exe), "--remove"])
        self.assertEqual(code, 1)
        self.assertIn("Nothing was changed", out)
        self.assertEqual(self.exe.read_bytes(), damaged)

    def test_oversized_main_lua_is_an_error_without_inflating(self) -> None:
        entries = game_entries()
        entries["main.lua"] = bytes(2 * inject_mod.MAX_SMALL_ENTRY)
        write_exe(self.exe, entries)
        real_read = zipfile.ZipFile.read

        def guarded_read(archive, name, pwd=None):
            if name == "main.lua":
                raise AssertionError("main.lua was inflated")
            return real_read(archive, name, pwd)

        with mock.patch.object(zipfile.ZipFile, "read", guarded_read):
            st = self.status()
        self.assertEqual(st["state"], "error")
        self.assertIn("limit", st["detail"])


class TargetAndWriteTest(InjectorTestCase):
    """S162-4, S162-5 and S171-3: aliases, hard links, temp files, killed writes."""

    def test_vanilla_aliases_are_refused(self) -> None:
        vanilla = self.game_dir / "Kingdom Rush.vanilla.exe"
        original = write_exe(vanilla, game_entries())
        for alias in (str(vanilla) + ".", str(vanilla) + " ", str(vanilla) + "::$DATA"):
            ok, out = self.run_quiet(inject_mod.inject_mod, Path(alias))
            self.assertFalse(ok, alias)
            self.assertIn("refusing", out)
            self.assertEqual(self.status(Path(alias))["state"], "error")
        self.assertEqual(vanilla.read_bytes(), original)

    def test_install_refuses_a_hard_link(self) -> None:
        original = write_exe(self.exe, game_entries())
        other = self.root / "elsewhere.exe"
        os.link(self.exe, other)
        ok, out = self.run_quiet(inject_mod.inject_mod, self.exe)
        self.assertFalse(ok)
        self.assertIn("hard link", out)
        self.assertEqual(other.read_bytes(), original)

    def test_remove_refuses_exe_linked_to_its_vanilla_copy(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        vanilla = self.game_dir / "Kingdom Rush.vanilla.exe"
        vanilla.unlink()
        os.link(self.exe, vanilla)
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertFalse(ok)
        self.assertIn("same file as its vanilla copy", out)

    def test_install_failing_mid_write_keeps_the_exe(self) -> None:
        original = write_exe(self.exe, game_entries())
        real_fdopen = os.fdopen

        class HalfWrite:
            """Writes half of the first chunk, then fails like a full disk."""

            def __init__(self, f) -> None:
                self.f = f

            def __enter__(self):
                return self

            def __exit__(self, *exc) -> None:
                self.f.close()

            def write(self, data: bytes) -> None:
                self.f.write(data[:len(data) // 2])
                raise OSError("disk full")

        with mock.patch.object(inject_mod.os, "fdopen",
                               lambda fd, mode: HalfWrite(real_fdopen(fd, mode))):
            ok, out = self.run_quiet(inject_mod.inject_mod, self.exe)
        self.assertFalse(ok)
        self.assertIn("Nothing was changed", out)
        self.assertEqual(self.exe.read_bytes(), original)

    def test_stale_temp_files_are_deleted_by_name_only(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        left = self.game_dir / "Kingdom Rush.ab12cd_9.mpwrite.tmp"
        left.write_bytes(b"x" * 100)
        not_ours = [self.game_dir / "Kingdom Rush.short.mpwrite.tmp",
                    self.game_dir / "Other Game.ab12cd34.mpwrite.tmp"]
        for path in not_ours:
            path.write_bytes(b"keep")
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assertFalse(left.exists())
        for path in not_ours:
            self.assertTrue(path.exists())
            path.unlink()


class VersionLuaTest(unittest.TestCase):
    """TASK-258: mod/version.lua bytes and the b / g rules, shared with StubInstall.cs.

    The launcher's test uses the same sample and must get the same three values.
    """

    SAMPLE_PINS = {"stub/main.lua": b"stub main\n", "stub/overlay.lua": b"overlay\n",
                   "mod/init.lua": b"return {}\n", "mod/a/b.lua": b"x\n", "mod/a.lua": b"y\n",
                   "mod/Z.lua": b"z\n", "mod/version.lua": b"left out"}
    SAMPLE_GAME_MAIN = b"\x1bLJ\x02sample main"
    SAMPLE_B = "54220382c826"
    SAMPLE_G = "62a0d2d9d591"

    def test_sample_b_and_g(self) -> None:
        self.assertEqual(inject_mod.build_id(self.SAMPLE_PINS), self.SAMPLE_B)
        self.assertEqual(inject_mod.game_id(self.SAMPLE_GAME_MAIN), self.SAMPLE_G)

    def test_b_spelled_out(self) -> None:
        # Byte order: "mod/Z.lua" < "mod/a.lua" < "mod/a/b.lua" < "mod/init.lua" < "stub/...".
        order = ["mod/Z.lua", "mod/a.lua", "mod/a/b.lua", "mod/init.lua", "stub/main.lua",
                 "stub/overlay.lua"]
        text = "".join(f"{p}\n{hashlib.sha256(self.SAMPLE_PINS[p]).hexdigest()}\n" for p in order)
        self.assertEqual(hashlib.sha256(text.encode("utf-8")).hexdigest()[:12], self.SAMPLE_B)

    def test_version_file_is_left_out(self) -> None:
        pins = dict(self.SAMPLE_PINS)
        pins["mod/version.lua"] = b"anything else"
        self.assertEqual(inject_mod.build_id(pins), self.SAMPLE_B)
        pins["mod/a.lua"] = b"y \n"
        self.assertNotEqual(inject_mod.build_id(pins), self.SAMPLE_B)

    def test_exact_bytes(self) -> None:
        self.assertEqual(inject_mod.version_lua_bytes("dev", self.SAMPLE_B, self.SAMPLE_G),
                         b'return {v = "dev", b = "54220382c826", g = "62a0d2d9d591"}\n')
        self.assertEqual(inject_mod.version_lua_bytes("1.2.3", self.SAMPLE_B, self.SAMPLE_G),
                         b'return {v = "1.2.3", b = "54220382c826", g = "62a0d2d9d591"}\n')

    def test_bad_shapes_refused(self) -> None:
        for v in ("", "x" * 17, "1 2", 'a"b', "v\n"):
            with self.assertRaises(ValueError):
                inject_mod.version_lua_bytes(v, self.SAMPLE_B, self.SAMPLE_G)
        for h in ("54220382C826", "54220382c82", "54220382c8267", "unpinned"):
            with self.assertRaises(ValueError):
                inject_mod.version_lua_bytes("dev", h, self.SAMPLE_G)
            with self.assertRaises(ValueError):
                inject_mod.version_lua_bytes("dev", self.SAMPLE_B, h)


class StubInstallTest(InjectorTestCase):
    """TASK-198: the boot stub install, update and remove."""

    def vanilla(self) -> Path:
        return self.game_dir / "Kingdom Rush.vanilla.exe"

    def assert_stub_install(self, clean: dict[str, bytes]) -> None:
        entries = read_entries(self.exe)
        self.assertEqual(entries.pop("main.lua"), self.stub_main.read_bytes())
        self.assertEqual(entries.pop(inject_mod.GAME_MAIN_ENTRY), MAIN_BYTECODE)
        self.assertEqual(entries.pop(inject_mod.OVERLAY_ENTRY), self.stub_overlay.read_bytes())
        self.assertEqual(entries.pop("mod/init.lua"), b"return {}\n")
        self.assertEqual(entries.pop("mod/coop/gold.lua"),
                         (self.mod_dir / "coop" / "gold.lua").read_bytes())
        # TASK-258: the generated version file, over the pins of what was packed.
        pins = {"stub/main.lua": self.stub_main.read_bytes(),
                "stub/overlay.lua": self.stub_overlay.read_bytes(),
                "mod/init.lua": b"return {}\n",
                "mod/coop/gold.lua": (self.mod_dir / "coop" / "gold.lua").read_bytes()}
        self.assertEqual(entries.pop(inject_mod.VERSION_ENTRY), inject_mod.version_lua_bytes(
            "dev", inject_mod.build_id(pins), inject_mod.game_id(MAIN_BYTECODE)))
        clean = dict(clean)
        clean.pop("main.lua")
        self.assertEqual(entries, clean)   # every game entry copied as it was
        self.assertTrue(self.exe.read_bytes().startswith(STUB))

    def test_install_writes_stub_and_moves_the_bytecode(self) -> None:
        clean = game_entries()
        original = write_exe(self.exe, clean)
        self.install()
        self.assert_stub_install(clean)
        self.assertEqual(self.vanilla().read_bytes(), original)
        st = self.status()
        self.assertEqual((st["state"], st["compatible"], st["game"]), ("installed", True, "kr1"))

    def test_update_keeps_the_original_bytecode(self) -> None:
        clean = game_entries()
        original = write_exe(self.exe, clean)
        self.install()
        (self.mod_dir / "coop" / "gold.lua").write_bytes(b"-- changed\nreturn {}\n")
        self.assertEqual(self.status()["state"], "out_of_date")
        self.install()
        self.assert_stub_install(clean)
        self.vanilla().unlink()   # the update reads the bytecode from the exe itself
        (self.mod_dir / "coop" / "gold.lua").write_bytes(b"-- again\nreturn {}\n")
        self.install()
        self.assert_stub_install(clean)
        self.assertEqual(self.status()["state"], "installed")
        self.assertFalse(self.vanilla().exists())   # never saved from a modded exe
        write_exe(self.vanilla(), clean)
        ok, out = self.run_quiet(inject_mod.remove_mod, self.exe)
        self.assertTrue(ok, out)
        self.assertEqual(self.exe.read_bytes(), original)

    def test_unknown_main_lua_hash_is_refused(self) -> None:
        entries = game_entries()
        entries["main.lua"] = b"\x1bLJ\x02 a newer main.lua"
        before = write_exe(self.exe, entries)
        ok, out = self.run_quiet(inject_mod.inject_mod, self.exe)
        self.assertFalse(ok)
        self.assertIn("co-op waits for a matching version", out)
        self.assertEqual(self.exe.read_bytes(), before)
        self.assertFalse(self.vanilla().exists())
        st = self.status()
        self.assertFalse(st["compatible"])
        self.assertIn("not a known build", st["detail"])

    def test_unknown_saved_bytecode_is_refused(self) -> None:
        write_exe(self.exe, game_entries())
        self.install()
        entries = read_entries(self.exe)
        entries[inject_mod.GAME_MAIN_ENTRY] = b"\x1bLJ\x02 swapped bytecode"
        before = write_exe(self.exe, entries)
        ok, out = self.run_quiet(inject_mod.inject_mod, self.exe)
        self.assertFalse(ok)
        self.assertIn("not a known build", out)
        self.assertEqual(self.exe.read_bytes(), before)

    def test_text_steam_module_and_unknown_game_are_refused(self) -> None:
        entries = game_entries()
        entries[inject_mod.STEAM_LUA_ZIP_PATH] = b"-- old injector text module"
        before = write_exe(self.exe, entries)
        ok, out = self.run_quiet(inject_mod.inject_mod, self.exe)
        self.assertFalse(ok)
        self.assertIn("Verify the game files in Steam, then install again", out)
        self.assertEqual(self.exe.read_bytes(), before)
        entries = game_entries()
        entries.pop("main_globals.lua")
        before = write_exe(self.exe, entries)
        ok, out = self.run_quiet(inject_mod.inject_mod, self.exe)
        self.assertFalse(ok)
        self.assertIn("cannot tell which game", out)
        self.assertEqual(self.exe.read_bytes(), before)

    def test_text_patch_install_moves_to_the_stub(self) -> None:
        clean = game_entries()
        write_exe(self.exe, clean)
        self.install(text_patch=True)
        self.install()   # the original comes from the vanilla copy
        self.assert_stub_install(clean)
        self.install(text_patch=True)
        self.vanilla().unlink()
        before = self.exe.read_bytes()
        ok, out = self.run_quiet(inject_mod.inject_mod, self.exe)
        self.assertFalse(ok)
        self.assertIn("no vanilla copy holds the original", out)
        self.assertEqual(self.exe.read_bytes(), before)

    def test_frontiers_stub_install(self) -> None:
        exe = self.game_dir / "Kingdom Rush Frontiers.exe"
        original = write_exe(exe, game_entries(game="kr2"))
        ok, out = self.run_quiet(inject_mod.inject_mod, exe)
        self.assertTrue(ok, out)
        self.assertIn("Game: kr2", out)
        self.assertEqual(read_entries(exe)[inject_mod.GAME_MAIN_ENTRY], MAIN_BYTECODE)
        ok, out = self.run_quiet(inject_mod.remove_mod, exe)
        self.assertTrue(ok, out)
        self.assertEqual(exe.read_bytes(), original)

    def test_cli_text_patch_flag(self) -> None:
        write_exe(self.exe, game_entries())
        self.assertEqual(self.run_quiet(inject_mod.main, [str(self.exe), "--text-patch"])[0], 0)
        self.assertNotIn(inject_mod.GAME_MAIN_ENTRY, read_entries(self.exe))
        code, out = self.run_quiet(inject_mod.main, [str(self.exe), "--status", "--text-patch"])
        self.assertEqual((code, json.loads(out)["state"]), (0, "installed"))
        self.assertEqual(self.run_quiet(inject_mod.main, [str(self.exe)])[0], 0)
        self.assertIn(inject_mod.GAME_MAIN_ENTRY, read_entries(self.exe))


class NoGameSourceTest(InjectorTestCase):
    """TASK-198 finish line 3: stub mode opens nothing under tools/game_src or decompiled/."""

    def forbidden(self) -> list[str]:
        project = Path(inject_mod.PROJECT_DIR).resolve()
        dirs = [self.root / "game_src", self.root / "no_decompiled",
                project / "tools" / "game_src", project / "decompiled"]
        forms = {os.path.normcase(os.path.abspath(f)) for d in dirs for f in (d, d.resolve())}
        return [f + os.sep for f in forms]

    def record_opens(self) -> list[str]:
        """Patch every way the injector opens a file; return the list it fills."""
        opened: list[str] = []

        def recording(real):
            def wrapper(file, *args, **kwargs):
                if isinstance(file, (str, bytes, os.PathLike)):
                    opened.append(os.path.normcase(os.path.abspath(os.fsdecode(file))))
                return real(file, *args, **kwargs)
            return wrapper

        for target, name in ((io, "open"), (builtins, "open"), (os, "open")):
            patcher = mock.patch.object(target, name, recording(getattr(target, name)))
            patcher.start()
            self.addCleanup(patcher.stop)
        return opened

    def hits(self, opened: list[str]) -> list[str]:
        bad = self.forbidden()
        return [p for p in opened if any((p + os.sep).startswith(b) for b in bad)]

    def test_stub_mode_reads_no_game_source(self) -> None:
        clean = game_entries()
        write_exe(self.exe, clean)
        opened = self.record_opens()
        self.install()
        self.status()
        (self.mod_dir / "coop" / "gold.lua").write_bytes(b"-- changed\nreturn {}\n")
        self.status()
        self.install()
        self.assertTrue(self.run_quiet(inject_mod.remove_mod, self.exe)[0])   # exact copy
        self.install()
        self.vanilla_path().unlink()
        self.assertTrue(self.run_quiet(inject_mod.remove_mod, self.exe)[0])   # rebuild
        write_exe(self.exe, game_entries(build="6.4.45"))
        self.install()   # saves a copy of the old build
        write_exe(self.exe, clean)
        self.install()
        self.assertTrue(self.run_quiet(inject_mod.remove_mod, self.exe)[0])   # stale copy
        self.assertEqual(read_entries(self.exe), clean)
        self.assertTrue(any(p.endswith("kingdom rush.exe") for p in opened), "recorder idle")
        self.assertEqual(self.hits(opened), [])

    def test_text_patch_mode_does_read_game_source(self) -> None:
        """Control: the recorder sees the old mode's reads."""
        write_exe(self.exe, game_entries())
        opened = self.record_opens()
        self.install(text_patch=True)
        self.assertNotEqual(self.hits(opened), [])

    def vanilla_path(self) -> Path:
        return self.game_dir / "Kingdom Rush.vanilla.exe"


import temp_guard  # noqa: E402,F401  TASK-260: refuses unless the temp folder is inside the repo (run_tests.py)

if __name__ == "__main__":
    unittest.main()
