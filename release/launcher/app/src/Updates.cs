// The launcher's update check against GitHub Releases (release/docs/updates.md section 5).
//
// The repo owner and name are fixed when the launcher is built; the page can only ask
// "check" or "check now". Everything from the network is untrusted:
//   - HTTPS only (TLS 1.2+), and redirects are followed by hand, only to GitHub's hosts;
//   - every response is size-capped; the tag must be vMAJOR.MINOR.PATCH;
//   - a download is checked against SHA256SUMS.txt before anything opens it;
//   - failures are quiet: the result says "unknown" and the launcher works offline.
//   - SHA256SUMS.txt must carry a valid ECDSA P-256 signature (SHA256SUMS.txt.sig) from
//     the release key pinned at build time before anything in it is used; a build with
//     no key takes no download and no latest changelog;
//   - the "Check for updates" switch off means no request at all.
// SelfUpdate.cs applies a downloaded update.
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Web.Script.Serialization;

namespace CoopLauncher
{
    internal sealed class UpdateFeed
    {
        public readonly string ApiBase;          // https://api.github.com (tests: http://127.0.0.1:<port>)
        public readonly string DownloadBase;     // https://github.com (tests: the same loopback server)
        public readonly string Owner, Repo;
        public readonly string[] Hosts;          // hosts a request or redirect may go to
        public readonly bool LoopbackHttp;       // tests only: plain http to 127.0.0.1
        static readonly Regex OwnerRx = new Regex(@"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})\z");
        static readonly Regex RepoRx = new Regex(@"^[A-Za-z0-9._-]{1,100}\z");

        public UpdateFeed(string apiBase, string downloadBase, string owner, string repo, string[] hosts, bool loopbackHttp)
        {
            if (!OwnerRx.IsMatch(owner ?? "") || !RepoRx.IsMatch(repo ?? "") || repo == "." || repo == "..")
                throw new ArgumentException("bad release repo name");
            ApiBase = apiBase.TrimEnd('/');
            DownloadBase = downloadBase.TrimEnd('/');
            Owner = owner;
            Repo = repo;
            Hosts = hosts;
            LoopbackHttp = loopbackHttp;
        }

        // GitHub's API host, its site, and its release-asset download hosts.
        public static readonly string[] GitHubHosts =
            { "api.github.com", "github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com" };

        public static UpdateFeed FromBuild()
        {
            string owner = BuildInfo.ReleaseOwner, repo = BuildInfo.ReleaseRepo;
            if (owner == null || repo == null) return null;
#if TESTRUN
            // TASK-176: a -TestRun build made with -TestFeed reads the self-update kit's feed on
            // 127.0.0.1 (API and downloads from the one server). No other build has this code.
            string test = BuildInfo.TestFeedBase;   // a local: the const may be null (CS0162)
            if (test != null) return new UpdateFeed(test, test, owner, repo, null, true);
#endif
            return new UpdateFeed("https://api.github.com", "https://github.com", owner, repo, GitHubHosts, false);
        }

        static readonly Regex AssetNameRx = new Regex(@"^[A-Za-z0-9._-]{1,120}\z");

        // An asset's first hop must be this repo's own release download link for this tag;
        // only the redirects after it may go to GitHub's asset hosts (S176-3).
        public bool AssetOk(string tag, string name, string link)
        {
            if (SemVer.ParseTag(tag) == null || name == null || !AssetNameRx.IsMatch(name) || link == null) return false;
            string want = DownloadBase + "/" + Owner + "/" + Repo + "/releases/download/" + tag + "/" + name;
            Uri u;
            return string.Equals(link, want, StringComparison.Ordinal) && Uri.TryCreate(link, UriKind.Absolute, out u) && Allowed(u);
        }

        public bool Allowed(Uri u)
        {
            if (u == null || !u.IsAbsoluteUri) return false;
            if (LoopbackHttp) return (u.Scheme == "http" || u.Scheme == "https") && u.Host == "127.0.0.1";
            if (u.Scheme != "https" || !u.IsDefaultPort) return false;
            return Array.IndexOf(Hosts, u.Host.ToLowerInvariant()) >= 0;
        }
    }

