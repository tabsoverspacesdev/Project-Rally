// TASK-646: the image and random-number pieces the world fill recipe needs, ported from
// what the owner's ocean-recipe calls in OpenCV, SciPy and NumPy. Each function names the
// call it stands for. Exact where a result steers the recipe (random draws, masks,
// morphology, distance transform, remap coordinates); float-close where it is only colour.
using System;
using System.Threading.Tasks;

namespace CoopLauncher
{
    // TASK-682: the build's own per-stage timing (ms since the previous lap), logged as one line
    // at the end of a build. One builder at a time (WorldCache's lock), so one clock.
    internal static class WorldClock
    {
        static readonly System.Diagnostics.Stopwatch _sw = new System.Diagnostics.Stopwatch();
        static long _last;
        static readonly System.Text.StringBuilder _text = new System.Text.StringBuilder();
        public static string Text { get { lock (_text) return _text.ToString().TrimEnd(); } }
        public static void Start() { lock (_text) { _sw.Restart(); _last = 0; _text.Clear(); } }
        public static void Lap(string name)
        {
            lock (_text)
            {
                long now = _sw.ElapsedMilliseconds;
                _text.Append(name).Append('=').Append(now - _last).Append(' ');
                _last = now;
            }
        }
    }

    // numpy.random.default_rng(seed): PCG64 seeded through SeedSequence, with Generator's
    // random(), uniform() and integers() drawn the same way, so the same seed gives the same
    // stream draw for draw.
    internal sealed class Pcg64
    {
        const ulong MulHi = 0x2360ED051FC65DA4UL, MulLo = 0x4385DF649FCCF645UL;
        ulong sHi, sLo, incHi, incLo;
        bool has32;
        uint buf32;

        public Pcg64(uint seed)
        {
            uint[] st = SeedState(seed, 8);
            ulong v0 = st[0] | ((ulong)st[1] << 32), v1 = st[2] | ((ulong)st[3] << 32);
            ulong v2 = st[4] | ((ulong)st[5] << 32), v3 = st[6] | ((ulong)st[7] << 32);
            incHi = (v2 << 1) | (v3 >> 63);
            incLo = (v3 << 1) | 1UL;
            sHi = 0; sLo = 0;
            Step();
            Add(ref sHi, ref sLo, v0, v1);
            Step();
        }

        // numpy SeedSequence(seed).generate_state(n, uint32), pool size 4, one entropy word.
        static uint[] SeedState(uint seed, int n)
        {
            const uint InitA = 0x43b0d7e5, MultA = 0x931e8875, InitB = 0x8b51f9dd, MultB = 0x58f38ded;
            const uint MixL = 0xca01f9dd, MixR = 0x4973f715;
            uint hashA = InitA;
            Func<uint, uint> hashmix = v =>
            {
                v ^= hashA; hashA = unchecked(hashA * MultA);
                v = unchecked(v * hashA); v ^= v >> 16; return v;
            };
            Func<uint, uint, uint> mix = (x, y) =>
            {
                uint r = unchecked(x * MixL - y * MixR); r ^= r >> 16; return r;
            };
            var pool = new uint[4];
            for (int i = 0; i < 4; i++) pool[i] = hashmix(i == 0 ? seed : 0u);
            for (int s = 0; s < 4; s++)
                for (int d = 0; d < 4; d++)
                    if (s != d) pool[d] = mix(pool[d], hashmix(pool[s]));
            var outw = new uint[n];
            uint hashB = InitB;
            for (int i = 0; i < n; i++)
            {
                uint v = pool[i % 4];
                v ^= hashB; hashB = unchecked(hashB * MultB);
                v = unchecked(v * hashB); v ^= v >> 16;
                outw[i] = v;
            }
            return outw;
        }

        static void Add(ref ulong hi, ref ulong lo, ulong bHi, ulong bLo)
        {
            ulong l = unchecked(lo + bLo);
            hi = unchecked(hi + bHi + (l < lo ? 1UL : 0UL));
            lo = l;
        }

        static ulong MulHi64(ulong a, ulong b)
        {
            ulong aL = a & 0xffffffffUL, aH = a >> 32, bL = b & 0xffffffffUL, bH = b >> 32;
            ulong ll = aL * bL, lh = aL * bH, hl = aH * bL, hh = aH * bH;
            ulong mid = (ll >> 32) + (lh & 0xffffffffUL) + (hl & 0xffffffffUL);
            return hh + (lh >> 32) + (hl >> 32) + (mid >> 32);
        }

        void Step()
        {
            ulong lo = unchecked(sLo * MulLo);
            ulong hi = unchecked(MulHi64(sLo, MulLo) + sHi * MulLo + sLo * MulHi);
            sHi = hi; sLo = lo;
            Add(ref sHi, ref sLo, incHi, incLo);
        }

        public ulong Next64()
        {
            Step();
            ulong x = sHi ^ sLo;
            int rot = (int)(sHi >> 58);
            return (x >> rot) | (x << ((64 - rot) & 63));
        }

        uint Next32()
        {
            if (has32) { has32 = false; return buf32; }
            ulong n = Next64();
            has32 = true; buf32 = (uint)(n >> 32);
            return (uint)(n & 0xffffffffUL);
        }

