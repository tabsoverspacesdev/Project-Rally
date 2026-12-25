// TASK-648 (board 71, SPEC 2; security S646c-2 and reader checklist 15): the launcher home's world
// picture. After this start's world check passed ("ok" or "built"), the bytes of
// world\current\launcher_background.png are read once through one handle, checked (size by the
// format's formula, SHA-256 from world.json, the PNG walk with 2560 x 1440 in its header) and copied
// to one constant path in the art cache, art\world\launcher_background.png, so the existing art
// host (DenyCors) serves it: no new host, CSP unchanged. Made from game art: never committed, never
// shipped. Every name here is a constant; nothing read from a file is ever used in a path.
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace CoopLauncher
{
    internal static class WorldHome
    {
        public const string Folder = "world";                          // under AppInfo.ArtDir
        public const string Name = "launcher_background.png";
        const string TmpName = "launcher_background.tmp";
        // The page's URL path under the art host, and the part of the build key in ?k=.
        public const string UrlPath = Folder + "/" + Name;
        public const int KeyChars = 16;

        // For tests: runs between the check of the source and the write of the copy.
        internal static Action TestBeforeWrite { get; set; }
        // For tests (S648-2): runs with the temp written, just before it is renamed over the copy.
        internal static Action TestBeforeSwap { get; set; }

        // TASK-671 (S648-1, review note 1): another launcher holding the cache lock between this
        // start's check and the copy gives "busy"; the copy is tried again every BusyDelayMs, at
        // most BusyTries times in all (9 waits of 1 s), then Home keeps board 41 for this session.
        public const int BusyTries = 10, BusyDelayMs = 1000;

        // Publish, again on "busy" only: the key, or null after any other refusal or the last try.
        public static string PublishRetry(string worldRoot, string artDir, string verifiedKey, int tries, int delayMs)
        {
            for (int i = 1; ; i++)
            {
                string why;
                string k = Publish(worldRoot, artDir, verifiedKey, out why);
                if (k != null || why != "busy" || i >= tries) return k;
                System.Threading.Thread.Sleep(delayMs);
            }
        }

        // The world key (64 hex) of the build whose background the art cache now holds, or null
        // (a fixed reason logged, and in why) when it can't: then Home keeps board 41's background.
        // verifiedKey: what this start's WorldCache.Ensure verified, WorldCache.Verified(key, background
        // sha256); a world.json with any other key (swapped since the check) is refused (S648-1),
        // and so is the same key with another background hash (S671-1).
        public static string Publish(string worldRoot, string artDir, string verifiedKey, out string why)
        {
            why = null;
            try
            {
                // TASK-668 S646c-3: the builder's own lock (WorldCache.TakeLock, the file
                // world\build.lock). No world folder: nothing to copy, and none is made.
                if (!Directory.Exists(worldRoot)) return Refuse(why = "no cache");
                IDisposable held = WorldCache.TakeLock(worldRoot);
                if (held == null) return Refuse(why = "busy");
                using (held) return PublishLocked(worldRoot, artDir, verifiedKey);
            }
            catch (WorldFail f) { return Refuse(why = f.Reason); }
            catch (Exception ex) { return Refuse(why = ex.GetType().Name); }
        }

        static string Refuse(string why)
        {
            Log.Info("world: home background not served (" + why + ")");
            return null;
        }

        // TASK-668 S648-3 (the manager's call, TASK-671 step 2): a scan found fewer than all three
        // games, so the launcher removes its own Home copy (and a leftover temp of it) from
        // art\world, by handle, under the cache lock. Only those two fixed names; the folder, any
        // other file in it and everything else stay. True: neither name is left (or there was no
        // folder; none is made). False: refused or busy (a fixed reason logged, and in why).
        // S646c-3: the lock is WorldCache.TakeLock, as Publish. No world folder: no builder holds
        // its lock, and none is made (a PC that never had all three games gets no world\).
        // "busy" (S648 review note 5, the call made here): no retry, the copy stays for this start.
        // The holder is a builder that found all three games (its Home shows this copy), or
        // another launcher doing this same removal; else the next start with fewer games does it.
        public static bool Withdraw(string worldRoot, string artDir, out string why)
        {
            why = null;
            try
            {
                if (!Directory.Exists(worldRoot)) return WithdrawLocked(artDir);
                IDisposable held = WorldCache.TakeLock(worldRoot);
                if (held == null) return NotWithdrawn(why = "busy");
                using (held) return WithdrawLocked(artDir);
            }
            catch (WorldFail f) { return NotWithdrawn(why = f.Reason); }
            catch (Exception ex) { return NotWithdrawn(why = ex.GetType().Name); }
        }

        static bool NotWithdrawn(string why)
        {
            Log.Info("world: home background not removed (" + why + ")");
            return false;
        }

        // True: neither name is left (one removed is logged).
        static bool WithdrawLocked(string artDir)
        {
            if (WithdrawNames(artDir, new[] { TmpName, Name })) Log.Info("world: home background removed (not all games)");
            return true;
        }

        // True when a name was removed.
        static bool WithdrawNames(string artDir, string[] names)
        {
            string dir = Path.Combine(artDir, Folder);
            if (!Directory.Exists(dir) && !File.Exists(dir)) return false;
            bool gone = false;
            using (PinDir(dir))
                foreach (string n in names)
                {
                    FileInfoByHandle fi;
                    using (SafeFileHandle h = OpenIn(dir, n, DELETE | FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES, 0, OPEN_EXISTING, out fi))
                    {
                        if (h == null) continue;
                        ClearReadOnly(h, fi.Attributes);   // our own copy, as Publish replaces it
                        DeleteBy(h);
                        gone = true;
                    }
                }
            return gone;
        }

        // ---------- TASK-701: the home map's two pictures (world\home, WorldCache.EnsureHome) ----------
        public const string OverviewName = WorldCache.OverviewFile, FullName = WorldCache.FullFile;
        const string OverviewTmp = "world_overview.tmp", FullTmp = "world_full.tmp";
        static readonly string[] HomeNames = { OverviewTmp, OverviewName, FullTmp, FullName };

        // PublishHome, again on "busy" only, as PublishRetry.
        public static HomeMap PublishHomeRetry(string worldRoot, string artDir, string homeVerified, int tries, int delayMs)
        {
            for (int i = 1; ; i++)
            {
                string why;
                HomeMap m = PublishHome(worldRoot, artDir, homeVerified, out why);
                if (m != null || why != "busy" || i >= tries) return m;
                System.Threading.Thread.Sleep(delayMs);
            }
        }

        // As Publish, for world\home: under the builder lock, home.json read through one handle,
        // its key and both pictures' hashes the ones this start's EnsureHome verified (homeVerified
        // = WorldCache.Verified(home key, WorldCache.HomeFilesSha(overview, full))), each picture read
        // through one handle (size by the formula, SHA-256, the PNG walk with its header's size),
        // then copied by handle to art\world\world_overview.png and world_full.png. Null: refused.
        public static HomeMap PublishHome(string worldRoot, string artDir, string homeVerified, out string why)
        {
            why = null;
            try
            {
                if (!Directory.Exists(worldRoot)) return RefuseHome(why = "no cache");
                IDisposable held = WorldCache.TakeLock(worldRoot);
                if (held == null) return RefuseHome(why = "busy");
                using (held) return PublishHomeLocked(worldRoot, artDir, homeVerified);
            }
            catch (WorldFail f) { return RefuseHome(why = f.Reason); }
            catch (Exception ex) { return RefuseHome(why = ex.GetType().Name); }
        }

        static HomeMap RefuseHome(string why)
        {
            Log.Info("world: home map not served (" + why + ")");
            return null;
        }

        static HomeMap PublishHomeLocked(string worldRoot, string artDir, string homeVerified)
        {
            string home = Path.Combine(worldRoot, WorldCache.HomeDir);
            foreach (var p in new[] { Path.GetDirectoryName(worldRoot), worldRoot, home, artDir })
                if (p != null && IsLink(p)) throw new WorldFail("link in cache path");
            WorldCache.HomeIx ix = WorldCache.ReadHome(ReadOne(Path.Combine(home, WorldCache.HomeIndex), -1, WorldJson.MaxBytes));
            string vKey, vSha;
            if (!WorldCache.SplitVerified(homeVerified, out vKey, out vSha) || ix.Key != vKey) throw new WorldFail("keys changed");
            if (WorldCache.HomeFilesSha(ix.Overview.Sha256, ix.Full.Sha256) != vSha) throw new WorldFail("background changed");
            var files = new[] { new KeyValuePair<string, WorldTile>(WorldCache.OverviewFile, ix.Overview), new KeyValuePair<string, WorldTile>(WorldCache.FullFile, ix.Full) };
            var bytes = new byte[2][];
            for (int i = 0; i < 2; i++)
            {
                WorldTile t = files[i].Value;
                bytes[i] = ReadOne(Path.Combine(home, files[i].Key), t.Bytes, t.Bytes);
                if (Sha(bytes[i]) != t.Sha256) throw new WorldFail("tile hash");
                if (!WorldPng.Valid(bytes[i], t.W, t.H)) throw new WorldFail("not a png");
            }
            string dir = Path.Combine(artDir, Folder);
            if (IsLink(dir)) throw new WorldFail("link in cache path");
            Directory.CreateDirectory(dir);
            using (SafeFileHandle d = PinDir(dir))
            {
                CopyIn(d, dir, OverviewName, OverviewTmp, bytes[0], ix.Overview.Sha256);
                CopyIn(d, dir, FullName, FullTmp, bytes[1], ix.Full.Sha256);
            }
            return new HomeMap { Key = ix.Key, Owned = ix.Owned.ToArray() };
        }

        // As Withdraw, for the home map's two pictures (and their temps): no game on this PC.
        public static bool WithdrawHome(string worldRoot, string artDir, out string why)
        {
            why = null;
            try
            {
                if (!Directory.Exists(worldRoot)) return WithdrawHomeLocked(artDir);
                IDisposable held = WorldCache.TakeLock(worldRoot);
                if (held == null) return NotWithdrawnHome(why = "busy");
                using (held) return WithdrawHomeLocked(artDir);
            }
            catch (WorldFail f) { return NotWithdrawnHome(why = f.Reason); }
            catch (Exception ex) { return NotWithdrawnHome(why = ex.GetType().Name); }
        }

        static bool NotWithdrawnHome(string why)
        {
            Log.Info("world: home map not removed (" + why + ")");
            return false;
        }

        static bool WithdrawHomeLocked(string artDir)
        {
            if (WithdrawNames(artDir, HomeNames)) Log.Info("world: home map removed");
            return true;
        }

        // The art host's URL of one home picture (OverviewName or FullName) for a home key.
        public static string HomeUrl(string artHost, string name, string homeKey)
        {
            if (name != OverviewName && name != FullName) return null;
            return "https://" + artHost + "/" + Folder + "/" + name + "?k=" + homeKey.Substring(0, KeyChars);
        }

        static string PublishLocked(string worldRoot, string artDir, string verifiedKey)
        {
            string current = Path.Combine(worldRoot, "current");
            foreach (var p in new[] { Path.GetDirectoryName(worldRoot), worldRoot, current, artDir })
                if (p != null && IsLink(p)) throw new WorldFail("link in cache path");
            WorldCache.Index ix = WorldCache.ReadIndex(ReadOne(Path.Combine(current, "world.json"), -1, WorldJson.MaxBytes));
            // TASK-671 S671-1: the key AND the background hash the check verified
            string vKey, vSha;
            if (!WorldCache.SplitVerified(verifiedKey, out vKey, out vSha) || ix.WorldKey != vKey) throw new WorldFail("keys changed");
            if (ix.Background == null || ix.Background.Sha256 != vSha) throw new WorldFail("background changed");
            WorldTile bg = ix.Background;
            if (bg == null || bg.W != WorldRecipe.BgW || bg.H != WorldRecipe.BgH) throw new WorldFail("tile size");
            byte[] bytes = ReadOne(Path.Combine(current, WorldCache.BgFile), bg.Bytes, bg.Bytes);
            if (Sha(bytes) != bg.Sha256) throw new WorldFail("tile hash");
            if (!WorldPng.Valid(bytes, WorldRecipe.BgW, WorldRecipe.BgH)) throw new WorldFail("not a png");

            string dir = Path.Combine(artDir, Folder);
            if (IsLink(dir)) throw new WorldFail("link in cache path");
            Directory.CreateDirectory(dir);
            // TASK-668 S648-2: one handle on art\world for the whole step (it can't be renamed or
            // swapped for a link meanwhile), and every act on the two fixed names is through that
            // name's own checked handle: never check by path, then act by path.
            using (SafeFileHandle d = PinDir(dir))
                CopyIn(d, dir, Name, TmpName, bytes, bg.Sha256);
            return ix.WorldKey;
        }

        // TASK-710 (WorldClouds): the same handle steps for art\world\clouds.
        internal static bool IsLinkPath(string path) { return IsLink(path); }
        internal static SafeFileHandle PinFolder(string dir) { return PinDir(dir); }
        internal static void CopyInto(SafeFileHandle d, string dir, string name, string tmpName, byte[] bytes, string sha) { CopyIn(d, dir, name, tmpName, bytes, sha); }
        internal static byte[] ReadOneFile(string path, long exact, long max) { return ReadOne(path, exact, max); }
        // True when a name was removed (each by its own checked handle, in the folder dir).
        internal static bool RemoveNames(string dir, string[] names)
        {
            bool gone = false;
            foreach (string n in names)
            {
                FileInfoByHandle fi;
                using (SafeFileHandle h = OpenIn(dir, n, DELETE | FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES, 0, OPEN_EXISTING, out fi))
                {
                    if (h == null) continue;
                    ClearReadOnly(h, fi.Attributes);
                    DeleteBy(h);
                    gone = true;
                }
            }
            return gone;
        }

        // TASK-701: one verified picture into the pinned art\world (d, dir) under its fixed name,
        // through its fixed temp name, every act by the name's own checked handle (S648-2).
        static void CopyIn(SafeFileHandle d, string dir, string name, string tmpName, byte[] bytes, string sha)
        {
            {
                FileInfoByHandle fi;
                using (SafeFileHandle h = OpenIn(dir, name, GENERIC_READ, FILE_SHARE_READ, OPEN_EXISTING, out fi))
                {
                    // the same verified bytes already there: nothing to write
                    if (h != null && Size(fi) == bytes.LongLength && Sha(ReadAll(h, bytes.LongLength)) == sha) return;
                }
                if (TestBeforeWrite != null) TestBeforeWrite();
                // The copy is replaced only by verified bytes: a temp file with the fixed name, made
                // new, written, then renamed over the fixed name through its own handle. The only
                // deletes are a leftover temp and our own new temp after a refusal, each by handle.
                using (SafeFileHandle old = OpenIn(dir, tmpName, DELETE | FILE_READ_ATTRIBUTES, 0, OPEN_EXISTING, out fi))
                    if (old != null) DeleteBy(old);
                using (SafeFileHandle t = OpenIn(dir, tmpName, GENERIC_WRITE | DELETE | FILE_READ_ATTRIBUTES, 0, CREATE_NEW, out fi))
                {
                    FileStream fs = null;   // closes t when disposed, so only after the catch's delete
                    try
                    {
                        fs = new FileStream(t, FileAccess.Write);
                        fs.Write(bytes, 0, bytes.Length);
                        fs.Flush(true);
                        // an older copy may be read-only (review note 2, row C): cleared on its own handle
                        using (SafeFileHandle h = OpenIn(dir, name, FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, OPEN_EXISTING, out fi))
                            if (h != null) ClearReadOnly(h, fi.Attributes);
                        if (TestBeforeSwap != null) TestBeforeSwap();
                        RenameBy(t, d, name);
                    }
                    catch
                    {
                        try { DeleteBy(t); } catch (Exception) { }   // our own new temp, by its handle
                        throw;
                    }
                    finally { if (fs != null) fs.Dispose(); }
                }
            }
        }

        // ---------- the copy step's handles (S648-2) ----------

        // art\world itself, held without delete sharing (no rename, no swap while held): a real
        // folder (not a reparse point) whose final path is the expected one (no link above it).
        static SafeFileHandle PinDir(string dir)
        {
            SafeFileHandle d = CreateFileW(dir, FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE, IntPtr.Zero, OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, IntPtr.Zero);
            try
            {
                FileInfoByHandle fi;
                if (d.IsInvalid || !GetFileInformationByHandle(d, out fi)) throw new WorldFail("cache folder in use");
                if ((fi.Attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) throw new WorldFail("link in cache path");
                if ((fi.Attributes & FILE_ATTRIBUTE_DIRECTORY) == 0) throw new WorldFail("unexpected file in cache");
                if (!string.Equals(FinalPath(d), LongFull(dir), StringComparison.OrdinalIgnoreCase)) throw new WorldFail("link in cache path");
                return d;
            }
            catch { d.Dispose(); throw; }
        }

        // One fixed name in the pinned folder, opened on the name itself (a reparse point is opened,
        // not followed): a plain file with one link, or null when OPEN_EXISTING finds no such name.
        static SafeFileHandle OpenIn(string dir, string name, uint access, uint share, uint disposition, out FileInfoByHandle fi)
        {
            fi = default(FileInfoByHandle);
            SafeFileHandle h = CreateFileW(Path.Combine(dir, name), access, share, IntPtr.Zero, disposition, FILE_FLAG_OPEN_REPARSE_POINT, IntPtr.Zero);
            if (h.IsInvalid)
            {
                int e = Marshal.GetLastWin32Error();
                h.Dispose();
                if (disposition == OPEN_EXISTING && (e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND)) return null;
                throw new WorldFail(e == ERROR_ACCESS_DENIED ? "unexpected file in cache" : "cache file in use");
            }
            try
            {
                if (!GetFileInformationByHandle(h, out fi)) throw new WorldFail("cache file in use");
                if ((fi.Attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) != 0 || fi.Links != 1)
                    throw new WorldFail("link in cache path");
                return h;
            }
            catch
            {
                if (disposition == CREATE_NEW) try { DeleteBy(h); } catch (Exception) { }   // made just now, by us
                h.Dispose();
                throw;
            }
        }

        static long Size(FileInfoByHandle fi) { return ((long)fi.SizeHigh << 32) | fi.SizeLow; }

        static void ClearReadOnly(SafeFileHandle h, uint attributes)
        {
            if ((attributes & FILE_ATTRIBUTE_READONLY) == 0) return;
            uint keep = attributes & SETTABLE_ATTRIBUTES & ~FILE_ATTRIBUTE_READONLY;
            var info = new byte[40];   // FILE_BASIC_INFO: four times left at 0 (unchanged), then the attributes
            BitConverter.GetBytes(keep == 0 ? FILE_ATTRIBUTE_NORMAL : keep).CopyTo(info, 32);
            if (!SetFileInformationByHandle(h, FileBasicInfo, info, (uint)info.Length)) throw new WorldFail("cache file in use");
        }

        // FILE_DISPOSITION_INFO: the name goes when this handle closes.
        static void DeleteBy(SafeFileHandle h)
        {
            if (!SetFileInformationByHandle(h, FileDispositionInfo, new byte[] { 1 }, 1)) throw new WorldFail("cache file in use");
        }

        // FILE_RENAME_INFORMATION: a bare name under the pinned folder's own handle as the root,
        // never a path, replacing a plain file of that name (a folder or a read-only file there:
        // refused). NtSetInformationFile, as kernel32's SetFileInformationByHandle refuses a root
        // handle (error 87) and reads a bare name with no root against the working folder.
        static void RenameBy(SafeFileHandle h, SafeFileHandle dir, string name)
        {
            int rootAt = IntPtr.Size, lenAt = rootAt + IntPtr.Size, nameAt = lenAt + 4;
            byte[] n = Encoding.Unicode.GetBytes(name);
            var info = new byte[nameAt + n.Length + 2];
            info[0] = 1;   // ReplaceIfExists
            bool held = false;
            try
            {
                dir.DangerousAddRef(ref held);
                long root = dir.DangerousGetHandle().ToInt64();
                (IntPtr.Size == 8 ? BitConverter.GetBytes(root) : BitConverter.GetBytes((int)root)).CopyTo(info, rootAt);
                BitConverter.GetBytes((uint)n.Length).CopyTo(info, lenAt);
                n.CopyTo(info, nameAt);
                if (NtSetInformationFile(h, new byte[2 * IntPtr.Size], info, (uint)info.Length, FileRenameInformation) != 0) throw new WorldFail("swap");
            }
            finally { if (held) dir.DangerousRelease(); }
        }

        static string FinalPath(SafeFileHandle h)
        {
            var sb = new StringBuilder(1024);
            uint n = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, 0);
            if (n == 0 || n >= sb.Capacity) throw new WorldFail("cache folder in use");
            return Plain(sb.ToString());
        }

        // The full path in the form GetFinalPathNameByHandle gives (.NET Framework's GetFullPath
        // also expands 8.3 names: TEMP often holds one, like ABCDEF~1 for a long user folder, a row checks it).
        static string LongFull(string p)
        {
            return Path.GetFullPath(p).TrimEnd('\\');
        }

        static string Plain(string p)
        {
            if (p.StartsWith(@"\\?\UNC\", StringComparison.Ordinal)) return @"\\" + p.Substring(8);
            if (p.StartsWith(@"\\?\", StringComparison.Ordinal)) return p.Substring(4);
            return p;
        }

        // The art host's URL for a build key from Publish (the key's first 16 hex in ?k=, so a
        // rebuilt picture has a new URL and WebView2 never shows the old one).
        public static string Url(string artHost, string worldKey)
        {
            return "https://" + artHost + "/" + UrlPath + "?k=" + worldKey.Substring(0, KeyChars);
        }

        // The scan's world.background: the URL only with all three games' art and a key from this
        // start's Publish; else null (board 41's background, reader checklist 15 (a), (e)).
        public static string Background(string artHost, string worldKey, bool allThree)
        {
            return allThree && worldKey != null && worldKey.Length >= KeyChars ? Url(artHost, worldKey) : null;
        }

        static bool IsLink(string path)
        {
            if (!File.Exists(path) && !Directory.Exists(path)) return false;
            return (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0;
        }

        static string Sha(byte[] b)
        {
            using (var h = SHA256.Create())
            {
                var sb = new StringBuilder(64);
                foreach (byte x in h.ComputeHash(b)) sb.Append(x.ToString("x2"));
                return sb.ToString();
            }
        }

        // ---------- one handle per file (S646c-4): never a link, never a second name ----------
        const uint GENERIC_READ = 0x80000000, FILE_READ_ATTRIBUTES = 0x80, FILE_SHARE_READ = 1, FILE_SHARE_WRITE = 2, FILE_SHARE_DELETE = 4, OPEN_EXISTING = 3;
        const uint FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000, FILE_FLAG_SEQUENTIAL_SCAN = 0x08000000;
        const uint FILE_ATTRIBUTE_DIRECTORY = 0x10, FILE_ATTRIBUTE_REPARSE_POINT = 0x400;
        // S648-2: the copy step's handles
        const uint GENERIC_WRITE = 0x40000000, DELETE = 0x10000, FILE_WRITE_ATTRIBUTES = 0x100, FILE_LIST_DIRECTORY = 1, CREATE_NEW = 1;
        const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000, FILE_ATTRIBUTE_READONLY = 1, FILE_ATTRIBUTE_NORMAL = 0x80;
        // read-only, hidden, system, archive, normal, temporary, offline, not content indexed
        const uint SETTABLE_ATTRIBUTES = 0x31A7;
        const int ERROR_FILE_NOT_FOUND = 2, ERROR_PATH_NOT_FOUND = 3, ERROR_ACCESS_DENIED = 5;
        const int FileBasicInfo = 0, FileDispositionInfo = 4;   // kernel32's FILE_INFO_BY_HANDLE_CLASS
        const int FileRenameInformation = 10;                   // ntdll's FILE_INFORMATION_CLASS

        // BY_HANDLE_FILE_INFORMATION: FILETIMEs are two DWORDs, so 4-byte packing (no gap after Attributes)
        [StructLayout(LayoutKind.Sequential, Pack = 4)]
        struct FileInfoByHandle
        {
            public uint Attributes;
            public long Created, Accessed, Written;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle h, out FileInfoByHandle info);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetFileInformationByHandle(SafeFileHandle h, int infoClass, byte[] info, uint size);
        // NTSTATUS; the IO_STATUS_BLOCK is two pointer-size fields
        [DllImport("ntdll.dll")]
        static extern int NtSetInformationFile(SafeFileHandle h, byte[] ioStatus, byte[] info, uint size, int infoClass);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern uint GetFinalPathNameByHandleW(SafeFileHandle h, StringBuilder path, uint chars, uint flags);

        // The whole file through one handle opened on the name itself (a reparse point is opened,
        // not followed, and refused), one link only, its size exactly `exact` (or at most `max`
        // when exact < 0), and nothing after it.
        static byte[] ReadOne(string path, long exact, long max)
        {
            using (SafeFileHandle h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, IntPtr.Zero, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_SEQUENTIAL_SCAN, IntPtr.Zero))
            {
                if (h.IsInvalid) throw new WorldFail("tile missing");
                FileInfoByHandle fi;
                if (!GetFileInformationByHandle(h, out fi)) throw new WorldFail("tile missing");
                if ((fi.Attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) != 0 || fi.Links != 1)
                    throw new WorldFail("link in cache path");
                long size = Size(fi);
                if (exact >= 0 ? size != exact : size > max) throw new WorldFail("tile size");
                return ReadAll(h, size);
            }
        }

        // Exactly size bytes through h and nothing after them (closes h).
        static byte[] ReadAll(SafeFileHandle h, long size)
        {
            var buf = new byte[size];
            using (var fs = new FileStream(h, FileAccess.Read))
            {
                int got = 0;
                while (got < buf.Length)
                {
                    int n = fs.Read(buf, got, buf.Length - got);
                    if (n <= 0) throw new WorldFail("tile size");
                    got += n;
                }
                if (fs.ReadByte() != -1) throw new WorldFail("tile size");
            }
            return buf;
        }
    }

    // TASK-701: the home map Home shows: its key (for ?k=) and the games in its picture.
    internal sealed class HomeMap
    {
        public string Key;
        public string[] Owned;
    }

    // TASK-671 (review notes 3 and 4): Home's world state, kept here so the tests reach it.
    // "checking" (this start's cache check and Home's copy) shows nothing: no "Building" line, and
    // world_status says "idle" so TASK-646's bar stays hidden and its poll goes on. "building" only
    // once a real build runs (a step past 1 and before the last). gen grows on every change the
    // page sees, so it keeps the newest of a scan answer and a push.
    internal sealed class WorldView
    {
        readonly object _lock = new object();
        readonly System.Threading.ManualResetEvent _decided = new System.Threading.ManualResetEvent(false);
        // TASK-683: set only when the check or build ended (End); Home's first scan waits on it.
        readonly System.Threading.ManualResetEvent _ended = new System.Threading.ManualResetEvent(false);
        string _state = "idle";   // idle | checking | building | ok | built | not all games | failed: <fixed reason>
        int _step, _gen, _beganAt;
        string _key;
        HomeMap _home;
        List<CloudFrame> _clouds = new List<CloudFrame>();
        // A real build began, or the check or build ended: the launcher pushes Info to the page.
        public Action Changed;

        public void Begin()
        {
            lock (_lock) { _state = "checking"; _gen++; _beganAt = Environment.TickCount; }
        }

        public void Step(int s)
        {
            bool began = false;
            lock (_lock)
            {
                _step = s;
                if (_state == "checking" && s > 1 && s < WorldCache.Steps) { _state = "building"; _gen++; began = true; }
            }
            if (began) { _decided.Set(); Fire(); }
        }

        // The outcome word, and the key of Home's verified copy (null: none).
        public void End(string state, string bgKey) { End(state, bgKey, null); }

        // TASK-701: and the home map this start published (null: none).
        public void End(string state, string bgKey, HomeMap home)
        {
            lock (_lock) { _state = state; _key = bgKey; _home = home; _gen++; }
            _ended.Set();
            _decided.Set();
            Fire();
        }

        // TASK-710: the clouds this start checked or cut (WorldClouds.Ensure); shown with End's push.
        public void Clouds(List<CloudFrame> c)
        {
            lock (_lock) _clouds = c ?? new List<CloudFrame>();
        }

        // TASK-683: Home's first scan waits for the world itself, counted from Begin: at most
        // checkMs while it is only the check, at most buildMs once a real build runs. True: it
        // ended (any outcome, a failure too). False: Home shows without it and the push at End
        // swaps it in. Before Begin it does not wait. Never call it holding a lock Changed takes.
        public bool WaitHome(int checkMs, int buildMs)
        {
            int began;
            lock (_lock)
            {
                if (_state == "idle") return _ended.WaitOne(0);
                began = _beganAt;
            }
            if (_ended.WaitOne(Left(began, checkMs))) return true;
            lock (_lock) { if (_state != "building") return _ended.WaitOne(0); }
            return _ended.WaitOne(Left(began, buildMs));
        }

        static int Left(int began, int ms)
        {
            int left = ms - unchecked(Environment.TickCount - began);
            return left < 0 ? 0 : left;
        }

        void Fire()
        {
            var cb = Changed;
            if (cb != null) cb();
        }

        // The scan waits at most ms for the outcome or a real build's start, so a start with a
        // valid cache answers with the world already in it (no flash of board 41's panels).
        public bool WaitDecided(int ms) { return _decided.WaitOne(ms); }

        // The scan's world: the URL only with all three games found with art and a verified copy.
        public Dictionary<string, object> Info(string artHost, Func<string, bool> hasGame) { return Info(artHost, hasGame, null); }

        // TASK-701: also the home map (overview and full URLs, null without a published one; both
        // are the same 3396 x 3396 square, at 1440 and at 1:1), owned (per game: in the home
        // map's picture when one is published, else found with art; the page mists the others),
        // and maps (per game, mapBg's native map_bg frame of an owned game, else null).
        public Dictionary<string, object> Info(string artHost, Func<string, bool> hasGame, Func<string, object> mapBg)
        {
            bool all = true;
            foreach (var g in WorldRecipe.Games) if (!hasGame(g)) all = false;
            HomeMap h;
            lock (_lock) h = _home;
            // the callbacks run outside _lock, as hasGame above
            var owned = new Dictionary<string, object>();
            var maps = new Dictionary<string, object>();
            foreach (var g in WorldRecipe.Games)
            {
                bool mine = h != null ? Array.IndexOf(h.Owned, g) >= 0 : hasGame(g);
                owned[g] = mine;
                maps[g] = mine && mapBg != null ? mapBg(g) : null;
            }
            lock (_lock)
            {
                return new Dictionary<string, object>
                {
                    { "background", WorldHome.Background(artHost, _key, all) },
                    { "building", _state == "building" },
                    { "gen", _gen },
                    { "overview", h != null ? WorldHome.HomeUrl(artHost, WorldHome.OverviewName, h.Key) : null },
                    { "full", h != null ? WorldHome.HomeUrl(artHost, WorldHome.FullName, h.Key) : null },
                    { "owned", owned },
                    { "maps", maps },
                    // TASK-710: the cut clouds, only with a published home map (the page draws them over its mist)
                    { "clouds", WorldClouds.PageList(artHost, h != null ? _clouds : null) },
                };
            }
        }

        // world_status (TASK-646's bar): the check reads as "idle", so no bar flashes at start.
        public Dictionary<string, object> Status()
        {
            lock (_lock)
                return new Dictionary<string, object> { { "state", _state == "checking" ? "idle" : _state }, { "step", _step }, { "steps", WorldCache.Steps } };
        }
    }

    // TASK-683: Program's start order. The early work (the games, their art, the world check or
    // build) goes to a worker first; only then is the window made, so it runs while the window,
    // WebView2 and the page's loading screen come up.
    internal static class StartOrder
    {
        public static T EarlyThenWindow<T>(Action early, Func<T> window)
        {
            System.Threading.Tasks.Task.Run(early);
            return window();
        }
    }

    // TASK-683 (review 1): the early scan and the page's scan, as Launcher runs them. The early
    // scan's games are used by the next page scan only, once; every later scan reads them again.
    // The page's scan waits for the world with `sync` free: the world's push takes it.
    internal sealed class PageScanGate
    {
        bool _earlyUnused;   // under sync

        // Under sync: unless skip(), the games are read and the world started; false when skipped.
        // A throw in readGames leaves nothing to reuse, so the page's scan reads them again.
        public bool Early(object sync, Func<bool> skip, Action readGames, Action start)
        {
            lock (sync)
            {
                if (skip()) return false;
                readGames();
                _earlyUnused = true;
                start();
                return true;
            }
        }

        // guard runs first in both locked parts (a closing launcher throws there).
        public T Run<T>(object sync, Action guard, Action readGames, Action start, Action wait, Func<T> state)
        {
            lock (sync)
            {
                guard();
                if (_earlyUnused) _earlyUnused = false;
                else readGames();
                start();
            }
            wait();
            lock (sync)
            {
                guard();
                return state();
            }
        }
    }

    // TASK-683: the start's four times in ms since the launcher began, one log line once both the
    // world work has ended and Home was answered (either order). Numbers and a fixed state word.
    internal sealed class StartTimes
    {
        public const int Boot = 0, Work = 1, Ready = 2, Home = 3;
        readonly System.Diagnostics.Stopwatch _sw = System.Diagnostics.Stopwatch.StartNew();
        readonly object _lock = new object();
        readonly long[] _at = { -1, -1, -1, -1 };
        string _outcome;
        bool _logged;
        public Action<string> Write { get; set; }

        public StartTimes() { Write = Log.Info; }

        // The first mark of each kind counts; outcome only with Ready (WorldView's state word).
        public void Mark(int which, string outcome = null)
        {
            string line = null;
            lock (_lock)
            {
                if (_at[which] < 0) { _at[which] = _sw.ElapsedMilliseconds; if (which == Ready) _outcome = outcome; }
                if (!_logged && _at[Ready] >= 0 && _at[Home] >= 0)
                {
                    _logged = true;
                    line = "start times (ms): loading screen " + T(Boot) + ", world work " + T(Work) + ", world ready " + T(Ready) +
                        " (" + Word(_outcome) + "), home " + T(Home);
                }
            }
            if (line != null) Write(line);
        }

        string T(int which) { return _at[which] < 0 ? "-" : _at[which].ToString(System.Globalization.CultureInfo.InvariantCulture); }

        // Letters, digits, spaces and colons only, at most 40 (the state words are fixed texts).
        static string Word(string s)
        {
            if (s == null) return "-";
            var sb = new StringBuilder();
            foreach (char c in s)
                if (sb.Length < 40 && ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == ' ' || c == ':')) sb.Append(c);
            return sb.ToString();
        }
    }

    // TASK-683: a worker's push to the window. False, and nothing posted, once the window is gone
    // (closed during the build): never touches a disposed control, never throws.
    internal static class UiPost
    {
        public static bool Try(System.Windows.Forms.Control c, Action a)
        {
            try
            {
                if (c == null || c.IsDisposed || !c.IsHandleCreated) return false;
                c.BeginInvoke(a);
                return true;
            }
            catch (InvalidOperationException) { return false; }   // ObjectDisposedException too: it closed meanwhile
        }
    }
}
