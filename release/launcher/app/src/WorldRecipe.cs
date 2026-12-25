// TASK-646: a faithful C# port of the owner's ocean recipe (his world-map handoff,
// ocean-recipe/, 2026-12-20): masks.py, ocean.py sea_texture, fill.py, strips.py, coast.py,
// fog.py and compose.py's islands and final layer, as updated 21:03 (coast.py's hand-over fix),
// and launcher/launcher_background.py. Same seeds (ocean 7, fill 11, fog 5, coast 23), same
// draw order. Python line numbers are in the comments. The three map images
// are inputs only: nothing here writes to them (WorldBuild checks that, section 8 of
// release/launcher/world-cache-format.md). Colour work is BGR, as OpenCV's.
using System;
using System.Collections.Generic;
using System.Threading.Tasks;

namespace CoopLauncher
{
    internal sealed class WorldInputs
    {
        public byte[] Kr1, Krf, Kro;          // 1920 x 1080 BGR, each game's map_bg frame
        public byte[] CloudMass, CloudField;  // BGRA, cut from Origins' screen_map-2 page
        public int MassW, MassH, FieldW, FieldH;
        public byte[] Map(string k) { return k == "kr1" ? Kr1 : (k == "krf" ? Krf : Kro); }
    }

    internal sealed class WorldOutput
    {
        public int W, H;
        public byte[] Bgra;      // the fill layer (ocean_fill.png), W x H, straight alpha
        public bool[] Cover;     // pixel centre inside a map rectangle
        public bool[] Gap, Ne, NewLand;   // southern gap, top-right bank, new land + cliffs (for the comparison test)
        public sbyte[] Seg;      // coast.py seg_of: 1 KR1/Frontiers corner, 2 Frontiers' south, 3 Origins' east
        public bool[] River, Island;   // the river's water (ra > 0) and the pasted islands (a > 0), for the comparison
    }

    internal static class WorldRecipe
    {
        public const int MapW = 1920, MapH = 1080;
        // v9 (the owner, 2026-12-21 23:44, TASK-699): world-native-v9's 1:1 layout, Frontiers over KR1
        public static readonly string[] Order = { "kro", "kr1", "krf" };   // bottom to top
        public static readonly string[] Games = { "kr1", "krf", "kro" };
        // world units = KR1 map pixels; every map at scale 1. The static ctor derives
        // X0 -462, Y0 0, W = H = 3396 from these (methods, so no field-initializer order trap).
        public static double LX(string k) { return k == "kr1" ? 0.0 : (k == "krf" ? 1014.0 : -462.0); }
        public static double LY(string k) { return k == "kr1" ? 0.0 : (k == "krf" ? 660.0 : 2316.0); }
        public static double LS(string k) { return 1.0; }
        public static readonly double X0, Y0, X1, Y1;
        public static readonly int W, H;
        public const int SeedOcean = 7, SeedFill = 11, SeedFog = 5, SeedCoast = 23;

        static WorldRecipe()
        {
            X0 = double.MaxValue; Y0 = double.MaxValue; X1 = double.MinValue; Y1 = double.MinValue;
            foreach (var k in Games)
            {
                X0 = Math.Min(X0, LX(k)); Y0 = Math.Min(Y0, LY(k));
                X1 = Math.Max(X1, LX(k) + 1920 * LS(k)); Y1 = Math.Max(Y1, LY(k) + 1080 * LS(k));
            }
            W = (int)Math.Ceiling(X1 - X0); H = (int)Math.Ceiling(Y1 - Y0);   // ocean.py:11-13
        }

        static void Rect(string k, out double x, out double y, out double w, out double h)
        {
            x = LX(k) - X0; y = LY(k) - Y0; w = 1920 * LS(k); h = 1080 * LS(k);
        }

        static float Clip(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }
        static byte Trunc(float v) { return (byte)(v < 0 ? 0 : (v > 255 ? 255 : (int)v)); }   // np.clip(..).astype(uint8)

        // ---------- masks.py ----------
        public static byte[] SeaMask(string g, byte[] bgr)
        {
            byte[] m = SeaRaw(g, bgr, MapW * MapH);
            m = WCv.Morph(WCv.Morph(m, MapW, MapH, 9, true), MapW, MapH, 9, false);    // CLOSE
            m = WCv.Morph(WCv.Morph(m, MapW, MapH, 9, false), MapW, MapH, 9, true);    // OPEN
            return m;
        }

        // masks.py's raw HSV range test for game g on n BGR pixels (255 = sea), before the morphology
        public static byte[] SeaRaw(string g, byte[] bgr, int n)
        {
            var h = new byte[n]; var s = new byte[n]; var v = new byte[n];
            WCv.Hsv(bgr, n, h, s, v);
            int[] lo, hi;
            if (g == "kr1") { lo = new[] { 86, 70, 130 }; hi = new[] { 100, 135, 230 }; }
            else if (g == "krf") { lo = new[] { 86, 70, 130 }; hi = new[] { 102, 135, 230 }; }
            else { lo = new[] { 78, 140, 130 }; hi = new[] { 92, 215, 235 }; }
            var m = new byte[n];
            for (int i = 0; i < n; i++)
                if (h[i] >= lo[0] && h[i] <= hi[0] && s[i] >= lo[1] && s[i] <= hi[1] && v[i] >= lo[2] && v[i] <= hi[2]) m[i] = 255;
            return m;
        }

        // ---------- ocean.py sea_texture (ocean.py:44-78), rng seed 7 shared by both calls ----------
        static Plane[] SeaTexture(string[] keys, Dictionary<string, byte[]> sea, WorldInputs inp, Pcg64 rng)
        {
            const int P = 112, STEP = 72;
            var pool = new List<byte[]>();
            foreach (var k in keys)
            {
                byte[] im = inp.Map(k);
                byte[] deep = WCv.Morph(sea[k], MapW, MapH, 7, false);
                int x0, y0, x1, y1;
                if (k == "kr1") { x0 = 0; y0 = 820; x1 = 760; y1 = 1080; }
                else if (k == "krf") { x0 = 0; y0 = 560; x1 = 470; y1 = 1080; }
                else { x0 = 0; y0 = 0; x1 = 1920; y1 = 160; }
                var ii = new int[(MapH + 1) * (MapW + 1)];
                for (int y = 0; y < MapH; y++)
                {
                    int rs = 0;
                    for (int x = 0; x < MapW; x++)
                    {
                        rs += deep[y * MapW + x] > 0 ? 1 : 0;
                        ii[(y + 1) * (MapW + 1) + x + 1] = ii[y * (MapW + 1) + x + 1] + rs;
                    }
                }
                for (int y = y0; y < y1 - P; y += 12)
                    for (int x = x0; x < x1 - P; x += 12)
                    {
                        int sum = ii[(y + P) * (MapW + 1) + x + P] - ii[y * (MapW + 1) + x + P] - ii[(y + P) * (MapW + 1) + x] + ii[y * (MapW + 1) + x];
                        if (sum != P * P) continue;
                        var p = new byte[P * P * 3];
                        for (int r = 0; r < P; r++) Buffer.BlockCopy(im, ((y + r) * MapW + x) * 3, p, r * P * 3, P * 3);
                        pool.Add(p);
                    }
            }
            if (pool.Count == 0) throw new InvalidOperationException("no sea patches");
            var pm = new double[pool.Count][];
            var mean = new double[3];
            for (int i = 0; i < pool.Count; i++)
            {
                pm[i] = new double[3];
                for (int q = 0; q < P * P; q++) for (int c = 0; c < 3; c++) pm[i][c] += pool[i][q * 3 + c];
                for (int c = 0; c < 3; c++) { pm[i][c] /= P * P; mean[c] += pm[i][c]; }
            }
            for (int c = 0; c < 3; c++) mean[c] /= pool.Count;
            var pf = new float[pool.Count][];
            for (int i = 0; i < pool.Count; i++)
            {
                pf[i] = new float[P * P * 3];
                for (int q = 0; q < P * P; q++)
                    for (int c = 0; c < 3; c++)
                    {
                        double v = (double)(float)pool[i][q * 3 + c] - pm[i][c] + mean[c];
                        pf[i][q * 3 + c] = (float)(v < 0 ? 0 : (v > 255 ? 255 : v));
                    }
            }
            var a = new float[P * P];
            double[] g = WCv.Linspace(-1, 1, P);
            for (int y = 0; y < P; y++)
                for (int x = 0; x < P; x++)
                {
                    double r = Math.Max(Math.Abs(g[x]), Math.Abs(g[y]));
                    double v = (1 - r) * 5.0; v = v < .03 ? .03 : (v > 1 ? 1 : v);
                    float f = (float)v; a[y * P + x] = f * f;
                }
            var acc = new[] { new Plane(W, H), new Plane(W, H), new Plane(W, H) };
            var wsum = new Plane(W, H);
            for (int i = 0; i < wsum.D.Length; i++) wsum.D[i] = 1e-4f;
            for (int y = -P / 2; y < H; y += STEP)
                for (int x = -P / 2; x < W; x += STEP)
                {
                    float[] p = pf[rng.Integers(0, pool.Count)];
                    bool flip = rng.Random() < .5;
                    int jx = x + (int)rng.Integers(-12, 13), jy = y + (int)rng.Integers(-12, 13);
                    int sx0 = Math.Max(jx, 0), sy0 = Math.Max(jy, 0), sx1 = Math.Min(jx + P, W), sy1 = Math.Min(jy + P, H);
                    if (sx1 <= sx0 || sy1 <= sy0) continue;
                    for (int yy = sy0; yy < sy1; yy++)
                    {
                        int py = yy - jy;
                        for (int xx = sx0; xx < sx1; xx++)
                        {
                            int px = xx - jx;
                            float pa = a[py * P + px];
                            int src = (py * P + (flip ? P - 1 - px : px)) * 3, o = yy * W + xx;
                            acc[0].D[o] += p[src] * pa; acc[1].D[o] += p[src + 1] * pa; acc[2].D[o] += p[src + 2] * pa;
                            wsum.D[o] += pa;
                        }
                    }
                }
            var tex = new[] { new Plane(W, H), new Plane(W, H), new Plane(W, H) };
            bool anyLow = false;
            for (int o = 0; o < W * H; o++)
            {
                for (int c = 0; c < 3; c++) tex[c].D[o] = acc[c].D[o] / wsum.D[o];
                if (wsum.D[o] < .02f) anyLow = true;
            }
            if (anyLow) FillLow(tex, acc, wsum);
            return tex;
        }

