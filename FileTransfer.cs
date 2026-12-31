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

    // Bounded workers for small files going into a brand-new snapshot only.
    // CreateNew cannot replace an existing file. A failed or interrupted batch
    // leaves the entire new snapshot unsealed. Restore and top-up still stage files.
    public sealed class Job {
        public string Source, Destination, Digest, Error;
        public long Length;
        public int Flags;
        public Job(string source, string destination, long length) {
            Source = source;
            Destination = destination;
            Length = length;
        }
    }

    // Use the existing handles instead of reopening both paths for timestamps.
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileTime(SafeFileHandle file, IntPtr created, IntPtr accessed, out long written);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFileTime(SafeFileHandle file, IntPtr created, IntPtr accessed, ref long written);
    static void CopyWriteTime(FileStream input, FileStream output) {
        long written;
        if (!GetFileTime(input.SafeFileHandle, IntPtr.Zero, IntPtr.Zero, out written) ||
            !SetFileTime(output.SafeFileHandle, IntPtr.Zero, IntPtr.Zero, ref written))
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }

    public static void SaveBatch(Job[] jobs, string root) {
        // Each batch consists of siblings. Recheck ancestors just before dispatch.
        var parent = new FileInfo(jobs[0].Source).Directory;
        while (parent != null && parent.FullName.Length >= root.Length) {
            if (((int)File.GetAttributes(parent.FullName) & 0x445400) != 0)
                throw new IOException("Unsafe source ancestor: " + parent.FullName);
            parent = parent.Parent;
        }
        var options = new System.Threading.Tasks.ParallelOptions { MaxDegreeOfParallelism = 2 };
        System.Threading.Tasks.Parallel.ForEach(jobs, options, job => {
            try {
                var attributes = File.GetAttributes(job.Source);
                if (((int)attributes & 0x445400) != 0)
                    throw new IOException("Source changed to a link, encrypted or offline file");
                job.Flags = (int)attributes & 3;
                using (var input = File.OpenRead(job.Source)) {
                    if (input.Length != job.Length) throw new IOException("Source size changed");
                    bool windows = RuntimeInformation.IsOSPlatform(OSPlatform.Windows);
                    if (windows && ProfileStreamCheck.HasNamedStreams(job.Source))
                        throw new IOException("Additional NTFS data streams cannot be saved");
                    using (var output = new FileStream(job.Destination, FileMode.CreateNew, FileAccess.Write, FileShare.None)) {
                        job.Digest = Copy(input, output, false);
                        output.Flush(true);
                        if (windows) CopyWriteTime(input, output);
                    }
                    if (!windows) File.SetLastWriteTimeUtc(job.Destination, File.GetLastWriteTimeUtc(job.Source));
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

// Keep the notification handlers on .NET threads, independent of PowerShell's
// event queue. A dropped notification, an error or any change latches failure.
public sealed class TreeGuard : IDisposable {
    readonly FileSystemWatcher tree;
    readonly FileSystemWatcher parent;
    volatile bool invalid;
    public string Reason { get; private set; }
    public bool Reliable {
        get { return !invalid && parent.EnableRaisingEvents && (tree == null || tree.EnableRaisingEvents); }
    }
    // NTFS may deliver deferred directory metadata updates on the first
    // enumeration after a write. Settle them before the verification starts.
    // This never supplies evidence to the comparison. It reads no file data.
    public static void PrepareDirectories(string root) {
        var pending = new System.Collections.Generic.Stack<string>();
        pending.Push(root);
        while (pending.Count != 0) {
            var dir = pending.Pop();
            try {
                if (((int)File.GetAttributes(dir) & 0x445400) != 0) continue;
                foreach (var child in Directory.EnumerateDirectories(dir)) pending.Push(child);
            } catch (IOException) { /* Actual verification must independently visit each item. */ }
              catch (UnauthorizedAccessException) { }
        }
    }
    public TreeGuard(string path, bool singleFile) {
        string root = path.TrimEnd(Path.DirectorySeparatorChar);
        try {
            parent = new FileSystemWatcher(Path.GetDirectoryName(root), Path.GetFileName(root));
            var names = NotifyFilters.DirectoryName | NotifyFilters.FileName;
            var all = names | NotifyFilters.Attributes | NotifyFilters.LastWrite |
                NotifyFilters.Size | NotifyFilters.CreationTime | NotifyFilters.Security;
            Start(parent, singleFile ? all : names);
            if (!singleFile) {
                tree = new FileSystemWatcher(root);
                tree.IncludeSubdirectories = true;
                Start(tree, all);
            }
        } catch { Dispose(); throw; }
    }
    void Start(FileSystemWatcher watcher, NotifyFilters filters) {
        watcher.NotifyFilter = filters;
        watcher.Created += Changed;
        watcher.Deleted += Changed;
        watcher.Renamed += Changed;
        watcher.Changed += Changed;
        watcher.Error += (sender, e) => { Reason = e.GetException().Message; invalid = true; };
        watcher.EnableRaisingEvents = true;
    }
    void Changed(object sender, FileSystemEventArgs e) {
        Reason = (sender == parent ? "root " : "entry ") + e.ChangeType + " " + e.Name;
        invalid = true;
    }
    public void Dispose() {
        invalid = true;
        if (tree != null) tree.Dispose();
        if (parent != null) parent.Dispose();
    }
}

// One process-local journal per restore. It contains a destination hash and
// Windows file identity only. No saved paths or file contents. A killed process
// leaves its last record available for the next invocation in the same account.
public sealed class RestoreJournal : IDisposable {
    [StructLayout(LayoutKind.Sequential)]
    struct FileInfoByHandle {
        public uint Attributes, CreatedLow, CreatedHigh, AccessLow, AccessHigh,
            WrittenLow, WrittenHigh, Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInfoByHandle info);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security,
        uint disposition, uint attributes, IntPtr template);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool SetFileInformationByHandle(SafeFileHandle file, int infoClass, ref byte delete, uint size);

    readonly string journal = Path.Combine(Path.GetTempPath(), "Restore-" + Guid.NewGuid().ToString("N") + ".journal");
    readonly FileStream log;
    string current;
    public RestoreJournal() {
        log = new FileStream(journal, FileMode.CreateNew, FileAccess.Write, FileShare.None);
    }
    static string Record(string key, SafeFileHandle file) {
        FileInfoByHandle info;
        if (!GetFileInformationByHandle(file, out info)) throw new Win32Exception(Marshal.GetLastWin32Error());
        if (info.Links != 1 || (info.Attributes & 0x445410) != 0 ||
            (info.IndexLow | info.IndexHigh) == 0) throw new IOException("Unverifiable temporary file identity");
        return String.Format("{0}|{1:X8}|{2:X8}{3:X8}|{4:X8}{5:X8}",key,info.Volume,
            info.IndexHigh,info.IndexLow,info.CreatedHigh,info.CreatedLow);
    }
    public void Track(string key, FileStream file) {
        current = Record(key,file.SafeFileHandle);
        var bytes = System.Text.Encoding.ASCII.GetBytes(current);
        log.Position = 0;
        log.Write(bytes,0,bytes.Length);
        log.Flush();
    }
    // Never delete by pathname after checking ownership. Hold the same exclusive
    // handle for the identity check and the kernel's delete-on-close operation.
    public bool Discard(string key, string path, bool priorRun, object source) {
        using (var file = CreateFileW(@"\\?\" + path, 0x80010080, 0, IntPtr.Zero, 3, 0x00200000, IntPtr.Zero)) {
            if (file.IsInvalid) return false;
            string expected = Record(key,file);
            bool owned = !priorRun && current == expected;
            if (priorRun) {
                foreach (string candidate in Directory.EnumerateFiles(Path.GetTempPath(),"Restore-*.journal")) {
                    try {
                        var metadata = new FileInfo(candidate);
                        if (metadata.Length != expected.Length || (metadata.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                        if (File.ReadAllText(candidate) == expected) { owned = true; break; }
                    } catch (IOException) { }
                    catch (UnauthorizedAccessException) { }
                }
            }
            if (!owned || ProfileStreamCheck.HasNamedStreams(path)) return false;
            using (var bytes = new FileStream(file, FileAccess.Read)) {
                // Even an owned scratch file may have been edited after the crash.
                if (priorRun) {
                    var zip = source as System.IO.Compression.ZipArchiveEntry;
                    using (Stream input = zip != null ? zip.Open() : File.OpenRead((string)source)) {
                        var a = new byte[65536];
                        var b = new byte[a.Length];
                        int n;
                        while ((n = bytes.Read(a, 0, a.Length)) > 0) {
                            int read = 0;
                            while (read < n) {
                                int more = input.Read(b, read, n - read);
                                if (more == 0) return false;
                                read += more;
                            }
                            if (!a.AsSpan(0, n).SequenceEqual(b.AsSpan(0, n))) return false;
                        }
                    }
                }
                byte delete = 1;
                return SetFileInformationByHandle(file,4,ref delete,1);
            }
        }
    }
    public void Dispose() {
        log.Dispose();
        File.Delete(journal);
    }
}