        // Generator.random()
        public double Random() { return (Next64() >> 11) * (1.0 / 9007199254740992.0); }

        // Generator.uniform(low, high)
        public double Uniform(double low, double high) { return low + (high - low) * Random(); }

        // Generator.integers(low, high): high exclusive, int64, ranges below 2^32 (Lemire, 32 bit).
        public long Integers(long low, long high)
        {
            ulong rng = (ulong)(high - 1 - low);
            if (high - 1 < low) throw new ArgumentException("empty range");
            if (rng == 0) return low;
            if (rng > 0xffffffffUL) throw new NotSupportedException("range over 2^32");
            if (rng == 0xffffffffUL) return low + Next32();
            uint excl = (uint)rng + 1;
            ulong m = (ulong)Next32() * excl;
            uint left = (uint)m;
            if (left < excl)
            {
                uint threshold = (uint.MaxValue - (uint)rng) % excl;
                while (left < threshold) { m = (ulong)Next32() * excl; left = (uint)m; }
            }
            return low + (long)(m >> 32);
        }

        // rng.uniform(-1, 1, n) as float64
        public double[] UniformArray(double low, double high, int n)
        {
            var a = new double[n];
            for (int i = 0; i < n; i++) a[i] = Uniform(low, high);
            return a;
        }
    }

    // One float32 channel, row-major.
    internal sealed class Plane
    {
        public readonly int W, H;
        public readonly float[] D;
        public Plane(int w, int h) { W = w; H = h; D = new float[w * h]; }
        public Plane(int w, int h, float[] d) { W = w; H = h; D = d; }
        public float this[int x, int y] { get { return D[y * W + x]; } set { D[y * W + x] = value; } }
        public Plane Clone() { return new Plane(W, H, (float[])D.Clone()); }
    }

    internal static class WCv
    {
        // cvRound: nearest, ties to even (lrint).
        public static int Round(double v) { return (int)Math.Round(v, MidpointRounding.ToEven); }

        static int Reflect101(int i, int n)
        {
            if (n == 1) return 0;
            while (i < 0 || i >= n)
            {
                if (i < 0) i = -i;
                if (i >= n) i = 2 * n - 2 - i;
            }
            return i;
        }

        // cv2.getGaussianKernel(ksize, sigma, CV_32F) with GaussianBlur's float ksize rule.
        public static float[] GaussKernel(double sigma)
        {
            int n = Round(sigma * 4 * 2 + 1) | 1;
            var k = new float[n];
            double scale2 = -0.5 / (sigma * sigma), sum = 0;
            for (int i = 0; i < n; i++)
            {
                double x = i - (n - 1) * 0.5;
                k[i] = (float)Math.Exp(scale2 * x * x);
                sum += k[i];
            }
            sum = 1.0 / sum;
            for (int i = 0; i < n; i++) k[i] = (float)(k[i] * sum);
            return k;
        }

        // cv2.GaussianBlur(src, (0, 0), sigma) on float32, BORDER_REFLECT_101.
        public static Plane Gaussian(Plane src, double sigma)
        {
            return Gaussian(src, sigma, 0, 0, src.W, src.H);
        }

