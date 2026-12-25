// Applying a downloaded update (release/docs/updates.md section 5).
//
//   1. The old launcher has a zip whose SHA256SUMS.txt is signed and whose hash matches
//      (Updater.Download). Stage() unpacks it into <install>\.update-X.Y.Z\ with a bounded
//      reader and checks every file against the zip's manifest.json (no extra files).
//   2. The old launcher starts the staged exe as "--apply-update --wait-pid <pid>" and exits.
//      The staged exe works out everything else itself: the install is the folder above its
//      own, the versions come from its own build and the old exe's file version.
//   3. Apply(): wait for the old launcher to exit, write the journal, move the old files
//      into .old-<from>\, move the new ones in, start the new launcher with
//      "--updated-from <from>" and watch: the new launcher removes the journal once its page
//      has loaded. If it closes first, or 60 s pass, the old files go back and the old
//      launcher starts with "--update-failed <to>".
//   4. The new launcher then re-applies co-op to each game that had an older version.
//
// The journal holds versions only. Every path is built here from a version and a manifest
// entry, and every folder involved is checked not to be a junction or other reparse point.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;

namespace CoopLauncher
{
    // manifest.json at the top of a release zip: {"version": "X.Y.Z", "files": {"<path>": "<SHA-256>"}}.
    // Paths use "/", are relative, and never name manifest.json itself.
    internal sealed class ReleaseManifest
    {
        public const string Name = "manifest.json";
        public const int MaxBytes = 1024 * 1024;
        const int MaxFiles = 2000;
        public string Version;
        public Dictionary<string, string> Files = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        static readonly Regex Segment = new Regex(@"^[A-Za-z0-9_()+-][A-Za-z0-9 _.()+-]{0,99}\z");
        static readonly Regex Hex = new Regex(@"^[0-9A-Fa-f]{64}\z");
        static readonly string[] Devices = { "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$",
            "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
            "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9" };

        // A safe relative path, or false: no root, drive, "..", ".", backslash, colon (streams),
        // device name, leading dot (the update's own folders), trailing dot or space.
        public static bool PathOk(string rel)
        {
            if (string.IsNullOrEmpty(rel) || rel.Length > 200) return false;
            var parts = rel.Split('/');
            if (parts.Length > 8) return false;
            foreach (var p in parts)
            {
                if (!Segment.IsMatch(p) || p.EndsWith(".") || p.EndsWith(" ")) return false;
                string stem = p.Split('.')[0].TrimEnd(' ').ToUpperInvariant();
                if (Array.IndexOf(Devices, stem) >= 0) return false;
            }
            return true;
        }

