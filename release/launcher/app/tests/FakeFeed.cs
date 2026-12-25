// A tiny HTTP/1.1 server on 127.0.0.1 for the update tests: one request per
// connection, answers from a handler. Never listens on anything but loopback.
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

namespace CoopLauncher
{
    internal sealed class FakeResp
    {
        public int Status = 200;
        public byte[] Body = new byte[0];
        public string ETag, Location;
        public int DripMs;      // > 0: send the body one byte at a time, this far apart
    }

    internal sealed class FakeFeed : IDisposable
    {
        readonly TcpListener _l;
        readonly Thread _t;
        public readonly int Port;
        public int Requests;
        public readonly List<string> Log = new List<string>();
        public Func<string, string, FakeResp> Handler = (path, inm) => new FakeResp { Status = 404 };

        public FakeFeed()
        {
            _l = new TcpListener(IPAddress.Loopback, 0);
            _l.Start();
            Port = ((IPEndPoint)_l.LocalEndpoint).Port;
            _t = new Thread(Loop) { IsBackground = true };
            _t.Start();
        }

        public string Base { get { return "http://127.0.0.1:" + Port; } }

        void Loop()
        {
            while (true)
            {
                TcpClient c;
                try { c = _l.AcceptTcpClient(); }
                catch (Exception) { return; }
                using (c)
                {
                    try { Serve(c); } catch (Exception) { }
                }
            }
        }

        void Serve(TcpClient c)
        {
            var s = c.GetStream();
            var head = new StringBuilder();
            var one = new byte[1];
            while (head.Length < 65536 && !head.ToString().EndsWith("\r\n\r\n"))
            {
                if (s.Read(one, 0, 1) != 1) return;
                head.Append((char)one[0]);
            }
            var lines = head.ToString().Split(new[] { "\r\n" }, StringSplitOptions.None);
            string path = lines[0].Split(' ')[1], inm = null;
            foreach (var l in lines)
                if (l.StartsWith("If-None-Match:", StringComparison.OrdinalIgnoreCase)) inm = l.Substring(14).Trim();
            lock (Log) { Requests++; Log.Add(path + (inm != null ? " inm" : "")); }
            var r = Handler(path, inm);
            var h = new StringBuilder();
            h.Append("HTTP/1.1 " + r.Status + " X\r\nContent-Length: " + r.Body.Length + "\r\nConnection: close\r\n");
            if (r.ETag != null) h.Append("ETag: " + r.ETag + "\r\n");
            if (r.Location != null) h.Append("Location: " + r.Location + "\r\n");
            h.Append("\r\n");
            var hb = Encoding.ASCII.GetBytes(h.ToString());
            s.Write(hb, 0, hb.Length);
            if (r.DripMs > 0)
            {
                foreach (byte b in r.Body)
                {
                    s.WriteByte(b);
                    s.Flush();
                    Thread.Sleep(r.DripMs);
                }
            }
            else s.Write(r.Body, 0, r.Body.Length);
            s.Flush();
        }

        public void Dispose()
        {
            _l.Stop();
        }
    }
}