        // The same blur, but only output rows/columns inside [x0,x1)x[y0,y1) are filled (the rest
        // stays 0). Identical to the full blur there: reads reach the kernel radius beyond the
        // window and reflect only at the real image edges.
        public static Plane Gaussian(Plane src, double sigma, int x0, int y0, int x1, int y1)
        {
            float[] k = GaussKernel(sigma);
            int r = k.Length / 2, W = src.W, H = src.H;
            x0 = Math.Max(0, x0); y0 = Math.Max(0, y0); x1 = Math.Min(W, x1); y1 = Math.Min(H, y1);
            var dst = new Plane(W, H);
            if (x1 <= x0 || y1 <= y0) return dst;
            int ry0 = Math.Max(0, y0 - r), ry1 = Math.Min(H, y1 + r);
            int ow = x1 - x0;
            var tmp = new float[(ry1 - ry0) * ow];
            float[] s = src.D;
            int kn = k.Length;
            // TASK-682: every output is still 0 + k[0]*s0 + k[1]*s1 + ... in the same order (float
            // adds are not reordered), so the result is bit for bit the old one; several
            // outputs are summed side by side in registers.
            Parallel.For(ry0, ry1, y =>
            {
                int row = y * W, trow = (y - ry0) * ow;
                int xa = Math.Max(x0, r), xb = Math.Min(x1, W - r);   // [xa, xb): no reflection
                int x = x0;
                for (; x < x1 && x < xa; x++) tmp[trow + x - x0] = HEdge(s, k, row, x, r, W);
                for (; x + 7 < xb; x += 8)
                {
                    float a0 = 0, a1 = 0, a2 = 0, a3 = 0, a4 = 0, a5 = 0, a6 = 0, a7 = 0;
                    int p = row + x - r;
                    for (int t = 0; t < kn; t++, p++)
                    {
                        float kt = k[t];
                        a0 += kt * s[p]; a1 += kt * s[p + 1]; a2 += kt * s[p + 2]; a3 += kt * s[p + 3];
                        a4 += kt * s[p + 4]; a5 += kt * s[p + 5]; a6 += kt * s[p + 6]; a7 += kt * s[p + 7];
                    }
                    int o = trow + x - x0;
                    tmp[o] = a0; tmp[o + 1] = a1; tmp[o + 2] = a2; tmp[o + 3] = a3;
                    tmp[o + 4] = a4; tmp[o + 5] = a5; tmp[o + 6] = a6; tmp[o + 7] = a7;
                }
                for (; x + 3 < xb; x += 4)
                {
                    float a0 = 0, a1 = 0, a2 = 0, a3 = 0;
                    int p = row + x - r;
                    for (int t = 0; t < kn; t++, p++)
                    {
                        float kt = k[t];
                        a0 += kt * s[p]; a1 += kt * s[p + 1]; a2 += kt * s[p + 2]; a3 += kt * s[p + 3];
                    }
                    int o = trow + x - x0;
                    tmp[o] = a0; tmp[o + 1] = a1; tmp[o + 2] = a2; tmp[o + 3] = a3;
                }
                for (; x < xb; x++)
                {
                    float a = 0;
                    int p = row + x - r;
                    for (int t = 0; t < kn; t++) a += k[t] * s[p + t];
                    tmp[trow + x - x0] = a;
                }
                for (; x < x1; x++) tmp[trow + x - x0] = HEdge(s, k, row, x, r, W);
            });
            float[] d = dst.D;
            // vertical pass in column strips and row bands, so the rows it reads stay in cache;
            // per output still acc[i] += k[t] * tmp, t ascending
            const int Strip = 8, Band = 64;
            int nStrips = (ow + Strip - 1) / Strip, nBands = (y1 - y0 + Band - 1) / Band;
            Parallel.For(0, nStrips * nBands, job =>
            {
                int sx = (job % nStrips) * Strip, sw = Math.Min(Strip, ow - sx);
                int by0 = y0 + (job / nStrips) * Band, by1 = Math.Min(y1, by0 + Band);
                var syRow = new int[kn];
                for (int y = by0; y < by1; y++)
                {
                    for (int t = 0; t < kn; t++) syRow[t] = (Reflect101(y - r + t, H) - ry0) * ow + sx;
                    if (sw == Strip)
                    {
                        float a0 = 0, a1 = 0, a2 = 0, a3 = 0, a4 = 0, a5 = 0, a6 = 0, a7 = 0;
                        for (int t = 0; t < kn; t++)
                        {
                            int q = syRow[t]; float kt = k[t];
                            a0 += kt * tmp[q]; a1 += kt * tmp[q + 1]; a2 += kt * tmp[q + 2]; a3 += kt * tmp[q + 3];
                            a4 += kt * tmp[q + 4]; a5 += kt * tmp[q + 5]; a6 += kt * tmp[q + 6]; a7 += kt * tmp[q + 7];
                        }
                        int o = y * W + x0 + sx;
                        d[o] = a0; d[o + 1] = a1; d[o + 2] = a2; d[o + 3] = a3; d[o + 4] = a4; d[o + 5] = a5; d[o + 6] = a6; d[o + 7] = a7;
                    }
                    else
                    {
                        for (int i = 0; i < sw; i++)
                        {
                            float a = 0;
                            for (int t = 0; t < kn; t++) a += k[t] * tmp[syRow[t] + i];
                            d[y * W + x0 + sx + i] = a;
                        }
                    }
                }
            });
            return dst;
        }

        static float HEdge(float[] s, float[] k, int row, int x, int r, int W)
        {
            float acc = 0;
            int xs = x - r;
            for (int t = 0; t < k.Length; t++) acc += k[t] * s[row + Reflect101(xs + t, W)];
            return acc;
        }

        // cv2.erode / cv2.dilate with an n x n box of ones, anchor at the centre; the border
        // never wins (OpenCV's default morphology border).
        public static byte[] Morph(byte[] src, int W, int H, int n, bool dilate)
        {
            int a = n / 2;
            var tmp = new byte[W * H];
            var dst = new byte[W * H];
            // TASK-682: a max (min) is exact in any order. Rows: van Herk / Gil-Werman (3 compares
            // a pixel whatever n) where the window is whole, the plain scan at the two borders.
            // Columns: whole rows at a time, so reads run along memory.
            Parallel.For(0, H, () => new byte[2 * W], (y, st, gh) =>
            {
                int row = y * W;
                for (int b0 = 0; b0 < W; b0 += n)
                {
                    int b1 = Math.Min(W, b0 + n);
                    byte v = src[row + b0]; gh[b0] = v;
                    for (int i = b0 + 1; i < b1; i++) { byte p = src[row + i]; v = dilate ? (p > v ? p : v) : (p < v ? p : v); gh[i] = v; }
                    v = src[row + b1 - 1]; gh[W + b1 - 1] = v;
                    for (int i = b1 - 2; i >= b0; i--) { byte p = src[row + i]; v = dilate ? (p > v ? p : v) : (p < v ? p : v); gh[W + i] = v; }
                }
                for (int x = 0; x < W; x++)
                {
                    int lo = x - a, hi = x - a + n - 1;
                    if (lo >= 0 && hi <= W - 1)
                    {
                        byte g = gh[hi], h = gh[W + lo];
                        tmp[row + x] = dilate ? (g > h ? g : h) : (g < h ? g : h);
                        continue;
                    }
                    lo = Math.Max(0, lo); hi = Math.Min(W - 1, hi);
                    byte v = dilate ? (byte)0 : (byte)255;
                    for (int i = lo; i <= hi; i++) { byte p = src[row + i]; if (dilate ? p > v : p < v) v = p; }
                    tmp[row + x] = v;
                }
                return gh;
            }, gh => { });
            Parallel.For(0, H, y =>
            {
                int lo = Math.Max(0, y - a), hi = Math.Min(H - 1, y - a + n - 1);
                int orow = y * W;
                byte init = dilate ? (byte)0 : (byte)255;
                for (int x = 0; x < W; x++) dst[orow + x] = init;
                for (int j = lo; j <= hi; j++)
                {
                    int jrow = j * W;
                    if (dilate) { for (int x = 0; x < W; x++) { byte p = tmp[jrow + x]; if (p > dst[orow + x]) dst[orow + x] = p; } }
                    else { for (int x = 0; x < W; x++) { byte p = tmp[jrow + x]; if (p < dst[orow + x]) dst[orow + x] = p; } }
                }
            });
            return dst;
        }

