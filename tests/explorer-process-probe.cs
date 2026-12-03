using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class ExplorerProcessProbe
{
    public sealed class FolderWindowShowProbe : IDisposable
    {
        private const uint ObjectShow = 0x8002;
        private readonly System.Collections.Generic.Dictionary<IntPtr, long> seen =
            new System.Collections.Generic.Dictionary<IntPtr, long>();
        private readonly WinEvent callback;
        private readonly IntPtr hook;

        private delegate void WinEvent(IntPtr hook, uint kind, IntPtr window, int obj, int child,
            uint eventThread, uint time);

        [DllImport("user32.dll")]
        private static extern IntPtr SetWinEventHook(uint first, uint last, IntPtr module,
            WinEvent callback, uint process, uint thread, uint flags);
        [DllImport("user32.dll")]
        private static extern bool UnhookWinEvent(IntPtr hook);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetClassName(IntPtr window, System.Text.StringBuilder name, int capacity);

        public FolderWindowShowProbe()
        {
            callback = Observe;
            hook = SetWinEventHook(ObjectShow, ObjectShow, IntPtr.Zero, callback, 0, 0, 2);
            if (hook == IntPtr.Zero) throw new InvalidOperationException("Window events are unavailable.");
        }

        private void Observe(IntPtr source, uint kind, IntPtr window, int obj, int child, uint eventThread, uint time)
        {
            if (window == IntPtr.Zero || obj != 0 || child != 0 || seen.ContainsKey(window)) return;
            var name = new System.Text.StringBuilder(32);
            if (GetClassName(window, name, name.Capacity) != 0 && name.ToString() == "CabinetWClass")
                seen.Add(window, System.Diagnostics.Stopwatch.GetTimestamp());
        }

        public long Find(IntPtr window)
        {
            long tick;
            return seen.TryGetValue(window, out tick) ? tick : 0;
        }

        public void Dispose()
        {
            UnhookWinEvent(hook);
            GC.KeepAlive(callback);
        }
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr LoadLibrary(string path);
    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    private static extern IntPtr GetProcAddress(IntPtr module, string name);
    [DllImport("kernel32.dll")]
    private static extern bool FreeLibrary(IntPtr module);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr SetWindowsHookEx(int kind, IntPtr callback, IntPtr module, uint threadId);
    [DllImport("user32.dll")]
    private static extern bool UnhookWindowsHookEx(IntPtr hook);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern uint RegisterWindowMessage(string name);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr RemoveProp(IntPtr window, string key);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr SendMessageTimeout(IntPtr window, uint message, IntPtr wParam,
        IntPtr lParam, uint flags, uint timeout, out IntPtr result);

    public sealed class WindowResponseProbe : IDisposable
    {
        private readonly System.Threading.ManualResetEvent stop = new System.Threading.ManualResetEvent(false);
        private readonly System.Threading.Thread worker;
        private readonly System.Collections.Generic.List<Tuple<long, long, bool>> samples =
            new System.Collections.Generic.List<Tuple<long, long, bool>>();
        public int Failures { get; private set; }

        public WindowResponseProbe(IntPtr window, uint owner)
        {
            worker = new System.Threading.Thread(() => {
                do {
                    uint actual;
                    if (GetWindowThreadProcessId(window, out actual) == 0 || actual != owner)
                        break;
                    long start = System.Diagnostics.Stopwatch.GetTimestamp();
                    IntPtr ignored;
                    bool answered = SendMessageTimeout(window, 0, IntPtr.Zero, IntPtr.Zero, 3, 250,
                        out ignored) != IntPtr.Zero;
                    samples.Add(Tuple.Create(start, System.Diagnostics.Stopwatch.GetTimestamp(), answered));
                } while (!stop.WaitOne(20));
            });
            worker.IsBackground = true;
            worker.Start();
        }

        public double[] Finish(long copyEnd)
        {
            stop.Set();
            worker.Join();
            var responseTimes = new System.Collections.Generic.List<double>();
            foreach (var sample in samples) {
                if (sample.Item1 >= copyEnd)
                    break;
                if (sample.Item3)
                    responseTimes.Add((sample.Item2 - sample.Item1) *
                        1000.0 / System.Diagnostics.Stopwatch.Frequency);
                else
                    Failures++;
            }
            return responseTimes.ToArray();
        }

        public void Dispose()
        {
            stop.Set();
            worker.Join();
            stop.Dispose();
        }
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern ushort GlobalAddAtom(string value);
    [DllImport("kernel32.dll")]
    private static extern ushort GlobalDeleteAtom(ushort atom);

    public static long LabCommandWithPath(IntPtr window, uint owner, string dll, int command,
        string path, string reply)
    {
        ushort atom = GlobalAddAtom(path);
        if (atom == 0)
            throw new Win32Exception(Marshal.GetLastWin32Error());
        try {
            return LabCommand(window, owner, dll, (atom << 16) | command, reply);
        } finally {
            GlobalDeleteAtom(atom);
        }
    }

    public static long LabCommand(IntPtr window, uint owner, string path, int command, string reply)
    {
        uint actual;
        uint thread = GetWindowThreadProcessId(window, out actual);
        if (thread == 0 || actual != owner)
            throw new InvalidOperationException("Test window changed owner.");
        IntPtr module = LoadLibrary(path);
        if (module == IntPtr.Zero)
            throw new Win32Exception(Marshal.GetLastWin32Error());
        IntPtr hook = IntPtr.Zero;
        try {
            IntPtr callback = GetProcAddress(module, "ShellStreamLabWindowHook");
            if (callback == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error());
            uint message = RegisterWindowMessage("stdio.shell.stream.lab.2026");
            RemoveProp(window, reply);
            hook = SetWindowsHookEx(4, callback, module, thread);
            if (hook == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error());
            IntPtr ignored;
            if (SendMessageTimeout(window, message, (IntPtr)owner, (IntPtr)command, 2, 5000,
                out ignored) == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error());
            IntPtr value = RemoveProp(window, reply);
            if (value == IntPtr.Zero)
                throw new InvalidOperationException("The test hook did not return a result.");
            return value.ToInt64() - 1;
        } finally {
            if (hook != IntPtr.Zero)
                UnhookWindowsHookEx(hook);
            FreeLibrary(module);
        }
    }

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr window);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool PostMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint access, bool inherit, uint processId);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ReadProcessMemory(IntPtr process, IntPtr address, byte[] buffer,
        UIntPtr length, out UIntPtr read);

    [DllImport("kernel32.dll")]
    private static extern bool CloseHandle(IntPtr handle);

    public static byte[] ReadCode(uint processId, IntPtr address, int count)
    {
        const uint VM_READ = 0x10;
        IntPtr process = OpenProcess(VM_READ, false, processId);
        if (process == IntPtr.Zero)
            throw new Win32Exception(Marshal.GetLastWin32Error());
        try {
            var data = new byte[count];
            UIntPtr read;
            if (!ReadProcessMemory(process, address, data, (UIntPtr)count, out read))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            if (read.ToUInt64() != (ulong)count)
                throw new InvalidOperationException("Incomplete image read.");
            return data;
        } finally {
            CloseHandle(process);
        }
    }
}
