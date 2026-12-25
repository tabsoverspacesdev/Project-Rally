// TASK-710 (designer spec t710 section 1.2): the map clouds Home drifts over the continents of the
// games that are not on this PC. Cut on this PC from the games that are (KR1 and Frontiers: the
// screen_map_animations puff; Origins: its two see-through wisps in screen_map), never committed,
// never embedded, never shipped. The page gets only the cut sprites, never an atlas page.
//
// Where: art\world\clouds\ (the art host serves art\, as for Home's world pictures):
//   cloud_kr1.png, cloud_krf.png, cloud_kro_11.png, cloud_kro_12.png   8-bit RGBA stored-block PNGs,
//                  the frame's f_quad rectangle of its page, straight alpha (trim ignored)
//   clouds.json    {"v": 1, "key": "<64 hex>", "frames": [{"id": .., "w": .., "h": .., "k": .., "sha256": ..}]}
// The world\current tiles, world.json, world\home and their keys are untouched: a cache from an
// older launcher cuts only the clouds (4 small cuts) on its next start. Only those five names (and
// their fixed temps) are ever written, read or removed in that folder; every act is by the name's
// own checked handle (WorldHome's copy step). Bounds (else that game gets no cloud, one log line):
// the page name, the quad inside its page, w and h in 64..512, each file at most 600 KB.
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
using Microsoft.Win32.SafeHandles;

namespace CoopLauncher
{
    internal sealed class CloudFrame
    {
        public string Id;          // kr1 | krf | kro_11 | kro_12
        public int W, H;
        public double K;           // alpha factor (Origins' wisps 1.5)
        public string Sha256;      // of the PNG file
        public byte[] Png;
    }

    internal static class WorldClouds
    {
        public const int CloudV = 1;
        public const string Folder = "clouds";                          // under art\world
        public const string Index = "clouds.json";
        const string IndexTmp = "clouds.json.tmp";
        public const int MinSide = 64, MaxSide = 512, MaxPng = 600 * 1024, MaxIndex = 2048;
        const int MaxPageSide = 4096, MaxPageBytes = 16 * 1024 * 1024;
        // priority order (the lanes pick from it): id, game, Art id, alpha factor
        static readonly string[][] Rows = { new[] { "kr1", "kr1", "cloud" }, new[] { "krf", "krf", "cloud" }, new[] { "kro_11", "kro", "cloud_kro_11" }, new[] { "kro_12", "kro", "cloud_kro_12" } };
        public static readonly string[] Ids = { "kr1", "krf", "kro_11", "kro_12" };
        static readonly Regex FileName = new Regex(@"^cloud_(kr1|krf|kro_11|kro_12)\.png\z");
        static readonly Regex PageName = new Regex(@"^screen_map(_animations)?-[1-9]\.png\z");

        public static bool Name(string n) { return n == Index || (n != null && FileName.IsMatch(n)); }
        public static string FileOf(string id) { return "cloud_" + id + ".png"; }
        static string Tmp(string id) { return "cloud_" + id + ".tmp"; }
        public static double K(string id) { return id.StartsWith("kro", StringComparison.Ordinal) ? 1.5 : 1.0; }

        // For tests: a cut's bounds check removed (the mutant).
        internal static bool TestNoBounds { get; set; }

        // The key of what would be cut: the owned games' art folders and their cloud frames.
        public static string Key(IDictionary<string, WorldSource> sources)
        {
            var sb = new StringBuilder("rally-clouds/1\n").Append(CloudV);
            foreach (var r in Rows)
            {
                WorldSource s; ArtFrame f;
                if (sources == null || !sources.TryGetValue(r[1], out s) || s == null || s.Clouds == null || !s.Clouds.TryGetValue(r[2], out f) || f == null) continue;
                sb.Append('\n').Append(r[0]).Append('=').Append(Path.GetFileName(s.ArtDir ?? "")).Append('/').Append(f.page).Append('@')
                    .Append(f.x).Append(',').Append(f.y).Append(',').Append(f.w).Append(',').Append(f.h);
            }
            return Sha(Encoding.ASCII.GetBytes(sb.ToString()));
        }