        public static float[] MorphF(float[] src, int W, int H, int n, bool dilate)
        {
            int a = n / 2;
            var tmp = new float[W * H];
            var dst = new float[W * H];
            Parallel.For(0, H, y =>
            {
                int row = y * W;
                for (int x = 0; x < W; x++)
                {
                    int lo = Math.Max(0, x - a), hi = Math.Min(W - 1, x - a + n - 1);
                    float v = src[row + lo];
                    for (int i = lo + 1; i <= hi; i++) { float p = src[row + i]; if (dilate ? p > v : p < v) v = p; }
                    tmp[row + x] = v;
                }
            });
            Parallel.For(0, H, y =>
            {
                int lo = Math.Max(0, y - a), hi = Math.Min(H - 1, y - a + n - 1);
                for (int x = 0; x < W; x++)
                {
                    float v = tmp[lo * W + x];
                    for (int j = lo + 1; j <= hi; j++) { float p = tmp[j * W + x]; if (dilate ? p > v : p < v) v = p; }
                    dst[y * W + x] = v;
                }
            });
            return dst;
        }

        // cv2.distanceTransform(src, DIST_L2, 5): OpenCV's 5x5 chamfer (1, 1.4, 2.1969) in 16.16
        // fixed point; distance to the nearest zero pixel.
        public static float[] DistL2Mask5(bool[] nonzero, int W, int H)
        {
            const int B = 2;
            const uint Init = int.MaxValue;
            const uint DistMax = int.MaxValue >> 2;
            uint hv = (uint)Round(1f * 65536.0), diag = (uint)Round(1.4f * 65536.0), lng = (uint)Round(2.1969f * 65536.0);
            int step = W + 2 * B;
            var t = new uint[(H + 2 * B) * step];
            for (int i = 0; i < t.Length; i++) t[i] = Init;
            for (int y = 0; y < H; y++)
            {
                int row = (y + B) * step + B;
                for (int x = 0; x < W; x++)
                {
                    int j = row + x;
                    if (!nonzero[y * W + x]) { t[j] = 0; continue; }
                    uint t0 = t[j - step * 2 - 1] + lng, v;
                    v = t[j - step * 2 + 1] + lng; if (t0 > v) t0 = v;
                    v = t[j - step - 2] + lng; if (t0 > v) t0 = v;
                    v = t[j - step - 1] + diag; if (t0 > v) t0 = v;
                    v = t[j - step] + hv; if (t0 > v) t0 = v;
                    v = t[j - step + 1] + diag; if (t0 > v) t0 = v;
                    v = t[j - step + 2] + lng; if (t0 > v) t0 = v;
                    v = t[j - 1] + hv; if (t0 > v) t0 = v;
                    t[j] = t0;
                }
            }
            var d = new float[W * H];
            const float scale = 1f / 65536;
            for (int y = H - 1; y >= 0; y--)
            {
                int row = (y + B) * step + B;
                for (int x = W - 1; x >= 0; x--)
                {
                    int j = row + x;
                    uint t0 = t[j];
                    if (t0 > hv)
                    {
                        uint v;
                        v = t[j + step * 2 + 1] + lng; if (t0 > v) t0 = v;
                        v = t[j + step * 2 - 1] + lng; if (t0 > v) t0 = v;
                        v = t[j + step + 2] + lng; if (t0 > v) t0 = v;
                        v = t[j + step + 1] + diag; if (t0 > v) t0 = v;
                        v = t[j + step] + hv; if (t0 > v) t0 = v;
                        v = t[j + step - 1] + diag; if (t0 > v) t0 = v;
                        v = t[j + step - 2] + lng; if (t0 > v) t0 = v;
                        v = t[j + 1] + hv; if (t0 > v) t0 = v;
                        t[j] = t0;
                    }
                    if (t0 > DistMax) t0 = DistMax;
                    d[y * W + x] = (float)(t0 * scale);
                }
            }
            return d;
        }

