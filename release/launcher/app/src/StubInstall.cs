// The co-op installer built into the launcher (TASK-197 step 1), so a player needs no
// Python. A port of tools/inject_mod.py's stub mode (TASK-198, fc1478a) and of its
// --status and --remove, writing the same archive entries:
//   main.lua             = stub/main.lua (tools/stub/main.lua)
//   mod/_game_main.lua   = the game's own main.lua bytes, moved
//   mod/boot/overlay.lua = stub/overlay.lua (tools/stub/overlay.lua)
//   mod/**.lua           = the mod, in the injector's order
// Every other entry keeps its stored bytes. tests/cross_check.py runs this and the
// Python injector on the same fake exes and compares the entries byte for byte.
//
// What it reads: the game exe, its <name>.vanilla.exe, and the payload next to the
// launcher (mod\, stub\). Each payload file is pinned by SHA-256 at build time
// (BuildInfo.PayloadPins, S198-3) and checked again, from the bytes it then packs, on
// every use. It never extracts an entry and builds no path from an entry name.
// Where it differs from the Python on purpose:
//   - the temp file is flushed to disk before it replaces the exe (S198-1), and the
//     vanilla copy is written that way too, from the bytes that were read and checked;
//   - remove refuses an archive with no main.lua or a repeated name (S198-2);
//   - no game source ships, so where the Python falls back to tools/game_src/main.lua
//     (an old text-patch install with no original anywhere) this refuses;
//   - an exe that is itself a link is refused (the Python follows it).
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32.SafeHandles;

namespace CoopLauncher
{
    // What ModInstaller drives: the built-in installer, or a fake one in the tests.
    internal interface IModEngine
    {
        string Unavailable { get; }
        // The injector's --status fields: state, exe, game, compatible, vanilla_copy, detail.
        Dictionary<string, object> Status(string exe);
        // TASK-434: for an out-of-date exe, the v of the whole dev or newer build it holds, or null.
        string TestBuild(string exe);
        // Each returns its closing line, or throws InvalidOperationException with the reason.
        string Install(string exe);
        string Remove(string exe);
    }

    internal sealed class StubInstaller : IModEngine
    {
        public const string GameMainEntry = "mod/_game_main.lua";
        public const string OverlayEntry = "mod/boot/overlay.lua";
        const string ModPrefix = "mod/";
        const string MainEntry = "main.lua";
        const string SteamEntry = "all-desktop/platform_services_steam.lua";
        const string VersionEntry = "version.lua";
        const string GlobalsEntry = "main_globals.lua";
        const string StubMainPin = "stub/main.lua";
        const string StubOverlayPin = "stub/overlay.lua";
        const string ModInitPin = "mod/init.lua";   // what the stub requires; must ship
        // TASK-258: the build's identity, written by every install (inject_mod.VERSION_ENTRY).
        public const string ModVersionEntry = "mod/version.lua";
        const int BuildHashHex = 12;                // inject_mod.BUILD_HASH_HEX: b and g are this many hex
        static readonly Regex VersionRx = new Regex(@"^[0-9A-Za-z.-]{1,16}\z");   // inject_mod.VERSION_RE
        static readonly Regex HashRx = new Regex(@"^[0-9a-f]{12}\z");             // BuildHashHex lowercase hex
        // inject_mod.MAX_SMALL_ENTRY: main.lua is 20,379 bytes; a crafted entry can't make us
        // inflate hundreds of MB (S162-3).
        const long MaxSmallEntry = 1024 * 1024;
        const long MaxPayloadFile = 4 * 1024 * 1024;   // the largest mod file is about 100 KB
        // replace_exe's temp names: <stem>.<8 of a-z 0-9 _>.mpwrite.tmp (mkstemp's alphabet),
        // so this and the Python each clear what the other left behind.
        const string TempSuffix = ".mpwrite.tmp";
        const string TempChars = "abcdefghijklmnopqrstuvwxyz0123456789_";
        const int TempRandomLen = 8;
        public const string VerifyHint = "Use Steam: right-click the game > Properties > Installed Files > Verify integrity of game files.";
        static readonly byte[] LjMagic = { 0x1b, (byte)'L', (byte)'J' };
        static readonly byte[] KrMpMark = Encoding.ASCII.GetBytes("_kr_mp");
        // tools/patch_multi_instance.py swaps this constant in version.lua (same length).
        static readonly byte[] VersionRelease = Cat(new byte[] { 0x0c }, Encoding.ASCII.GetBytes("RELEASE"));
        static readonly byte[] VersionDebug = Cat(new byte[] { 0x0c }, Encoding.ASCII.GetBytes("DEBUGGG"));
        static readonly string[] ProtectedSuffixes = { ".vanilla.exe", ".exe.backup" };

        readonly string _root;
        readonly string[] _pins;
        readonly HashSet<string> _known;
        readonly string _unavailable;
        readonly string _version;   // v in mod/version.lua: the launcher's X.Y.Z

        // root: the folder holding mod\ and stub\. pins: payload path, SHA-256, ... (paths with
        // '/'). known: SHA-256 of the game main.lua builds the mod is made for.
        // version: v for mod/version.lua; null means this build's BuildInfo.Version (the
        // cross-check passes the injector's "dev").
        public StubInstaller(string root, string[] pins, IEnumerable<string> known, string version = null)
        {
            _root = root;
            _version = version ?? BuildInfo.Version;
            _pins = pins ?? new string[0];
            _known = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            if (known != null)
                foreach (var k in known) if (k != null && Regex.IsMatch(k, "^[0-9A-Fa-f]{64}$")) _known.Add(k);
            if (string.IsNullOrEmpty(root) || !Path.IsPathRooted(root)) _unavailable = "this launcher build has no co-op installer";
            else if (_pins.Length == 0 || _pins.Length % 2 != 0) _unavailable = "this launcher build has no co-op files";
            else if (_known.Count == 0) _unavailable = "this launcher build doesn't know which game build co-op is made for";
            else if (!VersionRx.IsMatch(_version ?? "")) _unavailable = "this launcher build has a bad version";
            for (int i = 0; _unavailable == null && i + 1 < _pins.Length; i += 2)
                if (!PinPathOk(_pins[i]) || !Regex.IsMatch(_pins[i + 1] ?? "", "^[0-9A-Fa-f]{64}$")) _unavailable = "this launcher build has a bad co-op file list";
            if (_unavailable == null)
                foreach (var need in new[] { StubMainPin, StubOverlayPin, ModInitPin })
                    if (Array.IndexOf(_pins, need) < 0) _unavailable = "this launcher build has a bad co-op file list";
        }

        public static StubInstaller FromBuild(string launcherDir)
        {
            string sha = BuildInfo.ExpectedMainLuaSha256;   // a local: the const may be null (CS0162)
            return new StubInstaller(launcherDir, BuildInfo.PayloadPins, sha == null ? null : new[] { sha });
        }