        // Where wsum < .02 the texture is the blurred patches over the blurred weights. TASK-682:
        // the blurs are read only there, so they run only in the bounding box of those pixels.
        // Internal for the row that checks the box against the full blur (this build's patch
        // layout never leaves a pixel under .02, so no world build reaches it).
        internal static void FillLow(Plane[] tex, Plane[] acc, Plane wsum)
        {
            int W = wsum.W, H = wsum.H;
            int lx0 = W, ly0 = H, lx1 = 0, ly1 = 0;
            for (int y = 0; y < H; y++)
                for (int x = 0; x < W; x++)
                    if (wsum.D[y * W + x] < .02f) { if (x < lx0) lx0 = x; if (x >= lx1) lx1 = x + 1; if (y < ly0) ly0 = y; if (y >= ly1) ly1 = y + 1; }
            Plane wb = WCv.Gaussian(wsum, 20, lx0, ly0, lx1, ly1);
            for (int c = 0; c < 3; c++)
            {
                Plane ab = WCv.Gaussian(acc[c], 20, lx0, ly0, lx1, ly1);
                for (int o = 0; o < W * H; o++) if (wsum.D[o] < .02f) tex[c].D[o] = ab.D[o] / wb.D[o];
            }
        }

        // world -> map reflected across its edge (fill.py:59-62, fog.py:24-25, coast.py:85-87)
        static void MirrorUV(string k, int x, int y, out float u, out float v, out float uc, out float vc)
        {
            float s = (float)LS(k);
            u = ((x + (float)X0) - (float)LX(k)) / s;
            v = ((y + (float)Y0) - (float)LY(k)) / s;
            uc = Clip(u, 0, 1919); vc = Clip(v, 0, 1079);
            u = u < 0 ? -u : (u > 1919 ? 2 * 1919 - u : u);
            v = v < 0 ? -v : (v > 1079 ? 2 * 1079 - v : v);
            u = Clip(u, 0, 1919); v = Clip(v, 0, 1079);
        }

        // TASK-682: MirrorUV with the game's floats looked up once, not per pixel (the same
        // float expressions, so the same values).
        sealed class Mir
        {
            public readonly float S, Lx, Ly, X0f, Y0f; public readonly byte[] Img;
            public Mir(string k, WorldInputs inp) { S = (float)LS(k); Lx = (float)LX(k); Ly = (float)LY(k); X0f = (float)X0; Y0f = (float)Y0; Img = inp == null ? null : inp.Map(k); }
        }
        static void MirrorUV(Mir m, int x, int y, out float u, out float v)
        {
            float s = m.S;
            u = ((x + m.X0f) - m.Lx) / s;
            v = ((y + m.Y0f) - m.Ly) / s;
            u = u < 0 ? -u : (u > 1919 ? 2 * 1919 - u : u);
            v = v < 0 ? -v : (v > 1079 ? 2 * 1079 - v : v);
            u = Clip(u, 0, 1919); v = Clip(v, 0, 1079);
        }

        static float[] Dist(string k)
        {
            double rx, ry, rw, rh; Rect(k, out rx, out ry, out rw, out rh);
            float fx0 = (float)rx, fx1 = (float)(rx + rw), fy0 = (float)ry, fy1 = (float)(ry + rh);
            var d = new float[W * H];
            Parallel.For(0, H, y =>
            {
                for (int x = 0; x < W; x++)
                {
                    float dx = Math.Max(Math.Max(fx0 - x, x - fx1), 0f), dy = Math.Max(Math.Max(fy0 - y, y - fy1), 0f);
                    d[y * W + x] = (float)Math.Sqrt((double)dx * dx + (double)dy * dy);
                }
            });
            return d;
        }

        static float[] SmoothNoise(Pcg64 rng, double sigma, float amp)
        {
            var n = new Plane(W, H);
            for (int i = 0; i < n.D.Length; i++) n.D[i] = (float)rng.Uniform(-1, 1);
            Plane b = WCv.Gaussian(n, sigma);
            float m = 0;
            foreach (float v in b.D) m = Math.Max(m, Math.Abs(v));
            float div = (float)(m + 1e-6);
            for (int i = 0; i < b.D.Length; i++) b.D[i] = b.D[i] / div * amp;
            return b.D;
        }

        // ---------- the whole recipe ----------
        public static WorldOutput Build(WorldInputs inp, Action<int> step)
        {
            var sea = new Dictionary<string, byte[]>();
            foreach (var g in Games) sea[g] = SeaMask(g, inp.Map(g));
            WorldClock.Lap("masks");
            step(2);

            // fill.py: plain_maps cover (fill.py:22-34), gap (:41)
            var cover = new bool[W * H]; var gap = new bool[W * H];
            foreach (var k in Order)
            {
                double rx, ry, rw, rh; Rect(k, out rx, out ry, out rw, out rh);
                float a0 = (float)rx, a1 = (float)(rx + rw), b0 = (float)ry, b1 = (float)(ry + rh);
                for (int y = 0; y < H; y++)
                {
                    float cy = y + .5f;
                    if (!(cy >= b0 && cy < b1)) continue;
                    for (int x = 0; x < W; x++) { float cx = x + .5f; if (cx >= a0 && cx < a1) cover[y * W + x] = true; }
                }
            }
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) gap[y * W + x] = !cover[y * W + x] && (y + (float)Y0 >= 1080);
            WorldClock.Lap("cover");

            var rng7 = new Pcg64(SeedOcean);
            Plane[] blue = SeaTexture(new[] { "kr1", "krf" }, sea, inp, rng7);
            WorldClock.Lap("seatex_blue");
            step(3);
            Plane[] teal = SeaTexture(new[] { "kro" }, sea, inp, rng7);
            WorldClock.Lap("seatex_teal");
            step(4);
            byte[] water = Fill(inp, sea, cover, gap, blue, teal);
            blue = null; teal = null;
            WorldClock.Lap("fill_rest");
            step(5);
            bool[] newland, river; sbyte[] seg;
            byte[] coast = Coast(inp, sea, cover, gap, water, out newland, out seg, out river);
            water = null;
            WorldClock.Lap("coast_rest");
            step(6);
            bool[] ne;
            byte[] fog = Fog(inp, cover, out ne);
            WorldClock.Lap("fog_rest");
            step(7);
            var island = new bool[W * H];
            byte[] bgra = Compose(inp, sea, coast, newland, gap, fog, ne, island);
            WorldClock.Lap("compose");
            step(8);
            return new WorldOutput { W = W, H = H, Bgra = bgra, Cover = cover, Gap = gap, Ne = ne, NewLand = newland, Seg = seg, River = river, Island = island };
        }

