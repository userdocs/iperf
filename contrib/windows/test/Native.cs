// What contrib/windows/test.ps1 needs of Windows and PowerShell lacks: a job that
// ends every program of a case, and a program started with all its output in one
// file. test.ps1 compiles this once for each run.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

// Fields that only Windows reads or writes.
#pragma warning disable 0169, 0414, 0649

namespace Iperf3Test
{
    // How a case ends that does not pass.
    public sealed class FailException : Exception
    {
        public FailException(string why) : base(why) { }
    }

    public sealed class SkipException : Exception
    {
        public SkipException(string why) : base(why) { }
    }

    // A job of Windows. The programs in it, and all that they start, end when it is
    // closed, also if the process that holds it is ended from outside. Nothing looks
    // for processes by the ID of their parent, which Windows gives out again.
    public sealed class Job : IDisposable
    {
        const int BasicProcessIdList = 3, ExtendedLimitInformation = 9;
        const uint KillOnJobClose = 0x2000;
        const int MostPids = 1024;

        internal IntPtr Handle;

        public Job()
        {
            Handle = Native.CreateJobObjectW(IntPtr.Zero, null);
            if (Handle == IntPtr.Zero)
                throw new Win32Exception();
            var limit = new Native.ExtendedLimit();
            limit.Basic.LimitFlags = KillOnJobClose;
            if (!Native.SetInformationJobObject(Handle, ExtendedLimitInformation, ref limit,
                                                Marshal.SizeOf<Native.ExtendedLimit>()))
                throw new Win32Exception();
        }

        // The IDs of the processes in the job now.
        public int[] Pids()
        {
            // Two DWORDs, the processes in the job and those in the list, then the list.
            int size = 8 + MostPids * IntPtr.Size;
            IntPtr list = Marshal.AllocHGlobal(size);
            try
            {
                if (!Native.QueryInformationJobObject(Handle, BasicProcessIdList, list, size, IntPtr.Zero))
                    throw new Win32Exception();
                var pids = new int[Marshal.ReadInt32(list, 4)];
                for (int i = 0; i < pids.Length; i++)
                    pids[i] = (int) Marshal.ReadIntPtr(list, 8 + i * IntPtr.Size);
                return pids;
            }
            finally
            {
                Marshal.FreeHGlobal(list);
            }
        }

        public void End()
        {
            Native.TerminateJobObject(Handle, 1);
        }

        public void Dispose()
        {
            if (Handle != IntPtr.Zero)
                Native.CloseHandle(Handle);
            Handle = IntPtr.Zero;
        }
    }

    // A program that was started here. Its handle stays open, so its ID is not given
    // to another process, and Kill() ends this program and no other.
    public sealed class Program : IDisposable
    {
        public const uint NoWindow = 0x08000000;    // a hidden console of its own
        public const uint Detached = 0x00000008;    // no console
        const uint Suspended = 0x00000004, ExtendedStartupInfo = 0x00080000;
        const int UseStdHandles = 0x100;
        static readonly IntPtr HandleList = (IntPtr) 0x00020002;
        const uint WaitFailed = 0xffffffff;

        IntPtr process;

        public int Id { get; private set; }
        public string File { get; private set; }

        // Start FILE in FOLDER. Its output goes to the file OUTPUT, and its errors to
        // the file ERROR, or to OUTPUT too if that is null. Without OUTPUT both are
        // dropped. Others may read the files while the program writes them. Its input
        // is the file INPUT, or empty. JOB may be null.
        public static Program Start(string file, string[] arguments, string folder, string output,
                                    string error, string input, uint flags, Job job)
        {
            using (SafeFileHandle to = Open(output, true))
            using (SafeFileHandle errors = error == null ? null : Open(error, true))
            using (SafeFileHandle from = Open(input, false))
                return Start(file, arguments, folder, from.DangerousGetHandle(), to.DangerousGetHandle(),
                             (errors ?? to).DangerousGetHandle(), flags, job);
        }