        // mod/assets/<name>.png: owner-made art (no game pixels), packed byte for byte. One
        // segment of [a-z0-9_] under mod/assets/, so no traversal, case or nesting tricks.
        static readonly Regex AssetPngRx = new Regex(@"^mod/assets/[a-z0-9_]+\.png\z", RegexOptions.CultureInvariant);
        static readonly byte[] PngMagic = { 0x89, (byte)'P', (byte)'N', (byte)'G', 0x0D, 0x0A, 0x1A, 0x0A };

        static bool IsAssetPng(string rel) { return rel != null && AssetPngRx.IsMatch(rel); }

        static bool HasPngMagic(byte[] d)
        {
            if (d == null || d.Length < PngMagic.Length) return false;
            for (int i = 0; i < PngMagic.Length; i++) if (d[i] != PngMagic[i]) return false;
            return true;
        }

        static bool PinPathOk(string rel)
        {
            if (IsAssetPng(rel)) return true;
            if (string.IsNullOrEmpty(rel) || !rel.EndsWith(".lua", StringComparison.Ordinal)) return false;
            if (rel != StubMainPin && rel != StubOverlayPin && !rel.StartsWith(ModPrefix, StringComparison.Ordinal)) return false;
            foreach (var part in rel.Split('/'))
                if (part.Length == 0 || part == "." || part == ".." || part.IndexOfAny(new[] { '\\', ':', '\0' }) >= 0) return false;
            return true;
        }

        public string Unavailable
        {
            get
            {
                if (_unavailable != null) return _unavailable;
                if (!File.Exists(PayloadPath(StubMainPin))) return "the co-op files next to the launcher are missing (stub\\main.lua)";
                return null;
            }
        }

        string PayloadPath(string rel) { return Path.Combine(_root, rel.Replace('/', '\\')); }

        // ---------- the payload ----------

        sealed class Payload
        {
            public byte[] StubMain, Overlay;
            public readonly List<KeyValuePair<string, byte[]>> Mods = new List<KeyValuePair<string, byte[]>>();
        }

        // Every pinned file, each checked against its pin. The pins are exactly what a release
        // ships (build.ps1 leaves the dead code out), so a missing one means a damaged install
        // (a partial unzip, a quarantined file): refuse rather than pack a mod that can't boot.
        // Nothing unpinned is ever packed.
        Payload LoadPayload()
        {
            string why = Unavailable;
            if (why != null) throw new InvalidOperationException("Can't change co-op: " + why + ".");
            var p = new Payload();
            for (int i = 0; i + 1 < _pins.Length; i += 2)
            {
                string rel = _pins[i];
                string path = PayloadPath(rel);
                byte[] b = null;
                try
                {
                    var fi = new FileInfo(path);
                    if (fi.Exists)
                    {
                        if (fi.Length > MaxPayloadFile) throw new InvalidOperationException("The co-op file " + rel + " is too large.");
                        b = File.ReadAllBytes(path);
                    }
                }
                catch (IOException ex) { throw new InvalidOperationException("Can't read the co-op file " + rel + ": " + ex.Message); }
                catch (UnauthorizedAccessException ex) { throw new InvalidOperationException("Can't read the co-op file " + rel + ": " + ex.Message); }
                if (b == null)
                    throw new InvalidOperationException("The co-op file " + rel + " is missing next to the launcher. Reinstall the launcher.");
                if (!string.Equals(ModInstaller.FileSha256Bytes(b), _pins[i + 1], StringComparison.OrdinalIgnoreCase))
                    throw new InvalidOperationException("The co-op file " + rel + " changed after this launcher was built, so the launcher won't install it. Reinstall the launcher.");
                if (IsAssetPng(rel) && !HasPngMagic(b))
                    throw new InvalidOperationException("The co-op file " + rel + " is not a PNG image, so the launcher won't install it. Reinstall the launcher.");
                if (rel == StubMainPin) p.StubMain = b;
                else if (rel == StubOverlayPin) p.Overlay = b;
                else if (rel != GameMainEntry && rel != OverlayEntry && rel != ModVersionEntry) p.Mods.Add(new KeyValuePair<string, byte[]>(rel, b));   // install writes those three itself
            }
            if (p.StubMain == null || p.Overlay == null) throw new InvalidOperationException("This launcher build has no boot stub.");
            // The injector's order: every .lua, then the mod/assets PNGs (inject_mod._mod_files).
            p.Mods.Sort((a, b) =>
            {
                int k = IsAssetPng(a.Key).CompareTo(IsAssetPng(b.Key));
                return k != 0 ? k : PathOrder(a.Key, b.Key);
            });
            return p;
        }

        // The injector's order: sorted(MOD_DIR.rglob("*.lua")), and Windows paths compare
        // by their lower-cased parts.
        public static int PathOrder(string a, string b)
        {
            var pa = a.ToLowerInvariant().Split('/');
            var pb = b.ToLowerInvariant().Split('/');
            for (int i = 0; i < Math.Min(pa.Length, pb.Length); i++)
            {
                int c = string.CompareOrdinal(pa[i], pb[i]);
                if (c != 0) return c;
            }
            return pa.Length.CompareTo(pb.Length);
        }

        // ---------- status ----------

        public Dictionary<string, object> Status(string exe)
        {
            var st = new Dictionary<string, object> {
                { "state", ModInstaller.StateErrorName }, { "exe", exe }, { "game", null },
                { "compatible", false }, { "vanilla_copy", "missing" }, { "detail", null } };
            string problem = TargetProblem(exe, false);
            if (problem != null) { st["detail"] = problem; return st; }
            try
            {
                string full = Path.GetFullPath(exe);
                using (var z = new FusedZip(full))
                {
                    st["game"] = DetectGame(z);
                    st["vanilla_copy"] = VanillaState(full, z);
                    if (HasMod(z))
                    {
                        string reason = OutOfDateReason(z, LoadPayload());
                        st["state"] = reason != null ? ModInstaller.StateOutdated : ModInstaller.StateInstalled;
                        st["detail"] = reason;
                    }
                    else st["state"] = ModInstaller.StateNotInstalled;
                    try
                    {
                        StubInputs(z, full);
                        st["compatible"] = true;
                    }
                    catch (Refused ex)
                    {
                        if (st["detail"] == null) st["detail"] = ex.Message;
                    }
                }
            }
            catch (FileNotFoundException)
            {
                st["state"] = ModInstaller.StateErrorName;
                st["detail"] = "file not found";
            }
            catch (Exception ex)
            {
                if (!IsReadError(ex)) throw;
                st["state"] = ModInstaller.StateErrorName;
                st["detail"] = "cannot read the exe: " + ex.Message;
            }
            return st;
        }

        // ---------- install ----------