        // Every owned game's frames, cut, in priority order; a refused one is logged and left out.
        // krf is dropped when its PNG equals kr1's (the shipped games' puff is the same picture).
        public static List<CloudFrame> Cut(IDictionary<string, WorldSource> sources)
        {
            var o = new List<CloudFrame>();
            var pages = new Dictionary<string, byte[]>();
            var dims = new Dictionary<string, int[]>();
            foreach (var r in Rows)
            {
                WorldSource s; ArtFrame f;
                if (sources == null || !sources.TryGetValue(r[1], out s) || s == null) continue;
                if (s.Clouds == null || !s.Clouds.TryGetValue(r[2], out f) || f == null) { Log.Info("world: clouds " + r[0] + " refused (no frame)"); continue; }
                try
                {
                    if (f.page == null || !PageName.IsMatch(f.page)) throw new WorldFail("page name");
                    string pk = r[1] + "/" + f.page;
                    byte[] page;
                    if (!pages.TryGetValue(pk, out page)) { int pw, ph; page = DecodePage(Path.Combine(s.ArtDir, f.page), out pw, out ph); pages[pk] = page; dims[pk] = new[] { pw, ph }; }
                    int[] d = dims[pk];
                    var c = CutOne(page, d[0], d[1], f.x, f.y, f.w, f.h);
                    c.Id = r[0]; c.K = K(r[0]);
                    if (c.Id == "krf" && o.Count > 0 && o[0].Id == "kr1" && o[0].Sha256 == c.Sha256) continue;
                    o.Add(c);
                }
                catch (WorldFail ex) { Log.Info("world: clouds " + r[0] + " refused (" + ex.Reason + ")"); }
                catch (Exception ex) { Log.Info("world: clouds " + r[0] + " refused (" + ex.GetType().Name + ")"); }
            }
            return o;
        }

        // One quad of a BGRA page (pw x ph) as an RGBA PNG.
        internal static CloudFrame CutOne(byte[] page, int pw, int ph, int x, int y, int w, int h)
        {
            if (!TestNoBounds && (w < MinSide || h < MinSide || w > MaxSide || h > MaxSide)) throw new WorldFail("size");
            // by subtraction: x + w could wrap
            if (!TestNoBounds && (x < 0 || y < 0 || x > pw - w || y > ph - h)) throw new WorldFail("outside page");
            if (page == null || page.Length != pw * ph * 4 || w <= 0 || h <= 0) throw new WorldFail("size");
            var rgba = new byte[w * h * 4];
            for (int r = 0; r < h; r++)
                for (int c = 0; c < w; c++)
                {
                    int sx = x + c, sy = y + r, d = (r * w + c) * 4;
                    if (sx < 0 || sy < 0 || sx >= pw || sy >= ph) continue;   // only a mutant without bounds gets here
                    int s = (sy * pw + sx) * 4;
                    rgba[d] = page[s + 2]; rgba[d + 1] = page[s + 1]; rgba[d + 2] = page[s]; rgba[d + 3] = page[s + 3];
                }
            byte[] png = WorldPng.Encode(rgba, w, h);
            if (png.Length > MaxPng) throw new WorldFail("size");
            return new CloudFrame { W = w, H = h, Png = png, Sha256 = Sha(png) };
        }