        static Program Start(string file, string[] arguments, string folder, IntPtr input, IntPtr output,
                             IntPtr error, uint flags, Job job)
        {
            var command = new StringBuilder(Quoted(file));
            foreach (string argument in arguments ?? new string[0])
                command.Append(' ').Append(Quoted(argument));

            // The program gets these handles and no others: one that stayed open in a
            // program that outlives its case would keep a reader waiting.
            IntPtr[] handles = error == output ? new[] { input, output } : new[] { input, output, error };
            IntPtr size = IntPtr.Zero;
            Native.InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
            IntPtr attributes = Marshal.AllocHGlobal(size);
            GCHandle list = GCHandle.Alloc(handles, GCHandleType.Pinned);
            bool made = false;
            try
            {
                made = Native.InitializeProcThreadAttributeList(attributes, 1, 0, ref size);
                if (!made || !Native.UpdateProcThreadAttribute(attributes, 0, HandleList, list.AddrOfPinnedObject(),
                                                               (IntPtr) (handles.Length * IntPtr.Size),
                                                               IntPtr.Zero, IntPtr.Zero))
                    throw new Win32Exception();
                var startup = new Native.StartupInfoEx();
                startup.Info.Size = Marshal.SizeOf<Native.StartupInfoEx>();
                startup.Info.Flags = UseStdHandles;
                startup.Info.Input = input;
                startup.Info.Output = output;
                startup.Info.Error = error;
                startup.Attributes = attributes;
                Native.ProcessInformation made_process;
                if (!Native.CreateProcessW(file, command, IntPtr.Zero, IntPtr.Zero, true,
                                           flags | Suspended | ExtendedStartupInfo, IntPtr.Zero, folder,
                                           ref startup, out made_process))
                {
                    int code = Marshal.GetLastWin32Error();
                    throw new Win32Exception(code, "cannot start " + file + ": " + new Win32Exception(code).Message);
                }
                var program = new Program { process = made_process.Process, Id = made_process.ProcessId, File = file };
                try
                {
                    // Before its first instruction, so that nothing it starts is outside.
                    if (job != null && !Native.AssignProcessToJobObject(job.Handle, program.process))
                        throw new Win32Exception();
                    if (Native.ResumeThread(made_process.Thread) == WaitFailed)
                        throw new Win32Exception();
                }
                catch
                {
                    program.Kill();
                    throw;
                }
                finally
                {
                    Native.CloseHandle(made_process.Thread);
                }
                return program;
            }
            finally
            {
                if (made)
                    Native.DeleteProcThreadAttributeList(attributes);
                list.Free();
                Marshal.FreeHGlobal(attributes);
            }
        }

        static SafeFileHandle Open(string path, bool write)
        {
            const FileShare share = FileShare.ReadWrite | FileShare.Delete | FileShare.Inheritable;
            if (path == null)
                path = "NUL";
            else if (write)
                return System.IO.File.OpenHandle(path, FileMode.Create, FileAccess.Write, share);
            return System.IO.File.OpenHandle(path, FileMode.Open, write ? FileAccess.Write : FileAccess.Read, share);
        }

        // An argument as the C runtime of the program reads it back.
        static string Quoted(string argument)
        {
            if (argument.Length > 0 && argument.IndexOfAny(new[] { ' ', '\t', '\n', '\v', '"' }) < 0)
                return argument;
            var text = new StringBuilder("\"");
            int backslashes = 0;
            foreach (char c in argument)
            {
                if (c == '\\')
                {
                    backslashes++;
                    continue;
                }
                // Backslashes count twice before a quote, and the quote gets one.
                text.Append('\\', c == '"' ? backslashes * 2 + 1 : backslashes).Append(c);
                backslashes = 0;
            }
            return text.Append('\\', backslashes * 2).Append('"').ToString();
        }