        // cv2.remap(..., INTER_LINEAR) sample: the map is rounded to 1/32 pixel as OpenCV does.
        // Returns the 4 weights (sum 32768 for 8-bit) and corner indices, BORDER_REPLICATE.
        static void RemapCoef(float mx, float my, int W, int H, out int x0, out int y0, out int fx, out int fy)
        {
            int X = Round(mx * 32.0), Y = Round(my * 32.0);
            x0 = X >> 5; y0 = Y >> 5; fx = X & 31; fy = Y & 31;
        }

        static int Clamp(int v, int lo, int hi) { return v < lo ? lo : (v > hi ? hi : v); }

        // 8-bit BGR image (3 bytes per pixel) at (mx, my), result per channel 0..255.
        // border: true = BORDER_REPLICATE, false = BORDER_CONSTANT 0.
        public static void RemapU8(byte[] img, int W, int H, float mx, float my, bool replicate, int[] outBgr)
        {
            int x0, y0, fx, fy;
            RemapCoef(mx, my, W, H, out x0, out y0, out fx, out fy);
            int w00 = (32 - fx) * (32 - fy) * 32, w01 = fx * (32 - fy) * 32, w10 = (32 - fx) * fy * 32, w11 = fx * fy * 32;
            for (int c = 0; c < 3; c++)
            {
                int p00 = Px(img, W, H, x0, y0, c, replicate), p01 = Px(img, W, H, x0 + 1, y0, c, replicate);
                int p10 = Px(img, W, H, x0, y0 + 1, c, replicate), p11 = Px(img, W, H, x0 + 1, y0 + 1, c, replicate);
                int v = (p00 * w00 + p01 * w01 + p10 * w10 + p11 * w11 + (1 << 14)) >> 15;
                outBgr[c] = Clamp(v, 0, 255);
            }
        }

        static int Px(byte[] img, int W, int H, int x, int y, int c, bool replicate)
        {
            if (x < 0 || y < 0 || x >= W || y >= H)
            {
                if (!replicate) return 0;
                x = Clamp(x, 0, W - 1); y = Clamp(y, 0, H - 1);
            }
            return img[(y * W + x) * 3 + c];
        }

        // float32 single channel remap, BORDER_REPLICATE.
        public static float RemapF(float[] img, int W, int H, float mx, float my)
        {
            int x0, y0, fx, fy;
            RemapCoef(mx, my, W, H, out x0, out y0, out fx, out fy);
            float ax = fx / 32f, ay = fy / 32f;
            float w00 = (1 - ax) * (1 - ay), w01 = ax * (1 - ay), w10 = (1 - ax) * ay, w11 = ax * ay;
            int xa = Clamp(x0, 0, W - 1), xb = Clamp(x0 + 1, 0, W - 1), ya = Clamp(y0, 0, H - 1), yb = Clamp(y0 + 1, 0, H - 1);
            return img[ya * W + xa] * w00 + img[ya * W + xb] * w01 + img[yb * W + xa] * w10 + img[yb * W + xb] * w11;
        }

        // cv2.resize(img, None, fx=s, fy=s, INTER_LINEAR) for nch float channels interleaved.
        // Output size cvRound(w*s) x cvRound(h*s); half-pixel centres, edge clamp.
        public static float[] Resize(float[] src, int w, int h, int nch, double s, out int ow, out int oh)
        {
            ow = Round(w * s); oh = Round(h * s);
            var dst = new float[ow * oh * nch];
            double inv = 1.0 / s;
            int owL = ow;
            // TASK-682: rows in parallel (each output pixel is computed alone, as before)
            Parallel.For(0, oh, y =>
            {
                double fy = (y + 0.5) * inv - 0.5; int sy = (int)Math.Floor(fy); fy -= sy;
                if (sy < 0) { fy = 0; sy = 0; }
                if (sy >= h - 1) { fy = 0; sy = h - 1; }
                int sy1 = Math.Min(sy + 1, h - 1);
                for (int x = 0; x < owL; x++)
                {
                    double fx = (x + 0.5) * inv - 0.5; int sx = (int)Math.Floor(fx); fx -= sx;
                    if (sx < 0) { fx = 0; sx = 0; }
                    if (sx >= w - 1) { fx = 0; sx = w - 1; }
                    int sx1 = Math.Min(sx + 1, w - 1);
                    for (int c = 0; c < nch; c++)
                    {
                        double a = src[(sy * w + sx) * nch + c] * (1 - fx) + src[(sy * w + sx1) * nch + c] * fx;
                        double b = src[(sy1 * w + sx) * nch + c] * (1 - fx) + src[(sy1 * w + sx1) * nch + c] * fx;
                        dst[(y * owL + x) * nch + c] = (float)(a * (1 - fy) + b * fy);
                    }
                }
            });
            return dst;
        }

        // The same for 8-bit sources: rounded back to bytes as OpenCV's 8-bit resize does.
        public static float[] ResizeU8(byte[] src, int w, int h, int nch, double s, out int ow, out int oh)
        {
            var f = new float[src.Length];
            for (int i = 0; i < f.Length; i++) f[i] = src[i];
            float[] r = Resize(f, w, h, nch, s, out ow, out oh);
            // TASK-682: in parallel chunks (each value rounded alone, as before)
            Parallel.For(0, (r.Length + 65535) / 65536, b => { for (int i = b * 65536; i < Math.Min(r.Length, b * 65536 + 65536); i++) r[i] = Clamp(Round(r[i]), 0, 255); });
            return r;
        }

