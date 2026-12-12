using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Diagnostics;
using Microsoft.Win32.SafeHandles;

namespace AdaptiveBenchmark {
    // A private, non-inheritable job handle. Closing it kills ONLY processes
    // explicitly assigned to this job and their non-breakaway descendants.
    public sealed class OwnedJob : IDisposable {
        [StructLayout(LayoutKind.Sequential)]
        struct BasicLimits {
            public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass, SchedulingClass;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct IoCounters {
            public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
            public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct ExtendedLimits {
            public BasicLimits BasicLimitInformation;
            public IoCounters IoInfo;
            public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct Accounting {
            public long TotalUserTime, TotalKernelTime, ThisPeriodTotalUserTime, ThisPeriodTotalKernelTime;
            public uint TotalPageFaultCount, TotalProcesses, ActiveProcesses, TotalTerminatedProcesses;
        }
        [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
        static extern SafeFileHandle CreateJobObject(IntPtr attributes, string name);
        [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
        static extern SafeFileHandle OpenJobObject(uint access, bool inherit, string name);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool SetInformationJobObject(SafeFileHandle job, int infoClass, ref ExtendedLimits info, uint length);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool QueryInformationJobObject(SafeFileHandle job, int infoClass, out Accounting info, uint length, IntPtr returnedLength);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool AssignProcessToJobObject(SafeFileHandle job, IntPtr process);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool IsProcessInJob(SafeFileHandle process, SafeFileHandle job, out bool result);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern SafeFileHandle OpenProcess(uint access, bool inherit, int processId);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool GetProcessTimes(SafeFileHandle process, out long creation, out long exit, out long kernel, out long user);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool TerminateJobObject(SafeFileHandle job, uint exitCode);

        readonly SafeFileHandle handle;
        static string Name(string nonce) {
            if (nonce == null || !System.Text.RegularExpressions.Regex.IsMatch(nonce, "^[a-f0-9]{32}$"))
                throw new ArgumentException("Invalid owned job nonce.");
            return @"Global\OllamaBenchmark.V38." + nonce;
        }
        // Query only; denied access or other errors do not prove absence.
        public static bool IsAbsent(string nonce) {
            using (var existing = OpenJobObject(0x0004, false, Name(nonce))) {
                int error = Marshal.GetLastWin32Error();
                if (!existing.IsInvalid) return false;
                if (error == 2) return true;
                throw new Win32Exception(error);
            }
        }
        public OwnedJob() : this(null) {}
        public OwnedJob(string nonce) {
            handle = CreateJobObject(IntPtr.Zero, nonce == null ? null : Name(nonce));
            int createError = Marshal.GetLastWin32Error();
            if (handle.IsInvalid) throw new Win32Exception(createError);
            if (nonce != null && createError == 183) {
                handle.Dispose();
                throw new InvalidOperationException("Owned job name collision.");
            }
            var limits = new ExtendedLimits();
            limits.BasicLimitInformation.LimitFlags = 0x2000; // KILL_ON_JOB_CLOSE
            if (!SetInformationJobObject(handle, 9, ref limits, (uint)Marshal.SizeOf<ExtendedLimits>())) {
                int error = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new Win32Exception(error);
            }
        }
        public void Assign(Process process) {
            if (!AssignProcessToJobObject(handle, process.Handle))
                throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        public bool Contains(Process process) {
            if (process == null) throw new ArgumentNullException(nameof(process));
            // IsProcessInJob requires PROCESS_QUERY_INFORMATION, not
            // PROCESS_ALL_ACCESS. Bind the fresh handle to creation time
            // so PID reuse cannot turn another process into an owned one.
            int pid = process.Id;
            long expectedCreation = process.StartTime.ToUniversalTime().ToFileTimeUtc();
            using (var query = OpenProcess(0x0400, false, pid)) {
                if (query.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
                long creation, exit, kernel, user;
                if (!GetProcessTimes(query, out creation, out exit, out kernel, out user))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                if (creation != expectedCreation) return false;
                bool result;
                if (!IsProcessInJob(query, handle, out result))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                return result;
            }
        }
        public uint ActiveCount() {
            Accounting data;
            if (!QueryInformationJobObject(handle, 1, out data, (uint)Marshal.SizeOf<Accounting>(), IntPtr.Zero))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            return data.ActiveProcesses;
        }
        public void Terminate() {
            if (!TerminateJobObject(handle, 1)) throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        public void Dispose() { handle.Dispose(); }
    }
}
