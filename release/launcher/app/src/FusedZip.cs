// Read-only reader for the zip appended to a Love "fused" game exe.
//
// .NET's ZipArchive refuses these files (it does not allow for the exe bytes in
// front of the zip, so the central directory offsets look wrong). This reader
// finds the end-of-central-directory record, works out how far the zip is shifted,
// and reads entries from there. It never writes. The co-op installer (StubInstall.cs)
// also reads a whole file from memory with it, so the bytes it checks are the bytes
// it writes.
//
// Names are read the way Python's zipfile reads them (S198 notes 1-2): cut at a NUL,
// then `\` turned into `/`. A repeated name (after that) sets HasDuplicates; Find
// returns the last one, as zipfile does.
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Text;

namespace CoopLauncher
{
    internal sealed class ZipEntryInfo
    {
        public string Name;         // normalized: cut at NUL, \ -> /
        public byte[] RawName;      // as stored in the central directory
        public int Flags;           // central directory general purpose flags
        public int Method;          // 0 stored, 8 deflate
        public int DosTime, DosDate;
        public uint ExternalAttr;
        public long CompressedSize;
        public long Size;
        public uint Crc;
        public long LocalHeaderOffset;  // as written in the zip, before the shift
        public long AbsOffset;          // where the local header is in the file
    }

    internal sealed class FusedZip : IDisposable
    {
        const uint EocdSig = 0x06054b50;
        const uint CentralSig = 0x02014b50;
        const uint LocalSig = 0x04034b50;
        const int EocdSize = 22;
        const int MaxComment = 0xFFFF;
        const long MaxEntryBytes = 256L * 1024 * 1024;  // no single game file is near this

        readonly Stream _fs;
        readonly long _shift;
        long _centralStart;
        bool _duplicates;
        readonly Dictionary<string, ZipEntryInfo> _entries = new Dictionary<string, ZipEntryInfo>(StringComparer.Ordinal);
        readonly List<ZipEntryInfo> _ordered = new List<ZipEntryInfo>();

        public FusedZip(string path) : this(new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) { }

        // A whole file already read into memory (never copied again).
        public FusedZip(byte[] data) : this(new MemoryStream(data, false)) { }

        FusedZip(Stream s)
        {
            _fs = s;
            try
            {
                _shift = ReadDirectory();
            }
            catch
            {
                _fs.Dispose();
                throw;
            }
        }

        public IList<ZipEntryInfo> Entries { get { return _ordered; } }
        public bool HasDuplicates { get { return _duplicates; } }
        public long Length { get { return _fs.Length; } }
        // Where the central directory starts in the file (zipfile's start_dir).
        public long CentralStart { get { return _centralStart; } }

        // The bytes in front of the first entry: the Love exe the zip is fused to.
        public long StubSize
        {
            get
            {
                long min = long.MaxValue;
                foreach (var e in _ordered) min = Math.Min(min, e.AbsOffset);
                return _ordered.Count == 0 ? 0 : min;
            }
        }

        public byte[] ReadHead(long count)
        {
            if (count > int.MaxValue) throw new InvalidDataException("the exe part of the file is too large");
            return ReadAt(0, (int)count);
        }

        public ZipEntryInfo Find(string name)
        {
            ZipEntryInfo e;
            return _entries.TryGetValue(name, out e) ? e : null;
        }

        public bool HasPrefix(string prefix)
        {
            foreach (var e in _ordered)
                if (e.Name.StartsWith(prefix, StringComparison.Ordinal)) return true;
            return false;
        }

        long ReadDirectory()
        {
            long len = _fs.Length;
            if (len < EocdSize) throw new InvalidDataException("file too small to hold a zip");
            int tailLen = (int)Math.Min(len, EocdSize + MaxComment);
            byte[] tail = ReadAt(len - tailLen, tailLen);
            int pos = -1;
            for (int i = tailLen - EocdSize; i >= 0; i--)
            {
                if (BitConverter.ToUInt32(tail, i) == EocdSig) { pos = i; break; }
            }
            if (pos < 0) throw new InvalidDataException("no zip found at the end of the file");
            int count = BitConverter.ToUInt16(tail, pos + 10);
            long cdSize = BitConverter.ToUInt32(tail, pos + 12);
            long cdOffset = BitConverter.ToUInt32(tail, pos + 16);
            if (count == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF)
                throw new InvalidDataException("zip64 archives are not supported");
            long eocdPos = len - tailLen + pos;
            long shift = eocdPos - cdSize - cdOffset;
            if (shift < 0) throw new InvalidDataException("central directory offsets are out of range");

            _centralStart = cdOffset + shift;
            byte[] cd = ReadAt(cdOffset + shift, (int)cdSize);
            int p = 0;
            for (int i = 0; i < count; i++)
            {
                if (p + 46 > cd.Length || BitConverter.ToUInt32(cd, p) != CentralSig)
                    throw new InvalidDataException("central directory is damaged");
                var e = new ZipEntryInfo();
                int flags = BitConverter.ToUInt16(cd, p + 8);
                e.Flags = flags;
                e.Method = BitConverter.ToUInt16(cd, p + 10);
                e.DosTime = BitConverter.ToUInt16(cd, p + 12);
                e.DosDate = BitConverter.ToUInt16(cd, p + 14);
                e.Crc = BitConverter.ToUInt32(cd, p + 16);
                e.CompressedSize = BitConverter.ToUInt32(cd, p + 20);
                e.Size = BitConverter.ToUInt32(cd, p + 24);
                int nameLen = BitConverter.ToUInt16(cd, p + 28);
                int extraLen = BitConverter.ToUInt16(cd, p + 30);
                int commentLen = BitConverter.ToUInt16(cd, p + 32);
                e.ExternalAttr = BitConverter.ToUInt32(cd, p + 38);
                e.LocalHeaderOffset = BitConverter.ToUInt32(cd, p + 42);
                e.AbsOffset = e.LocalHeaderOffset + shift;
                if (p + 46 + nameLen > cd.Length) throw new InvalidDataException("central directory is damaged");
                e.RawName = new byte[nameLen];
                Buffer.BlockCopy(cd, p + 46, e.RawName, 0, nameLen);
                Encoding enc = (flags & 0x800) != 0 ? Encoding.UTF8 : Encoding.GetEncoding(437);
                e.Name = Normalize(enc.GetString(cd, p + 46, nameLen));
                p += 46 + nameLen + extraLen + commentLen;
                _ordered.Add(e);
                if (_entries.ContainsKey(e.Name)) _duplicates = true;
                _entries[e.Name] = e;
            }
            return shift;
        }

