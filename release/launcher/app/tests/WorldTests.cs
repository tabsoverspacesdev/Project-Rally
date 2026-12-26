// The world fill builder (src/WorldImg.cs, WorldRecipe.cs, WorldCache.cs) against
// release/launcher/world-cache-format.md. Fast checks always; the full build on synthetic map
// art with --world (about a minute per build); this PC's own art, read only, with
// --world-real <root> (writes only under <root>, which must be in the test temp folder).
// No game art is in the repo: the synthetic pages are drawn here, into the test temp folder.
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;

namespace CoopLauncher
{
    internal static partial class Tests
    {
        static void WorldTests(string tmp)
        {
            // numpy.random.default_rng: values from NumPy's own documentation
            var r = new Pcg64(12345);
            Check(r.Random() == 0.22733602246716966, "world rng: default_rng(12345).random()");
            var r2 = new Pcg64(12345);
            Check(r2.Integers(0, 10) == 6 && r2.Integers(0, 10) == 2 && r2.Integers(0, 10) == 7, "world rng: default_rng(12345).integers(0, 10, 3) = 6 2 7");
            var r3 = new Pcg64(42);
            Check(r3.Random() == 0.7739560485559633 && r3.Random() == 0.4388784397520523 && r3.Random() == 0.8585979199113825, "world rng: default_rng(42).random(3)");

            // PNG: stored blocks, exact size, real PNG
            Check(WorldPng.FileSize(1024, 1024) == 4195716 && WorldPng.FileSize(453, 1024) == 1856720 && WorldPng.FileSize(1024, 155) == 635148 && WorldPng.FileSize(453, 155) == 281103,
                "world png: sizes as the format (section 3)");
            Check(WorldPng.FileSize(512, 512) == 1049236 && WorldPng.FileSize(512, 339) == 694729 && WorldPng.FileSize(256, 234) == 239933 && WorldPng.FileSize(256, 256) == 262488,
                "world png: sizes (512 tile 1,049,236; v 3's 512 x 339 694,729 and 256 x 234 239,933; v9 fill_lod 256 x 256 262,488)");
            Check(WorldCache.Tile == 512 && WorldCache.Cols == 4 && WorldCache.Rows == 4 && WorldCache.ArtW == 2048 && WorldCache.ArtH == 2048 &&
                  Math.Min(WorldCache.Tile, WorldCache.ArtH - 3 * WorldCache.Tile) == 512 && WorldCache.LodW == 256 && WorldCache.LodH == 256,
                "world v9: 512 grid of 4 x 4 over the 2048 x 2048 art, bottom row 512, preview 256 x 256");
            Check(WorldRecipe.X0 == -462 && WorldRecipe.Y0 == 0 && WorldRecipe.W == 3396 && WorldRecipe.H == 3396 &&
                  string.Join(",", WorldRecipe.Order) == "kro,kr1,krf" && WorldCache.RecipeId == "unified-world-v9-20261221" && WorldCache.Port == 5,
                "world v9: canvas -462, 0, 3396 x 3396, Frontiers drawn over KR1, recipe unified-world-v9-20261221 port 5 (mod/coop/world_cache.lua)");
            // world\current's launcher_background crop (world.json still lists it for the mod's reader;
            // Home no longer draws it: it shows the home map's unmodified square)
            Check(WorldRecipe.BgX == -462 && WorldRecipe.BgY == 300 && WorldRecipe.BgWidth == 3396 && WorldRecipe.BgKroTop == 1740 && WorldRecipe.BgW == 2560 && WorldRecipe.BgH == 1440 &&
                  WorldRecipe.BgX - WorldRecipe.X0 >= 0 && WorldRecipe.BgX - WorldRecipe.X0 + WorldRecipe.BgWidth <= WorldRecipe.W && WorldRecipe.BgY + Math.Round(WorldRecipe.BgWidth * 9 / 16) <= WorldRecipe.H,
                "world v9: the background crop (x -462, y 300, width 3396, Origins top 1740, 2560 x 1440) lies inside the canvas (no clamp, no squash)");
            int tw = 70, th = 300;
            var px = new byte[tw * th * 4];
            for (int i = 0; i < px.Length; i++) px[i] = (byte)(i * 7 + (i >> 9));
            byte[] png = WorldPng.Encode(px, tw, th);
            Check(png.Length == WorldPng.FileSize(tw, th) && WorldPng.Valid(png, tw, th), "world png: encoder output passes the reader's walk");
            Check(DecodeRgba(png, tw, th).SequenceEqual(px), "world png: GDI+ decodes it to the same RGBA");
            var bad = (byte[])png.Clone(); bad[33 + 8 + 2 + 3] ^= 1;   // first block's NLEN
            Check(!WorldPng.Valid(bad, tw, th), "world png: a broken NLEN fails the walk");
            Check(!WorldPng.Valid(png.Concat(new byte[] { 0 }).ToArray(), tw, th), "world png: a byte after IEND fails");
            Check(!WorldPng.Valid(png, tw + 1, th), "world png: other width fails");
            byte[] again = WorldPng.Encode(px, tw, th);
            Check(again.SequenceEqual(png), "world png: same pixels, same bytes");

            // world.json: what the writer writes reads back; hostile edits are refused
            var keys = new Dictionary<string, string> { { "kr1", new string('a', 64) }, { "krf", new string('b', 64) }, { "kro", new string('c', 64) }, { "fill", new string('7', 64) } };
            // v 4: all 16 tiles listed, row order
            var tiles = new List<KeyValuePair<WorldTile, byte[]>>();
            for (int tr = 0; tr < 4; tr++)
                for (int tc = 0; tc < 4; tc++)
                    tiles.Add(new KeyValuePair<WorldTile, byte[]>(new WorldTile { C = tc, R = tr, W = 512, H = 512, Bytes = 1049236, Sha256 = new string(tr == 3 ? 'e' : 'd', 64) }, null));
            var bgt = new WorldTile { W = 2560, H = 1440, Bytes = WorldPng.FileSize(2560, 1440), Sha256 = new string('9', 64) };
            var lodt = new WorldTile { W = 256, H = 256, Bytes = WorldPng.FileSize(256, 256), Sha256 = new string('8', 64) };
            string idx = WorldCache.IndexText(new string('f', 64), keys, tiles, lodt, bgt);
            Func<string, string> reason = s => { try { WorldCache.ReadIndex(Encoding.ASCII.GetBytes(s)); return null; } catch (WorldFail f) { return f.Reason; } };
            Check(reason(idx) == null, "world json: written index reads back (" + reason(idx) + ")");
            Check(Encoding.ASCII.GetByteCount(idx) <= WorldJson.MaxBytes, "world json: under 16 KiB");
            Check(reason(idx.Replace("\"v\": 4", "\"v\": 3")) == "format", "world json: other v (a v 3 cache) refused");
            Check(idx.Contains("\"v\": 4,") && reason(idx.Replace("\"v\": 4", "\"v\": 2")) == "format", "world json: v 4 written, a v 2 cache refused");
            // v 4: every tile listed; one left out (v 3 left clear tiles out) is refused
            int c33 = idx.IndexOf(",\n    {\"c\": 3, \"r\": 3", StringComparison.Ordinal);
            Check(c33 > 0 && reason(idx.Substring(0, c33) + idx.Substring(idx.IndexOf('}', c33) + 1)) == "json schema",
                "world json: an index with 15 of the 16 tiles refused (v 4 lists every tile)");
            // v 4: the contract's exact key order and fields
            string[] order = { "\"format\": \"rally-world-fill\"", "\"v\": 4", "\"recipe\": {\"id\": \"unified-world-v9-20261221\", \"port\": 5}", "\"games\": [\"kr1\", \"krf\", \"kro\"]",
                "\"layout\": {", "\"krf\": {\"x\": 1014, \"y\": 660, \"scale\": 1}", "\"kro\": {\"x\": -462, \"y\": 2316, \"scale\": 1}",
                "\"coming_soon\": {\"x\": 1920, \"y\": 0, \"w\": 1014, \"h\": 660}", "\"never_on_screen\": {\"x\": -462, \"y\": 0, \"w\": 462, \"h\": 1080}",
                "\"keys\": {\"kr1\": ", "\"fill\": \"" + new string('7', 64) + "\"}", "\"world_key\": ", "\"canvas\": {\"x0\": -462, \"y0\": 0, \"w\": 3396, \"h\": 3396}",
                "\"art\": {\"w\": 2048, \"h\": 2048}", "\"tile\": 512, \"cols\": 4, \"rows\": 4", "\"lod\": {\"w\": 256, \"h\": 256, \"bytes\": 262488, \"sha256\": \"" + new string('8', 64) + "\"}",
                "\"tiles\": [", "\"background\": {\"w\": 2560, \"h\": 1440, \"sha256\": \"" + new string('9', 64) + "\"}\n}\n" };
            int op = 0; bool inOrder = true;
            foreach (var s in order) { int at = idx.IndexOf(s, op, StringComparison.Ordinal); if (at < 0) { inOrder = false; break; } op = at + s.Length; }
            Check(inOrder && !idx.Contains("\"check\"") && !idx.Contains("\"seeds\""), "world json: v 4 fields in the contract's order, no v 2 check or seeds");
            Check(reason(idx.Replace(", \"fill\": \"" + new string('7', 64) + "\"", "")) == "json schema", "world json: keys without the fill key refused");
            Check(reason(idx.Replace("\"art\": {\"w\": 2048", "\"art\": {\"w\": 2047")) == "grid differs", "world json: other art size refused");
            Check(reason(idx.Replace("\"bytes\": 262488", "\"bytes\": 262489")) == "tile size", "world json: fill_lod bytes off the formula refused");
            Check(reason(idx.Replace("\"w\": 256, \"h\": 256", "\"w\": 256, \"h\": 257")) == "tile size", "world json: fill_lod of another size refused");
            Check(reason(idx.Replace("\"lod\": {", "\"lodx\": {")) == "json schema", "world json: index without the lod refused");
            Check(reason(idx.Replace("\"w\": 512, \"h\": 512", "\"w\": 512, \"h\": 339")) == "tile size", "world json: v 3's 339-high bottom-row tiles refused (v9 tiles are all 512)");
            Check(reason(idx.Replace("\"tile\": 512", "\"tile\": 1024")) == "grid differs", "world json: a 1024 grid (v 2) refused");
            // the launcher background: exact size 14,748,233 bytes, listed, checked
            Check(WorldPng.FileSize(2560, 1440) == 14748233, "world png: background size 14,748,233 as the format");
            Check(reason(idx.Replace(",\n  \"background\": {\"w\": 2560, \"h\": 1440, \"sha256\": \"" + new string('9', 64) + "\"}\n", "\n")) == "json schema",
                "world json: index without the background refused");
            Check(reason(idx.Replace("\"h\": 1440, \"sha256\"", "\"h\": 1440, \"bytes\": 14748233, \"sha256\"")) == "json schema", "world json: a background bytes field (over 1e7) refused");
            Check(reason(idx.Replace("\"w\": 2560, \"h\": 1440", "\"w\": 2561, \"h\": 1440")) == "tile size", "world json: background of another size refused");
            var bgOff = new WorldTile { W = 2560, H = 1440, Bytes = 14748234, Sha256 = new string('9', 64) };
            bool threw = false;
            try { WorldCache.IndexText(new string('f', 64), keys, tiles, lodt, bgOff); } catch (WorldFail) { threw = true; }
            Check(threw, "world json: the writer refuses a background off the formula");
            var lodOff = new WorldTile { W = 256, H = 256, Bytes = 262489, Sha256 = new string('8', 64) };
            threw = false;
            try { WorldCache.IndexText(new string('f', 64), keys, tiles, lodOff, bgt); } catch (WorldFail) { threw = true; }
            Check(threw, "world json: the writer refuses a fill_lod off the formula");
            // v, the recipe id, the port and the fill art's key all feed the world key: an older cache rebuilds
            var keys2 = new Dictionary<string, string>(keys); keys2["fill"] = new string('6', 64);
            Check(WorldCache.WorldKey(keys) != WorldCache.WorldKey(keys, 3, "stitched-fill-20261221", 3) &&
                  WorldCache.WorldKey(keys) != WorldCache.WorldKey(keys, 4, "stitched-fill-20261221", 4) &&
                  WorldCache.WorldKey(keys) != WorldCache.WorldKey(keys, 4, WorldCache.RecipeId, 3) &&
                  WorldCache.WorldKey(keys) != WorldCache.WorldKey(keys, 3, WorldCache.RecipeId, WorldCache.Port) &&
                  WorldCache.WorldKey(keys) != WorldCache.WorldKey(keys2) &&
                  WorldCache.WorldKey(keys) == WorldCache.WorldKey(keys, WorldCache.V, WorldCache.RecipeId, WorldCache.Port),
                "world key: v, recipe id, port and the fill key each change the key (a v 3 cache is rebuilt)");
            // 2 of 3 sea strip: a 2-of-3 key differs from the pre-sea (charcoal) key; all three is unchanged
            var keysAb = new Dictionary<string, string>(keys); keysAb["krf"] = WorldCache.AbsentKey;
            Check(WorldCache.WorldKey(keysAb) != WorldCache.WorldKey(keysAb, WorldCache.V, WorldCache.RecipeId, WorldCache.Port, false) &&
                  WorldCache.WorldKey(keys) == WorldCache.WorldKey(keys, WorldCache.V, WorldCache.RecipeId, WorldCache.Port, false),
                "world key: a 2-of-3 charcoal-strip cache rebuilds with the sea strip; the all-three key is unchanged");
            Check(reason(idx.Replace("\"tile\": 512", "\"tile\": 5e2")) == "json grammar", "world json: exponent refused");
            Check(reason(idx.Replace("\"bytes\": 262488", "\"bytes\": inf")) == "json grammar", "world json: inf refused");
            Check(reason(idx.Replace("\"bytes\": 262488", "\"bytes\": 0x10")) == "json grammar", "world json: hex refused");
            // The number and hash patterns end in \z, so a trailing newline is no match
            {
                var jt = typeof(WorldJson);
                var numRx = (System.Text.RegularExpressions.Regex)jt.GetField("Num", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static).GetValue(null);
                string hex = new string('a', 64);
                string hexNl = null;
                try { WorldJson.Hex(hex + "\n"); } catch (WorldFail f) { hexNl = f.Reason; }
                string hexOk = null;
                try { hexOk = WorldJson.Hex(hex); } catch (WorldFail) { }
                Check(numRx.IsMatch("-12.5") && numRx.IsMatch("0") && !numRx.IsMatch("12\n") && !numRx.IsMatch("1.5\n"),
                    "world json: a number with a trailing newline is not a number (S671-2)");
                Check(hexOk == hex && hexNl == "json schema", "world json: a 64-hex hash with a trailing newline is refused (S671-2)");
            }
            Check(reason(idx.Replace("\"krf\": {\"x\": 1014,", "\"krf\": {\"x\": 1015,")) == "layout differs", "world json: moved layout refused");
            Check(reason(idx.Replace("\"x\": 1920, \"y\": 0, \"w\": 1014, \"h\": 660", "\"x\": 1920, \"y\": 0, \"w\": 1137.38, \"h\": 644.3")) == "layout differs",
                "world json: v8's coming_soon rect refused (v9 is 1920, 0, 1014 x 660)");
            Check(reason(idx.Replace("\"v\": 4,", "\"v\": 4, \"v\": 4,")) == "json grammar", "world json: duplicate key refused");
            Check(reason(idx.Replace("\"v\": 4,", "\"v\": 4, \"x\": 1,")) == "json schema", "world json: extra key refused");
            Check(reason(idx.Replace("unified-world", "unified\\u0041world")) == "json grammar", "world json: backslash refused");
            Check(reason(idx.Replace("\"bytes\": 1049236", "\"bytes\": 1049237")) == "tile size", "world json: bytes off the formula refused");
            Check(reason(idx.Replace("[\"kr1\", \"krf\", \"kro\"]", "[\"kr1\", \"krf\"]")) == "games", "world json: two-game set refused (v1)");
            Check(reason(idx.Replace("\"c\": 3, \"r\": 3", "\"c\": 4, \"r\": 3")) == "json schema", "world json: tile outside the grid refused");

            // v 3: no fill inside the maps past the rim, on synthetic art
            {
                int aw = WorldCache.ArtW, ah = WorldCache.ArtH;
                var none = new byte[aw * ah * 4];
                var all = new byte[aw * ah * 4];
                for (int i = 3; i < all.Length; i += 4) all[i] = 255;
                long inMaps = WorldCache.FillUnderMaps(all);
                // the rims only: every art pixel whose centre is inside a map, within Rim of its
                // edge, and not deeper than Rim inside any other map (KR1 and Frontiers overlap)
                var rim = new byte[aw * ah * 4];
                double sx = WorldCache.ArtSx, sy = WorldCache.ArtSy;
                for (int pass = 0; pass < 2; pass++)
                    foreach (var g in WorldRecipe.Games)
                    {
                        double x0 = (WorldRecipe.LX(g) - WorldRecipe.X0) / sx, x1 = (WorldRecipe.LX(g) + 1920 * WorldRecipe.LS(g) - WorldRecipe.X0) / sx;
                        double y0 = (WorldRecipe.LY(g) - WorldRecipe.Y0) / sy, y1 = (WorldRecipe.LY(g) + 1080 * WorldRecipe.LS(g) - WorldRecipe.Y0) / sy;
                        for (int y = 0; y < ah; y++)
                            for (int x = 0; x < aw; x++)
                            {
                                double cx = x + .5, cy = y + .5;
                                bool inR = cx >= x0 && cx < x1 && cy >= y0 && cy < y1;
                                bool deep = cx >= x0 + 2 && cx < x1 - 2 && cy >= y0 + 2 && cy < y1 - 2;
                                if (pass == 0 && inR && !deep) rim[(y * aw + x) * 4 + 3] = 255;
                                if (pass == 1 && deep) rim[(y * aw + x) * 4 + 3] = 0;
                            }
                    }
                Check(WorldCache.FillUnderMaps(none) == 0 && WorldCache.FillUnderMaps(rim) == 0 && inMaps > 2000000,
                    "world v3: fill-under-maps is 0 for no fill and for the 2 px rims, " + inMaps + " for fill everywhere");
                var rimPlus = (byte[])rim.Clone();
                rimPlus[(1500 * aw + 600) * 4 + 3] = 1;   // deep inside Origins (v9: art x 0 to 1157.9, y 1396.7 to 2048)
                Check(WorldCache.FillUnderMaps(rimPlus) == 1, "world v3 (mutant): one barely opaque pixel deep in Origins counts");
                // FillOnCanvas: opaque art keeps its colour, transparent art gives the strip colour
                var one = new byte[aw * ah * 4];
                for (int i = 0; i < one.Length; i += 4) { one[i] = 10; one[i + 1] = 120; one[i + 2] = 230; one[i + 3] = (byte)(i / 4 % aw < aw / 2 ? 255 : 0); }
                byte[] cv = WorldCache.FillOnCanvas(one);
                int W0 = WorldRecipe.W;
                Func<int, int, string> pxs = (x, y) => cv[(y * W0 + x) * 4] + "," + cv[(y * W0 + x) * 4 + 1] + "," + cv[(y * W0 + x) * 4 + 2] + "," + cv[(y * W0 + x) * 4 + 3];
                Check(cv.Length == W0 * WorldRecipe.H * 4 && pxs(10, 10) == "10,120,230,255" && pxs(W0 - 5, WorldRecipe.H - 5) == "34,29,27,255",
                    "world v3: the fill on the canvas keeps opaque art and shows the strip colour where the art is clear (" + pxs(10, 10) + " " + pxs(W0 - 5, WorldRecipe.H - 5) + ")");

                // v 4: ComposeWorld on synthetic art. Maps of one colour each (BGRA); the fill clear
                // except an opaque green block at art (1800..1900, 1700..1800), outside every map.
                var solid = new Dictionary<string, byte[]>();
                var colours = new Dictionary<string, byte[]> { { "kr1", new byte[] { 200, 10, 10 } }, { "krf", new byte[] { 10, 200, 10 } }, { "kro", new byte[] { 10, 10, 200 } } };
                foreach (var g in WorldRecipe.Games)
                {
                    var mb = new byte[1920 * 1080 * 4];
                    for (int i = 0; i < mb.Length; i += 4) { mb[i] = colours[g][0]; mb[i + 1] = colours[g][1]; mb[i + 2] = colours[g][2]; mb[i + 3] = 255; }
                    solid[g] = mb;
                }
                for (int y = 0; y < 1080; y++) for (int x = 0; x < 10; x++) solid["kro"][(y * 1920 + 1000 + x) * 4 + 3] = 0;   // a clear stripe in Origins
                var fz = new byte[aw * ah * 4];
                for (int y = 1700; y < 1800; y++) for (int x = 1800; x < 1900; x++) { int i = (y * aw + x) * 4; fz[i] = 5; fz[i + 1] = 250; fz[i + 2] = 5; fz[i + 3] = 255; }
                byte[] wv = WorldCache.ComposeWorld(fz, solid);
                Func<int, int, string> wp = (x, y) => wv[(y * aw + x) * 4] + "," + wv[(y * aw + x) * 4 + 1] + "," + wv[(y * aw + x) * 4 + 2] + "," + wv[(y * aw + x) * 4 + 3];
                bool allOpaque = true;
                for (int i = 3; i < wv.Length; i += 4) if (wv[i] != 255) { allOpaque = false; break; }
                // v9 (sx = 3396 / 2048): art (500, 200) KR1 only; (1100, 581) = world (1362, 963), in
                // both, Frontiers on top; (1700, 900) Frontiers only; (600, 1500) Origins; (100, 300)
                // the west strip; (1850, 1750) the fill block; Origins' clear stripe: map x 1000..1010
                // = world 538..548 = art 603.1..609.1, so art x 606
                Check(wv.Length == aw * ah * 4 && allOpaque && wp(500, 200) == "200,10,10,255" && wp(1100, 581) == "10,200,10,255" && wp(1700, 900) == "10,200,10,255" &&
                      wp(600, 1500) == "10,10,200,255" && wp(100, 300) == "34,29,27,255" && wp(1850, 1750) == "5,250,5,255" && wp(606, 1500) == "34,29,27,255",
                    "world v9: composed world is opaque; each map in its rectangle, Frontiers over KR1, the strip and fill outside, clear map pixels show what is under (" +
                    wp(500, 200) + " " + wp(1100, 581) + " " + wp(1700, 900) + " " + wp(600, 1500) + " " + wp(100, 300) + " " + wp(1850, 1750) + " " + wp(606, 1500) + ")");
                // KR1's bottom edge (world y 1080 = art y 651.31) west of Frontiers (art x 500 is
                // world x 367.1): art row 651 straddles it, so it blends KR1 over the strip by area
                // (31 % KR1), neither colour exactly
                Check(wp(500, 650) == "200,10,10,255" && wp(500, 652) == "34,29,27,255" && wv[(651 * aw + 500) * 4] > 34 && wv[(651 * aw + 500) * 4] < 200,
                    "world v9: a map edge pixel is area-blended with what is under it (" + wp(500, 650) + " " + wp(500, 651) + " " + wp(500, 652) + ")");
                // a 1-pixel checkerboard KR1 (black / white) area-averages to grey deep inside
                var chk = new Dictionary<string, byte[]>(solid);
                var cb = new byte[1920 * 1080 * 4];
                for (int y = 0; y < 1080; y++) for (int x = 0; x < 1920; x++) { int i = (y * 1920 + x) * 4; byte v = (byte)((x + y) % 2 == 0 ? 0 : 255); cb[i] = v; cb[i + 1] = v; cb[i + 2] = v; cb[i + 3] = 255; }
                chk["kr1"] = cb;
                byte[] wc = WorldCache.ComposeWorld(fz, chk);
                int grey = 0;
                for (int y = 100; y < 300; y++) for (int x = 400; x < 600; x++) if (Math.Abs(wc[(y * aw + x) * 4] - 128) <= 8) grey++;
                Check(grey == 200 * 200, "world v4: maps are area-scaled (a 1 px checkerboard becomes grey, " + grey + " of 40000 within 8 of 128)");
                // The edge pixel is exactly KR1's share of its footprint over the
                // strip under it (f from the layout, not from the builder): f * 200 + (1 - f) * 34
                {
                    double edgeF = (WorldRecipe.LY("kr1") + 1080 * WorldRecipe.LS("kr1") - WorldRecipe.Y0) / WorldCache.ArtSy - 651;
                    int edgeWant = (int)Math.Round(edgeF * 200 + (1 - edgeF) * 34), edgeGot = wv[(651 * aw + 500) * 4];
                    Check(edgeF > 0.05 && edgeF < 0.95 && Math.Abs(edgeGot - edgeWant) <= 1,
                        "world v4: a map edge pixel is KR1 over what is under it by the share of its footprint inside KR1 (f " + edgeF.ToString("0.000") + ", want " + edgeWant + ", got " + edgeGot + ")");
                }
                // a fill or a map of the wrong size is refused as "world compose", before any pixel is read
                Func<Func<byte[]>, string> composeFail = mk => { try { mk(); return "composed"; } catch (WorldFail f) { return f.Reason; } catch (Exception e) { return e.GetType().Name; } };
                var shortKr1 = new Dictionary<string, byte[]>(solid);
                shortKr1["kr1"] = new byte[16];
                string cfFill = composeFail(() => WorldCache.ComposeWorld(new byte[aw * ah * 4 - 4], solid)), cfMap = composeFail(() => WorldCache.ComposeWorld(fz, shortKr1));
                Check(cfFill == "world compose" && cfMap == "world compose",
                    "world v4: ComposeWorld refuses a fill or a map of the wrong size (" + cfFill + ", " + cfMap + ")");

                // v9 feather: Frontiers all sea (200,180,120 BGR, inside its sea HSV) with a
                // land island (40,140,60) at map x 10..39, y 600..639 in the west band; the fill opaque
                // sea everywhere (160,150,100). The outside pixel is the fill, so t = d / 96 gives
                // map (24, y) = 170,158,105 (d 24.5), (48, y) = 180,165,110, (0, y) and (x, 1079) = 160,150,100 (d 0.5).
                {
                    var feMap = new byte[1920 * 1080 * 4];
                    for (int qy = 0; qy < 1080; qy++)
                        for (int qx = 0; qx < 1920; qx++)
                        {
                            int qi = (qy * 1920 + qx) * 4; bool feIsl = (qx >= 10 && qx < 40 && qy >= 600 && qy < 640) || (qx >= 20 && qx < 23 && qy >= 500 && qy < 503);
                            feMap[qi] = feIsl ? (byte)40 : (byte)200; feMap[qi + 1] = feIsl ? (byte)140 : (byte)180; feMap[qi + 2] = feIsl ? (byte)60 : (byte)120; feMap[qi + 3] = 255;
                        }
                    var feFill = new byte[aw * ah * 4];
                    for (int qi = 0; qi < feFill.Length; qi += 4) { feFill[qi] = 160; feFill[qi + 1] = 150; feFill[qi + 2] = 100; feFill[qi + 3] = 255; }
                    byte[] feOut = WorldCache.FeatherKrf(feMap, feFill, feFill, true), feMut = WorldCache.FeatherKrf(feMap, feFill, feFill, false);
                    Func<byte[], int, int, string> fePx = (b, qx, qy) => b[(qy * 1920 + qx) * 4] + "," + b[(qy * 1920 + qx) * 4 + 1] + "," + b[(qy * 1920 + qx) * 4 + 2];
                    // 1: the west band blends toward the outside fill by d / 96 (up to 96 px); x 96 is unchanged
                    Check(WorldCache.Feather == 96 && fePx(feOut, 0, 700) == "160,150,100" && fePx(feOut, 24, 700) == "170,158,105" && fePx(feOut, 48, 700) == "180,165,110" &&
                          fePx(feOut, 90, 700) != "200,180,120" && fePx(feOut, 96, 700) == "200,180,120" && fePx(feOut, 900, 700) == "200,180,120",
                        "world v9 feather: Frontiers' west sea band fades to the fill outside over 96 px, t = d / 96, x 96 on unchanged (" +
                        fePx(feOut, 0, 700) + " " + fePx(feOut, 24, 700) + " " + fePx(feOut, 48, 700) + " " + fePx(feOut, 90, 700) + ")");
                    // 2: the south band is off: no Frontiers pixel south of the west band changes
                    // (the gate removed too, so the row can't pass by the sea gate alone)
                    {
                        bool feSouth = true;
                        for (int qy = 984; qy < 1080; qy++) for (int qx = 96; qx < 1920; qx += 7)
                            if (fePx(feOut, qx, qy) != "200,180,120" || fePx(feMut, qx, qy) != "200,180,120") feSouth = false;
                        Check(feSouth && fePx(feOut, 900, 1079) == "200,180,120" && fePx(feOut, 900, 1031) == "200,180,120",
                            "world v10 feather: Frontiers' south band is never recoloured (FeatherKrf river recolor off) (" +
                            fePx(feOut, 900, 1079) + " " + fePx(feOut, 900, 1031) + ")");
                    }
                    // 2a: one odd ocean pixel (KRO teal) on the art row just below Frontiers,
                    // under map column 900, no longer runs up the band as a streak: its column takes the
                    // tent mean along the row (weight 29 of 841, about 160,150,99), not the pixel itself
                    {
                        var feOdd = (byte[])feFill.Clone();
                        double fsx = WorldCache.ArtSx, fsy = WorldCache.ArtSy, fs = WorldRecipe.LS("krf");
                        double flx = WorldRecipe.LX("krf") - WorldRecipe.X0, fly = WorldRecipe.LY("krf") - WorldRecipe.Y0;
                        int fax = (int)Math.Floor((flx + 900.5 * fs) / fsx), fay = (int)Math.Ceiling((fly + 1080 * fs) / fsy), fq = (fay * aw + fax) * 4;
                        feOdd[fq] = 166; feOdd[fq + 1] = 162; feOdd[fq + 2] = 60;
                        byte[] feSm = WorldCache.FeatherKrf(feMap, feOdd, feOdd, true);
                        int fo = (1079 * 1920 + 900) * 4;
                        Check(feSm[fo] == 200 && feSm[fo + 1] == 180 && feSm[fo + 2] == 120 && fePx(feSm, 600, 1079) == "200,180,120",
                            "world v10 feather: an odd pixel just outside the south edge changes nothing in Frontiers (" + fePx(feSm, 900, 1079) + " " + fePx(feSm, 600, 1079) + ")");
                    }
                    // 2b: every non-sea pixel (the island and its 2 px rim) is byte-identical, all else in band changes
                    bool feSame = true;
                    for (int qy = 598; qy < 642 && feSame; qy++) for (int qx = 8; qx < 42; qx++)
                        if (qx >= 10 && qx < 40 && qy >= 600 && qy < 640 && fePx(feOut, qx, qy) != "40,140,60") feSame = false;
                    Check(feSame, "world v9 feather: no island pixel changes with the 96 px band");
                    // 2b2: a 3x3 land speck (map x 20..22, y 500..502) is closed over by SeaMask (deep 255) but fails
                    // the raw HSV test: it stays; dropping the raw half (checkRaw = false) recolours it
                    byte[] feNoRaw = WorldCache.FeatherKrf(feMap, feFill, feFill, true, false);
                    bool feSpeckKept = true, feSpeckMut = false;
                    for (int qy = 500; qy < 503; qy++) for (int qx = 20; qx < 23; qx++)
                    { if (fePx(feOut, qx, qy) != "40,140,60") feSpeckKept = false; if (fePx(feNoRaw, qx, qy) != "40,140,60") feSpeckMut = true; }
                    Check(feSpeckKept && feSpeckMut, "world v9 feather: a closed-over 3x3 land speck stays (raw HSV gate), and changes without it (" + feSpeckKept + " " + feSpeckMut + ")");
                    // 2c: OutsideSea takes the ocean of either game (KRF 122,192,200 and KRO teal BGR 166,162,60 =
                    // cv HSV 91,163,166) and refuses sand (BGR 84,149,189 = HSV 19,142,189), desert and waste
                    Check(WorldCache.OutsideOcean(166, 162, 60) && WorldCache.OutsideOcean(200, 192, 122) && !WorldCache.OutsideOcean(84, 149, 189) &&
                          !WorldCache.OutsideOcean(40, 140, 60) && !WorldCache.OutsideOcean(27, 29, 34),
                        "world v9 feather: OutsideSea accepts KRF and KRO ocean, refuses sand, land and the strip colour");
                    // 3: nothing over KR1: west rows whose outside art pixel is within the rim of KR1
                    // (map y 422 = world 1082.5, art row 652) stay; map y 424 (art row 654) changes
                    Check(fePx(feOut, 0, 100) == "200,180,120" && fePx(feOut, 24, 422) == "200,180,120" && fePx(feOut, 24, 424) == "170,158,105",
                        "world v9 feather: the west band over KR1 is untouched (" + fePx(feOut, 0, 100) + " " + fePx(feOut, 24, 422) + " " + fePx(feOut, 24, 424) + ")");
                    // 4: an island pixel in the band stays byte-equal, and so do the 2 px next to it
                    // (y 641, x 8); y 642 and x 7 are open sea again and change
                    Check(fePx(feOut, 25, 620) == "40,140,60" && fePx(feOut, 25, 641) == "200,180,120" && fePx(feOut, 8, 620) == "200,180,120" &&
                          fePx(feOut, 25, 642) != "200,180,120" && fePx(feOut, 7, 620) != "200,180,120",
                        "world v9 feather: an island in the band and its 2 px rim are untouched (" + fePx(feOut, 25, 620) + " " + fePx(feOut, 25, 641) + " " + fePx(feOut, 25, 642) + ")");
                    // mutant: the sea gate removed blends the island pixel
                    Check(fePx(feMut, 25, 620) != "40,140,60" && fePx(feMut, 0, 100) == "200,180,120",
                        "world v9 feather (mutant): without the sea gate the island pixel changes (" + fePx(feMut, 25, 620) + ")");
                    // composed: the island's art pixel (905, 770) is the land colour exactly, art (891, 820)
                    // at the west edge is near the fill, art (960, 820) past the 96 px band is Frontiers' sea
                    var feMaps = new Dictionary<string, byte[]>(solid);
                    feMaps["krf"] = feMap;
                    byte[] feWorld = WorldCache.ComposeWorld(feFill, feMaps);
                    Func<int, int, int> feB = (qx, qy) => feWorld[(qy * aw + qx) * 4];
                    Check(feB(905, 770) == 40 && feWorld[(770 * aw + 905) * 4 + 1] == 140 && feB(891, 820) < 170 && feB(960, 820) == 200 && feWorld[(820 * aw + 960) * 4 + 1] == 180,
                        "world v9 feather: composed, the island stays, the edge fades, past the band is Frontiers' sea (" + feB(905, 770) + " " + feB(891, 820) + " " + feB(960, 820) + ")");
                }
            }

            SeamTests();
            CloudTests(tmp);
            CloudShipTests(tmp);

            // the folder rules: an unexpected entry stops the clear
            string root = Path.Combine(tmp, "world-rules");
            Directory.CreateDirectory(Path.Combine(root, "build.tmp"));
            File.WriteAllText(Path.Combine(root, "build.tmp", "notes.txt"), "x");
            Check(WorldCache.Ensure(root, FakeWorldSources(tmp, "rules", 0), null) == "failed: unexpected file in cache" &&
                  File.Exists(Path.Combine(root, "build.tmp", "notes.txt")), "world write: an unknown file in build.tmp stops the build and stays");
            // M3 (0.0.2): One Kingdom needs KR1 plus Frontiers or Origins; Frontiers + Origins alone and
            // KR1 alone build nothing (the KR1+1 builds are in WorldBuildTests, --world)
            var two = FakeWorldSources(tmp, "two", 0); two.Remove("kr1");
            Check(WorldCache.Ensure(Path.Combine(tmp, "world-two"), two, null) == "not all games" && !Directory.Exists(Path.Combine(tmp, "world-two")),
                "world: Frontiers + Origins without KR1 build nothing (plain sea)");
            string noKey = "x";
            Check(WorldCache.Ensure(Path.Combine(tmp, "world-two"), two, null, out noKey) == "not all games" && noKey == null, "world: no verified key without KR1");
            var kr1Only = FakeWorldSources(tmp, "one", 0); kr1Only.Remove("krf"); kr1Only.Remove("kro");
            Check(WorldCache.Ensure(Path.Combine(tmp, "world-one"), kr1Only, null, out noKey) == "not all games" && noKey == null && !Directory.Exists(Path.Combine(tmp, "world-one")),
                "world: KR1 alone builds nothing");
            Check(WorldCache.AbsentKey == new string('0', 64), "world: the absent game's key is 64 zeros");

            // the tiles as written decode back to their pixels (the check reads these)
            Check(WorldPng.DecodeStored(png, tw, th).SequenceEqual(px), "world png: DecodeStored gives back the encoded pixels");
            var badf = (byte[])png.Clone(); badf[8 + 25 + 8 + 2 + 5] = 1;   // first row's filter byte
            Check(WorldPng.DecodeStored(badf, tw, th) == null, "world png: DecodeStored refuses a row filter other than 0");

            // the crop bound cannot wrap
            Func<int, int, int, int, string> crop = (x, y, w, h) => { try { WorldCache.Crop(new byte[2048 * 2048 * 4], x, y, w, h); return null; } catch (WorldFail f) { return f.Reason; } };
            Check(crop(int.MaxValue - 10, 0, 100, 100) == "art read" && crop(0, int.MaxValue - 10, 100, 100) == "art read" && crop(1948, 1948, 100, 100) == null && crop(1949, 0, 100, 100) == "art read",
                "world art: Crop refuses a box whose x + w would wrap (S646b-3)");

            // launcher_background.py's two OpenCV steps
            var src3 = new byte[3 * 3 * 3];
            for (int y = 0; y < 3; y++) for (int x = 0; x < 3; x++) for (int c = 0; c < 3; c++) src3[(y * 3 + x) * 3 + c] = (byte)(90 * x);
            byte[] area = WCv.ResizeAreaU8(src3, 3, 3, 2, 2);
            Check(area[0] == 30 && area[3] == 150 && area[6] == 30 && area[9] == 150, "world bg: INTER_AREA 3 -> 2 weights 2/3 + 1/3 (0, 90, 180 -> 30, 150)");
            var src2 = new byte[] { 10, 0, 0, 0, 21, 0, 0, 0, 40, 0, 0, 0 };   // 3 x 1, 4 channels
            byte[] wid = WCv.WarpAffineU8(src2, 3, 1, 4, 1f, 0f, 0f, 3, 1), whalf = WCv.WarpAffineU8(src2, 3, 1, 4, 1f, 0.5f, 0f, 3, 1);
            Check(wid.SequenceEqual(src2) && whalf[4] == 16 && whalf[8] == 31 && whalf[0] == 10, "world bg: warpAffine identity, and half a pixel = (a + b + 1) >> 1, replicate border");
            {
                int W = WorldRecipe.W, H = WorldRecipe.H;
                var world = new byte[W * H * 3];
                for (int y = 0; y < H; y++)
                    for (int x = 0; x < W; x++)
                    {
                        // right of Origins' rectangle (canvas x 2059.78 on) from y 2300 down: another
                        // colour, so moving the band up there would show
                        byte[] col = WorldCache.Inside("kr1", x, y) || WorldCache.Inside("krf", x, y) ? new byte[] { 10, 20, 30 }
                            : (WorldCache.Inside("kro", x, y) ? new byte[] { 200, 100, 50 }
                            : (x + .5 >= WorldRecipe.LX("kro") - WorldRecipe.X0 + WorldRecipe.LS("kro") * 1920 && y >= 2300 ? new byte[] { 0, 0, 255 } : new byte[] { 255, 0, 0 }));
                        Buffer.BlockCopy(col, 0, world, (y * W + x) * 3, 3);
                    }
                byte[] bgo = WorldRecipe.LauncherBackground(world, new bool[W * H]);
                Func<int, int, string> at = (x, y) => bgo[(y * 2560 + x) * 3] + "," + bgo[(y * 2560 + x) * 3 + 1] + "," + bgo[(y * 2560 + x) * 3 + 2];
                // v9 window: background (x, y) is canvas ((x + .5) x 3396 / 2560, 300 + (y + .5) x 1910 / 1440).
                // (600, 50) = canvas (796.6, 406.6) KR1; (2093, 884) = (2777, 1513) and (1500, 1000) =
                // (1990.5, 1667, in the band's rows) Frontiers; (0, 1439) = (0.7, 2209.3) Origins (within 1 of 200,100,50, Trunc ULP);
                // (300, 1100) = (398.6, 1759.6) is sea in the world (west of the bay, the KR1 fill
                // land in v9), Origins once its band moved up 576; (1300, 1200) = (1725.1, 1892.3) is
                // under Frontiers' bottom edge and left of Origins' right edge, Origins too
                Func<int, int, bool> kro = (x, y) => Math.Abs(bgo[(y * 2560 + x) * 3] - 200) <= 1 && Math.Abs(bgo[(y * 2560 + x) * 3 + 1] - 100) <= 1 && Math.Abs(bgo[(y * 2560 + x) * 3 + 2] - 50) <= 1;
                Check(bgo.Length == 2560 * 1440 * 3 && at(600, 50) == "10,20,30" && at(2093, 884) == "10,20,30" && at(1500, 1000) == "10,20,30" && kro(0, 1439) &&
                      kro(300, 1100) && kro(1300, 1200),
                    "world bg: KR1 and Frontiers untouched, Origins' band moved up over the sea (" + at(600, 50) + " " + at(2093, 884) + " " + at(1500, 1000) + " " +
                    at(300, 1100) + " " + at(1300, 1200) + " " + at(0, 1439) + ")");
                // Background (1619, 1303) is canvas (2147.7, 2028.3), right of
                // Origins' rectangle (canvas x 1920), 288 rows into the moved band (full strength
                // there). The world is 255,0,0 at that row and 0,0,255 at its band source row
                // (2604.3); the river-delta mask (x + .5 >= kx + kw) keeps the unmoved colour,
                // without it the pixel turns blue
                Check(at(1619, 1303) == "255,0,0",
                    "world bg: right of Origins' rectangle the band is not moved up (river-delta column mask) (" + at(1619, 1303) + ")");
            }

            // oversized pages fail before the decoder (a GDI+ call would fail otherwise)
            {
                var big = FakeWorldSources(tmp, "big", 0);
                string pg = Path.Combine(big["krf"].ArtDir, "screen_map-1.png");
                byte[] head = File.ReadAllBytes(pg).Take(33).ToArray();
                head[16 + 2] = 0x08; head[16 + 3] = 0x01;   // IHDR width 2049
                File.WriteAllBytes(pg, head);
                Check(WorldCache.Ensure(Path.Combine(tmp, "world-big1"), big, null) == "failed: art read", "world art: an IHDR of 2049 x 2048 is refused before decoding");
                var huge = new byte[16 * 1024 * 1024 + 1];
                Buffer.BlockCopy(new byte[] { 137, 80, 78, 71, 13, 10, 26, 10 }, 0, huge, 0, 8);
                File.WriteAllBytes(pg, huge);
                Check(WorldCache.Ensure(Path.Combine(tmp, "world-big2"), big, null) == "failed: art read", "world art: a page over 16 MiB is refused unread");
            }

            // a junction planted at the root, current, build.tmp or old: refused, and the
            // canary in its target is untouched
            var lsrc = FakeWorldSources(tmp, "links", 0);
            foreach (string at in new[] { "", "current", "build.tmp", "old" })
            {
                string lr = Path.Combine(tmp, "world-link-" + (at == "" ? "root" : at.Replace(".", "")));
                string target = lr + "-target";
                Directory.CreateDirectory(target);
                File.WriteAllText(Path.Combine(target, "world.json"), "canary");
                File.WriteAllText(Path.Combine(target, "fill_c0_r0.png"), "canary");
                string link = at == "" ? lr : Path.Combine(lr, at);
                if (at != "") Directory.CreateDirectory(lr);
                var pi = new System.Diagnostics.ProcessStartInfo("cmd.exe", "/c mklink /J \"" + link + "\" \"" + target + "\"") { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true };
                using (var p = System.Diagnostics.Process.Start(pi)) { p.StandardOutput.ReadToEnd(); p.WaitForExit(); }
                bool made = Directory.Exists(link) && (File.GetAttributes(link) & FileAttributes.ReparsePoint) != 0;
                string res = WorldCache.Ensure(lr, lsrc, null);
                Check(made && res == "failed: link in cache path" && File.ReadAllText(Path.Combine(target, "world.json")) == "canary" &&
                      File.ReadAllText(Path.Combine(target, "fill_c0_r0.png")) == "canary" && Directory.GetFileSystemEntries(target).Length == 2,
                    "world write: a junction at " + (at == "" ? "the root" : at) + " is refused, its target untouched (" + res + ")");
            }

            // a second builder on the same root is turned away at once
            {
                string br = Path.Combine(tmp, "world-busy");
                var sw = System.Diagnostics.Stopwatch.StartNew();
                string res;
                using (HoldLock(br)) res = WorldCache.Ensure(br, lsrc, null);
                Check(res == "failed: busy" && sw.ElapsedMilliseconds < 5000 && !Directory.Exists(Path.Combine(br, "current")) && !Directory.Exists(Path.Combine(br, "build.tmp")),
                    "world write: a second launcher on the same cache is busy, writes nothing (" + res + ")");
            }
            WorldWithdrawCurrentRows(tmp);
            WorldClearLockReadRows(tmp, lsrc);
            WorldHomeTests(tmp);
            WorldHomeMapTests(tmp);
            WorldSpeedRows();
        }