        // A cached atlas page, BGRA: byte cap, not a link, PNG signature and IHDR (at most 4096 a side)
        // checked before GDI+ sees it (from a stream, never a path); LockBits on the decoded image itself.
        internal static byte[] DecodePage(string path, out int pw, out int ph)
        {
            pw = ph = 0;
            // W15d S710-2: one handle on the name itself (no link followed, one link only, size capped)
            byte[] b;
            try { b = WorldHome.ReadOneFile(path, -1, MaxPageBytes); }
            catch (WorldFail) { throw new WorldFail("art read"); }
            byte[] sig = { 137, 80, 78, 71, 13, 10, 26, 10 };
            if (b.Length < 33) throw new WorldFail("art read");
            for (int i = 0; i < 8; i++) if (b[i] != sig[i]) throw new WorldFail("art read");
            if (Encoding.ASCII.GetString(b, 12, 4) != "IHDR") throw new WorldFail("art read");
            uint w = ((uint)b[16] << 24) | ((uint)b[17] << 16) | ((uint)b[18] << 8) | b[19];
            uint h = ((uint)b[20] << 24) | ((uint)b[21] << 16) | ((uint)b[22] << 8) | b[23];
            if (w < 1 || h < 1 || w > MaxPageSide || h > MaxPageSide) throw new WorldFail("art read");
            using (var ms = new MemoryStream(b, false))
            using (var img = Image.FromStream(ms, false, true))
            {
                var bmp = img as Bitmap;
                if (bmp == null || bmp.Width != w || bmp.Height != h) throw new WorldFail("art read");
                var data = bmp.LockBits(new Rectangle(0, 0, (int)w, (int)h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
                try
                {
                    var o = new byte[w * h * 4];
                    for (int y = 0; y < h; y++) Marshal.Copy(data.Scan0 + y * data.Stride, o, (int)(y * w * 4), (int)(w * 4));
                    pw = (int)w; ph = (int)h;
                    return o;
                }
                finally { bmp.UnlockBits(data); }
            }
        }

        public static string IndexText(string key, IList<CloudFrame> frames)
        {
            var sb = new StringBuilder();
            sb.Append("{\"v\": ").Append(CloudV).Append(", \"key\": \"").Append(key).Append("\", \"frames\": [");
            for (int i = 0; i < frames.Count; i++)
            {
                var f = frames[i];
                sb.Append(i == 0 ? "" : ", ").Append("{\"id\": \"").Append(f.Id).Append("\", \"w\": ").Append(f.W).Append(", \"h\": ").Append(f.H)
                    .Append(", \"k\": ").Append(WorldJson.N(f.K)).Append(", \"sha256\": \"").Append(f.Sha256).Append("\"}");
            }
            sb.Append("]}\n");
            return sb.ToString();
        }

        // The strict reader: exactly these keys, ids in priority order, no repeats, sizes in bounds.
        public static List<CloudFrame> ReadIndex(byte[] json, out string key)
        {
            key = null;
            if (json == null || json.Length > MaxIndex) throw new WorldFail("json size");
            var d = WorldJson.Obj(WorldJson.Parse(json), "v", "key", "frames");
            if (WorldJson.Int(d["v"], 0, 1000) != CloudV) throw new WorldFail("format");
            key = WorldJson.Hex(d["key"]);
            var l = d["frames"] as List<object>;
            if (l == null || l.Count > Ids.Length) throw new WorldFail("json schema");
            var o = new List<CloudFrame>();
            int last = -1;
            foreach (var e in l)
            {
                var f = WorldJson.Obj(e, "id", "w", "h", "k", "sha256");
                int at = Array.IndexOf(Ids, WorldJson.Text(f["id"]));
                if (at <= last) throw new WorldFail("json schema");
                last = at;
                var c = new CloudFrame { Id = Ids[at], W = (int)WorldJson.Int(f["w"], MinSide, MaxSide), H = (int)WorldJson.Int(f["h"], MinSide, MaxSide), K = WorldJson.Dbl(f["k"]), Sha256 = WorldJson.Hex(f["sha256"]) };
                if (c.K != K(c.Id) || WorldPng.FileSize(c.W, c.H) > MaxPng) throw new WorldFail("json schema");
                o.Add(c);
            }
            return o;
        }

        // The step, under the builder lock (WorldCache.TakeLock on worldRoot): the frames Home may
        // draw (each read back from art\world\clouds and checked), cut again only when clouds.json is
        // missing, of another v or key, or a file fails its check. No game: the names go, none listed.
        public static List<CloudFrame> Ensure(string worldRoot, string artDir, IDictionary<string, WorldSource> sources)
        {
            var none = new List<CloudFrame>();
            try
            {
                bool any = false;
                if (sources != null) foreach (var s in sources.Values) if (s != null) any = true;
                if (!any)
                {
                    if (Directory.Exists(Path.Combine(artDir, WorldHome.Folder, Folder))) Withdraw(worldRoot, artDir);
                    return none;
                }
                IDisposable held = WorldCache.TakeLock(worldRoot);
                if (held == null) { Log.Info("world: clouds not served (busy)"); return none; }
                using (held) return EnsureLocked(artDir, sources);
            }
            catch (WorldFail f) { Log.Info("world: clouds not served (" + f.Reason + ")"); return none; }
            catch (Exception ex) { Log.Info("world: clouds not served (" + ex.GetType().Name + ")"); return none; }
        }

        // For tests: runs after a cut (so a row sees whether the step cut or kept).
        internal static Action TestAfterCut { get; set; }

        static List<CloudFrame> EnsureLocked(string artDir, IDictionary<string, WorldSource> sources)
        {
            string world = Path.Combine(artDir, WorldHome.Folder), dir = Path.Combine(world, Folder);
            foreach (var p in new[] { artDir, world, dir })
                if (WorldHome.IsLinkPath(p)) throw new WorldFail("link in cache path");
            Directory.CreateDirectory(dir);
            string key = Key(sources);
            using (SafeFileHandle d = WorldHome.PinFolder(dir))
            {
                List<CloudFrame> kept = Kept(dir, key);
                if (kept != null) { Log.Info("world: clouds ok (" + kept.Count + " frames)"); return kept; }
                List<CloudFrame> cut = Cut(sources);
                if (TestAfterCut != null) TestAfterCut();
                // the index first goes (a half-written set never reads as good), then the pictures, then the index
                WorldHome.RemoveNames(dir, new[] { IndexTmp, Index });
                var keep = new HashSet<string>();
                foreach (var c in cut)
                {
                    WorldHome.CopyInto(d, dir, FileOf(c.Id), Tmp(c.Id), c.Png, c.Sha256);
                    keep.Add(c.Id);
                }
                var stale = new List<string>();
                foreach (var id in Ids) { stale.Add(Tmp(id)); if (!keep.Contains(id)) stale.Add(FileOf(id)); }
                WorldHome.RemoveNames(dir, stale.ToArray());
                byte[] idx = Encoding.ASCII.GetBytes(IndexText(key, cut));
                string back;
                ReadIndex(idx, out back);   // what is written must read back under the reader's own rules
                WorldHome.CopyInto(d, dir, Index, IndexTmp, idx, Sha(idx));
                List<CloudFrame> now = Kept(dir, key);
                if (now == null) throw new WorldFail("tile hash");
                Log.Info("world: clouds cut (" + now.Count + " frames: " + string.Join(",", now.ConvertAll(x => x.Id)) + ")");
                return now;
            }
        }

        // The listed frames when clouds.json reads, has this key and every file checks (exact size by
        // the formula, at most MaxPng, its hash, the PNG walk with its listed size); else null.
        static List<CloudFrame> Kept(string dir, string key)
        {
            try
            {
                byte[] idx = WorldHome.ReadOneFile(Path.Combine(dir, Index), -1, MaxIndex);
                string k;
                List<CloudFrame> list = ReadIndex(idx, out k);
                if (k != key) return null;
                foreach (var c in list)
                {
                    long n = WorldPng.FileSize(c.W, c.H);
                    byte[] png = WorldHome.ReadOneFile(Path.Combine(dir, FileOf(c.Id)), n, n);
                    if (Sha(png) != c.Sha256 || !WorldPng.Valid(png, c.W, c.H)) return null;
                    c.Png = png;
                }
                return list;
            }
            catch (WorldFail) { return null; }
        }

        // No game on this PC: the five names and their temps go, by handle, under the builder lock.
        public static void Withdraw(string worldRoot, string artDir)
        {
            try
            {
                string dir = Path.Combine(artDir, WorldHome.Folder, Folder);
                if (!Directory.Exists(dir)) return;
                IDisposable held = Directory.Exists(worldRoot) ? WorldCache.TakeLock(worldRoot) : null;
                if (Directory.Exists(worldRoot) && held == null) { Log.Info("world: clouds not removed (busy)"); return; }
                using (held)
                {
                    foreach (var p in new[] { artDir, Path.Combine(artDir, WorldHome.Folder), dir })
                        if (WorldHome.IsLinkPath(p)) throw new WorldFail("link in cache path");
                    var names = new List<string> { IndexTmp, Index };
                    foreach (var id in Ids) { names.Add(Tmp(id)); names.Add(FileOf(id)); }
                    using (WorldHome.PinFolder(dir))
                        if (WorldHome.RemoveNames(dir, names.ToArray())) Log.Info("world: clouds removed (no games)");
                }
            }
            catch (WorldFail f) { Log.Info("world: clouds not removed (" + f.Reason + ")"); }
            catch (Exception ex) { Log.Info("world: clouds not removed (" + ex.GetType().Name + ")"); }
        }

        // The page's list: id, size, alpha factor and the art host URL (?k= the file's hash).
        public static List<object> PageList(string artHost, IList<CloudFrame> frames)
        {
            var o = new List<object>();
            if (frames == null) return o;
            foreach (var c in frames)
                o.Add(new Dictionary<string, object>
                {
                    { "id", c.Id }, { "w", c.W }, { "h", c.H }, { "k", c.K },
                    { "url", "https://" + artHost + "/" + WorldHome.Folder + "/" + Folder + "/" + FileOf(c.Id) + "?k=" + c.Sha256.Substring(0, WorldHome.KeyChars) },
                });
            return o;
        }

        static string Sha(byte[] b)
        {
            using (var h = SHA256.Create())
            {
                var sb = new StringBuilder(64);
                foreach (byte x in h.ComputeHash(b)) sb.Append(x.ToString("x2", CultureInfo.InvariantCulture));
                return sb.ToString();
            }
        }
    }
}