    internal sealed class Updater
    {
        const int MaxApiBytes = 1024 * 1024;
        const int MaxTextBytes = 1024 * 1024;
        const int MaxZipBytes = 100 * 1024 * 1024;
        const int MaxRedirects = 5;
        public int DeadlineMs = 30000;                 // whole request, all hops and reads: API and text files
        public int ZipDeadlineMs = 10 * 60 * 1000;     // the zip (100 MB at about 170 KB/s)
        static readonly TimeSpan CacheFor = TimeSpan.FromHours(6);     // keeps well under 60 requests/hour
        static readonly TimeSpan CheckNowGap = TimeSpan.FromMinutes(1);
        public const string SumsName = "SHA256SUMS.txt";
        public const string ChangelogName = "CHANGELOG.md";
        public const string SigName = "SHA256SUMS.txt.sig";
        const int MaxSigBytes = 1024;

        readonly UpdateFeed _feed;
        readonly int[] _current;
        readonly string _dir;            // %LOCALAPPDATA%\CoopModLauncher (tests: a temp folder)
        public int TimeoutMs = 10000;
        public Func<DateTime> Now = () => DateTime.UtcNow;

        readonly byte[] _key;            // the release key's public half (EccPublicBlob), or null: fail closed
        public bool Enabled = true;      // Settings, Launcher, "Check for updates": off means no request at all

        public Updater(UpdateFeed feed, string currentVersion, string dataDir, byte[] releaseKey)
        {
            _feed = feed;
            _current = SemVer.Parse(currentVersion);
            if (_current == null) throw new ArgumentException("bad launcher version");
            _dir = dataDir;
            _key = releaseKey;
        }

        // ---------- the release key ----------

        // The public key pinned by build.ps1 (release/keys/release-signing.pub), or null while
        // it is still the placeholder.
        public static byte[] KeyFromBuild()
        {
            string b64 = BuildInfo.ReleasePublicKey;
            return ParseKey(b64);
        }

        // An EccPublicBlob for P-256: "ECS1", length 32, X, Y (72 bytes).
        public static byte[] ParseKey(string b64)
        {
            if (b64 == null) return null;
            byte[] k;
            try { k = Convert.FromBase64String(b64.Trim()); }
            catch (FormatException) { return null; }
            if (k.Length != 72 || k[0] != 0x45 || k[1] != 0x43 || k[2] != 0x53 || k[3] != 0x31 || k[4] != 32 || k[5] != 0 || k[6] != 0 || k[7] != 0) return null;
            return k;
        }

        // The signature file is one line: the base64 of the 64-byte (r, s) signature over the
        // exact bytes of SHA256SUMS.txt. Throws unless it verifies with the pinned key.
        public static void VerifySums(byte[] key, byte[] sums, byte[] sigFile)
        {
            if (key == null) throw new InvalidDataException("this launcher has no release key, so it can't check that an update is genuine");
            if (sigFile == null || sigFile.Length > MaxSigBytes) throw new InvalidDataException("no signature");
            byte[] sig;
            try { sig = Convert.FromBase64String(Encoding.ASCII.GetString(sigFile).Trim()); }
            catch (FormatException) { throw new InvalidDataException("the signature isn't readable"); }
            if (sig.Length != 64) throw new InvalidDataException("the signature isn't readable");
            using (var k = CngKey.Import(key, CngKeyBlobFormat.EccPublicBlob))
            using (var ec = new ECDsaCng(k))
            {
                ec.HashAlgorithm = CngAlgorithm.Sha256;
                if (!ec.VerifyData(sums, sig)) throw new InvalidDataException("the release signature doesn't match");
            }
        }

        public bool HasKey { get { return _key != null; } }

        string CachePath { get { return Path.Combine(_dir, "update.json"); } }
        public string LatestChangelogPath { get { return Path.Combine(_dir, "changelog-latest.md"); } }

