// The launcher's pictures come from the player's own installed games, read at run
// time into a local cache (%LOCALAPPDATA%\<launcher>\art\<game>\<exe fingerprint>\).
// Nothing of the games is in the repo or the release. If a game's art can't be read,
// that game simply has none: there is no replacement art.
//
// Atlas frame rectangles live in `_assets/<root>/images/fullhd/<atlas>.lua`, LuaJIT
// bytecode returning a plain table. It is run in a bare state from the game's own
// lua51.dll with no libraries opened, so the chunk can only build a table
// (same method as release/launcher/fetch_art.py).
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Web.Script.Serialization;

namespace CoopLauncher
{
    internal sealed class ArtFrame
    {
        public string page;
        public int x, y, w, h, fw, fh, tl, tt, pw, ph;
    }

    internal sealed class GameArt
    {
        public string game;
        public string key;                  // cache folder name (exe fingerprint)
        public Dictionary<string, ArtFrame> frames = new Dictionary<string, ArtFrame>();
        public List<string> missing = new List<string>();
        public string font;                 // "fonts/ObelixPro.ttf" when the game has it, else null
        public int v;                       // cache layout; an older one is read again
    }

    internal static class Art
    {
        // The game's own title lettering (hero names): read from the exe, never shipped.
        public const string FontEntry = "_assets/all-desktop/fonts/ObelixPro.ttf";
        public const string FontFile = "fonts/ObelixPro.ttf";
        const int MaxFontBytes = 2 * 1024 * 1024;
        const int CacheVersion = 3;         // 2: the font is cached too; 3: the cloud frames (TASK-710)

        // Sprite id, atlas, frame names to try in order (the games name a few differently).
        // Keep in step with fetch_art.py WANTED and PLAN.md "Frames used".
        static readonly string[][] Wanted =
        {
            new[] { "map_bg", "screen_map", "map_background", "map_background_0001" },
            new[] { "panel", "view_options", "options_bg_notxt" },
            new[] { "panel_wide", "screen_slots", "main_options_bg_notxt" },
            new[] { "confirm", "screen_slots", "homeMenu_confirm_menu_0001" },
            new[] { "book", "screen_map", "levelSelect_background" },
            new[] { "button", "view_options", "options_button_bg_0001" },
            new[] { "button_hover", "view_options", "options_button_bg_0002" },
            new[] { "field", "view_options", "select_bg" },
            new[] { "combo", "view_options", "options_comboBox_0001" },
            new[] { "slider_bg", "view_options", "options_barBg" },
            new[] { "slider_fill", "view_options", "options_bar" },
            new[] { "close", "screen_map", "levelSelect_closeBtn_0001" },
            new[] { "close_hover", "screen_map", "levelSelect_closeBtn_0002" },
            new[] { "stars", "screen_map", "mapStarsContainer" },
            new[] { "hero", "gui_portraits", "heroPortrait_portraits_0001", "hero_portraits_0001" },
            new[] { "hero2", "gui_portraits", "heroPortrait_portraits_0002", "hero_portraits_0002" },
            // TASK-710: the map clouds, cut by WorldClouds for Home's missing continents (never sent
            // to the page as atlas frames). KR1 and Frontiers ship the same puff; Origins two wisps.
            new[] { "cloud", "screen_map_animations", "cloud", "ma_cloud_0001" },
            new[] { "cloud_kro_11", "screen_map", "map_background_0011" },
            new[] { "cloud_kro_12", "screen_map", "map_background_0012" },
        };
        // The Wanted ids that are cut, never served as frames.
        public static bool CloudId(string id) { return id == "cloud" || id == "cloud_kro_11" || id == "cloud_kro_12"; }

        const string FramesFile = "frames.json";

        public static string AtlasDir(GameSpec spec) { return "_assets/" + spec.AssetRoot + "/images/fullhd/"; }