        public string Install(string exe)
        {
            string problem = TargetProblem(exe, true);
            if (problem != null) throw new InvalidOperationException("refusing to inject into " + exe + ": " + problem);
            if (!File.Exists(exe)) throw new InvalidOperationException("File not found: " + exe);
            exe = Path.GetFullPath(exe);
            RemoveStaleTemps(exe);
            var p = LoadPayload();
            byte[] data, love;
            var built = new MemoryStream();
            string tmp = null;
            try
            {
                data = File.ReadAllBytes(exe);
                using (var z = new FusedZip(data))
                {
                    string game;
                    byte[] gameMain = StubInputs(z, exe, out game);
                    Log.Info("co-op install: game " + game + "; main.lua is a known build (sha256 " + ModInstaller.FileSha256Bytes(gameMain).Substring(0, 12).ToLowerInvariant() + "...)");
                    love = z.ReadHead(z.StubSize);
                    var zo = new ZipOut(built);
                    foreach (var e in z.Entries)
                    {
                        if (e.Name.StartsWith(ModPrefix, StringComparison.Ordinal)) continue;
                        if (e.Name == MainEntry) zo.AddNew(MainEntry, p.StubMain);
                        else zo.AddCopy(e, z);
                    }
                    zo.AddNew(GameMainEntry, gameMain);
                    zo.AddNew(OverlayEntry, p.Overlay);
                    foreach (var kv in p.Mods) zo.AddNew(kv.Key, kv.Value);
                    zo.AddNew(ModVersionEntry, VersionLua(p, gameMain));
                    zo.Finish();
                    tmp = WriteTempOrFail(exe, s => { s.Write(love, 0, love.Length); built.WriteTo(s); });
                    SaveVanillaCopy(exe, z, data);
                }
                Swap(tmp, exe);
                tmp = null;
            }
            catch (Refused ex) { throw new InvalidOperationException(ex.Message + ". Nothing was written."); }
            catch (Exception ex)
            {
                if (!IsReadError(ex)) throw;
                throw new InvalidOperationException("cannot read " + exe + " or a mod file: " + ex.Message + ". Nothing was written.");
            }
            finally
            {
                if (tmp != null) TryDelete(tmp);
            }
            return "Installed co-op (boot stub) in " + Path.GetFileName(exe) + ".";
        }

        // Checks the exe can take a stub install; returns the game's own main.lua bytecode.
        // It is the exe's main.lua on a clean exe, mod/_game_main.lua on a stub install
        // (update), or the vanilla copy's main.lua after an old text-patch install.
        byte[] StubInputs(FusedZip z, string exe)
        {
            string game;
            return StubInputs(z, exe, out game);
        }

        byte[] StubInputs(FusedZip z, string exe, out string game)
        {
            if (z.HasDuplicates || z.Find(MainEntry) == null)
                throw new Refused("the exe's archive has no main.lua or repeats an entry. " + VerifyHint);
            game = DetectGame(z);
            if (game == null) throw new Refused("cannot tell which game this is (main_globals.lua)");
            if (z.Find(SteamEntry) != null && !IsLj(ReadSmall(z, SteamEntry)))
                throw new Refused(SteamEntry + " is not the game's own compiled copy. Verify the game files in Steam, then install again. " + VerifyHint);
            byte[] main = ReadSmall(z, MainEntry);
            if (IsLj(main))
            {
                if (IsKnown(main)) return main;
                throw new Refused("Game updated: its main.lua is not a known build; co-op waits for a matching version");
            }
            if (z.Find(GameMainEntry) != null)
            {
                byte[] saved = ReadSmall(z, GameMainEntry);
                if (IsKnown(saved)) return saved;
                throw new Refused(GameMainEntry + " is not a known build's main.lua. " + VerifyHint);
            }
            byte[] van = VanillaMainLua(exe);
            if (van != null) return van;
            throw new Refused("main.lua is text (left by the old text-patch install) and no vanilla copy holds the original. " + VerifyHint);
        }

        byte[] VanillaMainLua(string exe)
        {
            string van = VanillaPath(exe);
            if (!File.Exists(van)) return null;
            try
            {
                using (var v = new FusedZip(van)) return OriginalMain(v);
            }
            catch (Exception ex)
            {
                if (!IsReadError(ex)) throw;
                return null;
            }
        }

        // <name>.vanilla.exe, once, from an exe that has never been injected. Never overwrites
        // an existing copy. Written from the bytes install read (not the file again), flushed,
        // then moved in.
        static void SaveVanillaCopy(string exe, FusedZip z, byte[] data)
        {
            string van = VanillaPath(exe);
            if (z.HasPrefix(ModPrefix))
            {
                if (!File.Exists(van)) Log.Info("co-op install: no vanilla copy saved: the exe already contains mod/ files");
                return;
            }
            if (File.Exists(van))
            {
                if (new FileInfo(van).Length != new FileInfo(exe).Length)
                    Log.Info("co-op install: WARNING: " + Path.GetFileName(van) + " differs from this clean exe (game updated?); kept the existing copy");
                return;
            }
            string tmp = null;
            try
            {
                tmp = WriteTemp(exe, s => s.Write(data, 0, data.Length));
                File.SetLastWriteTimeUtc(tmp, File.GetLastWriteTimeUtc(exe));
                if (!MoveFileExW(tmp, van, MoveWriteThrough))
                    throw new IOException(new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()).Message);
                tmp = null;
                Log.Info("co-op install: saved vanilla copy " + van);
            }
            catch (IOException ex) { throw new InvalidOperationException("could not save the vanilla copy: " + ex.Message + ". Nothing was written."); }
            catch (UnauthorizedAccessException ex) { throw new InvalidOperationException("could not save the vanilla copy: " + ex.Message + ". Nothing was written."); }
            finally
            {
                if (tmp != null) TryDelete(tmp);
            }
        }

        // ---------- remove ----------