        internal sealed class Cache
        {
            public long checkedTicks, triedTicks;
            public string etag, tag;
            public Dictionary<string, string> assets = new Dictionary<string, string>();
            public string changelogTag;     // tag whose verified CHANGELOG.md is in changelog-latest.md
        }

        Cache LoadCache()
        {
            try
            {
                if (File.Exists(CachePath))
                {
                    var c = new JavaScriptSerializer().Deserialize<Cache>(File.ReadAllText(CachePath, Encoding.UTF8));
                    if (CacheOk(c)) return c;
                    Log.Info("update.json not used: it holds values a check never writes");
                }
            }
            catch (Exception) { }
            return new Cache();
        }

        // A local file: anything a check wouldn't have written means start over (S176-2).
        bool CacheOk(Cache c)
        {
            if (c == null || c.assets == null) return false;
            long max = DateTime.MaxValue.Ticks;
            if (c.checkedTicks < 0 || c.checkedTicks > max || c.triedTicks < 0 || c.triedTicks > max) return false;
            if (c.tag != null && SemVer.ParseTag(c.tag) == null) return false;
            if (c.changelogTag != null && SemVer.ParseTag(c.changelogTag) == null) return false;
            if (c.assets.Count > 20 || (c.assets.Count > 0 && c.tag == null)) return false;
            foreach (var kv in c.assets)
                if (_feed == null || !_feed.AssetOk(c.tag, kv.Key, kv.Value)) return false;
            return true;
        }

        void SaveCache(Cache c)
        {
            Directory.CreateDirectory(_dir);
            string tmp = CachePath + ".tmp";
            File.WriteAllText(tmp, new JavaScriptSerializer().Serialize(c), new UTF8Encoding(false));
            if (File.Exists(CachePath)) File.Replace(tmp, CachePath, null, true);
            else File.Move(tmp, CachePath);
        }

        // ---------- check ----------

        public Dictionary<string, object> Check(bool now)
        {
            bool newer = _friend != null && SemVer.Compare(_friend, _current) > 0;
            if (_friendPending && (!newer || (Enabled && _feed != null)))
            {
                _friendPending = false;
                now |= newer;
            }
            var o = CheckFeed(now);
            if (newer && _feed != null && !Enabled) o["message"] = "Updates are off. Your friend has v" + SemVer.Text(_friend) + ".";
            return o;
        }

        Dictionary<string, object> CheckFeed(bool now)
        {
            var o = new Dictionary<string, object> { { "current", SemVer.Text(_current) } };
            if (_feed == null)
            {
                o["state"] = "off";
                o["message"] = "Update checks aren't set up in this build.";
                return o;
            }
            if (!Enabled)
            {
                o["state"] = "disabled";
                o["message"] = "Update checks are off (Settings, Launcher).";
                return o;
            }
            var c = LoadCache();
            var t = Now();
            bool fresh = c.tag != null && t - new DateTime(c.checkedTicks, DateTimeKind.Utc) < CacheFor;
            bool tooSoon = t - new DateTime(c.triedTicks, DateTimeKind.Utc) < CheckNowGap;
            string error = null;
            if (!(fresh && !now) && !(now && tooSoon))
            {
                c.triedTicks = t.Ticks;
                try
                {
                    Fetch(c);
                    c.checkedTicks = t.Ticks;
                }
                catch (Exception ex)
                {
                    error = ex.Message;
                    Log.Info("update check failed: " + ex.Message);
                }
                try { SaveCache(c); } catch (Exception) { }
            }
            if (c.checkedTicks > 0) o["checked"] = new DateTime(c.checkedTicks, DateTimeKind.Utc).ToString("yyyy-MM-dd HH:mm") + " UTC";
            var latest = SemVer.ParseTag(c.tag);
            if (error != null && latest == null)
            {
                o["state"] = "unknown";
                o["message"] = "Couldn't check for updates.";
                return o;
            }
            if (latest == null)
            {
                o["state"] = "unknown";
                o["message"] = "No release found yet.";
                return o;
            }
            o["latest"] = SemVer.Text(latest);
            int cmp = SemVer.Compare(latest, _current);
            o["state"] = cmp > 0 ? "newer" : cmp == 0 ? "same" : "older";
            if (error != null) o["message"] = "Couldn't check just now; this is from the last check.";
            return o;
        }

