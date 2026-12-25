// "Add a mod" (TASK-314 T2; docs/design/addons-and-versions.md CM1-CM3, SEC7-SEC10).
//
// Turns a mod the player downloaded (an exe repack, a .zip/.love, a folder, or save-folder
// script files) into a new addon in rally-addons, switched off. It reads the source as bytes
// and never runs, loads, shell-opens or thumbnails it. The game install folder is only read.
//
// Writes: only inside a new temp folder in rally-addons (created here, never an existing one),
// which is then renamed to rally-addons\<id> when that name is free. A failed import deletes
// the files and folders it created there, one by one, and nothing else (DeleteOwn). The one
// other write is ClearCustomScript, on the player's click: one exact line out of the save
// folder's settings.lua, with a backup next to it first (SEC9).
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

namespace CoopLauncher
{
    internal static class AddonImport
    {
        // ---------- the vanilla base (release-engineer pins, CM2.2) ----------
        // From Kingdom Rush.vanilla.exe 6.4.46 (Steam, 64-bit): SHA-256 over its file entries
        // except main.lua, version.lua and mod/ (1,442 entries), sorted by name bytes, each as
        // "<name>\0<crc32 as 8 lowercase hex>\0<size in decimal>\n". A co-op install keeps
        // every one of those entries as it is, so the installed exe pins the same.
        public const string BaseListingPin = "b39a44a894974873b3b145903b14dc4ba8f53267ebf91cf8639d23c4ee354f2e";
        public const uint VanillaMainCrc = 0xecebe1f8; public const long VanillaMainSize = 20379;
        public const uint VanillaVersionCrc = 0x0d1545d1; public const long VanillaVersionSize = 366;

        public sealed class Limits
        {
            public int MaxFiles = 4096;                        // files copied (addons.lua M.MAX_FILES)
            public long MaxBytes = 192L * 1024 * 1024;         // bytes copied: the per-addon hash cap (Addons.Limits.MaxHashBytes)
            public long MaxTotal = 1024L * 1024 * 1024;        // bytes decompressed or read, all entries
            public long MaxEntry = 256L * 1024 * 1024;         // one entry
            public int MaxRatio = 100;                         // decompressed : compressed, per entry
            public int MaxEntries = 16384;                     // entries in the archive or folder
            public int MaxDepth = 16;                          // M.MAX_DEPTH
            public int MaxScripts = 64;
        }

        public sealed class Report
        {
            public string Id, Name, Folder, Kind, Pin;
            public bool Tested;
            public int Unchanged;
            public List<string> Copied = new List<string>();
            public List<string> NotImported = new List<string>();    // "<name>: why"
            public List<string> ProgramFiles = new List<string>();   // CM2.5
            public List<string> OtherTypes = new List<string>();     // SEC10, not copied
            public string CustomScriptLine;                          // S3: the settings.lua line, or null
        }

        // A refusal the import screen shows as is.
        // An InvalidOperationException, so MainForm shows it and never logs it (SEC12: entry
        // names stay on Rally's own screen).
        public sealed class Refused : InvalidOperationException { public Refused(string m) : base(m) { } }

        // ---------- names (CM2.4, CM3) ----------

        // CM3: files the game loads before addons mount (docs/research/community-mods-load-order.md
        // section 1), lower case. main.lua, conf.lua and version.lua are handled by name first.
        static readonly HashSet<string> EarlyFiles = new HashSet<string>(StringComparer.Ordinal) {
            "main_globals.lua", "all/constants.lua", "log_levels_release.lua", "features.lua",
            "all/storage.lua", "all/storage_io_generic.lua", "all/main_utils.lua", "all/i18n.lua",
            "kr1/game_settings.lua",
            "lib/klua/log.lua", "lib/klua/table.lua", "lib/klua/dump.lua", "lib/klua/macros.lua",
            "lib/klua/persistence.lua", "lib/klua/string.lua", "lib/klua/vector.lua",
            "lib/hump/signal.lua", "lib/hump/vector-light.lua",
            "lib/klove/font_db.lua", "lib/klove/image_db.lua", "lib/klove/kui.lua", "lib/klove/shader_db.lua",
            "lib/middleclass.lua", "all-desktop/screen_settings.lua", "all-desktop/data/font_subst.lua",
            "_assets/all-desktop/fonts/font_settings.lua", "_assets/kr1-desktop/icons/icon256.png" };
        const string EarlyStrings = "_assets/kr1-desktop/strings/";

        static readonly HashSet<string> ProgramExt = new HashSet<string>(StringComparer.Ordinal) {
            "exe", "dll", "sys", "com", "scr", "bat", "cmd", "msi", "ps1", "vbs", "ocx", "cpl", "drv", "efi", "lnk", "jar", "so", "dylib" };

        static readonly Regex SlotRx = new Regex(@"^slot_.*\.lua\z", RegexOptions.CultureInvariant);

        static string Lower(string s)
        {
            var c = s.ToCharArray();
            for (int i = 0; i < c.Length; i++) if (c[i] >= 'A' && c[i] <= 'Z') c[i] = (char)(c[i] + 32);
            return new string(c);
        }

        public static bool IsEarly(string lower)
        {
            return EarlyFiles.Contains(lower) || (lower.StartsWith(EarlyStrings, StringComparison.Ordinal) && lower.EndsWith(".lua", StringComparison.Ordinal));
        }

        // ---------- the vanilla base ----------

        public sealed class Base
        {
            internal Dictionary<string, KeyValuePair<uint, long>> Entries;
        }

        // The player's own vanilla entries: the .vanilla.exe copy the co-op install keeps, or the
        // game exe itself. Refused unless the entries pin to 6.4.46.
        public static Base LoadBase(string gameExe)
        {
            string van = StubInstaller.VanillaPath(gameExe);
            string src = File.Exists(van) ? van : gameExe;
            if ((File.GetAttributes(src) & FileAttributes.ReparsePoint) != 0) throw new Refused("The game's exe is a link, which Rally doesn't read.");
            using (var z = new FusedZip(src)) return BaseFrom(z);
        }

