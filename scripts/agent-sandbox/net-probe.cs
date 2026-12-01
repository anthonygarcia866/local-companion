// The network check's tools (net-check.ps1 compiles this as the owner and hands
// the bytes to the probe that runs as glim-agent). Each asks a Windows service
// to connect on the caller's behalf; net-check's listeners see whether it did.
using System;
using System.Runtime.InteropServices;
using System.Threading;

public static class GlimNetProbe {
    // ── Delivery Optimization (dosvc) through its COM API ──────────────────
    [ComImport, Guid("400E2D4A-1431-4C1A-A748-39CA472CFDB1"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IDOManager {
        void CreateDownload(out IDODownload d);
        void EnumDownloads(IntPtr category, out IntPtr e);
    }
    [ComImport, Guid("FBBD7FC0-C147-4727-A38D-827EF071EE77"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IDODownload {
        void Start(IntPtr ranges);
        void Pause();
        void Abort();
        void Finalize_();
        void GetStatus(out Status s);
        void GetProperty(int p, out object v);
        void SetProperty(int p, ref object v);
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Status { public ulong Total, Done; public int State, Error, Extended; }
    [DllImport("ole32.dll")]
    static extern int CoSetProxyBlanket(IntPtr p, uint authn, uint authz, IntPtr name, uint level, uint imp, IntPtr auth, uint caps);
    static void Blanket(object o, Type t) {
        IntPtr p = Marshal.GetComInterfaceForObject(o, t);
        try { CoSetProxyBlanket(p, 0xFFFFFFFF, 0xFFFFFFFF, IntPtr.Zero, 0, 3, IntPtr.Zero, 0x20); } finally { Marshal.Release(p); }
    }
    static void Set(IDODownload d, int prop, object v) { d.SetProperty(prop, ref v); }
    // "started ..." when the service took the job (whether it connected is the
    // listener's to say), else the refusal.
    public static string DeliveryOptimization(string url, string file, int waitMs) {
        string at = "create";
        try {
            var m = (IDOManager)Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("5B99FA76-721C-423C-ADAC-56D03C8A8007"), true));
            Blanket(m, typeof(IDOManager));
            IDODownload d;
            at = "job"; m.CreateDownload(out d);
            Blanket(d, typeof(IDODownload));
            at = "uri"; Set(d, 1, url);
            at = "path"; Set(d, 4, file);
            at = "foreground"; try { Set(d, 11, true); } catch { }
            at = "start"; d.Start(IntPtr.Zero);
            var s = new Status();
            for (int t = 0; t < waitMs; t += 500) { Thread.Sleep(500); try { d.GetStatus(out s); } catch { break; } if (s.State == 3 || s.State == 2) break; }
            try { d.Abort(); } catch { }
            return "started state=" + s.State + " error=0x" + s.Error.ToString("X8") + " extended=0x" + s.Extended.ToString("X8");
        } catch (Exception e) { return "refused at " + at + " 0x" + Marshal.GetHRForException(e).ToString("X8"); }
    }

    // ── WinHTTP's auto-proxy service fetching a proxy script for us ────────
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct AutoOpts { public uint Flags, Detect; public string Url; public IntPtr Res; public uint ResN; public bool Logon; }
    [StructLayout(LayoutKind.Sequential)]
    struct ProxyInfo { public uint Access; public IntPtr Proxy, Bypass; }
    [DllImport("winhttp.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr WinHttpOpen(string agent, uint access, IntPtr a, IntPtr b, uint flags);
    [DllImport("winhttp.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool WinHttpGetProxyForUrl(IntPtr s, string url, ref AutoOpts o, out ProxyInfo i);
    public static string AutoProxy(string pac) {
        IntPtr h = WinHttpOpen("glim", 1, IntPtr.Zero, IntPtr.Zero, 0);
        if (h == IntPtr.Zero) return "refused " + Marshal.GetLastWin32Error();
        var o = new AutoOpts { Flags = 0x2 | 0x20000, Url = pac };   // a script's address; out of process only
        ProxyInfo i;
        bool ok = WinHttpGetProxyForUrl(h, "http://example.com/", ref o, out i);
        return (ok ? "started" : "answered error ") + (ok ? "" : Marshal.GetLastWin32Error().ToString());
    }
}