        // The mod's update hint (TASK-258): the host's version after a refused join. Each new hint
        // that is newer than this launcher makes the next check skip the 6-hour cache, once (the
        // 1-minute gap still holds). With checks off nothing is sent; the result says so, and the
        // hint waits until checks are on. The version is only compared and shown, never put in a
        // URL or a path (S258-4). Callers hold the same lock as for Check.
        int[] _friend;
        bool _friendPending;
        public void Hint(int[] friend)
        {
            if (friend == null) return;
            _friend = friend;
            _friendPending = true;
        }

        // GET releases/latest. Throws on anything unusual; the caller keeps quiet.
        void Fetch(Cache c)
        {
            string url = _feed.ApiBase + "/repos/" + _feed.Owner + "/" + _feed.Repo + "/releases/latest";
            var r = Get(url, MaxApiBytes, c.tag != null ? c.etag : null, "application/vnd.github+json", DeadlineMs);
            if (r.Status == 304)
            {
                // Same release; still take its changelog if an earlier try failed.
                if (c.tag != null && c.changelogTag != c.tag) FetchChangelog(c);
                return;
            }
            if (r.Status != 200) throw new InvalidOperationException("the release feed answered " + r.Status);
            object parsed;
            try { parsed = new JavaScriptSerializer().DeserializeObject(Encoding.UTF8.GetString(r.Body)); }
            catch (Exception) { throw new InvalidOperationException("the release feed sent something that isn't JSON"); }
            var j = parsed as Dictionary<string, object>;
            object tagObj, assetsObj;
            string tag = j != null && j.TryGetValue("tag_name", out tagObj) ? tagObj as string : null;
            if (SemVer.ParseTag(tag) == null) throw new InvalidOperationException("the latest release has a tag this launcher doesn't understand");
            var assets = new Dictionary<string, string>();
            if (j.TryGetValue("assets", out assetsObj) && assetsObj is System.Collections.IEnumerable)
            {
                foreach (var a in (System.Collections.IEnumerable)assetsObj)
                {
                    var d = a as Dictionary<string, object>;
                    if (d == null) continue;
                    object n, u;
                    string name = d.TryGetValue("name", out n) ? n as string : null;
                    string link = d.TryGetValue("browser_download_url", out u) ? u as string : null;
                    if (!_feed.AssetOk(tag, name, link)) continue;
                    if (assets.Count < 20) assets[name] = link;
                }
            }
            c.tag = tag;
            c.etag = r.ETag;
            c.assets = assets;
            if (c.changelogTag != tag) FetchChangelog(c);
        }

        // The latest release's CHANGELOG.md, checked against its SHA256SUMS.txt. Quiet on failure.
        void FetchChangelog(Cache c)
        {
            try
            {
                string sumsUrl, logUrl, sigUrl;
                if (!c.assets.TryGetValue(SumsName, out sumsUrl) || !c.assets.TryGetValue(ChangelogName, out logUrl) || !c.assets.TryGetValue(SigName, out sigUrl)) return;
                if (_key == null) throw new InvalidDataException("no release key in this build");
                byte[] sumsBytes = GetOk(sumsUrl, MaxTextBytes);
                VerifySums(_key, sumsBytes, GetOk(sigUrl, MaxSigBytes));   // before ParseSums reads a byte of it
                var sums = ParseSums(sumsBytes);
                byte[] log = GetOk(logUrl, MaxTextBytes);
                string want;
                if (!sums.TryGetValue(ChangelogName, out want) || ModInstaller.FileSha256Bytes(log) != want) throw new InvalidDataException("CHANGELOG.md doesn't match SHA256SUMS.txt");
                Changelog.Parse(log);   // must parse, or it isn't kept
                Directory.CreateDirectory(_dir);
                // Temp file, then replace: the Changelog tab reads it without the update lock.
                string tmp = LatestChangelogPath + ".tmp";
                File.WriteAllBytes(tmp, log);
                if (File.Exists(LatestChangelogPath)) File.Replace(tmp, LatestChangelogPath, null, true);
                else File.Move(tmp, LatestChangelogPath);
                c.changelogTag = c.tag;
            }
            catch (Exception ex)
            {
                Log.Info("latest changelog not taken: " + ex.Message);
            }
        }