        // cv2.cvtColor(BGR2HSV) for 8-bit, OpenCV's fixed-point tables (H 0..179).
        public static void Hsv(byte[] bgr, int n, byte[] hOut, byte[] sOut, byte[] vOut)
        {
            const int shift = 12;
            var sdiv = new int[256]; var hdiv = new int[256];
            for (int i = 1; i < 256; i++)
            {
                sdiv[i] = Round((255 << shift) / (1.0 * i));
                hdiv[i] = Round((180 << shift) / (6.0 * i));
            }
            for (int p = 0; p < n; p++)
            {
                int b = bgr[p * 3], g = bgr[p * 3 + 1], r = bgr[p * 3 + 2];
                int v = Math.Max(b, Math.Max(g, r)), vmin = Math.Min(b, Math.Min(g, r));
                int diff = v - vmin;
                int vr = v == r ? -1 : 0, vg = v == g ? -1 : 0;
                int s = (diff * sdiv[v] + (1 << (shift - 1))) >> shift;
                int h = (vr & (g - b)) + (~vr & ((vg & (b - r + 2 * diff)) + ((~vg) & (r - g + 4 * diff))));
                h = (h * hdiv[diff] + (1 << (shift - 1))) >> shift;
                h += h < 0 ? 180 : 0;
                hOut[p] = (byte)h; sOut[p] = (byte)s; vOut[p] = (byte)v;
            }
        }

        // scipy.ndimage.gaussian_filter1d(v, sigma, mode) (truncate 4.0), float64.
        public static double[] Gauss1d(double[] v, double sigma, bool nearest)
        {
            int r = (int)(4.0 * sigma + 0.5);
            var k = new double[2 * r + 1];
            double sum = 0;
            for (int i = -r; i <= r; i++) { k[i + r] = Math.Exp(-0.5 / (sigma * sigma) * i * i); sum += k[i + r]; }
            for (int i = 0; i < k.Length; i++) k[i] /= sum;
            int n = v.Length;
            var o = new double[n];
            for (int i = 0; i < n; i++)
            {
                double acc = 0;
                for (int t = -r; t <= r; t++)
                {
                    int j = i + t;
                    if (nearest) j = Clamp(j, 0, n - 1);
                    else j = ReflectHalf(j, n);
                    acc += v[j] * k[t + r];
                }
                o[i] = acc;
            }
            return o;
        }

        // scipy 'reflect' (d c b a | a b c d | d c b a)
        static int ReflectHalf(int j, int n)
        {
            int period = 2 * n;
            j %= period; if (j < 0) j += period;
            return j < n ? j : period - 1 - j;
        }

        // scipy.ndimage.median_filter(v, size, mode='nearest'), odd size.
        public static double[] Median1d(double[] v, int size)
        {
            int n = v.Length, r = size / 2;
            var o = new double[n];
            var win = new double[size];
            for (int i = 0; i < n; i++)
            {
                for (int t = -r; t <= r; t++) win[t + r] = v[Clamp(i + t, 0, n - 1)];
                Array.Sort(win);
                o[i] = win[r];
            }
            return o;
        }

        // np.interp
        public static double Interp(double x, double[] xp, double[] fp)
        {
            if (x <= xp[0]) return fp[0];
            if (x >= xp[xp.Length - 1]) return fp[fp.Length - 1];
            int i = 1;
            while (xp[i] < x) i++;
            double t = (x - xp[i - 1]) / (xp[i] - xp[i - 1]);
            return fp[i - 1] + t * (fp[i] - fp[i - 1]);
        }

        // np.linspace(a, b, n)
        public static double[] Linspace(double a, double b, int n)
        {
            var o = new double[n];
            if (n == 1) { o[0] = a; return o; }
            double step = (b - a) / (n - 1);
            for (int i = 0; i < n; i++) o[i] = a + i * step;
            o[n - 1] = b;
            return o;
        }

        // cv2.fillPoly for one polygon of integer points: pixels whose centre is inside, plus the
        // outline itself (OpenCV fills its edges too).
        public static void FillPoly(byte[] dst, int W, int H, int[] px, int[] py, byte val)
        {
            int n = px.Length;
            int ymin = int.MaxValue, ymax = int.MinValue;
            for (int i = 0; i < n; i++) { ymin = Math.Min(ymin, py[i]); ymax = Math.Max(ymax, py[i]); }
            var xs = new System.Collections.Generic.List<double>();
            for (int y = Math.Max(ymin, 0); y <= Math.Min(ymax, H - 1); y++)
            {
                xs.Clear();
                for (int i = 0; i < n; i++)
                {
                    int j = (i + 1) % n;
                    double y1 = py[i], y2 = py[j];
                    if ((y1 <= y && y2 > y) || (y2 <= y && y1 > y))
                        xs.Add(px[i] + (y - y1) * (px[j] - px[i]) / (y2 - y1));
                }
                xs.Sort();
                for (int k = 0; k + 1 < xs.Count; k += 2)
                {
                    int a = (int)Math.Ceiling(xs[k] - 1e-9), b = (int)Math.Floor(xs[k + 1] + 1e-9);
                    for (int x = Math.Max(a, 0); x <= Math.Min(b, W - 1); x++) dst[y * W + x] = val;
                }
            }
            for (int i = 0; i < n; i++)
            {
                int j = (i + 1) % n;
                Line(dst, W, H, px[i], py[i], px[j], py[j], val);
            }
        }