        // Returns the cached art for this exe, extracting it on first use. Old cache
        // folders of the same game are removed. Throws if the art can't be read.
        public static GameArt Load(FoundGame g, string artRoot)
        {
            string gameDir = Path.Combine(artRoot, g.Spec.Key);
            string key = g.Fingerprint;
            string dir = Path.Combine(gameDir, key);
            string framesPath = Path.Combine(dir, FramesFile);
            var json = new JavaScriptSerializer();
            if (File.Exists(framesPath))
            {
                try
                {
                    var cached = json.Deserialize<GameArt>(File.ReadAllText(framesPath, Encoding.UTF8));
                    if (cached != null && cached.v == CacheVersion && cached.frames != null && cached.key == key && cached.game == g.Spec.Key && PagesPresent(cached, dir) &&
                        (cached.font == null || (cached.font == FontFile && File.Exists(Path.Combine(dir, "fonts", "ObelixPro.ttf")))))
                        return cached;
                }
                catch (Exception ex)
                {
                    Log.Info(g.Spec.Key + ": art cache unreadable, rebuilding: " + ex.Message);
                }
            }

            string tmp = dir + ".tmp";
            if (Directory.Exists(tmp)) Directory.Delete(tmp, true);
            Directory.CreateDirectory(tmp);
            var art = new GameArt { game = g.Spec.Key, key = key, v = CacheVersion };
            string lua = Path.Combine(g.Folder, "lua51.dll");
            using (var reader = new LuaAtlasReader(lua))
            using (var z = new FusedZip(g.Exe))
            {
                var atlases = new Dictionary<string, Dictionary<string, ArtFrame>>();
                foreach (var w in Wanted)
                {
                    string id = w[0], atlas = w[1];
                    Dictionary<string, ArtFrame> frames;
                    if (!atlases.TryGetValue(atlas, out frames))
                    {
                        string entry = AtlasDir(g.Spec) + atlas + ".lua";
                        frames = z.Find(entry) == null ? new Dictionary<string, ArtFrame>() : reader.Read(z.Read(entry), entry);
                        atlases[atlas] = frames;
                    }
                    ArtFrame f = null;
                    for (int i = 2; i < w.Length && f == null; i++) frames.TryGetValue(w[i], out f);
                    if (f == null) art.missing.Add(id);
                    else art.frames[id] = f;
                }
                var pages = new HashSet<string>();
                foreach (var f in art.frames.Values) pages.Add(f.page);
                foreach (var page in pages)
                {
                    if (!SafeName(page)) throw new InvalidDataException("odd atlas page name");
                    File.WriteAllBytes(Path.Combine(tmp, page), z.Read(AtlasDir(g.Spec) + page));
                }
                // The font is optional: without it the page uses a plain bold system font.
                var fe = z.Find(FontEntry);
                if (fe != null && fe.Size > 0 && fe.Size <= MaxFontBytes)
                {
                    byte[] ttf = z.Read(fe);
                    // TrueType (00 01 00 00) or OpenType ('OTTO') header only.
                    if (ttf.Length >= 4 && ((ttf[0] == 0 && ttf[1] == 1 && ttf[2] == 0 && ttf[3] == 0) || (ttf[0] == 'O' && ttf[1] == 'T' && ttf[2] == 'T' && ttf[3] == 'O')))
                    {
                        Directory.CreateDirectory(Path.Combine(tmp, "fonts"));
                        File.WriteAllBytes(Path.Combine(tmp, "fonts", "ObelixPro.ttf"), ttf);
                        art.font = FontFile;
                    }
                }
            }
            File.WriteAllText(Path.Combine(tmp, FramesFile), json.Serialize(art), new UTF8Encoding(false));
            if (Directory.Exists(dir)) Directory.Delete(dir, true);
            Directory.Move(tmp, dir);

            foreach (var old in Directory.GetDirectories(gameDir))
            {
                if (string.Equals(Path.GetFileName(old), key, StringComparison.OrdinalIgnoreCase)) continue;
                try { Directory.Delete(old, true); }
                catch (Exception ex) { Log.Info("could not remove old art cache: " + ex.Message); }
            }
            return art;
        }

        static bool PagesPresent(GameArt art, string dir)
        {
            foreach (var f in art.frames.Values)
                if (!SafeName(f.page) || !File.Exists(Path.Combine(dir, f.page))) return false;
            return true;
        }

        static bool SafeName(string name)
        {
            if (string.IsNullOrEmpty(name) || name.Length > 100) return false;
            foreach (char c in name)
                if (!(char.IsLetterOrDigit(c) || c == '_' || c == '-' || c == '.')) return false;
            return name.EndsWith(".png", StringComparison.OrdinalIgnoreCase) && !name.StartsWith(".");
        }
    }