        // ---------- download ----------

        // Downloads the newer release into updates\X.Y.Z\ and checks it: the signature over
        // SHA256SUMS.txt first, then the zip's hash, taken while it streams to disk. Returns
        // the zip's path, and in zipSha the hash that matched the signed list (kept in memory for
        // Stage, S176-6). On any mismatch everything downloaded is deleted.
        public string Download()
        {
            string sha;
            return Download(out sha);
        }

        public string Download(out string zipSha)
        {
            zipSha = null;
            if (_feed == null) throw new InvalidOperationException("Update checks aren't set up in this build.");
            if (!Enabled) throw new InvalidOperationException("Update checks are off (Settings, Launcher).");
            if (_key == null) throw new InvalidOperationException("This launcher can't check that an update is genuine (no release key in this build). Get the new version from the release page.");
            var c = LoadCache();
            var latest = SemVer.ParseTag(c.tag);
            if (latest == null || SemVer.Compare(latest, _current) <= 0) throw new InvalidOperationException("There is no newer version to download.");
            string ver = SemVer.Text(latest);
            // The version is in the zip's name, so an old signed release can't pass for a newer one.
            var zipRx = new Regex("^[A-Za-z0-9._-]{1,80}-" + Regex.Escape(ver) + @"-win64\.zip\z");
            string zipName = null;
            foreach (var name in c.assets.Keys)
            {
                if (!zipRx.IsMatch(name)) continue;
                if (zipName != null) throw new InvalidOperationException("The release looks wrong (two zips); not updating.");
                zipName = name;
            }
            if (zipName == null || !c.assets.ContainsKey(SumsName) || !c.assets.ContainsKey(SigName)) throw new InvalidOperationException("The release looks wrong (files missing); not updating.");

            string folder = Path.Combine(_dir, "updates", ver);
            SelfUpdate.DeleteTree(folder);
            Directory.CreateDirectory(folder);
            long free = new DriveInfo(Path.GetPathRoot(Path.GetFullPath(folder))).AvailableFreeSpace;
            if (free < MaxZipBytes + 64L * 1024 * 1024) throw new InvalidOperationException("Not enough free disk space for the update (" + (free / (1024 * 1024)) + " MB free).");
            string zipPath = Path.Combine(folder, zipName);
            try
            {
                byte[] sumsBytes = GetOk(c.assets[SumsName], MaxTextBytes);
                VerifySums(_key, sumsBytes, GetOk(c.assets[SigName], MaxSigBytes));
                var sums = ParseSums(sumsBytes);
                string want;
                if (!sums.TryGetValue(zipName, out want)) throw new InvalidDataException("no checksum for the zip");
                StreamChecked(c.assets[zipName], want, zipPath);
                zipSha = want;
                File.WriteAllBytes(Path.Combine(folder, SumsName), sumsBytes);
                Log.Info("update " + ver + " downloaded and checked");
                return zipPath;
            }
            catch (Exception ex)
            {
                try { SelfUpdate.DeleteTree(folder); } catch (Exception) { }
                Log.Info("update download refused: " + ex.Message);
                throw new InvalidOperationException("The download was damaged or changed; not updating.");
            }
        }

