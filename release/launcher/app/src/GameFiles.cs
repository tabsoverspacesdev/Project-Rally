// KR1's save folder, the safe file writer for it, and the "a game this launcher started still
// runs" watch. Used by the Friends panel's invite ticket (TASK-313 R4) and the Steam helper (R6).
using System;
using System.IO;
using System.Runtime.InteropServices;

namespace CoopLauncher
{
    internal static class GameFiles
    {
        // KR1's save folder, from the launcher's own constant (H2.2).
        public static string SaveFolder()
        {
#if RIG_SHOTS
            if (AppInfo.RigShotsSaveFolder != null) return AppInfo.RigShotsSaveFolder;
#endif
            var kr1 = GameSpec.ByKey("kr1");
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), kr1.SaveIdentity);
        }

        [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool MoveFileExW(string from, string to, int flags);
        const int MOVEFILE_REPLACE_EXISTING = 0x1, MOVEFILE_WRITE_THROUGH = 0x8;

        // Writes <save folder>\<name> (H2.3): a create-new random temp file in the same folder,
        // flushed, then renamed over the name. The folder must exist and be a plain folder.
        public static void ReplaceFile(string saveFolder, string fileName, byte[] data)
        {
            if (!Directory.Exists(saveFolder) || SelfUpdate.IsReparse(saveFolder)) throw new InvalidOperationException("The game's save folder isn't there or is a link.");
            var rnd = new byte[8];
            using (var rng = System.Security.Cryptography.RandomNumberGenerator.Create()) rng.GetBytes(rnd);
            string tmp = Path.Combine(saveFolder, fileName + "." + BitConverter.ToString(rnd).Replace("-", "").ToLowerInvariant() + ".tmp");
            try
            {
                using (var f = new FileStream(tmp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    f.Write(data, 0, data.Length);
                    f.Flush(true);
                }
                // The rename replaces whatever is at the name (a file, a link to a file, a hard
                // link) and never writes into it; a folder there makes it fail.
                if (!MoveFileExW(tmp, Path.Combine(saveFolder, fileName), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
                    throw new IOException("Couldn't replace " + fileName + " (error " + Marshal.GetLastWin32Error() + ").");
                tmp = null;
            }
            finally
            {
                if (tmp != null) try { File.Delete(tmp); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            }
        }
    }

    // "A game this launcher started still runs". Started() on Play; then running while the
    // process is seen. If it never shows up within StartGraceS, or once it has gone, it counts
    // as ended until the next Play. Thread-safe.
    internal sealed class GameWatch
    {
        public const int StartGraceS = 180;
        // isRunning is never called under _lock: it takes the launcher's _sync, and Play holds
        // _sync when it calls Started (WARDEN-201 round 3, item 1: one lock order).
        readonly object _lock = new object();
        long _startedAt = -1;
        long _gen;          // bumped by Started: a check that began before it doesn't end the new start
        bool _seen;

        public void Started(long now) { lock (_lock) { _startedAt = now; _seen = false; _gen++; } }

        public bool Running(long now, Func<bool> isRunning)
        {
            long gen;
            lock (_lock) { if (_startedAt < 0) return false; gen = _gen; }
            bool r;
            try { r = isRunning(); }
            catch (Exception) { r = false; }
            lock (_lock)
            {
                if (gen != _gen) return r;   // Play started again meanwhile; that start decides next time
                if (_startedAt < 0) return false;
                if (r) { _seen = true; return true; }
                if (_seen || now - _startedAt > StartGraceS || now < _startedAt) { _startedAt = -1; _seen = false; }
                return false;
            }
        }

        // Started and not yet ended: starting (not seen yet) or running. The Steam helper stays
        // stopped for all of it (TASK-313 R6).
        public bool Active(long now, Func<bool> isRunning)
        {
            Running(now, isRunning);
            lock (_lock) return _startedAt >= 0;
        }
    }
}