        public static ReleaseManifest Parse(byte[] data)
        {
            if (data.Length > MaxBytes) throw new InvalidDataException("manifest.json is too large");
            Dictionary<string, object> j;
            try { j = new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(new UTF8Encoding(false, true).GetString(data)); }
            catch (Exception) { throw new InvalidDataException("manifest.json isn't JSON"); }
            object v, f;
            var m = new ReleaseManifest();
            m.Version = j != null && j.TryGetValue("version", out v) ? v as string : null;
            if (SemVer.Parse(m.Version) == null) throw new InvalidDataException("manifest.json has no version");
            m.Version = SemVer.Text(SemVer.Parse(m.Version));
            var files = j.TryGetValue("files", out f) ? f as Dictionary<string, object> : null;
            if (files == null || files.Count == 0 || files.Count > MaxFiles) throw new InvalidDataException("manifest.json has no file list");
            foreach (var kv in files)
            {
                string sha = kv.Value as string;
                if (!PathOk(kv.Key) || string.Equals(kv.Key, Name, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("manifest.json names a path it can't: " + Short(kv.Key));
                if (sha == null || !Hex.IsMatch(sha)) throw new InvalidDataException("manifest.json has a bad hash for " + Short(kv.Key));
                if (m.Files.ContainsKey(kv.Key)) throw new InvalidDataException("manifest.json names a file twice: " + Short(kv.Key));
                m.Files[kv.Key] = sha.ToUpperInvariant();
            }
            if (!m.Files.ContainsKey(SelfUpdate.ExeName)) throw new InvalidDataException("manifest.json has no " + SelfUpdate.ExeName);
            return m;
        }

        static string Short(string s) { return s.Length > 60 ? s.Substring(0, 60) + "..." : s; }
    }

    // What the applier needs from the system; tests pass a fake.
    internal interface IApplyHost
    {
        bool WaitForOld(int pid, string oldExe, int ms);   // false: still running, or it isn't the old launcher
        IApplyChild Start(string exe, string args);
        void Sleep(int ms);
        DateTime Now { get; }
    }

    internal interface IApplyChild
    {
        bool HasExited { get; }
        void Kill();
    }

    internal static class SelfUpdate
    {
        public const string ExeName = "CoopModLauncher.exe";
        public const string JournalName = ".update-pending.json";
        const string ClaimedName = ".update-rollback.json";
        const string DoneName = ".update-done.json";
        const int MaxEntries = 2000;
        const long MaxFileBytes = 100L * 1024 * 1024;
        const long MaxTotalBytes = 300L * 1024 * 1024;
        public const int WaitOldMs = 30000;
        public const int StartWatchMs = 60000;
        public static readonly TimeSpan JournalStale = TimeSpan.FromMinutes(2);
        static readonly Regex TopRx = new Regex(@"^[A-Za-z0-9][A-Za-z0-9._-]{0,79}\z");

        public static string StageDir(string install, string ver) { return Path.Combine(install, ".update-" + ver); }
        public static string OldDir(string install, string ver) { return Path.Combine(install, ".old-" + ver); }
        public static string FailedDir(string install, string ver) { return Path.Combine(install, ".failed-" + ver); }
        static string Under(string root, string rel) { return Path.Combine(root, rel.Replace('/', '\\')); }

        // ---------- checks ----------

        public static bool IsReparse(string path)
        {
            try { return (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0; }
            catch (FileNotFoundException) { return false; }
            catch (DirectoryNotFoundException) { return false; }
        }

        // The folder and every folder between it and rel's file must be real folders, not links.
        internal static void CheckNoLinks(string root, string rel)
        {
            string dir = root;
            if (Directory.Exists(dir) && IsReparse(dir)) throw new InvalidOperationException("a folder of the update is a link; not updating");
            var parts = rel.Split('/');
            for (int i = 0; i < parts.Length; i++)
            {
                dir = Path.Combine(dir, parts[i]);
                if ((Directory.Exists(dir) || File.Exists(dir)) && IsReparse(dir)) throw new InvalidOperationException(rel + " is a link; not updating");
            }
        }

        // The launcher's folder must take new files, or the player gets the release page instead.
        public static void CheckWritable(string install)
        {
            string probe = Path.Combine(install, ".update-write-test-" + Guid.NewGuid().ToString("N"));
            try
            {
                File.WriteAllBytes(probe, new byte[1]);
                File.Delete(probe);
            }
            catch (Exception)
            {
                throw new InvalidOperationException("The launcher can't change files in its own folder (" + install.TrimEnd('\\') +
                    "). Download the new version from the release page and unzip it into a folder you can write to.");
            }
        }

        // ---------- 1. stage ----------

        // Unpacks the checked zip into <install>\.update-<ver>\ and checks every file against its
        // manifest. zipSha is the hash Download checked against the signed list, held in memory:
        // the zip is hashed again through the same open stream it is read from (S176-6).
        // Returns the staged exe, and its hash from the checked manifest for StartApplier.
        // On any problem the staging folder is removed.
        public static string Stage(string zipPath, string zipSha, string ver, string install, string current, out string exeSha)
        {
            exeSha = null;
            var want = SemVer.Parse(ver);
            if (want == null || SemVer.Compare(want, SemVer.Parse(current)) <= 0) throw new InvalidOperationException("That version isn't newer than this launcher.");
            ver = SemVer.Text(want);
            string stage = StageDir(install, ver);
            try
            {
                exeSha = Unpack(zipPath, zipSha, ver, stage, install).Files[ExeName];
                return Path.Combine(stage, ExeName);
            }
            catch (Exception ex)
            {
                try { DeleteTree(stage); } catch (Exception) { }
                Log.Info("update " + ver + " not staged: " + ex.Message);
                if (ex is InvalidOperationException) throw;
                throw new InvalidOperationException("The update didn't unpack cleanly (" + ex.Message + "); not updating.");
            }
        }

        // Unpacks the checked zip into stage (made empty first) and checks every file against
        // its manifest for version ver. Also used by first-run setup (Setup.cs). Throws on any
        // problem; the caller removes stage.
        internal static ReleaseManifest Unpack(string zipPath, string zipSha, string ver, string stage, string install)
        {
            DeleteTree(stage);
            Directory.CreateDirectory(stage);
            if (IsReparse(stage)) throw new InvalidDataException("the staging folder is a link");
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            using (var fs = new FileStream(zipPath, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                string have;
                using (var sha = System.Security.Cryptography.SHA256.Create())
                    have = BitConverter.ToString(sha.ComputeHash(fs)).Replace("-", "");
                if (zipSha == null || !string.Equals(have, zipSha, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("the zip changed after its download was checked");
                fs.Position = 0;
                using (var zip = new ZipArchive(fs, ZipArchiveMode.Read, true))
                {
                    if (zip.Entries.Count > MaxEntries) throw new InvalidDataException("too many files");
                    string top = null;
                    long total = 0;
                    foreach (var e in zip.Entries) total += Math.Max(0, e.Length);
                    if (total > MaxTotalBytes) throw new InvalidDataException("too large unpacked");
                    long free = new DriveInfo(Path.GetPathRoot(Path.GetFullPath(install))).AvailableFreeSpace;
                    if (free < total + 64L * 1024 * 1024) throw new InvalidDataException("not enough free disk space");
                    total = 0;
                    foreach (var e in zip.Entries)
                    {
                        string name = e.FullName;
                        // Unix symlink entries carry S_IFLNK in the high bits of the external attributes.
                        if (((e.ExternalAttributes >> 16) & 0xF000) == 0xA000) throw new InvalidDataException("a link in the zip");
                        int slash = name.IndexOf('/');
                        if (name.IndexOf('\\') >= 0 || slash <= 0) throw new InvalidDataException("a file outside the top folder");
                        string t = name.Substring(0, slash);
                        if (top == null)
                        {
                            if (!TopRx.IsMatch(t)) throw new InvalidDataException("a bad top folder name");
                            top = t;
                        }
                        else if (!string.Equals(t, top, StringComparison.Ordinal)) throw new InvalidDataException("two top folders");
                        string rel = name.Substring(slash + 1);
                        if (rel.Length == 0) continue;
                        if (rel.EndsWith("/"))
                        {
                            if (!ReleaseManifest.PathOk(rel.TrimEnd('/')) || e.Length != 0) throw new InvalidDataException("a bad folder entry");
                            continue;
                        }
                        if (!ReleaseManifest.PathOk(rel)) throw new InvalidDataException("a file name it can't take: " + (rel.Length > 60 ? rel.Substring(0, 60) : rel));
                        if (!seen.Add(rel)) throw new InvalidDataException("two files with the same name");
                        string dest = Under(stage, rel);
                        if (!Path.GetFullPath(dest).StartsWith(Path.GetFullPath(stage) + "\\", StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("a file outside the staging folder");
                        Directory.CreateDirectory(Path.GetDirectoryName(dest));
                        CheckNoLinks(stage, rel);
                        using (var src = e.Open())
                        using (var o = new FileStream(dest, FileMode.CreateNew, FileAccess.Write))
                        {
                            var buf = new byte[81920];
                            long n = 0;
                            int r;
                            while ((r = src.Read(buf, 0, buf.Length)) > 0)
                            {
                                n += r;
                                total += r;
                                if (n > MaxFileBytes || total > MaxTotalBytes) throw new InvalidDataException("too large unpacked");
                                o.Write(buf, 0, r);
                            }
                            o.Flush(true);   // on disk before the swap, so a power cut can't leave zeros
                        }
                    }
                }
            }
            return CheckStaged(stage, ver, seen);
        }

        // The staged files are exactly the manifest's, with its hashes, for this version.
        static ReleaseManifest CheckStaged(string stage, string ver, ICollection<string> present)
        {
            string mp = Path.Combine(stage, ReleaseManifest.Name);
            if (!File.Exists(mp) || new FileInfo(mp).Length > ReleaseManifest.MaxBytes) throw new InvalidDataException("no manifest.json");
            var man = ReleaseManifest.Parse(File.ReadAllBytes(mp));
            if (man.Version != ver) throw new InvalidDataException("manifest.json is for " + man.Version + ", not " + ver);
            foreach (var rel in present)
                if (!string.Equals(rel, ReleaseManifest.Name, StringComparison.OrdinalIgnoreCase) && !man.Files.ContainsKey(rel))
                    throw new InvalidDataException("a file manifest.json doesn't list: " + rel);
            foreach (var kv in man.Files)
            {
                string f = Under(stage, kv.Key);
                if (!File.Exists(f)) throw new InvalidDataException("a file manifest.json lists is missing: " + kv.Key);
                if (ModInstaller.FileSha256(f) != kv.Value) throw new InvalidDataException(kv.Key + " doesn't match manifest.json");
            }
            string fv = FileVersionInfo.GetVersionInfo(Path.Combine(stage, ExeName)).FileVersion;
            if (fv != ver + ".0") throw new InvalidDataException("the new launcher says it is version " + (fv ?? "none"));
            return man;
        }

        // Re-hash the staged exe right before it runs, against the hash Stage checked (held in
        // memory, not re-read from the staging folder).
        public static void StartApplier(string install, string ver, int pid, string exeSha)
        {
            string stage = StageDir(install, ver);
            string exe = Path.Combine(stage, ExeName);
            if (IsReparse(stage) || exeSha == null || !string.Equals(ModInstaller.FileSha256(exe), exeSha, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("The staged update changed before it could run; not updating.");
            var psi = new ProcessStartInfo(exe, "--apply-update --wait-pid " + pid.ToString(CultureInfo.InvariantCulture))
            {
                UseShellExecute = false,
                WorkingDirectory = install,   // not the staging folder, so Confirm can remove it
            };
            Process.Start(psi).Dispose();
            Log.Info("update " + ver + ": applier started");
        }

        // ---------- the journal: versions only ----------

        internal sealed class Journal
        {
            public string from, to, phase;
            public long time;
        }

        static void WriteJournal(string install, Journal j)
        {
            string path = Path.Combine(install, JournalName), tmp = path + ".tmp";
            File.WriteAllText(tmp, new JavaScriptSerializer().Serialize(j), new UTF8Encoding(false));
            if (File.Exists(path)) File.Replace(tmp, path, null, true);
            else File.Move(tmp, path);
        }

        // Strict: two versions, a known phase, a time in range. Anything else is null.
        static Journal ReadJournal(string path)
        {
            try
            {
                if (!File.Exists(path) || new FileInfo(path).Length > 4096) return null;
                var j = new JavaScriptSerializer().Deserialize<Journal>(File.ReadAllText(path, Encoding.UTF8));
                if (j == null || SemVer.Parse(j.from) == null || SemVer.Parse(j.to) == null) return null;
                if (j.phase != "moving" && j.phase != "started") return null;
                if (j.time < 0 || j.time > DateTime.MaxValue.Ticks) return null;
                j.from = SemVer.Text(SemVer.Parse(j.from));
                j.to = SemVer.Text(SemVer.Parse(j.to));
                return j;
            }
            catch (Exception) { return null; }
        }

        public static bool HasJournal(string install)
        {
            return File.Exists(Path.Combine(install, JournalName)) || File.Exists(Path.Combine(install, ClaimedName));
        }

        // ---------- 2-3. apply ----------

        static string FileVersionOf(string exe)
        {
            try
            {
                string fv = FileVersionInfo.GetVersionInfo(exe).FileVersion;
                if (fv != null && fv.EndsWith(".0")) fv = fv.Substring(0, fv.Length - 2);
                var v = SemVer.Parse(fv);
                return v == null ? null : SemVer.Text(v);
            }
            catch (Exception) { return null; }
        }

        // Run by the staged exe. selfDir is its own folder; version its own build's.
        // Returns "applied", "rolled back", "refused" (nothing changed; the old launcher was
        // restarted) or "left for the next start" (the rollback failed; the restarted launcher
        // runs it). Throws, changing and restarting nothing, while the old launcher still runs,
        // when this isn't a staged update, or when another update is in progress.
        public static string Apply(string selfDir, string version, int waitPid, IApplyHost host)
        {
            selfDir = Path.GetFullPath(selfDir).TrimEnd('\\');
            string install = Path.GetDirectoryName(selfDir);
            string to = SemVer.Text(SemVer.Parse(version));
            if (!string.Equals(Path.GetFileName(selfDir), ".update-" + to, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("this launcher isn't a staged update");
            string oldExe = Path.Combine(install, ExeName);
            if (!File.Exists(oldExe)) throw new InvalidOperationException("no launcher to update next to the staged one");
            if (!host.WaitForOld(waitPid, oldExe, WaitOldMs)) throw new InvalidOperationException("the old launcher didn't close");   // still running: nothing to restart
            if (HasJournal(install)) throw new InvalidOperationException("another update is in progress");   // that update restarts a launcher
            // The old launcher has closed. From here, whatever happens, a launcher starts again.
            string from = null;
            try
            {
                from = FileVersionOf(oldExe);
                if (from == null) throw new InvalidOperationException("the old launcher's version can't be read");
                if (SemVer.Compare(SemVer.Parse(to), SemVer.Parse(from)) <= 0) throw new InvalidOperationException("not newer than the launcher it would replace");
                var newMan = CheckStaged(selfDir, to, new List<string>(new[] { ReleaseManifest.Name }));
                ReleaseManifest oldMan = null;
                try
                {
                    string om = Path.Combine(install, ReleaseManifest.Name);
                    if (File.Exists(om)) oldMan = ReleaseManifest.Parse(File.ReadAllBytes(om));
                }
                catch (Exception ex) { Log.Info("old manifest.json not used: " + ex.Message); }
                Swap(install, from, to, newMan, oldMan, SwapFailAfter);
            }
            catch (Exception ex)
            {
                // A refusal (nothing changed) or a move that failed part way (S176-4).
                Log.Info("update to " + to + " stopped: " + ex.Message);
                string result = HasJournal(install) ? UndoAfterFailure(install) : "refused";
                RestartOld(host, oldExe, to);
                return result;
            }
            IApplyChild child = null;
            string why = null;
            try { child = host.Start(oldExe, "--updated-from " + from); }
            catch (Exception ex) { why = "it didn't start (" + ex.Message + ")"; }
            var deadline = host.Now.AddMilliseconds(StartWatchMs);
            while (why == null)
            {
                if (!File.Exists(Path.Combine(install, JournalName))) { Log.Info("update " + from + " -> " + to + " confirmed"); return "applied"; }
                if (child.HasExited) why = "it closed before its window came up";
                else if (host.Now > deadline) why = "its window didn't come up within " + (StartWatchMs / 1000) + " s";
                else host.Sleep(250);
            }
            // Claim the journal so the new launcher can't confirm while this rolls back.
            try { File.Move(Path.Combine(install, JournalName), Path.Combine(install, ClaimedName)); }
            catch (FileNotFoundException) { return "applied"; }
            Log.Info("update " + from + " -> " + to + " failed: " + why);
            if (child != null) try { child.Kill(); } catch (Exception) { }
            string undone = UndoAfterFailure(install);
            RestartOld(host, oldExe, to);
            return undone;
        }

        // Test hooks: Swap, and the rollback after a failure, throw after this many moves, as a
        // failed move would (-1: never).
        internal static int SwapFailAfter = -1, RollbackFailAfter = -1;

        // Rolls back; if that fails too, the journal stays for the next start, which the
        // restarted launcher runs at once (--update-failed).
        static string UndoAfterFailure(string install)
        {
            try
            {
                string jp = Path.Combine(install, JournalName);
                if (File.Exists(jp)) File.Move(jp, Path.Combine(install, ClaimedName));
                Rollback(install, RollbackFailAfter);
                return "rolled back";
            }
            catch (Exception ex)
            {
                Log.Info("rollback left for the next start: " + ex.Message);
                // If it stopped between the exe's two renames, no launcher is in place to start or
                // to finish the rollback later: copy the old exe back (a copy, not the move that
                // failed). The rollback then finds the exe in place and leaves it.
                try
                {
                    string exe = Path.Combine(install, ExeName);
                    var j = ReadJournal(Path.Combine(install, ClaimedName)) ?? ReadJournal(Path.Combine(install, JournalName));
                    string old = j == null ? null : OldDir(install, j.from);
                    if (!File.Exists(exe) && old != null && !IsReparse(old) && File.Exists(Path.Combine(old, ExeName)))
                        CopyDurable(Path.Combine(old, ExeName), exe);
                }
                catch (Exception cex) { Log.Info("old launcher not copied back: " + cex.Message); }
                return "left for the next start";
            }
        }

        // Copies to a temp name, flushes it to disk and compares it byte for byte before the
        // rename, so a power cut leaves either no exe or the whole one, never a zero-filled one.
        static void CopyDurable(string src, string dst)
        {
            string tmp = dst + ".copy-tmp";
            File.Delete(tmp);
            try
            {
                using (var i = new FileStream(src, FileMode.Open, FileAccess.Read, FileShare.Read))
                using (var o = new FileStream(tmp, FileMode.CreateNew, FileAccess.Write))
                {
                    i.CopyTo(o);
                    o.Flush(true);
                }
                if (!SameBytes(src, tmp)) throw new IOException("the copy doesn't match the old launcher");
                File.Move(tmp, dst);
            }
            finally { File.Delete(tmp); }
        }

        // Starts whatever launcher is in place, so the player is never left with none running.
        static void RestartOld(IApplyHost host, string exe, string to)
        {
            if (!File.Exists(exe)) { Log.Info("no launcher in place to restart"); return; }
            try { host.Start(exe, "--update-failed " + to); }
            catch (Exception ex) { Log.Info("old launcher not restarted: " + ex.Message); }
        }

        // Moves the old files aside and the new ones in, journaled. failAfter (tests) throws
        // after that many moves, to stand for a crash.
        internal static void Swap(string install, string from, string to, ReleaseManifest newMan, ReleaseManifest oldMan, int failAfter)
        {
            string stage = StageDir(install, to), old = OldDir(install, from);
            DeleteTree(old);
            DeleteTree(FailedDir(install, to));
            var aside = new List<string>();
            var both = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            both.Add(ExeName);
            if (oldMan != null) foreach (var k in oldMan.Files.Keys) if (both.Add(k)) aside.Add(k);
            foreach (var k in newMan.Files.Keys) if (both.Add(k)) aside.Add(k);
            aside.Add(ReleaseManifest.Name);
            // The exe goes aside last and the new one comes in first: the exe slot is empty only
            // between those two adjacent renames, so a start after a crash nearly always finds one.
            aside.Add(ExeName);
            var placing = new List<string> { ExeName };
            foreach (var k in newMan.Files.Keys) if (!string.Equals(k, ExeName, StringComparison.OrdinalIgnoreCase)) placing.Add(k);
            foreach (var rel in aside) { CheckNoLinks(install, rel); CheckNoLinks(stage, rel); }

            WriteJournal(install, new Journal { from = from, to = to, phase = "moving", time = DateTime.UtcNow.Ticks });
            int moves = 0;
            Action step = () => { if (failAfter >= 0 && moves++ >= failAfter) throw new IOException("test crash"); };
            foreach (var rel in aside)
            {
                string src = Under(install, rel);
                if (!File.Exists(src)) continue;
                step();
                MoveFile(src, Under(old, rel));
            }
            foreach (var rel in placing)
            {
                step();
                MoveFile(Under(stage, rel), Under(install, rel));
            }
            step();
            // Copied, not moved: the staged manifest tells a rollback which files are new.
            File.Copy(Path.Combine(stage, ReleaseManifest.Name), Path.Combine(install, ReleaseManifest.Name), false);
            WriteJournal(install, new Journal { from = from, to = to, phase = "started", time = DateTime.UtcNow.Ticks });
            Log.Info("update " + from + " -> " + to + ": files moved");
        }

        // A file held open for a moment (antivirus, a sync tool) gets about 2 s to let go.
        static void MoveFile(string src, string dst)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(dst));
            for (int i = 0; ; i++)
            {
                try
                {
                    File.Move(src, dst);
                    return;
                }
                catch (FileNotFoundException) { throw; }
                catch (DirectoryNotFoundException) { throw; }
                catch (IOException) { if (i >= 9 || File.Exists(dst)) throw; }
                catch (UnauthorizedAccessException) { if (i >= 9) throw; }
                Thread.Sleep(200);
            }
        }

        // Puts the old files back. Safe to run again after a crash at any point: a new file
        // is moved out only if it was placed (gone from staging) and not moved out before.
        public static void Rollback(string install, int failAfter)
        {
            var j = ReadJournal(Path.Combine(install, ClaimedName)) ?? ReadJournal(Path.Combine(install, JournalName));
            if (j == null) throw new InvalidOperationException("the update journal can't be read");
            string stage = StageDir(install, j.to), old = OldDir(install, j.from), failed = FailedDir(install, j.to);
            int moves = 0;
            Action step = () => { if (failAfter >= 0 && moves++ >= failAfter) throw new IOException("test crash"); };
            string sm = Path.Combine(stage, ReleaseManifest.Name), im = Path.Combine(install, ReleaseManifest.Name);
            // A new file is moved out only if it was placed (gone from staging) and not moved out before.
            Action<string> moveOut = rel =>
            {
                CheckNoLinks(install, rel);
                string placed = Under(install, rel);
                if (File.Exists(Under(stage, rel)) || !File.Exists(placed) || File.Exists(Under(failed, rel))) return;
                step();
                MoveFile(placed, Under(failed, rel));
            };
            // An old file goes back only where nothing is in its place.
            Action<string> putBack = rel =>
            {
                CheckNoLinks(install, rel);
                string back = Under(install, rel);
                if (!File.Exists(Under(old, rel)) || File.Exists(back)) return;
                step();
                MoveFile(Under(old, rel), back);
            };
            if (Directory.Exists(old) && IsReparse(old)) throw new InvalidOperationException("the old files' folder is a link");
            // The exe first, out and straight back in, so the slot is empty only between the two.
            if (File.Exists(sm)) moveOut(ExeName);
            putBack(ExeName);
            if (File.Exists(sm))
            {
                var newMan = ReleaseManifest.Parse(File.ReadAllBytes(sm));
                foreach (var rel in newMan.Files.Keys)
                    if (!string.Equals(rel, ExeName, StringComparison.OrdinalIgnoreCase)) moveOut(rel);
                if (File.Exists(im) && !File.Exists(Path.Combine(failed, ReleaseManifest.Name)) && SameBytes(sm, im))
                {
                    step();
                    MoveFile(im, Path.Combine(failed, ReleaseManifest.Name));
                }
            }
            if (Directory.Exists(old))
                foreach (var rel in FilesUnder(old, ""))
                    if (ReleaseManifest.PathOk(rel)) putBack(rel);
            File.Delete(Path.Combine(install, JournalName));
            File.Delete(Path.Combine(install, ClaimedName));
            Log.Info("update " + j.from + " -> " + j.to + " rolled back");
        }

        static bool SameBytes(string a, string b)
        {
            var x = File.ReadAllBytes(a);
            var y = File.ReadAllBytes(b);
            if (x.Length != y.Length) return false;
            for (int i = 0; i < x.Length; i++) if (x[i] != y[i]) return false;
            return true;
        }

        // Relative paths ("/"-separated) of the files under root; never enters a link.
        static List<string> FilesUnder(string root, string prefix)
        {
            var list = new List<string>();
            string dir = prefix.Length == 0 ? root : Under(root, prefix);
            foreach (var f in Directory.GetFiles(dir))
            {
                if (IsReparse(f)) continue;
                list.Add((prefix.Length == 0 ? "" : prefix + "/") + Path.GetFileName(f));
            }
            foreach (var d in Directory.GetDirectories(dir))
            {
                if (IsReparse(d)) continue;
                list.AddRange(FilesUnder(root, (prefix.Length == 0 ? "" : prefix + "/") + Path.GetFileName(d)));
            }
            return list;
        }

        // Deletes a folder without ever following a link inside it: a link is removed, not entered.
        public static void DeleteTree(string path)
        {
            if (File.Exists(path)) { File.SetAttributes(path, FileAttributes.Normal); File.Delete(path); return; }
            if (!Directory.Exists(path)) return;
            if (IsReparse(path)) { Directory.Delete(path, false); return; }
            foreach (var f in Directory.GetFiles(path))
            {
                File.SetAttributes(f, FileAttributes.Normal);
                File.Delete(f);
            }
            foreach (var d in Directory.GetDirectories(path))
            {
                if (IsReparse(d)) Directory.Delete(d, false);
                else DeleteTree(d);
            }
            Directory.Delete(path, false);
        }

        static void TryDelete(string path)
        {
            try { DeleteTree(path); }
            catch (Exception ex) { Log.Info("not removed yet: " + Path.GetFileName(path) + ": " + ex.Message); }
        }

        // ---------- the new launcher: confirm and clean up ----------

        // Called once the new launcher's page has loaded. True if this start finished an update.
        public static bool Confirm(string install, string version, string dataDir)
        {
            string path = Path.Combine(install, JournalName);
            var j = ReadJournal(path);
            if (j == null || j.phase != "started" || j.to != SemVer.Text(SemVer.Parse(version))) return false;
            try { File.Move(path, Path.Combine(install, DoneName)); }
            catch (Exception) { return false; }   // the applier claimed it first: it is rolling back
            File.Delete(Path.Combine(install, DoneName));
            Log.Info("update " + j.from + " -> " + j.to + " confirmed");
            TryDelete(OldDir(install, j.from));
            TryDelete(StageDir(install, j.to));
            TryDelete(Path.Combine(dataDir, "updates", j.to));
            return true;
        }

        // On a plain start: what the last update left. "busy" (an update is running now),
        // "rolled back" (a stale journal was undone; the caller restarts the old launcher)
        // or "ok". Leftover update folders are removed.
        // A stamp from the future (a wrong clock, or a crafted file) counts as stale (S176-5).
        static bool Fresh(DateTime stamp, DateTime now)
        {
            var age = now - stamp;
            return age < JournalStale && age > TimeSpan.FromMinutes(-1);
        }

        // force: the applier gave up (the launcher was started with --update-failed), so an
        // update journal still there is rolled back now, not waited for.
        public static string OnStart(string install, string dataDir, DateTime now, bool force)
        {
            string jp = Path.Combine(install, JournalName), cp = Path.Combine(install, ClaimedName);
            if (File.Exists(jp) || File.Exists(cp))
            {
                var j = ReadJournal(cp) ?? ReadJournal(jp);
                if (j == null)
                {
                    // Written by temp file and rename, so this is damage, not an update in progress.
                    // Once it is old, it is set aside so the launcher can start; nothing is moved.
                    string bad = File.Exists(cp) ? cp : jp;
                    if (!force && Fresh(File.GetLastWriteTimeUtc(bad), now)) return "busy";
                    Log.Info("update journal unreadable; set aside as .update-unreadable.json");
                    File.Copy(bad, Path.Combine(install, ".update-unreadable.json"), true);
                    File.Delete(jp);
                    File.Delete(cp);
                    return "ok";
                }
                if (!force && Fresh(new DateTime(j.time, DateTimeKind.Utc), now)) return "busy";
                Rollback(install, -1);
                TryDelete(Path.Combine(dataDir, "updates", j.to));
                return "rolled back";
            }
            foreach (var d in Directory.GetDirectories(install, ".*"))
            {
                string n = Path.GetFileName(d);
                bool ours = n.StartsWith(".old-") || n.StartsWith(".failed-") || n.StartsWith(".update-");
                if (!ours) continue;
                // A staged update younger than 10 minutes may be about to run.
                if (n.StartsWith(".update-") && now - Directory.GetLastWriteTimeUtc(d) < TimeSpan.FromMinutes(10)) continue;
                TryDelete(d);
            }
            // A copy-back cut short by a crash (CopyDurable); the real exe is never renamed onto it.
            try { File.Delete(Path.Combine(install, ExeName + ".copy-tmp")); } catch (Exception) { }
            return "ok";
        }

        // ---------- 4. co-op in each game ----------

        // For each found co-op game: an older co-op install is updated with this launcher's
        // installer (its own pins); others are reported as they are. Never installs fresh.
        public static List<Dictionary<string, object>> ReapplyCoop(IEnumerable<FoundGame> games, ModInstaller mod)
        {
            var list = new List<Dictionary<string, object>>();
            foreach (var g in games)
            {
                if (g == null || !g.Usable || !g.Spec.CoopReady) continue;
                var o = new Dictionary<string, object> { { "game", g.Spec.Key }, { "title", g.Spec.Title } };
                try
                {
                    string why = mod.Unavailable;
                    if (why != null) { o["result"] = "skipped"; o["message"] = "No co-op installer in this launcher: " + why + "."; list.Add(o); continue; }
                    string state = mod.Status(g)["state"] as string;
                    if (state == ModInstaller.StateNotInstalled) continue;
                    if (state == ModInstaller.StateOutdated)
                    {
                        mod.Act(g, "update");
                        o["result"] = "updated";
                    }
                    else if (state == ModInstaller.StateInstalled) o["result"] = "current";
                    else { o["result"] = "waiting"; o["message"] = g.Spec.Title + " was updated. Co-op waits for a version made for this game update."; }
                }
                catch (Exception ex)
                {
                    o["result"] = "failed";
                    o["message"] = ex.Message;
                }
                Log.Info(g.Spec.Key + ": co-op after the launcher update: " + o["result"]);
                list.Add(o);
            }
            return list;
        }
    }

    // The real system for Apply().
    internal sealed class RealApplyHost : IApplyHost
    {
        public DateTime Now { get { return DateTime.UtcNow; } }
        public void Sleep(int ms) { Thread.Sleep(ms); }

        public bool WaitForOld(int pid, string oldExe, int ms)
        {
            Process p;
            try { p = Process.GetProcessById(pid); }
            catch (ArgumentException) { return true; }   // already gone
            using (p)
            {
                string path;
                try { path = p.MainModule.FileName; }
                catch (Exception) { return p.HasExited; }
                if (!string.Equals(Path.GetFullPath(path), Path.GetFullPath(oldExe), StringComparison.OrdinalIgnoreCase)) return false;
                return p.WaitForExit(ms);
            }
        }

        public IApplyChild Start(string exe, string args)
        {
            var p = Process.Start(new ProcessStartInfo(exe, args) { UseShellExecute = false, WorkingDirectory = Path.GetDirectoryName(exe) });
            return new Child(p);
        }

        sealed class Child : IApplyChild
        {
            readonly Process _p;
            public Child(Process p) { _p = p; }
            public bool HasExited { get { return _p.HasExited; } }
            public void Kill() { if (!_p.HasExited) { _p.Kill(); _p.WaitForExit(5000); } }
        }
    }
}