        // Streams the zip to <zipPath>.part, hashing it on the way, and keeps it only if the hash
        // is want (from the signed list).
        void StreamChecked(string url, string want, string zipPath)
        {
            string part = zipPath + ".part";
            string have;
            using (var sha = SHA256.Create())
            {
                using (var fs = new FileStream(part, FileMode.CreateNew, FileAccess.Write))
                {
                    var r = Get(url, MaxZipBytes, null, "application/octet-stream", ZipDeadlineMs, (b, n) =>
                    {
                        sha.TransformBlock(b, 0, n, null, 0);
                        fs.Write(b, 0, n);
                    });
                    if (r.Status != 200) throw new InvalidOperationException("download answered " + r.Status);
                    fs.Flush(true);
                }
                sha.TransformFinalBlock(new byte[0], 0, 0);
                have = BitConverter.ToString(sha.Hash).Replace("-", "");
            }
            if (have != want) throw new InvalidDataException("the zip doesn't match its checksum");
            File.Move(part, zipPath);
        }

        // First-run setup (Setup.cs): this build's own release, by its tag v<version>, from the
        // pinned repo's download path (no API call). As install.ps1 does it: the signature over
        // SHA256SUMS.txt first (before a byte of it is read), then the zip, the one the signed
        // list names for this version, hashed while it streams to disk. Into folder (made
        // empty); on any problem it is deleted. Returns the zip, and in zipSha the matching hash.
        public string DownloadOwn(string folder, out string zipSha)
        {
            zipSha = null;
            if (_feed == null) throw new InvalidOperationException("This launcher build has no release feed, so it can't fetch the rest of its files.");
            if (_key == null) throw new InvalidOperationException("This launcher build has no release key, so it can't check a download is genuine.");
            string ver = SemVer.Text(_current), tag = "v" + ver;
            string baseUrl = _feed.DownloadBase + "/" + _feed.Owner + "/" + _feed.Repo + "/releases/download/" + tag + "/";
            var zipRx = new Regex("^[A-Za-z0-9._-]{1,80}-" + Regex.Escape(ver) + @"-win64\.zip\z");
            SelfUpdate.DeleteTree(folder);
            Directory.CreateDirectory(folder);
            try
            {
                long free = new DriveInfo(Path.GetPathRoot(Path.GetFullPath(folder))).AvailableFreeSpace;
                if (free < MaxZipBytes + 64L * 1024 * 1024) throw new InvalidOperationException("not enough free disk space (" + (free / (1024 * 1024)) + " MB free)");
                foreach (var n in new[] { SumsName, SigName })
                    if (!_feed.AssetOk(tag, n, baseUrl + n)) throw new InvalidOperationException("the release address isn't the pinned one");
                byte[] sumsBytes = GetOk(baseUrl + SumsName, MaxTextBytes);
                VerifySums(_key, sumsBytes, GetOk(baseUrl + SigName, MaxSigBytes));
                var sums = ParseSums(sumsBytes);
                string zipName = null;
                foreach (var name in sums.Keys)
                {
                    if (!zipRx.IsMatch(name)) continue;
                    if (zipName != null) throw new InvalidDataException("the signed list names two zips");
                    zipName = name;
                }
                if (zipName == null) throw new InvalidDataException("the signed list names no zip for version " + ver);
                if (!_feed.AssetOk(tag, zipName, baseUrl + zipName)) throw new InvalidDataException("the zip's address isn't the pinned one");
                string zipPath = Path.Combine(folder, zipName);
                StreamChecked(baseUrl + zipName, sums[zipName], zipPath);
                zipSha = sums[zipName];
                Log.Info("setup: release " + ver + " downloaded and checked");
                return zipPath;
            }
            catch (Exception ex)
            {
                try { SelfUpdate.DeleteTree(folder); } catch (Exception) { }
                Log.Info("setup download refused: " + ex.Message);
                throw new InvalidOperationException("The download didn't check out (" + ex.Message + "). Nothing was installed.");
            }
        }