        public string Remove(string exe)
        {
            string problem = TargetProblem(exe, false);
            if (problem != null) throw new InvalidOperationException("refusing to restore over " + exe + ": " + problem);
            if (!File.Exists(exe)) throw new InvalidOperationException("File not found: " + exe);
            exe = Path.GetFullPath(exe);
            RemoveStaleTemps(exe);
            string van = VanillaPath(exe);
            string vanName = Path.GetFileName(van);
            byte[] data, vanBytes = null, exeMain = null;
            bool steamText;
            string state;
            try
            {
                // Read once, as Install does: both phases below see the same bytes (S197-6).
                data = File.ReadAllBytes(exe);
                using (var z = new FusedZip(data))
                {
                    if (!HasMod(z)) return "Not installed: " + Path.GetFileName(exe) + " has no mod files. Nothing to remove.";
                    // S198-2: a rebuild of this would have no main.lua and the game wouldn't boot.
                    if (z.HasDuplicates || z.Find(MainEntry) == null)
                        throw new InvalidOperationException("the exe's archive has no main.lua or repeats an entry. Nothing was changed. " + VerifyHint);
                    if (z.Find(GameMainEntry) != null)
                    {
                        byte[] cand = ReadSmall(z, GameMainEntry);
                        exeMain = IsKnown(cand) ? cand : null;
                    }
                    steamText = z.Find(SteamEntry) != null && !IsLj(ReadSmall(z, SteamEntry));
                    state = VanillaState(exe, z);
                    if (state == "matches")
                    {
                        vanBytes = VerifiedVanillaBytes(exe, z);
                        if (vanBytes == null)
                        {
                            state = "stale";
                            Log.Info("co-op remove: " + vanName + " failed the byte-for-byte check; not using it");
                        }
                    }
                }
            }
            catch (Exception ex)
            {
                if (!IsReadError(ex)) throw;
                throw new InvalidOperationException("cannot read " + exe + ": " + ex.Message + ". Nothing was changed.");
            }

            if (vanBytes != null)
            {
                WriteAndSwap(exe, s => s.Write(vanBytes, 0, vanBytes.Length));
                return "Removed the mod: restored " + vanName + " (exact copy of this game build).";
            }

            byte[] vanMain = null;
            // Only read the copy for what the exe can't supply itself.
            if (state == "stale" && (exeMain == null || steamText)) vanMain = VanillaMainLua(exe);
            string mainNote = "the original main.lua bytecode from the vanilla copy";
            byte[] mainLua = vanMain;
            if (exeMain != null)
            {
                mainNote = "the original main.lua bytecode from " + GameMainEntry;
                mainLua = exeMain;
            }
            if (mainLua == null)
                throw new InvalidOperationException("neither the exe nor a vanilla copy holds the game's original main.lua. Nothing was changed. " + VerifyHint);

            byte[] love;
            var built = new MemoryStream();
            try
            {
                using (var z = new FusedZip(data))
                {
                    // No recorded hash of the compiled Steam module exists yet (as in the
                    // Python), so a replaced one can't be put back. Size checked first (S162-3).
                    if (z.Find(SteamEntry) != null && !IsLj(ReadSmall(z, SteamEntry)))
                        throw new InvalidOperationException("the exe holds a replaced " + SteamEntry + " and no vanilla copy has the recorded original. Nothing was changed. " + VerifyHint);
                    love = z.ReadHead(z.StubSize);
                    var zo = new ZipOut(built);
                    foreach (var e in z.Entries)
                    {
                        if (e.Name.StartsWith(ModPrefix, StringComparison.Ordinal)) continue;
                        if (e.Name == MainEntry) zo.AddNew(MainEntry, mainLua);
                        else if (e.Name == VersionEntry) zo.AddLike(e, VersionBytes(z));
                        else zo.AddCopy(e, z);
                    }
                    zo.Finish();
                }
            }
            catch (Exception ex)
            {
                if (!IsReadError(ex)) throw;
                throw new InvalidOperationException("cannot read " + exe + ": " + ex.Message + ". Nothing was changed. " + VerifyHint);
            }
            WriteAndSwap(exe, s => { s.Write(love, 0, love.Length); built.WriteTo(s); });
            string why = state == "missing" ? "no vanilla copy" : vanName + " is not this game build's original";
            return "Removed the mod: rebuilt " + Path.GetFileName(exe) + " without mod files (" + why + "); main.lua is " + mainNote +
                ". The game runs as vanilla, but the exe is not byte-identical. For an exact copy: " + VerifyHint;
        }

        // Reads the vanilla copy once; returns its bytes if it is exactly this build's original.
        // The bytes returned are the ones checked (S162-1).
        byte[] VerifiedVanillaBytes(string exe, FusedZip exeZip)
        {
            try
            {
                byte[] data = File.ReadAllBytes(VanillaPath(exe));
                using (var v = new FusedZip(data))
                {
                    if (v.HasPrefix(ModPrefix)) return null;
                    if (!Same(v.ReadHead(v.StubSize), exeZip.ReadHead(exeZip.StubSize))) return null;
                    if (!IsTightArchive(data, v) || !SameBuildBytes(v, exeZip)) return null;
                }
                return data;
            }
            catch (Exception ex)
            {
                if (!IsReadError(ex)) throw;
                return null;
            }
        }

        // Every entry of the copy is the exe's entry, byte for byte (CRCs checked on read).
        // main.lua must be a known original, version.lua is compared with the multi-instance
        // patch undone. (The Python also accepts the recorded compiled Steam module against a
        // replaced one; no hash is recorded, so neither accepts it today.)
        bool SameBuildBytes(FusedZip van, FusedZip exeZip)
        {
            var vanNames = new HashSet<string>(StringComparer.Ordinal);
            foreach (var e in van.Entries) vanNames.Add(e.Name);
            var exeNames = new HashSet<string>(StringComparer.Ordinal);
            int exeCount = 0;
            foreach (var e in exeZip.Entries)
            {
                if (e.Name.StartsWith(ModPrefix, StringComparison.Ordinal)) continue;
                exeNames.Add(e.Name);
                exeCount++;
            }
            if (van.HasDuplicates || exeCount != exeNames.Count || !vanNames.SetEquals(exeNames) || OriginalMain(van) == null) return false;
            foreach (var e in van.Entries)
            {
                if (e.Name == MainEntry) continue;
                if (e.Name == VersionEntry)
                {
                    if (!Same(VersionBytes(van), VersionBytes(exeZip))) return false;
                    continue;
                }
                if (!Same(van.Read(e), exeZip.Read(exeZip.Find(e.Name)))) return false;
            }
            return true;
        }

        // The file is exactly stub + local entries + central directory + end record: no gaps,
        // hidden bytes or trailing data the byte check didn't see (inject_mod._is_tight_archive).
        static bool IsTightArchive(byte[] data, FusedZip z)
        {
            var infos = new List<ZipEntryInfo>(z.Entries);
            if (infos.Count == 0) return false;
            infos.Sort((a, b) => a.AbsOffset.CompareTo(b.AbsOffset));
            long pos = infos[0].AbsOffset;
            foreach (var e in infos)
            {
                if (e.AbsOffset != pos || U32(data, pos) != 0x04034b50) return false;
                long nameLen = U16(data, pos + 26), extraLen = U16(data, pos + 28);
                if (nameLen < 0 || extraLen < 0) return false;
                pos += 30 + nameLen + extraLen + e.CompressedSize;
                if ((e.Flags & 0x08) != 0)
                {
                    if (U32(data, pos) == 0x08074b50) pos += 4;
                    pos += 12;
                }
            }
            if (pos != z.CentralStart) return false;
            for (int i = 0; i < infos.Count; i++)
            {
                if (U32(data, pos) != 0x02014b50) return false;
                long n = U16(data, pos + 28), x = U16(data, pos + 30), c = U16(data, pos + 32);
                if (n < 0 || x < 0 || c < 0) return false;
                pos += 46 + n + x + c;
            }
            if (U32(data, pos) == 0x06064b50)
            {
                if (pos + 12 > data.Length) return false;
                ulong size = BitConverter.ToUInt64(data, (int)pos + 4);
                if (size > (ulong)data.Length) return false;
                pos += 12 + (long)size;
                if (U32(data, pos) != 0x07064b50) return false;
                pos += 20;
            }
            if (U32(data, pos) != 0x06054b50 || pos + 22 > data.Length) return false;
            long comment = U16(data, pos + 20);
            return comment >= 0 && pos + 22 + comment == data.Length;
        }