        // ---------- fill.py main (fill.py:37-109) ----------
        static byte[] Fill(WorldInputs inp, Dictionary<string, byte[]> sea, bool[] cover, bool[] gap, Plane[] blue, Plane[] teal)
        {
            var rng = new Pcg64(SeedFill);
            var dist = new Dictionary<string, float[]>();
            foreach (var k in Order) dist[k] = Dist(k);
            WorldClock.Lap("fill_dist");
            int n = W * H;
            var near = new byte[n]; var dmin = new float[n];
            float[][] dO = { dist[Order[0]], dist[Order[1]], dist[Order[2]] };
            Parallel.For(0, H, y =>
            {
                for (int i = y * W; i < y * W + W; i++)
                {
                    int best = 0; float bv = dO[0][i];
                    for (int j = 1; j < 3; j++) { float v = dO[j][i]; if (v < bv) { bv = v; best = j; } }
                    near[i] = (byte)best; dmin[i] = bv;
                }
            });
            WorldClock.Lap("fill_near");
            float[] sn = SmoothNoise(rng, 90, 260);
            WorldClock.Lap("fill_noise90");
            // smooth_noise(40, 26) + smooth_noise(10, 8) feed only ext_land, which fill.py leaves empty
            var ocean = new[] { new Plane(W, H), new Plane(W, H), new Plane(W, H) };
            float[] dKro = dist["kro"], dKr1 = dist["kr1"], dKrf = dist["krf"];
            Parallel.For(0, H, y =>
            {
                for (int i = y * W; i < y * W + W; i++)
                {
                    float dt = dKro[i], db = Math.Min(dKr1[i], dKrf[i]);
                    float wt = (float)(1 / (1 + Math.Exp(-((db - dt - 200 + sn[i]) / 230.0f))));
                    for (int c = 0; c < 3; c++) ocean[c].D[i] = blue[c].D[i] * (1 - wt) + teal[c].D[i] * wt;
                }
            });
            sn = null; dist = null;

            // mirror each map across its own edge into the gap next to it (fill.py:56-67)
            var mir = new[] { new Plane(W, H), new Plane(W, H), new Plane(W, H) };
            var mirSea = new float[n];
            var smf = new Dictionary<string, float[]>();
            foreach (var k in Order)
            {
                var f = new float[MapW * MapH];
                for (int i = 0; i < f.Length; i++) f[i] = sea[k][i] / 255f;
                smf[k] = f;
            }
            Mir[] mo = { new Mir(Order[0], inp), new Mir(Order[1], inp), new Mir(Order[2], inp) };
            float[][] smo = { smf[Order[0]], smf[Order[1]], smf[Order[2]] };
            Parallel.For(0, H, y =>
            {
                var px = new int[3];
                for (int x = 0; x < W; x++)
                {
                    int i = y * W + x;
                    if (!gap[i]) continue;
                    int j = near[i];
                    float u, v; MirrorUV(mo[j], x, y, out u, out v);
                    WCv.RemapU8(mo[j].Img, MapW, MapH, u, v, true, px);
                    for (int c = 0; c < 3; c++) mir[c].D[i] = px[c];
                    mirSea[i] = WCv.RemapF(smo[j], MapW, MapH, u, v);
                }
            });

            WorldClock.Lap("fill_mirror");
            // colour match to each map's own water (fill.py:76-84)
            var seaw = new Plane(W, H);
            for (int i = 0; i < n; i++) seaw.D[i] = gap[i] && dmin[i] < 260 ? Clip(mirSea[i], 0, 1) : 0;
            // TASK-682: ocean is read only on gap pixels, and there fade is 0 unless dmin < 450,
            // so the blurs and the correction are worked out only in the bounding box of
            // gap & dmin < 450 (the windowed blur equals the full blur inside its window).
            int mx0 = W, my0 = H, mx1 = 0, my1 = 0;
            for (int y = 0; y < H; y++)
                for (int x = 0; x < W; x++)
                {
                    int i = y * W + x;
                    if (gap[i] && dmin[i] < 450) { if (x < mx0) mx0 = x; if (x >= mx1) mx1 = x + 1; if (y < my0) my0 = y; if (y >= my1) my1 = y + 1; }
                }
            Plane known = WCv.Gaussian(seaw, 45, mx0, my0, mx1, my1);
            for (int c = 0; c < 3; c++)
            {
                var d = new Plane(W, H);
                float[] mc = mir[c].D, oc = ocean[c].D;
                Parallel.For(0, H, y => { for (int i = y * W; i < y * W + W; i++) d.D[i] = (mc[i] - oc[i]) * seaw.D[i]; });
                Plane bd = WCv.Gaussian(d, 45, mx0, my0, mx1, my1);
                Parallel.For(my0, Math.Max(my0, my1), y =>
                {
                    for (int i = y * W + mx0; i < y * W + mx1; i++)
                    {
                        float corr = bd.D[i] / (known.D[i] + 1e-4f);
                        float fade = (float)Math.Pow(Clip(1 - dmin[i] / 450, 0, 1), 1.3) * Clip(known.D[i] / .25f, 0, 1);
                        oc[i] += corr * fade;
                    }
                });
            }
            WorldClock.Lap("fill_match45");
            // distance to the maps for the deep-water shade (fill.py:104); ext_land is empty
            var notCover = new bool[n];
            for (int i = 0; i < n; i++) notCover[i] = !cover[i];
            float[] dall = WCv.DistL2Mask5(notCover, W, H);
            var outb = new byte[n * 3];
            for (int i = 0; i < n; i++)
            {
                if (!gap[i]) continue;
                float wm = (float)Math.Pow(Clip(1 - dmin[i] / 50, 0, 1), 1.5) * Clip(mirSea[i] * 1.2f, 0, 1);
                float shade = 1 - .18f * Clip(dall[i] / 650, 0, 1) * Clip(dmin[i] / 300, 0, 1);
                for (int c = 0; c < 3; c++)
                {
                    float wv = mir[c].D[i] * wm + ocean[c].D[i] * (1 - wm);
                    outb[i * 3 + c] = Trunc(wv * shade);
                }
            }
            return outb;
        }

        // ---------- coast.py ----------
        static double[] Noise1(Pcg64 rng, int n, int sig, double amp)
        {
            double[] u = rng.UniformArray(-1, 1, n + 6 * sig);
            double[] g = WCv.Gauss1d(u, sig, false);
            var v = new double[n]; double m = 0;
            for (int i = 0; i < n; i++) { v[i] = g[3 * sig + i]; m = Math.Max(m, Math.Abs(v[i])); }
            for (int i = 0; i < n; i++) v[i] = v[i] / (m + 1e-6) * amp;
            return v;
        }

        // strips.py strip(): a map's south coast straightened along its smoothed water line
        static float[] Strip(WorldInputs inp, Dictionary<string, byte[]> sea, string g, int x0, int x1, int ys0, int ys1, out int sw)
        {
            const int up = 46, down = 14;
            byte[] im = inp.Map(g); byte[] sm = sea[g];
            int n = x1 - x0;
            var yw = new double[n];
            for (int x = x0; x < x1; x++)
            {
                int y = ys0;
                while (y < ys1 && sm[y * MapW + x] == 0) y++;
                if (y >= ys1) throw new InvalidOperationException("strip: no water line");
                yw[x - x0] = (float)y;
            }
            double[] ys = WCv.Gauss1d(WCv.Median1d(yw, 41), 6, false);
            sw = n;
            var o = new float[(up + down) * n * 3];
            var px = new int[3];
            for (int r = 0; r < up + down; r++)
                for (int x = 0; x < n; x++)
                {
                    float my = (float)((float)ys[x] + (float)(r - up));
                    WCv.RemapU8(im, MapW, MapH, x0 + x, my, false, px);
                    for (int c = 0; c < 3; c++) o[(r * n + x) * 3 + c] = px[c];
                }
            return o;
        }