        // Another launcher's builder lock, as TakeLock holds it (build.lock, no sharing)
        static FileStream HoldLock(string root)
        {
            Directory.CreateDirectory(root);
            return new FileStream(Path.Combine(root, WorldCache.LockFile), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
        }

        // Fewer than all three games: Ensure removes world\current (its cache
        // names only, through ClearDir's handles, under the builder lock) and nothing else.
        static void WorldWithdrawCurrentRows(string tmp)
        {
            // M3 (0.0.2): KR1 with one other game builds now, so the withdraw set is Frontiers + Origins
            var two = FakeWorldSources(tmp, "wdc", 0); two.Remove("kr1");
            Func<string, string> cur = r => Path.Combine(r, "current");
            Action<string> fill = r =>
            {
                Directory.CreateDirectory(cur(r));
                foreach (var n in new[] { "world.json", "fill_c0_r0.png", WorldCache.LodFile, WorldCache.BgFile }) File.WriteAllText(Path.Combine(cur(r), n), "x");
            };
            {
                string r = Path.Combine(tmp, "wdc-a");
                fill(r);
                Directory.CreateDirectory(Path.Combine(r, "old"));
                File.WriteAllText(Path.Combine(r, "old", "world.json"), "old");
                File.WriteAllText(Path.Combine(r, "keep.txt"), "keep");
                string res = WorldCache.Ensure(r, two, null);
                Check(res == "not all games" && !Directory.Exists(cur(r)) && File.ReadAllText(Path.Combine(r, "old", "world.json")) == "old" &&
                      File.ReadAllText(Path.Combine(r, "keep.txt")) == "keep" && Directory.Exists(two["krf"].ArtDir),
                    "world withdraw: fewer than three games removes world\\current and nothing else (" + res + ")");
            }
            {
                string r = Path.Combine(tmp, "wdc-none");
                Directory.CreateDirectory(r);
                Check(WorldCache.Ensure(r, two, null) == "not all games" && Directory.GetFileSystemEntries(r).Length == 0,
                    "world withdraw: no world\\current: nothing to remove, no lock file made");
            }
            {
                string r = Path.Combine(tmp, "wdc-busy"), res;
                fill(r);
                using (HoldLock(r)) res = WorldCache.Ensure(r, two, null);
                Check(res == "not all games" && File.Exists(Path.Combine(cur(r), "world.json")) && File.Exists(Path.Combine(cur(r), "fill_c0_r0.png")),
                    "world withdraw: while another launcher holds the cache, world\\current stays");
            }
            {
                string r = Path.Combine(tmp, "wdc-j"), target = Path.Combine(tmp, "wdc-j-target");
                Directory.CreateDirectory(r); Directory.CreateDirectory(target);
                File.WriteAllText(Path.Combine(target, "world.json"), "canary");
                bool made = Junction(cur(r), target);
                string res = WorldCache.Ensure(r, two, null);
                Check(made && res == "not all games" && File.ReadAllText(Path.Combine(target, "world.json")) == "canary" && Directory.Exists(cur(r)),
                    "world withdraw: a junction at world\\current is refused, its target untouched");
            }
            {
                string r = Path.Combine(tmp, "wdc-x");
                fill(r);
                File.WriteAllText(Path.Combine(cur(r), "notes.txt"), "mine");
                WorldCache.Ensure(r, two, null);
                Check(File.ReadAllText(Path.Combine(cur(r), "notes.txt")) == "mine" && File.Exists(Path.Combine(cur(r), "world.json")) && File.Exists(Path.Combine(cur(r), WorldCache.BgFile)),
                    "world withdraw: an unknown file in world\\current stops the removal before any delete");
            }
            // the source: one lock (no session-local mutex left), the removal only through ClearDir,
            // and Launcher.cs (not in the test compile) withdraws Home's copy on "not all games"
            {
                string srcDir = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "..", "..", "src"));
                Func<string, string> read = n => File.ReadAllText(Path.Combine(srcDir, n)).Replace("\r\n", "\n");
                string wc = read("WorldCache.cs"), wh = read("WorldHome.cs"), la = read("Launcher.cs");
                int w0 = wc.IndexOf("static void WithdrawCurrent(string root)", StringComparison.Ordinal), w1 = w0 < 0 ? -1 : wc.IndexOf("\n        }\n", w0, StringComparison.Ordinal);
                string body = w0 < 0 || w1 < 0 ? "" : wc.Substring(w0, w1 - w0);
                Check(!wc.Contains(@"Local\") && !wh.Contains(@"Local\") && !wc.Contains("Mutex") && !wh.Contains("Mutex") &&
                      wh.Contains("IDisposable held = WorldCache.TakeLock(worldRoot);"),
                    "world source: no Local\\ mutex in WorldCache.cs or WorldHome.cs; Home takes WorldCache.TakeLock");
                Check(body.Contains("TakeLock(root)") && body.Contains("ClearDir(current)") && !body.Contains("Directory.Delete") && !body.Contains("File.Delete"),
                    "world source: WithdrawCurrent removes world\\current only through ClearDir, under TakeLock");
                Check(la.Contains("else if (state == \"not all games\" || !allThree)\n                {\n                    string whyGone;\n                    WorldHome.Withdraw(WorldCache.DefaultRoot, AppInfo.ArtDir, out whyGone);"),
                    "world source: Launcher.cs withdraws Home's copy when Ensure says \"not all games\" or the set is 2 of 3");
                // M3: Home's background is published only from an all-three build (a 2-of-3 build serves the game's tiles only)
                Check(la.Contains("bool allThree = sources.Count == WorldRecipe.Games.Length;") &&
                      la.Contains("if ((state == \"ok\" || state == \"built\") && allThree)\n                {\n                    try { bgKey = WorldHome.PublishRetry("),
                    "world source: Launcher.cs publishes Home's background only with all three games");
            }
        }

        // ---------- the clear by handle, the lock file, bounded reads ----------
        [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.I1)]   // BOOLEAN, one byte
        static extern bool CreateSymbolicLinkW(string link, string target, int flags);
        [DllImport("kernel32", SetLastError = true)]
        static extern bool DeviceIoControl(Microsoft.Win32.SafeHandles.SafeFileHandle h, uint code, IntPtr inBuf, int inSize, IntPtr outBuf, int outSize, out int got, IntPtr overlapped);

        // A file symlink (developer mode or an admin); false when this PC doesn't allow one.
        static bool FileSymlink(string link, string target)
        {
            if (!CreateSymbolicLinkW(link, target, 2)) return false;
            try { return (File.GetAttributes(link) & FileAttributes.ReparsePoint) != 0; }
            catch (IOException) { return false; }
        }

        // A sparse file of the given size (no disk space used), all zero.
        static void SparseFile(string p, long size)
        {
            using (var fs = new FileStream(p, FileMode.Create, FileAccess.ReadWrite, FileShare.None))
            {
                int got;
                if (!DeviceIoControl(fs.SafeFileHandle, 0x000900C4, IntPtr.Zero, 0, IntPtr.Zero, 0, out got, IntPtr.Zero)) throw new IOException("FSCTL_SET_SPARSE failed");
                fs.SetLength(size);
            }
        }

        static long PrivateBytes()
        {
            GC.Collect(); GC.WaitForPendingFinalizers(); GC.Collect();
            using (var p = System.Diagnostics.Process.GetCurrentProcess()) return p.PrivateMemorySize64;
        }

        static long PeakBytes() { using (var p = System.Diagnostics.Process.GetCurrentProcess()) return p.PeakPagedMemorySize64; }

        static string ShaFile(string p) { return File.Exists(p) ? Sha(File.ReadAllBytes(p)) : "missing"; }

        // every file under current, build.tmp and old with its SHA-256
        static string CacheSnapshot(string root)
        {
            var sb = new StringBuilder();
            foreach (var d in new[] { "current", "build.tmp", "old" })
            {
                string dd = Path.Combine(root, d);
                if (!Directory.Exists(dd)) { sb.Append(d).Append(":none|"); continue; }
                foreach (var f in Directory.GetFiles(dd).OrderBy(x => x, StringComparer.Ordinal))
                    sb.Append(d).Append('/').Append(Path.GetFileName(f)).Append(':').Append(ShaFile(f)).Append('|');
            }
            return sb.ToString();
        }

        static string ClearRes(string dir)
        {
            try { WorldCache.ClearDir(dir); return null; }
            catch (WorldFail f) { return f.Reason; }
            catch (Exception ex) { return ex.GetType().Name; }
        }

