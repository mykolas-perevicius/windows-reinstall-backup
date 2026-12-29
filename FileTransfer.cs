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
        using (var left = File.OpenRead(partial))
        using (var right = File.OpenRead(source)) {
            if (left.Length > right.Length) return false;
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

    static readonly byte[] zeros = new byte[65536];
    public static string Copy(FileStream input, FileStream output, bool sparse) {
        if (sparse) MarkSparse(output);
        byte[] buffer = System.Buffers.ArrayPool<byte>.Shared.Rent(input.Length < 65536 ? 65536 : 1048576);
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