        static byte[] Coast(WorldInputs inp, Dictionary<string, byte[]> sea, bool[] cover, bool[] gap, byte[] waterB, out bool[] newland,
            out sbyte[] segOut, out bool[] riverOut)
        {
            var rng = new Pcg64(SeedCoast);
            int n = W * H;
            var seaB = new Dictionary<string, bool[]>();
            foreach (var g in Games) { var b = new bool[MapW * MapH]; for (int i = 0; i < b.Length; i++) b[i] = sea[g][i] > 0; seaB[g] = b; }
            Func<double, double> cx = wx => wx - X0;
            Func<double, double> cy = wy => wy - Y0;

            // 1. new land shapes (coast.py:39-78)
            var land = new byte[n]; var seg = new sbyte[n];
            double fx = LX("krf"), fy = LY("krf"), s = LS("krf");
            double[,] ctrl = { { 924, 1080 }, { 914, 1112 }, { 889, 1146 }, { 899, 1178 }, { 878, 1214 }, { 891, 1252 }, { 921, 1270 }, { 949, 1299 }, { 975, 1296 }, { fx, fy + s * 623 } };
            int nc = ctrl.GetLength(0);
            double[] tt = WCv.Linspace(0, 1, nc), fine = WCv.Linspace(0, 1, 300);
            var cxs = new double[nc]; var cys = new double[nc];
            for (int i = 0; i < nc; i++) { cxs[i] = (float)ctrl[i, 0]; cys[i] = (float)ctrl[i, 1]; }
            var curX = new double[300]; var curY = new double[300];
            for (int i = 0; i < 300; i++) { curX[i] = WCv.Interp(fine[i], tt, cxs); curY[i] = WCv.Interp(fine[i], tt, cys); }
            curX = WCv.Gauss1d(curX, 6, true); curY = WCv.Gauss1d(curY, 6, true);
            double[] nx = Noise1(rng, 298, 5, 7), ny = Noise1(rng, 298, 5, 5);
            for (int i = 1; i < 299; i++) { curX[i] += nx[i - 1]; curY[i] += ny[i - 1]; }
            double p1y = fy + s * 623;
            var polyX = new List<double>(curX); var polyY = new List<double>(curY);
            polyX.Add(fx + 4); polyY.Add(p1y); polyX.Add(fx + 4); polyY.Add(1076); polyX.Add(920); polyY.Add(1076);
            var ipx = new int[polyX.Count]; var ipy = new int[polyX.Count];
            for (int i = 0; i < ipx.Length; i++)
            {
                ipx[i] = (int)Math.Round(cx(polyX[i]), MidpointRounding.ToEven);
                ipy[i] = (int)Math.Round(cy(polyY[i]), MidpointRounding.ToEven);
            }
            WCv.FillPoly(land, W, H, ipx, ipy, 1);
            for (int i = 0; i < n; i++) if (land[i] > 0 && gap[i]) seg[i] = 1;

            int ey = (int)Math.Round(cy(fy + 1080 * s), MidpointRounding.ToEven);
            int xa = (int)cx(fx + s * 531), xb = W, nn = xb - xa;
            double[] o1 = Noise1(rng, nn, 70, 46), o2 = Noise1(rng, nn, 14, 9);
            var m3 = new byte[n];
            for (int i = 0; i < nn; i++)
            {
                double off = Math.Min(78 + o1[i] + o2[i], i * 1.0 + 2);
                int top = ey - 2, bot = ey + (int)Math.Max(off, 0);
                for (int y = Math.Max(top, 0); y < Math.Min(bot, H); y++) m3[y * W + xa + i] = 1;
            }
            for (int i = 0; i < n; i++) { if (m3[i] > 0 && gap[i] && seg[i] == 0) seg[i] = 2; if (m3[i] > 0) land[i] = 1; }

            double ox = LX("kro"), oy = LY("kro"), os = LS("kro");
            int ex = (int)Math.Round(cx(ox + 1920 * os), MidpointRounding.ToEven);
            int ya = (int)cy(oy + os * 210), yb = H; nn = yb - ya;
            double[] o3 = Noise1(rng, nn, 42, 46), o4 = Noise1(rng, nn, 10, 10);
            var m4 = new byte[n];
            for (int i = 0; i < nn; i++)
            {
                double off = Math.Min(72 + o3[i] + o4[i], i * 1.0 + 2);
                int l = ex - 2, r = ex + (int)Math.Max(off, 0);
                for (int x = Math.Max(l, 0); x < Math.Min(r, W); x++) m4[(ya + i) * W + x] = 1;
            }
            for (int i = 0; i < n; i++) { if (m4[i] > 0 && gap[i] && seg[i] == 0) seg[i] = 3; if (m4[i] > 0) land[i] = 1; }

            var lp0 = new Plane(W, H);
            for (int i = 0; i < n; i++) lp0.D[i] = land[i] > 0 && gap[i] ? 1f : 0f;
            Plane lb = WCv.Gaussian(lp0, 2.2);
            var landB = new bool[n];
            for (int i = 0; i < n; i++) landB[i] = lb.D[i] > .5f && gap[i];
            lp0 = null; lb = null;

            WorldClock.Lap("coast_land");
            // 2. texture for the new land (coast.py:81-149)
            var tex = new[] { new Plane(W, H), new Plane(W, H), new Plane(W, H) };
            for (int sid = 1; sid <= 3; sid++)
            {
                string k = sid == 3 ? "kro" : "krf";
                string side = sid == 1 ? "left" : (sid == 2 ? "bottom" : "right");
                int spread = sid == 1 ? 150 : (sid == 2 ? 220 : 80);
                var reg = new byte[n];
                bool anyReg = false;
                for (int i = 0; i < n; i++) if (landB[i] && seg[i] == sid) { reg[i] = 1; anyReg = true; }
                byte[] region = WCv.Morph(reg, W, H, 31, true);
                Plane[] syn = Synth(inp, seaB, k, side, spread, region, rng);
                if (!anyReg) continue;
                // the blend, its weight and the colour correction (only inside reg and its blur reach)
                var d = new float[n];
                var mirv = new[] { new Plane(W, H), new Plane(W, H), new Plane(W, H) };
                var wgt = new Plane(W, H);
                double cfx = cx(fx), c1080 = cy(1080);
                Mir mK = new Mir(k, inp), mKr1 = new Mir("kr1", inp);
                int sidL = sid;
                Parallel.For(0, H, y =>
                {
                    var pxv = new int[3];
                    for (int x = 0; x < W; x++)
                    {
                        int i = y * W + x;
                        if (reg[i] == 0) continue;
                        Mir mk = mK;
                        float dv;
                        if (sidL == 1)
                        {
                            if (y < (float)c1080 + ((float)cfx - x)) mk = mKr1;
                            dv = Math.Min(Math.Abs((float)cfx - x), Math.Abs(y - (float)c1080));
                        }
                        else if (sidL == 2) dv = y - ey;
                        else dv = x - ex;
                        d[i] = dv;
                        float u, v; MirrorUV(mk, x, y, out u, out v);
                        WCv.RemapU8(mk.Img, MapW, MapH, u, v, true, pxv);
                        for (int c = 0; c < 3; c++) mirv[c].D[i] = pxv[c];
                        if (dv < 30) wgt.D[i] = 1;
                    }
                });
                // coast.py:143-150 (the owner's 21:03 fix for the dark line): the map's edge,
                // mirrored, for the first few pixels only, handing over (smoothstep on (d-1)/9) to
                // the patches; only the patches are colour-matched to the map's edge (lp, sigma
                // 28, weight reg & d < 30, fading out by d = 160), so the edge rows stay exact.
                // lp is needed on reg only; reg's bounding box is the blur window.
                int rx0 = W, ry0 = H, rx1 = 0, ry1 = 0;
                for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) if (reg[y * W + x] != 0) { rx0 = Math.Min(rx0, x); ry0 = Math.Min(ry0, y); rx1 = Math.Max(rx1, x + 1); ry1 = Math.Max(ry1, y + 1); }
                Plane wb = WCv.Gaussian(wgt, 28, rx0, ry0, rx1, ry1);
                for (int c = 0; c < 3; c++)
                {
                    var wm = new Plane(W, H); var ws = new Plane(W, H);
                    float[] mvc = mirv[c].D, syc = syn[c].D, txc = tex[c].D;
                    Parallel.For(0, H, y => { for (int i = y * W; i < y * W + W; i++) { wm.D[i] = mvc[i] * wgt.D[i]; ws.D[i] = syc[i] * wgt.D[i]; } });
                    Plane bm = WCv.Gaussian(wm, 28, rx0, ry0, rx1, ry1), bs = WCv.Gaussian(ws, 28, rx0, ry0, rx1, ry1);
                    Parallel.For(0, H, y =>
                    {
                        for (int i = y * W; i < y * W + W; i++)
                        {
                            if (reg[i] == 0) continue;
                            float den = wb.D[i] + 1e-4f;
                            float synC = syc[i] + (bm.D[i] / den - bs.D[i] / den) * Clip(1 - d[i] / 160, 0, 1);
                            float t = Clip((d[i] - 1) / 9, 0, 1); t = t * t * (3 - 2 * t);
                            txc[i] = mvc[i] * (1 - t) + synC * t;
                        }
                    });
                }
            }