        // -1 past the end, so a bounds miss fails the layout check instead of throwing.
        static long U32(byte[] d, long pos) { return pos < 0 || pos + 4 > d.Length ? -1 : (long)BitConverter.ToUInt32(d, (int)pos); }
        static long U16(byte[] d, long pos) { return pos < 0 || pos + 2 > d.Length ? -1 : BitConverter.ToUInt16(d, (int)pos); }

        // ---------- shared checks (inject_mod.py's helpers) ----------

        static bool HasMod(FusedZip z)
        {
            if (z.HasPrefix(ModPrefix)) return true;
            return z.Find(MainEntry) != null && IndexOf(ReadSmall(z, MainEntry), KrMpMark) >= 0;
        }

        // KR_GAME from main_globals.lua: exactly one of kr1, kr2, kr3 appears in it.
        static string DetectGame(FusedZip z)
        {
            if (z.Find(GlobalsEntry) == null) return null;
            byte[] b = ReadSmall(z, GlobalsEntry);
            var found = new HashSet<string>(StringComparer.Ordinal);
            for (int i = 0; i + 2 < b.Length; i++)
            {
                if (b[i] == (byte)'k' && b[i + 1] == (byte)'r' && b[i + 2] >= (byte)'1' && b[i + 2] <= (byte)'3')
                {
                    found.Add("kr" + (char)b[i + 2]);
                    i += 2;
                }
            }
            if (found.Count != 1) return null;
            foreach (var g in found) return g;
            return null;
        }

        bool IsKnown(byte[] data) { return IsLj(data) && _known.Contains(ModInstaller.FileSha256Bytes(data)); }

        byte[] OriginalMain(FusedZip z)
        {
            if (z.Find(MainEntry) == null) return null;
            byte[] d = ReadSmall(z, MainEntry);
            return IsKnown(d) ? d : null;
        }

        static byte[] VersionBytes(FusedZip z)
        {
            if (z.Find(VersionEntry) == null) return null;
            return ReplaceAll(ReadSmall(z, VersionEntry), VersionDebug, VersionRelease);
        }

        // Compares the vanilla copy with the exe's game build from the zip directories, as
        // --status reports it; remove checks every byte before it trusts the copy.
        string VanillaState(string exe, FusedZip exeZip)
        {
            string van = VanillaPath(exe);
            if (!File.Exists(van)) return "missing";
            try
            {
                using (var v = new FusedZip(van))
                {
                    if (HasMod(v) || OriginalMain(v) == null) return "stale";
                    if (!Same(v.ReadHead(v.StubSize), exeZip.ReadHead(exeZip.StubSize))) return "stale";
                    var ee = BuildEntries(exeZip);
                    var ve = BuildEntries(v);
                    // An old injection replaced the Steam module with text: the copy's can't match.
                    if (ee.ContainsKey(SteamEntry) && !IsLj(ReadSmall(exeZip, SteamEntry)))
                    {
                        ee.Remove(SteamEntry);
                        if (!ve.Remove(SteamEntry)) return "stale";
                    }
                    if (ee.Count != ve.Count) return "stale";
                    foreach (var kv in ee)
                    {
                        KeyValuePair<uint, long> o;
                        if (!ve.TryGetValue(kv.Key, out o) || o.Key != kv.Value.Key || o.Value != kv.Value.Value) return "stale";
                    }
                    if (!Same(VersionBytes(v), VersionBytes(exeZip))) return "stale";
                }
            }
            catch (Exception ex)
            {
                if (!IsReadError(ex)) throw;
                return "stale";
            }
            return "matches";
        }

        static Dictionary<string, KeyValuePair<uint, long>> BuildEntries(FusedZip z)
        {
            var d = new Dictionary<string, KeyValuePair<uint, long>>(StringComparer.Ordinal);
            foreach (var e in z.Entries)
                if (!e.Name.StartsWith(ModPrefix, StringComparison.Ordinal) && e.Name != MainEntry && e.Name != VersionEntry)
                    d[e.Name] = new KeyValuePair<uint, long>(e.Crc, e.Size);
            return d;
        }

        // Why an installed exe differs from what install would write now, or null.
        string OutOfDateReason(FusedZip z, Payload p)
        {
            var names = new HashSet<string>(StringComparer.Ordinal);
            foreach (var e in z.Entries) names.Add(e.Name);
            if (!names.Contains(GameMainEntry)) return "installed by the old text-patch mode";
            var packed = new HashSet<string>(StringComparer.Ordinal);
            foreach (var n in names)
                if (n.StartsWith(ModPrefix, StringComparison.Ordinal) && n != GameMainEntry && n != OverlayEntry && n != ModVersionEntry) packed.Add(n);
            var wanted = new HashSet<string>(StringComparer.Ordinal);
            foreach (var kv in p.Mods) wanted.Add(kv.Key);
            if (!packed.SetEquals(wanted) || !names.Contains(OverlayEntry) || !names.Contains(ModVersionEntry)) return "mod file list differs";
            foreach (var kv in p.Mods)
            {
                var e = z.Find(kv.Key);
                // Size first, so a huge claimed entry is never inflated (S162-3).
                if (e.Size != kv.Value.Length || !Same(z.Read(e), kv.Value)) return kv.Key + " differs";
            }
            if (!Same(ReadSmall(z, OverlayEntry), p.Overlay)) return OverlayEntry + " differs";
            if (!Same(ReadSmall(z, MainEntry), p.StubMain)) return "main.lua stub differs";
            byte[] gameMain = ReadSmall(z, GameMainEntry);
            if (!IsKnown(gameMain)) return GameMainEntry + " is not a known game build";
            if (!Same(ReadSmall(z, ModVersionEntry), VersionLua(p, gameMain))) return ModVersionEntry + " differs";
            return null;
        }

        // ---------- test builds (TASK-434) ----------

        const string DevVersion = "dev";                       // inject_mod.DEV_VERSION
        const int MaxTestBuildEntries = 4096;
        const long MaxTestBuildBytes = 64L * 1024 * 1024;      // all mod/ entries together, Size + CompressedSize
        static readonly byte[] GameMainName = Encoding.ASCII.GetBytes(GameMainEntry);
        static readonly Regex VersionLuaRx = new Regex("^return \\{v = \"([0-9A-Za-z.-]{1,16})\", b = \"([0-9a-f]{12})\", g = \"([0-9a-f]{12})\"\\}\n\\z");