        // "<64 hex>  <name>" per line; anything else fails.
        static Dictionary<string, string> ParseSums(byte[] data)
        {
            var d = new Dictionary<string, string>();
            var rx = new Regex(@"^([0-9a-fA-F]{64}) [ *]([A-Za-z0-9._-]{1,120})\z");
            foreach (var raw in Encoding.ASCII.GetString(data).Replace("\r\n", "\n").Split('\n'))
            {
                if (raw.Length == 0) continue;
                var m = rx.Match(raw);
                if (!m.Success) throw new InvalidDataException("SHA256SUMS.txt has a line it shouldn't");
                d[m.Groups[2].Value] = m.Groups[1].Value.ToUpperInvariant();
            }
            return d;
        }

        // ---------- HTTP ----------

        internal sealed class Response
        {
            public int Status;
            public byte[] Body = new byte[0];
            public string ETag;
        }

        byte[] GetOk(string url, int max)
        {
            return GetOk(url, max, DeadlineMs);
        }

        byte[] GetOk(string url, int max, int deadlineMs)
        {
            var r = Get(url, max, null, "application/octet-stream", deadlineMs);
            if (r.Status != 200) throw new InvalidOperationException("download answered " + r.Status);
            return r.Body;
        }

        // One deadline covers every hop and every read (S176-1): a server that drips bytes
        // just under the read timeout is cut off when it passes.
        Response Get(string url, int maxBytes, string etag, string accept, int deadlineMs)
        {
            return Get(url, maxBytes, etag, accept, deadlineMs, null);
        }

        // sink: the body goes there piece by piece instead of into Response.Body.
        Response Get(string url, int maxBytes, string etag, string accept, int deadlineMs, Action<byte[], int> sink)
        {
            var clock = System.Diagnostics.Stopwatch.StartNew();
            try { return GetWithin(url, maxBytes, etag, accept, deadlineMs, clock, sink); }
            catch (Exception)
            {
                if (clock.ElapsedMilliseconds >= deadlineMs) throw new InvalidOperationException("the release feed took over " + (deadlineMs / 1000) + " s");
                throw;
            }
        }

        Response GetWithin(string url, int maxBytes, string etag, string accept, int deadlineMs, System.Diagnostics.Stopwatch clock, Action<byte[], int> sink)
        {
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12 | (SecurityProtocolType)12288;   // TLS 1.2 and 1.3
            Uri uri = new Uri(url);
            for (int hop = 0; hop <= MaxRedirects; hop++)
            {
                if (!_feed.Allowed(uri)) throw new InvalidOperationException("refused to go to " + uri.Host);
                int left = deadlineMs - (int)clock.ElapsedMilliseconds;
                if (left <= 0) throw new InvalidOperationException("the release feed took too long");
                var req = (HttpWebRequest)WebRequest.Create(uri);
                req.AllowAutoRedirect = false;
                req.Timeout = Math.Min(TimeoutMs, left);
                req.ReadWriteTimeout = Math.Min(TimeoutMs, left);
                req.KeepAlive = false;
                req.UserAgent = "CoopModLauncher/" + SemVer.Text(_current);
                req.Accept = accept;
                req.Proxy = WebRequest.DefaultWebProxy;
                if (etag != null) req.Headers[HttpRequestHeader.IfNoneMatch] = etag;
                // Abort() at the deadline ends a read that is still waiting for bytes.
                using (new System.Threading.Timer(_ => req.Abort(), null, left, System.Threading.Timeout.Infinite))
                {
                    HttpWebResponse resp;
                    try { resp = (HttpWebResponse)req.GetResponse(); }
                    catch (WebException ex)
                    {
                        resp = ex.Response as HttpWebResponse;
                        if (resp == null) throw new InvalidOperationException("no answer from the release feed (" + ex.Status + ")");
                    }
                    using (resp)
                    {
                        int code = (int)resp.StatusCode;
                        if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308)
                        {
                            string loc = resp.Headers[HttpResponseHeader.Location];
                            Uri next;
                            if (loc == null || !Uri.TryCreate(uri, loc, out next)) throw new InvalidOperationException("a redirect without a place to go");
                            uri = next;
                            etag = null;
                            continue;
                        }
                        var r = new Response { Status = code, ETag = resp.Headers[HttpResponseHeader.ETag] };
                        if (code == 200) r.Body = ReadCapped(resp, maxBytes, clock, deadlineMs, sink);
                        return r;
                    }
                }
            }
            throw new InvalidOperationException("too many redirects");
        }