        // zipfile's ZipInfo: the name ends at a NUL, and Windows' separator becomes '/'.
        public static string Normalize(string name)
        {
            int nul = name.IndexOf('\0');
            if (nul >= 0) name = name.Substring(0, nul);
            return name.Replace('\\', '/');
        }

        byte[] ReadAt(long offset, int count)
        {
            if (offset < 0 || offset + count > _fs.Length) throw new InvalidDataException("read past the end of the file");
            var buf = new byte[count];
            _fs.Seek(offset, SeekOrigin.Begin);
            int got = 0;
            while (got < count)
            {
                int n = _fs.Read(buf, got, count - got);
                if (n <= 0) throw new EndOfStreamException();
                got += n;
            }
            return buf;
        }

        public byte[] Read(string name)
        {
            var e = Find(name);
            if (e == null) throw new FileNotFoundException("not in the game's zip: " + name);
            return Read(e);
        }

        public byte[] Read(ZipEntryInfo e)
        {
            byte[] raw;
            return Read(e, out raw);
        }

        // The entry's bytes, CRC checked, and its stored (compressed) bytes.
        public byte[] Read(ZipEntryInfo e, out byte[] raw)
        {
            if (e.Size > MaxEntryBytes || e.CompressedSize > MaxEntryBytes)
                throw new InvalidDataException("zip entry too large: " + e.Name);
            if ((e.Flags & 0x1) != 0) throw new InvalidDataException("encrypted entry: " + e.Name);
            // A STORED entry is its bytes: two sizes that disagree mean a damaged or crafted
            // directory (S197-7). Checked before anything is read.
            if (e.Method == 0 && e.CompressedSize != e.Size) throw new InvalidDataException("stored entry sizes differ: " + e.Name);
            byte[] lh = ReadAt(e.AbsOffset, 30);
            if (BitConverter.ToUInt32(lh, 0) != LocalSig) throw new InvalidDataException("local header is damaged: " + e.Name);
            int nameLen = BitConverter.ToUInt16(lh, 26);
            int extraLen = BitConverter.ToUInt16(lh, 28);
            // zipfile refuses an entry whose local name differs from the directory's.
            byte[] localName = ReadAt(e.AbsOffset + 30, nameLen);
            if (!SameBytes(localName, e.RawName)) throw new InvalidDataException("local header name differs from the directory: " + e.Name);
            long dataPos = e.AbsOffset + 30 + nameLen + extraLen;
            raw = ReadAt(dataPos, (int)e.CompressedSize);
            byte[] data;
            if (e.Method == 0)
            {
                data = raw;
            }
            else if (e.Method == 8)
            {
                data = new byte[e.Size];
                using (var ds = new DeflateStream(new MemoryStream(raw), CompressionMode.Decompress))
                {
                    int got = 0;
                    while (got < data.Length)
                    {
                        int n = ds.Read(data, got, data.Length - got);
                        if (n <= 0) break;
                        got += n;
                    }
                    if (got != data.Length) throw new InvalidDataException("entry is shorter than its size: " + e.Name);
                }
            }
            else
            {
                throw new InvalidDataException("unsupported compression in " + e.Name);
            }
            if (Crc32.Compute(data) != e.Crc) throw new InvalidDataException("CRC mismatch in " + e.Name);
            return data;
        }

        static bool SameBytes(byte[] a, byte[] b)
        {
            if (a.Length != b.Length) return false;
            for (int i = 0; i < a.Length; i++) if (a[i] != b[i]) return false;
            return true;
        }

        public void Dispose() { _fs.Dispose(); }
    }

    internal static class Crc32
    {
        static readonly uint[] Table = MakeTable();

        static uint[] MakeTable()
        {
            var t = new uint[256];
            for (uint i = 0; i < 256; i++)
            {
                uint c = i;
                for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320u ^ (c >> 1) : c >> 1;
                t[i] = c;
            }
            return t;
        }

        public static uint Compute(byte[] data)
        {
            uint c = 0xFFFFFFFFu;
            for (int i = 0; i < data.Length; i++) c = Table[(c ^ data[i]) & 0xFF] ^ (c >> 8);
            return c ^ 0xFFFFFFFFu;
        }
    }
}