        // The v of a whole mod build this launcher didn't pack (a dev or newer build), or null.
        // ModInstaller asks only when Status says out_of_date. Whole means:
        //   - no repeated entry; main.lua is text that names mod/_game_main.lua (the boot stub);
        //   - mod/_game_main.lua is a known game build; mod/boot/overlay.lua, mod/init.lua and
        //     mod/version.lua are there; every other mod/ entry is a .lua (or a mod/assets/*.png
        //     with the PNG signature) of at most
        //     MaxPayloadFile bytes (at most MaxTestBuildEntries entries, MaxTestBuildBytes in all,
        //     counting each entry's size and compressed size);
        //   - mod/version.lua is exactly VersionLuaBytes(v, b, g) with g = GameId of that
        //     main.lua and b = BuildId over the packed stub, overlay and mod files, so nothing
        //     was changed after the build was packed;
        //   - v is the injector's "dev", or an X.Y.Z newer than this launcher's.
        // An older release, a same-version rebuild, a damaged or edited build stay out of date.
        public string TestBuild(string exe)
        {
            if (Unavailable != null || TargetProblem(exe, false) != null) return null;
            try
            {
                using (var z = new FusedZip(Path.GetFullPath(exe))) return TestBuildVersion(z);
            }
            catch (Exception ex)
            {
                if (!IsReadError(ex)) throw;
                return null;
            }
        }

        string TestBuildVersion(FusedZip z)
        {
            if (z.HasDuplicates || z.Find(MainEntry) == null || z.Find(GameMainEntry) == null || z.Find(OverlayEntry) == null
                || z.Find(ModInitPin) == null || z.Find(ModVersionEntry) == null) return null;
            byte[] stub = ReadSmall(z, MainEntry);
            if (IsLj(stub) || IndexOf(stub, GameMainName) < 0) return null;
            byte[] gameMain = ReadSmall(z, GameMainEntry);
            if (!IsKnown(gameMain)) return null;
            var pins = new List<KeyValuePair<string, byte[]>>();
            int count = 0;
            long total = 0;
            foreach (var e in z.Entries)
            {
                if (!e.Name.StartsWith(ModPrefix, StringComparison.Ordinal) || e.Name == GameMainEntry || e.Name == ModVersionEntry) continue;
                bool png = IsAssetPng(e.Name);
                if (++count > MaxTestBuildEntries || (!png && !e.Name.EndsWith(".lua", StringComparison.Ordinal))) return null;
                // Sizes first, so a huge claimed entry is never inflated (S162-3). The total counts
                // both sizes, so entries sharing one compressed region can't multiply reads (S434-1).
                if (e.Size > MaxPayloadFile || e.CompressedSize > MaxPayloadFile || (total += e.Size + e.CompressedSize) > MaxTestBuildBytes) return null;
                byte[] data = z.Read(e);
                if (png && !HasPngMagic(data)) return null;
                pins.Add(new KeyValuePair<string, byte[]>(e.Name == OverlayEntry ? StubOverlayPin : e.Name, data));
            }
            pins.Add(new KeyValuePair<string, byte[]>(StubMainPin, stub));
            byte[] ver = ReadSmall(z, ModVersionEntry);
            foreach (byte c in ver) if (c > 0x7E) return null;
            var m = VersionLuaRx.Match(Encoding.ASCII.GetString(ver));
            if (!m.Success) return null;
            string v = m.Groups[1].Value;
            if (m.Groups[3].Value != GameId(gameMain) || m.Groups[2].Value != BuildId(pins)) return null;
            if (v == DevVersion) return v;
            int[] have = SemVer.Parse(v), mine = SemVer.Parse(_version);
            return have != null && mine != null && SemVer.Compare(have, mine) > 0 ? v : null;
        }

        // ---------- mod/version.lua (TASK-258; inject_mod.build_id / version_lua_bytes) ----------

        // The entry install writes: b over exactly the packed payload bytes (the stub, the
        // overlay and every mod file), g from the game's own main.lua.
        byte[] VersionLua(Payload p, byte[] gameMain)
        {
            var pins = new List<KeyValuePair<string, byte[]>>(p.Mods);
            pins.Add(new KeyValuePair<string, byte[]>(StubMainPin, p.StubMain));
            pins.Add(new KeyValuePair<string, byte[]>(StubOverlayPin, p.Overlay));
            return VersionLuaBytes(_version, BuildId(pins), GameId(gameMain));
        }

        // b: the first 12 lowercase hex of SHA-256 over, for each pin sorted by path
        // (StringComparer.Ordinal: the same order as Python's sort by UTF-8 bytes for any path
        // without characters above U+FFFF; the mod's are ASCII): the path, LF, the file's
        // lowercase hex SHA-256, LF. mod/version.lua is left out.
        // FileSha256Bytes is uppercase, so every hash is lowercased (WARDEN-102).
        public static string BuildId(IEnumerable<KeyValuePair<string, byte[]>> pins)
        {
            var sorted = new SortedDictionary<string, byte[]>(StringComparer.Ordinal);
            foreach (var kv in pins)
                if (kv.Key != ModVersionEntry) sorted.Add(kv.Key, kv.Value);   // a repeated path throws
            var t = new StringBuilder();
            foreach (var kv in sorted)
                t.Append(kv.Key).Append('\n').Append(ModInstaller.FileSha256Bytes(kv.Value).ToLowerInvariant()).Append('\n');
            return Hex12(Encoding.UTF8.GetBytes(t.ToString()));
        }

        // The same b from the pinned hashes alone (BuildInfo.PayloadPins: path, SHA-256, ...),
        // with the pins VersionLua uses: everything but the three entries install writes itself.
        // For the launcher's rally_b presence key (TASK-313 R3). null for a build without pins.
        public static string PinnedBuildId(string[] pins)
        {
            if (pins == null || pins.Length == 0 || pins.Length % 2 != 0) return null;
            var sorted = new SortedDictionary<string, string>(StringComparer.Ordinal);
            for (int i = 0; i + 1 < pins.Length; i += 2)
            {
                string rel = pins[i];
                if (rel == GameMainEntry || rel == OverlayEntry || rel == ModVersionEntry) continue;
                if (!Regex.IsMatch(pins[i + 1] ?? "", "^[0-9A-Fa-f]{64}$")) return null;
                sorted.Add(rel, pins[i + 1].ToLowerInvariant());
            }
            var t = new StringBuilder();
            foreach (var kv in sorted) t.Append(kv.Key).Append('\n').Append(kv.Value).Append('\n');
            return Hex12(Encoding.UTF8.GetBytes(t.ToString()));
        }

        // g: the first 12 lowercase hex of the game's own main.lua bytecode's SHA-256.
        public static string GameId(byte[] gameMain) { return Hex12(gameMain); }

        static string Hex12(byte[] b) { return ModInstaller.FileSha256Bytes(b).Substring(0, BuildHashHex).ToLowerInvariant(); }

        // UTF-8, no BOM, one line and a final LF: return {v = "<v>", b = "<b>", g = "<g>"}
        public static byte[] VersionLuaBytes(string v, string b, string g)
        {
            if (v == null || !VersionRx.IsMatch(v)) throw new ArgumentException("version " + v + " is not 1-16 of [0-9A-Za-z.-]");
            if (b == null || !HashRx.IsMatch(b)) throw new ArgumentException("b " + b + " is not 12 lowercase hex");
            if (g == null || !HashRx.IsMatch(g)) throw new ArgumentException("g " + g + " is not 12 lowercase hex");
            return new UTF8Encoding(false).GetBytes("return {v = \"" + v + "\", b = \"" + b + "\", g = \"" + g + "\"}\n");
        }

