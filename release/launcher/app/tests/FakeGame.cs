// A fake game exe for the install tests: some bytes standing in for the exe, then a
// zip with main.lua and the game's asset folder, plus mod/version.txt when the fake
// mod is in. Shared by the tests, FakeEngine and FakeInjector.cs. Never a real game file.
using System;
using System.IO;
using System.IO.Compression;
using System.Text;

namespace CoopLauncher
{
    internal static class FakeGame
    {
        public const string Vanilla = "print('vanilla')";
        public const string Updated = "print('vanilla, game update')";

        public static void Write(string path, string modVersion, bool gameUpdated)
        {
            var ms = new MemoryStream();
            var prefix = new byte[4096];
            new Random(7).NextBytes(prefix);
            prefix[0] = (byte)'M';
            prefix[1] = (byte)'Z';
            ms.Write(prefix, 0, prefix.Length);
            var zipBytes = new MemoryStream();
            using (var z = new ZipArchive(zipBytes, ZipArchiveMode.Create, true))
            {
                Entry(z, "main.lua", gameUpdated ? Updated : Vanilla);
                Entry(z, "_assets/kr1-desktop/x.txt", "asset");
                if (modVersion != null) Entry(z, "mod/version.txt", modVersion);
            }
            zipBytes.Position = 0;
            zipBytes.CopyTo(ms);
            File.WriteAllBytes(path, ms.ToArray());
        }

        static void Entry(ZipArchive z, string name, string text)
        {
            using (var w = new StreamWriter(z.CreateEntry(name).Open(), new UTF8Encoding(false))) w.Write(text);
        }

        // Returns the installed mod version (null if none) and whether main.lua is the updated one.
        public static string Read(string path, out bool gameUpdated)
        {
            using (var z = new FusedZip(path))
            {
                gameUpdated = Encoding.UTF8.GetString(z.Read("main.lua")) == Updated;
                var v = z.Find("mod/version.txt");
                return v == null ? null : Encoding.UTF8.GetString(z.Read(v));
            }
        }
    }
}