        static byte[] ReadCapped(HttpWebResponse resp, int max, System.Diagnostics.Stopwatch clock, int deadlineMs, Action<byte[], int> sink)
        {
            if (resp.ContentLength > max) throw new InvalidOperationException("the answer is too large");
            using (var s = resp.GetResponseStream())
            using (var ms = new MemoryStream())
            {
                var buf = new byte[64 * 1024];
                int n;
                long total = 0;
                while ((n = s.Read(buf, 0, buf.Length)) > 0)
                {
                    total += n;
                    if (total > max) throw new InvalidOperationException("the answer is too large");
                    if (clock.ElapsedMilliseconds >= deadlineMs) throw new InvalidOperationException("the release feed took too long");
                    if (sink != null) sink(buf, n);
                    else ms.Write(buf, 0, n);
                }
                return ms.ToArray();
            }
        }
    }

    // rally-update-hint.txt (TASK-258): the mod writes the host's version there ("Quit and
    // update" after a version refusal), in the game's Love save folder next to the slot files.
    // The launcher takes it once at start and deletes it. It holds only MAJOR.MINOR.PATCH,
    // each part 1-4 ASCII digits, no newline; anything else is ignored (and still deleted).
    internal static class UpdateHint
    {
        public const string FileName = "rally-update-hint.txt";
        const int MaxBytes = 64;   // the longest hint, 3 parts of 4 digits and 2 dots, is 14; more is not a hint

        // Every game's save folder (%APPDATA%\<identity>), or none if %APPDATA% is unknown.
        public static List<string> SaveFolders()
        {
            var dirs = new List<string>();
#if RIG_SHOTS
            if (AppInfo.RigShotsDataDir != null) return dirs;   // a shot run reads and deletes no hint
#endif
            string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            if (string.IsNullOrEmpty(appData) || !Path.IsPathRooted(appData)) return dirs;
            foreach (var g in GameSpec.All) dirs.Add(Path.Combine(appData, g.SaveIdentity));
            return dirs;
        }

        // The highest valid hint in these folders, or null. Each hint file found is deleted.
        public static int[] Take(IEnumerable<string> saveFolders)
        {
            int[] best = null;
            foreach (var dir in saveFolders)
            {
                var v = TakeOne(Path.Combine(dir, FileName));
                if (v != null && (best == null || SemVer.Compare(v, best) > 0)) best = v;
            }
            return best;
        }

        static int[] TakeOne(string path)
        {
            try
            {
                var fi = new FileInfo(path);
                if (!fi.Exists) return null;
                // A link is not something the mod writes: leave it alone, unread.
                if ((fi.Attributes & FileAttributes.ReparsePoint) != 0) { Log.Info(FileName + " is a link; not used"); return null; }
                byte[] b = null;
                if (fi.Length <= MaxBytes)
                    using (var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
                    {
                        b = new byte[MaxBytes + 1];
                        int n = 0, r;
                        while (n < b.Length && (r = f.Read(b, n, b.Length - n)) > 0) n += r;
                        Array.Resize(ref b, n);
                    }
                File.Delete(path);
                var v = b == null || b.Length > MaxBytes ? null : SemVer.Parse(Encoding.ASCII.GetString(b));
                Log.Info(v != null ? "update hint: a friend has v" + SemVer.Text(v) : FileName + " ignored: not a version");
                return v;
            }
            catch (IOException ex) { Log.Info(FileName + " not read: " + ex.Message); }
            catch (UnauthorizedAccessException ex) { Log.Info(FileName + " not read: " + ex.Message); }
            return null;
        }
    }
}