        // Wait for the end: true if the program has ended within that time.
        public bool Wait(int milliseconds)
        {
            uint result = Native.WaitForSingleObject(process, milliseconds < 0 ? 0 : (uint) milliseconds);
            if (result == WaitFailed)
                throw new Win32Exception();
            return result == 0;
        }

        public bool HasExited { get { return Wait(0); } }

        public int ExitCode
        {
            get
            {
                int code;
                if (!HasExited)
                    throw new InvalidOperationException(File + " is still running");
                if (!Native.GetExitCodeProcess(process, out code))
                    throw new Win32Exception();
                return code;
            }
        }

        // End it at once, as a crash would: it sends nothing and closes nothing itself.
        public void Kill()
        {
            Native.TerminateProcess(process, 1);
            Wait(10000);
        }

        // The CPU time that it has used, in milliseconds.
        public double CpuMs
        {
            get
            {
                long[] t = Times();
                return (t[2] + t[3]) / 1e4;
            }
        }

        // From its start to its end, by Windows' own record, in milliseconds.
        public double RanMs
        {
            get
            {
                if (!HasExited)
                    throw new InvalidOperationException(File + " is still running");
                long[] t = Times();
                return (t[1] - t[0]) / 1e4;
            }
        }

        public DateTime Started { get { return DateTime.FromFileTimeUtc(Times()[0]); } }

        public DateTime Ended
        {
            get
            {
                if (!HasExited)
                    throw new InvalidOperationException(File + " is still running");
                return DateTime.FromFileTimeUtc(Times()[1]);
            }
        }

        // The processors that it may run on.
        public ulong Affinity
        {
            get
            {
                UIntPtr own, system;
                if (!Native.GetProcessAffinityMask(process, out own, out system))
                    throw new Win32Exception();
                return own.ToUInt64();
            }
        }

        long[] Times()
        {
            long created, ended, kernel, user;
            if (!Native.GetProcessTimes(process, out created, out ended, out kernel, out user))
                throw new Win32Exception();
            return new[] { created, ended, kernel, user };
        }

        public void Dispose()
        {
            if (process != IntPtr.Zero)
                Native.CloseHandle(process);
            process = IntPtr.Zero;
        }
    }

    // What the headers of a 64-bit exe or DLL say.
    public sealed class PeFile
    {
        readonly byte[] data;
        readonly int header, optional, sections, sectionCount;

        public PeFile(string path)
        {
            data = System.IO.File.ReadAllBytes(path);
            header = Int(0x3c);
            optional = header + 24;
            if (Int(header) != 0x4550 || Short(optional) != 0x20b)
                throw new BadImageFormatException(path + " is no 64-bit program");
            sectionCount = Short(header + 6);
            sections = optional + Short(header + 20);
        }

        int Short(int at) { return BitConverter.ToUInt16(data, at); }
        int Int(int at) { return BitConverter.ToInt32(data, at); }

        string Text(int at, int most)
        {
            int length = 0;
            while (length < most && data[at + length] != 0)
                length++;
            return Encoding.ASCII.GetString(data, at, length);
        }

        // Where in the file something is that has this address in memory.
        int Place(int address)
        {
            for (int i = 0; i < sectionCount; i++)
            {
                int section = sections + i * 40, start = Int(section + 12);
                if (address >= start && address < start + Int(section + 16))
                    return Int(section + 20) + address - start;
            }
            throw new BadImageFormatException("no section has the address " + address);
        }

        // The processor it is for, as in winnt.h: 8664 or aa64.
        public string Machine { get { return Short(header + 4).ToString("x"); } }

        public string[] Sections
        {
            get
            {
                var names = new string[sectionCount];
                // A name longer than 8 characters is a place in the table of strings,
                // which follows that of the symbols.
                int strings = Int(header + 12) + Int(header + 16) * 18;
                for (int i = 0; i < sectionCount; i++)
                {
                    names[i] = Text(sections + i * 40, 8);
                    if (names[i].StartsWith("/"))
                        names[i] = Text(strings + int.Parse(names[i].Substring(1)), 256);
                }
                return names;
            }
        }