        internal static Base BaseFrom(FusedZip z)
        {
            var d = new Dictionary<string, KeyValuePair<uint, long>>(StringComparer.Ordinal);
            if (z.HasDuplicates) throw new Refused("The game's own files don't match the version Rally knows (6.4.46).");
            foreach (var e in z.Entries)
            {
                if (e.Name.EndsWith("/", StringComparison.Ordinal) || e.Name == "main.lua" || e.Name == "version.lua" || e.Name.StartsWith("mod/", StringComparison.Ordinal)) continue;
                d[e.Name] = new KeyValuePair<uint, long>(e.Crc, e.Size);
            }
            if (ListingPin(d) != BaseListingPin)
                throw new Refused("The game's own files don't match the version Rally knows (6.4.46). After a game update, Rally needs an update before it can add mods.");
            return new Base { Entries = d };
        }

        internal static string ListingPin(Dictionary<string, KeyValuePair<uint, long>> d)
        {
            var names = d.Keys.ToList();
            names.Sort(AddonPin.ByteOrder);
            var sb = new StringBuilder();
            foreach (var n in names) sb.Append(n).Append('\0').Append(d[n].Key.ToString("x8")).Append('\0').Append(d[n].Value.ToString(System.Globalization.CultureInfo.InvariantCulture)).Append('\n');
            using (var h = System.Security.Cryptography.SHA256.Create()) return AddonPin.Hex(h.ComputeHash(Encoding.UTF8.GetBytes(sb.ToString())));
        }

        // ---------- the source path (CM2.1) ----------

        static readonly Regex LocalPathRx = new Regex(@"^[A-Za-z]:\\", RegexOptions.CultureInvariant);

        // Only a plain local path from the native dialog: X:\..., no UNC, device or stream path.
        public static string SourceProblem(string path)
        {
            if (string.IsNullOrEmpty(path) || !LocalPathRx.IsMatch(path)) return "Rally only reads a file or folder on this PC's own drives.";
            if (path.IndexOf(':', 2) >= 0 || path.IndexOf('?') >= 0 || path.IndexOf('*') >= 0) return "Rally only reads a file or folder on this PC's own drives.";
            string full;
            try { full = Path.GetFullPath(path); } catch (Exception) { return "That path can't be read."; }
            if (!string.Equals(full.TrimEnd('\\'), path.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase)) return "Rally only reads a file or folder on this PC's own drives.";
            try
            {
                if (new DriveInfo(full.Substring(0, 3)).DriveType == DriveType.Network) return "Rally only reads a file or folder on this PC's own drives.";
            }
            catch (Exception ex) { if (!IsReadError(ex) && !(ex is ArgumentException)) throw; return "That drive can't be read."; }
            return null;
        }

        // A picked folder must not be the save folder, rally-addons, the game folder or a parent
        // of any of them, or be inside rally-addons or the game folder (SEC9, CM2.5).
        public static string FolderProblem(string folder, string saveFolder, string gameFolder)
        {
            string f = Norm(folder);
            foreach (var p in new[] { saveFolder, saveFolder == null ? null : Path.Combine(saveFolder, Addons.RootName), gameFolder })
            {
                if (p == null) continue;
                string q = Norm(p);
                if (q == f || q.StartsWith(f + "\\", StringComparison.OrdinalIgnoreCase)) return "Pick the mod's own folder, not the game's, its save folder or a folder around them.";
            }
            foreach (var p in new[] { saveFolder == null ? null : Path.Combine(saveFolder, Addons.RootName), gameFolder })
                if (p != null && f.StartsWith(Norm(p) + "\\", StringComparison.OrdinalIgnoreCase)) return "That folder is inside " + (p == gameFolder ? "the game's folder" : "rally-addons") + ", which Rally doesn't import from.";
            return null;
        }

        static string Norm(string p) { return Resolved(p); }