        static void Line(byte[] dst, int W, int H, int x0, int y0, int x1, int y1, byte val)
        {
            int dx = Math.Abs(x1 - x0), dy = -Math.Abs(y1 - y0), sx = x0 < x1 ? 1 : -1, sy = y0 < y1 ? 1 : -1, err = dx + dy;
            while (true)
            {
                if (x0 >= 0 && y0 >= 0 && x0 < W && y0 < H) dst[y0 * W + x0] = val;
                if (x0 == x1 && y0 == y1) break;
                int e2 = 2 * err;
                if (e2 >= dy) { err += dy; x0 += sx; }
                if (e2 <= dx) { err += dx; y0 += sy; }
            }
        }

        // cv2.Sobel(src, CV_32F, dx, dy, ksize=5), BORDER_REFLECT_101.
        public static Plane Sobel5(Plane src, bool dxDir)
        {
            float[] smooth = { 1, 4, 6, 4, 1 }, deriv = { -1, -2, 0, 2, 1 };
            float[] kx = dxDir ? deriv : smooth, ky = dxDir ? smooth : deriv;
            int W = src.W, H = src.H;
            var tmp = new float[W * H];
            Parallel.For(0, H, y =>
            {
                for (int x = 0; x < W; x++)
                {
                    float a = 0;
                    for (int t = 0; t < 5; t++) a += kx[t] * src.D[y * W + Reflect101(x - 2 + t, W)];
                    tmp[y * W + x] = a;
                }
            });
            var dst = new Plane(W, H);
            Parallel.For(0, H, y =>
            {
                for (int x = 0; x < W; x++)
                {
                    float a = 0;
                    for (int t = 0; t < 5; t++) a += ky[t] * tmp[Reflect101(y - 2 + t, H) * W + x];
                    dst.D[y * W + x] = a;
                }
            });
            return dst;
        }

        // cv2.connectedComponentsWithStats(.., 8): per component its area and centroid.
        public static int[] Components(byte[] m, int W, int H, out int count, out int[] area, out double[] cxs, out double[] cys)
        {
            var lab = new int[W * H];
            var areas = new System.Collections.Generic.List<int> { 0 };
            var sx = new System.Collections.Generic.List<double> { 0 };
            var sy = new System.Collections.Generic.List<double> { 0 };
            var stack = new System.Collections.Generic.Stack<int>();
            int next = 1;
            for (int p = 0; p < W * H; p++)
            {
                if (m[p] == 0 || lab[p] != 0) continue;
                int id = next++; long a = 0; double tx = 0, ty = 0;
                lab[p] = id; stack.Push(p);
                while (stack.Count > 0)
                {
                    int q = stack.Pop(); int qx = q % W, qy = q / W;
                    a++; tx += qx; ty += qy;
                    for (int oy = -1; oy <= 1; oy++)
                        for (int ox = -1; ox <= 1; ox++)
                        {
                            int nx = qx + ox, ny = qy + oy;
                            if (nx < 0 || ny < 0 || nx >= W || ny >= H) continue;
                            int r = ny * W + nx;
                            if (m[r] != 0 && lab[r] == 0) { lab[r] = id; stack.Push(r); }
                        }
                }
                areas.Add((int)a); sx.Add(tx / a); sy.Add(ty / a);
            }
            count = next; area = areas.ToArray(); cxs = sx.ToArray(); cys = sy.ToArray();
            return lab;
        }

        // cv2.warpAffine(src, np.float32([[s, 0, tx], [0, s, ty]]), (W, H), INTER_LINEAR,
        // BORDER_REPLICATE) for one 8-bit image of nch interleaved channels: OpenCV inverts the
        // matrix in double, then walks the destination in 1/1024 fixed point and rounds each
        // source point to 1/32 pixel (AB_BITS 10, INTER_BITS 5, round_delta 16).
        public static byte[] WarpAffineU8(byte[] src, int sw, int sh, int nch, float s, float tx, float ty, int W, int H)
        {
            double m0 = s, m2 = tx, m4 = s, m5 = ty;
            double D = m0 * m4; D = D != 0 ? 1.0 / D : 0;
            double a11 = m4 * D, a22 = m0 * D;
            double b1 = -a11 * m2, b2 = -a22 * m5;
            var adelta = new int[W];   // M[0] * x; bdelta (M[3] * x) is 0 for this matrix
            for (int x = 0; x < W; x++) adelta[x] = Round(a11 * x * 1024);
            var dst = new byte[W * H * nch];
            Parallel.For(0, H, y =>
            {
                int X0 = Round(b1 * 1024) + 16;                  // (M[1] y + M[2]), M[1] = 0
                int Y0 = Round((a22 * y + b2) * 1024) + 16;
                for (int x = 0; x < W; x++)
                {
                    int X = (X0 + adelta[x]) >> 5, Y = Y0 >> 5;
                    int ix = X >> 5, iy = Y >> 5, fx = X & 31, fy = Y & 31;
                    int w00 = (32 - fx) * (32 - fy) * 32, w01 = fx * (32 - fy) * 32, w10 = (32 - fx) * fy * 32, w11 = fx * fy * 32;
                    int xa = Clamp(ix, 0, sw - 1), xb = Clamp(ix + 1, 0, sw - 1), ya = Clamp(iy, 0, sh - 1), yb = Clamp(iy + 1, 0, sh - 1);
                    for (int c = 0; c < nch; c++)
                    {
                        int v = (src[(ya * sw + xa) * nch + c] * w00 + src[(ya * sw + xb) * nch + c] * w01 +
                                 src[(yb * sw + xa) * nch + c] * w10 + src[(yb * sw + xb) * nch + c] * w11 + (1 << 14)) >> 15;
                        dst[(y * W + x) * nch + c] = (byte)Clamp(v, 0, 255);
                    }
                }
            });
            return dst;
        }

