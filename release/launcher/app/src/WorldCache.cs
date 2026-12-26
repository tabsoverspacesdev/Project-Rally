// The world fill cache, as release/launcher/world-cache-format.md says. The fill between the
// three world maps is the launcher's own art (assets/world_fill_v5.png, embedded, no game
// pixels), cut into 512 x 512 stored-block PNG tiles plus fill_lod.png; the launcher's home
// background (launcher_background.png, 2560 x 1440) is composed from it and the player's own
// three maps; all with world.json into %LOCALAPPDATA%\CoopModLauncher\world\current through
// build.tmp and a swap. The background holds game art: never committed, never shipped. Log lines
// carry fixed reasons only (no paths, no ex.Message).
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace CoopLauncher
{
    // A failure with a reason from the fixed list (format section 9).
    internal sealed class WorldFail : Exception
    {
        public readonly string Reason;
        public WorldFail(string reason) : base(reason) { Reason = reason; }
    }

    // One game's map art for the builder: the art cache folder and its map_bg frame.
    internal sealed class WorldSource
    {
        public string Game, ArtDir;
        public ArtFrame Map;
        // The game's map cloud frames by Art id (cloud, cloud_kro_11, cloud_kro_12); may be null
        public Dictionary<string, ArtFrame> Clouds;
    }

    // ---------- PNG: the launcher's own writer, stored zlib blocks only ----------
    internal static class WorldPng
    {
        static readonly byte[] Sig = { 137, 80, 78, 71, 13, 10, 26, 10 };
        const int Block = 65535;

        public static long RawSize(int w, int h) { return (long)h * (1 + 4L * w); }

        // 57 = 8 signature + 25 IHDR chunk + 12 IDAT chunk overhead + 12 IEND chunk;
        // 2 zlib header; 5 per stored block header; 4 Adler-32.
        public static long FileSize(int w, int h)
        {
            long r = RawSize(w, h);
            return 57 + 2 + 5 * ((r + Block - 1) / Block) + r + 4;
        }

        static uint[] _crc;
        static uint Crc(byte[] b, int off, int len)
        {
            if (_crc == null)
            {
                var t = new uint[256];
                for (uint n = 0; n < 256; n++) { uint c = n; for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320u ^ (c >> 1) : c >> 1; t[n] = c; }
                _crc = t;
            }
            uint x = 0xffffffffu;
            for (int i = off; i < off + len; i++) x = _crc[(x ^ b[i]) & 0xff] ^ (x >> 8);
            return x ^ 0xffffffffu;
        }

        static void Be32(byte[] b, int off, uint v) { b[off] = (byte)(v >> 24); b[off + 1] = (byte)(v >> 16); b[off + 2] = (byte)(v >> 8); b[off + 3] = (byte)v; }
        static uint Rd32(byte[] b, int off) { return ((uint)b[off] << 24) | ((uint)b[off + 1] << 16) | ((uint)b[off + 2] << 8) | b[off + 3]; }

        // rgba: w*h*4 straight RGBA. Colour type 6, depth 8, no interlace, filter 0 every row,
        // IHDR + one IDAT + IEND, the IDAT one zlib stream of stored blocks.
        public static byte[] Encode(byte[] rgba, int w, int h)
        {
            long raw = RawSize(w, h), size = FileSize(w, h);
            if (size > int.MaxValue) throw new WorldFail("tile size");
            var o = new byte[size];
            int p = 0;
            Buffer.BlockCopy(Sig, 0, o, 0, 8); p = 8;
            Be32(o, p, 13); p += 4;
            int ihdrType = p;
            o[p++] = (byte)'I'; o[p++] = (byte)'H'; o[p++] = (byte)'D'; o[p++] = (byte)'R';
            Be32(o, p, (uint)w); Be32(o, p + 4, (uint)h); p += 8;
            o[p++] = 8; o[p++] = 6; o[p++] = 0; o[p++] = 0; o[p++] = 0;
            Be32(o, p, Crc(o, ihdrType, 17)); p += 4;
            long idatLen = 2 + 5 * ((raw + Block - 1) / Block) + raw + 4;
            Be32(o, p, (uint)idatLen); p += 4;
            int idatType = p;
            o[p++] = (byte)'I'; o[p++] = (byte)'D'; o[p++] = (byte)'A'; o[p++] = (byte)'T';
            o[p++] = 0x78; o[p++] = 0x01;
            uint s1 = 1, s2 = 0;
            long done = 0; int row = 0, col = -1;   // col -1 = the row's filter byte
            while (done < raw)
            {
                int len = (int)Math.Min(Block, raw - done);
                bool last = done + len == raw;
                o[p++] = (byte)(last ? 1 : 0);
                o[p++] = (byte)(len & 0xff); o[p++] = (byte)(len >> 8);
                o[p++] = (byte)(~len & 0xff); o[p++] = (byte)((~len >> 8) & 0xff);
                for (int i = 0; i < len; i++)
                {
                    byte v;
                    if (col < 0) v = 0;
                    else v = rgba[(row * w) * 4 + col];
                    o[p++] = v;
                    s1 = (s1 + v) % 65521; s2 = (s2 + s1) % 65521;
                    col++;
                    if (col == 4 * w) { col = -1; row++; }
                }
                done += len;
            }
            Be32(o, p, (s2 << 16) | s1); p += 4;
            Be32(o, p, Crc(o, idatType, p - idatType)); p += 4;
            Be32(o, p, 0); p += 4;
            int iendType = p;
            o[p++] = (byte)'I'; o[p++] = (byte)'E'; o[p++] = (byte)'N'; o[p++] = (byte)'D';
            Be32(o, p, Crc(o, iendType, 4)); p += 4;
            if (p != size) throw new WorldFail("tile size");
            return o;
        }

        // The reader's structure walk (format section 9), here for the tests and the start check.
        public static bool Valid(byte[] b, int w, int h)
        {
            if (b == null || b.LongLength != FileSize(w, h)) return false;
            for (int i = 0; i < 8; i++) if (b[i] != Sig[i]) return false;
            int p = 8;
            if (Rd32(b, p) != 13 || Encoding.ASCII.GetString(b, p + 4, 4) != "IHDR") return false;
            if (Rd32(b, p + 8) != (uint)w || Rd32(b, p + 12) != (uint)h) return false;
            if (b[p + 16] != 8 || b[p + 17] != 6 || b[p + 18] != 0 || b[p + 19] != 0 || b[p + 20] != 0) return false;
            p += 25;
            uint len = Rd32(b, p);
            if (Encoding.ASCII.GetString(b, p + 4, 4) != "IDAT") return false;
            int z = p + 8, zEnd = z + (int)len;
            if (zEnd + 4 + 12 != b.Length) return false;
            if (b[z] != 0x78 || (b[z + 1] & 0x20) != 0 || ((b[z] << 8) | b[z + 1]) % 31 != 0) return false;
            int q = z + 2; long sum = 0; long raw = RawSize(w, h);
            while (true)
            {
                if (q + 5 > zEnd - 4) return false;
                int hdr = b[q], l = b[q + 1] | (b[q + 2] << 8), nl = b[q + 3] | (b[q + 4] << 8);
                if ((hdr & 0xfe) != 0 || (l ^ 0xffff) != nl) return false;
                bool last = (hdr & 1) == 1;
                if (!last && l != Block) return false;
                q += 5 + l; sum += l;
                if (last) break;
            }
            if (sum != raw || q != zEnd - 4) return false;
            int e = zEnd + 4;
            return Rd32(b, e) == 0 && Encoding.ASCII.GetString(b, e + 4, 4) == "IEND";
        }

        // The pixels of a file that passes Valid: the stored blocks' bytes, every row's filter
        // byte 0. Null for anything else. (The check decodes the tiles as written with this.)
        public static byte[] DecodeStored(byte[] b, int w, int h)
        {
            if (!Valid(b, w, h)) return null;
            var o = new byte[(long)w * h * 4];
            int q = 8 + 25 + 8 + 2, row = 0, col = -1, k = 0;
            while (true)
            {
                bool last = (b[q] & 1) == 1;
                int l = b[q + 1] | (b[q + 2] << 8);
                q += 5;
                for (int i = 0; i < l; i++)
                {
                    byte v = b[q + i];
                    if (col < 0) { if (v != 0) return null; }
                    else o[k++] = v;
                    col++;
                    if (col == 4 * w) { col = -1; row++; }
                }
                q += l;
                if (last) break;
            }
            return row == h && k == o.Length ? o : null;
        }
    }

    // ---------- world.json: writer and strict reader (format section 4) ----------
    internal static class WorldJson
    {
        // \z, not $ ($ also matches before a final newline)
        static readonly Regex Num = new Regex(@"^-?[0-9]+(\.[0-9]+)?\z");
        static readonly Regex Hex64 = new Regex("^[0-9a-f]{64}\\z");
        public const int MaxBytes = 16384;

        public static string N(double v)
        {
            string s = v.ToString("R", CultureInfo.InvariantCulture);
            if (!Num.IsMatch(s)) throw new WorldFail("json schema");
            return s;
        }

        // Parsed value: Dictionary<string, object>, List<object>, string, or JNum.
        internal sealed class JNum { public string Text; public double V; }

        public static object Parse(byte[] bytes)
        {
            if (bytes == null || bytes.Length > MaxBytes) throw new WorldFail("json size");
            foreach (byte c in bytes)
                if (!(c == 10 || (c >= 32 && c < 127)) || c == (byte)'\\') throw new WorldFail("json grammar");
            string s = Encoding.ASCII.GetString(bytes);
            int p = 0;
            object v = Value(s, ref p, 1);
            Ws(s, ref p);
            if (p != s.Length) throw new WorldFail("json grammar");
            return v;
        }

        static void Ws(string s, ref int p) { while (p < s.Length && (s[p] == ' ' || s[p] == '\n')) p++; }

        static object Value(string s, ref int p, int depth)
        {
            Ws(s, ref p);
            if (p >= s.Length) throw new WorldFail("json grammar");
            char c = s[p];
            if (c == '{')
            {
                if (depth > 3) throw new WorldFail("json grammar");
                var d = new Dictionary<string, object>(StringComparer.Ordinal);
                p++; Ws(s, ref p);
                if (p < s.Length && s[p] == '}') { p++; return d; }
                while (true)
                {
                    Ws(s, ref p);
                    string k = Str(s, ref p);
                    Ws(s, ref p);
                    if (p >= s.Length || s[p] != ':') throw new WorldFail("json grammar");
                    p++;
                    if (d.ContainsKey(k)) throw new WorldFail("json grammar");
                    d[k] = Value(s, ref p, depth + 1);
                    Ws(s, ref p);
                    if (p < s.Length && s[p] == ',') { p++; continue; }
                    if (p < s.Length && s[p] == '}') { p++; return d; }
                    throw new WorldFail("json grammar");
                }
            }
            if (c == '[')
            {
                if (depth > 3) throw new WorldFail("json grammar");
                var l = new List<object>();
                p++; Ws(s, ref p);
                if (p < s.Length && s[p] == ']') { p++; return l; }
                while (true)
                {
                    l.Add(Value(s, ref p, depth + 1));
                    if (l.Count > 64) throw new WorldFail("json grammar");
                    Ws(s, ref p);
                    if (p < s.Length && s[p] == ',') { p++; continue; }
                    if (p < s.Length && s[p] == ']') { p++; return l; }
                    throw new WorldFail("json grammar");
                }
            }
            if (c == '"') return Str(s, ref p);
            int st = p;
            while (p < s.Length && (s[p] == '-' || s[p] == '.' || (s[p] >= '0' && s[p] <= '9'))) p++;
            string t = s.Substring(st, p - st);
            if (t.Length == 0 || t.Length > 24 || !Num.IsMatch(t)) throw new WorldFail("json grammar");
            double v = double.Parse(t, NumberStyles.AllowLeadingSign | NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture);
            if (double.IsNaN(v) || double.IsInfinity(v) || Math.Abs(v) >= 1e7) throw new WorldFail("json schema");
            return new JNum { Text = t, V = v };
        }

        static string Str(string s, ref int p)
        {
            if (p >= s.Length || s[p] != '"') throw new WorldFail("json grammar");
            int e = s.IndexOf('"', p + 1);
            if (e < 0 || e - p - 1 > 64) throw new WorldFail("json grammar");
            string r = s.Substring(p + 1, e - p - 1);
            if (r.IndexOf('\n') >= 0) throw new WorldFail("json grammar");
            p = e + 1;
            return r;
        }

        public static Dictionary<string, object> Obj(object o, params string[] keys)
        {
            var d = o as Dictionary<string, object>;
            if (d == null || d.Count != keys.Length) throw new WorldFail("json schema");
            foreach (var k in keys) if (!d.ContainsKey(k)) throw new WorldFail("json schema");
            return d;
        }

        public static double Dbl(object o) { var n = o as JNum; if (n == null) throw new WorldFail("json schema"); return n.V; }
        public static long Int(object o, long lo, long hi)
        {
            double v = Dbl(o);
            if (Math.Floor(v) != v || v < lo || v > hi) throw new WorldFail("json schema");
            return (long)v;
        }
        public static string Text(object o) { var s = o as string; if (s == null) throw new WorldFail("json schema"); return s; }
        public static string Hex(object o) { string s = Text(o); if (!Hex64.IsMatch(s)) throw new WorldFail("json schema"); return s; }
    }

    internal sealed class WorldTile
    {
        public int C, R, W, H;
        public long Bytes;
        public string Sha256;
    }

    internal static class WorldCache
    {
        public const string Format = "rally-world-fill";
        // The fill art is embedded in the exe (2048 x 2048, clear over the three maps). The tiles
        // and fill_lod.png hold the whole world as the player sees it, composed on this PC
        // (ComposeWorld): the strip colour, the fill art, then the player's own three maps
        // (Origins, Frontiers, KR1 on top) in the 1:1 world-native layout (3396 x 3396), area-scaled
        // onto their rectangles. All 16 tiles are opaque and listed. Nothing composed is ever shipped.
        // Any change to what the build writes changes RecipeId, Port, ComposeRev or the fill's
        // SHA-256, all in the cache keys, so an older cache is rebuilt (format section 4).
        // Recipe id and port are also pinned by the mod.
        public const int V = 4;
        public const string RecipeId = "unified-world-v9-20261221";
        public const int Port = 5;
        // What the launcher composes, versioned apart from the mod-pinned recipe id and port.
        public const string ComposeRev = "compose-v10-seam-1";
        public const int Tile = 512;
        public const int ArtW = 2048, ArtH = 2048, LodW = 256, LodH = 256;
        public const string LodFile = "fill_lod.png";
        public const string FillResource = "world_fill_v5.png";
        // A game not on this PC (2 of 3, KR1 always in): its key in world.json and in
        // WorldKey. 64 zeros is never a sha256 of art, so a later install of that game rebuilds.
        internal static readonly string AbsentKey = new string('0', 64);
        // the PNG file's SHA-256, and its pixels' (RGBA rows, top to bottom)
        // as an independent decoder read them: a GDI+ decode that changes any pixel fails
        public const string FillSha256 = "7de8ff0bbe20feaa12a731a4d5af65df6c054acce9224a94777a38a554916dec";
        public const string FillPixelSha256 = "8aef4cf7639497ac6d06927bc9ade655deb8deba7d85c593808252007efaf0b4";
        // the art's opaque rim under each map edge, in art pixels (measured: under 2 everywhere)
        public const int Rim = 2;
        // launcher_background.py's image, same folder, same swap, same key
        public const string BgFile = "launcher_background.png";
        public const string CloudPage = "screen_map-2.png";
        // fog.py:1-4 boxes on Origins' screen_map-2 page: x0, y0, x1, y1
        public static readonly int[] MassBox = { 10, 1430, 354, 1702 }, FieldBox = { 1200, 87, 1568, 368 };
        const int MaxPageBytes = 16 * 1024 * 1024;
        const int PageSide = 2048;
        static readonly Regex TileName = new Regex(@"^fill_c(0|[1-9][0-9]*)_r(0|[1-9][0-9]*)\.png$");

        public static int Cols { get { return (ArtW + Tile - 1) / Tile; } }
        public static int Rows { get { return (ArtH + Tile - 1) / Tile; } }
        public static string TileFile(int c, int r) { return "fill_c" + c.ToString(CultureInfo.InvariantCulture) + "_r" + r.ToString(CultureInfo.InvariantCulture) + ".png"; }

        public static string DefaultRoot { get { return Path.Combine(AppInfo.DataDir, "world"); } }

        static string Sha(byte[] b) { using (var h = SHA256.Create()) return Hex(h.ComputeHash(b)); }
        static string Sha(string s) { return Sha(Encoding.ASCII.GetBytes(s)); }
        static string Hex(byte[] h) { var sb = new StringBuilder(64); foreach (byte x in h) sb.Append(x.ToString("x2")); return sb.ToString(); }

        // ---------- source art (format section 5) ----------
        // A cached atlas page: byte cap, PNG signature and an IHDR of exactly 2048 x 2048 checked
        // before GDI+ sees it (from a stream, never a path). Returns BGRA, 2048*2048*4.
        public static byte[] DecodePage(string artDir, string page)
        {
            if (page != "screen_map-1.png" && page != CloudPage) throw new WorldFail("art read");
            string path = Path.Combine(artDir, page);
            var fi = new FileInfo(path);
            if (!fi.Exists || fi.Length < 33 || fi.Length > MaxPageBytes) throw new WorldFail("art read");
            if ((fi.Attributes & FileAttributes.ReparsePoint) != 0) throw new WorldFail("art read");
            byte[] b = ReadCapped(path, MaxPageBytes, "art read");
            if (b.Length < 33) throw new WorldFail("art read");
            byte[] sig = { 137, 80, 78, 71, 13, 10, 26, 10 };
            for (int i = 0; i < 8; i++) if (b[i] != sig[i]) throw new WorldFail("art read");
            if (Encoding.ASCII.GetString(b, 12, 4) != "IHDR") throw new WorldFail("art read");
            uint w = ((uint)b[16] << 24) | ((uint)b[17] << 16) | ((uint)b[18] << 8) | b[19];
            uint h = ((uint)b[20] << 24) | ((uint)b[21] << 16) | ((uint)b[22] << 8) | b[23];
            if (w != PageSide || h != PageSide) throw new WorldFail("art read");
            using (var ms = new MemoryStream(b, false))
            using (var img = Image.FromStream(ms, false, true))
            {
                // LockBits on the decoded image itself: a copy through Graphics would premultiply
                // and change the colour of every pixel that is not fully opaque.
                var bmp = img as Bitmap;
                if (bmp == null || bmp.Width != PageSide || bmp.Height != PageSide) throw new WorldFail("art read");
                var data = bmp.LockBits(new Rectangle(0, 0, PageSide, PageSide), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
                try
                {
                    var o = new byte[PageSide * PageSide * 4];
                    for (int y = 0; y < PageSide; y++) Marshal.Copy(data.Scan0 + y * data.Stride, o, y * PageSide * 4, PageSide * 4);
                    return o;
                }
                finally { bmp.UnlockBits(data); }
            }
        }

        // A rectangle of a BGRA page as BGRA.
        public static byte[] Crop(byte[] page, int x, int y, int w, int h)
        {
            // compared by subtraction: x + w could wrap for a hand-edited frames.json
            if (x < 0 || y < 0 || w <= 0 || h <= 0 || w > PageSide || h > PageSide || x > PageSide - w || y > PageSide - h) throw new WorldFail("art read");
            var o = new byte[w * h * 4];
            for (int r = 0; r < h; r++) Buffer.BlockCopy(page, ((y + r) * PageSide + x) * 4, o, r * w * 4, w * 4);
            return o;
        }

        static string PixelSha(byte[] bgra)
        {
            var rgba = new byte[bgra.Length];
            for (int i = 0; i < bgra.Length; i += 4) { rgba[i] = bgra[i + 2]; rgba[i + 1] = bgra[i + 1]; rgba[i + 2] = bgra[i]; rgba[i + 3] = bgra[i + 3]; }
            return Sha(rgba);
        }

        public static byte[] Bgr(byte[] bgra)
        {
            var o = new byte[bgra.Length / 4 * 3];
            for (int i = 0, j = 0; i < bgra.Length; i += 4, j += 3) { o[j] = bgra[i]; o[j + 1] = bgra[i + 1]; o[j + 2] = bgra[i + 2]; }
            return o;
        }

        // Everything read from the art: the map frames (BGRA), the clouds, and the keys.
        internal sealed class SourceArt
        {
            public Dictionary<string, byte[]> Maps = new Dictionary<string, byte[]>();
            public byte[] Mass, Field;
            public Dictionary<string, string> Keys = new Dictionary<string, string>();
        }

        // The maps only, plus the fill art's key; the Origins cloud boxes are read only for
        // the recipe port (clouds = true, the --world-compare tool).
        public static SourceArt ReadArt(IDictionary<string, WorldSource> src) { return ReadArt(src, false); }

        public static SourceArt ReadArt(IDictionary<string, WorldSource> src, bool clouds)
        {
            return ReadArt(src, clouds, WorldRecipe.Games);
        }

        // Only the games named (the ones on this PC); the others are never opened.
        internal static SourceArt ReadArt(IDictionary<string, WorldSource> src, bool clouds, IList<string> games)
        {
            var a = new SourceArt();
            a.Keys["fill"] = FillSha256;
            foreach (var g in games)
            {
                WorldSource s;
                if (!src.TryGetValue(g, out s) || s == null || s.Map == null) throw new WorldFail("art missing");
                ArtFrame f = s.Map;
                if (f.page != "screen_map-1.png" || f.w != WorldRecipe.MapW || f.h != WorldRecipe.MapH || f.fw != f.w || f.fh != f.h || f.tl != 0 || f.tt != 0)
                    throw new WorldFail("art read");
                byte[] page = DecodePage(s.ArtDir, f.page);
                byte[] map = Crop(page, f.x, f.y, f.w, f.h);
                a.Maps[g] = map;
                var lines = new StringBuilder();
                lines.Append("rally-world-src/1\ngame=").Append(g).Append("\nmap=").Append(f.page).Append('@')
                    .Append(f.x).Append(',').Append(f.y).Append(',').Append(f.w).Append(',').Append(f.h).Append(':').Append(PixelSha(map));
                if (g == "kro" && clouds)
                {
                    byte[] cp = DecodePage(s.ArtDir, CloudPage);
                    a.Mass = Crop(cp, MassBox[0], MassBox[1], MassBox[2] - MassBox[0], MassBox[3] - MassBox[1]);
                    a.Field = Crop(cp, FieldBox[0], FieldBox[1], FieldBox[2] - FieldBox[0], FieldBox[3] - FieldBox[1]);
                    lines.Append("\nclouds=").Append(CloudPage).Append('@').Append(string.Join(",", MassBox)).Append(':').Append(PixelSha(a.Mass))
                        .Append(';').Append(CloudPage).Append('@').Append(string.Join(",", FieldBox)).Append(':').Append(PixelSha(a.Field));
                }
                a.Keys[g] = Sha(lines.ToString());
            }
            return a;
        }

        // ---------- the fill art ----------
        // For tests: other bytes in place of the embedded file (a mutant), or a pixel change after
        // the decode.
        internal static Func<byte[]> TestFillBytes { get; set; }
        internal static Action<byte[]> TestTouchFill { get; set; }

        public static byte[] FillBytes()
        {
            if (TestFillBytes != null) return TestFillBytes();
            return FillBytesEmbedded();
        }

        public static byte[] FillBytesEmbedded()
        {
            using (var s = typeof(WorldCache).Assembly.GetManifestResourceStream(FillResource))
            {
                if (s == null || s.Length < 33 || s.Length > MaxPageBytes) throw new WorldFail("fill art");
                var b = new byte[s.Length];
                int n = 0;
                while (n < b.Length) { int k = s.Read(b, n, b.Length - n); if (k <= 0) throw new WorldFail("fill art"); n += k; }
                return b;
            }
        }

        // The pinned file, decoded from a stream with LockBits on the decoded image itself (no
        // premultiply), its pixels checked against the pinned pixel hash. BGRA, ArtW x ArtH.
        public static byte[] DecodeFill(byte[] b)
        {
            if (b == null || b.Length < 33 || b.Length > MaxPageBytes || Sha(b) != FillSha256) throw new WorldFail("fill art");
            byte[] sig = { 137, 80, 78, 71, 13, 10, 26, 10 };
            for (int i = 0; i < 8; i++) if (b[i] != sig[i]) throw new WorldFail("fill art");
            if (Encoding.ASCII.GetString(b, 12, 4) != "IHDR") throw new WorldFail("fill art");
            uint w = ((uint)b[16] << 24) | ((uint)b[17] << 16) | ((uint)b[18] << 8) | b[19];
            uint h = ((uint)b[20] << 24) | ((uint)b[21] << 16) | ((uint)b[22] << 8) | b[23];
            if (w != ArtW || h != ArtH || b[24] != 8 || b[25] != 6) throw new WorldFail("fill art");
            byte[] o;
            using (var ms = new MemoryStream(b, false))
            using (var img = Image.FromStream(ms, false, true))
            {
                var bmp = img as Bitmap;
                if (bmp == null || bmp.Width != ArtW || bmp.Height != ArtH) throw new WorldFail("fill art");
                var data = bmp.LockBits(new Rectangle(0, 0, ArtW, ArtH), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
                try
                {
                    o = new byte[ArtW * ArtH * 4];
                    for (int y = 0; y < ArtH; y++) Marshal.Copy(data.Scan0 + y * data.Stride, o, y * ArtW * 4, ArtW * 4);
                }
                finally { bmp.UnlockBits(data); }
            }
            if (PixelSha(o) != FillPixelSha256) throw new WorldFail("fill art");
            return o;
        }

        // Art pixel scale: the art covers the layout's exact extent (X0..X1, Y0..Y1).
        public static double ArtSx { get { return (WorldRecipe.X1 - WorldRecipe.X0) / ArtW; } }
        public static double ArtSy { get { return (WorldRecipe.Y1 - WorldRecipe.Y0) / ArtH; } }

        // Opaque fill pixels whose centre is inside a map's rectangle, deeper than Rim art pixels
        // from its edge. No fill inside the three maps; must be 0.
        public static long FillUnderMaps(byte[] bgra)
        {
            long n = 0;
            double sx = ArtSx, sy = ArtSy;
            foreach (var g in WorldRecipe.Games)
            {
                double ax0 = (WorldRecipe.LX(g) - WorldRecipe.X0) / sx + Rim, ax1 = (WorldRecipe.LX(g) + 1920 * WorldRecipe.LS(g) - WorldRecipe.X0) / sx - Rim;
                double ay0 = (WorldRecipe.LY(g) - WorldRecipe.Y0) / sy + Rim, ay1 = (WorldRecipe.LY(g) + 1080 * WorldRecipe.LS(g) - WorldRecipe.Y0) / sy - Rim;
                for (int y = 0; y < ArtH; y++)
                {
                    double cy = y + .5;
                    if (!(cy >= ay0 && cy < ay1)) continue;
                    for (int x = 0; x < ArtW; x++)
                    {
                        double cx = x + .5;
                        if (cx >= ax0 && cx < ax1 && bgra[(y * ArtW + x) * 4 + 3] != 0) n++;
                    }
                }
            }
            return n;
        }

        // The fill drawn on the world canvas (W x H, canvas pixel = world unit) as the tile formula
        // places it: art -> world with the x and y scales, bilinear on premultiplied colour, over
        // the dark west strip colour (34, 29, 27 BGR). Opaque BGRA.
        public static byte[] FillOnCanvas(byte[] art)
        {
            int W = WorldRecipe.W, H = WorldRecipe.H;
            double sx = ArtSx, sy = ArtSy;
            var o = new byte[W * H * 4];
            byte[] strip = { 34, 29, 27 };
            var u0 = new int[W]; var u1 = new int[W]; var fu = new double[W];
            for (int x = 0; x < W; x++)
            {
                double u = (x + .5) / sx - .5; int a = (int)Math.Floor(u);
                fu[x] = u - a; u0[x] = Math.Max(0, Math.Min(ArtW - 1, a)); u1[x] = Math.Max(0, Math.Min(ArtW - 1, a + 1));
            }
            System.Threading.Tasks.Parallel.For(0, H, y =>
            {
                double v = (y + .5) / sy - .5; int b = (int)Math.Floor(v);
                double fv = v - b; int v0 = Math.Max(0, Math.Min(ArtH - 1, b)), v1 = Math.Max(0, Math.Min(ArtH - 1, b + 1));
                for (int x = 0; x < W; x++)
                {
                    int[] idx = { (v0 * ArtW + u0[x]) * 4, (v0 * ArtW + u1[x]) * 4, (v1 * ArtW + u0[x]) * 4, (v1 * ArtW + u1[x]) * 4 };
                    double[] wt = { (1 - fu[x]) * (1 - fv), fu[x] * (1 - fv), (1 - fu[x]) * fv, fu[x] * fv };
                    double pa = 0, p0 = 0, p1 = 0, p2 = 0;
                    for (int k = 0; k < 4; k++)
                    {
                        double wa = wt[k] * art[idx[k] + 3];
                        pa += wa; p0 += wa * art[idx[k]]; p1 += wa * art[idx[k] + 1]; p2 += wa * art[idx[k] + 2];
                    }
                    double rest = 1 - pa / 255;
                    int d = (y * W + x) * 4;
                    o[d] = (byte)WCv.Round(Math.Max(0, Math.Min(255, p0 / 255 + strip[0] * rest)));
                    o[d + 1] = (byte)WCv.Round(Math.Max(0, Math.Min(255, p1 / 255 + strip[1] * rest)));
                    o[d + 2] = (byte)WCv.Round(Math.Max(0, Math.Min(255, p2 / 255 + strip[2] * rest)));
                    o[d + 3] = 255;
                }
            });
            return o;
        }

        // The whole world on the art grid (ArtW x ArtH, BGRA, opaque): the strip colour
        // (34, 29, 27 BGR; sea 138, 146, 74 in 2 of 3), the fill art over it, then each map in WorldRecipe.Order (Origins,
        // KR1, Frontiers on top) over that. A map is area-scaled: an art pixel takes the mean of
        // the map pixels under its footprint (premultiplied, weighted by overlap), and the part of
        // its footprint outside the map's rectangle counts as clear, so map edges blend smoothly
        // into the fill's rim. Rows in parallel; every pixel's sum runs in a fixed order.
        public static byte[] ComposeWorld(byte[] fill, IDictionary<string, byte[]> maps)
        {
            byte[] feathered;
            return ComposeWorld(fill, maps, out feathered);
        }

        // feathered: the "krf" map as composed (FeatherKrf over the art under it); maps is not written.
        internal static byte[] ComposeWorld(byte[] fill, IDictionary<string, byte[]> maps, out byte[] feathered) { return ComposeWorld(fill, maps, false, out feathered); }

        // some = true composes only the maps given (the games on this PC); a game left
        // out keeps the fill over the strip colour in its rectangle. false: all three or a fail.
        internal static byte[] ComposeWorld(byte[] fill, IDictionary<string, byte[]> maps, bool some, out byte[] feathered)
        {
            feathered = null;
            if (fill == null || fill.Length != ArtW * ArtH * 4) throw new WorldFail("world compose");
            var o = new byte[ArtW * ArtH * 4];
            // 2 of 3: an absent game's realm sits on sea colour (BGR), not the charcoal strip
            byte[] strip = some ? new byte[] { 138, 146, 74 } : new byte[] { 34, 29, 27 };
            for (int i = 0; i < o.Length; i += 4)
            {
                int a = fill[i + 3];
                for (int c = 0; c < 3; c++) o[i + c] = (byte)WCv.Round((fill[i + c] * a + strip[c] * (255 - a)) / 255.0);
                o[i + 3] = 255;
            }
            foreach (var g in WorldRecipe.Order)
            {
                byte[] m;
                if (some && !maps.ContainsKey(g)) continue;
                if (!maps.TryGetValue(g, out m) || m == null || m.Length != WorldRecipe.MapW * WorldRecipe.MapH * 4) throw new WorldFail("world compose");
                if (g == "krf")
                {
                    m = FeatherKrf(m, o, fill, true);
                    // The organic north seam, only over KR1's own pixels (no KR1 here: the plain edge)
                    if (maps.ContainsKey("kr1")) m = SeamKrf(m);
                    feathered = m;
                }
                int[] cs, cn, rs, rn; double[][] cw, rw;
                Footprints(ArtW, ArtSx, WorldRecipe.LX(g) - WorldRecipe.X0, WorldRecipe.LS(g), WorldRecipe.MapW, out cs, out cn, out cw);
                Footprints(ArtH, ArtSy, WorldRecipe.LY(g) - WorldRecipe.Y0, WorldRecipe.LS(g), WorldRecipe.MapH, out rs, out rn, out rw);
                System.Threading.Tasks.Parallel.For(0, ArtH, y =>
                {
                    if (rn[y] == 0) return;
                    for (int x = 0; x < ArtW; x++)
                    {
                        if (cn[x] == 0) continue;
                        double pa = 0, p0 = 0, p1 = 0, p2 = 0;
                        for (int j = 0; j < rn[y]; j++)
                        {
                            int row = (rs[y] + j) * WorldRecipe.MapW;
                            for (int k = 0; k < cn[x]; k++)
                            {
                                int s = (row + cs[x] + k) * 4;
                                double wa = rw[y][j] * cw[x][k] * m[s + 3];
                                pa += wa; p0 += wa * m[s]; p1 += wa * m[s + 1]; p2 += wa * m[s + 2];
                            }
                        }
                        if (pa <= 0) continue;
                        int d = (y * ArtW + x) * 4;
                        double rest = 1 - pa / 255;
                        o[d] = (byte)WCv.Round(Math.Max(0, Math.Min(255, p0 / 255 + o[d] * rest)));
                        o[d + 1] = (byte)WCv.Round(Math.Max(0, Math.Min(255, p1 / 255 + o[d + 1] * rest)));
                        o[d + 2] = (byte)WCv.Round(Math.Max(0, Math.Min(255, p2 / 255 + o[d + 2] * rest)));
                    }
                });
            }
            return o;
        }

        // Frontiers' straight sea edge. Within Feather map px of Frontiers' west edge (map x < 96) and south edge (map
        // y > 1032), an open-sea Frontiers pixel is blended toward the world just outside that edge:
        // the art line wholly outside it (west: one column, south: one row), as composed so far
        // (under), at the pixel's own row (west) or column (south), smoothed along it (OutsideBand). Weight t = d / 96 on Frontiers' own colour, d the distance from the edge to
        // the pixel's centre; in the corner the nearer edge wins. A pixel changes only when it is
        // opaque, passes Frontiers' raw sea HSV test and is in SeaMask("krf") eroded by 2 map px (no
        // island, surf, cliff or land pixel, nor the 2 px next to one), and its outside pixel is
        // opaque fill, at least Rim art px clear of every other map (so nothing over KR1 changes:
        // west rows from world y 1082.8 on), passing OceanHsv (either game's ocean). gated = false
        // is the tests' mutant (the sea gate removed); checkRaw = false drops only the raw-HSV half
        // of it (a closed-over land speck then changes). Returns a changed copy; m is not written.
        // Only the west band runs; the south band is off.
        public const int Feather = 96;
        internal static byte[] FeatherKrf(byte[] m, byte[] under, byte[] fill, bool gated) { return FeatherKrf(m, under, fill, gated, true); }
        internal static byte[] FeatherKrf(byte[] m, byte[] under, byte[] fill, bool gated, bool checkRaw)
        {
            const string K = "krf";
            int mw = WorldRecipe.MapW, mh = WorldRecipe.MapH;
            var outb = (byte[])m.Clone();
            byte[] bgr = Bgr(m);
            byte[] raw = WorldRecipe.SeaRaw(K, bgr, mw * mh);
            byte[] deep = WCv.Morph(WorldRecipe.SeaMask(K, bgr), mw, mh, 5, false);   // eroded by 2
            double sx = ArtSx, sy = ArtSy, s = WorldRecipe.LS(K);
            double lx = WorldRecipe.LX(K) - WorldRecipe.X0, ly = WorldRecipe.LY(K) - WorldRecipe.Y0;
            int ax = (int)Math.Floor(lx / sx) - 1;
            bool[] wGate, wSea; byte[] wLine;
            OutsideLine(under, fill, ax, 0, false, out wGate, out wSea, out wLine);
            var westOk = new bool[mh]; var westCol = new byte[mh * 3];
            for (int y = 0; y < mh; y++) westOk[y] = OutsideBand(wGate, wSea, wLine, (int)Math.Floor((ly + (y + .5) * s) / sy), westCol, y * 3);
            // The south band (map y > mh - Feather) would recolour Frontiers' own river and sea
            // pixels; it is off, so no original pixel there changes.
            for (int y = 0; y < mh; y++)
                for (int x = 0; x < mw; x++)
                {
                    if (!(x < Feather && westOk[y])) continue;
                    int i = y * mw + x;
                    if (m[i * 4 + 3] != 255) continue;
                    if (gated && ((checkRaw && raw[i] == 0) || deep[i] == 0)) continue;
                    double t = (x + .5) / Feather;
                    for (int c = 0; c < 3; c++) outb[i * 4 + c] = (byte)WCv.Round(Math.Max(0, Math.Min(255, m[i * 4 + c] * t + westCol[y * 3 + c] * (1 - t))));
                }
            return outb;
        }

        // The KR1 / Frontiers north overlap, in canvas units c (KR1 at c (462, 0), Frontiers
        // at c (1476, 660), both 1920 x 1080). Frontiers' top row (c y 660, x 1476..2382)
        // was a ruler-straight cut through KR1's land. Here, over that overlap only, Frontiers is
        // see-through above a fixed organic contour (world y 660..740, a sum of three fixed sines,
        // tapered to y 660 at KR1's east edge, lifted round KR1's level flags 12, 20 and 21 so each
        // sits on its own KR1 land with SeamFlagR px clear), with a SeamRamp px soft edge. No pixel is
        // painted: above the contour the composed world shows KR1's own pixel, below it Frontiers'
        // own, and inside the ramp a mix of those two only. Returns a changed copy (alpha only).
        public const int SeamRamp = 3, SeamFlagR = 30;
        public const double SeamX0 = 1476, SeamX1 = 2382, SeamY0 = 660, SeamYMax = 740;
        public static readonly double[][] SeamFlags = { new double[] { 2166, 669 }, new double[] { 2254, 766 }, new double[] { 2301, 701 } };
        internal static double SeamY(double x)
        {
            double y = 700 + 22 * Math.Sin(2 * Math.PI * x / 233 + 1.3) + 11 * Math.Sin(2 * Math.PI * x / 97 + .4) + 5 * Math.Sin(2 * Math.PI * x / 41 + 2.1);
            y = Math.Min(SeamYMax - 4, Math.Max(SeamY0 + 6, y));
            double e = Math.Min(1, Math.Max(0, (SeamX1 - x) / 110));
            y = SeamY0 + (y - SeamY0) * e * e * (3 - 2 * e);
            // round each flag a parabola cap fy + R - d^2 / 2R, which lies over the flag's disc of
            // radius R (1 - t^2/2 >= sqrt(1 - t^2)); the max of continuous curves has no jump
            foreach (var f in SeamFlags)
            {
                double d = x - f[0];
                y = Math.Max(y, f[1] + SeamFlagR - d * d / (2.0 * SeamFlagR));
            }
            return y;
        }
        // For tests: the contour switched off (the mutant: the straight cut back).
        internal static bool TestNoSeam { get; set; }
        internal static byte[] SeamKrf(byte[] m)
        {
            const string K = "krf";
            int mw = WorldRecipe.MapW, mh = WorldRecipe.MapH;
            var o = (byte[])m.Clone();
            if (TestNoSeam) return o;
            // canvas units (c = world - X0): Frontiers' top left is c (1476, 660)
            double lx = WorldRecipe.LX(K) - WorldRecipe.X0, ly = WorldRecipe.LY(K) - WorldRecipe.Y0, s = WorldRecipe.LS(K);
            for (int x = 0; x < mw; x++)
            {
                double wx = lx + (x + .5) * s;
                if (wx >= SeamX1) break;
                double cy = SeamY(wx);
                for (int y = 0; y < mh; y++)
                {
                    double d = ly + (y + .5) * s - cy;   // < 0: above the contour (KR1's side)
                    if (d >= SeamRamp / 2.0) break;
                    double t = Math.Max(0, (d + SeamRamp / 2.0) / SeamRamp);
                    int i = (y * mw + x) * 4 + 3;
                    o[i] = (byte)WCv.Round(m[i] * t);
                }
            }
            return o;
        }

        // Open ocean outside Frontiers, either game's: the union hull of Frontiers' and Origins' sea
        // (OpenCV HSV H 78..102, S 70..215, V 130..235); sand, desert, jungle and waste sit at H < 40.
        static bool OceanHsv(byte[] bgr)
        {
            var h = new byte[1]; var sa = new byte[1]; var v = new byte[1];
            WCv.Hsv(bgr, 1, h, sa, v);
            return h[0] >= 78 && h[0] <= 102 && sa[0] >= 70 && sa[0] <= 215 && v[0] >= 130 && v[0] <= 235;
        }
        internal static bool OutsideOcean(byte b, byte g, byte r) { return OceanHsv(new byte[] { b, g, r }); }

        // An art pixel (x, y) the edge blend may aim at: inside the art, opaque fill, Rim art px
        // clear of every map but Frontiers.
        static bool OutsideGate(byte[] fill, int x, int y)
        {
            if (x < 0 || y < 0 || x >= ArtW || y >= ArtH) return false;
            if (fill[(y * ArtW + x) * 4 + 3] != 255) return false;
            double cx = x + .5, cy = y + .5;
            foreach (var h in WorldRecipe.Games)
            {
                if (h == "krf") continue;
                double x0 = (WorldRecipe.LX(h) - WorldRecipe.X0) / ArtSx - Rim, x1 = (WorldRecipe.LX(h) + WorldRecipe.MapW * WorldRecipe.LS(h) - WorldRecipe.X0) / ArtSx + Rim;
                double y0 = (WorldRecipe.LY(h) - WorldRecipe.Y0) / ArtSy - Rim, y1 = (WorldRecipe.LY(h) + WorldRecipe.MapH * WorldRecipe.LS(h) - WorldRecipe.Y0) / ArtSy + Rim;
                if (cx >= x0 && cx < x1 && cy >= y0 && cy < y1) return false;
            }
            return true;
        }

        // One edge's outside line, art row y (alongX) or art column x: per pixel its gate
        // (OutsideGate), whether it is also ocean by OceanHsv (H 78..102, S 70..215, V 130..235,
        // KRF and KRO), and its colour as composed so far (under).
        static void OutsideLine(byte[] under, byte[] fill, int x, int y, bool alongX, out bool[] gate, out bool[] sea, out byte[] col)
        {
            int n = alongX ? ArtW : ArtH;
            gate = new bool[n]; sea = new bool[n]; col = new byte[n * 3];
            for (int k = 0; k < n; k++)
            {
                int px = alongX ? k : x, py = alongX ? y : k;
                if (!OutsideGate(fill, px, py)) continue;
                gate[k] = true;
                int p = (py * ArtW + px) * 4;
                var one = new byte[] { under[p], under[p + 1], under[p + 2] };
                if (!OceanHsv(one)) continue;
                sea[k] = true;
                Buffer.BlockCopy(one, 0, col, k * 3, 3);
            }
        }

        // The blend's target colour for the line's pixel k, into col[at..].
        // Not a single pixel (foam or a ripple just outside the edge then ran straight across the
        // 96 px band as a streak) but a tent-weighted mean (weight Band + 1 - |d|) of the ocean
        // pixels within Band art px along the line. Only where an ocean pixel lies within Foam px of
        // k (at the ocean); otherwise false, so inland pixels never take a distant ocean colour.
        // Pixel k itself must pass the gate, so nothing over KR1 changes.
        const int Band = 28;
        const int Foam = 6;
        static bool OutsideBand(bool[] gate, bool[] sea, byte[] line, int k, byte[] col, int at)
        {
            int n = gate.Length;
            if (k < 0 || k >= n || !gate[k]) return false;
            bool nearSea = false;
            for (int d = -Foam; d <= Foam && !nearSea; d++)
            {
                int j = k + d;
                if (j >= 0 && j < n && sea[j]) nearSea = true;
            }
            if (!nearSea) return false;
            double w = 0, c0 = 0, c1 = 0, c2 = 0;
            for (int d = -Band; d <= Band; d++)
            {
                int j = k + d;
                if (j < 0 || j >= n || !sea[j]) continue;
                double wj = Band + 1 - Math.Abs(d);
                w += wj; c0 += wj * line[j * 3]; c1 += wj * line[j * 3 + 1]; c2 += wj * line[j * 3 + 2];
            }
            if (w > 0)
            {
                col[at] = (byte)WCv.Round(c0 / w); col[at + 1] = (byte)WCv.Round(c1 / w); col[at + 2] = (byte)WCv.Round(c2 / w);
                return true;
            }
            return false;
        }

        // Per art column (or row) i: the map pixels under its footprint [i, i + 1) art pixels =
        // [(i * s - off) / scale, ((i + 1) * s - off) / scale) map pixels, clipped to 0..mapN, with
        // each one's share of the whole footprint. n = 0 where the footprint misses the map.
        static void Footprints(int artN, double s, double off, double scale, int mapN, out int[] start, out int[] n, out double[][] w)
        {
            start = new int[artN]; n = new int[artN]; w = new double[artN][];
            for (int i = 0; i < artN; i++)
            {
                double u0 = (i * s - off) / scale, u1 = ((i + 1) * s - off) / scale, len = u1 - u0;
                double a = Math.Max(0, u0), b = Math.Min(mapN, u1);
                if (!(b > a)) continue;
                int first = (int)Math.Floor(a), last = Math.Min(mapN - 1, (int)Math.Ceiling(b) - 1);
                start[i] = first; n[i] = last - first + 1; w[i] = new double[n[i]];
                for (int k = 0; k < n[i]; k++)
                {
                    double lo = Math.Max(a, first + k), hi = Math.Min(b, first + k + 1);
                    w[i][k] = Math.Max(0, hi - lo) / len;
                }
            }
        }

        // fill_lod.png: the art (the composed world) shrunk to LodW x LodH (INTER_AREA on premultiplied colour and on
        // alpha, then straight colour again), one stored-block PNG like a tile.
        public static KeyValuePair<WorldTile, byte[]> Lod(byte[] bgra)
        {
            int n = ArtW * ArtH;
            var pre = new byte[n * 3]; var al = new byte[n * 3];
            for (int i = 0; i < n; i++)
            {
                int a = bgra[i * 4 + 3];
                for (int c = 0; c < 3; c++) { pre[i * 3 + c] = (byte)((bgra[i * 4 + c] * a + 127) / 255); al[i * 3 + c] = (byte)a; }
            }
            byte[] p = WCv.ResizeAreaU8(pre, ArtW, ArtH, LodW, LodH), q = WCv.ResizeAreaU8(al, ArtW, ArtH, LodW, LodH);
            var rgba = new byte[LodW * LodH * 4];
            for (int j = 0; j < LodW * LodH; j++)
            {
                int a = q[j * 3];
                rgba[j * 4 + 3] = (byte)a;
                for (int c = 0; c < 3; c++)
                    rgba[j * 4 + 2 - c] = a == 0 ? (byte)0 : (byte)Math.Min(255, WCv.Round(p[j * 3 + c] * 255.0 / a));
            }
            byte[] png = WorldPng.Encode(rgba, LodW, LodH);
            return new KeyValuePair<WorldTile, byte[]>(new WorldTile { W = LodW, H = LodH, Bytes = png.Length, Sha256 = Sha(png) }, png);
        }

        public static string LayoutText()
        {
            var sb = new StringBuilder();
            sb.Append("{\"kr1\": {\"x\": 0, \"y\": 0, \"scale\": 1},\n");
            sb.Append("             \"krf\": {\"x\": ").Append(WorldJson.N(WorldRecipe.LX("krf"))).Append(", \"y\": ").Append(WorldJson.N(WorldRecipe.LY("krf"))).Append(", \"scale\": ").Append(WorldJson.N(WorldRecipe.LS("krf"))).Append("},\n");
            sb.Append("             \"kro\": {\"x\": ").Append(WorldJson.N(WorldRecipe.LX("kro"))).Append(", \"y\": ").Append(WorldJson.N(WorldRecipe.LY("kro"))).Append(", \"scale\": ").Append(WorldJson.N(WorldRecipe.LS("kro"))).Append("},\n");
            sb.Append("             \"coming_soon\": {\"x\": 1920, \"y\": 0, \"w\": 1014, \"h\": 660},\n");
            sb.Append("             \"never_on_screen\": {\"x\": -462, \"y\": 0, \"w\": 462, \"h\": 1080},\n");
            sb.Append("             \"ocean_from_y\": 1080}");
            return sb.ToString();
        }

        public static string WorldKey(IDictionary<string, string> keys) { return WorldKey(keys, V, RecipeId, Port); }

        // seaStrip: false gives the key from before the 2-of-3 sea strip (tests only). The extra
        // line goes in only when a game is absent, so the all-three key stays byte-identical.
        internal static string WorldKey(IDictionary<string, string> keys, int v, string recipeId, int port, bool seaStrip = true)
        {
            var sb = new StringBuilder();
            sb.Append("rally-world/1\n").Append(v).Append('\n').Append(recipeId).Append('\n').Append(port).Append('\n');
            sb.Append(ComposeRev).Append('\n');
            sb.Append(string.Join(",", WorldRecipe.Games)).Append('\n').Append(LayoutText());
            foreach (var g in WorldRecipe.Games) sb.Append('\n').Append(g).Append('=').Append(keys[g]);
            sb.Append("\nfill=").Append(keys["fill"]);
            bool absent = false;
            foreach (var g in WorldRecipe.Games) if (keys[g] == AbsentKey) absent = true;
            if (seaStrip && absent) sb.Append("\nabsent-strip=sea-1");
            return Sha(sb.ToString());
        }

        // ---------- the map rectangles on the canvas (the recipe port's clearing, for --world-compare) ----------
        // The fill art is pinned and FillUnderMaps proves it has no fill inside the maps.
        // Inside(g, x, y) and SrcIndex(g, x, y) for one game, per column and per row.
        internal sealed class GameGrid
        {
            bool[] inX, inY; int[] u, v;
            public bool In(int x, int y) { return inX[x] && inY[y]; }
            public int Src(int x, int y) { return (v[y] * WorldRecipe.MapW + u[x]) * 4; }
            static readonly Dictionary<string, GameGrid> _of = new Dictionary<string, GameGrid>();
            public static GameGrid Of(string g)
            {
                lock (_of)
                {
                    GameGrid r;
                    if (_of.TryGetValue(g, out r)) return r;
                    int W = WorldRecipe.W, H = WorldRecipe.H;
                    double rx = WorldRecipe.LX(g) - WorldRecipe.X0, ry = WorldRecipe.LY(g) - WorldRecipe.Y0;
                    double rw = 1920 * WorldRecipe.LS(g), rh = 1080 * WorldRecipe.LS(g);
                    double s = WorldRecipe.LS(g);
                    r = new GameGrid { inX = new bool[W], inY = new bool[H], u = new int[W], v = new int[H] };
                    for (int x = 0; x < W; x++)
                    {
                        float cx = x + .5f;
                        r.inX[x] = cx >= (float)rx && cx < (float)(rx + rw);
                        int uu = (int)Math.Floor((x + .5 + WorldRecipe.X0 - WorldRecipe.LX(g)) / s);
                        r.u[x] = Math.Max(0, Math.Min(WorldRecipe.MapW - 1, uu));
                    }
                    for (int y = 0; y < H; y++)
                    {
                        float cy = y + .5f;
                        r.inY[y] = cy >= (float)ry && cy < (float)(ry + rh);
                        int vv = (int)Math.Floor((y + .5 + WorldRecipe.Y0 - WorldRecipe.LY(g)) / s);
                        r.v[y] = Math.Max(0, Math.Min(WorldRecipe.MapH - 1, vv));
                    }
                    _of[g] = r;
                    return r;
                }
            }
        }

        internal static bool Inside(string g, int x, int y)
        {
            double rx = WorldRecipe.LX(g) - WorldRecipe.X0, ry = WorldRecipe.LY(g) - WorldRecipe.Y0;
            double rw = 1920 * WorldRecipe.LS(g), rh = 1080 * WorldRecipe.LS(g);
            float cx = x + .5f, cy = y + .5f;
            return cx >= (float)rx && cx < (float)(rx + rw) && cy >= (float)ry && cy < (float)(ry + rh);
        }

        internal static int SrcIndex(string g, int x, int y)
        {
            double s = WorldRecipe.LS(g);
            int u = (int)Math.Floor((x + .5 + WorldRecipe.X0 - WorldRecipe.LX(g)) / s);
            int v = (int)Math.Floor((y + .5 + WorldRecipe.Y0 - WorldRecipe.LY(g)) / s);
            u = Math.Max(0, Math.Min(WorldRecipe.MapW - 1, u)); v = Math.Max(0, Math.Min(WorldRecipe.MapH - 1, v));
            return (v * WorldRecipe.MapW + u) * 4;
        }

        // ---------- the folder rules (format section 8) ----------
        static bool IsLink(string path)
        {
            var fi = new FileInfo(path);
            if (!fi.Exists && !Directory.Exists(path)) return false;
            return (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0;
        }

        static void NoLinks(string root)
        {
            string parent = Path.GetDirectoryName(root);
            foreach (var p in new[] { parent, root, Path.Combine(root, LockFile), Path.Combine(root, "current"), Path.Combine(root, "build.tmp"), Path.Combine(root, "old"),
                Path.Combine(root, HomeDir), Path.Combine(root, HomeTmp), Path.Combine(root, HomeOld) })
                if (p != null && IsLink(p)) throw new WorldFail("link in cache path");
        }

        // Deletes only world.json, launcher_background.png and fill_c<n>_r<n>.png, each not a
        // link, then the empty folder. Any other entry: stop (no recursive delete ever).
        internal static void ClearDir(string dir) { ClearDir(dir, false); }

        internal static bool CacheName(string name) { return name == "world.json" || name == BgFile || name == LodFile || TileName.IsMatch(name) || HomeName(name); }

        // The home map's own folder (world\home) holds exactly these three
        internal static bool HomeName(string name) { return name == HomeIndex || name == OverviewFile || name == FullFile; }

        // For tests: runs once, right after the first name's delete (a folder swap's stand-in).
        internal static Action ClearDirBetween { get; set; }

        static void ClearDir(string dir, bool dryRun)
        {
            if (!Directory.Exists(dir)) return;
            if (IsLink(dir)) throw new WorldFail("link in cache path");
            // The folder is held open without share-delete from the listing to the last
            // delete, so it can't be renamed or swapped for a junction meanwhile. Each name is
            // opened as itself (never a link's target), checked by its handle (not a link, not a
            // folder, its final path in this folder), and its flag cleared and deleted by handle.
            using (var dh = CreateFileW(dir, FileListDirectory | FileReadAttributes, ShareRead | ShareWrite, IntPtr.Zero, OpenExisting, FlagBackupSemantics | FlagOpenReparsePoint, IntPtr.Zero))
            {
                if (dh.IsInvalid) throw Win32Fail(Marshal.GetLastWin32Error());
                if (!PlainDir(dh)) throw new WorldFail("link in cache path");
                string finalDir = FinalPath(dh);
                var names = new List<string>();
                foreach (var e in Directory.GetFileSystemEntries(dir))
                {
                    string name = Path.GetFileName(e);
                    if (!CacheName(name) || Directory.Exists(e) || IsLink(e))
                        throw new WorldFail("unexpected file in cache");
                    names.Add(name);
                }
                if (dryRun) return;
                // Only the names approved above, never a second listing; the folder and
                // each file are checked again right before each delete.
                bool first = true;
                foreach (var name in names)
                {
                    if (!PlainDir(dh) || !SamePath(FinalPath(dh), finalDir)) throw new WorldFail("link in cache path");
                    DeleteByHandle(finalDir, name);
                    if (first && ClearDirBetween != null) ClearDirBetween();
                    first = false;
                }
                if (!PlainDir(dh) || !SamePath(FinalPath(dh), finalDir)) throw new WorldFail("link in cache path");
            }
            if (IsLink(dir)) throw new WorldFail("link in cache path");
            Directory.Delete(dir, false);
        }

        // One cache name in the held folder: gone already is fine; a link, a folder or a final
        // path outside the folder is refused. A read-only flag on one of our own files
        // must not stop every later build, so it is cleared (by handle) first.
        static void DeleteByHandle(string finalDir, string name)
        {
            string want = finalDir + "\\" + name;
            using (var h = CreateFileW(@"\\?\" + want, Delete | FileReadAttributes | FileWriteAttributes, ShareRead | ShareWrite | ShareDelete, IntPtr.Zero, OpenExisting, FlagBackupSemantics | FlagOpenReparsePoint, IntPtr.Zero))
            {
                if (h.IsInvalid)
                {
                    int e = Marshal.GetLastWin32Error();
                    if (e == ErrorFileNotFound) return;
                    throw Win32Fail(e);
                }
                FileBasicInfo b = BasicOf(h);
                if ((b.Attributes & (AttrDirectory | AttrReparsePoint)) != 0) throw new WorldFail("link in cache path");
                if (!SamePath(FinalPath(h), want)) throw new WorldFail("link in cache path");
                if ((b.Attributes & AttrReadOnly) != 0)
                {
                    // the flag belongs to the file, not the name: never clear it on a file that
                    // another name (a hard link elsewhere) shares
                    FileStandardInfo s;
                    if (!GetStandardInfo(h, InfoStandard, out s, (uint)Marshal.SizeOf(typeof(FileStandardInfo)))) throw Win32Fail(Marshal.GetLastWin32Error());
                    if (s.Links != 1) throw new WorldFail("link in cache path");
                    uint rest = b.Attributes & ~AttrReadOnly;
                    // times 0 = unchanged; attributes 0 would mean unchanged too, so NORMAL then
                    var nb = new FileBasicInfo { Attributes = rest == 0 ? AttrNormal : rest };
                    if (!SetFileInformationByHandle(h, InfoBasic, ref nb, (uint)Marshal.SizeOf(typeof(FileBasicInfo)))) throw Win32Fail(Marshal.GetLastWin32Error());
                }
                byte del = 1;
                if (!SetDisposition(h, InfoDisposition, ref del, 1)) throw Win32Fail(Marshal.GetLastWin32Error());
            }
        }

        static bool PlainDir(Microsoft.Win32.SafeHandles.SafeFileHandle h)
        {
            uint a = BasicOf(h).Attributes;
            return (a & AttrDirectory) != 0 && (a & AttrReparsePoint) == 0;
        }

        static bool SamePath(string a, string b) { return string.Equals(a, b, StringComparison.OrdinalIgnoreCase); }

        // The handle's final path, without the \\?\ prefix; unreadable is refused as a link.
        static string FinalPath(Microsoft.Win32.SafeHandles.SafeFileHandle h)
        {
            var sb = new StringBuilder(1024);
            uint n = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, 0);
            if (n == 0 || n >= sb.Capacity) throw new WorldFail("link in cache path");
            string r = sb.ToString();
            if (r.StartsWith(@"\\?\", StringComparison.Ordinal)) r = r.Substring(4);
            return r.TrimEnd('\\');
        }

        static FileBasicInfo BasicOf(Microsoft.Win32.SafeHandles.SafeFileHandle h)
        {
            FileBasicInfo b;
            if (!GetFileInformationByHandleEx(h, InfoBasic, out b, (uint)Marshal.SizeOf(typeof(FileBasicInfo)))) throw Win32Fail(Marshal.GetLastWin32Error());
            return b;
        }

        // the same exception types the File calls threw, so the callers' catches stay as they were
        static Exception Win32Fail(int e)
        {
            if (e == 5) return new UnauthorizedAccessException("access denied");
            return new IOException("win32 error " + e.ToString(CultureInfo.InvariantCulture), unchecked((int)0x80070000) | (e & 0xFFFF));
        }

        const uint FileListDirectory = 0x1, FileReadAttributes = 0x80, FileWriteAttributes = 0x100, Delete = 0x10000;
        const uint GenericRead = 0x80000000, GenericWrite = 0x40000000;
        const uint ShareRead = 1, ShareWrite = 2, ShareDelete = 4, OpenExisting = 3, OpenAlways = 4;
        const uint FlagBackupSemantics = 0x02000000, FlagOpenReparsePoint = 0x00200000;
        const uint AttrReadOnly = 0x1, AttrDirectory = 0x10, AttrNormal = 0x80, AttrReparsePoint = 0x400;
        const int InfoBasic = 0, InfoStandard = 1, InfoDisposition = 4, ErrorFileNotFound = 2;

        [StructLayout(LayoutKind.Sequential)]
        struct FileBasicInfo { public long Created, Accessed, Written, Changed; public uint Attributes; }
        [StructLayout(LayoutKind.Sequential)]
        struct FileStandardInfo { public long Allocation, End; public uint Links; public byte DeletePending, Directory; }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern uint GetFinalPathNameByHandleW(Microsoft.Win32.SafeHandles.SafeFileHandle h, StringBuilder buf, uint len, uint flags);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandleEx(Microsoft.Win32.SafeHandles.SafeFileHandle h, int cls, out FileBasicInfo info, uint size);
        [DllImport("kernel32.dll", SetLastError = true, EntryPoint = "GetFileInformationByHandleEx")]
        static extern bool GetStandardInfo(Microsoft.Win32.SafeHandles.SafeFileHandle h, int cls, out FileStandardInfo info, uint size);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetFileInformationByHandle(Microsoft.Win32.SafeHandles.SafeFileHandle h, int cls, ref FileBasicInfo info, uint size);
        [DllImport("kernel32.dll", SetLastError = true, EntryPoint = "SetFileInformationByHandle")]
        static extern bool SetDisposition(Microsoft.Win32.SafeHandles.SafeFileHandle h, int cls, ref byte deleteFile, uint size);

        // ---------- bounded reads ----------
        // One handle for the size check and the read: FileShare.Read (nobody writes meanwhile),
        // the size checked on that handle before the buffer is made, and the end checked after.
        // For tests: runs after the size check, before the read (a writer's stand-in).
        internal static Action<string> TestDuringRead { get; set; }

        internal static byte[] ReadExact(string path, long exact, string why) { return ReadSized(path, exact, exact, why); }
        internal static byte[] ReadCapped(string path, long max, string why) { return ReadSized(path, 0, max, why); }

        static byte[] ReadSized(string path, long min, long max, string why)
        {
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                long n = fs.Length;
                if (n < min || n > max || n > int.MaxValue) throw new WorldFail(why);
                if (TestDuringRead != null) TestDuringRead(path);
                var b = new byte[n];
                int got = 0;
                while (got < b.Length)
                {
                    int k = fs.Read(b, got, b.Length - got);
                    if (k <= 0) throw new WorldFail(why);
                    got += k;
                }
                if (fs.ReadByte() != -1) throw new WorldFail(why);
                return b;
            }
        }

        // ---------- reading an index (the start check, section 6) ----------
        internal sealed class Index
        {
            public string WorldKey;
            public Dictionary<string, string> Keys = new Dictionary<string, string>();
            public List<WorldTile> Tiles = new List<WorldTile>();
            public WorldTile Background, Lod;
        }

        public static Index ReadIndex(byte[] json)
        {
            object root = WorldJson.Parse(json);
            var d = WorldJson.Obj(root, "format", "v", "recipe", "games", "layout", "keys", "world_key", "canvas", "art", "tile", "cols", "rows", "lod", "tiles", "background");
            if (WorldJson.Text(d["format"]) != Format || WorldJson.Int(d["v"], 0, 1000) != V) throw new WorldFail("format");
            var rec = WorldJson.Obj(d["recipe"], "id", "port");
            WorldJson.Text(rec["id"]); WorldJson.Int(rec["port"], 0, 1000000);
            var games = d["games"] as List<object>;
            if (games == null || games.Count != 3) throw new WorldFail("games");
            for (int i = 0; i < 3; i++) if (WorldJson.Text(games[i]) != WorldRecipe.Games[i]) throw new WorldFail("games");
            var lay = WorldJson.Obj(d["layout"], "kr1", "krf", "kro", "coming_soon", "never_on_screen", "ocean_from_y");
            foreach (var g in WorldRecipe.Games)
            {
                var m = WorldJson.Obj(lay[g], "x", "y", "scale");
                if (!Near(WorldJson.Dbl(m["x"]), WorldRecipe.LX(g)) || !Near(WorldJson.Dbl(m["y"]), WorldRecipe.LY(g)) || !Near(WorldJson.Dbl(m["scale"]), WorldRecipe.LS(g)))
                    throw new WorldFail("layout differs");
            }
            var cs = WorldJson.Obj(lay["coming_soon"], "x", "y", "w", "h");
            var ns = WorldJson.Obj(lay["never_on_screen"], "x", "y", "w", "h");
            if (!Near(WorldJson.Dbl(cs["x"]), 1920) || !Near(WorldJson.Dbl(cs["y"]), 0) || !Near(WorldJson.Dbl(cs["w"]), 1014) || !Near(WorldJson.Dbl(cs["h"]), 660) ||
                !Near(WorldJson.Dbl(ns["x"]), -462) || !Near(WorldJson.Dbl(ns["y"]), 0) || !Near(WorldJson.Dbl(ns["w"]), 462) || !Near(WorldJson.Dbl(ns["h"]), 1080) ||
                !Near(WorldJson.Dbl(lay["ocean_from_y"]), 1080))
                throw new WorldFail("layout differs");
            var keys = WorldJson.Obj(d["keys"], "kr1", "krf", "kro", "fill");
            var ix = new Index();
            foreach (var g in WorldRecipe.Games) ix.Keys[g] = WorldJson.Hex(keys[g]);
            ix.Keys["fill"] = WorldJson.Hex(keys["fill"]);
            ix.WorldKey = WorldJson.Hex(d["world_key"]);
            var cv = WorldJson.Obj(d["canvas"], "x0", "y0", "w", "h");
            var art = WorldJson.Obj(d["art"], "w", "h");
            if (!Near(WorldJson.Dbl(cv["x0"]), WorldRecipe.X0) || !Near(WorldJson.Dbl(cv["y0"]), WorldRecipe.Y0) ||
                WorldJson.Int(cv["w"], 1, 8192) != WorldRecipe.W || WorldJson.Int(cv["h"], 1, 8192) != WorldRecipe.H ||
                WorldJson.Int(art["w"], 1, 8192) != ArtW || WorldJson.Int(art["h"], 1, 8192) != ArtH ||
                WorldJson.Int(d["tile"], 1, 8192) != Tile || WorldJson.Int(d["cols"], 1, 8) != Cols || WorldJson.Int(d["rows"], 1, 8) != Rows)
                throw new WorldFail("grid differs");
            var lod = WorldJson.Obj(d["lod"], "w", "h", "bytes", "sha256");
            ix.Lod = new WorldTile
            {
                W = (int)WorldJson.Int(lod["w"], 1, 8192), H = (int)WorldJson.Int(lod["h"], 1, 8192),
                Bytes = WorldJson.Int(lod["bytes"], 1, 64L * 1024 * 1024), Sha256 = WorldJson.Hex(lod["sha256"])
            };
            if (ix.Lod.W != LodW || ix.Lod.H != LodH || ix.Lod.Bytes != WorldPng.FileSize(LodW, LodH)) throw new WorldFail("tile size");
            var tl = d["tiles"] as List<object>;
            // Every tile of the grid is listed (in row order, checked below), none left out
            if (tl == null || tl.Count != Cols * Rows) throw new WorldFail("json schema");
            long total = ix.Lod.Bytes; int last = -1;
            foreach (var t in tl)
            {
                var o = WorldJson.Obj(t, "c", "r", "w", "h", "bytes", "sha256");
                var wt = new WorldTile
                {
                    C = (int)WorldJson.Int(o["c"], 0, Cols - 1),
                    R = (int)WorldJson.Int(o["r"], 0, Rows - 1),
                    W = (int)WorldJson.Int(o["w"], 1, Tile),
                    H = (int)WorldJson.Int(o["h"], 1, Tile),
                    Bytes = WorldJson.Int(o["bytes"], 1, 64L * 1024 * 1024),
                    Sha256 = WorldJson.Hex(o["sha256"])
                };
                int order = wt.R * Cols + wt.C;
                if (order <= last) throw new WorldFail("json schema");
                last = order;
                if (wt.W != Math.Min(Tile, ArtW - Tile * wt.C) || wt.H != Math.Min(Tile, ArtH - Tile * wt.R) || wt.Bytes != WorldPng.FileSize(wt.W, wt.H))
                    throw new WorldFail("tile size");
                total += wt.Bytes;
                ix.Tiles.Add(wt);
            }
            // no "bytes" here: 14,748,233 is over the reader's number limit (1e7); the size is the
            // section 3 formula of w and h, as for every tile
            var bg = WorldJson.Obj(d["background"], "w", "h", "sha256");
            ix.Background = new WorldTile
            {
                W = (int)WorldJson.Int(bg["w"], 1, 8192), H = (int)WorldJson.Int(bg["h"], 1, 8192), Sha256 = WorldJson.Hex(bg["sha256"])
            };
            if (ix.Background.W != WorldRecipe.BgW || ix.Background.H != WorldRecipe.BgH) throw new WorldFail("tile size");
            ix.Background.Bytes = WorldPng.FileSize(ix.Background.W, ix.Background.H);
            total += ix.Background.Bytes;
            if (total > 64L * 1024 * 1024) throw new WorldFail("tile size");
            return ix;
        }

        static bool Near(double a, double b) { return Math.Abs(a - b) <= 1e-9; }

        // section 6: the index reads, its key matches, every listed tile is there with its size and
        // hash, and nothing else is in the folder. Returns null when good, else a fixed reason.
        public static string CheckCurrent(string current, string expectedKey)
        {
            string ignored;
            return CheckCurrent(current, expectedKey, out ignored);
        }

        // bgSha256 = the launcher background's hash this check verified (null unless good).
        public static string CheckCurrent(string current, string expectedKey, out string bgSha256)
        {
            bgSha256 = null;
            string jp = Path.Combine(current, "world.json");
            if (!Directory.Exists(current) || !File.Exists(jp)) return "no cache";
            if (IsLink(current) || IsLink(jp)) return "link in cache path";
            Index ix;
            try { ix = ReadIndex(ReadCapped(jp, WorldJson.MaxBytes, "json size")); }
            catch (WorldFail f) { return f.Reason; }
            if (ix.WorldKey != expectedKey) return "keys changed";
            var want = new HashSet<string>(StringComparer.Ordinal) { "world.json" };
            foreach (var t in ix.Tiles)
            {
                string name = TileFile(t.C, t.R);
                want.Add(name);
                string p = Path.Combine(current, name);
                if (!File.Exists(p) || IsLink(p)) return "tile missing";
                byte[] tb;
                try { tb = ReadExact(p, t.Bytes, "tile size"); }
                catch (WorldFail f) { return f.Reason; }
                if (Sha(tb) != t.Sha256) return "tile hash";
            }
            foreach (var one in new[] { new KeyValuePair<string, WorldTile>(LodFile, ix.Lod), new KeyValuePair<string, WorldTile>(BgFile, ix.Background) })
            {
                want.Add(one.Key);
                string p = Path.Combine(current, one.Key);
                if (!File.Exists(p) || IsLink(p)) return "tile missing";
                byte[] ob;
                try { ob = ReadExact(p, one.Value.Bytes, "tile size"); }
                catch (WorldFail f) { return f.Reason; }
                if (Sha(ob) != one.Value.Sha256) return "tile hash";
            }
            foreach (var e in Directory.GetFileSystemEntries(current))
                if (!want.Contains(Path.GetFileName(e))) return "unexpected file in cache";
            bgSha256 = ix.Background.Sha256;   // read and hashed above (BgFile is in the loop)
            return null;
        }

        // What a start's check hands to Home's copy (WorldHome.Publish): the world
        // key and the background's SHA-256, "<64 hex>:<64 hex>". The out value of Ensure; it begins
        // with the key, and the key alone is no longer enough for the copy.
        public static string Verified(string key, string bgSha256) { return key + ":" + bgSha256; }

        // The two parts, or false for anything that is not exactly two 64-hex words (null too).
        public static bool SplitVerified(string verified, out string key, out string bgSha256)
        {
            key = bgSha256 = null;
            if (verified == null || verified.Length != 129 || verified[64] != ':') return false;
            string k = verified.Substring(0, 64), s = verified.Substring(65);
            if (!IsHex64(k) || !IsHex64(s)) return false;
            key = k; bgSha256 = s;
            return true;
        }

        static bool IsHex64(string s)
        {
            if (s.Length != 64) return false;
            foreach (char c in s)
                if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
            return true;
        }

        // ---------- the whole step: check, build when needed, write, swap ----------
        // progress(step 1..11, of 11). Returns the outcome word for the page: "ok", "built",
        // "not all games", or "failed: <reason>".
        public const int Steps = 11;

        // One builder per cache root at a time: the lock
        // file root\build.lock, opened with no sharing and never through a link, held from the
        // first read of the cache to the end of the swap. A file lock holds across sessions
        // (console and RDP) and has no name another program can take first. A second launcher
        // does not wait: "failed: busy", and it reads the cache on its next start. The file stays
        // after the build; a left one (a killed launcher) opens again at once.
        public const string LockFile = "build.lock";

        // The builder lock on root, or null when another holder has it or the file can't be
        // opened ("busy"). A link at the root, its parent, the lock file or a cache folder: a
        // WorldFail. Dispose releases it. WorldHome's Publish and Withdraw take this same lock.
        internal static IDisposable TakeLock(string root)
        {
            string parent = Path.GetDirectoryName(root);
            if ((parent != null && IsLink(parent)) || IsLink(root)) throw new WorldFail("link in cache path");
            Microsoft.Win32.SafeHandles.SafeFileHandle h = null;
            bool ok = false;
            try
            {
                Directory.CreateDirectory(root);
                NoLinks(root);
                h = CreateFileW(Path.Combine(root, LockFile), GenericRead | GenericWrite, 0, IntPtr.Zero, OpenAlways, AttrNormal | FlagOpenReparsePoint, IntPtr.Zero);
                if (h.IsInvalid) throw Win32Fail(Marshal.GetLastWin32Error());
                if ((BasicOf(h).Attributes & (AttrDirectory | AttrReparsePoint)) != 0) throw new WorldFail("link in cache path");
                ok = true;
                return h;
            }
            catch (IOException) { return null; }
            catch (UnauthorizedAccessException) { return null; }
            finally
            {
                if (!ok && h != null) h.Dispose();
            }
        }

        public static string Ensure(string root, IDictionary<string, WorldSource> sources, Action<int> progress)
        {
            string k;
            return Ensure(root, sources, progress, out k);
        }

        // worldKey = Verified(key, background sha256) this check or build
        // verified ("ok"/"built"), else null; Home's copy (WorldHome.Publish) refuses a world.json
        // with any other key, or the same key with another background hash.
        public static string Ensure(string root, IDictionary<string, WorldSource> sources, Action<int> progress, out string worldKey)
        {
            worldKey = null;
            if (progress == null) progress = s => { };
            // One Kingdom needs Kingdom Rush plus Frontiers or Origins (it runs in KR1's
            // exe), so KR1 with one or both of the others builds; any other set builds nothing.
            List<string> owned = Owned(sources);
            if (!owned.Contains("kr1") || owned.Count < 2)
            {
                Log.Info("world: not built (" + owned.Count + " games, no One Kingdom set)");
                WithdrawCurrent(root);
                return "not all games";
            }
            IDisposable held;
            try { held = TakeLock(root); }
            catch (WorldFail f)
            {
                Log.Info("world: build failed (" + f.Reason + ")");
                return "failed: " + f.Reason;
            }
            if (held == null)
            {
                Log.Info("world: build failed (busy)");
                return "failed: busy";
            }
            using (held) return EnsureLocked(root, sources, owned, progress, out worldKey);
        }

        // Fewer than all three games, so
        // the world\current this launcher built from a former install goes, through ClearDir
        // (its cache names only, each by handle), under the builder lock. Nothing else: not
        // build.tmp, old or build.lock, never a game's folder. No current: nothing taken, no
        // world\ made. Busy or refused: logged, and it stays for this start (as WorldHome.Withdraw).
        static void WithdrawCurrent(string root)
        {
            string current = Path.Combine(root, "current");
            if (!Directory.Exists(current)) return;
            try
            {
                IDisposable held = TakeLock(root);
                if (held == null) { Log.Info("world: old cache not removed (busy)"); return; }
                using (held) ClearDir(current);
                Log.Info("world: old cache removed (not all games)");
            }
            catch (WorldFail f) { Log.Info("world: old cache not removed (" + f.Reason + ")"); }
            catch (Exception ex) { Log.Info("world: old cache not removed (" + ex.GetType().Name + ")"); }
        }

        static string EnsureLocked(string root, IDictionary<string, WorldSource> sources, List<string> owned, Action<int> progress, out string worldKey)
        {
            worldKey = null;
            try
            {
                NoLinks(root);
                WorldClock.Start();
                SourceArt art = ReadArt(sources, false, owned);
                foreach (var g in WorldRecipe.Games) if (!owned.Contains(g)) art.Keys[g] = AbsentKey;
                string key = WorldKey(art.Keys);
                WorldClock.Lap("read_art");
                progress(1);
                string current = Path.Combine(root, "current");
                string okBg;
                string why = CheckCurrent(current, key, out okBg);
                string keyLine = " key=" + key.Substring(0, 12) + " kr1=" + art.Keys["kr1"].Substring(0, 12) + " krf=" + art.Keys["krf"].Substring(0, 12) + " kro=" + art.Keys["kro"].Substring(0, 12) + " games=" + owned.Count;
                if (why == null)
                {
                    Log.Info("world: cache ok" + keyLine);
                    progress(Steps);
                    worldKey = Verified(key, okBg);
                    return "ok";
                }
                WorldClock.Lap("check_current");
                Log.Info("world: rebuild (" + why + ")" + keyLine);
                // fail before a minute of work if build.tmp or old can't be cleared
                ClearDir(Path.Combine(root, "build.tmp"), true);
                ClearDir(Path.Combine(root, "old"), true);
                var sw = System.Diagnostics.Stopwatch.StartNew();
                KeyValuePair<WorldTile, byte[]> bg, lod;
                List<KeyValuePair<WorldTile, byte[]>> tiles = Build(art, sources, owned, progress, out lod, out bg);
                Write(root, key, art.Keys, tiles, lod, bg);
                WorldClock.Lap("write_files");
                progress(Steps);
                Log.Info("world: stage ms: " + WorldClock.Text);
                Log.Info("world: built in " + (sw.ElapsedMilliseconds / 1000.0).ToString("0.0", CultureInfo.InvariantCulture) + " s, " + tiles.Count + " tiles, the preview and the launcher background" + keyLine);
                worldKey = Verified(key, bg.Key.Sha256);
                return "built";
            }
            catch (WorldFail f)
            {
                Log.Info("world: build failed (" + f.Reason + ")");
                return "failed: " + f.Reason;
            }
            catch (Exception ex)
            {
                Log.Info("world: build failed (" + ex.GetType().Name + ")");
                return "failed: " + ex.GetType().Name;
            }
        }

        // ClearUnderSeeThrough and BuildCanvas belong to the recipe port and run only in the
        // --world-compare tool and their own rows, not in a build.
        // The fill is never visible inside a map's rectangle: wherever any map's own pixel is not fully opaque, the fill under it
        // is cleared to transparent, in all three maps (the KR1/Frontiers overlap included); the
        // recipe's 2 px rim stays everywhere else. Same pixel sampler as the map-pixel check.
        // Returns the fill pixels cleared per map (kr1, krf, kro), counting only ones that were
        // drawn.
        public static int[] ClearUnderSeeThrough(byte[] fillBgra, IDictionary<string, byte[]> maps)
        {
            int W = WorldRecipe.W, H = WorldRecipe.H;
            var n = new int[3];
            var grids = new GameGrid[3]; var src = new byte[3][];
            for (int k = 0; k < 3; k++) { grids[k] = GameGrid.Of(WorldRecipe.Games[k]); src[k] = maps[WorldRecipe.Games[k]]; }
            object gate = new object();
            // Rows in parallel; per pixel the same three steps in the same order
            System.Threading.Tasks.Parallel.For(0, H, () => new int[3], (y, st, cnt) =>
            {
                for (int x = 0; x < W; x++)
                {
                    int i = (y * W + x) * 4;
                    for (int k = 0; k < 3; k++)
                    {
                        if (!grids[k].In(x, y) || src[k][grids[k].Src(x, y) + 3] == 255) continue;
                        if (fillBgra[i + 3] != 0) cnt[k]++;
                        fillBgra[i] = 0; fillBgra[i + 1] = 0; fillBgra[i + 2] = 0; fillBgra[i + 3] = 0;
                    }
                }
                return cnt;
            }, cnt => { lock (gate) { for (int k = 0; k < 3; k++) n[k] += cnt[k]; } });
            return n;
        }

        // The recipe plus the clearing: the fill layer as the tiles will hold it.
        public static WorldOutput BuildCanvas(SourceArt art, Action<int> progress)
        {
            var inp = new WorldInputs
            {
                Kr1 = Bgr(art.Maps["kr1"]), Krf = Bgr(art.Maps["krf"]), Kro = Bgr(art.Maps["kro"]),
                CloudMass = art.Mass, CloudField = art.Field,
                MassW = MassBox[2] - MassBox[0], MassH = MassBox[3] - MassBox[1],
                FieldW = FieldBox[2] - FieldBox[0], FieldH = FieldBox[3] - FieldBox[1]
            };
            WorldOutput o;
            try { o = WorldRecipe.Build(inp, progress ?? (Action<int>)(s => { })); }
            catch (InvalidOperationException) { throw new WorldFail("recipe"); }
            int[] c = ClearUnderSeeThrough(o.Bgra, art.Maps);
            WorldClock.Lap("clear_see_through");
            Log.Info("world: fill cleared under see-through map pixels: kr1=" + c[0] + " krf=" + c[1] + " kro=" + c[2]);
            return o;
        }

        // For tests: lets a mutant change one written tile pixel after encoding (or drop a tile,
        // before the tile count check), or one pixel of the composed world before it is cut.
        internal static Action<List<KeyValuePair<WorldTile, byte[]>>> TestTouchTiles { get; set; }
        internal static Action<byte[]> TestTouchWorld { get; set; }

        // The pinned fill art (no fill inside the maps past the rim), the whole world composed
        // from it and the player's three maps (opaque), its 16 tiles (which must decode back to
        // the world exactly), the preview of the whole world, and the launcher background composed
        // from it; the source art must still give the same keys.
        public static List<KeyValuePair<WorldTile, byte[]>> Build(SourceArt art, IDictionary<string, WorldSource> sources, Action<int> progress,
            out KeyValuePair<WorldTile, byte[]> lod, out KeyValuePair<WorldTile, byte[]> background)
        {
            return Build(art, sources, WorldRecipe.Games, progress, out lod, out background);
        }

        // owned = the games on this PC (KR1 and one or both others). A game left out
        // keeps the fill over the strip colour in its rectangle, and no pixel outside the owned
        // maps may differ from that (tiles and background). All three: the same path as before.
        internal static List<KeyValuePair<WorldTile, byte[]>> Build(SourceArt art, IDictionary<string, WorldSource> sources, IList<string> owned, Action<int> progress,
            out KeyValuePair<WorldTile, byte[]> lod, out KeyValuePair<WorldTile, byte[]> background)
        {
            if (progress == null) progress = s => { };
            bool some = owned.Count < WorldRecipe.Games.Length;
            byte[] fill = DecodeFill(FillBytes());
            WorldClock.Lap("fill_decode");
            progress(2);
            if (TestTouchFill != null) TestTouchFill(fill);
            long under = FillUnderMaps(fill);
            Log.Info("world: fill pixels inside the maps past the rim: " + under);
            if (under != 0) throw new WorldFail("fill under maps");
            progress(3);
            byte[] krfFeathered;
            byte[] world = ComposeWorld(fill, art.Maps, some, out krfFeathered);
            Log.Info("world: FeatherKrf river recolor off; north seam contour " + (TestNoSeam ? "off" : "on"));
            if (TestTouchWorld != null) TestTouchWorld(world);
            if (some)
            {
                long leak = UnownedArtPixels(world, fill, owned);
                Log.Info("world: tile pixels outside this PC's maps that are not the fill: " + leak);
                if (leak != 0) throw new WorldFail("unowned pixels");
            }
            for (int i = 3; i < world.Length; i += 4) if (world[i] != 255) throw new WorldFail("world not opaque");
            WorldClock.Lap("compose_world");
            progress(4);
            List<KeyValuePair<WorldTile, byte[]>> tiles = Tiles(world);
            if (TestTouchTiles != null) TestTouchTiles(tiles);
            if (tiles.Count != Cols * Rows) throw new WorldFail("tiles missing");
            WorldClock.Lap("tiles_encode_sha");
            byte[] back = CanvasFromTiles(tiles);
            for (int i = 0; i < back.Length; i++)
                if (back[i] != world[i]) throw new WorldFail("tiles changed");
            WorldClock.Lap("decode_tiles");
            Log.Info("world: tiles decode back to the composed world: " + tiles.Count + " of " + (Cols * Rows));
            progress(5);
            lod = Lod(world);
            WorldClock.Lap("lod");
            progress(6);
            SourceArt again = ReadArt(sources, false, owned);
            foreach (var g in owned) if (again.Keys[g] != art.Keys[g]) throw new WorldFail("source art changed");
            WorldClock.Lap("read_art_again");
            progress(7);
            // launcher_background.py's crop and Origins band on the world: the fill
            // over the strip colour, then the maps as the source decoded them. The fill has no
            // recipe land mask, so the band may blend over any fill (never over KR1 or Frontiers).
            int n = WorldRecipe.W * WorldRecipe.H;
            var o = new WorldOutput { W = WorldRecipe.W, H = WorldRecipe.H, Bgra = FillOnCanvas(fill), Gap = new bool[n], Ne = new bool[n] };
            for (int i = 0; i < n; i++) o.Gap[i] = true;
            WorldClock.Lap("fill_on_canvas");
            var bgMaps = new Dictionary<string, byte[]>(again.Maps);
            if (krfFeathered != null) bgMaps["krf"] = krfFeathered;
            byte[] wimg = some ? WorldRecipe.WorldImage(o, bgMaps, true) : WorldRecipe.WorldImage(o, bgMaps);
            if (some)
            {
                long bleak = UnownedPixels(wimg, o.Bgra, owned);
                Log.Info("world: background pixels outside this PC's maps that are not the fill: " + bleak);
                if (bleak != 0) throw new WorldFail("unowned pixels");
            }
            WorldClock.Lap("world_image");
            progress(9);
            byte[] bgr = WorldRecipe.LauncherBackground(wimg, new bool[n]);
            WorldClock.Lap("launcher_bg");
            background = Background(bgr);
            WorldClock.Lap("bg_encode");
            progress(10);
            return tiles;
        }

        // The background's BGR as one stored-block RGBA PNG, opaque.
        public static KeyValuePair<WorldTile, byte[]> Background(byte[] bgr)
        {
            int w = WorldRecipe.BgW, h = WorldRecipe.BgH;
            if (bgr == null || bgr.Length != w * h * 3) throw new WorldFail("background");
            var rgba = new byte[w * h * 4];
            for (int i = 0, j = 0; i < bgr.Length; i += 3, j += 4) { rgba[j] = bgr[i + 2]; rgba[j + 1] = bgr[i + 1]; rgba[j + 2] = bgr[i]; rgba[j + 3] = 255; }
            byte[] png = WorldPng.Encode(rgba, w, h);
            return new KeyValuePair<WorldTile, byte[]>(new WorldTile { W = w, H = h, Bytes = png.Length, Sha256 = Sha(png) }, png);
        }

        // The fill canvas (BGRA) put back together from the encoded tiles; a tile left out is
        // alpha 0, as the game reads it.
        public static byte[] CanvasFromTiles(List<KeyValuePair<WorldTile, byte[]>> tiles)
        {
            int W = ArtW, H = ArtH;
            var bgra = new byte[W * H * 4];
            foreach (var kv in tiles)
            {
                WorldTile t = kv.Key;
                byte[] rgba = WorldPng.DecodeStored(kv.Value, t.W, t.H);
                if (rgba == null) throw new WorldFail("tile structure");
                for (int y = 0; y < t.H; y++)
                    for (int x = 0; x < t.W; x++)
                    {
                        int s = (y * t.W + x) * 4, d = ((t.R * Tile + y) * W + t.C * Tile + x) * 4;
                        bgra[d] = rgba[s + 2]; bgra[d + 1] = rgba[s + 1]; bgra[d + 2] = rgba[s]; bgra[d + 3] = rgba[s + 3];
                    }
            }
            return bgra;
        }

        // Cuts the BGRA fill art (ArtW x ArtH) into RGBA tiles; fully transparent tiles are left out.
        public static List<KeyValuePair<WorldTile, byte[]>> Tiles(byte[] bgra)
        {
            int W = ArtW, H = ArtH;
            var list = new List<KeyValuePair<WorldTile, byte[]>>();
            int cols = Cols, rows = Rows;
            var made = new KeyValuePair<WorldTile, byte[]>?[cols * rows];
            // Tiles cut, encoded and hashed in parallel, listed in the same order
            System.Threading.Tasks.Parallel.For(0, cols * rows, ti =>
                {
                    int r = ti / cols, c = ti % cols;
                    int tw = Math.Min(Tile, W - Tile * c), th = Math.Min(Tile, H - Tile * r);
                    var rgba = new byte[tw * th * 4];
                    bool any = false;
                    for (int y = 0; y < th; y++)
                        for (int x = 0; x < tw; x++)
                        {
                            int s = (((r * Tile + y) * W) + c * Tile + x) * 4, d = (y * tw + x) * 4;
                            rgba[d] = bgra[s + 2]; rgba[d + 1] = bgra[s + 1]; rgba[d + 2] = bgra[s]; rgba[d + 3] = bgra[s + 3];
                            if (bgra[s + 3] != 0) any = true;
                        }
                    if (!any) return;
                    byte[] png = WorldPng.Encode(rgba, tw, th);
                    made[ti] = new KeyValuePair<WorldTile, byte[]>(new WorldTile { C = c, R = r, W = tw, H = th, Bytes = png.Length, Sha256 = Sha(png) }, png);
                });
            foreach (var m in made) if (m.HasValue) list.Add(m.Value);
            return list;
        }

        public static string IndexText(string key, IDictionary<string, string> keys, List<KeyValuePair<WorldTile, byte[]>> tiles, WorldTile lod, WorldTile bg)
        {
            var sb = new StringBuilder();
            sb.Append("{\n");
            sb.Append("  \"format\": \"").Append(Format).Append("\",\n");
            sb.Append("  \"v\": ").Append(V).Append(",\n");
            sb.Append("  \"recipe\": {\"id\": \"").Append(RecipeId).Append("\", \"port\": ").Append(Port).Append("},\n");
            sb.Append("  \"games\": [\"kr1\", \"krf\", \"kro\"],\n");
            sb.Append("  \"layout\": ").Append(LayoutText()).Append(",\n");
            sb.Append("  \"keys\": {\"kr1\": \"").Append(keys["kr1"]).Append("\", \"krf\": \"").Append(keys["krf"]).Append("\", \"kro\": \"").Append(keys["kro"])
              .Append("\", \"fill\": \"").Append(keys["fill"]).Append("\"},\n");
            sb.Append("  \"world_key\": \"").Append(key).Append("\",\n");
            sb.Append("  \"canvas\": {\"x0\": ").Append(WorldJson.N(WorldRecipe.X0)).Append(", \"y0\": ").Append(WorldJson.N(WorldRecipe.Y0))
              .Append(", \"w\": ").Append(WorldRecipe.W).Append(", \"h\": ").Append(WorldRecipe.H).Append("},\n");
            sb.Append("  \"art\": {\"w\": ").Append(ArtW).Append(", \"h\": ").Append(ArtH).Append("},\n");
            sb.Append("  \"tile\": ").Append(Tile).Append(", \"cols\": ").Append(Cols).Append(", \"rows\": ").Append(Rows).Append(",\n");
            if (lod.W != LodW || lod.H != LodH || lod.Bytes != WorldPng.FileSize(LodW, LodH)) throw new WorldFail("tile size");
            sb.Append("  \"lod\": {\"w\": ").Append(lod.W).Append(", \"h\": ").Append(lod.H).Append(", \"bytes\": ").Append(lod.Bytes)
              .Append(", \"sha256\": \"").Append(lod.Sha256).Append("\"},\n");
            sb.Append("  \"tiles\": [");
            for (int i = 0; i < tiles.Count; i++)
            {
                var t = tiles[i].Key;
                sb.Append(i == 0 ? "\n" : ",\n").Append("    {\"c\": ").Append(t.C).Append(", \"r\": ").Append(t.R).Append(", \"w\": ").Append(t.W)
                  .Append(", \"h\": ").Append(t.H).Append(", \"bytes\": ").Append(t.Bytes).Append(", \"sha256\": \"").Append(t.Sha256).Append("\"}");
            }
            sb.Append("],\n");
            if (bg.Bytes != WorldPng.FileSize(bg.W, bg.H)) throw new WorldFail("tile size");
            sb.Append("  \"background\": {\"w\": ").Append(bg.W).Append(", \"h\": ").Append(bg.H)
              .Append(", \"sha256\": \"").Append(bg.Sha256).Append("\"}\n}\n");
            return sb.ToString();
        }

        // build.tmp, then the swap (format section 8 steps 2-5).
        // For tests: runs between writing build.tmp and the swap (a second writer's stand-in).
        internal static Action<string> TestBeforeSwap { get; set; }

        public static void Write(string root, string key, IDictionary<string, string> keys, List<KeyValuePair<WorldTile, byte[]>> tiles,
            KeyValuePair<WorldTile, byte[]> lod, KeyValuePair<WorldTile, byte[]> bg)
        {
            Directory.CreateDirectory(root);
            NoLinks(root);
            string tmp = Path.Combine(root, "build.tmp"), current = Path.Combine(root, "current"), old = Path.Combine(root, "old");
            ClearDir(tmp);
            try { ClearDir(old); }
            catch (UnauthorizedAccessException) { throw new WorldFail("old cache left"); }
            catch (IOException) { throw new WorldFail("old cache left"); }
            Directory.CreateDirectory(tmp);
            foreach (var t in tiles)
                using (var fs = new FileStream(Path.Combine(tmp, TileFile(t.Key.C, t.Key.R)), FileMode.CreateNew, FileAccess.Write, FileShare.None))
                { fs.Write(t.Value, 0, t.Value.Length); fs.Flush(true); }
            foreach (var one in new[] { new KeyValuePair<string, byte[]>(LodFile, lod.Value), new KeyValuePair<string, byte[]>(BgFile, bg.Value) })
                using (var fs = new FileStream(Path.Combine(tmp, one.Key), FileMode.CreateNew, FileAccess.Write, FileShare.None))
                { fs.Write(one.Value, 0, one.Value.Length); fs.Flush(true); }
            byte[] idx = Encoding.ASCII.GetBytes(IndexText(key, keys, tiles, lod.Key, bg.Key));
            if (idx.Length > WorldJson.MaxBytes) throw new WorldFail("json size");
            ReadIndex(idx);   // what is written must read back under the reader's own rules
            using (var fs = new FileStream(Path.Combine(tmp, "world.json"), FileMode.CreateNew, FileAccess.Write, FileShare.None))
            { fs.Write(idx, 0, idx.Length); fs.Flush(true); }
            WorldClock.Lap("write_tmp");
            if (TestBeforeSwap != null) TestBeforeSwap(tmp);
            // build.tmp must hold exactly what this build wrote
            if (CheckCurrent(tmp, key) != null) { ClearDir(tmp); throw new WorldFail("build.tmp changed"); }
            NoLinks(root);
            bool hadCurrent = Directory.Exists(current);
            if (hadCurrent)
            {
                try { Directory.Move(current, old); }
                catch (IOException) { ClearDir(tmp); throw new WorldFail("swap"); }
                catch (UnauthorizedAccessException) { ClearDir(tmp); throw new WorldFail("swap"); }
            }
            try { Directory.Move(tmp, current); }
            catch (Exception ex)
            {
                if (!(ex is IOException || ex is UnauthorizedAccessException)) throw;
                if (hadCurrent) { try { Directory.Move(old, current); } catch (IOException) { } catch (UnauthorizedAccessException) { } }
                throw new WorldFail("swap");
            }
            if (hadCurrent)
            {
                try { ClearDir(old); }
                catch (WorldFail) { Log.Info("world: old cache left (unexpected file in cache)"); }
                catch (IOException) { Log.Info("world: old cache left (in use)"); }
                catch (UnauthorizedAccessException) { Log.Info("world: old cache left (access denied)"); }
            }
        }

        // ---------- the home map (the launcher only; the game never reads it) ----------
        // Home shows the whole undistorted world, zooms into each
        // game's own map, and still builds when one or two games are missing. world\home holds
        // home.json, world_full.png (the 3396 x 3396 world at 1:1: the fill over the strip colour,
        // then ONLY the maps of the games on this PC, Frontiers feathered as in the tiles) and
        // world_overview.png (the same square, Lanczos-3 to 1440 x 1440: the in-game
        // map unmodified, no added terrain). A game not on this PC is never opened: its rectangle
        // keeps the bundled fill (clear there, so the strip colour), which the build checks pixel by
        // pixel. world\current (the game's tiles, world.json) is untouched by this: it is still
        // built only with all three games.
        public const string HomeDir = "home", HomeTmp = "home.tmp", HomeOld = "home.old";
        public const string HomeIndex = "home.json", OverviewFile = "world_overview.png", FullFile = "world_full.png";
        public const string HomeFormat = "rally-world-home";
        public const int HomeV = 1;
        public const int OverviewSide = 1440;

        // For tests: one pixel of the composed full world changed before the unowned-pixel check.
        internal static Action<byte[]> TestTouchFull { get; set; }
        // For tests: runs between writing home.tmp and the swap.
        internal static Action<string> TestBeforeHomeSwap { get; set; }

        // The games whose source is given, in WorldRecipe.Games order.
        public static List<string> Owned(IDictionary<string, WorldSource> sources)
        {
            var o = new List<string>();
            if (sources == null) return o;
            foreach (var g in WorldRecipe.Games)
            {
                WorldSource s;
                if (sources.TryGetValue(g, out s) && s != null) o.Add(g);
            }
            return o;
        }

        // The home map's key: format, recipe, layout, the games on this PC and their art keys, and
        // the fill's pin. Another set of games is another key.
        public static string HomeKey(IList<string> owned, IDictionary<string, string> keys)
        {
            var sb = new StringBuilder();
            sb.Append("rally-world-home/1\n").Append(HomeV).Append('\n').Append(RecipeId).Append('\n').Append(Port).Append('\n');
            sb.Append(ComposeRev).Append('\n');
            sb.Append(string.Join(",", owned)).Append('\n').Append(LayoutText());
            foreach (var g in owned) sb.Append('\n').Append(g).Append('=').Append(keys[g]);
            sb.Append("\nfill=").Append(keys["fill"]);
            return Sha(sb.ToString());
        }

        // The second half of the home token: both files' hashes in one word.
        public static string HomeFilesSha(string overviewSha, string fullSha) { return Sha("rally-world-home-files/1\n" + overviewSha + "\n" + fullSha); }

        // Canvas pixels whose centre is outside every owned map's rectangle and whose colour is
        // not the fill canvas's (BGR full vs BGRA fill canvas): must be 0, so nothing of a game
        // that is not on this PC (nor anything else) is in the picture there.
        public static long UnownedPixels(byte[] fullBgr, byte[] fillCanvas, IList<string> owned)
        {
            int W = WorldRecipe.W, H = WorldRecipe.H;
            var grids = new List<GameGrid>();
            foreach (var g in owned) grids.Add(GameGrid.Of(g));
            long n = 0;
            for (int y = 0; y < H; y++)
                for (int x = 0; x < W; x++)
                {
                    bool mine = false;
                    foreach (var gg in grids) if (gg.In(x, y)) { mine = true; break; }
                    if (mine) continue;
                    int i = y * W + x;
                    if (fullBgr[i * 3] != fillCanvas[i * 4] || fullBgr[i * 3 + 1] != fillCanvas[i * 4 + 1] || fullBgr[i * 3 + 2] != fillCanvas[i * 4 + 2]) n++;
                }
            return n;
        }

        // The art-grid twin of UnownedPixels for the tiles. Art pixels outside every
        // owned map's footprint (as ComposeWorld lays it: a column and a row with map pixels under
        // them) whose BGRA differs from the fill over the strip colour (sea in 2 of 3) alone. Must be 0.
        internal static long UnownedArtPixels(byte[] worldArt, byte[] fill, IList<string> owned)
        {
            if (worldArt == null || worldArt.Length != ArtW * ArtH * 4 || owned == null) throw new WorldFail("world compose");
            byte[] none;
            byte[] baseArt = ComposeWorld(fill, new Dictionary<string, byte[]>(), true, out none);
            var cols = new List<int[]>(); var rows = new List<int[]>();
            foreach (var g in owned)
            {
                int[] cs, cn, rs, rn; double[][] cw, rw;
                Footprints(ArtW, ArtSx, WorldRecipe.LX(g) - WorldRecipe.X0, WorldRecipe.LS(g), WorldRecipe.MapW, out cs, out cn, out cw);
                Footprints(ArtH, ArtSy, WorldRecipe.LY(g) - WorldRecipe.Y0, WorldRecipe.LS(g), WorldRecipe.MapH, out rs, out rn, out rw);
                cols.Add(cn); rows.Add(rn);
            }
            long n = 0;
            for (int y = 0; y < ArtH; y++)
                for (int x = 0; x < ArtW; x++)
                {
                    bool mine = false;
                    for (int k = 0; k < cols.Count && !mine; k++) mine = cols[k][x] > 0 && rows[k][y] > 0;
                    if (mine) continue;
                    int i = (y * ArtW + x) * 4;
                    if (worldArt[i] != baseArt[i] || worldArt[i + 1] != baseArt[i + 1] || worldArt[i + 2] != baseArt[i + 2] || worldArt[i + 3] != baseArt[i + 3]) n++;
                }
            return n;
        }

        // Lanczos-3 (a = 3, the kernel widened by the shrink factor, weights normalised per output
        // pixel, the window clipped at the edges), separable: rows, then columns. BGR in and out.
        public static byte[] Lanczos3(byte[] bgr, int sw, int sh, int dw, int dh)
        {
            if (bgr == null || bgr.Length != sw * sh * 3 || dw <= 0 || dh <= 0) throw new WorldFail("home compose");
            int[] xs, ys; double[][] wx, wy;
            LanczosTaps(sw, dw, out xs, out wx);
            LanczosTaps(sh, dh, out ys, out wy);
            var mid = new float[dw * sh * 3];
            System.Threading.Tasks.Parallel.For(0, sh, y =>
            {
                for (int x = 0; x < dw; x++)
                {
                    double b = 0, g = 0, r = 0;
                    double[] w = wx[x];
                    for (int k = 0; k < w.Length; k++)
                    {
                        int s = (y * sw + xs[x] + k) * 3;
                        b += w[k] * bgr[s]; g += w[k] * bgr[s + 1]; r += w[k] * bgr[s + 2];
                    }
                    int d = (y * dw + x) * 3;
                    mid[d] = (float)b; mid[d + 1] = (float)g; mid[d + 2] = (float)r;
                }
            });
            var o = new byte[dw * dh * 3];
            System.Threading.Tasks.Parallel.For(0, dh, y =>
            {
                double[] w = wy[y];
                for (int x = 0; x < dw; x++)
                    for (int c = 0; c < 3; c++)
                    {
                        double v = 0;
                        for (int k = 0; k < w.Length; k++) v += w[k] * mid[((ys[y] + k) * dw + x) * 3 + c];
                        o[(y * dw + x) * 3 + c] = (byte)Math.Max(0, Math.Min(255, WCv.Round(v)));
                    }
            });
            return o;
        }

        internal static double LanczosKernel(double x)
        {
            if (x == 0) return 1;
            if (x <= -3 || x >= 3) return 0;
            double px = Math.PI * x;
            return 3 * Math.Sin(px) * Math.Sin(px / 3) / (px * px);
        }

        static void LanczosTaps(int sn, int dn, out int[] start, out double[][] w)
        {
            double scale = (double)sn / dn, ss = Math.Max(1.0, scale), support = 3 * ss;
            start = new int[dn]; w = new double[dn][];
            for (int i = 0; i < dn; i++)
            {
                double centre = (i + .5) * scale;
                int lo = Math.Max(0, (int)Math.Floor(centre - support + .5)), hi = Math.Min(sn, (int)Math.Floor(centre + support + .5));
                var t = new double[hi - lo];
                double sum = 0;
                for (int k = 0; k < t.Length; k++) { t[k] = LanczosKernel((lo + k - centre + .5) / ss); sum += t[k]; }
                for (int k = 0; k < t.Length; k++) t[k] /= sum;
                start[i] = lo; w[i] = t;
            }
        }

        // The two pictures from the art of the games on this PC (art.Maps holds only those): the
        // full world (BGR, W x H) and the overview (the same square, Lanczos-3 to 1440 x 1440), as
        // stored-block PNGs. Fails when the fill has pixels inside a map, when any pixel outside
        // the owned maps is not the fill canvas, or when a picture is not opaque.
        public static void BuildHome(SourceArt art, IList<string> owned, Action<int> progress,
            out KeyValuePair<WorldTile, byte[]> overview, out KeyValuePair<WorldTile, byte[]> full)
        {
            if (progress == null) progress = s => { };
            if (WorldRecipe.W != WorldRecipe.H || owned == null || owned.Count == 0) throw new WorldFail("home compose");
            foreach (var g in owned) if (!art.Maps.ContainsKey(g)) throw new WorldFail("home compose");
            foreach (var g in art.Maps.Keys) if (!owned.Contains(g)) throw new WorldFail("home compose");
            byte[] fill = DecodeFill(FillBytes());
            if (TestTouchFill != null) TestTouchFill(fill);
            long under = FillUnderMaps(fill);
            Log.Info("world: home map fill pixels inside the maps past the rim: " + under);
            if (under != 0) throw new WorldFail("fill under maps");
            progress(3);
            var maps = new Dictionary<string, byte[]>(art.Maps);
            if (owned.Contains("krf"))
            {
                byte[] kf;
                ComposeWorld(fill, art.Maps, true, out kf);
                maps["krf"] = kf;
            }
            progress(4);
            int W = WorldRecipe.W, H = WorldRecipe.H, n = W * H;
            var o = new WorldOutput { W = W, H = H, Bgra = FillOnCanvas(fill), Gap = new bool[n], Ne = new bool[n] };
            for (int i = 0; i < n; i++) o.Gap[i] = true;
            byte[] world = WorldRecipe.WorldImage(o, maps, true);
            if (TestTouchFull != null) TestTouchFull(world);
            long leak = UnownedPixels(world, o.Bgra, owned);
            Log.Info("world: home map pixels outside this PC's maps that are not the fill: " + leak);
            if (leak != 0) throw new WorldFail("unowned pixels");
            progress(6);
            full = Opaque(world, W, H);
            progress(7);
            byte[] side = Lanczos3(world, W, H, OverviewSide, OverviewSide);
            progress(8);
            overview = Opaque(side, OverviewSide, OverviewSide);
            progress(9);
        }

        // BGR as one opaque stored-block RGBA PNG.
        static KeyValuePair<WorldTile, byte[]> Opaque(byte[] bgr, int w, int h)
        {
            if (bgr == null || bgr.Length != w * h * 3) throw new WorldFail("home compose");
            var rgba = new byte[(long)w * h * 4];
            for (int i = 0, j = 0; i < bgr.Length; i += 3, j += 4) { rgba[j] = bgr[i + 2]; rgba[j + 1] = bgr[i + 1]; rgba[j + 2] = bgr[i]; rgba[j + 3] = 255; }
            byte[] png = WorldPng.Encode(rgba, w, h);
            return new KeyValuePair<WorldTile, byte[]>(new WorldTile { W = w, H = h, Bytes = png.Length, Sha256 = Sha(png) }, png);
        }

        internal sealed class HomeIx
        {
            public string Key;
            public List<string> Owned = new List<string>();
            public Dictionary<string, string> Keys = new Dictionary<string, string>();
            public WorldTile Overview, Full;
        }

        public static string HomeIndexText(string key, IList<string> owned, IDictionary<string, string> keys, WorldTile overview, WorldTile full)
        {
            if (overview.W != OverviewSide || overview.H != OverviewSide || overview.Bytes != WorldPng.FileSize(OverviewSide, OverviewSide) ||
                full.W != WorldRecipe.W || full.H != WorldRecipe.H || full.Bytes != WorldPng.FileSize(full.W, full.H)) throw new WorldFail("tile size");
            var sb = new StringBuilder();
            sb.Append("{\n");
            sb.Append("  \"format\": \"").Append(HomeFormat).Append("\",\n");
            sb.Append("  \"v\": ").Append(HomeV).Append(",\n");
            sb.Append("  \"recipe\": {\"id\": \"").Append(RecipeId).Append("\", \"port\": ").Append(Port).Append("},\n");
            sb.Append("  \"owned\": [");
            for (int i = 0; i < owned.Count; i++) sb.Append(i == 0 ? "" : ", ").Append('"').Append(owned[i]).Append('"');
            sb.Append("],\n");
            sb.Append("  \"keys\": {");
            foreach (var g in owned) sb.Append('"').Append(g).Append("\": \"").Append(keys[g]).Append("\", ");
            sb.Append("\"fill\": \"").Append(keys["fill"]).Append("\"},\n");
            sb.Append("  \"home_key\": \"").Append(key).Append("\",\n");
            sb.Append("  \"overview\": {\"w\": ").Append(overview.W).Append(", \"h\": ").Append(overview.H).Append(", \"sha256\": \"").Append(overview.Sha256).Append("\"},\n");
            sb.Append("  \"full\": {\"w\": ").Append(full.W).Append(", \"h\": ").Append(full.H).Append(", \"sha256\": \"").Append(full.Sha256).Append("\"}\n}\n");
            return sb.ToString();
        }

        // The strict reader of home.json: exactly these keys, owned 1 to 3 games in order, keys for
        // exactly those games plus fill, both pictures' sizes fixed (bytes by the formula).
        public static HomeIx ReadHome(byte[] json)
        {
            object root = WorldJson.Parse(json);
            var d = WorldJson.Obj(root, "format", "v", "recipe", "owned", "keys", "home_key", "overview", "full");
            if (WorldJson.Text(d["format"]) != HomeFormat || WorldJson.Int(d["v"], 0, 1000) != HomeV) throw new WorldFail("format");
            var rec = WorldJson.Obj(d["recipe"], "id", "port");
            WorldJson.Text(rec["id"]); WorldJson.Int(rec["port"], 0, 1000000);
            var ol = d["owned"] as List<object>;
            if (ol == null || ol.Count < 1 || ol.Count > 3) throw new WorldFail("games");
            var ix = new HomeIx();
            int last = -1;
            foreach (var o in ol)
            {
                int at = Array.IndexOf(WorldRecipe.Games, WorldJson.Text(o));
                if (at <= last) throw new WorldFail("games");
                last = at;
                ix.Owned.Add(WorldRecipe.Games[at]);
            }
            var names = new List<string>(ix.Owned) { "fill" };
            var keys = WorldJson.Obj(d["keys"], names.ToArray());
            foreach (var g in ix.Owned) ix.Keys[g] = WorldJson.Hex(keys[g]);
            ix.Keys["fill"] = WorldJson.Hex(keys["fill"]);
            ix.Key = WorldJson.Hex(d["home_key"]);
            var ov = WorldJson.Obj(d["overview"], "w", "h", "sha256");
            var fu = WorldJson.Obj(d["full"], "w", "h", "sha256");
            ix.Overview = new WorldTile { W = (int)WorldJson.Int(ov["w"], 1, 8192), H = (int)WorldJson.Int(ov["h"], 1, 8192), Sha256 = WorldJson.Hex(ov["sha256"]) };
            ix.Full = new WorldTile { W = (int)WorldJson.Int(fu["w"], 1, 8192), H = (int)WorldJson.Int(fu["h"], 1, 8192), Sha256 = WorldJson.Hex(fu["sha256"]) };
            if (ix.Overview.W != OverviewSide || ix.Overview.H != OverviewSide || ix.Full.W != WorldRecipe.W || ix.Full.H != WorldRecipe.H) throw new WorldFail("tile size");
            ix.Overview.Bytes = WorldPng.FileSize(OverviewSide, OverviewSide);
            ix.Full.Bytes = WorldPng.FileSize(ix.Full.W, ix.Full.H);
            return ix;
        }

        // section 6 for world\home: the index reads, its key matches, both pictures are there
        // with their sizes and hashes, nothing else is in the folder. null when good.
        // filesSha = HomeFilesSha of the two hashes this check verified (null unless good).
        public static string CheckHome(string dir, string expectedKey, out string filesSha)
        {
            filesSha = null;
            string jp = Path.Combine(dir, HomeIndex);
            if (!Directory.Exists(dir) || !File.Exists(jp)) return "no cache";
            if (IsLink(dir) || IsLink(jp)) return "link in cache path";
            HomeIx ix;
            try { ix = ReadHome(ReadCapped(jp, WorldJson.MaxBytes, "json size")); }
            catch (WorldFail f) { return f.Reason; }
            if (ix.Key != expectedKey) return "keys changed";
            foreach (var one in new[] { new KeyValuePair<string, WorldTile>(OverviewFile, ix.Overview), new KeyValuePair<string, WorldTile>(FullFile, ix.Full) })
            {
                string p = Path.Combine(dir, one.Key);
                if (!File.Exists(p) || IsLink(p)) return "tile missing";
                byte[] b;
                try { b = ReadExact(p, one.Value.Bytes, "tile size"); }
                catch (WorldFail f) { return f.Reason; }
                if (Sha(b) != one.Value.Sha256) return "tile hash";
            }
            foreach (var e in Directory.GetFileSystemEntries(dir))
            {
                string n = Path.GetFileName(e);
                if (n != HomeIndex && n != OverviewFile && n != FullFile) return "unexpected file in cache";
            }
            filesSha = HomeFilesSha(ix.Overview.Sha256, ix.Full.Sha256);
            return null;
        }

        // The home step: "ok", "built", "no games" (nothing on this PC: world\home, if any, goes),
        // or "failed: <reason>". homeVerified = Verified(home key, HomeFilesSha) for WorldHome.PublishHome.
        public static string EnsureHome(string root, IDictionary<string, WorldSource> sources, Action<int> progress, out string homeVerified)
        {
            homeVerified = null;
            if (progress == null) progress = s => { };
            List<string> owned = Owned(sources);
            if (owned.Count == 0)
            {
                Log.Info("world: home map not built (no games)");
                WithdrawHomeCache(root);
                return "no games";
            }
            IDisposable held;
            try { held = TakeLock(root); }
            catch (WorldFail f)
            {
                Log.Info("world: home map failed (" + f.Reason + ")");
                return "failed: " + f.Reason;
            }
            if (held == null)
            {
                Log.Info("world: home map failed (busy)");
                return "failed: busy";
            }
            using (held) return EnsureHomeLocked(root, sources, owned, progress, out homeVerified);
        }

        // No game on this PC: world\home goes through ClearDir (its three names only, by handle)
        // under the builder lock. No world\home: nothing taken, no world\ made.
        static void WithdrawHomeCache(string root)
        {
            string home = Path.Combine(root, HomeDir);
            if (!Directory.Exists(home)) return;
            try
            {
                IDisposable held = TakeLock(root);
                if (held == null) { Log.Info("world: old home map not removed (busy)"); return; }
                using (held) { NoLinks(root); ClearDir(home); }
                Log.Info("world: old home map removed (no games)");
            }
            catch (WorldFail f) { Log.Info("world: old home map not removed (" + f.Reason + ")"); }
            catch (Exception ex) { Log.Info("world: old home map not removed (" + ex.GetType().Name + ")"); }
        }

        static string EnsureHomeLocked(string root, IDictionary<string, WorldSource> sources, List<string> owned, Action<int> progress, out string homeVerified)
        {
            homeVerified = null;
            try
            {
                NoLinks(root);
                SourceArt art = ReadArt(sources, false, owned);
                string key = HomeKey(owned, art.Keys);
                progress(1);
                string home = Path.Combine(root, HomeDir);
                string okFiles;
                string why = CheckHome(home, key, out okFiles);
                string line = " key=" + key.Substring(0, 12) + " games=" + string.Join(",", owned);
                if (why == null)
                {
                    Log.Info("world: home map ok" + line);
                    progress(Steps);
                    homeVerified = Verified(key, okFiles);
                    return "ok";
                }
                Log.Info("world: home map rebuild (" + why + ")" + line);
                ClearDir(Path.Combine(root, HomeTmp), true);
                ClearDir(Path.Combine(root, HomeOld), true);
                progress(2);
                var sw = System.Diagnostics.Stopwatch.StartNew();
                KeyValuePair<WorldTile, byte[]> ov, full;
                BuildHome(art, owned, progress, out ov, out full);
                SourceArt again = ReadArt(sources, false, owned);
                foreach (var g in owned) if (again.Keys[g] != art.Keys[g]) throw new WorldFail("source art changed");
                byte[] idx = Encoding.ASCII.GetBytes(HomeIndexText(key, owned, art.Keys, ov.Key, full.Key));
                if (idx.Length > WorldJson.MaxBytes) throw new WorldFail("json size");
                ReadHome(idx);   // what is written must read back under the reader's own rules
                WriteHome(root, key, idx, ov.Value, full.Value);
                progress(Steps);
                Log.Info("world: home map built in " + (sw.ElapsedMilliseconds / 1000.0).ToString("0.0", CultureInfo.InvariantCulture) + " s" + line);
                homeVerified = Verified(key, HomeFilesSha(ov.Key.Sha256, full.Key.Sha256));
                return "built";
            }
            catch (WorldFail f)
            {
                Log.Info("world: home map failed (" + f.Reason + ")");
                return "failed: " + f.Reason;
            }
            catch (Exception ex)
            {
                Log.Info("world: home map failed (" + ex.GetType().Name + ")");
                return "failed: " + ex.GetType().Name;
            }
        }

        // home.tmp, then the swap, as Write does for world\current.
        static void WriteHome(string root, string key, byte[] idx, byte[] overview, byte[] full)
        {
            NoLinks(root);
            string tmp = Path.Combine(root, HomeTmp), home = Path.Combine(root, HomeDir), old = Path.Combine(root, HomeOld);
            ClearDir(tmp);
            try { ClearDir(old); }
            catch (UnauthorizedAccessException) { throw new WorldFail("old cache left"); }
            catch (IOException) { throw new WorldFail("old cache left"); }
            Directory.CreateDirectory(tmp);
            foreach (var one in new[] { new KeyValuePair<string, byte[]>(OverviewFile, overview), new KeyValuePair<string, byte[]>(FullFile, full), new KeyValuePair<string, byte[]>(HomeIndex, idx) })
                using (var fs = new FileStream(Path.Combine(tmp, one.Key), FileMode.CreateNew, FileAccess.Write, FileShare.None))
                { fs.Write(one.Value, 0, one.Value.Length); fs.Flush(true); }
            if (TestBeforeHomeSwap != null) TestBeforeHomeSwap(tmp);
            string ignored;
            if (CheckHome(tmp, key, out ignored) != null) { ClearDir(tmp); throw new WorldFail("build.tmp changed"); }
            NoLinks(root);
            bool hadHome = Directory.Exists(home);
            if (hadHome)
            {
                try { Directory.Move(home, old); }
                catch (IOException) { ClearDir(tmp); throw new WorldFail("swap"); }
                catch (UnauthorizedAccessException) { ClearDir(tmp); throw new WorldFail("swap"); }
            }
            try { Directory.Move(tmp, home); }
            catch (Exception ex)
            {
                if (!(ex is IOException || ex is UnauthorizedAccessException)) throw;
                if (hadHome) { try { Directory.Move(old, home); } catch (IOException) { } catch (UnauthorizedAccessException) { } }
                throw new WorldFail("swap");
            }
            if (hadHome)
            {
                try { ClearDir(old); }
                catch (WorldFail) { Log.Info("world: old home map left (unexpected file in cache)"); }
                catch (IOException) { Log.Info("world: old home map left (in use)"); }
                catch (UnauthorizedAccessException) { Log.Info("world: old home map left (access denied)"); }
            }
        }
    }
}