    // Runs atlas chunks in a bare Lua state (no libraries opened) from the game's own
    // x64 lua51.dll, loaded by full path and unloaded again afterwards.
    // Bounds: only LuaJIT bytecode is taken (never text), a chunk is at most MaxChunkBytes,
    // the JIT is off and a count hook stops any chunk after MaxInstructions. After any
    // error the reader must be disposed, not reused.
    internal sealed class LuaAtlasReader : IDisposable
    {
        const int LUA_TSTRING = 4, LUA_TTABLE = 5;
        const int LUA_MASKCOUNT = 1 << 3;
        const int LUAJIT_MODE_ENGINE_OFF = 0;           // LUAJIT_MODE_ENGINE | LUAJIT_MODE_OFF
        public const int MaxChunkBytes = 8 * 1024 * 1024;
        public const int MaxInstructions = 50 * 1000 * 1000;  // the largest atlas needs far fewer
        static readonly byte[] BytecodeHeader = { 0x1B, 0x4C, 0x4A };   // ESC 'L' 'J'

        [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern IntPtr LoadLibraryExW(string path, IntPtr file, uint flags);
        [DllImport("kernel32", CharSet = CharSet.Ansi, ExactSpelling = true)]
        static extern IntPtr GetProcAddress(IntPtr module, string name);
        [DllImport("kernel32")]
        static extern bool FreeLibrary(IntPtr module);
        // The DLL's own folder for its dependencies, then System32. The launcher turns off the
        // default search of its own folder (Program.Main, S197-8), and these flags are the
        // documented way to search the loaded DLL's folder under that.
        const uint LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR = 0x100, LOAD_LIBRARY_SEARCH_SYSTEM32 = 0x800;

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate IntPtr NewState();
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int LoadBuffer(IntPtr L, byte[] buf, UIntPtr size, byte[] name);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int PCall(IntPtr L, int nargs, int nresults, int errfunc);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void SetTop(IntPtr L, int idx);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int TypeOf(IntPtr L, int idx);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void PushNil(IntPtr L);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int Next(IntPtr L, int idx);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate IntPtr ToLString(IntPtr L, int idx, out UIntPtr len);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate double ToNumber(IntPtr L, int idx);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void GetField(IntPtr L, int idx, byte[] k);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void RawGetI(IntPtr L, int idx, int n);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void Close(IntPtr L);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int SetMode(IntPtr L, int idx, int mode);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int SetHook(IntPtr L, IntPtr hook, int mask, int count);

        IntPtr _mod, _L;
        readonly LoadBuffer _load; readonly PCall _pcall; readonly SetTop _settop; readonly TypeOf _type;
        readonly PushNil _pushnil; readonly Next _next; readonly ToLString _tolstring; readonly ToNumber _tonumber;
        readonly GetField _getfield; readonly RawGetI _rawgeti; readonly Close _close;

        public LuaAtlasReader(string dllPath)
        {
            if (!File.Exists(dllPath)) throw new FileNotFoundException("the game has no lua51.dll");
            _mod = LoadLibraryExW(Path.GetFullPath(dllPath), IntPtr.Zero, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
            if (_mod == IntPtr.Zero) throw new InvalidOperationException("cannot load the game's lua51.dll (error " + Marshal.GetLastWin32Error() + ")");
            try
            {
                var newstate = Fn<NewState>("luaL_newstate");
                _load = Fn<LoadBuffer>("luaL_loadbuffer");
                _pcall = Fn<PCall>("lua_pcall");
                _settop = Fn<SetTop>("lua_settop");
                _type = Fn<TypeOf>("lua_type");
                _pushnil = Fn<PushNil>("lua_pushnil");
                _next = Fn<Next>("lua_next");
                _tolstring = Fn<ToLString>("lua_tolstring");
                _tonumber = Fn<ToNumber>("lua_tonumber");
                _getfield = Fn<GetField>("lua_getfield");
                _rawgeti = Fn<RawGetI>("lua_rawgeti");
                _close = Fn<Close>("lua_close");
                var setmode = Fn<SetMode>("luaJIT_setmode");
                var sethook = Fn<SetHook>("lua_sethook");
                // The hook is lua_error itself (native, so no managed code runs inside the
                // Lua VM): after MaxInstructions it raises an error that lua_pcall catches.
                IntPtr luaError = GetProcAddress(_mod, "lua_error");
                if (luaError == IntPtr.Zero) throw new InvalidOperationException("lua51.dll has no lua_error");
                _L = newstate();
                if (_L == IntPtr.Zero) throw new InvalidOperationException("luaL_newstate failed");
                setmode(_L, 0, LUAJIT_MODE_ENGINE_OFF);
                sethook(_L, luaError, LUA_MASKCOUNT, MaxInstructions);
            }
            catch
            {
                FreeLibrary(_mod);
                _mod = IntPtr.Zero;
                throw;
            }
        }

        T Fn<T>(string name) where T : class
        {
            IntPtr p = GetProcAddress(_mod, name);
            if (p == IntPtr.Zero) throw new InvalidOperationException("lua51.dll has no " + name);
            return Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T;
        }

        static byte[] Z(string s) { return Encoding.ASCII.GetBytes(s + "\0"); }

        string Str(int idx)
        {
            UIntPtr len;
            IntPtr p = _tolstring(_L, idx, out len);
            if (p == IntPtr.Zero) return null;
            int n = (int)len.ToUInt64();
            var b = new byte[n];
            Marshal.Copy(p, b, 0, n);
            return Encoding.UTF8.GetString(b);
        }

        int[] Numbers(string field, int count)
        {
            _getfield(_L, -1, Z(field));
            var out_ = new List<int>();
            if (_type(_L, -1) == LUA_TTABLE)
            {
                for (int i = 1; i <= count; i++)
                {
                    _rawgeti(_L, -1, i);
                    out_.Add((int)_tonumber(_L, -1));
                    _settop(_L, -2);
                }
            }
            _settop(_L, -2);
            if (out_.Count != count) throw new InvalidDataException("atlas field " + field + " has " + out_.Count + " of " + count + " numbers");
            return out_.ToArray();
        }

        string StringField(string field)
        {
            _getfield(_L, -1, Z(field));
            string s = _type(_L, -1) == LUA_TSTRING ? Str(-1) : null;
            _settop(_L, -2);
            if (s == null) throw new InvalidDataException("atlas field " + field + " is not a string");
            return s;
        }

        public Dictionary<string, ArtFrame> Read(byte[] chunk, string chunkName)
        {
            if (chunk.Length > MaxChunkBytes) throw new InvalidDataException(chunkName + " is too large");
            if (chunk.Length < BytecodeHeader.Length || chunk[0] != BytecodeHeader[0] || chunk[1] != BytecodeHeader[1] || chunk[2] != BytecodeHeader[2])
                throw new InvalidDataException(chunkName + " is not LuaJIT bytecode");
            _settop(_L, 0);
            if (_load(_L, chunk, new UIntPtr((ulong)chunk.Length), Z("=" + chunkName)) != 0)
                throw new InvalidDataException("cannot load " + chunkName + ": " + Error());
            if (_pcall(_L, 0, 1, 0) != 0)
                throw new InvalidDataException("cannot run " + chunkName + ": " + Error());
            if (_type(_L, -1) != LUA_TTABLE) throw new InvalidDataException(chunkName + " did not return a table");
            var frames = new Dictionary<string, ArtFrame>();
            _pushnil(_L);
            while (_next(_L, -2) != 0)
            {
                if (_type(_L, -2) == LUA_TSTRING && _type(_L, -1) == LUA_TTABLE)
                {
                    string name = Str(-2);  // a string key stays a string, so lua_next stays valid
                    var q = Numbers("f_quad", 4);
                    var sz = Numbers("size", 2);
                    var tr = Numbers("trim", 4);
                    var pg = Numbers("a_size", 2);
                    frames[name] = new ArtFrame
                    {
                        page = StringField("a_name"), x = q[0], y = q[1], w = q[2], h = q[3],
                        fw = sz[0], fh = sz[1], tl = tr[0], tt = tr[1], pw = pg[0], ph = pg[1],
                    };
                }
                _settop(_L, -2);
            }
            _settop(_L, 0);
            return frames;
        }

        string Error()
        {
            string s = Str(-1) ?? "unknown error";
            _settop(_L, 0);
            return s;
        }

        public void Dispose()
        {
            if (_L != IntPtr.Zero) { _close(_L); _L = IntPtr.Zero; }
            if (_mod != IntPtr.Zero) { FreeLibrary(_mod); _mod = IntPtr.Zero; }
        }
    }
}