        // OpenCV's computeResizeAreaTab (imgproc/resize.cpp): source index and weight per
        // destination index, for a down-scale by a non-integer factor.
        static void AreaTab(int ssize, int dsize, double scale, System.Collections.Generic.List<int> di,
            System.Collections.Generic.List<int> si, System.Collections.Generic.List<float> al)
        {
            for (int dx = 0; dx < dsize; dx++)
            {
                double fsx1 = dx * scale, fsx2 = fsx1 + scale;
                double cellWidth = Math.Min(scale, ssize - fsx1);
                int sx1 = (int)Math.Ceiling(fsx1), sx2 = (int)Math.Floor(fsx2);
                sx2 = Math.Min(sx2, ssize - 1);
                sx1 = Math.Min(sx1, sx2);
                if (sx1 - fsx1 > 1e-3) { di.Add(dx); si.Add(sx1 - 1); al.Add((float)((sx1 - fsx1) / cellWidth)); }
                for (int sx = sx1; sx < sx2; sx++) { di.Add(dx); si.Add(sx); al.Add((float)(1.0 / cellWidth)); }
                if (fsx2 - sx2 > 1e-3) { di.Add(dx); si.Add(sx2); al.Add((float)(Math.Min(Math.Min(fsx2 - sx2, 1.0), cellWidth) / cellWidth)); }
            }
        }

        // cv2.resize(src, (dw, dh), interpolation=INTER_AREA) for an 8-bit 3-channel image shrunk
        // by a non-integer factor: ResizeArea_Invoker with float sums, saturate_cast (round half
        // to even) per output byte.
        public static byte[] ResizeAreaU8(byte[] src, int sw, int sh, int dw, int dh)
        {
            double sx = 1.0 / ((double)dw / sw), sy = 1.0 / ((double)dh / sh);
            if (sx < 1 || sy < 1) throw new InvalidOperationException("area: not a down-scale");
            var xd = new System.Collections.Generic.List<int>(); var xs = new System.Collections.Generic.List<int>(); var xa = new System.Collections.Generic.List<float>();
            var yd = new System.Collections.Generic.List<int>(); var ys = new System.Collections.Generic.List<int>(); var ya = new System.Collections.Generic.List<float>();
            AreaTab(sw, dw, sx, xd, xs, xa);
            AreaTab(sh, dh, sy, yd, ys, ya);
            var dst = new byte[dw * dh * 3];
            // rows are independent once grouped by destination row
            var start = new int[dh + 1];
            for (int j = 0; j < yd.Count; j++) start[yd[j] + 1] = j + 1;
            for (int r = 1; r <= dh; r++) if (start[r] < start[r - 1]) start[r] = start[r - 1];
            Parallel.For(0, dh, dy =>
            {
                var buf = new float[dw * 3]; var sum = new float[dw * 3];
                for (int j = start[dy]; j < start[dy + 1]; j++)
                {
                    float beta = ya[j]; int srow = ys[j] * sw * 3;
                    Array.Clear(buf, 0, buf.Length);
                    for (int k = 0; k < xd.Count; k++)
                    {
                        int sxn = srow + xs[k] * 3, dxn = xd[k] * 3; float al = xa[k];
                        buf[dxn] = buf[dxn] + src[sxn] * al; buf[dxn + 1] = buf[dxn + 1] + src[sxn + 1] * al; buf[dxn + 2] = buf[dxn + 2] + src[sxn + 2] * al;
                    }
                    if (j == start[dy]) for (int i = 0; i < sum.Length; i++) sum[i] = beta * buf[i];
                    else for (int i = 0; i < sum.Length; i++) sum[i] += beta * buf[i];
                }
                for (int i = 0; i < sum.Length; i++) dst[dy * dw * 3 + i] = (byte)Clamp((int)Math.Round((double)sum[i], MidpointRounding.ToEven), 0, 255);
            });
            return dst;
        }

        // np.median of a list
        public static double Median(System.Collections.Generic.List<float> v)
        {
            var a = v.ToArray(); Array.Sort(a);
            int n = a.Length;
            if (n == 0) return double.NaN;
            return n % 2 == 1 ? a[n / 2] : (a[n / 2 - 1] + (double)a[n / 2]) / 2;
        }
    }
}