        // An entry that must be small: its size is checked before it is inflated.
        static byte[] ReadSmall(FusedZip z, string name)
        {
            var e = z.Find(name);
            if (e == null) throw new InvalidDataException("no " + name + " in the archive");
            // Both sizes: a STORED entry is copied by its compressed size (S197-7).
            if (e.Size > MaxSmallEntry || e.CompressedSize > MaxSmallEntry)
                throw new InvalidDataException(name + " is " + Math.Max(e.Size, e.CompressedSize) + " bytes, over the " + MaxSmallEntry + "-byte limit");
            return z.Read(e);
        }

        // ---------- the target and the files next to it ----------

        public static string VanillaPath(string exe)
        {
            return Path.Combine(Path.GetDirectoryName(exe), Path.GetFileNameWithoutExtension(exe) + ".vanilla.exe");
        }

        static bool IsProtected(string name)
        {
            foreach (var s in ProtectedSuffixes)
                if (name.EndsWith(s, StringComparison.OrdinalIgnoreCase)) return true;
            return false;
        }

        // Why exe must not be used as the game exe, or null (inject_mod.target_problem, S162-4).
        // A missing exe is left for the caller to report.
        public static string TargetProblem(string exe, bool writing)
        {
            string name = Path.GetFileName(exe) ?? "";
            if (name.IndexOf(':') >= 0 || name != name.TrimEnd('.', ' '))
                return "the name ends in a dot or space or names a stream; give the exe's real name";
            if (IsProtected(name)) return "it is a vanilla copy or backup";
            try
            {
                if (!File.Exists(exe)) return null;
                if ((File.GetAttributes(exe) & FileAttributes.ReparsePoint) != 0) return "it is a link; give the game's own exe";
                var me = Identity(exe);
                string van = VanillaPath(exe);
                if (File.Exists(van))
                {
                    var v = Identity(van);
                    if (v.VolumeSerial == me.VolumeSerial && v.IndexHigh == me.IndexHigh && v.IndexLow == me.IndexLow)
                        return "it is the same file as its vanilla copy";
                }
                if (writing && me.Links > 1) return "it is a hard link to another file; give the game's own exe";
            }
            catch (IOException) { return null; }
            catch (UnauthorizedAccessException) { return null; }
            return null;
        }

        // Temp files a killed install or remove left next to the exe: only regular files whose
        // names are exactly what WriteTemp (or the Python's replace_exe) creates.
        static void RemoveStaleTemps(string exe)
        {
            var rx = new Regex("^" + Regex.Escape(Path.GetFileNameWithoutExtension(exe) + ".") + "[a-z0-9_]{" + TempRandomLen + "}" + Regex.Escape(TempSuffix) + "$", RegexOptions.CultureInvariant);
            string[] files;
            try { files = Directory.GetFiles(Path.GetDirectoryName(exe)); }
            catch (IOException) { return; }
            catch (UnauthorizedAccessException) { return; }
            foreach (var f in files)
            {
                if (!rx.IsMatch(Path.GetFileName(f))) continue;
                try
                {
                    if ((File.GetAttributes(f) & FileAttributes.ReparsePoint) != 0) continue;
                    File.Delete(f);
                    Log.Info("co-op: deleted a temp file left by an interrupted run: " + Path.GetFileName(f));
                }
                catch (IOException ex) { Log.Info("co-op: could not delete " + Path.GetFileName(f) + ": " + ex.Message); }
                catch (UnauthorizedAccessException ex) { Log.Info("co-op: could not delete " + Path.GetFileName(f) + ": " + ex.Message); }
            }
        }

        // A new temp file next to exe, written, flushed to disk (S198-1) and closed.
        static string WriteTemp(string exe, Action<Stream> write)
        {
            string dir = Path.GetDirectoryName(exe), stem = Path.GetFileNameWithoutExtension(exe);
            for (int attempt = 0; attempt < 100; attempt++)
            {
                string tmp = Path.Combine(dir, stem + "." + RandomPart() + TempSuffix);
                if (File.Exists(tmp)) continue;
                FileStream fs = new FileStream(tmp, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                try
                {
                    using (fs)
                    {
                        write(fs);
                        fs.Flush(true);
                    }
                    return tmp;
                }
                catch
                {
                    TryDelete(tmp);
                    throw;
                }
            }
            throw new IOException("could not pick a temp file name");
        }

        // Writes the new exe beside the old one and swaps it in. A killed run leaves the old
        // exe and a temp file the next run deletes; a hard link to the exe is never written
        // through; the temp file is deleted on any failure (a running game locks its exe).
        static void WriteAndSwap(string exe, Action<Stream> write)
        {
            string tmp = null;
            try
            {
                tmp = WriteTemp(exe, write);
                Swap(tmp, exe);
                tmp = null;
            }
            catch (IOException ex) { throw WriteFailed(exe, ex); }
            catch (UnauthorizedAccessException ex) { throw WriteFailed(exe, ex); }
            finally
            {
                if (tmp != null) TryDelete(tmp);
            }
        }

        static string WriteTempOrFail(string exe, Action<Stream> write)
        {
            try { return WriteTemp(exe, write); }
            catch (IOException ex) { throw WriteFailed(exe, ex); }
            catch (UnauthorizedAccessException ex) { throw WriteFailed(exe, ex); }
        }

        static Exception WriteFailed(string exe, Exception ex)
        {
            return new InvalidOperationException("could not write " + exe + " (" + ex.Message + "). Is the game running? Nothing was changed.");
        }

        // os.replace, with the rename itself written through.
        static void Swap(string tmp, string exe)
        {
            if (!MoveFileExW(tmp, exe, MoveReplaceExisting | MoveWriteThrough))
            {
                var ex = new IOException(new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()).Message);
                throw WriteFailed(exe, ex);
            }
        }

        static string RandomPart()
        {
            var b = new byte[TempRandomLen];
            using (var rng = new RNGCryptoServiceProvider()) rng.GetBytes(b);
            var sb = new StringBuilder();
            foreach (var x in b) sb.Append(TempChars[x % TempChars.Length]);
            return sb.ToString();
        }