            WorldClock.Lap("coast_synth");
            // Frontiers' river keeps flowing to the sea (coast.py:151-177)
            bool[] krfSea = seaB["krf"];
            var rxs = new List<int>();
            for (int x = 1481; x < 1514; x++) if (krfSea[1079 * MapW + x]) rxs.Add(x - 1481);
            if (rxs.Count == 0) throw new InvalidOperationException("river not found");
            double rmean = 0; foreach (int v in rxs) rmean += v; rmean /= rxs.Count;
            double rc = cx(fx + s * (1481 + rmean));
            double rw = s * (rxs[rxs.Count - 1] - rxs[0] + 1);
            var rivSum = new double[3]; int rcount = 0;
            for (int y = 1060; y < 1080; y++)
                for (int x = 1481; x < 1514; x++)
                    if (krfSea[y * MapW + x]) { rcount++; for (int c = 0; c < 3; c++) rivSum[c] += inp.Krf[(y * MapW + x) * 3 + c]; }
            var rivCol = new float[3];
            for (int c = 0; c < 3; c++) rivCol[c] = (float)(rivSum[c] / rcount);
            var csR = new List<double>(); var csX = new List<double>();
            for (int r = 1020; r < 1080; r++)
            {
                double sum = 0; int cnt = 0;
                for (int x = 1440; x < 1560; x++) if (krfSea[r * MapW + x]) { sum += x - 1440; cnt++; }
                if (cnt > 0) { csR.Add(r); csX.Add(1440 + sum / cnt); }
            }
            double slope;
            {
                double mr = 0, mxv = 0; for (int i = 0; i < csR.Count; i++) { mr += csR[i]; mxv += csX[i]; }
                mr /= csR.Count; mxv /= csR.Count;
                double sxy = 0, sxx = 0; for (int i = 0; i < csR.Count; i++) { sxy += (csR[i] - mr) * (csX[i] - mxv); sxx += (csR[i] - mr) * (csR[i] - mr); }
                slope = sxy / sxx;
            }
            double[] rn = Noise1(rng, H, 22, 5);
            var ra = new float[n]; var river = new bool[n]; var landOnly = new bool[n];
            for (int y = 0; y < H; y++)
            {
                float dd = Math.Max(y - ey, 0);
                float center = (float)(rc + slope * 70 * (1 - Math.Exp(-dd / 70.0)) + rn[y] * Clip(dd / 50, 0, 1));
                float widen = (float)(rw / 2 * (1 + Clip(dd / 140, 0, 1) * .6));
                for (int x = 0; x < W; x++)
                {
                    int i = y * W + x;
                    float v = (landB[i] && seg[i] == 2) ? Clip((widen - Math.Abs(x - center)) / 2.5f + .5f, 0, 1) : 0;
                    ra[i] = v; river[i] = v > .5f; landOnly[i] = landB[i] && !river[i];
                }
            }
            var water = new[] { new Plane(W, H), new Plane(W, H), new Plane(W, H) };
            for (int i = 0; i < n; i++) for (int c = 0; c < 3; c++) water[c].D[i] = waterB[i * 3 + c];
            var outp = new[] { water[0].Clone(), water[1].Clone(), water[2].Clone() };
            for (int i = 0; i < n; i++) if (landOnly[i]) for (int c = 0; c < 3; c++) outp[c].D[i] = tex[c].D[i];
            {
                int ax0 = W, ay0 = H, ax1 = 0, ay1 = 0;
                for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) if (ra[y * W + x] > 0) { ax0 = Math.Min(ax0, x); ay0 = Math.Min(ay0, y); ax1 = Math.Max(ax1, x + 1); ay1 = Math.Max(ay1, y + 1); }
                for (int c = 0; c < 3; c++)
                {
                    Plane wbl = WCv.Gaussian(water[c], 6, ax0, ay0, ax1, ay1);
                    for (int i = 0; i < n; i++)
                    {
                        if (!(ra[i] > 0)) continue;
                        float rv = rivCol[c] + (water[c].D[i] - wbl.D[i]) * .8f;
                        outp[c].D[i] = outp[c].D[i] * (1 - ra[i]) + rv * ra[i];
                    }
                }
            }
            {
                var rb = new byte[n]; var ng = new byte[n];
                for (int i = 0; i < n; i++) { rb[i] = river[i] ? (byte)1 : (byte)0; ng[i] = gap[i] ? (byte)0 : (byte)1; }
                byte[] rd = WCv.Morph(rb, W, H, 5, true), gd = WCv.Morph(ng, W, H, 5, true);
                float[] bankCol = { 40, 70, 90 };
                for (int i = 0; i < n; i++)
                    if (rd[i] > 0 && landOnly[i] && gd[i] == 0)
                        for (int c = 0; c < 3; c++) outp[c].D[i] = outp[c].D[i] * .78f + bankCol[c] * .22f;
            }

            WorldClock.Lap("coast_river");
            // 3. coasts (coast.py:180-247)
            var L = new Plane(W, H);
            for (int i = 0; i < n; i++) L.D[i] = landOnly[i] || (cover[i] && !gap[i]) ? 1f : 0f;
            Plane Lb = WCv.Gaussian(L, 3);
            Plane gyP = WCv.Sobel5(Lb, false), gxP = WCv.Sobel5(Lb, true);
            var south = new bool[n];
            for (int i = 0; i < n; i++)
            {
                float gm = (float)Math.Sqrt((double)gxP.D[i] * gxP.D[i] + (double)gyP.D[i] * gyP.D[i]) + 1e-6f;
                south[i] = (-gyP.D[i] / gm) > .55f;
            }
            const int UP = 46, DOWN = 14, SH = UP + DOWN;
            float[] desert = LongStrip(inp, sea, rng, "desert"), green = LongStrip(inp, sea, rng, "green");
            var jung = new[] { new List<float>(), new List<float>(), new List<float>() };
            double jx = cx(fx + s * 1150);
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++)
                {
                    int i = y * W + x;
                    if (landOnly[i] && seg[i] == 2 && x > (float)jx) for (int c = 0; c < 3; c++) jung[c].Add(tex[c].D[i]);
                }
            var jungle = new float[3];
            for (int c = 0; c < 3; c++) jungle[c] = (float)WCv.Median(jung[c]);
            var grassMean = new double[3];
            for (int r = 0; r < 14; r++) for (int x = 0; x < W; x++) for (int c = 0; c < 3; c++) grassMean[c] += green[(r * W + x) * 3 + c];
            for (int c = 0; c < 3; c++) grassMean[c] /= 14.0 * W;
            var blendStrip = new float[SH * W * 3];
            double kx0 = cx(fx + s * 1000);
            for (int r = 0; r < SH; r++)
            {
                float lip = Clip(1 - r / 20f, 0, 1);
                for (int x = 0; x < W; x++)
                {
                    float kw = Clip((float)((x - (float)kx0) / 80.0), 0, 1);
                    for (int c = 0; c < 3; c++)
                    {
                        int q = (r * W + x) * 3 + c;
                        float gs = (float)(green[q] + (jungle[c] - grassMean[c]) * .8 * lip);
                        blendStrip[q] = desert[q] * (1 - kw) + gs * kw;
                    }
                }
            }
            WorldClock.Lap("coast_sobel_strips");
            var placed = new bool[n];
            var profA = new float[SH];
            for (int r = 0; r < SH; r++) profA[r] = 1;
            double[] l14 = WCv.Linspace(0, 1, 14), l8 = WCv.Linspace(1, 0, 8);
            for (int r = 0; r < 14; r++) profA[r] = (float)l14[r];
            for (int r = 0; r < 8; r++) profA[SH - 8 + r] = (float)l8[r];
            for (int x = 0; x < W; x++)
            {
                for (int yc = 0; yc < H - 1; yc++)
                {
                    if (!(landOnly[yc * W + x] && !landOnly[(yc + 1) * W + x])) continue;
                    if (seg[yc * W + x] == 3) continue;
                    if (!south[yc * W + x] || river[Math.Min(yc + 2, H - 1) * W + x] || river[Math.Min(yc + 6, H - 1) * W + x]) continue;
                    int y0 = yc + 1 - UP;
                    for (int r = 0; r < SH; r++)
                    {
                        int yr = y0 + r;
                        if (yr >= 0 && yr < H && gap[yr * W + x] && !river[yr * W + x])
                        {
                            float a = profA[r]; int i = yr * W + x;
                            for (int c = 0; c < 3; c++) outp[c].D[i] = outp[c].D[i] * (1 - a) + blendStrip[(r * W + x) * 3 + c] * a;
                            placed[i] = true;
                        }
                    }
                }
            }
            {
                var nz = new bool[n];
                for (int i = 0; i < n; i++) nz[i] = landOnly[i] || !gap[i];
                float[] dlIn = WCv.DistL2Mask5(nz, W, H);
                float[] rim = { 46, 92, 150 };
                for (int i = 0; i < n; i++)
                {
                    if (!(landOnly[i] && !placed[i] && dlIn[i] < 7)) continue;
                    float r = Clip(1 - (dlIn[i] - 1) / 6, 0, 1);
                    for (int c = 0; c < 3; c++) outp[c].D[i] = outp[c].D[i] * (1 - .55f * r) + rim[c] * (.55f * r);
                }
            }
            {
                var nl = new bool[n];
                for (int i = 0; i < n; i++) nl[i] = !landB[i];
                float[] dl = WCv.DistL2Mask5(nl, W, H);
                var pb = new byte[n];
                for (int i = 0; i < n; i++) pb[i] = placed[i] ? (byte)1 : (byte)0;
                byte[] np9 = WCv.Morph(pb, W, H, 9, true);
                float[] shc = { 205, 215, 160 };
                for (int i = 0; i < n; i++)
                {
                    if (!(gap[i] && !landB[i] && np9[i] == 0)) continue;
                    float sh = Clip(1 - dl[i] / 34, 0, 1);
                    for (int c = 0; c < 3; c++) outp[c].D[i] = outp[c].D[i] * (1 - .5f * sh) + shc[c] * (.5f * sh);
                    float fo = Clip(1 - Math.Abs(dl[i] - 3.5f) / 2.8f, 0, 1);
                    for (int c = 0; c < 3; c++) outp[c].D[i] = outp[c].D[i] * (1 - .85f * fo) + 245 * (.85f * fo);
                }
            }
            segOut = seg; riverOut = new bool[n];
            for (int i = 0; i < n; i++) riverOut[i] = ra[i] > 0;
            var ob = new byte[n * 3];
            newland = new bool[n];
            for (int i = 0; i < n; i++)
            {
                newland[i] = landB[i] || placed[i];
                if (!gap[i]) continue;
                for (int c = 0; c < 3; c++) ob[i * 3 + c] = Trunc(outp[c].D[i]);
            }
            return ob;
        }

        // coast.py synth(): patches of a map's land from a band inside the given edge
        static Plane[] Synth(WorldInputs inp, Dictionary<string, bool[]> seaB, string k, string side, int spread, byte[] region, Pcg64 rng)
        {
            const int P = 64, STEP = 40;
            double x = LX(k), y = LY(k), s = LS(k);
            byte[] im = inp.Map(k); bool[] sm = seaB[k];
            var ii = new int[(MapH + 1) * (MapW + 1)];
            for (int yy = 0; yy < MapH; yy++)
            {
                int rs = 0;
                for (int xx = 0; xx < MapW; xx++) { rs += sm[yy * MapW + xx] ? 1 : 0; ii[(yy + 1) * (MapW + 1) + xx + 1] = ii[yy * (MapW + 1) + xx + 1] + rs; }
            }
            Func<int, int, bool> ok = (px, py) =>
                ii[(py + P) * (MapW + 1) + px + P] - ii[py * (MapW + 1) + px + P] - ii[(py + P) * (MapW + 1) + px] + ii[py * (MapW + 1) + px] == 0;
            var acc = new[] { new Plane(W, H), new Plane(W, H), new Plane(W, H) };
            var ws = new Plane(W, H);
            for (int i = 0; i < ws.D.Length; i++) ws.D[i] = 1e-4f;
            double[] g = WCv.Linspace(-1, 1, P);
            var a0 = new float[P * P];
            for (int yy = 0; yy < P; yy++) for (int xx = 0; xx < P; xx++)
                {
                    double v = (1 - Math.Max(Math.Abs(g[xx]), Math.Abs(g[yy]))) * 4; v = v < .03 ? .03 : (v > 1 ? 1 : v);
                    a0[yy * P + xx] = (float)(v * v);
                }
            int aw, ah;
            float[] a = WCv.Resize(a0, P, P, 1, s, out aw, out ah);
            int ymin = int.MaxValue, ymax = int.MinValue, xmin = int.MaxValue, xmax = int.MinValue;
            for (int yy = 0; yy < H; yy++) for (int xx = 0; xx < W; xx++)
                    if (region[yy * W + xx] != 0) { ymin = Math.Min(ymin, yy); ymax = Math.Max(ymax, yy); xmin = Math.Min(xmin, xx); xmax = Math.Max(xmax, xx); }
            if (ymin == int.MaxValue) return acc;
            bool horiz = side == "bottom" || side == "top";
            var patch = new byte[P * P * 3];
            for (int ty = ymin - 40; ty < ymax + 40; ty += STEP)
                for (int tx = xmin - 40; tx < xmax + 40; tx += STEP)
                {
                    double along = horiz ? (tx + X0 - x) / s : (ty + Y0 - y) / s;
                    int px = 0, py = 0; bool found = false;
                    for (int tries = 0; tries < 40; tries++)
                    {
                        double cv = along + rng.Integers(-spread, spread + 1);
                        double hiC = (horiz ? 1919 : 1079) - P;
                        int c = (int)(cv < 0 ? 0 : (cv > hiC ? hiC : cv));
                        int dpt = (int)rng.Integers(20, 190);
                        if (side == "bottom") { px = c; py = 1079 - P - dpt; }
                        else if (side == "left") { px = dpt; py = c; }
                        else if (side == "right") { px = 1919 - P - dpt; py = c; }
                        if (0 <= px && px <= 1919 - P && 0 <= py && py <= 1079 - P && ok(px, py)) { found = true; break; }
                    }
                    if (!found) continue;
                    for (int r = 0; r < P; r++) Buffer.BlockCopy(im, ((py + r) * MapW + px) * 3, patch, r * P * 3, P * 3);
                    int pw, ph;
                    float[] p = WCv.ResizeU8(patch, P, P, 3, s, out pw, out ph);
                    int X = tx - pw / 2, Y = ty - ph / 2;
                    int sx0 = Math.Max(X, 0), sy0 = Math.Max(Y, 0), sx1 = Math.Min(X + pw, W), sy1 = Math.Min(Y + ph, H);
                    if (sx1 <= sx0 || sy1 <= sy0) continue;
                    for (int yy = sy0; yy < sy1; yy++)
                        for (int xx = sx0; xx < sx1; xx++)
                        {
                            float aa = a[(yy - Y) * aw + (xx - X)];
                            int o = yy * W + xx, q = ((yy - Y) * pw + (xx - X)) * 3;
                            for (int c = 0; c < 3; c++) acc[c].D[o] += p[q + c] * aa;
                            ws.D[o] += aa;
                        }
                }
            Parallel.For(0, H, row => { for (int i = row * W; i < row * W + W; i++) for (int c = 0; c < 3; c++) acc[c].D[i] /= ws.D[i]; });
            return acc;
        }

        // coast.py long_strip()
        static float[] LongStrip(WorldInputs inp, Dictionary<string, byte[]> sea, Pcg64 rng, string kind)
        {
            const int SH = 60;
            int sw;
            float[] full = kind == "desert" ? Strip(inp, sea, "krf", 0, 270, 560, 720, out sw) : Strip(inp, sea, "kr1", 0, 290, 800, 960, out sw);
            int bw = kind == "desert" ? 240 : 290;
            var outS = new float[SH * W * 3];
            var wsum = new float[W];
            for (int i = 0; i < W; i++) wsum[i] = 1e-4f;
            int x = 0;
            while (x < W)
            {
                bool flip = rng.Random() < .5;
                int a0 = (int)rng.Integers(0, bw / 3);
                int ln = (int)rng.Integers(bw / 2, bw - a0);
                var w = new float[ln];
                for (int i = 0; i < ln; i++) w[i] = 1;
                int f = Math.Min(20, ln / 3);
                double[] up = WCv.Linspace(0, 1, f), dn = WCv.Linspace(1, 0, f);
                for (int i = 0; i < f; i++) { w[i] = (float)up[i]; w[ln - f + i] = (float)dn[i]; }
                int e = Math.Min(x + ln, W);
                for (int j = 0; j < e - x; j++)
                {
                    int col = a0 + j;
                    int srcCol = flip ? bw - 1 - col : col;
                    for (int r = 0; r < SH; r++)
                        for (int c = 0; c < 3; c++)
                            outS[(r * W + x + j) * 3 + c] += full[(r * sw + srcCol) * 3 + c] * w[j];
                    wsum[x + j] += w[j];
                }
                x += ln - f;
            }
            for (int r = 0; r < SH; r++) for (int xx = 0; xx < W; xx++) for (int c = 0; c < 3; c++) outS[(r * W + xx) * 3 + c] /= wsum[xx];
            return outS;
        }

        // ---------- fog.py ----------
        static byte[] Fog(WorldInputs inp, bool[] cover, out bool[] ne)
        {
            var rng = new Pcg64(SeedFog);
            int n = W * H;
            ne = new bool[n];
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++)
                {
                    int i = y * W + x;
                    ne[i] = !cover[i] && (y + (float)Y0 < 1080) && (x + (float)X0 > 0);
                }
            float[] d1 = Dist("kr1"), d2 = Dist("krf");
            var dmin = new float[n];
            for (int i = 0; i < n; i++) dmin[i] = Math.Min(d1[i], d2[i]);
            var mir = new float[n * 3];
            var neL = ne;
            Mir m1 = new Mir("kr1", inp), m2 = new Mir("krf", inp);
            Parallel.For(0, H, y =>
            {
                var px = new int[3];
                for (int x = 0; x < W; x++)
                {
                    int i = y * W + x;
                    if (!neL[i]) continue;
                    Mir mk = d1[i] <= d2[i] ? m1 : m2;
                    float u, v; MirrorUV(mk, x, y, out u, out v);
                    WCv.RemapU8(mk.Img, MapW, MapH, u, v, true, px);
                    for (int c = 0; c < 3; c++) mir[i * 3 + c] = px[c];
                }
            });
            WorldClock.Lap("fog_mirror");
            float[] fogc = { 158, 152, 150 };
            var nz = new Plane(W, H);
            for (int i = 0; i < n; i++) nz.D[i] = (float)rng.Uniform(-1, 1);
            Plane nb = WCv.Gaussian(nz, 30);
            float m = 0; foreach (float v in nb.D) m = Math.Max(m, Math.Abs(v));
            var acc = new float[n * 3];
            for (int i = 0; i < n; i++)
            {
                if (!ne[i]) continue;
                float f = .72f * Clip((dmin[i] - 25 + 35 * (nb.D[i] / m)) / 220, 0, 1);
                for (int c = 0; c < 3; c++) acc[i * 3 + c] = mir[i * 3 + c] * (1 - f) * (1 - .25f * f) + fogc[c] * f;
            }
            WorldClock.Lap("fog_noise30");
            var ys = new List<int>(); var xs = new List<int>();
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) { int i = y * W + x; if (ne[i] && dmin[i] > 60) { ys.Add(y); xs.Add(x); } }
            for (int it = 0; it < 38; it++)
            {
                int i = (int)rng.Integers(0, ys.Count); int cy = ys[i], cx = xs[i];
                bool mass = rng.Random() < .7;
                byte[] spr = mass ? inp.CloudMass : inp.CloudField;
                int sw = mass ? inp.MassW : inp.FieldW, sh = mass ? inp.MassH : inp.FieldH;
                double sc = 1.1 + 1.6 * Math.Min(dmin[cy * W + cx] / 500f, 1f) + rng.Uniform(0, .5);
                bool flip = rng.Random() < .5;
                byte[] src = spr;
                if (flip)
                {
                    src = new byte[spr.Length];
                    for (int y = 0; y < sh; y++) for (int x = 0; x < sw; x++) Buffer.BlockCopy(spr, (y * sw + x) * 4, src, (y * sw + sw - 1 - x) * 4, 4);
                }
                int w, h;
                float[] sp = WCv.ResizeU8(src, sw, sh, 4, sc, out w, out h);
                int x0 = (int)(cx - w / 2.0), y0 = (int)(cy - h / 2.0);
                int X0c = Math.Max(x0, 0), Y0c = Math.Max(y0, 0), X1c = Math.Min(x0 + w, W), Y1c = Math.Min(y0 + h, H);
                if (X1c <= X0c || Y1c <= Y0c) continue;
                // TASK-682: rows in parallel (one cloud at a time, each pixel alone, as before)
                int wL = w;
                Parallel.For(Y0c, Y1c, y =>
                {
                    for (int x = X0c; x < X1c; x++)
                    {
                        int o = y * W + x;
                        if (!neL[o]) continue;
                        int q = ((y - y0) * wL + (x - x0)) * 4;
                        float a = .8f * (sp[q + 3] / 255f) * Clip(dmin[o] / 120, 0, 1);
                        for (int c = 0; c < 3; c++) acc[o * 3 + c] = acc[o * 3 + c] * (1 - a) + sp[q + c] * a;
                    }
                });
            }
            var ob = new byte[n * 3];
            for (int i = 0; i < n; i++) if (ne[i]) for (int c = 0; c < 3; c++) ob[i * 3 + c] = Trunc(acc[i * 3 + c]);
            return ob;
        }

        // ---------- compose.py: islands, then the layer the game draws under the maps ----------
        static void Cut(WorldInputs inp, Dictionary<string, byte[]> sea, string g, int bx, int by, int bw, int bh, int pad,
            out float[] img, out float[] alpha, out int cw, out int ch)
        {
            int x0 = Math.Max(bx - pad, 0), y0 = Math.Max(by - pad, 0);
            int x1 = Math.Min(bx + bw + pad, MapW), y1 = Math.Min(by + bh + pad, MapH);
            cw = x1 - x0; ch = y1 - y0;
            byte[] im = inp.Map(g); byte[] sm = sea[g];
            img = new float[cw * ch * 3];
            var land = new byte[cw * ch];
            for (int y = 0; y < ch; y++)
                for (int x = 0; x < cw; x++)
                {
                    for (int c = 0; c < 3; c++) img[(y * cw + x) * 3 + c] = im[((y0 + y) * MapW + x0 + x) * 3 + c];
                    land[y * cw + x] = sm[(y0 + y) * MapW + x0 + x] == 0 ? (byte)1 : (byte)0;
                }
            int count; int[] area; double[] ccx, ccy;
            int[] lab = WCv.Components(land, cw, ch, out count, out area, out ccx, out ccy);
            var keepNz = new bool[cw * ch];
            var keepId = new bool[count];
            for (int i = 1; i < count; i++)
                keepId[i] = area[i] > 60 && bx - x0 - 2 <= ccx[i] && ccx[i] <= bx - x0 + bw + 2 && by - y0 - 2 <= ccy[i] && ccy[i] <= by - y0 + bh + 2;
            for (int i = 0; i < cw * ch; i++) keepNz[i] = !(lab[i] > 0 && keepId[lab[i]]);
            float[] d = WCv.DistL2Mask5(keepNz, cw, ch);
            alpha = new float[cw * ch];
            for (int i = 0; i < alpha.Length; i++) alpha[i] = Clip(1 - (d[i] - 3) / 14, 0, 1);
        }

        static void Paste(float[] fill, bool[] gap, bool[] newland, bool[] island, float[] img0, float[] a0, int cw, int ch, int cxp, int cyp, bool flip)
        {
            const double S = 1.0728;
            float[] img = img0, aa = a0;
            if (flip)
            {
                img = new float[img0.Length]; aa = new float[a0.Length];
                for (int fy = 0; fy < ch; fy++) for (int fx = 0; fx < cw; fx++)
                    {
                        aa[fy * cw + cw - 1 - fx] = a0[fy * cw + fx];
                        for (int c = 0; c < 3; c++) img[(fy * cw + cw - 1 - fx) * 3 + c] = img0[(fy * cw + fx) * 3 + c];
                    }
            }
            int w, h, w2, h2;
            float[] ri = WCv.ResizeU8(ToBytes(img), cw, ch, 3, S, out w, out h);
            float[] ra = WCv.Resize(aa, cw, ch, 1, S, out w2, out h2);
            int x = (int)(cxp - w / 2.0), y = (int)(cyp - h / 2.0);
            for (int yy = y; yy < y + h; yy++) for (int xx = x; xx < x + w; xx++)
                {
                    if (xx < 0 || yy < 0 || xx >= W || yy >= H) continue;
                    int i = yy * W + xx;
                    if (!(gap[i] && !newland[i])) throw new InvalidOperationException("island would touch a map or new land");
                }
            var mr = new double[3]; var mi = new double[3]; int cnt = 0;
            for (int yy = 0; yy < h; yy++) for (int xx = 0; xx < w; xx++)
                {
                    float av = ra[yy * w + xx];
                    if (!(av > 0 && av < .9f)) continue;
                    int o = (y + yy) * W + x + xx; cnt++;
                    for (int c = 0; c < 3; c++) { mr[c] += fill[o * 3 + c]; mi[c] += ri[(yy * w + xx) * 3 + c]; }
                }
            for (int yy = 0; yy < h; yy++) for (int xx = 0; xx < w; xx++)
                {
                    int o = (y + yy) * W + x + xx;
                    float av = ra[yy * w + xx];
                    for (int c = 0; c < 3; c++)
                    {
                        float iv = ri[(yy * w + xx) * 3 + c];
                        if (av < 1 && cnt > 0) iv += (float)((mr[c] / cnt - mi[c] / cnt) * Math.Sqrt(1 - av));
                        fill[o * 3 + c] = fill[o * 3 + c] * (1 - av) + iv * av;
                    }
                    if (av > 0) island[o] = true;
                }
        }

        static byte[] ToBytes(float[] f) { var b = new byte[f.Length]; for (int i = 0; i < f.Length; i++) b[i] = Trunc(f[i]); return b; }

        static byte[] Compose(WorldInputs inp, Dictionary<string, byte[]> sea, byte[] coast, bool[] newland, bool[] gap, byte[] fog, bool[] ne, bool[] island)
        {
            int n = W * H;
            var fill = new float[n * 3];
            for (int i = 0; i < n * 3; i++) fill[i] = coast[i];
            float[] pi, pa, ri, rua, ki, ka, k2i, k2a; int pw, ph, rw, rh, kw, kh, k2w, k2h;
            Cut(inp, sea, "krf", 94, 844, 198, 151, 22, out pi, out pa, out pw, out ph);
            Cut(inp, sea, "krf", 305, 949, 133, 84, 22, out ri, out rua, out rw, out rh);
            Cut(inp, sea, "kro", 1641, 113, 45, 41, 14, out ki, out ka, out kw, out kh);
            Cut(inp, sea, "kro", 1497, 78, 26, 20, 12, out k2i, out k2a, out k2w, out k2h);
            Paste(fill, gap, newland, island, pi, pa, pw, ph, 2780, 2380, true);
            Paste(fill, gap, newland, island, ri, rua, rw, rh, 2380, 2930, false);
            Paste(fill, gap, newland, island, ki, ka, kw, kh, 2300, 2150, false);
            Paste(fill, gap, newland, island, k2i, k2a, k2w, k2h, 2420, 2190, false);
            Paste(fill, gap, newland, island, ki, ka, kw, kh, 230, 1560, true);
            Paste(fill, gap, newland, island, k2i, k2a, k2w, k2h, 300, 1610, false);
            Paste(fill, gap, newland, island, ki, ka, kw, kh, 3300, 2860, true);
            Paste(fill, gap, newland, island, k2i, k2a, k2w, k2h, 1820, 1950, false);
            var fb = new byte[n * 3];
            for (int i = 0; i < n * 3; i++) fb[i] = Trunc(fill[i]);
            var g2 = new byte[n];
            for (int i = 0; i < n; i++)
            {
                if (ne[i]) { fb[i * 3] = fog[i * 3]; fb[i * 3 + 1] = fog[i * 3 + 1]; fb[i * 3 + 2] = fog[i * 3 + 2]; }
                g2[i] = gap[i] || ne[i] ? (byte)255 : (byte)0;
            }
            byte[] alpha = WCv.Morph(g2, W, H, 5, true);
            var outb = new byte[n * 4];
            var ch = new byte[n];
            var grown = new byte[3][];
            for (int c = 0; c < 3; c++)
            {
                for (int i = 0; i < n; i++) ch[i] = fb[i * 3 + c];
                grown[c] = WCv.Morph(ch, W, H, 5, true);
            }
            for (int i = 0; i < n; i++)
            {
                bool edge = alpha[i] > 0 && g2[i] == 0;
                for (int c = 0; c < 3; c++) outb[i * 4 + c] = edge ? grown[c][i] : fb[i * 3 + c];
                outb[i * 4 + 3] = alpha[i];
            }
            return outb;
        }

        // ---------- the built world (compose.py:47-48, world_fill_preview_full / world_full) ----------
        // BGR, W x H: the dark west strip (34, 29, 27), the fill in the gaps and the cloud bank,
        // and the three maps placed as fill.py's plain_maps places them (warpAffine, linear,
        // BORDER_REPLICATE; a pixel belongs to a map when its centre is inside the rectangle),
        // Origins, Frontiers, then KR1 on top. The recipe's maps are opaque; a see-through map
        // pixel here is drawn over what is under it in the world (the strip colour, as the fill
        // is cleared there), never over the fill.
        public static byte[] WorldImage(WorldOutput o, IDictionary<string, byte[]> mapsBgra) { return WorldImage(o, mapsBgra, false); }

        // TASK-701: some = true draws only the maps in mapsBgra (the games on this PC); a game left
        // out keeps what is under its rectangle (the fill over the strip colour). false: all three.
        public static byte[] WorldImage(WorldOutput o, IDictionary<string, byte[]> mapsBgra, bool some)
        {
            int n = W * H;
            var img = new byte[n * 3];
            for (int i = 0; i < n; i++)
            {
                bool f = o.Gap[i] || o.Ne[i];
                img[i * 3] = f ? o.Bgra[i * 4] : (byte)34;
                img[i * 3 + 1] = f ? o.Bgra[i * 4 + 1] : (byte)29;
                img[i * 3 + 2] = f ? o.Bgra[i * 4 + 2] : (byte)27;
            }
            foreach (var k in Order)
            {
                if (some && !mapsBgra.ContainsKey(k)) continue;
                byte[] w = WCv.WarpAffineU8(mapsBgra[k], MapW, MapH, 4, (float)LS(k), (float)(LX(k) - X0), (float)(LY(k) - Y0), W, H);
                double rx, ry, rw, rh; Rect(k, out rx, out ry, out rw, out rh);
                float a0 = (float)rx, a1 = (float)(rx + rw), b0 = (float)ry, b1 = (float)(ry + rh);
                Parallel.For(0, H, y =>
                {
                    float cy = y + .5f;
                    if (!(cy >= b0 && cy < b1)) return;
                    for (int x = 0; x < W; x++)
                    {
                        float cx = x + .5f;
                        if (!(cx >= a0 && cx < a1)) continue;
                        int i = y * W + x, a = w[i * 4 + 3];
                        for (int c = 0; c < 3; c++)
                            img[i * 3 + c] = a == 255 ? w[i * 4 + c] : (byte)WCv.Round((w[i * 4 + c] * a + img[i * 3 + c] * (255 - a)) / 255.0);
                    }
                });
            }
            return img;
        }

        // ---------- launcher_background.py (the owner, 2026-12-20; SPEC 71 section 2) ----------
        public const int BgW = 2560, BgH = 1440;
        // v9 (TASK-699): the whole canvas width (world x -462 to 2934) from world y 300 to 2210
        // (crop 3396 x 1910, inside the canvas, so no clamp and no squash): KR1's grasslands and
        // bay top left, Frontiers' desert and jungle right, Origins' band moved up 576 so its top
        // edge meets Frontiers' bottom edge (1740) and its coast and forest fill the bottom left.
        public const double BgX = -462, BgY = 300, BgWidth = 3396, BgKroTop = 1740;

        // compose(win = (BgX, BgY, BgWidth), kro_top = BgKroTop): Origins' band of the built world
        // (from 140 above its top edge down, its coast and sea included) moved up so its top edge
        // sits at kro_top, blended in over a soft 140-row top edge and only where the world is not
        // KR1, Frontiers, the new land and cliffs above y 2000, or a column whose centre is at or
        // right of Origins' right edge (x + .5 >= kx + kw: the river delta east of Origins stays
        // where the fill draws it, not moved up with the band) (eroded 15, blurred 8); then the
        // window cropped and shrunk to 2560 x 1440 with INTER_AREA. BGR out.
        public static byte[] LauncherBackground(byte[] world, bool[] newland)
        {
            double dy = BgKroTop - LY("kro");
            int src0 = (int)Math.Round(LY("kro") - 140, MidpointRounding.ToEven);
            int dst0 = (int)Math.Round(src0 + dy, MidpointRounding.ToEven);
            int n = H - src0;
            int rows = Math.Min(n, H - dst0);   // a[:free.shape[0]]
            var free = new float[W * rows];
            double kx, ky, kw, kh; Rect("kro", out kx, out ky, out kw, out kh);
            for (int r = 0; r < rows; r++)
            {
                int y = dst0 + r;
                for (int x = 0; x < W; x++)
                {
                    int i = y * W + x;
                    bool cov = InsideRect("kr1", x, y) || InsideRect("krf", x, y) || (newland[i] && y < 2000)
                        || x + .5 >= kx + kw;
                    free[r * W + x] = cov ? 0f : 1f;
                }
            }
            Plane fb = WCv.Gaussian(new Plane(W, rows, WCv.MorphF(free, W, rows, 15, false)), 8);
            var img = new float[world.Length];
            for (int i = 0; i < world.Length; i++) img[i] = world[i];
            for (int r = 0; r < rows; r++)
            {
                float ar = (float)Math.Pow(Clip(r / 140f, 0, 1), 1.2);
                int yd = dst0 + r, ys = src0 + r;
                for (int x = 0; x < W; x++)
                {
                    float a = ar * fb.D[r * W + x];
                    for (int c = 0; c < 3; c++)
                    {
                        int d = (yd * W + x) * 3 + c;
                        img[d] = img[d] * (1 - a) + world[(ys * W + x) * 3 + c] * a;
                    }
                }
            }
            int cx = (int)Math.Round(BgX - X0, MidpointRounding.ToEven), cy = (int)Math.Round(BgY, MidpointRounding.ToEven);
            int cw = (int)Math.Round(BgWidth, MidpointRounding.ToEven), ch = (int)Math.Round(BgWidth * 9 / 16, MidpointRounding.ToEven);
            cw = Math.Min(cw, W - cx); ch = Math.Min(ch, H - cy);
            var crop = new byte[cw * ch * 3];
            for (int y = 0; y < ch; y++)
                for (int x = 0; x < cw * 3; x++)
                    crop[y * cw * 3 + x] = Trunc(img[((cy + y) * W + cx) * 3 + x]);
            return WCv.ResizeAreaU8(crop, cw, ch, BgW, BgH);
        }

        // A pixel centre inside a map's rectangle (launcher_background.py _rect, fill.py:32).
        static bool InsideRect(string k, int x, int y)
        {
            double rx, ry, rw, rh; Rect(k, out rx, out ry, out rw, out rh);
            float cx = x + .5f, cy = y + .5f;
            return cx >= (float)rx && cx < (float)(rx + rw) && cy >= (float)ry && cy < (float)(ry + rh);
        }
    }
}