        // The DLLs that Windows loads with it, in small letters, each with the names of
        // the functions it must have.
        public SortedDictionary<string, string[]> Imports
        {
            get
            {
                var imports = new SortedDictionary<string, string[]>(StringComparer.Ordinal);
                int table = Int(optional + 120);
                if (table == 0)
                    return imports;
                for (int entry = Place(table); Int(entry + 12) != 0; entry += 20)
                {
                    var names = new List<string>();
                    int list = Int(entry) != 0 ? Int(entry) : Int(entry + 16);
                    for (int at = Place(list); BitConverter.ToInt64(data, at) != 0; at += 8)
                        // The highest bit marks a number in place of a name.
                        if (BitConverter.ToInt64(data, at) > 0)
                            names.Add(Text(Place(Int(at)) + 2, 512));
                    imports[Text(Place(Int(entry + 12)), 256).ToLowerInvariant()] = names.ToArray();
                }
                return imports;
            }
        }
    }

    static class Native
    {
        [StructLayout(LayoutKind.Sequential)]
        internal struct BasicLimit
        {
            internal long ProcessTime, JobTime;
            internal uint LimitFlags;
            internal UIntPtr MinimumWorkingSet, MaximumWorkingSet;
            internal uint ActiveProcessLimit;
            internal UIntPtr Affinity;
            internal uint PriorityClass, SchedulingClass;
        }

        [StructLayout(LayoutKind.Sequential)]
        internal struct ExtendedLimit
        {
            internal BasicLimit Basic;
            internal ulong ReadOperations, WriteOperations, OtherOperations, ReadBytes, WriteBytes, OtherBytes;
            internal UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemory, PeakJobMemory;
        }

        [StructLayout(LayoutKind.Sequential)]
        internal struct StartupInfo
        {
            internal int Size;
            internal IntPtr Reserved, Desktop, Title;
            internal int X, Y, Width, Height, Columns, Rows, Fill, Flags;
            internal short Show, ReservedSize;
            internal IntPtr ReservedBytes, Input, Output, Error;
        }

        [StructLayout(LayoutKind.Sequential)]
        internal struct StartupInfoEx
        {
            internal StartupInfo Info;
            internal IntPtr Attributes;
        }

        [StructLayout(LayoutKind.Sequential)]
        internal struct ProcessInformation
        {
            internal IntPtr Process, Thread;
            internal int ProcessId, ThreadId;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        internal static extern IntPtr CreateJobObjectW(IntPtr security, string name);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool SetInformationJobObject(IntPtr job, int kind, ref ExtendedLimit limit, int size);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool QueryInformationJobObject(IntPtr job, int kind, IntPtr data, int size, IntPtr used);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool TerminateJobObject(IntPtr job, uint code);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        internal static extern bool CreateProcessW(string file, StringBuilder command, IntPtr processSecurity,
                                                   IntPtr threadSecurity, bool inherit, uint flags,
                                                   IntPtr environment, string folder, ref StartupInfoEx startup,
                                                   out ProcessInformation process);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags,
                                                                      ref IntPtr size);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attribute,
                                                              IntPtr value, IntPtr size, IntPtr previous,
                                                              IntPtr returned);

        [DllImport("kernel32.dll")]
        internal static extern void DeleteProcThreadAttributeList(IntPtr list);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern uint ResumeThread(IntPtr thread);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool GetExitCodeProcess(IntPtr process, out int code);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool TerminateProcess(IntPtr process, uint code);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool GetProcessTimes(IntPtr process, out long created, out long ended,
                                                    out long kernel, out long user);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool GetProcessAffinityMask(IntPtr process, out UIntPtr own, out UIntPtr system);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern bool CloseHandle(IntPtr handle);
    }
}
