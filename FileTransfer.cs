using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Microsoft.Win32.SafeHandles;

public static class ProfileTransfer {
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(SafeFileHandle handle, uint code, IntPtr input,
        int inputSize, IntPtr output, int outputSize, out int written, IntPtr overlapped);

    // Keep holes on NTFS. Hash every logical byte, including the zero ranges.
    public static void MarkSparse(FileStream output) {
        const uint FSCTL_SET_SPARSE = 0x900C4;
        int count;
        if (!DeviceIoControl(output.SafeFileHandle, FSCTL_SET_SPARSE, IntPtr.Zero,
            0, IntPtr.Zero, 0, out count, IntPtr.Zero))
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }

    public static bool IsPrefix(string partial, string source) {
        return IsPrefixOfStream(partial, File.OpenRead(source));
    }

    public static bool IsPrefix(string partial, System.IO.Compression.ZipArchiveEntry entry) {
        return IsPrefixOfStream(partial, entry.Open());
    }

    static bool IsPrefixOfStream(string partial, Stream input) {
        using (var right = input)
        using (var left = File.OpenRead(partial)) {
            var a = new byte[65536];
            var b = new byte[a.Length];
            int n;
            while ((n = left.Read(a, 0, a.Length)) > 0) {
                int read = 0;
                while (read < n) {
                    int more = right.Read(b, read, n - read);
                    if (more == 0) return false;
                    read += more;
                }
                if (!a.AsSpan(0, n).SequenceEqual(b.AsSpan(0, n))) return false;
            }
            return true;
        }
    }

    // Bounded workers for small files going into a brand-new snapshot only.
    // CreateNew cannot replace an existing file. A failed or interrupted batch
    // leaves the entire new snapshot unsealed. Restore and top-up still stage files.
    public sealed class Job {
        public string Source, Destination, Digest, Error;
        public long Length;
        public int Flags;
    }
    public static void SaveBatch(Job[] jobs, string root) {
        // Each batch consists of siblings. Recheck ancestors just before dispatch.
        var parent = new FileInfo(jobs[0].Source).Directory;
        while (parent != null && parent.FullName.Length >= root.Length) {
            if (((int)File.GetAttributes(parent.FullName) & 0x445400) != 0)
                throw new IOException("Unsafe source ancestor: " + parent.FullName);
            parent = parent.Parent;
        }
        var options = new System.Threading.Tasks.ParallelOptions { MaxDegreeOfParallelism = 8 };
        System.Threading.Tasks.Parallel.ForEach(jobs, options, job => {
            try {
                var attributes = File.GetAttributes(job.Source);
                if (((int)attributes & 0x445400) != 0)
                    throw new IOException("Source changed to a link, encrypted or offline file");
                job.Flags = (int)attributes & 3;
                using (var input = File.OpenRead(job.Source)) {
                    if (input.Length != job.Length) throw new IOException("Source size changed");
                    if (RuntimeInformation.IsOSPlatform(OSPlatform.Windows) && ProfileStreamCheck.HasNamedStreams(job.Source))
                        throw new IOException("Additional NTFS data streams cannot be saved");
                    using (var output = new FileStream(job.Destination, FileMode.CreateNew, FileAccess.Write, FileShare.None)) {
                        job.Digest = Copy(input, output, false);
                        output.Flush(true);
                    }
                    File.SetLastWriteTimeUtc(job.Destination, File.GetLastWriteTimeUtc(job.Source));
                }
                using (var check = File.OpenRead(job.Destination))
                using (var sha = SHA256.Create()) {
                    if (check.Length != job.Length ||
                        BitConverter.ToString(sha.ComputeHash(check)).Replace("-", "") != job.Digest)
                        throw new IOException("Size or checksum mismatch");
                }
            } catch (Exception ex) { job.Error = ex.Message; }
        });
    }

    static readonly byte[] zeros = new byte[65536];
    public static string Copy(Stream input, FileStream output, bool sparse) {
        if (sparse) MarkSparse(output);
        byte[] buffer = System.Buffers.ArrayPool<byte>.Shared.Rent(input.CanSeek && input.Length < 65536 ? Math.Max(1024,(int)input.Length) : 1048576);
        try {
            using (var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256)) {
                int n;
                while ((n = input.Read(buffer, 0, buffer.Length)) > 0) {
                    hash.AppendData(buffer, 0, n);
                    if (!sparse) output.Write(buffer, 0, n);
                    else for (int i = 0; i < n; i += zeros.Length) {
                        int length = Math.Min(zeros.Length, n - i);
                        if (buffer.AsSpan(i, length).SequenceEqual(zeros.AsSpan(0, length)))
                            output.Seek(length, SeekOrigin.Current);
                        else output.Write(buffer, i, length);
                    }
                }
                if (sparse) output.SetLength(output.Position);
                return BitConverter.ToString(hash.GetHashAndReset()).Replace("-", "");
            }
        } finally {
            System.Buffers.ArrayPool<byte>.Shared.Return(buffer, true);
        }
    }
}

// Enumerate NTFS streams on extended paths, including directory streams.
public static class ProfileStreamCheck {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct StreamData {
        public long Size;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 296)]
        public string Name;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr FindFirstStreamW(string file, int level, out StreamData data, int flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool FindNextStreamW(IntPtr handle, out StreamData data);
    [DllImport("kernel32.dll")]
    static extern bool FindClose(IntPtr handle);

    public static bool HasNamedStreams(string path) {
        StreamData data;
        var handle = FindFirstStreamW(@"\\?\" + path, 0, out data, 0);
        if (handle == new IntPtr(-1)) {
            int error = Marshal.GetLastWin32Error();
            if (error == 38) return false; // Directory without a data stream.
            throw new Win32Exception(error);
        }
        try {
            do {
                if (data.Name != "::$DATA") return true;
            } while (FindNextStreamW(handle, out data));
            int error = Marshal.GetLastWin32Error();
            if (error != 38) throw new Win32Exception(error); // ERROR_HANDLE_EOF
            return false;
        } finally { FindClose(handle); }
    }
}