        static void WorldClearLockReadRows(string tmp, Dictionary<string, WorldSource> src)
        {
            // Clear row A: right after the first delete the folder is renamed away and a junction
            // to a canary folder put in its place. The held folder can't be renamed; had it been,
            // the next name's handle would show its final path outside: refused. The canary stays.
            {
                string d = Path.Combine(tmp, "cd-a"), away = d + "-away", can = d + "-canary";
                Directory.CreateDirectory(d); Directory.CreateDirectory(can);
                File.WriteAllText(Path.Combine(d, "fill_c0_r0.png"), "t");
                File.WriteAllText(Path.Combine(d, "world.json"), "w");
                File.WriteAllText(Path.Combine(can, "world.json"), "canary");
                string canSha = ShaFile(Path.Combine(can, "world.json"));
                string moved = null;
                WorldCache.ClearDirBetween = () =>
                {
                    try { Directory.Move(d, away); moved = "moved"; }
                    catch (IOException) { moved = "refused"; }
                    catch (UnauthorizedAccessException) { moved = "refused"; }
                    if (moved == "moved") moved = Junction(d, can) ? "swapped" : "moved";
                };
                string res;
                try { res = ClearRes(d); }
                finally { WorldCache.ClearDirBetween = null; }
                Check(ShaFile(Path.Combine(can, "world.json")) == canSha && (moved == "refused" ? res == null && !Directory.Exists(d) : res == "link in cache path"),
                    "world clear: a folder swapped for a junction mid-clear is blocked or refused, the canary untouched (" + moved + ", " + res + ")");
                Check(moved == "refused", "world clear: the folder being cleared can't be renamed meanwhile (" + moved + ")");
            }

            // Clear row B: a file symlink at a cache name. Listed: refused before any delete.
            // Planted after the listing (at a canary, and dangling): refused by its own handle.
            {
                string probe = Path.Combine(tmp, "cd-b-probe.txt");
                File.WriteAllText(probe + ".t", "x");
                if (!FileSymlink(probe, probe + ".t"))
                    Console.WriteLine("  skipped: world clear symlink rows (this PC does not allow file symlinks: developer mode is off)");
                else
                {
                    string canary = Path.Combine(tmp, "cd-b-canary.txt");
                    File.WriteAllText(canary, "canary");
                    string d0 = Path.Combine(tmp, "cd-b0");
                    Directory.CreateDirectory(d0);
                    bool m0 = FileSymlink(Path.Combine(d0, "world.json"), canary);
                    Check(m0 && ClearRes(d0) == "unexpected file in cache" && File.ReadAllText(canary) == "canary",
                        "world clear: a listed file symlink at world.json is refused, its target untouched");
                    foreach (bool dangling in new[] { false, true })
                    {
                        string d = Path.Combine(tmp, dangling ? "cd-b2" : "cd-b1");
                        Directory.CreateDirectory(d);
                        File.WriteAllText(Path.Combine(d, "fill_c0_r0.png"), "t");
                        File.WriteAllText(Path.Combine(d, "world.json"), "w");
                        bool made = false;
                        WorldCache.ClearDirBetween = () =>
                        {
                            File.Delete(Path.Combine(d, "world.json"));
                            made = FileSymlink(Path.Combine(d, "world.json"), dangling ? Path.Combine(tmp, "cd-b-none.txt") : canary);
                        };
                        string res;
                        try { res = ClearRes(d); }
                        finally { WorldCache.ClearDirBetween = null; }
                        Check(made && res == "link in cache path" && File.ReadAllText(canary) == "canary",
                            "world clear: a " + (dangling ? "dangling " : "") + "file symlink planted after the listing is refused by its handle, the target untouched (" + res + ")");
                    }
                }
            }

            // Clear row B (no symlink right needed): a junction planted at world.json after the
            // listing, at a canary folder and dangling: refused by its own handle, the canary kept
            {
                string can = Path.Combine(tmp, "cd-j-canary");
                Directory.CreateDirectory(can);
                File.WriteAllText(Path.Combine(can, "world.json"), "canary");
                foreach (bool dangling in new[] { false, true })
                {
                    string d = Path.Combine(tmp, dangling ? "cd-j2" : "cd-j1");
                    Directory.CreateDirectory(d);
                    File.WriteAllText(Path.Combine(d, "fill_c0_r0.png"), "t");
                    File.WriteAllText(Path.Combine(d, "world.json"), "w");
                    bool made = false;
                    WorldCache.ClearDirBetween = () =>
                    {
                        File.Delete(Path.Combine(d, "world.json"));
                        made = Junction(Path.Combine(d, "world.json"), dangling ? Path.Combine(tmp, "cd-j-none") : can);
                    };
                    string res;
                    try { res = ClearRes(d); }
                    finally { WorldCache.ClearDirBetween = null; }
                    Check(made && res == "link in cache path" && File.ReadAllText(Path.Combine(can, "world.json")) == "canary" && Directory.GetFileSystemEntries(can).Length == 1,
                        "world clear: a " + (dangling ? "dangling " : "") + "junction planted at world.json after the listing is refused by its handle, the canary untouched (" + res + ")");
                }
            }

            // Clear row C: read-only cache files are still deleted
            {
                string d = Path.Combine(tmp, "cd-c");
                Directory.CreateDirectory(d);
                foreach (var n in new[] { "world.json", "fill_c1_r2.png", WorldCache.LodFile })
                {
                    File.WriteAllText(Path.Combine(d, n), n);
                    File.SetAttributes(Path.Combine(d, n), FileAttributes.ReadOnly);
                }
                File.SetAttributes(Path.Combine(d, WorldCache.LodFile), FileAttributes.ReadOnly | FileAttributes.Hidden);
                string res = ClearRes(d);
                Check(res == null && !Directory.Exists(d), "world clear: read-only (and read-only hidden) cache files are deleted (" + res + ")");
            }

            // Clear row D: a hard link at world.json to a file outside: only the link goes. A
            // read-only one is refused: its flag is the outside file's too, and stays.
            {
                string d = Path.Combine(tmp, "cd-d"), outside = Path.Combine(tmp, "cd-d-outside.txt");
                Directory.CreateDirectory(d);
                File.WriteAllText(outside, "outside");
                bool made = CreateHardLinkW(Path.Combine(d, "world.json"), outside, IntPtr.Zero);
                string res = ClearRes(d);
                Check(made && res == null && !Directory.Exists(d) && File.ReadAllText(outside) == "outside", "world clear: a hard link at world.json: only the link goes, the outside file keeps its content (" + res + ")");
                string d2 = Path.Combine(tmp, "cd-d2"), ro = Path.Combine(tmp, "cd-d2-outside.txt");
                Directory.CreateDirectory(d2);
                File.WriteAllText(ro, "outside");
                File.SetAttributes(ro, FileAttributes.ReadOnly);
                bool made2 = CreateHardLinkW(Path.Combine(d2, "world.json"), ro, IntPtr.Zero);
                string res2 = ClearRes(d2);
                Check(made2 && res2 == "link in cache path" && File.ReadAllText(ro) == "outside" && (File.GetAttributes(ro) & FileAttributes.ReadOnly) != 0,
                    "world clear: a read-only hard link at world.json is refused, the outside file's flag untouched (" + res2 + ")");
                File.SetAttributes(ro, FileAttributes.Normal);
            }

            // Lock row A: build.lock held elsewhere (FileShare.None): busy at once, nothing read or written
            {
                string r = Path.Combine(tmp, "world-lock-a");
                foreach (var d in new[] { "current", "build.tmp", "old" })
                {
                    Directory.CreateDirectory(Path.Combine(r, d));
                    File.WriteAllText(Path.Combine(r, d, "world.json"), d);
                }
                File.WriteAllText(Path.Combine(r, "build.tmp", "fill_c0_r0.png"), "t");
                string before = CacheSnapshot(r);
                string res;
                var sw = System.Diagnostics.Stopwatch.StartNew();
                using (new FileStream(Path.Combine(r, WorldCache.LockFile), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None))
                    res = WorldCache.Ensure(r, src, null);
                Check(res == "failed: busy" && CacheSnapshot(r) == before && sw.ElapsedMilliseconds < 5000,
                    "world lock: build.lock held by another opener: busy, current, build.tmp and old unchanged (" + res + ")");
            }
            // Lock row B: build.lock with a deny-write entry for this user: busy, no exception
            {
                string r = Path.Combine(tmp, "world-lock-b"), lp = Path.Combine(r, WorldCache.LockFile);
                Directory.CreateDirectory(r);
                File.WriteAllText(lp, "");
                var rule = new System.Security.AccessControl.FileSystemAccessRule(System.Security.Principal.WindowsIdentity.GetCurrent().User,
                    System.Security.AccessControl.FileSystemRights.WriteData | System.Security.AccessControl.FileSystemRights.AppendData, System.Security.AccessControl.AccessControlType.Deny);
                var acl = File.GetAccessControl(lp);
                acl.AddAccessRule(rule);
                File.SetAccessControl(lp, acl);
                string res;
                try { res = WorldCache.Ensure(r, src, null); }
                catch (Exception ex) { res = "threw " + ex.GetType().Name; }
                acl = File.GetAccessControl(lp);
                acl.RemoveAccessRule(rule);
                File.SetAccessControl(lp, acl);
                Check(res == "failed: busy" && !Directory.Exists(Path.Combine(r, "current")), "world lock: a build.lock this user can't write: busy, no exception (" + res + ")");
            }
            // Lock row C: build.lock is a junction or a file symlink: refused, the target untouched
            {
                string r = Path.Combine(tmp, "world-lock-c"), t = r + "-target";
                Directory.CreateDirectory(r); Directory.CreateDirectory(t);
                bool made = Junction(Path.Combine(r, WorldCache.LockFile), t);
                string res = WorldCache.Ensure(r, src, null);
                Check(made && res == "failed: link in cache path" && Directory.GetFileSystemEntries(t).Length == 0, "world lock: a junction at build.lock is refused (" + res + ")");
                string r2 = Path.Combine(tmp, "world-lock-c2"), tf = r2 + "-target.txt";
                Directory.CreateDirectory(r2);
                File.WriteAllText(tf, "canary");
                if (!FileSymlink(Path.Combine(r2, WorldCache.LockFile), tf))
                    Console.WriteLine("  skipped: world lock symlink row (this PC does not allow file symlinks: developer mode is off)");
                else
                {
                    string res2 = WorldCache.Ensure(r2, src, null);
                    Check(res2 == "failed: link in cache path" && File.ReadAllText(tf) == "canary", "world lock: a file symlink at build.lock is refused, its target untouched (" + res2 + ")");
                }
            }
            // Lock row D: one holder at a time; once released (or left by a killed launcher) the file opens again
            {
                string r = Path.Combine(tmp, "world-lock-d");
                IDisposable l1 = WorldCache.TakeLock(r), l2 = WorldCache.TakeLock(r);
                if (l1 != null) l1.Dispose();
                if (l2 != null) l2.Dispose();
                IDisposable l3 = WorldCache.TakeLock(r);
                if (l3 != null) l3.Dispose();
                Check(l1 != null && l2 == null && l3 != null && File.Exists(Path.Combine(r, WorldCache.LockFile)), "world lock: a second holder is turned away, the left lock file opens again after release");
            }

            // Read row B: world.json of 1 GiB (sparse): "json size", nothing that size allocated
            {
                string cur = Path.Combine(tmp, "rd-b", "current");
                Directory.CreateDirectory(cur);
                SparseFile(Path.Combine(cur, "world.json"), 1L << 30);
                long m0 = PrivateBytes(), p0 = PeakBytes();
                string why = WorldCache.CheckCurrent(cur, new string('0', 64));
                long grew = PrivateBytes() - m0, peak = PeakBytes() - p0;
                Check(why == "json size" && grew < 64L << 20 && peak < 64L << 20,
                    "world read: a 1 GiB world.json is refused on its handle's size, unread (" + why + ", +" + (grew >> 20) + " MiB, peak +" + (peak >> 20) + " MiB)");
            }
            // Read row C: a writer during the read is refused; a file that grows is never returned
            {
                string f = Path.Combine(tmp, "rd-c.bin");
                File.WriteAllBytes(f, new byte[1000]);
                string writer = null, res;
                byte[] got = null;
                WorldCache.TestDuringRead = p =>
                {
                    try { using (var w = new FileStream(p, FileMode.Append, FileAccess.Write, FileShare.ReadWrite)) w.Write(new byte[] { 1 }, 0, 1); writer = "wrote"; }
                    catch (IOException) { writer = "refused"; }
                };
                try { got = WorldCache.ReadExact(f, 1000, "tile size"); res = "read"; }
                catch (WorldFail wf) { res = wf.Reason; }
                finally { WorldCache.TestDuringRead = null; }
                Check(writer == "refused" && res == "read" && got != null && got.Length == 1000, "world read: an appender during the read is refused (one FileShare.Read handle) (" + writer + ", " + res + ")");
                Check(writer == "refused" || res == "tile size", "world read: a file that grew during the read is not returned (" + writer + ", " + res + ")");
                Func<Func<byte[]>, string> rr = fn => { try { return fn().Length.ToString(); } catch (WorldFail wf) { return wf.Reason; } };
                Check(rr(() => WorldCache.ReadExact(f, 999, "tile size")) == "tile size" && rr(() => WorldCache.ReadExact(f, 1001, "tile size")) == "tile size" &&
                      rr(() => WorldCache.ReadCapped(f, 999, "json size")) == "json size" && rr(() => WorldCache.ReadCapped(f, 1000, "json size")) == "1000",
                    "world read: exact and capped sizes are checked on the handle");
            }

            // the source: no whole-file read anywhere in WorldCache.cs, and the clear works only by handle
            {
                string srcDir = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "..", "..", "src"));
                string wc = File.ReadAllText(Path.Combine(srcDir, "WorldCache.cs")).Replace("\r\n", "\n");
                int c0 = wc.IndexOf("static void ClearDir(string dir, bool dryRun)", StringComparison.Ordinal), c1 = wc.IndexOf("static bool PlainDir(", StringComparison.Ordinal);
                string clear = c0 < 0 || c1 < c0 ? "" : wc.Substring(c0, c1 - c0);
                Check(!wc.Contains("File.ReadAllBytes") && clear.Contains("DeleteByHandle(finalDir, name)") && clear.Contains("SetDisposition(") &&
                      !clear.Contains("File.Delete") && !clear.Contains("File.SetAttributes") && !clear.Contains("File.GetAttributes"),
                    "world source: no File.ReadAllBytes in WorldCache.cs; ClearDir deletes and clears flags only by handle");
            }
        }

        // ---------- the faster builder gives the same values, bit for bit ----------
        // Each faster function against the code it replaced (kept here as Ref*, verbatim), on
        // seeded random data, every value compared by its bits.
        static bool SameBits(float[] a, float[] b)
        {
            if (a.Length != b.Length) return false;
            for (int i = 0; i < a.Length; i++)
                if (BitConverter.ToInt32(BitConverter.GetBytes(a[i]), 0) != BitConverter.ToInt32(BitConverter.GetBytes(b[i]), 0)) return false;
            return true;
        }

        static int RefReflect101(int i, int n)
        {
            if (n == 1) return 0;
            while (i < 0 || i >= n) { if (i < 0) i = -i; if (i >= n) i = 2 * n - 2 - i; }
            return i;
        }

        static Plane RefGaussian(Plane src, double sigma, int x0, int y0, int x1, int y1)
        {
            float[] k = WCv.GaussKernel(sigma);
            int r = k.Length / 2, W = src.W, H = src.H;
            x0 = Math.Max(0, x0); y0 = Math.Max(0, y0); x1 = Math.Min(W, x1); y1 = Math.Min(H, y1);
            var dst = new Plane(W, H);
            if (x1 <= x0 || y1 <= y0) return dst;
            int ry0 = Math.Max(0, y0 - r), ry1 = Math.Min(H, y1 + r);
            int ow = x1 - x0;
            var tmp = new float[(ry1 - ry0) * ow];
            float[] s = src.D;
            for (int y = ry0; y < ry1; y++)
            {
                int row = y * W, trow = (y - ry0) * ow;
                for (int x = x0; x < x1; x++)
                {
                    float acc = 0;
                    int xs = x - r;
                    if (xs >= 0 && x + r < W)
                        for (int t = 0; t < k.Length; t++) acc += k[t] * s[row + xs + t];
                    else
                        for (int t = 0; t < k.Length; t++) acc += k[t] * s[row + RefReflect101(xs + t, W)];
                    tmp[trow + x - x0] = acc;
                }
            }
            for (int y = y0; y < y1; y++)
            {
                var accRow = new float[ow];
                for (int t = 0; t < k.Length; t++)
                {
                    int sy = RefReflect101(y - r + t, H);
                    int trow = (sy - ry0) * ow;
                    float kt = k[t];
                    for (int i = 0; i < ow; i++) accRow[i] += kt * tmp[trow + i];
                }
                Array.Copy(accRow, 0, dst.D, y * W + x0, ow);
            }
            return dst;
        }

        static byte[] RefMorph(byte[] src, int W, int H, int n, bool dilate)
        {
            int a = n / 2;
            var tmp = new byte[W * H];
            var dst = new byte[W * H];
            for (int y = 0; y < H; y++)
                for (int x = 0; x < W; x++)
                {
                    int lo = Math.Max(0, x - a), hi = Math.Min(W - 1, x - a + n - 1);
                    byte v = dilate ? (byte)0 : (byte)255;
                    for (int i = lo; i <= hi; i++) { byte p = src[y * W + i]; if (dilate ? p > v : p < v) v = p; }
                    tmp[y * W + x] = v;
                }
            for (int y = 0; y < H; y++)
            {
                int lo = Math.Max(0, y - a), hi = Math.Min(H - 1, y - a + n - 1);
                for (int x = 0; x < W; x++)
                {
                    byte v = dilate ? (byte)0 : (byte)255;
                    for (int j = lo; j <= hi; j++) { byte p = tmp[j * W + x]; if (dilate ? p > v : p < v) v = p; }
                    dst[y * W + x] = v;
                }
            }
            return dst;
        }

        static float[] RefResize(float[] src, int w, int h, int nch, double s, out int ow, out int oh)
        {
            ow = WCv.Round(w * s); oh = WCv.Round(h * s);
            var dst = new float[ow * oh * nch];
            double inv = 1.0 / s;
            for (int y = 0; y < oh; y++)
            {
                double fy = (y + 0.5) * inv - 0.5; int sy = (int)Math.Floor(fy); fy -= sy;
                if (sy < 0) { fy = 0; sy = 0; }
                if (sy >= h - 1) { fy = 0; sy = h - 1; }
                int sy1 = Math.Min(sy + 1, h - 1);
                for (int x = 0; x < ow; x++)
                {
                    double fx = (x + 0.5) * inv - 0.5; int sx = (int)Math.Floor(fx); fx -= sx;
                    if (sx < 0) { fx = 0; sx = 0; }
                    if (sx >= w - 1) { fx = 0; sx = w - 1; }
                    int sx1 = Math.Min(sx + 1, w - 1);
                    for (int c = 0; c < nch; c++)
                    {
                        double a = src[(sy * w + sx) * nch + c] * (1 - fx) + src[(sy * w + sx1) * nch + c] * fx;
                        double b = src[(sy1 * w + sx) * nch + c] * (1 - fx) + src[(sy1 * w + sx1) * nch + c] * fx;
                        dst[(y * ow + x) * nch + c] = (float)(a * (1 - fy) + b * fy);
                    }
                }
            }
            return dst;
        }


        static void WorldSpeedRows()
        {
            var rnd = new Random(682);
            // the blur: odd sizes, kernels wider than the image (reflection everywhere), windows
            bool gOk = true; string gWhy = "";
            foreach (var c in new[] { new[] { 157, 93, 0, 0, 157, 93 }, new[] { 40, 300, 3, 17, 33, 290 }, new[] { 1000, 37, 0, 0, 1000, 37 }, new[] { 61, 61, 20, 20, 21, 50 } })
                foreach (double sigma in new[] { 0.8, 2.2, 6, 20, 45 })
                {
                    var p = new Plane(c[0], c[1]);
                    for (int i = 0; i < p.D.Length; i++) p.D[i] = (float)(rnd.NextDouble() * 510 - 255);
                    bool same;
                    try { same = SameBits(WCv.Gaussian(p, sigma, c[2], c[3], c[4], c[5]).D, RefGaussian(p, sigma, c[2], c[3], c[4], c[5]).D); }
                    catch (Exception ex) { same = false; gWhy = ex.GetType().Name + ", "; }
                    if (!same) { gOk = false; gWhy += c[0] + "x" + c[1] + " sigma " + sigma; }
                }
            Check(gOk, "world speed: the blur gives the old blur's values bit for bit (sizes, windows, sigma 0.8 to 45)" + (gOk ? "" : " (differs: " + gWhy + ")"));

            // dilate / erode: borders, n wider than the image, n = 1
            bool mOk = true;
            foreach (var wh in new[] { new[] { 97, 53 }, new[] { 20, 9 }, new[] { 1, 40 }, new[] { 300, 2 } })
                foreach (int n in new[] { 1, 3, 5, 7, 9, 15, 31 })
                    foreach (bool dil in new[] { true, false })
                    {
                        var m = new byte[wh[0] * wh[1]];
                        for (int i = 0; i < m.Length; i++) m[i] = (byte)(rnd.Next(4) == 0 ? rnd.Next(256) : 0);
                        try { if (!WCv.Morph(m, wh[0], wh[1], n, dil).SequenceEqual(RefMorph(m, wh[0], wh[1], n, dil))) mOk = false; }
                        catch (Exception) { mOk = false; }
                    }
            Check(mOk, "world speed: dilate and erode give the old values (n 1 to 31, images narrower than n)");

            // resize (rows in parallel) and its 8-bit rounding
            bool rOk = true;
            foreach (double s in new[] { 1.0728, 3.1, 0.6 })
            {
                var f = new float[37 * 23 * 4];
                for (int i = 0; i < f.Length; i++) f[i] = (float)(rnd.NextDouble() * 255);
                int w1, h1, w2, h2;
                if (!SameBits(WCv.Resize(f, 37, 23, 4, s, out w1, out h1), RefResize(f, 37, 23, 4, s, out w2, out h2)) || w1 != w2 || h1 != h2) rOk = false;
            }
            Check(rOk, "world speed: resize gives the old values bit for bit");

            // the clearing under see-through map pixels, on the real
            // canvas size: maps with random see-through pixels, a fill with random alpha
            int W = WorldRecipe.W, H = WorldRecipe.H;
            var maps = new Dictionary<string, byte[]>();
            foreach (var g in WorldRecipe.Games)
            {
                var b = new byte[WorldRecipe.MapW * WorldRecipe.MapH * 4];
                rnd.NextBytes(b);
                for (int i = 3; i < b.Length; i += 4) b[i] = rnd.Next(3) == 0 ? (byte)rnd.Next(255) : (byte)255;
                maps[g] = b;
            }
            var fill = new byte[W * H * 4];
            rnd.NextBytes(fill);
            for (int i = 3; i < fill.Length; i += 64) fill[i] = 0;
            var refFill = (byte[])fill.Clone();
            int[] got = WorldCache.ClearUnderSeeThrough(fill, maps);
            var want = new int[3];
            for (int y = 0; y < H; y++)
                for (int x = 0; x < W; x++)
                {
                    int i = (y * W + x) * 4;
                    for (int k = 0; k < 3; k++)
                    {
                        string g = WorldRecipe.Games[k];
                        if (!WorldCache.Inside(g, x, y) || maps[g][WorldCache.SrcIndex(g, x, y) + 3] == 255) continue;
                        if (refFill[i + 3] != 0) want[k]++;
                        refFill[i] = 0; refFill[i + 1] = 0; refFill[i + 2] = 0; refFill[i + 3] = 0;
                    }
                }
            Check(got.SequenceEqual(want) && fill.SequenceEqual(refFill) && want[0] > 0 && want[1] > 0 && want[2] > 0,
                "world speed: the clearing under see-through map pixels gives the old fill and counts");

            // tiles cut and encoded in parallel: same list, same order, same bytes (v 3: art pixels)
            W = WorldCache.ArtW; H = WorldCache.ArtH;
            var canvas = new byte[W * H * 4];
            for (int i = 0; i < canvas.Length; i += 4) { int px = i / 4; int x = px % W, y = px / W; if ((x / 700 + y / 900) % 3 != 0) { canvas[i] = (byte)x; canvas[i + 1] = (byte)y; canvas[i + 2] = (byte)(x ^ y); canvas[i + 3] = (byte)(x + y); } }
            var tiles = WorldCache.Tiles(canvas);
            bool tOk = tiles.Count > 0;
            int last = -1;
            foreach (var t in tiles)
            {
                int ord = t.Key.R * WorldCache.Cols + t.Key.C;
                if (ord <= last) tOk = false;
                last = ord;
                var rgba = new byte[t.Key.W * t.Key.H * 4];
                for (int y = 0; y < t.Key.H; y++)
                    for (int x = 0; x < t.Key.W; x++)
                    {
                        int s = (((t.Key.R * WorldCache.Tile + y) * W) + t.Key.C * WorldCache.Tile + x) * 4, d = (y * t.Key.W + x) * 4;
                        rgba[d] = canvas[s + 2]; rgba[d + 1] = canvas[s + 1]; rgba[d + 2] = canvas[s]; rgba[d + 3] = canvas[s + 3];
                    }
                if (!WorldPng.Encode(rgba, t.Key.W, t.Key.H).SequenceEqual(t.Value)) tOk = false;
            }
            Check(tOk, "world speed: tiles made in parallel are listed in row order, bytes as the plain encoder's");

            // the sea texture's fill where the patch weights are under .02: blurred only in the box of
            // those pixels, with the full blur's values there (no world build has such pixels: this row
            // is its only check). Box A ends on a lone pixel right of and below the block; box B
            // touches the right and bottom image edges and starts on a lone pixel at the top left.
            bool lOk = true; string lWhy = "";
            foreach (var box in new[] { new[] { 30, 25, 97, 61, 120, 70 }, new[] { 140, 80, 157, 93, 3, 4 } })
            {
                int lw = 157, lh = 93;
                var ws = new Plane(lw, lh);
                var ac = new[] { new Plane(lw, lh), new Plane(lw, lh), new Plane(lw, lh) };
                for (int i = 0; i < ws.D.Length; i++)
                {
                    int x = i % lw, y = i / lw;
                    bool low = (x >= box[0] && x < box[2] && y >= box[1] && y < box[3] && (x + y) % 3 != 0) || (x == box[4] && y == box[5]);
                    ws.D[i] = low ? (float)(rnd.NextDouble() * .019 + 1e-4) : (float)(.02 + rnd.NextDouble() * 2);
                    for (int c = 0; c < 3; c++) ac[c].D[i] = (float)(rnd.NextDouble() * 255) * ws.D[i];
                }
                var tx = new[] { ac[0].Clone(), ac[1].Clone(), ac[2].Clone() };
                WorldRecipe.FillLow(tx, ac, ws);
                Plane wbR = RefGaussian(ws, 20, 0, 0, lw, lh);
                for (int c = 0; c < 3; c++)
                {
                    Plane abR = RefGaussian(ac[c], 20, 0, 0, lw, lh);
                    var lwant = new float[lw * lh];
                    for (int i = 0; i < lwant.Length; i++) lwant[i] = ws.D[i] < .02f ? abR.D[i] / wbR.D[i] : ac[c].D[i];
                    if (!SameBits(tx[c].D, lwant)) { lOk = false; lWhy += "box " + box[0] + "," + box[1] + " channel " + c + "; "; }
                }
            }
            Check(lOk, "world speed: the sea texture's fill under weight .02 is blurred in the box of its pixels with the full blur's values" + (lOk ? "" : " (differs: " + lWhy + ")"));
        }

        // Home's verified copy in the art cache.
        static void WorldHomeTests(string tmp)
        {
            var keys = new Dictionary<string, string> { { "kr1", new string('a', 64) }, { "krf", new string('b', 64) }, { "kro", new string('c', 64) }, { "fill", new string('7', 64) } };
            // v 4: an index lists all 16 tiles
            var tiles = new List<KeyValuePair<WorldTile, byte[]>>();
            for (int tr = 0; tr < 4; tr++)
                for (int tc = 0; tc < 4; tc++)
                    tiles.Add(new KeyValuePair<WorldTile, byte[]>(new WorldTile { C = tc, R = tr, W = 512, H = 512, Bytes = 1049236, Sha256 = new string('e', 64) }, null));
            var lodt = new WorldTile { W = 256, H = 256, Bytes = WorldPng.FileSize(256, 256), Sha256 = new string('8', 64) };
            Func<byte[], string> sha = b => { using (var h = System.Security.Cryptography.SHA256.Create()) return string.Concat(h.ComputeHash(b).Select(x => x.ToString("x2"))); };
            var rgba = new byte[2560 * 1440 * 4];
            for (int i = 0; i < rgba.Length; i++) rgba[i] = (byte)(i % 4 == 3 ? 255 : i * 7);
            byte[] bgA = WorldPng.Encode(rgba, 2560, 1440);
            rgba[0] ^= 0xff;
            byte[] bgB = WorldPng.Encode(rgba, 2560, 1440);
            string keyA = new string('1', 64), keyB = new string('2', 64);
            string root = Path.Combine(tmp, "home-world"), art = Path.Combine(tmp, "home-art"), cur = Path.Combine(root, "current");
            string src = Path.Combine(cur, WorldCache.BgFile), dest = Path.Combine(art, WorldHome.Folder, WorldHome.Name);
            // a world\current as the builder leaves it: world.json listing these background bytes
            string lastSha = null;   // the background hash the last plant listed (what a check of it would verify)
            Action<string, string, byte[]> plant = (r, key, bytes) =>
            {
                string c = Path.Combine(r, "current");
                Directory.CreateDirectory(c);
                var bt = new WorldTile { W = 2560, H = 1440, Bytes = WorldPng.FileSize(2560, 1440), Sha256 = sha(bytes) };
                lastSha = bt.Sha256;
                File.WriteAllText(Path.Combine(c, "world.json"), WorldCache.IndexText(key, keys, tiles, lodt, bt), Encoding.ASCII);
                string b = Path.Combine(c, WorldCache.BgFile);
                if (File.Exists(b)) File.Delete(b);
                File.WriteAllBytes(b, bytes);
            };
            Func<byte[], bool> destIs = b => File.Exists(dest) && File.ReadAllBytes(dest).SequenceEqual(b);
            // Publish takes the key this start's check verified
            // and the background hash it listed; tok(null) = nothing verified
            Func<string, string> tok = key => key == null ? null : WorldCache.Verified(key, lastSha);
            Func<string, string, string, string> pub = (r, a, key) => { string why; return WorldHome.Publish(r, a, tok(key), out why); };
            const string host = "art.launcher.example";

            plant(root, keyA, bgA);
            string k = pub(root, art, keyA);
            Check(k == keyA && destIs(bgA), "world home: a good build's background is copied to the art cache (" + k + ")");
            string urlA = WorldHome.Background(host, k, true);
            Check(urlA == "https://art.launcher.example/world/launcher_background.png?k=1111111111111111", "world home: the URL is the art host's constant path with ?k= " + urlA);
            Check(WorldHome.Background(host, k, false) == null && WorldHome.Background(host, null, true) == null, "world home: no URL without all three games or a verified copy");
            var past = new DateTime(2020, 1, 1, 0, 0, 0, DateTimeKind.Utc);
            File.SetLastWriteTimeUtc(dest, past);
            File.WriteAllText(dest.Replace(".png", ".tmp"), "leftover");
            Check(pub(root, art, keyA) == keyA && File.GetLastWriteTimeUtc(dest) == past, "world home: the same verified copy is not written again");

            plant(root, keyB, bgB);
            k = pub(root, art, keyB);
            string urlB = WorldHome.Background(host, k, true);
            Check(k == keyB && destIs(bgB) && urlB != urlA && urlB.EndsWith("?k=2222222222222222"), "world home: a rebuild replaces the copy and changes ?k= (" + urlB + ")");
            Check(!File.Exists(dest.Replace(".png", ".tmp")), "world home: no temp file left");

            // world.json swapped since the check (another key): refused
            plant(root, keyA, bgA);
            string whyB;
            Check(WorldHome.Publish(root, art, tok(keyB), out whyB) == null && whyB == "keys changed" && destIs(bgB),
                "world home: a world.json whose key is not the one the check verified is refused, the copy untouched (" + whyB + ")");
            Check(pub(root, art, null) == null && destIs(bgB), "world home: no verified key, no copy");
            // The same key, but the check verified another background (hash): refused, copy untouched
            string whyH = null, whyH2 = null, whyH3 = null;
            Check(WorldHome.Publish(root, art, WorldCache.Verified(keyA, sha(bgB)), out whyH) == null && whyH == "background changed" && destIs(bgB),
                "world home: the same key with another background hash than the check verified is refused, the copy untouched (" + whyH + ")");
            Check(WorldHome.Publish(root, art, keyA, out whyH2) == null && whyH2 == "keys changed" && WorldHome.Publish(root, art, keyA + ":" + sha(bgA) + "\n", out whyH3) == null && whyH3 == "keys changed" && destIs(bgB),
                "world home: a key with no hash, or a token with a trailing newline, is refused (" + whyH2 + ", " + whyH3 + ")");
            // A read-only older copy is replaced by the verified new one
            File.SetAttributes(dest, FileAttributes.ReadOnly);
            Check(pub(root, art, keyA) == keyA && destIs(bgA) && (File.GetAttributes(dest) & FileAttributes.ReadOnly) == 0,
                "world home: a read-only older copy is replaced by the verified new one");
            plant(root, keyB, bgB);
            Check(pub(root, art, keyB) == keyB && destIs(bgB), "world home: (fixture) the copy is back to the rebuild's");

            // tampered sources: refused, the copy keeps the last verified bytes
            plant(root, keyA, bgA);
            var t = File.ReadAllBytes(src); t[100000] ^= 1; File.WriteAllBytes(src, t);
            Check(pub(root, art, keyA) == null && destIs(bgB), "world home: a background with the wrong sha256 is refused, the copy untouched");
            plant(root, keyA, bgA);
            File.WriteAllBytes(src, bgA.Concat(new byte[] { 0 }).ToArray());
            Check(pub(root, art, keyA) == null && destIs(bgB), "world home: a background of the wrong size is refused");
            var notPng = new byte[WorldPng.FileSize(2560, 1440)];
            plant(root, keyA, notPng);
            Check(pub(root, art, keyA) == null && destIs(bgB), "world home: bytes that are not the PNG (listed hash and all) are refused");
            var dims = (byte[])bgA.Clone();
            dims[16] = 0; dims[17] = 0; dims[18] = 0x05; dims[19] = 0xa0;   // IHDR width 2560 -> 1440 (0x05a0), height left at 1440
            plant(root, keyA, dims);
            Check(pub(root, art, keyA) == null && destIs(bgB), "world home: a PNG whose header says 1440 x 1440 is refused (listed hash and all)");
            plant(root, keyA, bgA);
            string outside = Path.Combine(tmp, "home-outside.png");
            File.WriteAllBytes(outside, bgA);
            File.Delete(src);
            Check(CreateHardLinkW(src, outside, IntPtr.Zero), "world home: (fixture) hard link made");
            Check(pub(root, art, keyA) == null && destIs(bgB), "world home: a hard link instead of the background is refused");
            File.Delete(src);
            Directory.CreateDirectory(Path.Combine(tmp, "home-outside-dir"));
            bool jmade = Junction(src, Path.Combine(tmp, "home-outside-dir"));
            Check(jmade && pub(root, art, keyA) == null && destIs(bgB), "world home: a junction instead of the background is refused");
            Directory.Delete(src);
            File.Delete(Path.Combine(cur, "world.json"));
            File.WriteAllBytes(src, bgA);
            Check(pub(root, art, keyA) == null && destIs(bgB), "world home: no world.json, no copy");

            // links on the art side: refused, their targets untouched
            plant(root, keyA, bgA);
            {
                string art2 = Path.Combine(tmp, "home-art2"), target = Path.Combine(tmp, "home-art2-target");
                Directory.CreateDirectory(art2); Directory.CreateDirectory(target);
                File.WriteAllText(Path.Combine(target, WorldHome.Name), "canary");
                bool made = Junction(Path.Combine(art2, WorldHome.Folder), target);
                Check(made && pub(root, art2, keyA) == null && File.ReadAllText(Path.Combine(target, WorldHome.Name)) == "canary" &&
                      Directory.GetFileSystemEntries(target).Length == 1, "world home: a junction at art\\world is refused, its target untouched");
            }
            {
                string art3 = Path.Combine(tmp, "home-art3"), canary = Path.Combine(tmp, "home-canary.png");
                Directory.CreateDirectory(Path.Combine(art3, WorldHome.Folder));
                File.WriteAllText(canary, "canary");
                File.SetAttributes(canary, FileAttributes.ReadOnly);
                bool made = CreateHardLinkW(Path.Combine(art3, WorldHome.Folder, WorldHome.Name), canary, IntPtr.Zero);
                string r3 = pub(root, art3, keyA);
                Check(made && r3 == null && File.ReadAllText(canary) == "canary" && (File.GetAttributes(canary) & FileAttributes.ReadOnly) != 0,
                    "world home: a hard link at the copy's name is refused, its file and read-only flag untouched");
                File.SetAttributes(canary, FileAttributes.Normal);
            }

            // a builder holding the cache: no copy now (busy), nothing written
            {
                string art4 = Path.Combine(tmp, "home-art4"), why4;
                string r4;
                using (HoldLock(root)) r4 = WorldHome.Publish(root, art4, tok(keyA), out why4);
                Check(r4 == null && why4 == "busy" && !Directory.Exists(art4), "world home: while a builder holds the cache (build.lock), nothing is copied (" + why4 + ")");
            }
            // The copy holds the builder's own lock, and a PC with no world folder gets none
            {
                string art8 = Path.Combine(tmp, "home-art8");
                bool lockFree = true;
                WorldHome.TestBeforeWrite = () => { IDisposable l = WorldCache.TakeLock(root); lockFree = l != null; if (l != null) l.Dispose(); };
                string k8;
                try { k8 = pub(root, art8, keyA); }
                finally { WorldHome.TestBeforeWrite = null; }
                Check(k8 == keyA && !lockFree, "world home: during the copy a builder's TakeLock is turned away (one lock, build.lock)");
                string noRoot = Path.Combine(tmp, "home-noworld"), art9 = Path.Combine(tmp, "home-art9"), why9;
                Check(WorldHome.Publish(noRoot, art9, tok(keyA), out why9) == null && why9 == "no cache" && !Directory.Exists(noRoot) && !Directory.Exists(art9),
                    "world home: no world folder: refused (no cache), no world folder or art folder made (" + why9 + ")");
            }

            // "busy" is tried again, bounded; nothing else is
            Check(WorldHome.BusyTries > 1 && WorldHome.BusyTries * WorldHome.BusyDelayMs <= 15000, "world home: busy retry is bounded (" + WorldHome.BusyTries + " x " + WorldHome.BusyDelayMs + " ms)");
            Func<string, int, int, string[]> heldFor = (a, holdMs, tries) =>
            {
                var held = new System.Threading.ManualResetEvent(false);
                var holder = new System.Threading.Thread(() =>
                {
                    using (HoldLock(root)) { held.Set(); System.Threading.Thread.Sleep(holdMs); }
                });
                holder.Start(); held.WaitOne();
                var sw = System.Diagnostics.Stopwatch.StartNew();
                string got = WorldHome.PublishRetry(root, a, tok(keyA), tries, 100);
                long ms = sw.ElapsedMilliseconds;
                holder.Join();
                return new[] { got, ms.ToString(System.Globalization.CultureInfo.InvariantCulture) };
            };
            {
                string art5 = Path.Combine(tmp, "home-art5");
                string[] r5 = heldFor(art5, 700, 20);
                Check(r5[0] == keyA && File.Exists(Path.Combine(art5, WorldHome.Folder, WorldHome.Name)) && long.Parse(r5[1]) >= 500,
                    "world home: busy for 0.7 s, then the copy is made on a later try (" + r5[1] + " ms)");
                string art6 = Path.Combine(tmp, "home-art6");
                string[] r6 = heldFor(art6, 2500, 3);
                Check(r6[0] == null && !Directory.Exists(art6) && long.Parse(r6[1]) >= 150 && long.Parse(r6[1]) < 2000,
                    "world home: busy past the last of 3 tries gives up, nothing copied (" + r6[1] + " ms)");
                var sw7 = System.Diagnostics.Stopwatch.StartNew();
                Check(WorldHome.PublishRetry(root, Path.Combine(tmp, "home-art7"), tok(keyB), 10, 1000) == null && sw7.ElapsedMilliseconds < 900,
                    "world home: a refusal other than busy (keys changed) is not tried again (" + sw7.ElapsedMilliseconds + " ms)");
            }
            WorldHomeHandleTests(tmp, root, keyA, keyB, bgA, bgB, plant, pub);
            WorldViewTests();
            StartOrderTests();
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern uint GetShortPathNameW(string longPath, StringBuilder shortPath, uint chars);

        // The copy step holds art\world and acts on each name by its own handle;
        // with fewer than all three games, Withdraw removes only Home's copy (and its temp).
        static void WorldHomeHandleTests(string tmp, string root, string keyA, string keyB, byte[] bgA, byte[] bgB,
            Action<string, string, byte[]> plant, Func<string, string, string, string> pub)
        {
            Func<string, string> copyOf = x => Path.Combine(x, WorldHome.Folder, WorldHome.Name);
            Func<string, string> tmpOf = x => Path.Combine(x, WorldHome.Folder, "launcher_background.tmp");
            Func<string, byte[], bool> has = (x, y) => File.Exists(copyOf(x)) && File.ReadAllBytes(copyOf(x)).SequenceEqual(y);
            Func<string, string, bool> tryMove = (from, to) =>
            {
                try { Directory.Move(from, to); return true; }
                catch (IOException) { return false; }
                catch (UnauthorizedAccessException) { return false; }
            };
            plant(root, keyA, bgA);

            // while the step runs, art\world (and the art folder above it) can't be moved away
            {
                string a = Path.Combine(tmp, "home-pin"), w = Path.Combine(a, WorldHome.Folder);
                bool wMoved = true, aMoved = true;
                WorldHome.TestBeforeWrite = () => { wMoved = tryMove(w, w + "-moved"); aMoved = tryMove(a, a + "-moved"); };
                string k;
                try { k = pub(root, a, keyA); }
                finally { WorldHome.TestBeforeWrite = null; }
                Check(k == keyA && !wMoved && !aMoved && has(a, bgA) && !Directory.Exists(w + "-moved") && !Directory.Exists(a + "-moved"),
                    "world home: art\\world and the folder above it can't be moved during the copy step (world " + wMoved + ", art " + aMoved + ")");
            }
            // a junction above art\ (not checked by name) is caught by art\world's final path
            {
                string real = Path.Combine(tmp, "home-jreal"), link = Path.Combine(tmp, "home-jlink");
                Directory.CreateDirectory(Path.Combine(real, "art"));
                bool made = Junction(link, real);
                string r = pub(root, Path.Combine(link, "art"), keyA);
                Check(made && r == null && !File.Exists(copyOf(Path.Combine(real, "art"))) && !File.Exists(tmpOf(Path.Combine(real, "art"))),
                    "world home: a junction above the art folder is refused, nothing written through it");
            }
            // an art folder named in its 8.3 form (TEMP often is: a user folder as ABCDEF~1) is
            // the same folder, not a link
            {
                string a = Path.Combine(tmp, "home-short long name");
                Directory.CreateDirectory(a);
                var sb = new StringBuilder(1024);
                uint n = GetShortPathNameW(a, sb, (uint)sb.Capacity);
                string shortA = n > 0 && n < sb.Capacity ? sb.ToString() : a;
                if (shortA.Equals(a, StringComparison.OrdinalIgnoreCase)) Check(true, "world home: (no 8.3 names on this volume, short-name row skipped)");
                else Check(pub(root, shortA, keyA) == keyA && has(a, bgA), "world home: an art folder given as its 8.3 name (" + Path.GetFileName(shortA) + ") is not refused");
            }
            // a refusal after the temp is written (a read-only copy swapped in after the
            // clear) leaves the older copy and no temp file
            {
                string a = Path.Combine(tmp, "home-swap");
                plant(root, keyB, bgB);
                Check(pub(root, a, keyB) == keyB && has(a, bgB), "world home: (fixture) an older copy");
                plant(root, keyA, bgA);
                bool ran = false;
                WorldHome.TestBeforeSwap = () => { ran = true; File.SetAttributes(copyOf(a), FileAttributes.ReadOnly); };
                string r;
                try { r = pub(root, a, keyA); }
                finally { WorldHome.TestBeforeSwap = null; }
                Check(ran && r == null && has(a, bgB) && !File.Exists(tmpOf(a)),
                    "world home: a swap refused after the temp is written leaves the older copy and no temp file");
                File.SetAttributes(copyOf(a), FileAttributes.Normal);
                Check(pub(root, a, keyA) == keyA && has(a, bgA) && !File.Exists(tmpOf(a)), "world home: the next try replaces it");
            }
            // a hard link at the temp's name: refused, its file untouched
            {
                string a = Path.Combine(tmp, "home-tlink"), canary = Path.Combine(tmp, "home-tcanary.txt");
                Directory.CreateDirectory(Path.Combine(a, WorldHome.Folder));
                File.WriteAllText(canary, "canary");
                bool made = CreateHardLinkW(tmpOf(a), canary, IntPtr.Zero);
                string r = pub(root, a, keyA);
                Check(made && r == null && File.ReadAllText(canary) == "canary" && File.Exists(tmpOf(a)) && !File.Exists(copyOf(a)),
                    "world home: a hard link at the temp's name is refused, its file untouched");
            }

            // Withdraw
            Func<string, string, bool> withdraw = (x, y) => { string whyW; return WorldHome.Withdraw(x, y, out whyW); };
            {
                string a = Path.Combine(tmp, "home-wd");
                Check(pub(root, a, keyA) == keyA, "world home: (fixture) a copy to withdraw");
                File.WriteAllText(Path.Combine(a, WorldHome.Folder, "other.txt"), "keep");
                Directory.CreateDirectory(Path.Combine(a, "kr1"));
                File.WriteAllText(Path.Combine(a, "kr1", "x.txt"), "keep");
                File.WriteAllText(tmpOf(a), "leftover");
                File.SetAttributes(copyOf(a), FileAttributes.ReadOnly);
                Check(withdraw(root, a) && !File.Exists(copyOf(a)) && !File.Exists(tmpOf(a)) &&
                      File.ReadAllText(Path.Combine(a, WorldHome.Folder, "other.txt")) == "keep" && File.ReadAllText(Path.Combine(a, "kr1", "x.txt")) == "keep",
                    "world home: withdraw removes Home's copy (read-only too) and its temp, nothing else");
                Check(withdraw(root, a) && Directory.Exists(Path.Combine(a, WorldHome.Folder)), "world home: withdraw again: nothing left to remove, still true");
                string none = Path.Combine(tmp, "home-wd-none");
                Check(withdraw(root, none) && !Directory.Exists(none), "world home: withdraw with no art folder makes none");
            }
            {
                string a = Path.Combine(tmp, "home-wdj"), target = Path.Combine(tmp, "home-wdj-target");
                Directory.CreateDirectory(a); Directory.CreateDirectory(target);
                File.WriteAllText(Path.Combine(target, WorldHome.Name), "canary");
                bool made = Junction(Path.Combine(a, WorldHome.Folder), target);
                Check(made && !withdraw(root, a) && File.ReadAllText(Path.Combine(target, WorldHome.Name)) == "canary",
                    "world home: withdraw refuses a junction at art\\world, its target untouched");
            }
            {
                string a = Path.Combine(tmp, "home-wdh"), canary = Path.Combine(tmp, "home-wdh-canary.png");
                Directory.CreateDirectory(Path.Combine(a, WorldHome.Folder));
                File.WriteAllText(canary, "canary");
                File.SetAttributes(canary, FileAttributes.ReadOnly);
                bool made = CreateHardLinkW(copyOf(a), canary, IntPtr.Zero);
                Check(made && !withdraw(root, a) && File.ReadAllText(canary) == "canary" && (File.GetAttributes(canary) & FileAttributes.ReadOnly) != 0,
                    "world home: withdraw refuses a hard link at the copy's name, its file and read-only flag untouched");
                File.SetAttributes(canary, FileAttributes.Normal);
            }
            {
                string real = Path.Combine(tmp, "home-wdjreal"), link = Path.Combine(tmp, "home-wdjlink");
                Directory.CreateDirectory(Path.Combine(real, "art"));
                Check(pub(root, Path.Combine(real, "art"), keyA) == keyA, "world home: (fixture) a copy behind a junction");
                bool made = Junction(link, real);
                Check(made && !withdraw(root, Path.Combine(link, "art")) && has(Path.Combine(real, "art"), bgA),
                    "world home: withdraw refuses a junction above the art folder, the copy behind it untouched");
            }
            {
                string a = Path.Combine(tmp, "home-wdb");
                Check(pub(root, a, keyA) == keyA, "world home: (fixture) a copy kept while busy");
                string why;
                bool w;
                using (HoldLock(root)) w = WorldHome.Withdraw(root, a, out why);
                Check(!w && why == "busy" && has(a, bgA), "world home: while a builder holds the cache (build.lock), withdraw removes nothing (" + why + ")");
            }
            // No world folder (a PC that never had all three games): the copy still goes,
            // and no world folder is made
            {
                string a = Path.Combine(tmp, "home-wdn"), noRoot = Path.Combine(tmp, "home-wdn-world");
                Check(pub(root, a, keyA) == keyA, "world home: (fixture) a copy with no world folder");
                Check(withdraw(noRoot, a) && !File.Exists(copyOf(a)) && !Directory.Exists(noRoot),
                    "world home: withdraw with no world folder removes the copy and makes no world folder");
            }
        }

        // The world work starts before the window; Home waits for the world, bounded.
        static void StartOrderTests()
        {
            const string host = "art.launcher.example";
            string keyA = new string('3', 64), keyB = new string('4', 64);
            Func<string, bool> all3 = g => true;
            const int checkMs = 300, buildMs = 900;
            Func<WorldView, int, string, string, System.Threading.Thread> endLater = (view, ms, st, k) =>
            {
                var th = new System.Threading.Thread(() => { System.Threading.Thread.Sleep(ms); view.End(st, k); }) { IsBackground = true };
                th.Start();
                return th;
            };

            // the order: the early work is on a worker before the window is made
            var early = new System.Threading.ManualResetEvent(false);
            bool beforeWindow = StartOrder.EarlyThenWindow(() => early.Set(), () => early.WaitOne(2000));
            Check(beforeWindow, "start order: the games, art and world work start before the window is made");

            // a good cache: Home as soon as the check ends, with the world
            var good = new WorldView();
            good.Begin(); good.Step(1);
            var t1 = endLater(good, 50, "ok", keyA);
            var sw = System.Diagnostics.Stopwatch.StartNew();
            bool r1 = good.WaitHome(checkMs, buildMs);
            long e1 = sw.ElapsedMilliseconds;
            t1.Join();
            Check(r1 && e1 < 250 && (string)good.Info(host, all3)["background"] == WorldHome.Url(host, keyA) && !(bool)good.Info(host, all3)["building"],
                "start order: a good cache shows Home with the world as soon as the check ends (" + e1 + " ms)");

            // a slow build: Home at the limit with board 41 and the building line; the world swaps in at the end
            var slow = new WorldView();
            var pushes = new List<Dictionary<string, object>>();
            slow.Changed = () => pushes.Add(slow.Info(host, all3));
            slow.Begin(); slow.Step(1); slow.Step(2);
            var t2 = endLater(slow, 2500, "built", keyB);
            sw.Restart();
            bool r2 = slow.WaitHome(checkMs, buildMs);
            long e2 = sw.ElapsedMilliseconds;
            var home2 = slow.Info(host, all3);
            Check(!r2 && e2 >= buildMs - 100 && e2 < buildMs + 700 && home2["background"] == null && (bool)home2["building"],
                "start order: a slow build shows Home at the limit, board 41 and Building (" + e2 + " ms)");
            t2.Join();
            Check(pushes.Count == 2 && (string)pushes[1]["background"] == WorldHome.Url(host, keyB) && !(bool)pushes[1]["building"] && (int)pushes[1]["gen"] > (int)home2["gen"],
                "start order: the slow build's end pushes the world to Home");

            // a slow check (another launcher holds the cache): only the check's limit, not the build's
            var busy = new WorldView();
            busy.Begin(); busy.Step(1);
            var t3 = endLater(busy, 2500, "failed: busy", null);
            sw.Restart();
            bool r3 = busy.WaitHome(checkMs, buildMs);
            long e3 = sw.ElapsedMilliseconds;
            Check(!r3 && e3 >= checkMs - 100 && e3 < checkMs + 500, "start order: a check that never becomes a build waits only the check's limit (" + e3 + " ms)");
            t3.Join();

            // a failed build: Home at once, no world, no building line
            var bad = new WorldView();
            bad.Begin(); bad.Step(1); bad.Step(2);
            var t4 = endLater(bad, 50, "failed: tile hash", null);
            sw.Restart();
            bool r4 = bad.WaitHome(checkMs, buildMs);
            long e4 = sw.ElapsedMilliseconds;
            t4.Join();
            Check(r4 && e4 < 250 && bad.Info(host, all3)["background"] == null && !(bool)bad.Info(host, all3)["building"] && (string)bad.Status()["state"] == "failed: tile hash",
                "start order: a failed build shows Home at once, its error state as before (" + e4 + " ms)");
            sw.Restart();
            Check(!new WorldView().WaitHome(checkMs, buildMs) && sw.ElapsedMilliseconds < 100, "start order: no world work begun: Home does not wait");

            // the window closed during the build: the push posts nothing and throws nothing
            bool ran = false, threw = false, gone = true, never = true;
            try
            {
                var c = new System.Windows.Forms.Control { Visible = false };
                IntPtr h = c.Handle;
                c.Dispose();
                gone = UiPost.Try(c, () => ran = true);
                using (var c2 = new System.Windows.Forms.Control { Visible = false }) never = UiPost.Try(c2, () => ran = true);
                Check(h != IntPtr.Zero, "start order: the stand-in window had a handle");
            }
            catch (Exception) { threw = true; }
            Check(!threw && !gone && !never && !ran, "start order: a push after the window closed (or before it exists) posts nothing and does not throw");

            // The early scan's games are used once; every later scan reads them again
            {
                var gate = new PageScanGate();
                var sync = new object();
                int reads = 0, starts = 0;
                Action read = () => reads++, start = () => starts++, noGuard = () => { }, noWait = () => { };
                bool early1 = gate.Early(sync, () => false, read, start);
                gate.Run(sync, noGuard, read, start, noWait, () => 0);
                int afterFirst = reads;
                gate.Run(sync, noGuard, read, start, noWait, () => 0);
                gate.Run(sync, noGuard, read, start, noWait, () => 0);
                Check(early1 && afterFirst == 1 && reads == 3 && starts == 4,
                    "page scan: the early scan's games are used by the first page scan only; each rescan reads them again (reads " + afterFirst + ", " + reads + ")");

                var g2 = new PageScanGate();
                int r2n = 0;
                bool threwEarly = false;
                try { g2.Early(sync, () => false, () => { r2n++; throw new IOException("x"); }, start); } catch (IOException) { threwEarly = true; }
                g2.Run(sync, noGuard, () => r2n++, start, noWait, () => 0);
                var g3 = new PageScanGate();
                int r3n = 0;
                bool early3 = g3.Early(sync, () => true, () => r3n++, start);
                g3.Run(sync, noGuard, () => r3n++, start, noWait, () => 0);
                Check(threwEarly && r2n == 2 && !early3 && r3n == 1,
                    "page scan: a failed or skipped early scan leaves nothing to reuse; the page's scan reads the games");

                // the wait runs with sync free: another thread (the world's push) takes it meanwhile
                var g4 = new PageScanGate();
                bool pushGotLock = false, startLocked = false, stateLocked = false, waitFree = false;
                g4.Run(sync, noGuard, read, () => startLocked = System.Threading.Monitor.IsEntered(sync),
                    () =>
                    {
                        waitFree = !System.Threading.Monitor.IsEntered(sync);
                        var got = new System.Threading.ManualResetEvent(false);
                        var push = new System.Threading.Thread(() => { lock (sync) got.Set(); }) { IsBackground = true };
                        push.Start();
                        pushGotLock = got.WaitOne(1000);
                    },
                    () => stateLocked = System.Threading.Monitor.IsEntered(sync));
                Check(waitFree && pushGotLock && startLocked && stateLocked,
                    "page scan: games and start under the lock, the wait with it free (a push takes it meanwhile), the state under it");
            }

            // the log line: once, after both the world's end and Home, either order; numbers and a fixed word
            var lines = new List<string>();
            var st1 = new StartTimes { Write = lines.Add };
            st1.Mark(StartTimes.Boot); st1.Mark(StartTimes.Work); st1.Mark(StartTimes.Home);
            int before = lines.Count;
            st1.Mark(StartTimes.Ready, "built"); st1.Mark(StartTimes.Ready, "ok"); st1.Mark(StartTimes.Home);
            var st2 = new StartTimes { Write = lines.Add };
            st2.Mark(StartTimes.Work); st2.Mark(StartTimes.Ready, @"failed: C:\Games\x\AppData"); st2.Mark(StartTimes.Home);
            Check(before == 0 && lines.Count == 2 &&
                System.Text.RegularExpressions.Regex.IsMatch(lines[0], @"\Astart times \(ms\): loading screen [0-9]+, world work [0-9]+, world ready [0-9]+ \(built\), home [0-9]+\z") &&
                System.Text.RegularExpressions.Regex.IsMatch(lines[1], @"\Astart times \(ms\): loading screen -, world work [0-9]+, world ready [0-9]+ \(failed: [A-Za-z0-9 :]*\), home [0-9]+\z") &&
                lines[1].IndexOf('\\') < 0,
                "start times: one line per start, after the world's end and Home, no path in it (" + string.Join(" | ", lines) + ")");
        }

        // Home's world state as the page gets it.
        static void WorldViewTests()
        {
            const string host = "art.launcher.example";
            string keyA = new string('1', 64), keyB = new string('2', 64);
            Func<string, bool> all3 = g => true;
            var v = new WorldView();
            var pushed = new List<Dictionary<string, object>>();
            // every push comes after the scan's signal (the launcher's push waits on the _sync a waiting scan holds)
            bool pushBeforeSignal = false;
            v.Changed = () => { pushBeforeSignal |= !v.WaitDecided(0); pushed.Add(v.Info(host, all3)); };
            Func<bool> building = () => (bool)v.Info(host, all3)["building"];
            Func<string> status = () => (string)v.Status()["state"];
            Func<int> gen = () => (int)v.Info(host, all3)["gen"];

            // a start with a valid cache: the check never reads as building, then the world at once
            v.Begin();
            bool everBuilding = building(), barShown = status() != "idle";
            v.Step(1); everBuilding |= building(); barShown |= status() != "idle";
            v.Step(WorldCache.Steps); everBuilding |= building(); barShown |= status() != "idle";
            Check(!everBuilding && !barShown && pushed.Count == 0 && !v.WaitDecided(0),
                "world view: the start's check of a valid cache is not \"building\" (no line, no bar, no push yet)");
            int g0 = gen();
            v.End("ok", keyA);
            Check(v.WaitDecided(0) && pushed.Count == 1 && (string)pushed[0]["background"] == WorldHome.Url(host, keyA) && !(bool)pushed[0]["building"] && gen() > g0,
                "world view: the check's end pushes the world (background, not building, newer gen)");
            Check(v.Info(host, g => g != "kro")["background"] == null && v.Info(host, g => g != "kr1")["background"] == null,
                "world view: two games found with art give no world.background");
            int g1 = gen();
            v.End("built", keyB);
            string b2 = (string)v.Info(host, all3)["background"];
            Check(b2 == WorldHome.Url(host, keyB) && b2 != WorldHome.Url(host, keyA) && gen() > g1 && pushed.Count == 2,
                "world view: a rebuild gives a new ?k= and a newer gen (" + b2 + ")");
            v.End("failed: busy", null);
            Check(v.Info(host, all3)["background"] == null && !building(), "world view: a failed check gives no world.background");

            // a real build: "building" from its first build step, pushed once then, and again at the end
            var w = new WorldView();
            var wp = new List<Dictionary<string, object>>();
            w.Changed = () => { pushBeforeSignal |= !w.WaitDecided(0); wp.Add(w.Info(host, all3)); };
            w.Begin(); w.Step(1);
            Check(!(bool)w.Info(host, all3)["building"] && !w.WaitDecided(0), "world view: step 1 (the check) is not a build yet");
            w.Step(2);
            Check((bool)w.Info(host, all3)["building"] && (string)w.Status()["state"] == "building" && w.WaitDecided(0) && wp.Count == 1 && (bool)wp[0]["building"],
                "world view: a real build reads as building and is pushed (the line and the bar)");
            w.Step(5); w.Step(WorldCache.Steps);
            Check(wp.Count == 1, "world view: build steps are not pushed one by one");
            w.End("built", keyA);
            Check(wp.Count == 2 && !(bool)wp[1]["building"] && (string)wp[1]["background"] == WorldHome.Url(host, keyA) && (int)wp[1]["gen"] > (int)wp[0]["gen"],
                "world view: the push after the build ends carries the world");
            Check(!pushBeforeSignal && pushed.Count + wp.Count == 5, "world view: every push (check end, build start, build end) comes after the scan's signal (TASK-671 r1 fix-now)");
        }

        // --world: full builds on synthetic map art
        static void WorldBuildTests(string tmp)
        {
            var src = FakeWorldSources(tmp, "full", 0);
            string a = Path.Combine(tmp, "world-a"), b = Path.Combine(tmp, "world-b");
            var steps = new List<int>();
            var lines = new List<string>();
            Log.Sink = l => { lock (lines) lines.Add(l); };
            var sw = System.Diagnostics.Stopwatch.StartNew();
            string ra = WorldCache.Ensure(a, src, s => steps.Add(s));
            Console.WriteLine("  world build (synthetic art): " + ra + " in " + sw.ElapsedMilliseconds + " ms");
            Check(ra == "built", "world build: first build");
            // M3: the all-three outputs as first built (later rows rewrite world-a's files)
            string pin3 = ra == "built" ? ThreeGamePin(a) : "";
            var fullIx = ra == "built" ? WorldCache.ReadIndex(File.ReadAllBytes(Path.Combine(a, "current", "world.json"))) : null;
            Check(steps.Count > 0 && steps[0] == 1 && steps.Last() == WorldCache.Steps && steps.SequenceEqual(steps.OrderBy(x => x)), "world build: progress runs 1..10 in order");
            Check(lines.Contains("world: fill pixels inside the maps past the rim: 0") && lines.Contains("world: tiles decode back to the composed world: 16 of 16"),
                "world build: log has the 0 fill-under-maps and the 16 of 16 tiles decode-back lines");
            // The per-stage timing line names the v 4 stages in build order
            {
                string stageLine = lines.FirstOrDefault(l => l.StartsWith("world: stage ms: ")) ?? "";
                int stageAt = 0; bool stagesInOrder = stageLine.Length > 0;
                foreach (var stage in new[] { " fill_decode=", " compose_world=", " tiles_encode_sha=", " decode_tiles=", " lod=", " write_files=" })
                {
                    int p = stageLine.IndexOf(stage, stageAt, StringComparison.Ordinal);
                    if (p < 0) { stagesInOrder = false; break; }
                    stageAt = p + stage.Length;
                }
                Check(stagesInOrder, "world build: the stage ms line names fill_decode, compose_world, tiles_encode_sha, decode_tiles, lod, write_files in order (" + stageLine + ")");
            }
            string cur = Path.Combine(a, "current");
            Check(Directory.GetFiles(cur).All(f => Path.GetFileName(f) == "world.json" || Path.GetFileName(f) == WorldCache.BgFile || Path.GetFileName(f) == WorldCache.LodFile || System.Text.RegularExpressions.Regex.IsMatch(Path.GetFileName(f), @"^fill_c\d+_r\d+\.png$")),
                "world build: only world.json, the background, fill_lod and tiles in current");
            // v 4: all 16 tiles, opaque, put back together by GDI+ (not the builder's decoder): the
            // synthetic maps' own colours inside their rectangles (KR1 on top), and outside every
            // map exactly the pinned fill art over the strip colour
            Func<byte[], string> sha = x => { using (var h = System.Security.Cryptography.SHA256.Create()) return string.Concat(h.ComputeHash(x).Select(v => v.ToString("x2"))); };
            var tileNames = Directory.GetFiles(cur, "fill_c*.png").Select(Path.GetFileName).ToList();
            bool all16 = tileNames.Count == 16;
            for (int tr = 0; tr < 4; tr++) for (int tc = 0; tc < 4; tc++) all16 &= tileNames.Contains(WorldCache.TileFile(tc, tr));
            Check(all16, "world build: all 16 tiles written, c0..3 r0..3 (" + string.Join(" ", tileNames.OrderBy(x => x, StringComparer.Ordinal)) + ")");
            {
                int aw = WorldCache.ArtW, ah = WorldCache.ArtH;
                var wrgba = new byte[aw * ah * 4];
                bool tilesOpaque = true;
                var ix0 = WorldCache.ReadIndex(File.ReadAllBytes(Path.Combine(cur, "world.json")));
                foreach (var t in ix0.Tiles)
                {
                    byte[] tp = File.ReadAllBytes(Path.Combine(cur, WorldCache.TileFile(t.C, t.R)));
                    byte[] rgba = DecodeRgba(tp, t.W, t.H);
                    for (int y = 0; y < t.H; y++) Buffer.BlockCopy(rgba, y * t.W * 4, wrgba, ((t.R * 512 + y) * aw + t.C * 512) * 4, t.W * 4);
                    for (int i = 3; i < rgba.Length; i += 4) if (rgba[i] != 255) { tilesOpaque = false; break; }
                }
                Check(ix0.Tiles.Count == 16 && tilesOpaque, "world build: world.json lists 16 tiles and every tile pixel is opaque");
                Func<int, int, string> wq = (x, y) => wrgba[(y * aw + x) * 4] + "," + wrgba[(y * aw + x) * 4 + 1] + "," + wrgba[(y * aw + x) * 4 + 2];
                // FakeWorldSources: land 140,90,40; KR1 sea from map y 880, Frontiers' from 640, Origins' y < 200.
                // (500, 400) KR1 land; (1100, 581) Frontiers land over KR1 sea (v9 order); (1700, 1000)
                // Frontiers sea; (600, 1700) Origins land (world y 2819, past Origins' top 200 px sea)
                Check(wq(500, 400) == "140,90,40" && wq(1100, 581) == "140,90,40" && wq(1700, 1000) == "122,192,200" && wq(600, 1700) == "140,90,40",
                    "world build: the tiles show the player's three maps in place, Frontiers on top (" + wq(500, 400) + " " + wq(1100, 581) + " " + wq(1700, 1000) + " " + wq(600, 1700) + ")");
                // every art pixel whose footprint (1 px margin) misses all three rectangles is the fill
                // art over the strip colour, from the pinned art decoded on its own
                byte[] fa0 = WorldCache.DecodeFill(WorldCache.FillBytesEmbedded());
                double sx = WorldCache.ArtSx, sy = WorldCache.ArtSy;
                long outside = 0, differ = 0;
                byte[] strip = { 27, 29, 34 };   // RGB
                for (int y = 0; y < ah; y++)
                    for (int x = 0; x < aw; x++)
                    {
                        bool near = false;
                        foreach (var g in WorldRecipe.Games)
                        {
                            double x0 = (WorldRecipe.LX(g) - WorldRecipe.X0) / sx, x1 = (WorldRecipe.LX(g) + 1920 * WorldRecipe.LS(g) - WorldRecipe.X0) / sx;
                            double y0 = (WorldRecipe.LY(g) - WorldRecipe.Y0) / sy, y1 = (WorldRecipe.LY(g) + 1080 * WorldRecipe.LS(g) - WorldRecipe.Y0) / sy;
                            if (x + 2 > x0 && x - 1 < x1 && y + 2 > y0 && y - 1 < y1) { near = true; break; }
                        }
                        if (near) continue;
                        outside++;
                        int i = (y * aw + x) * 4, fal = fa0[i + 3];
                        for (int ch = 0; ch < 3; ch++)
                        {
                            int want = (int)Math.Round((fa0[i + 2 - ch] * fal + strip[ch] * (255 - fal)) / 255.0, MidpointRounding.ToEven);
                            if (wrgba[i + ch] != want) { differ++; break; }
                        }
                    }
                Check(outside > 500000 && differ == 0, "world build: outside the maps the tiles are the fill art over the strip colour (" + outside + " px, " + differ + " differ)");
                byte[] lb = File.ReadAllBytes(Path.Combine(cur, WorldCache.LodFile));
                Check(lb.Length == 262488 && WorldPng.Valid(lb, 256, 256) && ix0.Lod.Sha256 == sha(lb) && ix0.Keys["fill"] == WorldCache.FillSha256 &&
                      ix0.Tiles.All(t => t.W == 512 && t.H == 512),
                    "world build: fill_lod.png is 256 x 256, 262,488 bytes, listed with its hash; keys.fill is the art's pin; tiles all 512 x 512");
                byte[] lr = DecodeRgba(lb, 256, 256);
                bool lodOpaque = true;
                for (int i = 3; i < lr.Length; i += 4) if (lr[i] != 255) { lodOpaque = false; break; }
                // preview (62, 50) = art 496..504 x 400..408 (v9 world 360..374 x 663..677), KR1 land;
                // (75, 212) = art 600..608 x 1696..1704 (world 533..546 x 2812..2825), Origins land:
                // the realms are in the preview, not holes
                Func<int, int, string> lq = (x, y) => lr[(y * 256 + x) * 4] + "," + lr[(y * 256 + x) * 4 + 1] + "," + lr[(y * 256 + x) * 4 + 2];
                Check(lodOpaque && lq(62, 50) == "140,90,40" && lq(75, 212) == "140,90,40",
                    "world build: fill_lod is opaque and shows the whole world, maps included (" + lq(62, 50) + " " + lq(75, 212) + ")");
            }
            byte[] bgBytes = File.Exists(Path.Combine(cur, WorldCache.BgFile)) ? File.ReadAllBytes(Path.Combine(cur, WorldCache.BgFile)) : null;
            Check(bgBytes != null && bgBytes.Length == 14748233 && WorldPng.Valid(bgBytes, 2560, 1440) && DecodeRgba(bgBytes, 2560, 1440).Where((v, i) => i % 4 == 3).All(v => v == 255),
                "world build: launcher_background.png is 2560 x 1440, 14,748,233 bytes, passes the reader's walk, opaque");
            {
                // v9: the background is made from the feathered Frontiers map, not the raw one
                var rsrc = WorldCache.ReadArt(src);
                byte[] rfill = WorldCache.DecodeFill(WorldCache.FillBytesEmbedded());
                byte[] rkf;
                WorldCache.ComposeWorld(rfill, rsrc.Maps, out rkf);
                int rn = WorldRecipe.W * WorldRecipe.H;
                Func<byte[], byte[]> rbg = mk =>
                {
                    var ro = new WorldOutput { W = WorldRecipe.W, H = WorldRecipe.H, Bgra = WorldCache.FillOnCanvas(rfill), Gap = new bool[rn], Ne = new bool[rn] };
                    for (int i = 0; i < rn; i++) ro.Gap[i] = true;
                    var md = new Dictionary<string, byte[]>(rsrc.Maps); md["krf"] = mk;
                    return WorldRecipe.LauncherBackground(WorldRecipe.WorldImage(ro, md), new bool[rn]);
                };
                byte[] bgF = rbg(rkf), bgU = rbg(rsrc.Maps["krf"]);
                byte[] built = DecodeRgba(bgBytes, 2560, 1440);
                long dF = 0, dU = 0;
                for (int i = 0; i < 2560 * 1440; i++)
                {
                    if (built[i * 4] != bgF[i * 3 + 2] || built[i * 4 + 1] != bgF[i * 3 + 1] || built[i * 4 + 2] != bgF[i * 3]) dF++;
                    if (bgF[i * 3] != bgU[i * 3] || bgF[i * 3 + 1] != bgU[i * 3 + 1] || bgF[i * 3 + 2] != bgU[i * 3 + 2]) dU++;
                }
                Check(dF == 0 && dU > 0, "world build: launcher_background.png is the feathered Frontiers sea edge (" + dF + " px off the feathered, " + dU + " px differ from the unfeathered)");
            }
            foreach (var f in Directory.GetFiles(cur, "fill_c*_r*.png"))
            {
                var ix = WorldCache.ReadIndex(File.ReadAllBytes(Path.Combine(cur, "world.json")));
                var t = ix.Tiles.First(x => WorldCache.TileFile(x.C, x.R) == Path.GetFileName(f));
                Check(WorldPng.Valid(File.ReadAllBytes(f), t.W, t.H), "world build: " + Path.GetFileName(f) + " passes the reader's walk");
            }
            Check(!Directory.Exists(Path.Combine(a, "build.tmp")) && !Directory.Exists(Path.Combine(a, "old")), "world build: no build.tmp or old left");

            lines.Clear();
            Check(WorldCache.Ensure(a, src, null) == "ok" && lines.Any(l => l.StartsWith("world: cache ok key=")), "world: second start with the same art does not rebuild");
            // Lock row D: the lock file stays after the build; the next start opens it at once
            Check(File.Exists(Path.Combine(a, WorldCache.LockFile)) && !File.Exists(Path.Combine(a, "current", WorldCache.LockFile)) && WorldCache.Ensure(a, src, null) == "ok",
                "world lock: build.lock is left in the root (not in current) and the next start is ok");
            // Read row A: a listed tile grown to 2 GiB (sparse): "tile size", nothing that size allocated
            {
                string rdCur = Path.Combine(a, "current");
                string rdKey = WorldCache.ReadIndex(File.ReadAllBytes(Path.Combine(rdCur, "world.json"))).WorldKey;
                string rdTile = Path.Combine(rdCur, WorldCache.TileFile(1, 1));
                byte[] rdKeep = File.ReadAllBytes(rdTile);
                SparseFile(rdTile, 2L << 30);
                long rdM0 = PrivateBytes(), rdP0 = PeakBytes();
                string rdWhy = WorldCache.CheckCurrent(rdCur, rdKey);
                long rdGrew = PrivateBytes() - rdM0, rdPeak = PeakBytes() - rdP0;
                File.WriteAllBytes(rdTile, rdKeep);
                Check(rdWhy == "tile size" && rdGrew < 64L << 20 && rdPeak < 64L << 20 && WorldCache.CheckCurrent(rdCur, rdKey) == null,
                    "world read: a tile grown to 2 GiB is refused on its handle's size, unread (" + rdWhy + ", +" + (rdGrew >> 20) + " MiB, peak +" + (rdPeak >> 20) + " MiB)");
            }
            // The real check's steps never read as building; Ensure hands over the key it verified
            {
                var view = new WorldView();
                bool everB = false;
                view.Begin();
                string vk;
                string okr = WorldCache.Ensure(a, src, s => { view.Step(s); everB |= (bool)view.Info("h", g => true)["building"]; }, out vk);
                string ixKey = WorldCache.ReadIndex(File.ReadAllBytes(Path.Combine(a, "current", "world.json"))).WorldKey;
                string ixSha = WorldCache.ReadIndex(File.ReadAllBytes(Path.Combine(a, "current", "world.json"))).Background.Sha256;
                Check(okr == "ok" && vk == WorldCache.Verified(ixKey, ixSha) && !everB, "world view: a valid cache's real check is never building, and its verified key and background hash are world.json's");
                var built = new WorldView();
                bool sawB = false;
                built.Begin();
                foreach (int s in steps) { built.Step(s); sawB |= (bool)built.Info("h", g => true)["building"]; }
                Check(sawB, "world view: the first build's real steps read as building");
            }

            string bk;
            Check(WorldCache.Ensure(b, src, null, out bk) == "built", "world build: second root");
            var bix = WorldCache.ReadIndex(File.ReadAllBytes(Path.Combine(b, "current", "world.json")));
            Check(bk != null && bk == WorldCache.Verified(bix.WorldKey, bix.Background.Sha256), "world build: a build hands over the key and background hash it wrote (TASK-671, S671-1)");
            string[] fa = Directory.GetFiles(cur).Select(Path.GetFileName).OrderBy(x => x, StringComparer.Ordinal).ToArray();
            string[] fb = Directory.GetFiles(Path.Combine(b, "current")).Select(Path.GetFileName).OrderBy(x => x, StringComparer.Ordinal).ToArray();
            Check(fa.SequenceEqual(fb) && fa.All(n => File.ReadAllBytes(Path.Combine(cur, n)).SequenceEqual(File.ReadAllBytes(Path.Combine(b, "current", n)))),
                "world build: two builds on the same inputs are byte-identical");

            // one pixel of Origins' map art changes: its key changes and the world rebuilds
            var changed = FakeWorldSources(tmp, "full2", 1);
            lines.Clear();
            Check(WorldCache.Ensure(a, changed, null) == "built" && lines.Any(l => l.StartsWith("world: rebuild (keys changed)")), "world: a changed art key rebuilds (swap over current)");
            Check(!Directory.Exists(Path.Combine(a, "old")) && !Directory.Exists(Path.Combine(a, "build.tmp")), "world: the swap left no old or build.tmp");

            // a tile edited on disk: the start check rebuilds
            string t0 = Directory.GetFiles(Path.Combine(a, "current"), "fill_c*_r*.png").First();
            byte[] tb = File.ReadAllBytes(t0); tb[tb.Length / 2] ^= 1; File.WriteAllBytes(t0, tb);
            lines.Clear();
            Check(WorldCache.Ensure(a, changed, null) == "built" && lines.Any(l => l.StartsWith("world: rebuild (tile hash)")), "world: an edited tile rebuilds");

            // An edited background rebuilds too
            string bgp = Path.Combine(a, "current", WorldCache.BgFile);
            byte[] bb = File.ReadAllBytes(bgp); bb[bb.Length / 3] ^= 1; File.WriteAllBytes(bgp, bb);
            lines.Clear();
            Check(WorldCache.Ensure(a, changed, null) == "built" && lines.Any(l => l.StartsWith("world: rebuild (tile hash)")), "world: an edited launcher background rebuilds");

            // v 3: an edited fill_lod.png rebuilds too
            string lp = Path.Combine(a, "current", WorldCache.LodFile);
            byte[] lbb = File.ReadAllBytes(lp); lbb[lbb.Length / 2] ^= 1; File.WriteAllBytes(lp, lbb);
            lines.Clear();
            Check(WorldCache.Ensure(a, changed, null) == "built" && lines.Any(l => l.StartsWith("world: rebuild (tile hash)")), "world: an edited fill_lod.png rebuilds");

            // a cache written by v 2 (the recipe port, ocean-recipe-20261220-2103, port 2) is rebuilt
            string jp = Path.Combine(a, "current", "world.json");
            File.WriteAllText(jp, File.ReadAllText(jp).Replace("\"v\": 4", "\"v\": 2").Replace(WorldCache.RecipeId, "ocean-recipe-20261220-2103").Replace("\"port\": 4", "\"port\": 2"));
            lines.Clear();
            Check(WorldCache.Ensure(a, changed, null) == "built" && lines.Any(l => l.StartsWith("world: rebuild (format)")), "world: a v 2 cache (the recipe's id and port) is rebuilt");
            // a cache written by v 3 (the stitched fill with holes, stitched-fill-20261221, port 3) is rebuilt
            File.WriteAllText(jp, File.ReadAllText(jp).Replace("\"v\": 4", "\"v\": 3").Replace(WorldCache.RecipeId, "stitched-fill-20261221").Replace("\"port\": 4", "\"port\": 3"));
            lines.Clear();
            Check(WorldCache.Ensure(a, changed, null) == "built" && lines.Any(l => l.StartsWith("world: rebuild (format)")), "world: a v 3 cache (the fill with holes) is rebuilt");

            // A read-only file left in old: the next build clears it and swaps
            Directory.CreateDirectory(Path.Combine(a, "old"));
            string roOld = Path.Combine(a, "old", "world.json");
            File.WriteAllText(roOld, "x"); File.SetAttributes(roOld, FileAttributes.ReadOnly);
            File.WriteAllText(jp, File.ReadAllText(jp).Replace("\"v\": 4", "\"v\": 2"));
            Check(WorldCache.Ensure(a, changed, null) == "built" && !Directory.Exists(Path.Combine(a, "old")), "world write: a read-only file in old does not stop the build (S646b-4)");

            // build.tmp changed by someone else before the swap: no swap
            File.WriteAllText(jp, File.ReadAllText(jp).Replace("\"v\": 4", "\"v\": 2"));
            byte[] jbefore = File.ReadAllBytes(jp);
            WorldCache.TestBeforeSwap = t => { string f = Directory.GetFiles(t, "fill_c*_r*.png").First(); byte[] x = File.ReadAllBytes(f); x[x.Length - 20] ^= 1; File.WriteAllBytes(f, x); };
            try
            {
                Check(WorldCache.Ensure(a, changed, null) == "failed: build.tmp changed" && File.ReadAllBytes(jp).SequenceEqual(jbefore) && !Directory.Exists(Path.Combine(a, "build.tmp")),
                    "world write: a build.tmp changed before the swap is not swapped in, current kept");
            }
            finally { WorldCache.TestBeforeSwap = null; }

            // v 3 mutants: each fails the build and writes nothing
            string c = Path.Combine(tmp, "world-c");
            // one opaque fill pixel in the middle of Frontiers' rectangle (art 1450, 700)
            WorldCache.TestTouchFill = f => { f[(700 * WorldCache.ArtW + 1450) * 4 + 3] = 255; };
            try { Check(WorldCache.Ensure(c, src, null) == "failed: fill under maps" && !Directory.Exists(Path.Combine(c, "current")), "world build (mutant): one fill pixel inside a map fails the build"); }
            finally { WorldCache.TestTouchFill = null; }
            // one opaque pixel Rim art pixels inside KR1's left edge (v9: art 462 / (3396 / 2048) =
            // 278.6, + 2 = 280.6: pixel 281's centre 281.5 is the first past it; y 300)
            WorldCache.TestTouchFill = f => { f[(300 * WorldCache.ArtW + 281) * 4 + 3] = 255; };
            try { Check(WorldCache.Ensure(c, src, null) == "failed: fill under maps", "world build (mutant): a fill pixel just past the 2 px rim fails the build"); }
            finally { WorldCache.TestTouchFill = null; }
            // other art bytes (one byte of the embedded file changed): refused before decoding
            WorldCache.TestFillBytes = () => { byte[] x = WorldCache.FillBytesEmbedded(); x[x.Length / 2] ^= 1; return x; };
            try { Check(WorldCache.Ensure(c, src, null) == "failed: fill art" && !Directory.Exists(Path.Combine(c, "current")), "world build (mutant): changed fill art bytes fail the build"); }
            finally { WorldCache.TestFillBytes = null; }
            Check(WorldCache.DecodeFill(WorldCache.FillBytesEmbedded()).Length == 2048 * 2048 * 4, "world v9: the embedded art passes its file and pixel pins (GDI+ decodes the pinned pixels)");
            // the decode-back check reads the tiles as written: the alpha of tile c0 r0's pixel
            // (0, 0) flipped after encoding (signature, IHDR, IDAT head, zlib head, block head,
            // filter byte, R, G, B)
            WorldCache.TestTouchTiles = ts =>
            {
                var kv = ts.First(t => t.Key.C == 0 && t.Key.R == 0);
                kv.Value[8 + 25 + 8 + 2 + 5 + 4] ^= 1;
            };
            try
            {
                Check(WorldCache.Ensure(c, src, null) == "failed: tiles changed" && !Directory.Exists(Path.Combine(c, "current")),
                    "world build (mutant): a written tile pixel changed after encoding fails the build");
            }
            finally { WorldCache.TestTouchTiles = null; }
            // The decode-back check reads every tile, the last one too (tile c3 r3's
            // pixel (0, 0) is art (1536, 1536), past the canvas' first half)
            WorldCache.TestTouchTiles = ts =>
            {
                var kv = ts.First(t => t.Key.C == WorldCache.Cols - 1 && t.Key.R == WorldCache.Rows - 1);
                kv.Value[8 + 25 + 8 + 2 + 5 + 4] ^= 1;
            };
            try
            {
                Check(WorldCache.Ensure(c, src, null) == "failed: tiles changed" && !Directory.Exists(Path.Combine(c, "current")),
                    "world build (mutant): a written pixel of the last tile changed after encoding fails the build");
            }
            finally { WorldCache.TestTouchTiles = null; }
            // v 4 lists all 16 tiles: one left out of the cut (as v 3 left clear tiles out) fails as
            // "tiles missing", before the decode-back check
            WorldCache.TestTouchTiles = ts => ts.RemoveAll(t => t.Key.C == WorldCache.Cols - 1 && t.Key.R == WorldCache.Rows - 1);
            try
            {
                Check(WorldCache.Ensure(c, src, null) == "failed: tiles missing" && !Directory.Exists(Path.Combine(c, "current")),
                    "world build (mutant): a tile left out of the cut fails the build as tiles missing");
            }
            finally { WorldCache.TestTouchTiles = null; }
            // v 4: one composed world pixel not opaque (art 1000, 1000) fails the build before any tile
            WorldCache.TestTouchWorld = w => { w[(1000 * WorldCache.ArtW + 1000) * 4 + 3] = 254; };
            try
            {
                Check(WorldCache.Ensure(c, src, null) == "failed: world not opaque" && !Directory.Exists(Path.Combine(c, "current")),
                    "world build (mutant): a see-through pixel in the composed world fails the build");
            }
            finally { WorldCache.TestTouchWorld = null; }
            // see-through map edge pixels (as the real Frontiers and Origins frames have): v 3 keeps
            // the art's rim under them (no per-PC clearing) and builds
            var st = FakeWorldSources(tmp, "see", 0, true);
            Check(WorldCache.Ensure(Path.Combine(tmp, "world-see"), st, null) == "built", "world build: maps with see-through edge pixels build");
            WorldHomeBuildTests(tmp, lines);
            WorldTwoOfThreeRows(tmp, src, pin3, fullIx, lines);
            Log.Sink = null;
            Check(lines.All(l => l.IndexOf(tmp, StringComparison.OrdinalIgnoreCase) < 0 && l.IndexOf(Environment.UserName, StringComparison.OrdinalIgnoreCase) < 0),
                "world: no log line holds a path or the user name");
        }

        // ---------- M3 (0.0.2): the in-game world tiles from 2 of 3 games ----------
        // The all-three build in fullRoot (FakeWorldSources "full") as one line: its world key, then
        // one sha256 over every file the index lists (tiles in order, fill_lod, background).
        static string ThreeGamePin(string fullRoot)
        {
            string cur = Path.Combine(fullRoot, "current");
            var ix = WorldCache.ReadIndex(File.ReadAllBytes(Path.Combine(cur, "world.json")));
            var sb = new StringBuilder();
            foreach (var t in ix.Tiles.OrderBy(t => t.R).ThenBy(t => t.C)) sb.Append(WorldCache.TileFile(t.C, t.R)).Append('=').Append(HomeSha(File.ReadAllBytes(Path.Combine(cur, WorldCache.TileFile(t.C, t.R))))).Append('\n');
            sb.Append("lod=").Append(HomeSha(File.ReadAllBytes(Path.Combine(cur, WorldCache.LodFile)))).Append('\n');
            sb.Append("bg=").Append(HomeSha(File.ReadAllBytes(Path.Combine(cur, WorldCache.BgFile)))).Append('\n');
            return ix.WorldKey + " " + HomeSha(Encoding.ASCII.GetBytes(sb.ToString()));
        }
        // From HEAD 95d70927's builder (before M3) on the same synthetic art: the all-three path must
        // stay byte-identical (key, 16 tiles, fill_lod and background).
        const string ThreeGamePinWant = "18d8f470d27d4651dd46ab58d2b33f04d867b6ed4dc5912de00d9c34b68b26af 4000d4fc704a9d883b7abf69d8e501b85e45ec1d2150c60e294e43d61b005f0f";

        static void WorldTwoOfThreeRows(string tmp, Dictionary<string, WorldSource> full, string pin, WorldCache.Index fullIx, List<string> lines)
        {
            Console.WriteLine("  world build pin (all three): " + pin);
            Check(pin == ThreeGamePinWant, "world 2of3: the all-three key, tiles, fill_lod and background are byte-identical to before M3 (" + pin + ")");
            if (fullIx == null) return;
            int aw = WorldCache.ArtW;
            byte[] fa0 = WorldCache.DecodeFill(WorldCache.FillBytesEmbedded());
            byte[] strip = { 74, 146, 138 };   // RGB: the 2 of 3 sea strip
            // the fill over the strip colour at art (x, y), RGB, as the tiles hold it
            Func<int, int, string> fillAt = (x, y) =>
            {
                int i = (y * aw + x) * 4, fal = fa0[i + 3];
                var c = new int[3];
                for (int ch = 0; ch < 3; ch++) c[ch] = (int)Math.Round((fa0[i + 2 - ch] * fal + strip[ch] * (255 - fal)) / 255.0, MidpointRounding.ToEven);
                return c[0] + "," + c[1] + "," + c[2];
            };
            foreach (var missing in new[] { "kro", "krf" })
            {
                var set = new Dictionary<string, WorldSource>(full);
                set.Remove(missing);
                string root = Path.Combine(tmp, "world-2of3-" + missing), key;
                lines.Clear();
                string res = WorldCache.Ensure(root, set, null, out key);
                Check(res == "built" && key != null, "world 2of3: KR1 without " + missing + " builds the game's tiles (" + res + ")");
                if (res != "built") continue;
                string cur = Path.Combine(root, "current");
                var ix = WorldCache.ReadIndex(File.ReadAllBytes(Path.Combine(cur, "world.json")));
                Check(ix.Keys[missing] == WorldCache.AbsentKey && ix.Keys.Count == 4 && ix.Tiles.Count == 16 && WorldCache.CheckCurrent(cur, ix.WorldKey) == null,
                    "world 2of3: world.json keeps the v 4 shape, " + missing + "'s key is " + WorldCache.AbsentKey.Substring(0, 8) + "…, ReadIndex and CheckCurrent accept it");
                bool sameOwned = true;
                foreach (var g in WorldRecipe.Games) if (g != missing && ix.Keys[g] != fullIx.Keys[g]) sameOwned = false;
                Check(sameOwned && ix.Keys["fill"] == fullIx.Keys["fill"] && ix.WorldKey != fullIx.WorldKey,
                    "world 2of3: the owned games' keys are the all-three build's; the world key differs (a later install rebuilds)");
                Check(lines.Contains("world: tile pixels outside this PC's maps that are not the fill: 0") && lines.Contains("world: background pixels outside this PC's maps that are not the fill: 0"),
                    "world 2of3: zero pixels outside the owned maps differ from the fill, in the tiles and the background");
                // the tiles back together: the absent game's own land is fill art there, never its map
                var w = new byte[aw * aw * 4];
                foreach (var t in ix.Tiles)
                {
                    byte[] rgba = DecodeRgba(File.ReadAllBytes(Path.Combine(cur, WorldCache.TileFile(t.C, t.R))), t.W, t.H);
                    for (int y = 0; y < t.H; y++) Buffer.BlockCopy(rgba, y * t.W * 4, w, ((t.R * 512 + y) * aw + t.C * 512) * 4, t.W * 4);
                }
                Func<int, int, string> wq = (x, y) => w[(y * aw + x) * 4] + "," + w[(y * aw + x) * 4 + 1] + "," + w[(y * aw + x) * 4 + 2];
                // (500, 400) KR1 land; (600, 1700) Origins land; (1700, 1000) Frontiers sea (as WorldBuildTests)
                int[] gone = missing == "kro" ? new[] { 600, 1700 } : new[] { 1700, 1000 };
                int[] kept = missing == "kro" ? new[] { 1700, 1000 } : new[] { 600, 1700 };
                string keptWant = missing == "kro" ? "122,192,200" : "140,90,40";
                Check(wq(500, 400) == "140,90,40" && wq(kept[0], kept[1]) == keptWant && wq(gone[0], gone[1]) == fillAt(gone[0], gone[1]),
                    "world 2of3: KR1 and the owned game are in the tiles, " + missing + "'s rectangle is the fill (" + wq(500, 400) + " " + wq(kept[0], kept[1]) + " " + wq(gone[0], gone[1]) + ")");
                Check(WorldCache.Ensure(root, set, null) == "ok", "world 2of3: a second start with the same two games says ok");
                // the third game installed later: another key, so it rebuilds with all three
                Check(WorldCache.Ensure(root, full, null) == "built", "world 2of3: installing " + missing + " later rebuilds with all three");
            }
            // mutant seam: an art pixel inside the absent Origins' rectangle changed after the compose
            {
                var set = new Dictionary<string, WorldSource>(full);
                set.Remove("kro");
                string root = Path.Combine(tmp, "world-2of3-leak");
                WorldCache.TestTouchWorld = wd => { int i = (1700 * WorldCache.ArtW + 600) * 4; wd[i] = (byte)(wd[i] ^ 0x55); };
                try
                {
                    Check(WorldCache.Ensure(root, set, null) == "failed: unowned pixels" && !Directory.Exists(Path.Combine(root, "current")),
                        "world 2of3 (mutant): a pixel outside the owned maps that isn't the fill fails the build");
                }
                finally { WorldCache.TestTouchWorld = null; }
            }
            // the same leak counted directly, and a compose of two maps with some = false refuses
            {
                var art = WorldCache.ReadArt(full);
                byte[] fill = WorldCache.DecodeFill(WorldCache.FillBytesEmbedded());
                var maps2 = new Dictionary<string, byte[]> { { "kr1", art.Maps["kr1"] }, { "krf", art.Maps["krf"] } };
                byte[] fk;
                byte[] w2 = WorldCache.ComposeWorld(fill, maps2, true, out fk);
                var owned = new List<string> { "kr1", "krf" };
                long l0 = WorldCache.UnownedArtPixels(w2, fill, owned);
                w2[(1700 * aw + 600) * 4 + 1] ^= 1;
                long l1 = WorldCache.UnownedArtPixels(w2, fill, owned);
                long l3 = WorldCache.UnownedArtPixels(w2, fill, new List<string> { "kr1", "krf", "kro" });
                Check(l0 == 0 && l1 == 1 && l3 == 0, "world 2of3: UnownedArtPixels counts a changed pixel outside the owned maps, not one inside (" + l0 + " " + l1 + " " + l3 + ")");
                string why = null;
                try { WorldCache.ComposeWorld(fill, maps2, false, out fk); } catch (WorldFail f) { why = f.Reason; }
                Check(why == "world compose", "world 2of3: the all-three compose (some = false) refuses two maps");
            }
        }

        // ---------- the home map (world\home): fast rows ----------
        static string HomeSha(byte[] b) { using (var h = System.Security.Cryptography.SHA256.Create()) return string.Concat(h.ComputeHash(b).Select(x => x.ToString("x2"))); }
        static readonly string[][] HomeSets =
        {
            new[] { "kr1", "krf", "kro" }, new[] { "krf", "kro" }, new[] { "kr1", "kro" }, new[] { "kr1", "krf" },
            new[] { "kr1" }, new[] { "krf" }, new[] { "kro" },
        };

        static void WorldHomeMapTests(string tmp)
        {
            // Lanczos-3: the kernel, identity at scale 1, a flat colour stays flat, and the window is
            // widened when shrinking (a 1 px checkerboard averages out instead of aliasing)
            Check(WorldCache.LanczosKernel(0) == 1 && Math.Abs(WorldCache.LanczosKernel(1)) < 1e-12 && Math.Abs(WorldCache.LanczosKernel(2)) < 1e-12 &&
                  WorldCache.LanczosKernel(3) == 0 && WorldCache.LanczosKernel(-3.5) == 0 && WorldCache.LanczosKernel(.5) > .6 && WorldCache.LanczosKernel(1.5) < 0,
                "world home: Lanczos-3 kernel (1 at 0, 0 at the integers and past 3, negative lobe at 1.5)");
            {
                var rnd = new byte[37 * 23 * 3];
                for (int i = 0; i < rnd.Length; i++) rnd[i] = (byte)(i * 31 + (i >> 3));
                Check(WorldCache.Lanczos3(rnd, 37, 23, 37, 23).SequenceEqual(rnd), "world home: Lanczos-3 at scale 1 gives the same pixels");
                var flat = new byte[300 * 200 * 3];
                for (int i = 0; i < flat.Length; i += 3) { flat[i] = 77; flat[i + 1] = 150; flat[i + 2] = 201; }
                byte[] fo = WorldCache.Lanczos3(flat, 300, 200, 128, 90);
                bool same = fo.Length == 128 * 90 * 3;
                for (int i = 0; same && i < fo.Length; i += 3) same = fo[i] == 77 && fo[i + 1] == 150 && fo[i + 2] == 201;
                Check(same, "world home: Lanczos-3 keeps a flat colour flat when shrinking (weights sum to 1)");
                var chk = new byte[3396 * 8 * 3];
                for (int y = 0; y < 8; y++) for (int x = 0; x < 3396; x++) for (int c = 0; c < 3; c++) chk[(y * 3396 + x) * 3 + c] = (byte)(((x + y) & 1) == 0 ? 0 : 255);
                byte[] co = WorldCache.Lanczos3(chk, 3396, 8, 1440, 8);
                int lo = 255, hi = 0;
                for (int x = 4; x < 1436; x++) { int v = co[(4 * 1440 + x) * 3]; lo = Math.Min(lo, v); hi = Math.Max(hi, v); }
                Check(lo >= 107 && hi <= 148, "world home: Lanczos-3 3396 -> 1440 widens its window (a 1 px checkerboard gives " + lo + ".." + hi + ", near 127)");
            }

            // The overview is the in-game square itself (same 1:1 aspect as world_full),
            // so one CSS matrix places both; no wing, no added terrain
            Check(WorldCache.OverviewSide == 1440 && WorldRecipe.W == 3396 && WorldRecipe.H == 3396,
                "world home: the overview is the 3396 x 3396 world square at 1440 x 1440 (same aspect as world_full)");

            // home.json: what the writer writes reads back for every set of games; hostile edits are refused
            var hk = new Dictionary<string, string> { { "kr1", new string('a', 64) }, { "krf", new string('b', 64) }, { "kro", new string('c', 64) }, { "fill", new string('7', 64) } };
            var ovT = new WorldTile { W = 1440, H = 1440, Bytes = WorldPng.FileSize(1440, 1440), Sha256 = new string('d', 64) };
            var fuT = new WorldTile { W = 3396, H = 3396, Bytes = WorldPng.FileSize(3396, 3396), Sha256 = new string('e', 64) };
            string hKey = new string('4', 64);
            foreach (var set in HomeSets)
            {
                var ix = WorldCache.ReadHome(Encoding.ASCII.GetBytes(WorldCache.HomeIndexText(hKey, set, hk, ovT, fuT)));
                Check(ix.Owned.SequenceEqual(set) && ix.Key == hKey && ix.Overview.Sha256 == ovT.Sha256 && ix.Full.Sha256 == fuT.Sha256 &&
                      ix.Overview.Bytes == ovT.Bytes && ix.Full.Bytes == fuT.Bytes && ix.Keys.Count == set.Length + 1 && set.All(g => ix.Keys[g] == hk[g]),
                    "world home: home.json reads back (" + string.Join(",", set) + ")");
            }
            Func<string, string> homeWhy = t => { try { WorldCache.ReadHome(Encoding.ASCII.GetBytes(t)); return null; } catch (WorldFail f) { return f.Reason; } };
            string good = WorldCache.HomeIndexText(hKey, new[] { "kr1", "kro" }, hk, ovT, fuT);
            Check(homeWhy(good) == null && good.Contains("\"owned\": [\"kr1\", \"kro\"]") && !good.Contains("wing") && !good.Contains(new string('b', 64)),
                "world home: (fixture) the index of KR1 and Origins has no Frontiers key and no wing");
            {
                string wideWhy = null;
                try { WorldCache.HomeIndexText(hKey, new[] { "kr1", "kro" }, hk, new WorldTile { W = 2560, H = 1440, Bytes = WorldPng.FileSize(2560, 1440), Sha256 = ovT.Sha256 }, fuT); }
                catch (WorldFail f) { wideWhy = f.Reason; }
                Check(wideWhy == "tile size", "world home: the writer refuses the retired 2560 x 1440 winged overview (" + wideWhy + ")");
            }
            var edits = new[]
            {
                new[] { "\"owned\": [\"kr1\", \"kro\"]", "\"owned\": [\"kro\", \"kr1\"]", "games", "out of order" },
                new[] { "\"owned\": [\"kr1\", \"kro\"]", "\"owned\": [\"kr1\", \"kr1\"]", "games", "twice" },
                new[] { "\"owned\": [\"kr1\", \"kro\"]", "\"owned\": [\"kr1\", \"kr2\"]", "games", "an unknown game" },
                new[] { "\"owned\": [\"kr1\", \"kro\"]", "\"owned\": []", "games", "none" },
                new[] { "\"owned\": [\"kr1\", \"kro\"]", "\"owned\": [\"kr1\", \"krf\", \"kro\", \"kro\"]", "games", "four" },
                new[] { "\"kro\": \"" + new string('c', 64) + "\", ", "", "json schema", "a key missing" },
                new[] { "\"fill\":", "\"krf\": \"" + new string('b', 64) + "\", \"fill\":", "json schema", "a key of a game not owned" },
                new[] { "\"fill\": \"" + new string('7', 64) + "\"}", "\"fill\": \"" + new string('7', 64) + "\", \"wing\": \"none\"}", "json schema", "the retired wing key" },
                new[] { "\"w\": 1440", "\"w\": 2560", "tile size", "an overview 2560 wide (the retired wing size)" },
                new[] { "\"h\": 3396", "\"h\": 3395", "tile size", "a full map 3395 high" },
                new[] { "rally-world-home", "rally-world-fill", "format", "another format" },
                new[] { "\"v\": 1,", "\"v\": 2,", "format", "another version" },
                new[] { "\"home_key\":", "\"x\": 1, \"home_key\":", "json schema", "an extra key" },
            };
            foreach (var e in edits)
            {
                string t = good.Replace(e[0], e[1]);
                string why = homeWhy(t);
                Check(t != good && why == e[2], "world home: home.json with " + e[3] + " is refused (" + why + ")");
            }
            {
                var k3 = WorldCache.HomeKey(new[] { "kr1", "krf", "kro" }, hk);
                var k2 = WorldCache.HomeKey(new[] { "kr1", "kro" }, hk);
                var hk2 = new Dictionary<string, string>(hk); hk2["krf"] = new string('f', 64);
                var hk3 = new Dictionary<string, string>(hk); hk3["fill"] = new string('8', 64);
                Check(k3 != k2 && k3 != WorldCache.WorldKey(hk) && WorldCache.HomeKey(new[] { "kr1", "kro" }, hk2) == k2 &&
                      WorldCache.HomeKey(new[] { "kr1", "krf", "kro" }, hk2) != k3 && WorldCache.HomeKey(new[] { "kr1", "kro" }, hk3) != k2,
                    "world home: the home key changes with the games on this PC and the fill, and only owned games' art keys count");
            }

            // the unowned-pixel gate: outside every owned rectangle the picture must be the fill canvas
            {
                int W = WorldRecipe.W, H = WorldRecipe.H;
                var fc = new byte[W * H * 4];
                for (int i = 0; i < fc.Length; i++) fc[i] = (byte)(i * 13 + (i >> 11));
                var full = new byte[W * H * 3];
                for (int i = 0; i < W * H; i++) { full[i * 3] = fc[i * 4]; full[i * 3 + 1] = fc[i * 4 + 1]; full[i * 3 + 2] = fc[i * 4 + 2]; }
                Func<int, int, string[], long> leak = (x, y, own) =>
                {
                    int i = (y * W + x) * 3; byte keep = full[i];
                    full[i] ^= 0x40;
                    long n = WorldCache.UnownedPixels(full, fc, own);
                    full[i] = keep;
                    return n;
                };
                Check(WorldCache.UnownedPixels(full, fc, new[] { "kr1" }) == 0, "world home: (fixture) the fill canvas itself has no unowned pixel");
                // canvas (2476, 960) Frontiers only; (2000, 900) KR1 and Frontiers; (600, 2816) Origins; (100, 1500) no map
                Check(leak(2476, 960, new[] { "kr1" }) == 1 && leak(2476, 960, new[] { "kr1", "kro" }) == 1 && leak(2476, 960, new[] { "krf" }) == 0,
                    "world home: a changed pixel in Frontiers' rectangle counts unless Frontiers is owned");
                Check(leak(2000, 900, new[] { "kr1" }) == 0 && leak(2000, 900, new[] { "krf" }) == 0 && leak(2000, 900, new[] { "kro" }) == 1,
                    "world home: in the KR1 / Frontiers overlap a pixel is fine when either is owned, counted when neither is");
                Check(leak(600, 2816, new[] { "kr1", "krf", "kro" }) == 0 && leak(600, 2816, new[] { "kr1", "krf" }) == 1,
                    "world home: a changed pixel in Origins' rectangle counts unless Origins is owned");
                Check(leak(100, 1500, new[] { "kr1", "krf", "kro" }) == 1, "world home: outside every map a pixel must be the fill even with all three games");
            }

            WorldHomeViewTests();
            WorldHomeNoGameRows(tmp);
            WorldHomePublishRows(tmp);
        }

        static void WorldHomeViewTests()
        {
            const string host = "art.launcher.example";
            Func<string, object> mb = g => "map:" + g;
            Func<string, bool> two = g => g != "krf";
            var v = new WorldView();
            Func<Dictionary<string, object>, string> ow = i =>
            {
                var o = (Dictionary<string, object>)i["owned"]; var m = (Dictionary<string, object>)i["maps"];
                return string.Join(" ", WorldRecipe.Games.Select(g => g + "=" + ((bool)o[g] ? "1" : "0") + ":" + (m[g] == null ? "-" : (string)m[g])));
            };
            var i0 = v.Info(host, two, mb);
            Check(i0["overview"] == null && i0["full"] == null && !i0.ContainsKey("wing") && i0["background"] == null && ow(i0) == "kr1=1:map:kr1 krf=0:- kro=1:map:kro",
                "world home view: before a home map, owned is the games found and maps only theirs (" + ow(i0) + ")");
            string hk = new string('3', 64);
            v.End("not all games", null, new HomeMap { Key = hk, Owned = new[] { "kr1", "kro" } });
            var i1 = v.Info(host, two, mb);
            Check((string)i1["overview"] == "https://art.launcher.example/world/world_overview.png?k=3333333333333333" &&
                  (string)i1["full"] == "https://art.launcher.example/world/world_full.png?k=3333333333333333" && i1["background"] == null && ow(i1) == "kr1=1:map:kr1 krf=0:- kro=1:map:kro",
                "world home view: a published home map of KR1 and Origins: its two URLs, no old background, Frontiers misted (" + i1["overview"] + ")");
            v.End("ok", new string('1', 64), new HomeMap { Key = hk, Owned = new[] { "kr1" } });
            var i2 = v.Info(host, g => true, mb);
            Check(ow(i2) == "kr1=1:map:kr1 krf=0:- kro=0:-" && i2["background"] != null,
                "world home view: owned follows the published picture, not the games found (" + ow(i2) + ")");
            var i3 = v.Info(host, g => true);
            Check(ow(i3) == "kr1=1:- krf=0:- kro=0:-" && i3.ContainsKey("overview"), "world home view: the two-argument Info has the same keys, no map frames");
            v.End("ok", new string('1', 64));
            Check(v.Info(host, g => true)["overview"] == null, "world home view: an end with no home map clears the URLs");
            Check(WorldHome.HomeUrl(host, WorldHome.Name, hk) == null && WorldHome.HomeUrl(host, "../x.png", hk) == null && WorldHome.OverviewName == "world_overview.png" && WorldHome.FullName == "world_full.png",
                "world home view: HomeUrl serves only the two fixed names");
        }

        // EnsureHome with no game: nothing built, world\home (only its three names) removed under the lock
        static void WorldHomeNoGameRows(string tmp)
        {
            var none = new Dictionary<string, WorldSource>();
            Func<string, string> hm = r => Path.Combine(r, WorldCache.HomeDir);
            Action<string> plantH = r =>
            {
                Directory.CreateDirectory(hm(r));
                foreach (var n in new[] { WorldCache.HomeIndex, WorldCache.OverviewFile, WorldCache.FullFile }) File.WriteAllText(Path.Combine(hm(r), n), "x");
            };
            {
                string r = Path.Combine(tmp, "hng-empty"), hv = "x", hv2 = "x";
                Check(WorldCache.EnsureHome(r, none, null, out hv) == "no games" && hv == null && WorldCache.EnsureHome(r, null, null, out hv2) == "no games" && hv2 == null && !Directory.Exists(r),
                    "world home: no game on this PC builds nothing and makes no world folder");
            }
            {
                string r = Path.Combine(tmp, "hng-a"), hv;
                plantH(r);
                Directory.CreateDirectory(Path.Combine(r, "current"));
                File.WriteAllText(Path.Combine(r, "current", "world.json"), "cur");
                File.WriteAllText(Path.Combine(r, "keep.txt"), "keep");
                string res = WorldCache.EnsureHome(r, none, null, out hv);
                Check(res == "no games" && !Directory.Exists(hm(r)) && File.ReadAllText(Path.Combine(r, "current", "world.json")) == "cur" && File.ReadAllText(Path.Combine(r, "keep.txt")) == "keep",
                    "world home: no game removes world\\home and nothing else (" + res + ")");
            }
            {
                string r = Path.Combine(tmp, "hng-x"), hv;
                plantH(r);
                File.WriteAllText(Path.Combine(hm(r), "notes.txt"), "mine");
                WorldCache.EnsureHome(r, none, null, out hv);
                Check(File.ReadAllText(Path.Combine(hm(r), "notes.txt")) == "mine" && File.Exists(Path.Combine(hm(r), WorldCache.FullFile)),
                    "world home: an unknown file in world\\home stops the removal before any delete");
            }
            {
                string r = Path.Combine(tmp, "hng-busy"), hv;
                plantH(r);
                using (HoldLock(r)) WorldCache.EnsureHome(r, none, null, out hv);
                Check(File.Exists(Path.Combine(hm(r), WorldCache.HomeIndex)) && File.Exists(Path.Combine(hm(r), WorldCache.OverviewFile)),
                    "world home: while another launcher holds the cache, world\\home stays");
            }
            {
                string r = Path.Combine(tmp, "hng-j"), target = Path.Combine(tmp, "hng-j-target"), hv;
                Directory.CreateDirectory(r); Directory.CreateDirectory(target);
                File.WriteAllText(Path.Combine(target, WorldCache.FullFile), "canary");
                bool made = Junction(hm(r), target);
                WorldCache.EnsureHome(r, none, null, out hv);
                Check(made && File.ReadAllText(Path.Combine(target, WorldCache.FullFile)) == "canary" && Directory.Exists(hm(r)),
                    "world home: a junction at world\\home is refused, its target untouched");
            }
            {
                // a junction at home.tmp: a build with one game is refused before it writes anything
                var one = FakeWorldSources(tmp, "hng-one", 0); one.Remove("krf"); one.Remove("kro");
                string r = Path.Combine(tmp, "hng-jt"), target = Path.Combine(tmp, "hng-jt-target"), hv;
                Directory.CreateDirectory(r); Directory.CreateDirectory(target);
                File.WriteAllText(Path.Combine(target, WorldCache.HomeIndex), "canary");
                bool made = Junction(Path.Combine(r, WorldCache.HomeTmp), target);
                string res = WorldCache.EnsureHome(r, one, null, out hv);
                Check(made && res == "failed: link in cache path" && hv == null && File.ReadAllText(Path.Combine(target, WorldCache.HomeIndex)) == "canary" &&
                      Directory.GetFileSystemEntries(target).Length == 1, "world home: a junction at home.tmp is refused, its target untouched (" + res + ")");
            }
            // the source: the removal only through ClearDir under TakeLock; Launcher.cs runs the home
            // step after the world step's withdraw and hands its map to End
            {
                string srcDir = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "..", "..", "src"));
                Func<string, string> read = n => File.ReadAllText(Path.Combine(srcDir, n)).Replace("\r\n", "\n");
                string wc = read("WorldCache.cs"), wh = read("WorldHome.cs"), la = read("Launcher.cs");
                int w0 = wc.IndexOf("static void WithdrawHomeCache(string root)", StringComparison.Ordinal), w1 = w0 < 0 ? -1 : wc.IndexOf("\n        }\n", w0, StringComparison.Ordinal);
                string body = w0 < 0 || w1 < 0 ? "" : wc.Substring(w0, w1 - w0);
                Check(body.Contains("TakeLock(root)") && body.Contains("using (held) { NoLinks(root); ClearDir(home); }") && !body.Contains("Directory.Delete") && !body.Contains("File.Delete"),
                    "world home source: WithdrawHomeCache removes world\\home only through ClearDir, under TakeLock, links refused first (S701-1)");
                int p0 = wh.IndexOf("public static HomeMap PublishHome(", StringComparison.Ordinal), p1 = p0 < 0 ? -1 : wh.IndexOf("\n        }\n", p0, StringComparison.Ordinal);
                string pb = p0 < 0 || p1 < 0 ? "" : wh.Substring(p0, p1 - p0);
                Check(pb.Contains("if (!Directory.Exists(worldRoot))") && pb.Contains("IDisposable held = WorldCache.TakeLock(worldRoot);") && wh.Contains("CopyIn(d, dir, OverviewName, OverviewTmp,") && wh.Contains("CopyIn(d, dir, FullName, FullTmp,"),
                    "world home source: PublishHome takes the builder lock and copies both pictures through CopyIn's handles");
                int wd = la.IndexOf("WorldHome.Withdraw(WorldCache.DefaultRoot, AppInfo.ArtDir, out whyGone);", StringComparison.Ordinal);
                int eh = la.IndexOf("WorldCache.EnsureHome(WorldCache.DefaultRoot, sources, step, out homeVerified)", StringComparison.Ordinal);
                int nh = la.IndexOf("else if (homeState == \"no games\")\n                {\n                    string whyHomeGone;\n                    WorldHome.WithdrawHome(WorldCache.DefaultRoot, AppInfo.ArtDir, out whyHomeGone);", StringComparison.Ordinal);
                int fh = la.IndexOf("if (home == null && homeState != \"no games\")\n                {\n                    string whyHomeStale;\n                    WorldHome.WithdrawHome(WorldCache.DefaultRoot, AppInfo.ArtDir, out whyHomeStale);", StringComparison.Ordinal);
                int en = la.IndexOf("_world.End(state, bgKey, home);", StringComparison.Ordinal);
                Check(wd > 0 && eh > wd && nh > eh && fh > nh && en > fh && la.Contains("homeState == \"ok\" || homeState == \"built\"") && la.Contains("}, MapBgInfo);"),
                    "world home source: Launcher.cs builds the home map after the world step, withdraws it with no game or a failed build or copy (S701-2), and ends with it");
            }
        }

        // PublishHome / WithdrawHome: the S648 copy rules for the two home pictures
        static void WorldHomePublishRows(string tmp)
        {
            var hk = new Dictionary<string, string> { { "kr1", new string('a', 64) }, { "krf", new string('b', 64) }, { "kro", new string('c', 64) }, { "fill", new string('7', 64) } };
            var ovr = new byte[1440 * 1440 * 4];
            for (int i = 0; i < ovr.Length; i++) ovr[i] = (byte)(i % 4 == 3 ? 255 : i * 5);
            byte[] ovA = WorldPng.Encode(ovr, 1440, 1440);
            ovr[0] ^= 0xff;
            byte[] ovB = WorldPng.Encode(ovr, 1440, 1440);
            ovr = null;
            var fur = new byte[3396 * 3396 * 4];
            for (int i = 0; i < fur.Length; i++) fur[i] = (byte)(i % 4 == 3 ? 255 : i * 3);
            byte[] fuA = WorldPng.Encode(fur, 3396, 3396);
            fur[0] ^= 0xff;
            byte[] fuB = WorldPng.Encode(fur, 3396, 3396);
            fur = null;
            string keyA = new string('5', 64), keyB = new string('6', 64);
            string[] owned = { "kr1", "kro" };
            string root = Path.Combine(tmp, "hp-world"), art = Path.Combine(tmp, "hp-art");
            string home = Path.Combine(root, WorldCache.HomeDir);
            Func<byte[], int, int, WorldTile> tileOf = (b, w, h) => new WorldTile { W = w, H = h, Bytes = WorldPng.FileSize(w, h), Sha256 = HomeSha(b) };
            // listOv / listFu: what home.json lists (normally the files' own hashes)
            Action<string, byte[], byte[], byte[], byte[]> plant = (key, ov, fu, listOv, listFu) =>
            {
                Directory.CreateDirectory(home);
                File.WriteAllText(Path.Combine(home, WorldCache.HomeIndex), WorldCache.HomeIndexText(key, owned, hk, tileOf(listOv, 1440, 1440), tileOf(listFu, 3396, 3396)), Encoding.ASCII);
                foreach (var one in new[] { new KeyValuePair<string, byte[]>(WorldCache.OverviewFile, ov), new KeyValuePair<string, byte[]>(WorldCache.FullFile, fu) })
                {
                    string p = Path.Combine(home, one.Key);
                    if (File.Exists(p)) File.Delete(p);
                    File.WriteAllBytes(p, one.Value);
                }
            };
            Func<string, byte[], byte[], string> tok = (key, ov, fu) => WorldCache.Verified(key, WorldCache.HomeFilesSha(HomeSha(ov), HomeSha(fu)));
            Func<string, string> ovOf = a => Path.Combine(a, WorldHome.Folder, WorldHome.OverviewName);
            Func<string, string> fuOf = a => Path.Combine(a, WorldHome.Folder, WorldHome.FullName);
            Func<string, byte[], byte[], bool> has = (a, ov, fu) => File.Exists(ovOf(a)) && File.Exists(fuOf(a)) && File.ReadAllBytes(ovOf(a)).SequenceEqual(ov) && File.ReadAllBytes(fuOf(a)).SequenceEqual(fu);
            string why = null;

            plant(keyA, ovA, fuA, ovA, fuA);
            File.WriteAllText(Path.Combine(Directory.CreateDirectory(Path.Combine(art, WorldHome.Folder)).FullName, WorldHome.Name), "bgcanary");
            HomeMap m = WorldHome.PublishHome(root, art, tok(keyA, ovA, fuA), out why);
            Check(m != null && m.Key == keyA && m.Owned.SequenceEqual(owned) && has(art, ovA, fuA) && File.ReadAllText(Path.Combine(art, WorldHome.Folder, WorldHome.Name)) == "bgcanary",
                "world home publish: a verified home map's two pictures are copied (KR1 + Origins), the old background name untouched (" + why + ")");
            var past = new DateTime(2020, 1, 1, 0, 0, 0, DateTimeKind.Utc);
            File.SetLastWriteTimeUtc(ovOf(art), past); File.SetLastWriteTimeUtc(fuOf(art), past);
            Check(WorldHome.PublishHome(root, art, tok(keyA, ovA, fuA), out why) != null && File.GetLastWriteTimeUtc(ovOf(art)) == past && File.GetLastWriteTimeUtc(fuOf(art)) == past,
                "world home publish: the same verified pictures are not written again");
            plant(keyB, ovA, fuB, ovA, fuB);
            m = WorldHome.PublishHome(root, art, tok(keyB, ovA, fuB), out why);
            Check(m != null && m.Key == keyB && has(art, ovA, fuB) && File.GetLastWriteTimeUtc(ovOf(art)) == past && !File.Exists(fuOf(art).Replace(".png", ".tmp")),
                "world home publish: a rebuild replaces only the changed picture, no temp left");
            Check(WorldHome.PublishHome(root, art, tok(keyA, ovA, fuB), out why) == null && why == "keys changed" && has(art, ovA, fuB),
                "world home publish: another key than the check verified is refused (" + why + ")");
            Check(WorldHome.PublishHome(root, art, tok(keyB, ovB, fuB), out why) == null && why == "background changed" && has(art, ovA, fuB),
                "world home publish: the same key with other picture hashes is refused (" + why + ")");
            Check(WorldHome.PublishHome(root, art, null, out why) == null && why == "keys changed" && WorldHome.PublishHome(root, art, keyB, out why) == null && why == "keys changed",
                "world home publish: no token, or a key with no hash, is refused");
            WorldHome.PublishHome(root, art, WorldCache.Verified(keyB, new string('0', 64)), out why);
            Check(why == "background changed" && WorldHome.PublishHome(root, art, WorldCache.Verified(keyB, WorldCache.HomeFilesSha(HomeSha(fuB), HomeSha(ovA))), out why) == null && why == "background changed",
                "world home publish: the two hashes swapped are another token (" + why + ")");
            // tampered sources: refused, the copy keeps the last verified bytes
            {
                var t = (byte[])fuA.Clone(); t[t.Length / 2] ^= 1;
                plant(keyA, ovA, t, ovA, fuA);
                Check(WorldHome.PublishHome(root, art, tok(keyA, ovA, fuA), out why) == null && why == "tile hash" && has(art, ovA, fuB),
                    "world home publish: a full map with the wrong sha256 is refused, the copy untouched (" + why + ")");
                plant(keyA, ovA, fuA.Concat(new byte[] { 0 }).ToArray(), ovA, fuA);
                Check(WorldHome.PublishHome(root, art, tok(keyA, ovA, fuA), out why) == null && why == "tile size" && has(art, ovA, fuB),
                    "world home publish: a full map of the wrong size is refused (" + why + ")");
                var notPng = new byte[WorldPng.FileSize(1440, 1440)];
                plant(keyA, notPng, fuA, notPng, fuA);
                Check(WorldHome.PublishHome(root, art, tok(keyA, notPng, fuA), out why) == null && why == "not a png" && has(art, ovA, fuB),
                    "world home publish: overview bytes that are not the PNG (listed hash and all) are refused (" + why + ")");
            }
            plant(keyA, ovA, fuA, ovA, fuA);
            string tA = tok(keyA, ovA, fuA);
            // links on the art side: refused, their targets untouched
            {
                string a2 = Path.Combine(tmp, "hp-art2"), target = Path.Combine(tmp, "hp-art2-target");
                Directory.CreateDirectory(a2); Directory.CreateDirectory(target);
                File.WriteAllText(Path.Combine(target, WorldHome.FullName), "canary");
                bool made = Junction(Path.Combine(a2, WorldHome.Folder), target);
                Check(made && WorldHome.PublishHome(root, a2, tA, out why) == null && File.ReadAllText(Path.Combine(target, WorldHome.FullName)) == "canary" && Directory.GetFileSystemEntries(target).Length == 1,
                    "world home publish: a junction at art\\world is refused, its target untouched (" + why + ")");
                string a3 = Path.Combine(tmp, "hp-art3"), canary = Path.Combine(tmp, "hp-canary.png");
                Directory.CreateDirectory(Path.Combine(a3, WorldHome.Folder));
                File.WriteAllText(canary, "canary");
                File.SetAttributes(canary, FileAttributes.ReadOnly);
                bool hl = CreateHardLinkW(fuOf(a3), canary, IntPtr.Zero);
                Check(hl && WorldHome.PublishHome(root, a3, tA, out why) == null && File.ReadAllText(canary) == "canary" && (File.GetAttributes(canary) & FileAttributes.ReadOnly) != 0,
                    "world home publish: a hard link at world_full.png is refused, its file and read-only flag untouched (" + why + ")");
                File.SetAttributes(canary, FileAttributes.Normal);
                string a4 = Path.Combine(tmp, "hp-art4"), c4 = Path.Combine(tmp, "hp-canary4.txt");
                Directory.CreateDirectory(Path.Combine(a4, WorldHome.Folder));
                File.WriteAllText(c4, "canary");
                bool tl = CreateHardLinkW(Path.Combine(a4, WorldHome.Folder, "world_overview.tmp"), c4, IntPtr.Zero);
                Check(tl && WorldHome.PublishHome(root, a4, tA, out why) == null && File.ReadAllText(c4) == "canary" && !File.Exists(ovOf(a4)),
                    "world home publish: a hard link at the overview's temp name is refused, its file untouched (" + why + ")");
            }
            // while the step runs, art\world can't be moved away
            {
                string a = Path.Combine(tmp, "hp-pin"), w = Path.Combine(a, WorldHome.Folder);
                bool wMoved = false;
                int ran = 0;
                WorldHome.TestBeforeWrite = () =>
                {
                    ran++;
                    try { Directory.Move(w, w + "-moved"); wMoved = true; }
                    catch (IOException) { } catch (UnauthorizedAccessException) { }
                };
                try { m = WorldHome.PublishHome(root, a, tA, out why); }
                finally { WorldHome.TestBeforeWrite = null; }
                Check(m != null && ran == 2 && !wMoved && has(a, ovA, fuA), "world home publish: art\\world can't be moved during either copy (" + ran + " copies)");
            }
            {
                string a = Path.Combine(tmp, "hp-busy");
                using (HoldLock(root)) m = WorldHome.PublishHome(root, a, tA, out why);
                Check(m == null && why == "busy" && !Directory.Exists(a), "world home publish: while a builder holds the cache nothing is copied (" + why + ")");
                string noRoot = Path.Combine(tmp, "hp-noworld"), a9 = Path.Combine(tmp, "hp-art9");
                Check(WorldHome.PublishHome(noRoot, a9, tA, out why) == null && why == "no cache" && !Directory.Exists(noRoot) && !Directory.Exists(a9),
                    "world home publish: no world folder: refused, nothing made (" + why + ")");
                var held = new System.Threading.ManualResetEvent(false);
                var holder = new System.Threading.Thread(() => { using (HoldLock(root)) { held.Set(); System.Threading.Thread.Sleep(500); } });
                holder.Start(); held.WaitOne();
                string a5 = Path.Combine(tmp, "hp-art5");
                HomeMap r5 = WorldHome.PublishHomeRetry(root, a5, tA, 20, 100);
                holder.Join();
                Check(r5 != null && has(a5, ovA, fuA), "world home publish: busy for 0.5 s, then a later try copies");
            }
            // WithdrawHome: the two pictures and their temps only; Withdraw leaves them
            {
                string a = Path.Combine(tmp, "hp-wd");
                Check(WorldHome.PublishHome(root, a, tA, out why) != null, "world home withdraw: (fixture) a home map to withdraw");
                string wdir = Path.Combine(a, WorldHome.Folder);
                File.WriteAllText(Path.Combine(wdir, "other.txt"), "keep");
                File.WriteAllText(Path.Combine(wdir, WorldHome.Name), "bg");
                File.WriteAllText(Path.Combine(wdir, "world_full.tmp"), "leftover");
                File.SetAttributes(fuOf(a), FileAttributes.ReadOnly);
                string whyW;
                Check(WorldHome.Withdraw(root, a, out whyW) && File.Exists(ovOf(a)) && File.Exists(fuOf(a)), "world home withdraw: the old background's Withdraw leaves the home map");
                File.WriteAllText(Path.Combine(wdir, WorldHome.Name), "bg");
                Check(WorldHome.WithdrawHome(root, a, out whyW) && !File.Exists(ovOf(a)) && !File.Exists(fuOf(a)) && !File.Exists(Path.Combine(wdir, "world_full.tmp")) &&
                      File.ReadAllText(Path.Combine(wdir, "other.txt")) == "keep" && File.ReadAllText(Path.Combine(wdir, WorldHome.Name)) == "bg",
                    "world home withdraw: removes both pictures (read-only too) and a temp, nothing else");
                Check(WorldHome.WithdrawHome(root, a, out whyW), "world home withdraw: again, nothing left, still true");
                Check(WorldHome.PublishHome(root, a, tA, out why) != null, "world home withdraw: (fixture) again");
                bool w;
                using (HoldLock(root)) w = WorldHome.WithdrawHome(root, a, out whyW);
                Check(!w && whyW == "busy" && has(a, ovA, fuA), "world home withdraw: while a builder holds the cache nothing is removed (" + whyW + ")");
                string noRoot = Path.Combine(tmp, "hp-wd-world");
                Check(WorldHome.WithdrawHome(noRoot, a, out whyW) && !File.Exists(fuOf(a)) && !Directory.Exists(noRoot), "world home withdraw: with no world folder it removes them and makes none");
                string aj = Path.Combine(tmp, "hp-wdj"), target = Path.Combine(tmp, "hp-wdj-target");
                Directory.CreateDirectory(aj); Directory.CreateDirectory(target);
                File.WriteAllText(Path.Combine(target, WorldHome.FullName), "canary");
                bool made = Junction(Path.Combine(aj, WorldHome.Folder), target);
                Check(made && !WorldHome.WithdrawHome(root, aj, out whyW) && File.ReadAllText(Path.Combine(target, WorldHome.FullName)) == "canary",
                    "world home withdraw: a junction at art\\world is refused, its target untouched");
            }
        }

        // ---------- --world: home map builds on synthetic art, every set of games ----------
        static void WorldHomeBuildTests(string tmp, List<string> lines)
        {
            var src = FakeWorldSources(tmp, "homeb", 0);
            Func<string[], Dictionary<string, WorldSource>> subset = gs => gs.ToDictionary(g => g, g => src[g]);
            byte[] fillArt = WorldCache.DecodeFill(WorldCache.FillBytesEmbedded());
            byte[] fc = WorldCache.FillOnCanvas(fillArt);
            int W = WorldRecipe.W, H = WorldRecipe.H;
            // samples: canvas (962, 700) KR1 only, land; (2476, 960) Frontiers only, land; (600, 2816) Origins land
            var at = new Dictionary<string, int[]> { { "kr1", new[] { 962, 700 } }, { "krf", new[] { 2476, 960 } }, { "kro", new[] { 600, 2816 } } };
            string strip = "27,29,34", land = "140,90,40";
            byte[] refFull = null;
            foreach (var set in HomeSets)
            {
                string name = string.Join("", set), root = Path.Combine(tmp, "homeb-" + name), hv;
                var sw = System.Diagnostics.Stopwatch.StartNew();
                lines.Clear();
                string res = WorldCache.EnsureHome(root, subset(set), null, out hv);
                Console.WriteLine("  home map build (" + name + "): " + res + " in " + sw.ElapsedMilliseconds + " ms");
                string home = Path.Combine(root, WorldCache.HomeDir);
                Check(res == "built" && lines.Contains("world: home map pixels outside this PC's maps that are not the fill: 0") && lines.Contains("world: home map fill pixels inside the maps past the rim: 0"),
                    "world home build (" + name + "): built, 0 fill under maps, 0 pixels outside the owned maps not the fill (" + res + ")");
                if (res != "built") continue;
                string[] files = Directory.GetFileSystemEntries(home).Select(Path.GetFileName).OrderBy(x => x, StringComparer.Ordinal).ToArray();
                Check(files.SequenceEqual(new[] { WorldCache.HomeIndex, WorldCache.FullFile, WorldCache.OverviewFile }) && !Directory.Exists(Path.Combine(root, "current")) &&
                      !Directory.Exists(Path.Combine(root, WorldCache.HomeTmp)) && !Directory.Exists(Path.Combine(root, WorldCache.HomeOld)),
                    "world home build (" + name + "): world\\home holds exactly home.json and the two pictures; no world\\current, no temp folders");
                var ix = WorldCache.ReadHome(File.ReadAllBytes(Path.Combine(home, WorldCache.HomeIndex)));
                byte[] fb = File.ReadAllBytes(Path.Combine(home, WorldCache.FullFile)), ob = File.ReadAllBytes(Path.Combine(home, WorldCache.OverviewFile));
                Check(ix.Owned.SequenceEqual(set) && hv == WorldCache.Verified(ix.Key, WorldCache.HomeFilesSha(HomeSha(ob), HomeSha(fb))) &&
                      fb.Length == WorldPng.FileSize(3396, 3396) && WorldPng.Valid(fb, 3396, 3396) && ob.Length == WorldPng.FileSize(1440, 1440) && WorldPng.Valid(ob, 1440, 1440) &&
                      ix.Full.Sha256 == HomeSha(fb) && ix.Overview.Sha256 == HomeSha(ob),
                    "world home build (" + name + "): home.json lists the games, the hashes; both PNGs pass the walk; the token is the key and both hashes");
                // GDI+ (not the builder's decoder): outside the owned rectangles every pixel is the fill canvas
                byte[] fr = DecodeRgba(fb, 3396, 3396);
                long outside = 0, differ = 0; bool opaque = true;
                for (int y = 0; y < H; y++)
                    for (int x = 0; x < W; x++)
                    {
                        int i = y * W + x;
                        if (fr[i * 4 + 3] != 255) opaque = false;
                        if (set.Any(g => WorldCache.Inside(g, x, y))) continue;
                        outside++;
                        if (fr[i * 4] != fc[i * 4 + 2] || fr[i * 4 + 1] != fc[i * 4 + 1] || fr[i * 4 + 2] != fc[i * 4]) differ++;
                    }
                Func<int, int, string> fq = (x, y) => fr[(y * W + x) * 4] + "," + fr[(y * W + x) * 4 + 1] + "," + fr[(y * W + x) * 4 + 2];
                string samples = string.Join(" ", WorldRecipe.Games.Select(g => g + "=" + fq(at[g][0], at[g][1])));
                Check(opaque && outside > 3000000 && differ == 0 && WorldRecipe.Games.All(g => fq(at[g][0], at[g][1]) == (set.Contains(g) ? land : strip)),
                    "world home build (" + name + "): world_full.png is opaque, owned maps in place, every pixel outside them the fill (" + outside + " px, " + differ + " differ; " + samples + ")");
                // the overview is the same square, nothing added: exactly Lanczos-3 of world_full (as decoded
                // by GDI+), and the overview's own samples (canvas x * 1440 / 3396: KR1 (962, 700) -> (408, 297);
                // Origins (600, 2816) -> (254, 1194)) owned land or the strip colour
                byte[] orr = DecodeRgba(ob, 1440, 1440);
                var fbgr = new byte[W * H * 3];
                for (int i = 0; i < W * H; i++) { fbgr[i * 3] = fr[i * 4 + 2]; fbgr[i * 3 + 1] = fr[i * 4 + 1]; fbgr[i * 3 + 2] = fr[i * 4]; }
                byte[] want = WorldCache.Lanczos3(fbgr, W, H, 1440, 1440);
                long od = 0; bool oOpaque = true;
                for (int i = 0; i < 1440 * 1440; i++)
                {
                    if (orr[i * 4 + 3] != 255) oOpaque = false;
                    if (orr[i * 4] != want[i * 3 + 2] || orr[i * 4 + 1] != want[i * 3 + 1] || orr[i * 4 + 2] != want[i * 3]) od++;
                }
                Func<int, int, string> oq = (x, y) => orr[(y * 1440 + x) * 4] + "," + orr[(y * 1440 + x) * 4 + 1] + "," + orr[(y * 1440 + x) * 4 + 2];
                Check(oOpaque && od == 0 && oq(408, 297) == (set.Contains("kr1") ? land : strip) && oq(254, 1194) == (set.Contains("kro") ? land : strip),
                    "world home build (" + name + "): world_overview.png is 1440 x 1440, opaque, exactly world_full shrunk (no wing, no added terrain; " + od + " differ; " + oq(408, 297) + " " + oq(254, 1194) + ")");
                if (set.Length == 3)
                {
                    // the same world the tiles' path draws (ComposeWorld with all three, feathered Frontiers)
                    var rs = WorldCache.ReadArt(src);
                    byte[] kf;
                    WorldCache.ComposeWorld(fillArt, rs.Maps, out kf);
                    int n = W * H;
                    var o = new WorldOutput { W = W, H = H, Bgra = WorldCache.FillOnCanvas(fillArt), Gap = new bool[n], Ne = new bool[n] };
                    for (int i = 0; i < n; i++) o.Gap[i] = true;
                    var md = new Dictionary<string, byte[]>(rs.Maps); md["krf"] = kf;
                    refFull = WorldRecipe.WorldImage(o, md);
                    long d = 0;
                    for (int i = 0; i < n; i++) if (fr[i * 4] != refFull[i * 3 + 2] || fr[i * 4 + 1] != refFull[i * 3 + 1] || fr[i * 4 + 2] != refFull[i * 3]) d++;
                    Check(d == 0, "world home build (all three): world_full.png is exactly the full world image of the tiles' path, Frontiers feathered (" + d + " differ)");
                }
                lines.Clear();
                Check(WorldCache.EnsureHome(root, subset(set), null, out hv) == "ok" && lines.Any(l => l.StartsWith("world: home map ok key=")), "world home build (" + name + "): the next start does not rebuild");
            }
            // with all three games, the in-game cache is untouched by the home step
            {
                string root = Path.Combine(tmp, "homeb-cur"), hv;
                Check(WorldCache.Ensure(root, src, null) == "built", "world home build: (fixture) world\\current built");
                string cur = Path.Combine(root, "current");
                Func<string> snap = () => string.Join("\n", Directory.GetFiles(cur).OrderBy(x => x, StringComparer.Ordinal).Select(f => Path.GetFileName(f) + "=" + HomeSha(File.ReadAllBytes(f)) + "@" + File.GetLastWriteTimeUtc(f).Ticks));
                string before = snap();
                Check(WorldCache.EnsureHome(root, src, null, out hv) == "built" && snap() == before && WorldCache.Ensure(root, src, null) == "ok" &&
                      !File.ReadAllText(Path.Combine(cur, "world.json")).Contains("home"),
                    "world home build: the home step leaves world\\current (16 tiles, world.json) byte for byte, and its check still ok");
                // the set of games changes: rebuilt in place, then no game: removed
                var two = subset(new[] { "kr1", "kro" });
                Check(WorldCache.EnsureHome(root, two, null, out hv) == "built" && WorldCache.ReadHome(File.ReadAllBytes(Path.Combine(root, WorldCache.HomeDir, WorldCache.HomeIndex))).Owned.SequenceEqual(new[] { "kr1", "kro" }) &&
                      !Directory.Exists(Path.Combine(root, WorldCache.HomeOld)) && !Directory.Exists(Path.Combine(root, WorldCache.HomeTmp)),
                    "world home build: Frontiers gone: the home map is rebuilt for KR1 and Origins, swap clean");
                Check(WorldCache.EnsureHome(root, new Dictionary<string, WorldSource>(), null, out hv) == "no games" && hv == null && !Directory.Exists(Path.Combine(root, WorldCache.HomeDir)) && snap() == before,
                    "world home build: no game: world\\home removed, world\\current untouched by the home step");
            }
            // mutants: a changed pixel in a rectangle of a game not on this PC fails the build, writes nothing
            {
                string root = Path.Combine(tmp, "homeb-mut"), hv;
                var two = subset(new[] { "kr1", "kro" });
                WorldCache.TestTouchFull = w => { w[(960 * W + 2476) * 3] ^= 0x40; };
                try
                {
                    Check(WorldCache.EnsureHome(root, two, null, out hv) == "failed: unowned pixels" && hv == null && !Directory.Exists(Path.Combine(root, WorldCache.HomeDir)),
                        "world home build (mutant): one changed pixel in Frontiers' rectangle (not on this PC) fails the build, nothing written");
                    WorldCache.TestTouchFull = w => { w[(1500 * W + 100) * 3] ^= 0x40; };
                    Check(WorldCache.EnsureHome(root, src, null, out hv) == "failed: unowned pixels", "world home build (mutant): a changed pixel outside every map fails even with all three games");
                    WorldCache.TestTouchFull = w => { w[(700 * W + 962) * 3] ^= 0x40; };
                    Check(WorldCache.EnsureHome(root, two, null, out hv) == "built", "world home build: a changed pixel inside an owned map passes the gate (it is that game's own art)");
                }
                finally { WorldCache.TestTouchFull = null; }
                WorldCache.TestTouchFill = f => { f[(700 * WorldCache.ArtW + 1450) * 4 + 3] = 255; };
                try { Check(WorldCache.EnsureHome(Path.Combine(tmp, "homeb-mut2"), two, null, out hv) == "failed: fill under maps", "world home build (mutant): a fill pixel inside a map fails the home build too"); }
                finally { WorldCache.TestTouchFill = null; }
            }
            // the published map of one game: both URLs' pictures copied, owned is that game only
            {
                string root = Path.Combine(tmp, "homeb-one"), hv;
                var one = subset(new[] { "kr1" });
                Check(WorldCache.EnsureHome(root, one, null, out hv) == "built", "world home build: (fixture) KR1 alone");
                string res;
                HomeMap m = WorldHome.PublishHome(root, Path.Combine(tmp, "homeb-one-art"), hv, out res);
                Check(m != null && m.Owned.SequenceEqual(new[] { "kr1" }) && File.Exists(Path.Combine(tmp, "homeb-one-art", WorldHome.Folder, WorldHome.OverviewName)),
                    "world home build: KR1 alone publishes a home map that owns only KR1 (" + res + ")");
            }
            // home.tmp changed before the swap: not swapped in
            {
                string root = Path.Combine(tmp, "homeb-swap"), hv;
                WorldCache.TestBeforeHomeSwap = t => { string f = Path.Combine(t, WorldCache.FullFile); byte[] x = File.ReadAllBytes(f); x[x.Length - 20] ^= 1; File.WriteAllBytes(f, x); };
                try
                {
                    Check(WorldCache.EnsureHome(root, subset(new[] { "kro" }), null, out hv) == "failed: build.tmp changed" && hv == null &&
                          !Directory.Exists(Path.Combine(root, WorldCache.HomeDir)) && !Directory.Exists(Path.Combine(root, WorldCache.HomeTmp)),
                        "world home build: a home.tmp changed before the swap is not swapped in, nothing left");
                }
                finally { WorldCache.TestBeforeHomeSwap = null; }
            }
            // a real publish of a built map: both pictures byte for byte
            {
                string root = Path.Combine(tmp, "homeb-kr1krfkro"), a = Path.Combine(tmp, "homeb-art"), hv, why;
                Check(WorldCache.EnsureHome(root, src, null, out hv) == "ok", "world home build: (fixture) the all-three map");
                HomeMap m = WorldHome.PublishHome(root, a, hv, out why);
                Check(m != null && m.Owned.Length == 3 && File.ReadAllBytes(Path.Combine(a, WorldHome.Folder, WorldHome.FullName)).SequenceEqual(File.ReadAllBytes(Path.Combine(root, WorldCache.HomeDir, WorldCache.FullFile))) &&
                      File.ReadAllBytes(Path.Combine(a, WorldHome.Folder, WorldHome.OverviewName)).SequenceEqual(File.ReadAllBytes(Path.Combine(root, WorldCache.HomeDir, WorldCache.OverviewFile))),
                    "world home build: PublishHome copies the built pictures byte for byte (" + why + ")");
            }
        }

        // --world-real <root>: this PC's own art cache (read only), output under <root>
        static void WorldRealTests(string root)
        {
            string tmpRoot = Path.GetFullPath(Path.GetTempPath());
            if (!Path.GetFullPath(root).StartsWith(tmpRoot, StringComparison.OrdinalIgnoreCase)) { Check(false, "world real: root must be in the test temp folder"); return; }
            var sources = RealSources();
            var lines = new List<string>();
            Log.Sink = l => { lock (lines) lines.Add(l); Console.WriteLine("  " + l); };
            var sw = System.Diagnostics.Stopwatch.StartNew();
            var at = new List<string>();
            string res = WorldCache.Ensure(root, sources, s => at.Add(s + "@" + sw.ElapsedMilliseconds));
            Console.WriteLine("  world real: " + res + " in " + sw.ElapsedMilliseconds + " ms; steps " + string.Join(" ", at));
            Check(res == "built" || res == "ok", "world real: build on this PC's art");
            Log.Sink = null;
        }

        static Dictionary<string, WorldSource> RealSources()
        {
            var sources = new Dictionary<string, WorldSource>();
            foreach (var g in WorldRecipe.Games)
            {
                string gd = Path.Combine(AppInfo.ArtDir, g);
                if (!Directory.Exists(gd)) continue;
                foreach (var d in Directory.GetDirectories(gd))
                {
                    string fj = Path.Combine(d, "frames.json");
                    if (!File.Exists(fj)) continue;
                    var art = new System.Web.Script.Serialization.JavaScriptSerializer().Deserialize<GameArt>(File.ReadAllText(fj, Encoding.UTF8));
                    ArtFrame f;
                    if (art != null && art.frames != null && art.frames.TryGetValue("map_bg", out f)) sources[g] = new WorldSource { Game = g, ArtDir = d, Map = f };
                }
            }
            return sources;
        }

        // --world-compare "<handoff world-map folder>|<out folder>": the launcher's build of this
        // PC's art against the full-size target (full-res/world_full.png, the fill
        // full-res/ocean_fill.png) and its launcher/launcher_background.jpg, all read in place,
        // read only: per region the pixel count, mean, 99th percentile and worst max-channel
        // |diff| (0-255) and the share over 8; Frontiers' jungle edge row by row; side-by-side and
        // difference pictures (left the target, right the launcher's build) into the out folder.
        static void WorldCompareTests(string spec)
        {
            string[] p = spec.Split('|');
            string hand = p[0], outDir = p[1];
            var ci = System.Globalization.CultureInfo.InvariantCulture;
            var sources = RealSources();
            var art = WorldCache.ReadArt(sources, true);
            var sw = System.Diagnostics.Stopwatch.StartNew();
            WorldOutput o = WorldCache.BuildCanvas(art, null);
            long fillMs = sw.ElapsedMilliseconds;
            int W = WorldRecipe.W, H = WorldRecipe.H;
            byte[] world = WorldRecipe.WorldImage(o, art.Maps);
            int tw, th; byte[] target = LoadBgra(Path.Combine(hand, "full-res", "world_full.png"), out tw, out th);
            int fw, fh; byte[] tfill = LoadBgra(Path.Combine(hand, "full-res", "ocean_fill.png"), out fw, out fh);
            Check(tw == W && th == H && fw == W && fh == H, "world compare: the targets are the world at full size (" + tw + "x" + th + ", " + fw + "x" + fh + ")");
            if (tw != W || th != H || fw != W || fh != H) return;
            Directory.CreateDirectory(outDir);

            double rx = WorldRecipe.LX("krf") - WorldRecipe.X0, sK = WorldRecipe.LS("krf");
            int ey = (int)Math.Round(WorldRecipe.LY("krf") + 1080 * sK - WorldRecipe.Y0, MidpointRounding.ToEven);
            int jx0 = (int)Math.Floor(rx + sK * 1150) + 1;   // coast.py:207, the jungle: x > cx(fx + s * 1150)
            var names = new[] { "KR1 map", "Frontiers map", "Origins map", "southern sea", "coast: KR1/Frontiers desert corner", "coast: Frontiers' south edge",
                "coast: Origins' east edge", "cliff rows below the new land", "Frontiers' river mouth", "islands", "cloud corner", "west strip" };
            var reg = new List<int>[names.Length];
            for (int r = 0; r < names.Length; r++) reg[r] = new List<int>();
            var diffImg = new byte[W * H * 4];
            for (int y = 0; y < H; y++)
                for (int x = 0; x < W; x++)
                {
                    int i = y * W + x, dd = 0;
                    for (int c = 0; c < 3; c++) dd = Math.Max(dd, Math.Abs(world[i * 3 + c] - target[i * 4 + c]));
                    byte v = (byte)Math.Min(255, dd * 4);
                    diffImg[i * 4] = v; diffImg[i * 4 + 1] = v; diffImg[i * 4 + 2] = v; diffImg[i * 4 + 3] = 255;
                    bool inMap = false;
                    if (WorldCache.Inside("kr1", x, y)) { reg[0].Add(dd); inMap = true; }
                    if (WorldCache.Inside("krf", x, y)) { reg[1].Add(dd); inMap = true; }
                    if (WorldCache.Inside("kro", x, y)) { reg[2].Add(dd); inMap = true; }
                    if (inMap) continue;
                    if (o.Ne[i]) reg[10].Add(dd);
                    else if (!o.Gap[i]) reg[11].Add(dd);
                    else if (o.River[i]) reg[8].Add(dd);
                    else if (o.Island[i]) reg[9].Add(dd);
                    else if (o.NewLand[i] && o.Seg[i] >= 1 && o.Seg[i] <= 3) reg[3 + o.Seg[i]].Add(dd);
                    else if (o.NewLand[i]) reg[7].Add(dd);
                    else reg[3].Add(dd);
                }
            Console.WriteLine("  compare world_full.png (3525 x 3227), max channel |diff| 0-255: region: px, mean, p99, worst, over 8");
            for (int r = 0; r < names.Length; r++) Console.WriteLine("  compare " + names[r] + ": " + Stats(reg[r]));

            // the fill layer against ocean_fill.png: alpha exactly, colour where both draw
            long aSame = 0, aDiff = 0, aOursOnly = 0, aTheirsOnly = 0; var fd = new List<int>();
            for (int i = 0; i < W * H; i++)
            {
                byte ao = o.Bgra[i * 4 + 3], at = tfill[i * 4 + 3];
                if (ao == at) aSame++; else { aDiff++; if (at == 0) aOursOnly++; if (ao == 0) aTheirsOnly++; }
                if (ao > 0 && at > 0) { int dd = 0; for (int c = 0; c < 3; c++) dd = Math.Max(dd, Math.Abs(o.Bgra[i * 4 + c] - tfill[i * 4 + c])); fd.Add(dd); }
            }
            Console.WriteLine("  compare ocean_fill.png alpha: same " + aSame + ", differ " + aDiff + " (ours only " + aOursOnly + ", target only " + aTheirsOnly + "); colour where both draw: " + Stats(fd));

            // Frontiers' jungle edge: rows above and below Frontiers' south edge, mean luminance
            // over the jungle columns where the new land starts (no river), target and build
            Console.WriteLine("  jungle edge (x " + jx0 + ".." + (W - 1) + ", Frontiers' last map row " + (ey - 1) + ", new land from " + ey + "): row: target L / build L");
            for (int y = ey - 4; y < ey + 10; y++)
            {
                double st = 0, sb = 0; int n = 0;
                for (int x = jx0; x < W; x++)
                {
                    int i = y * W + x, i0 = ey * W + x;
                    if (!(o.NewLand[i0] && o.Seg[i0] == 2 && !o.River[i0])) continue;
                    st += .114 * target[i * 4] + .587 * target[i * 4 + 1] + .299 * target[i * 4 + 2];
                    sb += .114 * world[i * 3] + .587 * world[i * 3 + 1] + .299 * world[i * 3 + 2];
                    n++;
                }
                Console.WriteLine("  jungle row " + y + (y < ey ? " (map)" : " (new land)") + ": " + (st / n).ToString("0.0", ci) + " / " + (sb / n).ToString("0.0", ci) + " over " + n + " px");
            }

            // pictures: full size side by side, the difference (x4), the jungle edge at 4x
            var ours = new byte[W * H * 4];
            for (int i = 0; i < W * H; i++) { ours[i * 4] = world[i * 3]; ours[i * 4 + 1] = world[i * 3 + 1]; ours[i * 4 + 2] = world[i * 3 + 2]; ours[i * 4 + 3] = 255; }
            SaveSideBySide(Path.Combine(outDir, "world_full-target-left_launcher-right.png"), target, ours, W, H, 0, 0, W, H, 1);
            SaveSideBySide(Path.Combine(outDir, "world_full-diff-x4.png"), diffImg, null, W, H, 0, 0, W, H, 1);
            SaveSideBySide(Path.Combine(outDir, "jungle-edge-target-left_launcher-right-4x.png"), target, ours, W, H, jx0, ey - 60, 300, 120, 4);

            // the launcher background against launcher_background.jpg
            sw.Restart();
            byte[] bg = WorldRecipe.LauncherBackground(world, o.NewLand);
            long bgMs = sw.ElapsedMilliseconds;
            int bw, bh; byte[] tbg = LoadBgra(Path.Combine(hand, "launcher", "launcher_background.jpg"), out bw, out bh);
            Check(bw == 2560 && bh == 1440, "world compare: launcher_background.jpg is 2560 x 1440");
            if (bw != 2560 || bh != 1440) return;
            var bnames = new[] { "KR1 and Frontiers", "Origins' moved band (world y >= 1760, not the maps)", "the sea between" };
            var breg = new[] { new List<int>(), new List<int>(), new List<int>() };
            var bours = new byte[bw * bh * 4]; var bdiff = new byte[bw * bh * 4];
            for (int y = 0; y < bh; y++)
                for (int x = 0; x < bw; x++)
                {
                    int i = y * bw + x, dd = 0;
                    for (int c = 0; c < 3; c++) { bours[i * 4 + c] = bg[i * 3 + c]; dd = Math.Max(dd, Math.Abs(bg[i * 3 + c] - tbg[i * 4 + c])); }
                    bours[i * 4 + 3] = 255;
                    byte v = (byte)Math.Min(255, dd * 4); bdiff[i * 4] = v; bdiff[i * 4 + 1] = v; bdiff[i * 4 + 2] = v; bdiff[i * 4 + 3] = 255;
                    int wx = 467 + (int)((x + .5) * 3057 / 2560.0), wy = 644 + (int)((y + .5) * 1720 / 1440.0);
                    if (WorldCache.Inside("kr1", wx, wy) || WorldCache.Inside("krf", wx, wy)) breg[0].Add(dd);
                    else if (wy >= 1760) breg[1].Add(dd);
                    else breg[2].Add(dd);
                }
            Console.WriteLine("  launcher background built in " + bgMs + " ms (the fill " + fillMs + " ms); against launcher_background.jpg:");
            for (int r = 0; r < 3; r++) Console.WriteLine("  compare bg " + bnames[r] + ": " + Stats(breg[r]));
            SaveSideBySide(Path.Combine(outDir, "launcher_background-target-left_launcher-right.png"), tbg, bours, bw, bh, 0, 0, bw, bh, 1);
            SaveSideBySide(Path.Combine(outDir, "launcher_background-diff-x4.png"), bdiff, null, bw, bh, 0, 0, bw, bh, 1);
            Check(true, "world compare: written");
        }

        static string Stats(List<int> l)
        {
            if (l.Count == 0) return "no pixels";
            var a = l.ToArray(); Array.Sort(a);
            long sum = 0, over = 0; foreach (int v in a) { sum += v; if (v > 8) over++; }
            var ci = System.Globalization.CultureInfo.InvariantCulture;
            return a.Length + " px, mean " + ((double)sum / a.Length).ToString("0.00", ci) + ", p99 " + a[(int)(a.Length * 0.99)] + ", worst " + a[a.Length - 1] +
                ", over 8: " + over + " (" + (100.0 * over / a.Length).ToString("0.00", ci) + "%)";
        }

        static byte[] LoadBgra(string path, out int w, out int h)
        {
            using (var ms = new MemoryStream(File.ReadAllBytes(path), false))
            using (var img = Image.FromStream(ms, false, true))
            {
                var bmp = (Bitmap)img; w = bmp.Width; h = bmp.Height;
                var d = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
                var o = new byte[w * h * 4];
                for (int y = 0; y < h; y++) Marshal.Copy(d.Scan0 + y * d.Stride, o, y * w * 4, w * 4);
                bmp.UnlockBits(d);
                return o;
            }
        }

        // left | right (right may be null: left alone) of the box (x0, y0, cw, ch), zoomed z times
        // (nearest), as an opaque PNG. Test output only (git-ignored test-reports).
        static void SaveSideBySide(string path, byte[] left, byte[] right, int W, int H, int x0, int y0, int cw, int ch, int z)
        {
            int panes = right == null ? 1 : 2, ow = cw * z * panes + (panes - 1) * 8, oh = ch * z;
            using (var b = new Bitmap(ow, oh, PixelFormat.Format32bppArgb))
            {
                var d = b.LockBits(new Rectangle(0, 0, ow, oh), ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
                var row = new byte[ow * 4];
                for (int y = 0; y < oh; y++)
                {
                    for (int i = 0; i < row.Length; i += 4) { row[i] = 0; row[i + 1] = 0; row[i + 2] = 0; row[i + 3] = 255; }
                    int sy = Math.Min(H - 1, y0 + y / z);
                    for (int pn = 0; pn < panes; pn++)
                    {
                        byte[] src = pn == 0 ? left : right;
                        int ox = pn * (cw * z + 8);
                        for (int x = 0; x < cw * z; x++)
                        {
                            int sx = Math.Min(W - 1, x0 + x / z), s = (sy * W + sx) * 4, dd = (ox + x) * 4;
                            row[dd] = src[s]; row[dd + 1] = src[s + 1]; row[dd + 2] = src[s + 2]; row[dd + 3] = 255;
                        }
                    }
                    Marshal.Copy(row, 0, d.Scan0 + y * d.Stride, row.Length);
                }
                b.UnlockBits(d);
                b.Save(path, ImageFormat.Png);
            }
        }

        // The KR1 / Frontiers north seam (WorldCache.SeamKrf), on a solid Frontiers map.
        static void SeamTests()
        {
            const int mw = 1920, mh = 1080;
            var map = new byte[mw * mh * 4];
            for (int i = 0; i < map.Length; i += 4) { map[i] = 30; map[i + 1] = 90; map[i + 2] = 150; map[i + 3] = 255; }
            byte[] sm = WorldCache.SeamKrf(map);
            bool rgb = true, east = true, deep = true;
            for (int i = 0; i < sm.Length; i += 4) if (sm[i] != 30 || sm[i + 1] != 90 || sm[i + 2] != 150) { rgb = false; break; }
            for (int y = 0; y < mh; y++) for (int x = 906; x < mw; x++) if (sm[(y * mw + x) * 4 + 3] != 255) east = false;
            for (int y = 150; y < mh; y++) for (int x = 0; x < 906; x++) if (sm[(y * mw + x) * 4 + 3] != 255) deep = false;
            Check(rgb && east && deep, "world v10 seam: alpha only (no colour painted), nothing east of KR1 (c x 2382) or below c y 810 changes (" + rgb + " " + east + " " + deep + ")");
            // per column the first opaque row is the contour: inside c y 660..740 away from the flags,
            // never straight (many rows), no step over 4 px between columns, 660 at KR1's east edge
            var top = new int[906];
            for (int x = 0; x < 906; x++) { int y = 0; while (y < mh && sm[(y * mw + x) * 4 + 3] != 255) y++; top[x] = y; }
            var rows = new HashSet<int>();
            int maxStep = 0, outBand = 0;
            for (int x = 0; x < 906; x++)
            {
                rows.Add(top[x]);
                if (x > 0) maxStep = Math.Max(maxStep, Math.Abs(top[x] - top[x - 1]));
                double cx = 1476 + x + .5;
                bool nearFlag = false;
                foreach (var f in WorldCache.SeamFlags) if (Math.Abs(cx - f[0]) < 100) nearFlag = true;
                if (!nearFlag && (660 + top[x] < 660 || 660 + top[x] > 742)) outBand++;
            }
            Check(rows.Count >= 40 && maxStep <= 4 && outBand == 0 && top[905] <= 2,
                "world v10 seam: an organic contour in c y 660..740 (" + rows.Count + " distinct rows, step " + maxStep + ", " + outBand + " columns out of band, east end row " + top[905] + ")");
            // each KR1 flag's disc (radius SeamFlagR) is on KR1's side: Frontiers clear there
            int covered = 0;
            foreach (var f in WorldCache.SeamFlags)
                for (int y = 0; y < mh; y++)
                    for (int x = 0; x < 906; x++)
                    {
                        double dx = 1476 + x + .5 - f[0], dy = 660 + y + .5 - f[1];
                        if (dx * dx + dy * dy <= (WorldCache.SeamFlagR - 2) * (WorldCache.SeamFlagR - 2) && sm[(y * mw + x) * 4 + 3] != 0) covered++;
                    }
            Check(covered == 0, "world v10 seam: KR1's flags 12 (2166, 669), 20 (2254, 766) and 21 (2301, 701) sit on KR1's own land (" + covered + " Frontiers px over them)");
            // mutant: the contour off gives back the straight cut, and these rows fail
            WorldCache.TestNoSeam = true;
            byte[] mut = WorldCache.SeamKrf(map);
            WorldCache.TestNoSeam = false;
            bool mutStraight = true;
            for (int x = 0; x < 906; x++) if (mut[x * 4 + 3] != 255) mutStraight = false;
            Check(mutStraight, "world v10 seam (mutant): without the contour Frontiers' row 0 is opaque again (the straight cut)");
            // composed: an art pixel just inside Frontiers' top edge (c 1700, 662) shows KR1's own colour,
            // one well below the contour Frontiers' own; with the mutant it is Frontiers'
            var fill = new byte[WorldCache.ArtW * WorldCache.ArtH * 4];
            for (int i = 0; i < fill.Length; i += 4) { fill[i] = 100; fill[i + 1] = 100; fill[i + 2] = 100; fill[i + 3] = 255; }
            Func<byte, byte, byte, byte[]> solid = (b, g, r) => { var o = new byte[mw * mh * 4]; for (int i = 0; i < o.Length; i += 4) { o[i] = b; o[i + 1] = g; o[i + 2] = r; o[i + 3] = 255; } return o; };
            var maps = new Dictionary<string, byte[]> { { "kr1", solid(10, 200, 10) }, { "krf", solid(200, 10, 10) }, { "kro", solid(10, 10, 200) } };
            int ax = (int)Math.Floor(1700 / WorldCache.ArtSx), ay = (int)Math.Floor(662.5 / WorldCache.ArtSy), by = (int)Math.Floor(900 / WorldCache.ArtSy);
            byte[] w = WorldCache.ComposeWorld(fill, maps);
            WorldCache.TestNoSeam = true;
            byte[] wm = WorldCache.ComposeWorld(fill, maps);
            WorldCache.TestNoSeam = false;
            Func<byte[], int, int, string> at = (b, x, y) => b[(y * WorldCache.ArtW + x) * 4] + "," + b[(y * WorldCache.ArtW + x) * 4 + 1] + "," + b[(y * WorldCache.ArtW + x) * 4 + 2];
            Check(at(w, ax, ay) == "10,200,10" && at(w, ax, by) == "200,10,10" && at(wm, ax, ay) == "200,10,10",
                "world v10 seam: composed, KR1's own pixel above the contour, Frontiers' below; the mutant puts Frontiers back (" + at(w, ax, ay) + " " + at(w, ax, by) + " " + at(wm, ax, ay) + ")");
            // No KR1 ({krf, kro}), the seam gate keeps Frontiers' plain edge, so
            // the same pixel just inside Frontiers' top is Frontiers' own (the gate's mutant shows the fill)
            var noKr1 = new Dictionary<string, byte[]> { { "krf", solid(200, 10, 10) }, { "kro", solid(10, 10, 200) } };
            byte[] fn;
            byte[] wn = WorldCache.ComposeWorld(fill, noKr1, true, out fn);
            Check(at(wn, ax, ay) == "200,10,10" && at(wn, ax, by) == "200,10,10",
                "world v10 seam: composed {krf, kro} (no KR1), Frontiers' own pixel at its top edge, no seam cut (" + at(wn, ax, ay) + " " + at(wn, ax, by) + ")");
        }

        // The map clouds (WorldClouds), on synthetic atlas pages in the test temp folder.
        static void CloudTests(string tmp)
        {
            // An atlas page is read through one handle on its own name: a plain page decodes,
            // a hard link to it (and the page itself once it has two links) is refused, not read
            {
                string pd = Path.Combine(tmp, "cloud-page"), pg = Path.Combine(pd, "p.png"), ln = Path.Combine(pd, "q.png");
                Directory.CreateDirectory(pd);
                var px = new byte[64 * 64 * 4];
                for (int i = 0; i < px.Length; i++) px[i] = (byte)(i * 7);
                File.WriteAllBytes(pg, WorldPng.Encode(px, 64, 64));
                Func<string, string> pageWhy = p => { try { int qw, qh; WorldClouds.DecodePage(p, out qw, out qh); return qw + "x" + qh; } catch (WorldFail f) { return f.Reason; } };
                string plain = pageWhy(pg);
                bool linked = CreateHardLinkW(ln, pg, IntPtr.Zero);
                string viaLink = pageWhy(ln), self = pageWhy(pg);
                Check(plain == "64x64" && linked && viaLink == "art read" && self == "art read",
                    "world clouds: a page decodes by its own handle; a hard link to it, and the page with two links, are refused (" + plain + " " + linked + " " + viaLink + " " + self + ")");
            }
            // A2: a cut is exactly the quad of its page (RGBA from BGRA), a stored-block PNG of its size
            int pw = 600, ph = 400;
            var page = new byte[pw * ph * 4];
            for (int i = 0; i < page.Length; i++) page[i] = (byte)(i * 13 + (i >> 11));
            CloudFrame c = WorldClouds.CutOne(page, pw, ph, 10, 20, 409, 178);
            byte[] back = DecodeRgba(c.Png, 409, 178);
            bool same = c.Png.Length == WorldPng.FileSize(409, 178) && WorldPng.Valid(c.Png, 409, 178);
            for (int y = 0; y < 178 && same; y++)
                for (int x = 0; x < 409; x++)
                {
                    int s = ((20 + y) * pw + 10 + x) * 4, d = (y * 409 + x) * 4;
                    if (back[d] != page[s + 2] || back[d + 1] != page[s + 1] || back[d + 2] != page[s] || back[d + 3] != page[s + 3]) { same = false; break; }
                }
            Check(same, "world clouds: a cut is its quad's pixels exactly (409 x 178, straight alpha, trim ignored)");
            // A4: bounds refused (outside the page, too big, too small); the mutant without them cuts
            Func<int, int, int, int, string> cutWhy = (qx, qy, qw, qh) => { try { WorldClouds.CutOne(page, pw, ph, qx, qy, qw, qh); return null; } catch (WorldFail f) { return f.Reason; } };
            Check(cutWhy(300, 20, 409, 178) == "outside page", "world clouds: a quad past the page's edge is refused");
            Check(cutWhy(0, 0, 513, 100) == "size", "world clouds: w over 512 is refused");
            Check(cutWhy(0, 0, 63, 100) == "size", "world clouds: w under 64 is refused");
            WorldClouds.TestNoBounds = true;
            bool cutAnyway = false;
            try { WorldClouds.CutOne(page, pw, ph, 300, 20, 409, 178); cutAnyway = true; } catch (WorldFail) { }
            WorldClouds.TestNoBounds = false;
            Check(cutAnyway, "world clouds (mutant): without the bounds check the bad quad is cut");
            // A5: only the five names
            Check(WorldClouds.Name("clouds.json") && WorldClouds.Name("cloud_kr1.png") && WorldClouds.Name("cloud_krf.png") && WorldClouds.Name("cloud_kro_11.png") && WorldClouds.Name("cloud_kro_12.png") &&
                  !WorldClouds.Name("x.png") && !WorldClouds.Name("cloud_x.png") && !WorldClouds.Name("cloud_kr1.png.bak") && !WorldClouds.Name("cloud_kro_1.png") && !WorldClouds.Name("cloud_kr1.png\n") && !WorldClouds.Name(null),
                "world clouds: only clouds.json and cloud_(kr1|krf|kro_11|kro_12).png are cloud names");
            // the index: what is written reads back; hostile edits are refused
            var list = new List<CloudFrame> { new CloudFrame { Id = "kr1", W = 409, H = 178, K = 1, Sha256 = new string('a', 64) }, new CloudFrame { Id = "kro_11", W = 348, H = 274, K = 1.5, Sha256 = new string('b', 64) } };
            string key0 = new string('c', 64), k;
            string text = WorldClouds.IndexText(key0, list);
            var rd = WorldClouds.ReadIndex(Encoding.ASCII.GetBytes(text), out k);
            Check(k == key0 && rd.Count == 2 && rd[1].Id == "kro_11" && rd[1].K == 1.5 && rd[0].W == 409 && text.Length <= WorldClouds.MaxIndex, "world clouds: clouds.json round-trips (" + text.Length + " bytes)");
            foreach (var bad in new[] { text.Replace("\"kro_11\"", "\"kr1\""), text.Replace("\"v\": 1", "\"v\": 2"), text.Replace("\"k\": 1.5", "\"k\": 3"), text.Replace("409", "513"), text.Replace("\"kro_11\"", "\"kro_99\""), text.Replace("}]}", "}], \"x\": 1}") })
                Throws<WorldFail>(() => WorldClouds.ReadIndex(Encoding.ASCII.GetBytes(bad), out k), "world clouds: a changed clouds.json is refused (" + bad.Substring(Math.Max(0, bad.Length - 40)).Trim() + ")");

            // A1, A3, A6: the step on synthetic games (KR1 and Frontiers the same puff unless told)
            string root = Path.Combine(tmp, "clouds");
            Func<string, int, string> mkPage = (name, seed) =>
            {
                string dir = Path.Combine(root, "art-" + name);
                Directory.CreateDirectory(dir);
                var rgba = new byte[1024 * 512 * 4];
                for (int i = 0; i < rgba.Length; i++) rgba[i] = (byte)(i * 7 + seed * 31 + (i >> 10));
                File.WriteAllBytes(Path.Combine(dir, name.StartsWith("kro") ? "screen_map-2.png" : "screen_map_animations-1.png"), WorldPng.Encode(rgba, 1024, 512));
                return dir;
            };
            Func<string, string, ArtFrame> fr = (pg, id) => id == "cloud_kro_11" ? new ArtFrame { page = pg, x = 6, y = 100, w = 348, h = 274 }
                : id == "cloud_kro_12" ? new ArtFrame { page = pg, x = 500, y = 91, w = 369, h = 271 } : new ArtFrame { page = pg, x = 426, y = 192, w = 409, h = 178 };
            string d1 = mkPage("kr1", 1), dF = mkPage("krf", 1), dF2 = mkPage("krf2", 2), dO = mkPage("kro", 3);
            Func<string[], bool, Dictionary<string, WorldSource>> src = (games, sameF) =>
            {
                var o = new Dictionary<string, WorldSource>();
                foreach (var g in games)
                {
                    var cl = new Dictionary<string, ArtFrame>();
                    if (g == "kro") { cl["cloud_kro_11"] = fr("screen_map-2.png", "cloud_kro_11"); cl["cloud_kro_12"] = fr("screen_map-2.png", "cloud_kro_12"); }
                    else cl["cloud"] = fr("screen_map_animations-1.png", "cloud");
                    o[g] = new WorldSource { Game = g, ArtDir = g == "kr1" ? d1 : g == "krf" ? (sameF ? dF : dF2) : dO, Clouds = cl };
                }
                return o;
            };
            var combos = new[] { new[] { "kr1" }, new[] { "krf" }, new[] { "kro" }, new[] { "kr1", "krf" }, new[] { "kr1", "kro" }, new[] { "krf", "kro" }, new[] { "kr1", "krf", "kro" } };
            int n = 0;
            foreach (var combo in combos)
            {
                n++;
                string art = Path.Combine(root, "a" + n), wroot = Path.Combine(root, "w" + n);
                var got = WorldClouds.Ensure(wroot, art, src(combo, true));
                var want = new List<string>();
                if (combo.Contains("kr1")) want.Add("kr1");
                if (combo.Contains("krf") && !combo.Contains("kr1")) want.Add("krf");
                if (combo.Contains("kro")) { want.Add("kro_11"); want.Add("kro_12"); }
                string ids = string.Join(",", got.ConvertAll(x => x.Id));
                bool filesOk = true;
                foreach (var g in got) if (!File.Exists(Path.Combine(art, "world", "clouds", WorldClouds.FileOf(g.Id)))) filesOk = false;
                foreach (var id in WorldClouds.Ids) if (!want.Contains(id) && File.Exists(Path.Combine(art, "world", "clouds", WorldClouds.FileOf(id)))) filesOk = false;
                Check(ids == string.Join(",", want) && filesOk, "world clouds: " + string.Join("+", combo) + " lists " + ids + " (want " + string.Join(",", want) + ", krf dropped as KR1's same puff)");
            }
            var both = WorldClouds.Ensure(Path.Combine(root, "w8"), Path.Combine(root, "a8"), src(new[] { "kr1", "krf" }, false));
            Check(string.Join(",", both.ConvertAll(x => x.Id)) == "kr1,krf", "world clouds: a different Frontiers puff is kept as its own frame");
            // A3: no game: nothing cut, no clouds folder made
            string art0 = Path.Combine(root, "a0");
            var none = WorldClouds.Ensure(Path.Combine(root, "w0"), art0, new Dictionary<string, WorldSource>());
            Check(none.Count == 0 && !Directory.Exists(Path.Combine(art0, "world", "clouds")), "world clouds: no game, no clouds and no folder");
            // A6: a second start with the same art keeps the files (no cut, same write times)
            string art7 = Path.Combine(root, "a7"), f7 = Path.Combine(art7, "world", "clouds", "cloud_kr1.png");
            DateTime t7 = File.GetLastWriteTimeUtc(f7);
            int cuts = 0;
            WorldClouds.TestAfterCut = () => cuts++;
            var again7 = WorldClouds.Ensure(Path.Combine(root, "w7"), art7, src(new[] { "kr1", "krf", "kro" }, true));
            Check(cuts == 0 && again7.Count == 3 && File.GetLastWriteTimeUtc(f7) == t7, "world clouds: a valid set is kept on the next start (no cut, files untouched)");
            // A5 (served): a planted file in the folder is neither listed nor removed; a damaged one is cut again
            File.WriteAllBytes(Path.Combine(art7, "world", "clouds", "x.png"), new byte[] { 1, 2, 3 });
            File.WriteAllBytes(f7, new byte[] { 1, 2, 3 });
            var fixed7 = WorldClouds.Ensure(Path.Combine(root, "w7"), art7, src(new[] { "kr1", "krf", "kro" }, true));
            WorldClouds.TestAfterCut = null;
            Check(cuts == 1 && fixed7.Count == 3 && File.Exists(Path.Combine(art7, "world", "clouds", "x.png")) && new FileInfo(f7).Length == WorldPng.FileSize(409, 178) &&
                  !string.Join(" ", WorldClouds.PageList("art.host", fixed7).ConvertAll(o => (string)((Dictionary<string, object>)o)["url"])).Contains("x.png"),
                "world clouds: a damaged cloud is cut again; a planted x.png is left alone and never served");
            // the page's list: on the art host's world/clouds folder with ?k=, sizes and alpha factors
            var pl = WorldClouds.PageList("art.host", fixed7);
            var p0 = (Dictionary<string, object>)pl[0];
            Check(pl.Count == 3 && (string)p0["url"] == "https://art.host/world/clouds/cloud_kr1.png?k=" + fixed7[0].Sha256.Substring(0, 16) && (int)p0["w"] == 409 && (double)((Dictionary<string, object>)pl[1])["k"] == 1.5,
                "world clouds: the page gets id, size, k and the art host URL only");
            // a game whose frame is refused (a page name not allowed) gets no cloud; the others still do
            var odd = src(new[] { "kr1", "kro" }, true);
            odd["kr1"].Clouds["cloud"] = new ArtFrame { page = "..\\x.png", x = 0, y = 0, w = 409, h = 178 };
            var oddGot = WorldClouds.Ensure(Path.Combine(root, "w9"), Path.Combine(root, "a9"), odd);
            Check(string.Join(",", oddGot.ConvertAll(x => x.Id)) == "kro_11,kro_12", "world clouds: a refused frame drops only that game's cloud");
        }

        // The clouds are cut on the player's PC from their own games, never shipped. No file named
        // cloud_*.png and no PNG (a file, or one inside a file: an exe resource) of a cloud frame's size in
        // what a release ships from this build (the exe, its DLLs, ui\) or in the folders whose PNGs git keeps
        // (.gitignore: *.png except release\public\images and the app's assets; the app's ui too).
        static readonly int[][] CloudSizes = { new[] { 409, 178 }, new[] { 348, 274 }, new[] { 369, 271 } };

        static List<string> CloudArtProblems(IEnumerable<string> files)
        {
            var bad = new List<string>();
            foreach (var f in files)
            {
                string name = Path.GetFileName(f);
                if (System.Text.RegularExpressions.Regex.IsMatch(name, @"^cloud_.*\.png\z", System.Text.RegularExpressions.RegexOptions.IgnoreCase)) bad.Add(name + ": a cloud_*.png file");
                byte[] b = File.ReadAllBytes(f);
                for (int i = 0; i + 24 <= b.Length; i++)
                {
                    if (b[i] != 0x89 || b[i + 1] != 0x50 || b[i + 2] != 0x4E || b[i + 3] != 0x47 || b[i + 4] != 0x0D || b[i + 5] != 0x0A || b[i + 6] != 0x1A || b[i + 7] != 0x0A) continue;
                    if (b[i + 12] != (byte)'I' || b[i + 13] != (byte)'H' || b[i + 14] != (byte)'D' || b[i + 15] != (byte)'R') continue;
                    int w = (b[i + 16] << 24) | (b[i + 17] << 16) | (b[i + 18] << 8) | b[i + 19], h = (b[i + 20] << 24) | (b[i + 21] << 16) | (b[i + 22] << 8) | b[i + 23];
                    if (CloudSizes.Any(s => s[0] == w && s[1] == h)) bad.Add(name + ": a " + w + " x " + h + " PNG at byte " + i);
                }
            }
            return bad;
        }

        static void CloudShipTests(string tmp)
        {
            // the checker itself (the spec's mutant: a test PNG under assets\): a planted cloud_x.png, a 409 x 178
            // PNG under another name, and one inside a bigger file are each found; a 410 x 178 one is not
            string dir = Path.Combine(tmp, "a7-assets");
            Directory.CreateDirectory(dir);
            File.WriteAllBytes(Path.Combine(dir, "cloud_x.png"), WorldPng.Encode(new byte[64 * 64 * 4], 64, 64));
            File.WriteAllBytes(Path.Combine(dir, "puff.png"), WorldPng.Encode(new byte[409 * 178 * 4], 409, 178));
            File.WriteAllBytes(Path.Combine(dir, "wide.png"), WorldPng.Encode(new byte[410 * 178 * 4], 410, 178));
            byte[] inner = WorldPng.Encode(new byte[348 * 274 * 4], 348, 274), exe = new byte[inner.Length + 777];
            Buffer.BlockCopy(inner, 0, exe, 501, inner.Length);
            File.WriteAllBytes(Path.Combine(dir, "fake.exe"), exe);
            var found = CloudArtProblems(Directory.GetFiles(dir));
            Check(found.Count == 3 && found.Any(s => s.StartsWith("cloud_x.png: a cloud_")) && found.Any(s => s.StartsWith("puff.png: a 409 x 178")) &&
                  found.Any(s => s == "fake.exe: a 348 x 274 PNG at byte 501") && !found.Any(s => s.StartsWith("wide.png")),
                "world clouds A7 (mutant): a cloud_*.png, a cloud-sized PNG and one inside an exe are found, a 410 x 178 PNG is not (" + string.Join("; ", found) + ")");

            // the real build and tree: this exe is <app>\build\obj\LauncherTests.exe
            string build = Path.GetFullPath(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, ".."));
            string app = Path.GetFullPath(Path.Combine(build, ".."));
            string repo = Path.GetFullPath(Path.Combine(app, "..", "..", ".."));
            if (!File.Exists(Path.Combine(build, "CoopModLauncher.exe")) || !File.Exists(Path.Combine(app, "build.ps1")))
            {
                Check(false, "world clouds A7: no launcher build next to this test exe");
                return;
            }
            var shipped = Directory.GetFiles(build).ToList();
            if (Directory.Exists(Path.Combine(build, "ui"))) shipped.AddRange(Directory.GetFiles(Path.Combine(build, "ui"), "*", SearchOption.AllDirectories));
            var kept = new List<string>();
            foreach (var d in new[] { Path.Combine(app, "assets"), Path.Combine(app, "ui"), Path.Combine(repo, "release", "public", "images") })
                if (Directory.Exists(d)) kept.AddRange(Directory.GetFiles(d, "*", SearchOption.AllDirectories));
            var shipBad = CloudArtProblems(shipped);
            var keptBad = CloudArtProblems(kept);
            Check(shipped.Any(f => Path.GetFileName(f) == "CoopModLauncher.exe") && shipBad.Count == 0,
                "world clouds A7: the launcher build (" + shipped.Count + " files: exe, DLLs, ui) holds no cloud_*.png and no cloud-sized PNG" + (shipBad.Count == 0 ? "" : " (" + string.Join("; ", shipBad) + ")"));
            Check(kept.Count > 0 && keptBad.Count == 0,
                "world clouds A7: assets, ui and release\\public\\images (" + kept.Count + " files, the PNGs git keeps) hold no cloud art" + (keptBad.Count == 0 ? "" : " (" + string.Join("; ", keptBad) + ")"));
            // the exe's own resource names
            var res = System.Reflection.Assembly.ReflectionOnlyLoadFrom(Path.Combine(build, "CoopModLauncher.exe")).GetManifestResourceNames();
            Check(res.Length > 0 && !res.Any(n => n.IndexOf("cloud", StringComparison.OrdinalIgnoreCase) >= 0),
                "world clouds A7: no exe resource is named for a cloud (" + res.Length + " resources)");
        }

        static byte[] DecodeRgba(byte[] png, int w, int h)
        {
            using (var ms = new MemoryStream(png, false))
            using (var img = Image.FromStream(ms, false, true))
            {
                var bmp = (Bitmap)img;
                var d = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
                var o = new byte[w * h * 4];
                for (int y = 0; y < h; y++) Marshal.Copy(d.Scan0 + y * d.Stride, o, y * w * 4, w * 4);
                bmp.UnlockBits(d);
                for (int i = 0; i < o.Length; i += 4) { byte t = o[i]; o[i] = o[i + 2]; o[i + 2] = t; }
                return o;
            }
        }

        // Synthetic art pages: 2048 x 2048 PNGs with a 1920 x 1080 map at (6, 6): land above a
        // water line, sea below (Origins: sea above), sea colours inside each game's mask range,
        // and two cloud boxes on Origins' second page. tweak = 1 changes one Origins map pixel.
        static Dictionary<string, WorldSource> FakeWorldSources(string tmp, string name, int tweak, bool seeThrough = false)
        {
            var d = new Dictionary<string, WorldSource>();
            foreach (var g in WorldRecipe.Games)
            {
                string dir = Path.Combine(tmp, "world-art-" + name, g);
                Directory.CreateDirectory(dir);
                Color sea = g == "kro" ? Color.FromArgb(255, 59, 200, 176) : Color.FromArgb(255, 122, 192, 200);
                using (var bmp = new Bitmap(2048, 2048, PixelFormat.Format32bppArgb))
                {
                    using (var gr = Graphics.FromImage(bmp))
                    {
                        gr.Clear(Color.FromArgb(255, 140, 90, 40));
                        int line = g == "kr1" ? 880 : 640;
                        if (g == "kro") gr.FillRectangle(new SolidBrush(sea), 6, 6, 1920, 200);
                        else gr.FillRectangle(new SolidBrush(sea), 6, 6 + line, 1920, 1080 - line);
                        for (int i = 0; i < 40; i++) gr.FillEllipse(new SolidBrush(Color.FromArgb(255, 60 + i * 3, 120, 50 + i)), 6 + i * 47, 6 + (i * 37) % 500, 30, 20);
                    }
                    if (tweak == 1 && g == "kro") bmp.SetPixel(6 + 900, 6 + 700, Color.FromArgb(255, 1, 2, 3));
                    if (seeThrough && g == "kro")
                        for (int x = 100; x < 300; x++) { var c = bmp.GetPixel(6 + x, 6); bmp.SetPixel(6 + x, 6, Color.FromArgb(128, c.R, c.G, c.B)); }
                    if (seeThrough && g == "krf")
                        for (int y = 500; y < 600; y++) { var c = bmp.GetPixel(6, 6 + y); bmp.SetPixel(6, 6 + y, Color.FromArgb(100, c.R, c.G, c.B)); }
                    bmp.Save(Path.Combine(dir, "screen_map-1.png"), ImageFormat.Png);
                }
                if (g == "kro")
                    using (var bmp = new Bitmap(2048, 2048, PixelFormat.Format32bppArgb))
                    {
                        using (var gr = Graphics.FromImage(bmp))
                        {
                            gr.Clear(Color.FromArgb(0, 0, 0, 0));
                            gr.FillEllipse(new SolidBrush(Color.FromArgb(200, 230, 230, 235)), 20, 1440, 320, 250);
                            gr.FillEllipse(new SolidBrush(Color.FromArgb(160, 220, 225, 230)), 1210, 95, 350, 260);
                        }
                        bmp.Save(Path.Combine(dir, "screen_map-2.png"), ImageFormat.Png);
                    }
                d[g] = new WorldSource { Game = g, ArtDir = dir, Map = new ArtFrame { page = "screen_map-1.png", x = 6, y = 6, w = 1920, h = 1080, fw = 1920, fh = 1080, pw = 2048, ph = 2048 } };
            }
            return d;
        }
    }
}