        static void TryDelete(string path)
        {
            try { if (File.Exists(path)) File.Delete(path); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }

        [StructLayout(LayoutKind.Sequential)]
        struct FileIdentity
        {
            public uint Attributes, CreatedLow, CreatedHigh, AccessedLow, AccessedHigh, WrittenLow, WrittenHigh;
            public uint VolumeSerial, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }

        [DllImport("kernel32", SetLastError = true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle h, out FileIdentity info);
        [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern bool MoveFileExW(string from, string to, uint flags);
        const uint MoveReplaceExisting = 0x1;
        const uint MoveWriteThrough = 0x8;

        static FileIdentity Identity(string path)
        {
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                FileIdentity info;
                if (!GetFileInformationByHandle(fs.SafeFileHandle, out info))
                    throw new IOException("could not read the file's identity (" + Marshal.GetLastWin32Error() + ")");
                return info;
            }
        }

        // ---------- bytes ----------

        // What zipfile raises on a damaged or hostile archive, in .NET terms.
        static bool IsReadError(Exception ex)
        {
            return ex is IOException || ex is InvalidDataException || ex is UnauthorizedAccessException ||
                ex is ArgumentException || ex is NotSupportedException || ex is OverflowException;
        }

        static bool IsLj(byte[] d) { return d != null && d.Length >= 3 && d[0] == LjMagic[0] && d[1] == LjMagic[1] && d[2] == LjMagic[2]; }

        static bool Same(byte[] a, byte[] b)
        {
            if (a == null || b == null) return a == b;
            if (a.Length != b.Length) return false;
            for (int i = 0; i < a.Length; i++) if (a[i] != b[i]) return false;
            return true;
        }

        static int IndexOf(byte[] hay, byte[] needle)
        {
            for (int i = 0; i + needle.Length <= hay.Length; i++)
            {
                int k = 0;
                while (k < needle.Length && hay[i + k] == needle[k]) k++;
                if (k == needle.Length) return i;
            }
            return -1;
        }

        // bytes.replace: every non-overlapping match, left to right.
        static byte[] ReplaceAll(byte[] data, byte[] from, byte[] to)
        {
            var o = new MemoryStream(data.Length);
            int i = 0;
            while (i < data.Length)
            {
                int k = 0;
                while (k < from.Length && i + k < data.Length && data[i + k] == from[k]) k++;
                if (k == from.Length) { o.Write(to, 0, to.Length); i += from.Length; }
                else { o.WriteByte(data[i]); i++; }
            }
            return o.ToArray();
        }

        static byte[] Cat(byte[] a, byte[] b)
        {
            var r = new byte[a.Length + b.Length];
            Buffer.BlockCopy(a, 0, r, 0, a.Length);
            Buffer.BlockCopy(b, 0, r, a.Length, b.Length);
            return r;
        }

        sealed class Refused : Exception
        {
            public Refused(string message) : base(message) { }
        }
    }

    // Writes a zip the way Python's zipfile writes one into a fresh buffer: entries from
    // offset 0 (the Love exe goes in front, so offsets are relative to the zip, as the
    // injector writes them), no extra fields, a central directory and an end record.
    internal sealed class ZipOut
    {
        readonly Stream _s;
        readonly MemoryStream _cd = new MemoryStream();
        int _count;
        const uint ExternalAttrNew = 0x180u << 16;   // zipfile.writestr(name): 0o600 << 16
        const int VersionNeeded = 20;
        const int FlagUtf8 = 0x800;

        public ZipOut(Stream s) { _s = s; }

        // zipfile.writestr(name, data) with ZIP_DEFLATED: a new entry, deflated, dated now.
        public void AddNew(string name, byte[] data)
        {
            var now = DateTime.Now;
            Add(name, 8, DosTime(now), DosDate(now), ExternalAttrNew, Crc32.Compute(data), data.Length, Deflate(data));
        }

        // zipfile.writestr(item, data): e's name, method, date and attributes, new content.
        public void AddLike(ZipEntryInfo e, byte[] data)
        {
            byte[] stored;
            if (e.Method == 8) stored = Deflate(data);
            else if (e.Method == 0) stored = data;
            else throw new InvalidDataException("unsupported compression in " + e.Name);
            Add(e.Name, e.Method, e.DosTime, e.DosDate, e.ExternalAttr, Crc32.Compute(data), data.Length, stored);
        }

        // An entry copied as it is stored, after its CRC was checked by reading it.
        public void AddCopy(ZipEntryInfo e, FusedZip from)
        {
            byte[] raw;
            byte[] data = from.Read(e, out raw);
            Add(e.Name, e.Method, e.DosTime, e.DosDate, e.ExternalAttr, e.Crc, data.LongLength, raw);
        }

        void Add(string name, int method, int time, int date, uint attr, uint crc, long size, byte[] stored)
        {
            bool ascii = true;
            foreach (char c in name) if (c > 0x7f) ascii = false;
            byte[] nameBytes = ascii ? Encoding.ASCII.GetBytes(name) : Encoding.UTF8.GetBytes(name);
            int flags = ascii ? 0 : FlagUtf8;
            long offset = _s.Position;
            if (offset > uint.MaxValue || size > uint.MaxValue || stored.LongLength > uint.MaxValue || nameBytes.Length > ushort.MaxValue || _count >= ushort.MaxValue)
                throw new InvalidDataException("the game file is too large for this installer (it doesn't write zip64)");
            var lh = new BinaryWriter(_s);
            lh.Write(0x04034b50u);
            lh.Write((ushort)VersionNeeded);
            lh.Write((ushort)flags);
            lh.Write((ushort)method);
            lh.Write((ushort)time);
            lh.Write((ushort)date);
            lh.Write(crc);
            lh.Write((uint)stored.LongLength);
            lh.Write((uint)size);
            lh.Write((ushort)nameBytes.Length);
            lh.Write((ushort)0);
            lh.Write(nameBytes);
            lh.Write(stored);
            lh.Flush();
            var c2 = new BinaryWriter(_cd);
            c2.Write(0x02014b50u);
            c2.Write((ushort)VersionNeeded);   // made by: MS-DOS, 2.0 (zipfile on Windows)
            c2.Write((ushort)VersionNeeded);
            c2.Write((ushort)flags);
            c2.Write((ushort)method);
            c2.Write((ushort)time);
            c2.Write((ushort)date);
            c2.Write(crc);
            c2.Write((uint)stored.LongLength);
            c2.Write((uint)size);
            c2.Write((ushort)nameBytes.Length);
            c2.Write((ushort)0);   // extra
            c2.Write((ushort)0);   // comment
            c2.Write((ushort)0);   // disk
            c2.Write((ushort)0);   // internal attributes
            c2.Write(attr);
            c2.Write((uint)offset);
            c2.Write(nameBytes);
            c2.Flush();
            _count++;
        }

        public void Finish()
        {
            long cdStart = _s.Position;
            if (cdStart + _cd.Length > uint.MaxValue) throw new InvalidDataException("the game file is too large for this installer (it doesn't write zip64)");
            _cd.WriteTo(_s);
            var w = new BinaryWriter(_s);
            w.Write(0x06054b50u);
            w.Write((ushort)0);
            w.Write((ushort)0);
            w.Write((ushort)_count);
            w.Write((ushort)_count);
            w.Write((uint)_cd.Length);
            w.Write((uint)cdStart);
            w.Write((ushort)0);
            w.Flush();
        }

        static byte[] Deflate(byte[] data)
        {
            var ms = new MemoryStream();
            using (var ds = new DeflateStream(ms, CompressionLevel.Optimal, true)) ds.Write(data, 0, data.Length);
            return ms.ToArray();
        }

        static int DosTime(DateTime t) { return (t.Hour << 11) | (t.Minute << 5) | (t.Second / 2); }
        static int DosDate(DateTime t) { return ((t.Year - 1980) << 9) | (t.Month << 5) | t.Day; }
    }
}
