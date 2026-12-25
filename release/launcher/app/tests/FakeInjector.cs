// The stand-in old launcher of the self-update tests (file version 0.0.0). It once stood
// in for the Python injector, with the same command line:
//   FakeInjector.exe <exe>            install / update
//   FakeInjector.exe <exe> --status   one JSON line
//   FakeInjector.exe <exe> --remove   back to vanilla
// It only ever opens the file it is given, and refuses anything not under the temp
// folder, so a mistake can't reach a real game. Behaviour is set by files in the fake
// game folder:
//   fake_mod_version   the mod version this "injector" carries (default 2)
//   fake_fail_<act>    <act> fails with an ERROR line and exit 1 (act: install, remove);
//                      for status, state "error" with a detail, exit 1
//   fake_lie_<act>     <act> exits 0 without changing the file
//   fake_hang          sleeps until killed
//   fake_hang_child    starts a child (FakeInjector.exe --sleep-child <dir>\child.pid) that
//                      keeps the output pipes open, then sleeps until killed
// Every call's arguments are appended to fake_calls.txt.
using System;
using System.Diagnostics;
using System.IO;
using System.Threading;

namespace CoopLauncher
{
    internal static class FakeInjector
    {
        static int Main(string[] args)
        {
            if (args.Length == 2 && args[0] == "--sleep-child")
            {
                File.WriteAllText(args[1], Process.GetCurrentProcess().Id.ToString());
                Thread.Sleep(Timeout.Infinite);
            }
            if (args.Length < 1 || args.Length > 2) { Console.WriteLine("ERROR: usage: <exe> [--status|--remove]"); return 2; }
            string exe = Path.GetFullPath(args[0]);
            string temp = Path.GetFullPath(Path.GetTempPath());
            if (!exe.StartsWith(temp, StringComparison.OrdinalIgnoreCase)) { Console.WriteLine("ERROR: fake injector only works under the temp folder"); return 3; }
            string dir = Path.GetDirectoryName(exe);
            File.AppendAllText(Path.Combine(dir, "fake_calls.txt"), string.Join("|", args) + "\n");
            string flag = args.Length == 2 ? args[1] : null;
            string act = flag == null ? "install" : flag == "--status" ? "status" : flag == "--remove" ? "remove" : null;
            if (act == null) { Console.WriteLine("ERROR: unknown option " + flag); return 2; }
            if (File.Exists(Path.Combine(dir, "fake_hang"))) Thread.Sleep(Timeout.Infinite);
            if (File.Exists(Path.Combine(dir, "fake_hang_child")))
            {
                string self = Process.GetCurrentProcess().MainModule.FileName;
                // UseShellExecute false: the child inherits this process's (redirected) output.
                Process.Start(new ProcessStartInfo(self, "--sleep-child \"" + Path.Combine(dir, "child.pid") + "\"") { UseShellExecute = false });
                Thread.Sleep(Timeout.Infinite);
            }
            if (File.Exists(Path.Combine(dir, "fake_fail_" + act)))
            {
                if (act == "status") { Console.WriteLine("{\"state\": \"error\", \"compatible\": false, \"detail\": \"fake status failure\"}"); return 1; }
                Console.WriteLine("working...");
                Console.WriteLine("ERROR: fake " + act + " failure");
                return 1;
            }
            if (!File.Exists(exe)) { Console.WriteLine("ERROR: no such file"); return 1; }

            string carried = File.Exists(Path.Combine(dir, "fake_mod_version")) ? File.ReadAllText(Path.Combine(dir, "fake_mod_version")).Trim() : "2";
            bool updated;
            string have = FakeGame.Read(exe, out updated);
            if (act == "status")
            {
                string state = have == null ? "not_installed" : have == carried ? "installed" : "out_of_date";
                Console.WriteLine("reading the game file");
                Console.WriteLine("{\"state\": \"" + state + "\", \"game\": \"kr1\", \"compatible\": " + (updated ? "false" : "true") +
                    ", \"vanilla_copy\": \"matches\", \"detail\": " + (updated ? "\"main.lua is from another game build\"" : "null") + "}");
                return 0;
            }
            if (File.Exists(Path.Combine(dir, "fake_lie_" + act))) { Console.WriteLine("SUCCESS (not really)"); return 0; }
            if (act == "install")
            {
                if (updated) { Console.WriteLine("ERROR: main.lua does not match; the game was updated"); return 1; }
                FakeGame.Write(exe, carried, false);
                Console.WriteLine("SUCCESS! Mod injected!");
                return 0;
            }
            if (have == null) { Console.WriteLine("ERROR: the mod is not installed"); return 1; }
            FakeGame.Write(exe, null, updated);
            Console.WriteLine("Restored the original game file.");
            return 0;
        }
    }
}
