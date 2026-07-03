// FileId.cs — content-based file identity that survives rename/move/copy.
//
// OpenSubtitles-style hash: start from the file size, then add every little-endian
// uint64 word of the first 64KB and the last 64KB (overflow wraps). Only 128KB is
// read regardless of file size, so this is cheap enough to compute on every play.
// Two files get the same id iff size and both ends match — good enough to key
// per-file metadata (scenes, resume position) across renames.
using System;
using System.IO;

namespace Playa;

public static class FileId
{
    const int ChunkSize = 64 * 1024;

    // Hex id "xxxxxxxxxxxxxxxx-<size>", or "" if the file cannot be read.
    public static string Compute(string path)
    {
        try
        {
            using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
            long size = fs.Length;
            ulong hash = (ulong)size;

            hash += SumChunk(fs, 0, (int)Math.Min(ChunkSize, size));
            hash += SumChunk(fs, Math.Max(0, size - ChunkSize), (int)Math.Min(ChunkSize, size));

            return $"{hash:x16}-{size:x}";
        }
        catch { return ""; }
    }

    static ulong SumChunk(FileStream fs, long offset, int count)
    {
        var buf = new byte[ChunkSize + 8];   // zero padding for the trailing partial word
        fs.Seek(offset, SeekOrigin.Begin);
        int read = 0;
        while (read < count)
        {
            int n = fs.Read(buf, read, count - read);
            if (n <= 0) break;
            read += n;
        }
        ulong sum = 0;
        for (int i = 0; i < read; i += 8)
            sum += BitConverter.ToUInt64(buf, i);
        return sum;
    }
}