        // S314T2-2: a folder's resolved path, with junctions, links and 8.3 names followed, so
        // folders compare by identity and not by spelling. The plain full path when it can't
        // be opened (a folder that doesn't exist yet).
        internal static string Resolved(string p)
        {
            string full = Path.GetFullPath(p).TrimEnd('\\');
            using (var h = CreateFileW(full, FileReadAttributes, FileShareAll, IntPtr.Zero, OpenExisting, FileFlagBackupSemantics, IntPtr.Zero))
            {
                if (h.IsInvalid) return full;
                var sb = new StringBuilder(1024);
                uint n = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, 0);
                if (n == 0 || n >= sb.Capacity) return full;
                string r = sb.ToString();
                if (r.StartsWith(@"\\?\UNC\", StringComparison.Ordinal)) return @"\\" + r.Substring(8).TrimEnd('\\');
                if (r.StartsWith(@"\\?\", StringComparison.Ordinal)) r = r.Substring(4);
                return r.TrimEnd('\\');
            }
        }

        const uint FileReadAttributes = 0x80, FileShareAll = 7, OpenExisting = 3, FileFlagBackupSemantics = 0x02000000;
        [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
        static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
        [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)]
        static extern uint GetFinalPathNameByHandleW(Microsoft.Win32.SafeHandles.SafeFileHandle h, StringBuilder buf, uint len, uint flags);

        // ---------- one source entry -> a decision ----------

        internal sealed class Plan
        {
            public Report R = new Report();
            public List<KeyValuePair<string, byte[]>> Files = new List<KeyValuePair<string, byte[]>>();
            public long Bytes;
            public long Seen;
            public Limits Lim;
        }

        static void Consider(Plan p, Base b, string name, byte[] data, uint crc)
        {
            KeyValuePair<uint, long> v;
            if (b.Entries.TryGetValue(name, out v) && v.Key == crc && v.Value == data.LongLength) { p.R.Unchanged++; return; }
            if (name == "main.lua" && crc == VanillaMainCrc && data.LongLength == VanillaMainSize) { p.R.Unchanged++; return; }
            if (name == "version.lua" && crc == VanillaVersionCrc && data.LongLength == VanillaVersionSize) { p.R.Unchanged++; return; }
            string lower = Lower(name);
            int slash = lower.IndexOf('/');
            string top = slash < 0 ? null : lower.Substring(0, slash);
            // CM2.4 and CM3, by name, whatever the CRC says. The save-folder names (args,
            // settings, slot_*) count at the top only: the game itself ships
            // kr1/data/slot_template.lua and _assets/kr1-desktop/sounds/settings.lua.
            if (lower == "main.lua") throw new Refused("This mod replaces the game's start file (main.lua), the same file co-op uses. It can't load with co-op.");
            if (IsEarly(lower)) throw new Refused("This mod changes " + name + ", which loads before add-ons. It can't load as an add-on.");
            string why = null;
            if (lower == "conf.lua") why = "the game's start settings";
            else if (lower == "version.lua") why = "the game's release switch";
            else if (lower == "args.lua") why = "the game's start options";
            else if (lower == "settings.lua" || SlotRx.IsMatch(lower)) why = "a save-folder file";
            else if (top == "mod") why = "co-op's own files";
            else if ((top ?? lower).StartsWith(Addons.RootName, StringComparison.Ordinal)) why = "an addons folder";
            else if (top == null) why = "a file outside the game's folders";
            string ext = AddonPin.Ext(name);
            if ((ext != null && ProgramExt.Contains(ext)) || AddonPin.IsMz(data)) { p.R.ProgramFiles.Add(name); return; }
            if (why != null) { p.R.NotImported.Add(name + ": " + why); return; }
            if (ext == null || !AddonPin.AllowedExt.Contains(ext)) { p.R.OtherTypes.Add(name); return; }
            string bad = AddonPin.PathProblem(name, p.Lim.MaxDepth);
            if (bad != null) throw new Refused("This mod has a file Rally can't copy safely (" + name + "): " + bad + ".");
            if (p.Files.Count + 1 > p.Lim.MaxFiles) throw new Refused("This mod changes more than " + p.Lim.MaxFiles + " game files, more than an add-on can hold.");
            if (p.Bytes + data.LongLength > p.Lim.MaxBytes)
                throw new Refused("This mod's changed files come to more than " + (p.Lim.MaxBytes >> 20) + " MB, the most an add-on can hold for now.");
            p.Bytes += data.LongLength;
            p.Files.Add(new KeyValuePair<string, byte[]>(name, data));
            p.R.Copied.Add(name);
        }

        // ---------- archives: .exe, .zip, .love (SEC7) ----------

        public static Report FromArchive(string source, string saveFolder, Base b, Limits lim = null)
        {
            lim = lim ?? new Limits();
            string sp = SourceProblem(source);
            if (sp != null) throw new Refused(sp);
            string ext = AddonPin.Ext(source.Replace('\\', '/'));
            if (ext != "exe" && ext != "zip" && ext != "love") throw new Refused("Pick a mod's .exe, .zip or .love file.");
            var fi = new FileInfo(source);
            if (!fi.Exists) throw new Refused("That file isn't there any more.");
            if ((fi.Attributes & FileAttributes.ReparsePoint) != 0) throw new Refused("That file is a link, which Rally doesn't follow.");
            var p = new Plan { Lim = lim };
            using (var s = new FileStream(source, FileMode.Open, FileAccess.Read, FileShare.Read))
                foreach (var e in StrictZip.Read(s, lim, p)) Consider(p, b, e.Key, e.Value, Crc32.Compute(e.Value));
            return Write(p, saveFolder, Path.GetFileNameWithoutExtension(source), null, lim);
        }

        // SEC7 in one reader: the end record, the central directory and each local header, read
        // strictly; every entry is inflated with Rally's own counters and its CRC computed.
        internal static class StrictZip
        {
            const uint EocdSig = 0x06054b50, CentralSig = 0x02014b50, LocalSig = 0x04034b50;
            const int EocdSize = 22;

            sealed class Entry
            {
                public string Name; public byte[] Raw; public int Flags, Method; public uint Crc;
                public long CSize, Size, Local;
            }

            static byte[] At(Stream s, long pos, long count)
            {
                if (pos < 0 || count < 0 || pos + count > s.Length || count > int.MaxValue) throw new Refused("The archive is damaged (a read past its end).");
                var buf = new byte[count];
                s.Seek(pos, SeekOrigin.Begin);
                int got = 0, n;
                while (got < buf.Length && (n = s.Read(buf, got, buf.Length - got)) > 0) got += n;
                if (got != buf.Length) throw new Refused("The archive is damaged (it ends early).");
                return buf;
            }

            internal static IEnumerable<KeyValuePair<string, byte[]>> Read(Stream s, Limits lim, Plan p)
            {
                long len = s.Length;
                if (len < EocdSize) throw new Refused("That file holds no zip.");
                int tailLen = (int)Math.Min(len, EocdSize + 0xFFFF);
                byte[] tail = At(s, len - tailLen, tailLen);
                int pos = -1;
                for (int i = tailLen - EocdSize; i >= 0; i--)
                    if (BitConverter.ToUInt32(tail, i) == EocdSig && i + EocdSize + BitConverter.ToUInt16(tail, i + 20) == tailLen) { pos = i; break; }
                if (pos < 0) throw new Refused("That file holds no zip.");
                int disk = BitConverter.ToUInt16(tail, pos + 4), cdDisk = BitConverter.ToUInt16(tail, pos + 6);
                int onDisk = BitConverter.ToUInt16(tail, pos + 8), count = BitConverter.ToUInt16(tail, pos + 10);
                long cdSize = BitConverter.ToUInt32(tail, pos + 12), cdOffset = BitConverter.ToUInt32(tail, pos + 16);
                if (disk != 0 || cdDisk != 0 || onDisk != count) throw new Refused("Split archives aren't supported.");
                if (count == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF) throw new Refused("Zip64 archives aren't supported.");
                if (count > lim.MaxEntries) throw new Refused("The archive holds more than " + lim.MaxEntries + " entries.");
                long eocdPos = len - tailLen + pos;
                long shift = eocdPos - cdSize - cdOffset;   // an exe: the zip sits after the program
                if (shift < 0) throw new Refused("The archive is damaged (its directory is out of range).");
                long cdStart = cdOffset + shift;
                byte[] cd = At(s, cdStart, cdSize);
                var entries = new List<Entry>();
                var folded = new HashSet<string>(StringComparer.Ordinal);
                int q = 0;
                for (int i = 0; i < count; i++)
                {
                    if (q + 46 > cd.Length || BitConverter.ToUInt32(cd, q) != CentralSig) throw new Refused("The archive is damaged (its directory).");
                    var e = new Entry();
                    e.Flags = BitConverter.ToUInt16(cd, q + 8);
                    e.Method = BitConverter.ToUInt16(cd, q + 10);
                    e.Crc = BitConverter.ToUInt32(cd, q + 16);
                    e.CSize = BitConverter.ToUInt32(cd, q + 20);
                    e.Size = BitConverter.ToUInt32(cd, q + 24);
                    int nameLen = BitConverter.ToUInt16(cd, q + 28), extraLen = BitConverter.ToUInt16(cd, q + 30), commentLen = BitConverter.ToUInt16(cd, q + 32);
                    int startDisk = BitConverter.ToUInt16(cd, q + 34);
                    e.Local = BitConverter.ToUInt32(cd, q + 42) + shift;
                    if (q + 46 + nameLen + extraLen + commentLen > cd.Length) throw new Refused("The archive is damaged (its directory).");
                    e.Raw = new byte[nameLen];
                    Buffer.BlockCopy(cd, q + 46, e.Raw, 0, nameLen);
                    q += 46 + nameLen + extraLen + commentLen;
                    if (startDisk != 0) throw new Refused("Split archives aren't supported.");
                    if ((e.Flags & 0x41) != 0) throw new Refused("The archive has encrypted entries.");
                    if (e.Method != 0 && e.Method != 8) throw new Refused("The archive uses a compression Rally doesn't read (method " + e.Method + ").");
                    if (Array.IndexOf(e.Raw, (byte)0) >= 0) throw new Refused("The archive has a name with a NUL byte in it.");
                    e.Name = ((e.Flags & 0x800) != 0 ? Encoding.UTF8 : Encoding.GetEncoding(437)).GetString(e.Raw).Replace('\\', '/');
                    string unsafeWhy = UnsafeName(e.Name);
                    if (unsafeWhy != null) throw new Refused("The archive has an unsafe name (" + unsafeWhy + ").");
                    if (!folded.Add(AddonPin.FoldName(e.Name.TrimEnd('/')))) throw new Refused("The archive has two entries with the same name (" + e.Name + ").");
                    entries.Add(e);
                }
                foreach (var e in entries)
                {
                    byte[] lh = At(s, e.Local, 30);
                    if (BitConverter.ToUInt32(lh, 0) != LocalSig) throw new Refused("The archive is damaged (an entry header).");
                    int ln = BitConverter.ToUInt16(lh, 26), lx = BitConverter.ToUInt16(lh, 28);
                    if (BitConverter.ToUInt16(lh, 8) != e.Method || (BitConverter.ToUInt16(lh, 6) & 0x41) != 0) throw new Refused("The archive's entry headers disagree with its directory.");
                    byte[] localName = At(s, e.Local + 30, ln);
                    if (!localName.SequenceEqual(e.Raw)) throw new Refused("An entry's own name differs from the archive's directory (" + e.Name + ").");
                    long data = e.Local + 30 + ln + lx;
                    if (data + e.CSize > cdStart) throw new Refused("The archive is damaged (an entry runs into its directory).");
                    if (e.Name.EndsWith("/", StringComparison.Ordinal))
                    {
                        if (e.Size != 0) throw new Refused("The archive is damaged (a folder entry with data).");
                        continue;
                    }
                    if (e.CSize > lim.MaxEntry) throw new Refused("An entry is too large (" + e.Name + ").");
                    byte[] raw = At(s, data, e.CSize);
                    byte[] bytes = Inflate(e, raw, lim, p);
                    if (Crc32.Compute(bytes) != e.Crc) throw new Refused("An entry's CRC doesn't match its bytes (" + e.Name + ").");
                    yield return new KeyValuePair<string, byte[]>(e.Name, bytes);
                }
            }

            // Rally's own counters, never the declared size: stops at the per-entry cap, the
            // 100:1 ratio and the total cap, and the result must equal the declared size.
            static byte[] Inflate(Entry e, byte[] raw, Limits lim, Plan p)
            {
                long most = Math.Min(lim.MaxEntry, (long)lim.MaxRatio * Math.Max(raw.LongLength, 1));
                var outp = new MemoryStream();
                if (e.Method == 0) outp.Write(raw, 0, raw.Length);
                else
                {
                    var buf = new byte[1 << 16];
                    using (var ds = new DeflateStream(new MemoryStream(raw, false), CompressionMode.Decompress))
                    {
                        int n;
                        try
                        {
                            while ((n = ds.Read(buf, 0, buf.Length)) > 0)
                            {
                                outp.Write(buf, 0, n);
                                if (outp.Length > most) break;
                                if (p.Seen + outp.Length > lim.MaxTotal) break;
                            }
                        }
                        catch (InvalidDataException) { throw new Refused("An entry's data is damaged (" + e.Name + ")."); }
                    }
                }
                if (outp.Length > lim.MaxEntry) throw new Refused("An entry is too large (" + e.Name + ").");
                if (outp.Length > most) throw new Refused("An entry expands more than " + lim.MaxRatio + " to 1, which Rally refuses (" + e.Name + ").");
                if (p.Seen + outp.Length > lim.MaxTotal) throw new Refused("The archive unpacks to more than " + (lim.MaxTotal >> 30) + " GB.");
                if (outp.Length != e.Size) throw new Refused("An entry's size doesn't match the archive's directory (" + e.Name + ").");
                p.Seen += outp.Length;
                return outp.ToArray();
            }
        }

        // Names that are unsafe whatever happens next: absolute, a drive, a '..' or '.' part, a
        // stream ':' or a control character.
        static string UnsafeName(string n)
        {
            if (n.Length == 0) return "an empty name";
            if (n[0] == '/') return n;
            if (n.IndexOf(':') >= 0) return n;
            foreach (char c in n) if (c < 0x20 || c == 0x7F) return "a control character";
            foreach (var part in n.TrimEnd('/').Split('/'))
            {
                string t = part.TrimEnd('.', ' ');
                if (part.Length == 0 || t.Length == 0) return n;
            }
            return null;
        }

        // ---------- folders ----------

        public static Report FromFolder(string source, string saveFolder, string gameFolder, Base b, Limits lim = null, Func<FileSystemInfo, bool> isLink = null)
        {
            lim = lim ?? new Limits();
            isLink = isLink ?? (f => (f.Attributes & FileAttributes.ReparsePoint) != 0);
            string sp = SourceProblem(source);
            if (sp != null) throw new Refused(sp);
            var dir = new DirectoryInfo(source);
            if (!dir.Exists) throw new Refused("That folder isn't there any more.");
            string fp = FolderProblem(source, saveFolder, gameFolder);
            if (fp != null) throw new Refused(fp);
            var p = new Plan { Lim = lim };
            // SEC8: reparse points (junctions, symlinks, mount points) refused at every level,
            // the picked folder included.
            if (isLink(dir)) throw new Refused("That folder is a link, which Rally doesn't follow.");
            var files = new List<KeyValuePair<string, FileInfo>>();
            var stack = new Stack<KeyValuePair<DirectoryInfo, string>>();
            stack.Push(new KeyValuePair<DirectoryInfo, string>(dir, ""));
            int seen = 0;
            var folded = new HashSet<string>(StringComparer.Ordinal);
            while (stack.Count > 0)
            {
                var top = stack.Pop();
                foreach (var it in top.Key.EnumerateFileSystemInfos())
                {
                    if (++seen > lim.MaxEntries) throw new Refused("The folder holds more than " + lim.MaxEntries + " items.");
                    string rel = top.Value + it.Name;
                    if (isLink(it)) throw new Refused("The folder holds a link (" + rel + "), which Rally doesn't follow.");
                    if (UnsafeName(rel) != null) throw new Refused("The folder has a name Rally can't copy safely (" + rel + ").");
                    if (!folded.Add(AddonPin.FoldName(rel))) throw new Refused("The folder has two names that differ only in letter case (" + rel + ").");
                    if (it is DirectoryInfo)
                    {
                        if (rel.Count(c => c == '/') >= lim.MaxDepth * 2) throw new Refused("The folder's folders go too deep.");
                        stack.Push(new KeyValuePair<DirectoryInfo, string>((DirectoryInfo)it, rel + "/"));
                    }
                    else files.Add(new KeyValuePair<string, FileInfo>(rel, (FileInfo)it));
                }
            }
            files.Sort((x, y) => AddonPin.ByteOrder(x.Key, y.Key));
            foreach (var f in files)
            {
                if (f.Value.Length > lim.MaxEntry) throw new Refused("A file is too large (" + f.Key + ").");
                if (p.Seen + f.Value.Length > lim.MaxTotal) throw new Refused("The folder holds more than " + (lim.MaxTotal >> 30) + " GB.");
                byte[] data = ReadAll(f.Value, lim.MaxEntry);
                p.Seen += data.LongLength;
                Consider(p, b, f.Key, data, Crc32.Compute(data));
            }
            return Write(p, saveFolder, dir.Name, null, lim);
        }

        static byte[] ReadAll(FileInfo f, long max)
        {
            using (var s = new FileStream(f.FullName, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                if (s.Length > max) throw new Refused("A file is too large (" + f.Name + ").");
                var buf = new byte[s.Length];
                int got = 0, n;
                while (got < buf.Length && (n = s.Read(buf, got, buf.Length - got)) > 0) got += n;
                if (got != buf.Length || s.ReadByte() != -1) throw new Refused("A file changed while Rally read it (" + f.Name + ").");
                return buf;
            }
        }

        // ---------- save-folder scripts (S3, SEC9) ----------

        // SEC9's exact line, explicit ASCII classes, CultureInvariant, no IgnoreCase.
        public static readonly Regex CustomScriptRx = new Regex("^[ \\t]*custom_script[ \\t]*=[ \\t]*\"([A-Za-z0-9_.-]+)\"[ \\t]*,?[ \\t]*$", RegexOptions.CultureInvariant);
        static readonly Regex ScriptNameRx = new Regex(@"^[A-Za-z0-9_-]{1,64}\.lua\z", RegexOptions.CultureInvariant);
        static readonly HashSet<string> ScriptNever = new HashSet<string>(StringComparer.Ordinal) { "main", "conf", "version", "args", "settings" };
        const string ScriptDirPrefix = "script-";

        // Picked script files -> a Rules addon: the files under script-<id>/ and an addon.lua that
        // Rally writes, which loads them and hands their callbacks to co-op (CM5).
        public static Report FromScripts(string[] picked, string saveFolder, string gameFolder, Limits lim = null, Func<FileSystemInfo, bool> isLink = null)
        {
            lim = lim ?? new Limits();
            isLink = isLink ?? (f => (f.Attributes & FileAttributes.ReparsePoint) != 0);
            if (picked == null || picked.Length == 0) throw new Refused("Pick the mod's script files.");
            if (picked.Length > lim.MaxScripts) throw new Refused("Pick at most " + lim.MaxScripts + " script files.");
            var p = new Plan { Lim = lim };
            var names = new List<string>();
            foreach (var path in picked)
            {
                string sp = SourceProblem(path);
                if (sp != null) throw new Refused(sp);
                var fi = new FileInfo(path);
                if (!fi.Exists) throw new Refused("A picked file isn't there any more.");
                if (isLink(fi) || isLink(fi.Directory)) throw new Refused("A picked file is a link, which Rally doesn't follow.");
                if (gameFolder != null && (Norm(fi.DirectoryName) + "\\").StartsWith(Norm(gameFolder) + "\\", StringComparison.OrdinalIgnoreCase)) throw new Refused("Pick the script files, not files in the game's folder.");
                if (saveFolder != null && (Norm(fi.DirectoryName) + "\\").StartsWith(Norm(Path.Combine(saveFolder, Addons.RootName)) + "\\", StringComparison.OrdinalIgnoreCase))
                    throw new Refused("Those files are already in rally-addons.");
                if (!ScriptNameRx.IsMatch(fi.Name)) throw new Refused("Rally imports script files named like my_mod.lua (A-Z, a-z, 0-9, _ and -, then .lua): " + fi.Name);
                string stem = fi.Name.Substring(0, fi.Name.Length - 4);
                string ls = Lower(stem);
                if (ScriptNever.Contains(ls) || ls.StartsWith("slot_", StringComparison.Ordinal)) throw new Refused(fi.Name + " is one of the game's own files, which Rally never imports.");
                if (names.Any(n => Lower(n) == ls)) throw new Refused("Two picked files have the same name: " + fi.Name);
                byte[] data = ReadAll(fi, lim.MaxBytes);
                if (AddonPin.IsMz(data)) throw new Refused(fi.Name + " is a program file, not a script.");
                if (p.Bytes + data.LongLength > lim.MaxBytes) throw new Refused("The scripts come to more than " + (lim.MaxBytes >> 20) + " MB.");
                p.Bytes += data.LongLength;
                names.Add(stem);
                p.Files.Add(new KeyValuePair<string, byte[]>(stem, data));
            }
            string line, set = null;
            if (saveFolder != null && (line = FindCustomScript(saveFolder, out set)) != null) p.R.CustomScriptLine = line;
            string main = null;
            if (set != null) main = names.FirstOrDefault(n => n == set);
            if (main == null && names.Count == 1) main = names[0];
            if (main == null) throw new Refused("Rally can't tell which file is the main script. Pick only the main one, or the files named by custom_script in settings.lua.");
            return Write(p, saveFolder, main, main, lim);
        }

        // The addon.lua Rally writes for a script import. Plugins the script requires by name
        // load from the addon's copy first, and only those names.
        static string ScriptLoader(string dir, IList<string> names, string main)
        {
            var sb = new StringBuilder();
            sb.Append("-- Written by Rally for an imported save-folder script (TASK-314 CM5).\n");
            sb.Append("-- The script files in ").Append(dir).Append("/ are as the player picked them.\n");
            sb.Append("local dir = \"").Append(dir).Append("/\"\n");
            sb.Append("local names = {");
            for (int i = 0; i < names.Count; i++) sb.Append(i > 0 ? ", " : " ").Append('[').Append('"').Append(names[i]).Append("\"] = true");
            sb.Append(" }\n");
            sb.Append("table.insert(package.loaders, 2, function(name)\n");
            sb.Append("  if not names[name] then return nil end\n");
            sb.Append("  local chunk, err = love.filesystem.load(dir .. name .. \".lua\")\n");
            sb.Append("  if not chunk then error(err) end\n");
            sb.Append("  return chunk\n");
            sb.Append("end)\n");
            // The game's contract (tools/game_src/main.lua:393-399): require the script, then use
            // the global custom_script. A copy the game already loaded (settings.lua still names
            // it) is dropped so this addon's copy loads. The global is cleared afterwards, so only
            // co-op's CM5 runner calls the callbacks, never the game a second time.
            sb.Append("for name in pairs(names) do package.loaded[name] = nil end\n");
            sb.Append("rawset(_G, \"custom_script\", nil)\n");
            sb.Append("local r = require(\"").Append(main).Append("\")\n");
            sb.Append("local s = type(r) == \"table\" and r or rawget(_G, \"custom_script\")\n");
            sb.Append("rawset(_G, \"custom_script\", nil)\n");
            sb.Append("if type(s) ~= \"table\" then error(\"the script set no custom_script table\") end\n");
            sb.Append("if s.init then s:init() end\n");
            // CM5 calls t:name(...). Each callback passes the script itself as self, also when
            // its methods come through a metatable.
            sb.Append("local t = {}\n");
            sb.Append("for _, n in ipairs({ \"update\", \"keypressed\", \"mousepressed\", \"game_init\" }) do\n");
            sb.Append("  if type(s[n]) == \"function\" then t[n] = function(_, ...) return s[n](s, ...) end end\n");
            sb.Append("end\n");
            sb.Append("return t\n");
            return sb.ToString();
        }

        // settings.lua's custom_script line, when exactly one line matches SEC9's rule; null
        // otherwise. value: the script name it sets.
        public static string FindCustomScript(string saveFolder, out string value)
        {
            value = null;
            var f = new FileInfo(Path.Combine(saveFolder, "settings.lua"));
            if (!f.Exists || (f.Attributes & FileAttributes.ReparsePoint) != 0) return null;
            // S554-7: shared read, so the game's own settings write never fails while this reads.
            byte[] b;
            int n;
            try { if (!CoopProgress.ReadCapped(f, CoopProgress.MaxBytes, FileShare.ReadWrite | FileShare.Delete, null, out b, out n)) return null; }
            catch (Exception ex) { if (!IsReadError(ex)) throw; return null; }
            Array.Resize(ref b, n);
            int at, len;
            Match m = OneLine(b, out at, out len);
            if (m == null) return null;
            value = m.Groups[1].Value;
            return m.Value.Trim();
        }

        static readonly Encoding Latin1 = Encoding.GetEncoding(28591);

        // The one line matching CustomScriptRx: its start and length in bytes (with its line end),
        // or null when no line or more than one matches.
        static Match OneLine(byte[] b, out int at, out int len)
        {
            at = len = 0;
            Match found = null;
            int start = 0;
            while (start < b.Length)
            {
                int nl = Array.IndexOf(b, (byte)'\n', start);
                int end = nl < 0 ? b.Length : nl + 1;
                int textEnd = nl < 0 ? b.Length : nl;
                if (textEnd > start && b[textEnd - 1] == '\r') textEnd--;
                var m = CustomScriptRx.Match(Latin1.GetString(b, start, textEnd - start));
                if (m.Success)
                {
                    if (found != null) return null;
                    found = m; at = start; len = end - start;
                }
                start = end;
            }
            return found;
        }

        // SEC9: removes only the one line that matches exactly, after a backup copy next to it.
        // Returns the backup's file name. Anything else: an exception whose text says what to do.
        public static string ClearCustomScript(string saveFolder)
        {
            var save = new DirectoryInfo(saveFolder);
            var f = new FileInfo(Path.Combine(saveFolder, "settings.lua"));
            if (!save.Exists || (save.Attributes & FileAttributes.ReparsePoint) != 0) throw new InvalidOperationException("The game's save folder can't be used.");
            if (!f.Exists || (f.Attributes & FileAttributes.ReparsePoint) != 0) throw new InvalidOperationException("There is no settings.lua that Rally can change.");
            const string notOne = "Rally can't find exactly one plain custom_script line in settings.lua. Open it in a text editor and remove the custom_script line yourself.";
            // S562-1: capped, and FileShare.Read (no write sharing), since the result is written back.
            byte[] b;
            int n;
            if (!CoopProgress.ReadCapped(f, CoopProgress.MaxBytes, FileShare.Read, null, out b, out n)) throw new InvalidOperationException(notOne);
            Array.Resize(ref b, n);
            int at, len;
            if (OneLine(b, out at, out len) == null)
                throw new InvalidOperationException(notOne);
            var outb = new byte[b.Length - len];
            Buffer.BlockCopy(b, 0, outb, 0, at);
            Buffer.BlockCopy(b, at + len, outb, at, b.Length - at - len);
            string backup = "settings.lua.rally-backup-" + DateTime.Now.ToString("yyyyMMdd-HHmmss", System.Globalization.CultureInfo.InvariantCulture);
            string name = Path.Combine(saveFolder, "settings.lua.rally-" + Guid.NewGuid().ToString("N").Substring(0, 12) + ".tmp");
            string tmp = null;   // set only once this call has made the file, so only that is deleted
            try
            {
                using (var w = new FileStream(name, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    tmp = name;
                    w.Write(outb, 0, outb.Length);
                    w.Flush(true);
                }
                f.Refresh();
                if ((f.Attributes & FileAttributes.ReparsePoint) != 0) throw new InvalidOperationException("settings.lua changed into a link. Nothing was changed.");
                if (File.Exists(Path.Combine(saveFolder, backup))) throw new InvalidOperationException("A backup with that name exists already. Try again in a second.");
                File.Replace(tmp, f.FullName, Path.Combine(saveFolder, backup), true);
                tmp = null;
            }
            finally
            {
                if (tmp != null) try { File.Delete(tmp); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            }
            return backup;
        }

        // ---------- the new folder (CM2.3) ----------

        static readonly Regex TempRx = new Regex(@"^import-[0-9a-f]{12}\.tmp\z", RegexOptions.CultureInvariant);

        public static string IdFrom(string fileStem)
        {
            var sb = new StringBuilder();
            foreach (char c0 in Lower(fileStem ?? ""))
            {
                char c = (c0 >= 'a' && c0 <= 'z') || (c0 >= '0' && c0 <= '9') ? c0 : '-';
                if (c == '-' && (sb.Length == 0 || sb[sb.Length - 1] == '-')) continue;
                sb.Append(c);
            }
            string id = sb.ToString().TrimEnd('-');
            if (id.Length > 32) id = id.Substring(0, 32).TrimEnd('-');
            if (id.Length == 0) return "mod";
            // S314T2-1: never a Windows device name as the folder name (con, nul, com1 ...).
            return AddonPin.IsDeviceName(id) ? id + "-mod" : id;
        }

        // The name addon.json gets: printable ASCII from the file name, never a quote or '\'.
        static string NameFrom(string stem, string id)
        {
            var sb = new StringBuilder();
            foreach (char c in stem ?? "") if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == ' ' || c == '.' || c == '_' || c == '-') sb.Append(c);
            string n = sb.ToString().Trim();
            if (n.Length > 32) n = n.Substring(0, 32).Trim();
            return n.Length == 0 ? id : n;
        }

        static Report Write(Plan p, string saveFolder, string stem, string scriptMain, Limits lim)
        {
            if (p.Files.Count == 0) throw new Refused(p.R.Unchanged > 0 ? "This mod changes none of the game's files that an add-on can hold, so there is nothing to add." : "There is nothing in it that an add-on can hold.");
            if (string.IsNullOrEmpty(saveFolder)) throw new Refused("The game's save folder is unknown on this PC.");
            var save = new DirectoryInfo(saveFolder);
            if (!save.Exists) throw new Refused("Start the game once first: it makes its save folder then.");
            if ((save.Attributes & FileAttributes.ReparsePoint) != 0) throw new Refused("The game's save folder is a link, which Rally doesn't change.");
            var root = new DirectoryInfo(Path.Combine(saveFolder, Addons.RootName));
            if (!root.Exists) root.Create();
            root.Refresh();
            if ((root.Attributes & FileAttributes.ReparsePoint) != 0) throw new Refused("rally-addons is a link, which Rally doesn't change.");
            var limits = new Addons.Limits();
            var existing = Addons.Scan(saveFolder, limits, null, false);
            int folders = root.EnumerateDirectories().Count();
            if (folders + 1 > limits.MaxFolders) throw new Refused("rally-addons holds " + folders + " folders; with one more the game would turn every addon off. Remove one first.");

            string id = IdFrom(stem);
            var taken = new HashSet<string>(existing.List.Select(a => a.Id), StringComparer.Ordinal);
            string baseId = id;
            for (int n = 2; taken.Contains(id) || Directory.Exists(Path.Combine(root.FullName, id)) || File.Exists(Path.Combine(root.FullName, id)); n++)
            {
                string suffix = "-" + n;
                id = (baseId.Length + suffix.Length > 32 ? baseId.Substring(0, 32 - suffix.Length).TrimEnd('-') : baseId) + suffix;
            }
            var r = p.R;
            r.Id = id;
            r.Name = NameFrom(stem, id);

            var files = new List<KeyValuePair<string, byte[]>>();
            if (scriptMain != null)
            {
                string dir = ScriptDirPrefix + id;
                var names = p.Files.Select(f => f.Key).ToList();
                foreach (var f in p.Files) { files.Add(new KeyValuePair<string, byte[]>(dir + "/" + f.Key + ".lua", f.Value)); r.Copied.Add(dir + "/" + f.Key + ".lua"); }
                files.Add(new KeyValuePair<string, byte[]>(Addons.Entry, Encoding.ASCII.GetBytes(ScriptLoader(dir, names, scriptMain))));
            }
            else files.AddRange(p.Files);
            files.Add(new KeyValuePair<string, byte[]>(Addons.Manifest, Encoding.ASCII.GetBytes(
                "{\"id\": \"" + id + "\", \"name\": \"" + r.Name + "\", \"version\": \"1.0.0\", \"source\": \"import\"}\n")));
            string why;
            string kind = Addons.Classify(files.Select(f => f.Key).ToList(), out why);
            if (kind == "refused") throw new Refused("Rally can't make an add-on of this: " + why + ".");
            string setWhy = AddonPin.SetProblem(files.Select(f => f.Key).ToList(), lim.MaxDepth);
            if (setWhy != null) throw new Refused("Rally can't make an add-on of this: " + setWhy + ".");

            long need = files.Sum(f => f.Value.LongLength) + (16L << 20);
            try
            {
                var drive = new DriveInfo(Path.GetPathRoot(root.FullName));
                if (drive.AvailableFreeSpace < need) throw new Refused("There isn't enough free disk space for this add-on (" + (need >> 20) + " MB).");
            }
            catch (ArgumentException) { }

            var rnd = new byte[6];
            using (var rng = System.Security.Cryptography.RandomNumberGenerator.Create()) rng.GetBytes(rnd);
            var temp = new DirectoryInfo(Path.Combine(root.FullName, "import-" + AddonPin.Hex(rnd) + ".tmp"));
            if (temp.Exists || File.Exists(temp.FullName)) throw new Refused("Try again: a temporary name was in use.");
            var madeDirs = new List<string>();
            var madeFiles = new List<string>();
            temp.Create();
            madeDirs.Add(temp.FullName);
            try
            {
                temp.Refresh();
                if ((temp.Attributes & FileAttributes.ReparsePoint) != 0) throw new Refused("The temporary folder changed into a link.");
                string tempFull = Path.GetFullPath(temp.FullName).TrimEnd('\\') + "\\";
                foreach (var f in files)
                {
                    string full = Path.GetFullPath(Path.Combine(temp.FullName, f.Key.Replace('/', '\\')));
                    if (!full.StartsWith(tempFull, StringComparison.OrdinalIgnoreCase)) throw new Refused("A name would land outside the new add-on (" + f.Key + ").");
                    string parent = Path.GetDirectoryName(full);
                    var chain = new Stack<string>();
                    for (string d = parent; d.Length >= tempFull.Length && !Directory.Exists(d); d = Path.GetDirectoryName(d)) chain.Push(d);
                    while (chain.Count > 0) { string d = chain.Pop(); Directory.CreateDirectory(d); madeDirs.Add(d); }
                    using (var w = new FileStream(full, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                    {
                        madeFiles.Add(full);
                        w.Write(f.Value, 0, f.Value.Length);
                    }
                }
                string final = Path.Combine(root.FullName, id);
                if (Directory.Exists(final) || File.Exists(final)) throw new Refused("An add-on folder named " + id + " appeared meanwhile. Try again.");
                Directory.Move(temp.FullName, final);
                madeDirs.Clear();
                madeFiles.Clear();
                r.Folder = id;
                r.Kind = kind;
                var pin = AddonPin.ForFolder(new DirectoryInfo(final), kind == "look", limits, f => (f.Attributes & FileAttributes.ReparsePoint) != 0);
                r.Pin = pin.Pin;
                r.Tested = pin.Tested;
                return r;
            }
            finally
            {
                DeleteOwn(root.FullName, temp.FullName, madeFiles, madeDirs);
            }
        }

        // Deletes what this import made, and only that: each file and folder in the lists, all
        // inside the temp folder, which must be a direct child of rally-addons with the temp name.
        internal static void DeleteOwn(string root, string temp, List<string> files, List<string> dirs)
        {
            if (files.Count == 0 && dirs.Count == 0) return;
            string rootFull = Path.GetFullPath(root).TrimEnd('\\');
            string tempFull = Path.GetFullPath(temp).TrimEnd('\\');
            if (!string.Equals(Path.GetFileName(rootFull), Addons.RootName, StringComparison.OrdinalIgnoreCase) ||
                !string.Equals(Path.GetDirectoryName(tempFull), rootFull, StringComparison.OrdinalIgnoreCase) || !TempRx.IsMatch(Path.GetFileName(tempFull)))
                throw new InvalidOperationException("Rally refused to clean up outside its own import folder.");
            foreach (var f in Enumerable.Reverse(files))
            {
                string full = Path.GetFullPath(f);
                if (!full.StartsWith(tempFull + "\\", StringComparison.OrdinalIgnoreCase)) continue;
                try { File.Delete(full); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            }
            foreach (var d in Enumerable.Reverse(dirs))
            {
                string full = Path.GetFullPath(d).TrimEnd('\\');
                if (full != tempFull && !full.StartsWith(tempFull + "\\", StringComparison.OrdinalIgnoreCase)) continue;
                try { Directory.Delete(full, false); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            }
        }

        static bool IsReadError(Exception ex)
        {
            return ex is IOException || ex is UnauthorizedAccessException || ex is System.Security.SecurityException;
        }
    }
}
