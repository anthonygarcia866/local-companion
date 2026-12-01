# Effective access of an account to a file or folder, computed on the OWNER's
# side with Windows' AuthZ API from that account's SID and the object's own
# security descriptor. Nothing runs as that account, so it can't influence
# the answer (review 2026-11-22: a probe running as glim-agent could be made
# to lie by glim-agent's own profile). Dot-source it.
#
# The context gets the account's local groups (AuthZ computes them) plus the
# SIDs every interactive logon carries: Everyone, Users, INTERACTIVE, CONSOLE
# LOGON, LOCAL, Authenticated Users, This Organization, Local account. Only
# the object's own DACL is evaluated, which is exactly what opening it by its
# full path needs (everyone has "bypass traverse checking").

if (-not ('GlimFs' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
public static class GlimAuthz {
    [StructLayout(LayoutKind.Sequential)] struct LUID { public uint Low; public int High; }
    [StructLayout(LayoutKind.Sequential)] struct SID_AND_ATTRIBUTES { public IntPtr Sid; public uint Attributes; }
    [StructLayout(LayoutKind.Sequential)] struct REQUEST { public uint DesiredAccess; public IntPtr PrincipalSelfSid; public IntPtr ObjectTypeList; public uint ObjectTypeListLength; public IntPtr OptionalArguments; }
    [StructLayout(LayoutKind.Sequential)] struct REPLY { public uint ResultListLength; public IntPtr GrantedAccessMask; public IntPtr SaclEvaluationResults; public IntPtr Error; }
    [DllImport("authz.dll", SetLastError = true)] static extern bool AuthzInitializeResourceManager(uint flags, IntPtr a, IntPtr b, IntPtr c, [MarshalAs(UnmanagedType.LPWStr)] string name, out IntPtr rm);
    [DllImport("authz.dll", SetLastError = true)] static extern bool AuthzInitializeContextFromSid(uint flags, byte[] sid, IntPtr rm, IntPtr exp, LUID id, IntPtr dyn, out IntPtr ctx);
    [DllImport("authz.dll", SetLastError = true)] static extern bool AuthzAddSidsToContext(IntPtr ctx, SID_AND_ATTRIBUTES[] sids, uint n, IntPtr r, uint rn, out IntPtr newCtx);
    [DllImport("authz.dll", SetLastError = true)] static extern bool AuthzAccessCheck(uint flags, IntPtr ctx, ref REQUEST req, IntPtr audit, byte[] sd, IntPtr opt, uint optN, ref REPLY reply, IntPtr results);
    [DllImport("authz.dll")] static extern bool AuthzFreeContext(IntPtr ctx);
    [StructLayout(LayoutKind.Sequential)] struct LSA_OBJECT_ATTRIBUTES { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
    [StructLayout(LayoutKind.Sequential)] struct LSA_UNICODE_STRING { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
    [DllImport("advapi32.dll")] static extern uint LsaOpenPolicy(IntPtr system, ref LSA_OBJECT_ATTRIBUTES attrs, uint access, out IntPtr policy);
    [DllImport("advapi32.dll")] static extern uint LsaEnumerateAccountRights(IntPtr policy, byte[] sid, out IntPtr rights, out uint count);
    [DllImport("advapi32.dll")] static extern uint LsaFreeMemory(IntPtr p);
    [DllImport("advapi32.dll")] static extern uint LsaClose(IntPtr p);
    [DllImport("advapi32.dll")] static extern int LsaNtStatusToWinError(uint status);

    // The user rights (privileges and logon rights) assigned directly to `sid`.
    public static string[] Rights(string sid) {
        var oa = new LSA_OBJECT_ATTRIBUTES { Length = Marshal.SizeOf(typeof(LSA_OBJECT_ATTRIBUTES)) };
        IntPtr pol;
        uint st = LsaOpenPolicy(IntPtr.Zero, ref oa, 0x800 /* POLICY_LOOKUP_NAMES */, out pol);
        if (st != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(st));
        try {
            var s = new SecurityIdentifier(sid); var b = new byte[s.BinaryLength]; s.GetBinaryForm(b, 0);
            IntPtr arr; uint n;
            st = LsaEnumerateAccountRights(pol, b, out arr, out n);
            if (st == 0xC0000034) return new string[0];  // none assigned
            if (st != 0) throw new System.ComponentModel.Win32Exception(LsaNtStatusToWinError(st));
            try {
                var outv = new string[n]; int sz = Marshal.SizeOf(typeof(LSA_UNICODE_STRING));
                for (int i = 0; i < n; i++) {
                    var u = (LSA_UNICODE_STRING)Marshal.PtrToStructure(new IntPtr(arr.ToInt64() + i * sz), typeof(LSA_UNICODE_STRING));
                    outv[i] = Marshal.PtrToStringUni(u.Buffer, u.Length / 2);
                }
                return outv;
            } finally { LsaFreeMemory(arr); }
        } finally { LsaClose(pol); }
    }
    public static string[] LogonSids() { return (string[])Logon.Clone(); }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sa, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint GetFinalPathNameByHandleW(IntPtr h, System.Text.StringBuilder buf, uint len, uint flags);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);

    // The real path `path` leads to, every junction and symlink on the way
    // followed (what opening it really reaches); null if it can't be opened.
    public static string FinalPath(string path) {
        IntPtr h = CreateFileW(GlimFs.Raw(path), 0x80 /* FILE_READ_ATTRIBUTES */, 7 /* share all */, IntPtr.Zero, 3 /* OPEN_EXISTING */, 0x02000000 /* BACKUP_SEMANTICS: folders too */, IntPtr.Zero);
        if (h == new IntPtr(-1)) return null;
        try {
            var sb = new System.Text.StringBuilder(32768);
            uint n = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, 0);
            if (n == 0 || n >= sb.Capacity) return null;
            string s = sb.ToString();
            if (s.StartsWith(@"\\?\UNC\")) return @"\\" + s.Substring(8);
            if (s.StartsWith(@"\\?\")) return s.Substring(4);
            return s;
        } finally { CloseHandle(h); }
    }
    [DllImport("authz.dll")] static extern bool AuthzFreeResourceManager(IntPtr rm);
    // Every SID any of its logons may carry (for the "who could it be" checks:
    // user rights and group membership, where more is the stricter side).
    static readonly string[] Logon = { "S-1-1-0", "S-1-5-32-545", "S-1-5-4", "S-1-2-1", "S-1-2-0", "S-1-5-11", "S-1-5-15", "S-1-5-113", "S-1-5-64-10", "S-1-5-3" };
    // Access checks use the SIDs each real logon carries, one variant at a
    // time (a superset is NOT stricter there: a deny entry for a SID the real
    // token lacks would hide access it has). An object counts as granted
    // whatever ANY variant is granted.
    static readonly string[] Base = { "S-1-1-0", "S-1-5-32-545", "S-1-2-0", "S-1-5-11", "S-1-5-15", "S-1-5-113", "S-1-5-64-10" };
    static readonly string[][] Variants = {
        new[] { "S-1-5-4", "S-1-2-1" },  // interactive, console session
        new[] { "S-1-5-4" },             // interactive, no CONSOLE LOGON
        new[] { "S-1-5-3" },             // batch
    };

    // The access mask `sid` gets on an object with security descriptor `sd` (MAXIMUM_ALLOWED).
    public static uint Granted(string sid, byte[] sd) {
        using (var c = new Checker(sid)) return c.Granted(sd);
    }

    // One resource manager and one context per logon variant, made once and
    // reused for every object (a profile walk checks ~1M of them).
    public sealed class Checker : IDisposable {
        IntPtr rm; IntPtr[] ctxs;
        public Checker(string sid) {
            if (!AuthzInitializeResourceManager(1, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, "glim-check", out rm)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            ctxs = new IntPtr[Variants.Length];
            var s = new SecurityIdentifier(sid); var b = new byte[s.BinaryLength]; s.GetBinaryForm(b, 0);
            for (int v = 0; v < Variants.Length; v++) {
                var logon = new string[Base.Length + Variants[v].Length];
                Base.CopyTo(logon, 0); Variants[v].CopyTo(logon, Base.Length);
                IntPtr ctx;
                if (!AuthzInitializeContextFromSid(0, b, rm, IntPtr.Zero, new LUID(), IntPtr.Zero, out ctx)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                var pins = new GCHandle[logon.Length];
                var add = new SID_AND_ATTRIBUTES[logon.Length];
                try {
                    for (int i = 0; i < logon.Length; i++) {
                        var g = new SecurityIdentifier(logon[i]); var gb = new byte[g.BinaryLength]; g.GetBinaryForm(gb, 0);
                        pins[i] = GCHandle.Alloc(gb, GCHandleType.Pinned);
                        add[i] = new SID_AND_ATTRIBUTES { Sid = pins[i].AddrOfPinnedObject(), Attributes = 7 };
                    }
                    if (!AuthzAddSidsToContext(ctx, add, (uint)add.Length, IntPtr.Zero, 0, out ctxs[v])) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                } finally { foreach (var pn in pins) if (pn.IsAllocated) pn.Free(); AuthzFreeContext(ctx); }
            }
        }
        public uint Granted(byte[] sd) {
            uint any = 0;
            IntPtr mask = Marshal.AllocHGlobal(4), err = Marshal.AllocHGlobal(4);
            try {
                foreach (var c in ctxs) {
                    var req = new REQUEST { DesiredAccess = 0x02000000 };
                    var rep = new REPLY { ResultListLength = 1, GrantedAccessMask = mask, Error = err };
                    if (!AuthzAccessCheck(0, c, ref req, IntPtr.Zero, sd, IntPtr.Zero, 0, ref rep, IntPtr.Zero)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                    any |= (uint)Marshal.ReadInt32(mask);
                }
            } finally { Marshal.FreeHGlobal(mask); Marshal.FreeHGlobal(err); }
            return any;
        }
        public void Dispose() {
            if (ctxs != null) foreach (var c in ctxs) if (c != IntPtr.Zero) AuthzFreeContext(c);
            ctxs = null;
            if (rm != IntPtr.Zero) AuthzFreeResourceManager(rm);
            rm = IntPtr.Zero;
        }
    }

}
public static class GlimLsa {
    [DllImport("secur32.dll")] static extern uint LsaEnumerateLogonSessions(out uint count, out IntPtr luids);
    [DllImport("secur32.dll")] static extern uint LsaGetLogonSessionData(IntPtr luid, out IntPtr data);
    [DllImport("secur32.dll")] static extern uint LsaFreeReturnBuffer(IntPtr buf);
    // SECURITY_LOGON_SESSION_DATA: Size, LogonId (8), then 3 UNICODE_STRINGs
    // (UserName, LogonDomain, AuthenticationPackage), LogonType, Session,
    // then the PSID. Read by offset from the structure's own layout.
    // How many logon sessions belong to `sid` right now (review 4 H1: a
    // process can hide its token from WMI and refuse to be stopped, but it
    // keeps its logon session alive, and LSA lists sessions without touching
    // any token). -1 if LSA couldn't be asked.
    public static int SessionsFor(string sid) {
        uint n; IntPtr list;
        if (LsaEnumerateLogonSessions(out n, out list) != 0) return -1;
        int found = 0;
        try {
            for (uint i = 0; i < n; i++) {
                IntPtr luid = new IntPtr(list.ToInt64() + (long)i * 8);
                IntPtr d;
                uint st = LsaGetLogonSessionData(luid, out d);
                if (st == 0xC000005F) continue;                 // STATUS_NO_SUCH_LOGON_SESSION: ended meanwhile
                if (st != 0 || d == IntPtr.Zero) return -1;     // one that can't be read may be its (review 5 L1)
                try {
                    int us = IntPtr.Size == 8 ? 16 : 8;           // UNICODE_STRING
                    int off = 4 + (IntPtr.Size == 8 ? 4 : 0) + 8;  // Size (+pad), LogonId
                    off += 3 * us + 4 + 4;                          // 3 strings, LogonType, Session
                    if (IntPtr.Size == 8) off = (off + 7) & ~7;
                    IntPtr psid = Marshal.ReadIntPtr(d, off);
                    if (psid == IntPtr.Zero) continue;
                    if (new SecurityIdentifier(psid).Value == sid) found++;
                } finally { LsaFreeReturnBuffer(d); }
            }
        } finally { LsaFreeReturnBuffer(list); }
        return found;
    }
}
public static class GlimFs {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sa, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandleEx(IntPtr h, int cls, IntPtr buf, uint size);
    [DllImport("advapi32.dll")]
    static extern uint GetSecurityInfo(IntPtr h, int type, uint info, out IntPtr owner, out IntPtr group, out IntPtr dacl, out IntPtr sacl, out IntPtr sd);
    [DllImport("advapi32.dll")] static extern uint GetSecurityDescriptorLength(IntPtr sd);
    [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr p);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr p, uint access, out IntPtr tok);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool LookupPrivilegeValueW(string sys, string name, out long luid);
    [StructLayout(LayoutKind.Sequential, Pack = 4)] struct TP { public uint Count; public long Luid; public uint Attr; }
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool AdjustTokenPrivileges(IntPtr tok, bool disableAll, ref TP tp, uint len, IntPtr prev, IntPtr retLen);

    const uint READ_CONTROL = 0x20000, LIST = 0x1, SYNC = 0x100000;

    // The path in \\?\ form, so Windows takes it literally: no length limit,
    // and a trailing space or dot isn't trimmed (review 8: "C:\x\.claude2 "
    // was silently read as ".claude2").
    public static string Raw(string p) {
        if (p.Length == 2 && p[1] == ':') p += @"\";   // "C:" alone would open the volume
        if (p.StartsWith(@"\\?\")) return p;
        if (p.StartsWith(@"\\")) return @"\\?\UNC\" + p.Substring(2);
        return @"\\?\" + p;
    }
    const uint BACKUP = 0x02000000, REPARSE = 0x00200000;
    static readonly IntPtr BAD = new IntPtr(-1);

    // Turns on SeBackupPrivilege in this process (an elevated run holds it,
    // disabled). With it, the reads below get past a DACL that leaves the
    // owner out (READ_CONTROL and listing only; nothing is opened for data).
    public static bool EnableBackup() { return EnablePrivilege("SeBackupPrivilege"); }

    public static bool EnablePrivilege(string name) {
        IntPtr tok;
        if (!OpenProcessToken(GetCurrentProcess(), 0x28, out tok)) return false;
        try {
            long luid; if (!LookupPrivilegeValueW(null, name, out luid)) return false;
            var tp = new TP { Count = 1, Luid = luid, Attr = 2 };
            if (!AdjustTokenPrivileges(tok, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero)) return false;
            return Marshal.GetLastWin32Error() == 0;   // 1300 = not held
        } finally { CloseHandle(tok); }
    }

    // The object's owner, group and DACL, read from the object itself (a
    // link: the link's own, never its target's). null + error code on failure
    // (32 = in use with no sharing: nobody, glim-agent included, can open it).
    public static byte[] ReadSd(string path, out int error) { long id; return ReadSd(path, out error, out id); }
    // The same, with the file id from the same handle (0 if it can't be had).
    static byte[] ReadSd(string path, out int error, out long id) {
        error = 0; id = 0;
        IntPtr h = CreateFileW(Raw(path), READ_CONTROL, 7, IntPtr.Zero, 3, BACKUP | REPARSE, IntPtr.Zero);
        if (h == BAD) { error = Marshal.GetLastWin32Error(); return null; }
        try {
            BHFI fi; if (GetFileInformationByHandle(h, out fi)) id = ((long)fi.IdxHi << 32) | fi.IdxLo;
            IntPtr o, g, d, sa, sd;
            uint rc = GetSecurityInfo(h, 1, 7, out o, out g, out d, out sa, out sd);
            if (rc != 0) { error = (int)rc; return null; }
            try {
                int len = (int)GetSecurityDescriptorLength(sd);
                var b = new byte[len]; Marshal.Copy(sd, b, 0, len); return b;
            } finally { LocalFree(sd); }
        } finally { CloseHandle(h); }
    }

    public struct Entry { public string Path; public bool Dir; public bool Link; public long Id; }

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool SetKernelObjectSecurity(IntPtr h, uint info, byte[] sd);
    // Pack = 4: its FILETIMEs are two DWORDs, 4-aligned (review 2026-11-26
    // HIGH-B: as 8-aligned longs, "Links" read nFileIndexHigh).
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct BHFI { public uint Attr; public long C, A, W; public uint Vol, SizeHi, SizeLo, Links, IdxHi, IdxLo; }
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandle(IntPtr h, out BHFI info);
    [DllImport("advapi32.dll", SetLastError = true, EntryPoint = "AdjustTokenPrivileges")]
    static extern bool AdjustPrev(IntPtr tok, bool disableAll, ref TP tp, uint len, ref TP prev, out uint retLen);

    // Rewrite's refusal (negative, so never a Windows error code).
    public const int NullDacl = -3;
    const AceFlags Inh = AceFlags.ObjectInherit | AceFlags.ContainerInherit;
    const AceFlags Odd = AceFlags.InheritOnly | AceFlags.NoPropagateInherit;

    // Does `path` carry an explicit (not inherited) deny for `sid` covering
    // all of `mask` that applies to the object itself (not inherit-only) and,
    // for a tree, is inherited by files and folders all the way down (no
    // no-propagate)? Read from the object itself (setup reads back each lock).
    public static bool HasDeny(string path, string sid, uint mask, bool tree) {
        int e; byte[] sd = ReadSd(path, out e);
        if (sd == null) return false;
        var r = new RawSecurityDescriptor(sd, 0);
        if (r.DiscretionaryAcl == null) return false;
        foreach (GenericAce a in r.DiscretionaryAcl) {
            var k = a as KnownAce;
            if (k == null || a.AceType != AceType.AccessDenied) continue;
            if ((a.AceFlags & AceFlags.Inherited) != 0 || (a.AceFlags & Odd) != 0) continue;
            if (k.SecurityIdentifier.Value != sid) continue;
            if (((uint)k.AccessMask & mask) != mask) continue;
            if (tree && (a.AceFlags & Inh) != Inh) continue;
            return true;
        }
        return false;
    }

    // Puts an explicit deny for `sid` (`mask`; inheritable if `inherit`) first
    // in the object's own DACL. Review 2026-11-26 (H1, M1, M2): written with
    // SetKernelObjectSecurity on a handle to the object itself (backup
    // semantics; a link's own entry, never its target's), so Windows
    // recomputes nothing: no inherited entries re-stamped from a parent,
    // nothing passed down to children, the DACL's protected / auto-inherited
    // flags exactly as they were, owner unchanged. Only items created later
    // inherit it; callers give each existing item that needs one its own.
    // With SeRestorePrivilege (on only for the write) an elevated admin can
    // do this on folders SYSTEM or TrustedInstaller own.
    // Refused, never changed: a null or absent DACL (everyone allowed; a deny
    // alone would leave nobody else any access: NullDacl). An item owned by
    // glim-agent, or by a group every logon carries (Users, Everyone ...: its
    // owner's implicit rights are glim-agent's too, review 5 L3), gets
    // Administrators as its owner in the same write (elevated).
    // An existing explicit deny for `sid` is merged into the new one (masks
    // and inheritance OR'd, inherit-only / no-propagate dropped), never
    // narrowed. 0 on success, else a Windows error code or a refusal.
    public static int AddDeny(string path, string sid, uint mask, bool inherit) {
        return Rewrite(path, sid, mask, inherit, true);
    }

    // Removes every explicit deny for `sid` from the object's own DACL (same
    // way: nothing re-inherited or passed down).
    public static int RemoveDeny(string path, string sid) {
        return Rewrite(path, sid, 0, false, false);
    }

    // Turns a privilege on or off; returns whether it was on before.
    static bool SetPriv(string name, bool on) {
        IntPtr tok;
        if (!OpenProcessToken(GetCurrentProcess(), 0x28, out tok)) return false;
        try {
            long luid; if (!LookupPrivilegeValueW(null, name, out luid)) return false;
            var tp = new TP { Count = 1, Luid = luid, Attr = on ? 2u : 0u };
            var prev = new TP(); uint len;
            if (!AdjustPrev(tok, false, ref tp, (uint)Marshal.SizeOf(typeof(TP)), ref prev, out len)) return false;
            return prev.Count == 1 ? (prev.Attr & 2) != 0 : on;   // Count 0: it was already as asked
        } finally { CloseHandle(tok); }
    }

    static int Rewrite(string path, string sid, uint mask, bool inherit, bool add) {
        bool hadRestore = SetPriv("SeRestorePrivilege", true);
        try {
            IntPtr h = CreateFileW(Raw(path), READ_CONTROL | 0x40000 /* WRITE_DAC */ | (add ? 0x80000u /* WRITE_OWNER */ : 0u), 7, IntPtr.Zero, 3, BACKUP | REPARSE, IntPtr.Zero);
            if (h == BAD && add) h = CreateFileW(Raw(path), READ_CONTROL | 0x40000, 7, IntPtr.Zero, 3, BACKUP | REPARSE, IntPtr.Zero);   // not elevated: no owner change
            if (h == BAD) return Marshal.GetLastWin32Error();
            try {
                // Review 4 (M1): a hard-linked file is no longer refused. This
                // write changes only this one DACL (shared by every name of the
                // file) by adding glim-agent's deny; nothing is re-stamped, so
                // its other names gain nothing. Refusing it let anyone keep
                // setup failing with a planted link.
                IntPtr o, g, d, sa, psd;
                uint rc = GetSecurityInfo(h, 1, 5 /* OWNER | DACL */, out o, out g, out d, out sa, out psd);
                if (rc != 0) return (int)rc;
                byte[] sd;
                try { int len = (int)GetSecurityDescriptorLength(psd); sd = new byte[len]; Marshal.Copy(psd, sd, 0, len); } finally { LocalFree(psd); }
                var r = new RawSecurityDescriptor(sd, 0);
                if (r.DiscretionaryAcl == null) return add ? NullDacl : 0;   // null or absent: everyone allowed
                var acl = r.DiscretionaryAcl ?? new RawAcl(GenericAcl.AclRevision, 1);
                var me = new SecurityIdentifier(sid);
                int merged = (int)mask; AceFlags mflags = inherit ? Inh : AceFlags.None;
                bool found = false;
                for (int i = acl.Count - 1; i >= 0; i--) {
                    var k = acl[i] as KnownAce;
                    if (k != null && acl[i].AceType == AceType.AccessDenied && (acl[i].AceFlags & AceFlags.Inherited) == 0 && k.SecurityIdentifier == me) {
                        merged |= k.AccessMask; mflags |= acl[i].AceFlags & Inh;
                        acl.RemoveAce(i); found = true;
                    }
                }
                if (!add && !found) return 0;
                if (add) acl.InsertAce(0, new CommonAce(mflags, AceQualifier.AccessDenied, merged, me, false, null));
                // Only the DACL and its own flags: protected / auto-inherited kept as read.
                var keep = r.ControlFlags & (ControlFlags.DiscretionaryAclProtected | ControlFlags.DiscretionaryAclAutoInherited | ControlFlags.DiscretionaryAclAutoInheritRequired);
                // Without the request bit Windows drops "auto-inherited" (tested 2026-11-26); with it the
                // kernel keeps the object's own inherited entries, never recomputed from a parent.
                if ((keep & ControlFlags.DiscretionaryAclAutoInherited) != 0) keep |= ControlFlags.DiscretionaryAclAutoInheritRequired;
                var nsd = new RawSecurityDescriptor(keep | ControlFlags.DiscretionaryAclPresent | ControlFlags.SelfRelative, null, null, null, acl);
                var bin = new byte[nsd.BinaryLength]; nsd.GetBinaryForm(bin, 0);
                // An item glim-agent OWNS (itself or through a SID its logon
                // carries): the owner's implicit right to change the DACL beats
                // any deny (review 4 M1), so the owner becomes Administrators,
                // in the same write (SeRestorePrivilege).
                uint info = 4;
                if (add && r.Owner != null && (r.Owner == me || Array.IndexOf(GlimAuthz.LogonSids(), r.Owner.Value) >= 0)) {
                    nsd = new RawSecurityDescriptor(keep | ControlFlags.DiscretionaryAclPresent | ControlFlags.SelfRelative, new SecurityIdentifier("S-1-5-32-544"), null, null, acl);
                    bin = new byte[nsd.BinaryLength]; nsd.GetBinaryForm(bin, 0);
                    info = 5;
                }
                if (!SetKernelObjectSecurity(h, info, bin)) return Marshal.GetLastWin32Error();
                return 0;
            } finally { CloseHandle(h); }
        } finally { if (!hadRestore) SetPriv("SeRestorePrivilege", false); }
    }

    // A folder whose existing items may later gain children: does it carry a
    // deny for `sid` covering `mask` that new files and folders inside will
    // inherit (explicit, or an inherited copy icacls passed down; object and
    // container inherit, no inherit-only on the folder itself, no
    // no-propagate)? Review 2026-11-26 M-a: without one, a file a service
    // creates there later could be writable by glim-agent.
    public static bool HasInheritableDeny(string path, string sid, uint mask) {
        int e; byte[] sd = ReadSd(path, out e);
        return sd != null && InhDeny(sd, sid, mask);
    }
    static bool InhDeny(byte[] sd, string sid, uint mask) {
        var r = new RawSecurityDescriptor(sd, 0);
        if (r.DiscretionaryAcl == null) return false;
        foreach (GenericAce a in r.DiscretionaryAcl) {
            var k = a as KnownAce;
            if (k == null || a.AceType != AceType.AccessDenied) continue;
            if ((a.AceFlags & Odd) != 0 || (a.AceFlags & Inh) != Inh) continue;
            if (k.SecurityIdentifier.Value != sid) continue;
            if (((uint)k.AccessMask & mask) != mask) continue;
            return true;
        }
        return false;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct SA { public int Len; public IntPtr Sd; public bool Inherit; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateDirectoryW(string name, ref SA sa);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool ConvertStringSecurityDescriptorToSecurityDescriptorW(string sddl, uint rev, out IntPtr sd, out uint len);

    // Creates a NEW folder with exactly this security descriptor (SDDL, a
    // DACL only), in one step: no moment with other permissions, nothing
    // re-stamped. Fails (183) if it already exists. 0 on success.
    public static int CreateDirSddl(string path, string sddl) {
        IntPtr sd; uint len;
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, 1, out sd, out len)) return Marshal.GetLastWin32Error();
        try {
            var sa = new SA { Len = Marshal.SizeOf(typeof(SA)), Sd = sd, Inherit = false };
            if (!CreateDirectoryW(Raw(path), ref sa)) return Marshal.GetLastWin32Error();
            return 0;
        } finally { LocalFree(sd); }
    }

    // Replaces this one object's DACL with `sddl`'s (protected / auto-
    // inherited flags as the SDDL says), through the same non-propagating
    // kernel write as AddDeny. Only for a folder setup just emptied. 0 = ok.
    public static int SetDaclSddl(string path, string sddl) {
        var want = new RawSecurityDescriptor(sddl);
        IntPtr h = CreateFileW(Raw(path), READ_CONTROL | 0x40000 /* WRITE_DAC */, 7, IntPtr.Zero, 3, BACKUP | REPARSE, IntPtr.Zero);
        if (h == BAD) return Marshal.GetLastWin32Error();
        try {
            var keep = want.ControlFlags & (ControlFlags.DiscretionaryAclProtected | ControlFlags.DiscretionaryAclAutoInherited);
            var nsd = new RawSecurityDescriptor(keep | ControlFlags.DiscretionaryAclPresent | ControlFlags.SelfRelative, null, null, null, want.DiscretionaryAcl);
            var bin = new byte[nsd.BinaryLength]; nsd.GetBinaryForm(bin, 0);
            if (!SetKernelObjectSecurity(h, 4, bin)) return Marshal.GetLastWin32Error();
            return 0;
        } finally { CloseHandle(h); }
    }

    // Is `path` a real folder (not a link) whose owner is one of `owners` and
    // whose DACL is protected and holds exactly `sddl`'s entries (type,
    // flags, mask, SID; order ignored)? "" when it is, else what differs.
    public static string SameDir(string path, string sddl, string[] owners) { return SameItem(path, sddl, owners, true); }
    // The same for a real file (setup's sentinel in the work folder).
    public static string SameFile(string path, string sddl, string[] owners) { return SameItem(path, sddl, owners, false); }

    // A real folder (attributes read literally: \\?\, no MAX_PATH limit, no
    // trailing dot or space trimmed; review 3 L-7), never a link?
    public static bool IsRealDir(string path) {
        uint attr = GetFileAttributesW(Raw(path));
        return attr != 0xFFFFFFFF && (attr & 0x10) != 0 && (attr & 0x400) == 0;
    }

    // Can `path` be opened with no sharing at all (the link itself)? Only
    // when no other handle to it is open anywhere (review 3 H-1: one held
    // from before setup could still turn the folder into a junction).
    public static bool NoOtherHandles(string path) {
        // Data access (read, write, delete) asked for: Windows' sharing check
        // ignores READ_CONTROL alone, so only this conflicts with an open handle
        // (tested 2026-11-26).
        IntPtr h = CreateFileW(Raw(path), READ_CONTROL | 0x1 | 0x2 | 0x10000, 0, IntPtr.Zero, 3, BACKUP | REPARSE, IntPtr.Zero);
        if (h == BAD) return false;
        CloseHandle(h);
        return true;
    }

    static string SameItem(string path, string sddl, string[] owners, bool dir) {
        int e; byte[] sd = ReadSd(path, out e);
        if (sd == null) return "can't read it (error " + e + ")";
        if (IsLink(path)) return "it is a link";
        uint attr = GetFileAttributesW(Raw(path));
        if (attr == 0xFFFFFFFF || ((attr & 0x10) != 0) != dir) return dir ? "not a folder" : "not a file";
        var r = new RawSecurityDescriptor(sd, 0);
        if (r.Owner == null || Array.IndexOf(owners, r.Owner.Value) < 0) return "owner is " + (r.Owner == null ? "nobody" : r.Owner.Value);
        if ((r.ControlFlags & ControlFlags.DiscretionaryAclProtected) == 0) return "it inherits from its parent";
        var want = new RawSecurityDescriptor(sddl).DiscretionaryAcl;
        var have = r.DiscretionaryAcl;
        if (have == null) return "no DACL";
        var a = new List<string>(); var b = new List<string>();
        foreach (GenericAce x in have) { var k = x as KnownAce; a.Add(k == null ? "?" : ((int)x.AceType + "/" + (int)(x.AceFlags & ~AceFlags.Inherited) + "/" + k.AccessMask.ToString("X") + "/" + k.SecurityIdentifier.Value)); }
        foreach (GenericAce x in want) { var k = (KnownAce)x; b.Add((int)x.AceType + "/" + (int)x.AceFlags + "/" + k.AccessMask.ToString("X") + "/" + k.SecurityIdentifier.Value); }
        a.Sort(StringComparer.Ordinal); b.Sort(StringComparer.Ordinal);
        if (string.Join(";", a.ToArray()) != string.Join(";", b.ToArray())) return "its entries differ";
        return "";
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern uint GetFileAttributesW(string name);

    // Does `path` exist, taken literally (\\?\, the last link not followed)?
    // 0 only when Windows says file or path not found (errors 2, 3); 1 when
    // it opens; -1 for anything else (access denied ...): unknown, which
    // callers treat as "exists, not verified" (fail closed).
    public static int Exists(string path) {
        IntPtr h = CreateFileW(Raw(path), 0, 7, IntPtr.Zero, 3, BACKUP | REPARSE, IntPtr.Zero);
        if (h != BAD) { CloseHandle(h); return 1; }
        int e = Marshal.GetLastWin32Error();
        return (e == 2 || e == 3) ? 0 : -1;
    }

    [StructLayout(LayoutKind.Sequential)] struct ATTR_TAG { public uint Attr; public uint Tag; }
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(IntPtr h, uint code, IntPtr inBuf, uint inLen, IntPtr outBuf, uint outLen, out uint ret, IntPtr ov);

    // Where a junction / mount point / symlink points, read from the link
    // itself (works when the target is gone). null if it isn't one or can't
    // be read. A relative symlink's target comes back as stored (relative).
    public static string LinkTarget(string path) { bool rel, dos; return LinkTarget(path, out rel, out dos); }
    // The same; `relative` = the link itself says so (a symlink's flag, never
    // guessed from the text); `dos` = the target is stored as \??\ ...
    public static string LinkTarget(string path, out bool relative, out bool dos) {
        relative = false; dos = false;
        IntPtr h = CreateFileW(Raw(path), 0, 7, IntPtr.Zero, 3, BACKUP | REPARSE, IntPtr.Zero);
        if (h == BAD) return null;
        IntPtr buf = Marshal.AllocHGlobal(16384);
        try {
            uint got;
            if (!DeviceIoControl(h, 0x000900A8 /* FSCTL_GET_REPARSE_POINT */, IntPtr.Zero, 0, buf, 16384, out got, IntPtr.Zero)) return null;
            uint tag = (uint)Marshal.ReadInt32(buf, 0);
            int pathStart;
            if (tag == 0xA0000003) pathStart = 16;        // junction / mount point
            else if (tag == 0xA000000C) pathStart = 20;   // symlink (has a 4-byte Flags field first)
            else return null;
            if (tag == 0xA000000C) relative = (Marshal.ReadInt32(buf, 16) & 1) != 0;
            int subOff = Marshal.ReadInt16(buf, 8), subLen = Marshal.ReadInt16(buf, 10);
            int prOff = Marshal.ReadInt16(buf, 12), prLen = Marshal.ReadInt16(buf, 14);
            string sub = Marshal.PtrToStringUni(new IntPtr(buf.ToInt64() + pathStart + subOff), subLen / 2);
            dos = sub.StartsWith(@"\??\");
            if (sub.StartsWith(@"\??\UNC\")) return @"\\" + sub.Substring(8);
            if (sub.StartsWith(@"\??\")) return sub.Substring(4);
            // Only the stored target counts, never the display name (review:
            // a relative link could carry a misleading absolute PrintName).
            return sub;
        } finally { Marshal.FreeHGlobal(buf); CloseHandle(h); }
    }

    // True only for a name-surrogate reparse point (junction, mount point,
    // symlink): something that sends whoever opens it elsewhere. A cloud
    // placeholder (OneDrive) or an app alias is not a link.
    public static bool IsLink(string path) {
        IntPtr h = CreateFileW(Raw(path), 0x80, 7, IntPtr.Zero, 3, BACKUP | REPARSE, IntPtr.Zero);
        if (h == BAD) return false;
        IntPtr buf = Marshal.AllocHGlobal(8);
        try {
            if (!GetFileInformationByHandleEx(h, 9 /* FileAttributeTagInfo */, buf, 8)) return false;
            var t = (ATTR_TAG)Marshal.PtrToStructure(buf, typeof(ATTR_TAG));
            return (t.Attr & 0x400) != 0 && (t.Tag & 0x20000000) != 0;
        } finally { Marshal.FreeHGlobal(buf); CloseHandle(h); }
    }

    // The entries of a folder, listed by handle (backup semantics). null +
    // error code if it can't be listed.
    public static List<Entry> List(string dir, out int error) { long id; return List(dir, out error, out id); }
    // The same, with the folder's own id from the handle it was listed through.
    static List<Entry> List(string dir, out int error, out long id) {
        error = 0; id = 0;
        IntPtr h = CreateFileW(Raw(dir), LIST | SYNC, 7, IntPtr.Zero, 3, BACKUP | REPARSE, IntPtr.Zero);
        if (h == BAD) { error = Marshal.GetLastWin32Error(); return null; }
        BHFI fi; if (GetFileInformationByHandle(h, out fi)) id = ((long)fi.IdxHi << 32) | fi.IdxLo;
        var outv = new List<Entry>();
        IntPtr buf = Marshal.AllocHGlobal(65536);
        try {
            int cls = 0x0B;   // FileIdBothDirectoryRestartInfo, then FileIdBothDirectoryInfo
            while (true) {
                if (!GetFileInformationByHandleEx(h, cls, buf, 65536)) {
                    int e = Marshal.GetLastWin32Error();
                    if (e == 18) break;   // no more files
                    error = e; return null;
                }
                cls = 0x0A;
                int off = 0;
                while (true) {
                    IntPtr p = new IntPtr(buf.ToInt64() + off);
                    int next = Marshal.ReadInt32(p, 0);
                    uint attr = (uint)Marshal.ReadInt32(p, 56);
                    int nlen = Marshal.ReadInt32(p, 60);
                    // With the reparse attribute set, EaSize (offset 64) holds the reparse tag.
                    uint tag = (attr & 0x400) != 0 ? (uint)Marshal.ReadInt32(p, 64) : 0;
                    bool link = (attr & 0x400) != 0 && (tag & 0x20000000) != 0;   // IsReparseTagNameSurrogate
                    string name = Marshal.PtrToStringUni(new IntPtr(p.ToInt64() + 104), nlen / 2);
                    if (name != "." && name != "..") {
                        string full = dir.EndsWith("\\") ? dir + name : dir + "\\" + name;
                        outv.Add(new Entry { Path = full, Dir = (attr & 0x10) != 0, Link = link, Id = Marshal.ReadInt64(p, 96) });
                    }
                    if (next == 0) break;
                    off += next;
                }
            }
            return outv;
        } finally { Marshal.FreeHGlobal(buf); CloseHandle(h); }
    }

    // A readable description of the explicit (not inherited) allow entries in
    // `sd` that give any of `sids` a bit in `mask` ("" if none). A null DACL
    // grants everyone everything and is reported as such.
    public static string ExplicitGrant(byte[] sd, string[] sids, uint mask) { return Grant(sd, sids, mask, true); }

    // explicitOnly: only entries set on the object itself (any inheritance
    // flags: an inherit-only one reaches what's inside). Otherwise: every
    // allow entry that applies to the object itself (inherited ones too,
    // inherit-only ones not).
    public static string Grant(byte[] sd, string[] sids, uint mask, bool explicitOnly) {
        var r = new RawSecurityDescriptor(sd, 0);
        if (r.DiscretionaryAcl == null) return "no DACL at all (everyone: full control)";
        var parts = new List<string>();
        foreach (GenericAce a in r.DiscretionaryAcl) {
            var c = a as KnownAce;
            if (c == null) continue;
            var t = a.AceType;
            if (t != AceType.AccessAllowed && t != AceType.AccessAllowedCallback && t != AceType.AccessAllowedObject && t != AceType.AccessAllowedCallbackObject) continue;
            if (explicitOnly && (a.AceFlags & AceFlags.Inherited) != 0) continue;
            // Inherit-only counts when it passes to what's inside (review
            // 2026-11-26: Users RX + (OI)(IO)M = every file inside writable).
            if (!explicitOnly && (a.AceFlags & AceFlags.InheritOnly) != 0 && (a.AceFlags & Inh) == 0) continue;
            if (Array.IndexOf(sids, c.SecurityIdentifier.Value) < 0) continue;
            uint m = (uint)c.AccessMask;
            if ((m & mask) == 0) continue;
            string who;
            try { who = c.SecurityIdentifier.Translate(typeof(NTAccount)).Value; } catch { who = c.SecurityIdentifier.Value; }
            parts.Add(who + ": 0x" + m.ToString("X") + ((a.AceFlags & AceFlags.InheritOnly) != 0 ? " (for what's inside)" : ""));
        }
        return string.Join("; ", parts.ToArray());
    }

    public sealed class WalkResult {
        public List<string> Hits = new List<string>();        // path  (detail in Details)
        public List<string> Details = new List<string>();
        public List<bool> HitIsDir = new List<bool>();
        public List<string> Unreadable = new List<string>();
        public List<string> Unlistable = new List<string>();
        public List<string> Links = new List<string>();        // links met (not entered)
        public List<string> Unfinished = new List<string>();   // of Unlistable: those that kept changing (worth another try)
        public long Vanished;                                  // "not found" answers along the way (retried; see Walk)
        public long Items;
    }

    // Walks everything under `root` (the root itself excluded), never
    // entering a link. Mode "explicit": a hit is an item with an explicit
    // allow giving one of `sids` a bit of `mask`. Mode "access": a hit is an
    // item `checker` gets a bit of `mask` on. Mode "nodeny": a hit is a real
    // folder with no deny for sids[0] covering `mask` that its new items inherit.
    // Items deleted, renamed, moved or replaced while it walks (errors 2, 3)
    // are not "couldn't be read" (owner 2026-11-29) and never just dropped
    // (reviews 2026-11-29). Windows' file id tells which: an item that vanished
    // is looked up by its id (gone = deleted; elsewhere under `root` = the
    // folder it's in now is checked again; outside = reported), and a folder
    // counts as checked only while the same id is at its path (else it and
    // everything below it is checked again). Up to Rounds times; what still
    // changes then is reported. A change that leaves no trace while walking (an
    // item moved between two checks without being missed) can't be seen by any
    // walk: callers walk again at the end.
    // `skip`: items left out, with all below them (exact paths, any case).
    public static WalkResult Walk(string root, string mode, string[] sids, uint mask, GlimAuthz.Checker checker) { return Walk(root, mode, sids, mask, checker, null); }
    public static WalkResult Walk(string root, string mode, string[] sids, uint mask, GlimAuthz.Checker checker, string[] skip) {
        var w = new Walker { Root = root, Mode = mode, Sids = sids, Mask = mask, Checker = checker };
        if (skip != null) foreach (var x in skip) w.Skip.Add(x.TrimEnd('\\'));
        w.Q.Enqueue(root);
        for (int round = 0; ; round++) {
            w.First = round == 0;
            while (w.Q.Count > 0) w.Judge(w.Q.Dequeue());
            if (w.Churn.Count == 0 && w.Lost.Count == 0) return w.Res;
            System.Threading.Thread.Sleep(200);
            w.Resolve(round == Rounds);
            if (round == Rounds) {
                foreach (var d in w.Churn) w.Say(d, "kept changing while it was checked");
                return w.Res;
            }
            if (w.Churn.Count == 0) return w.Res;
            w.Forget();
            foreach (var d in w.Churn) w.Q.Enqueue(d);
            w.Churn.Clear();
        }
    }
    const int Rounds = 3, Passes = 5;

    sealed class Walker {
        public string Root, Mode; public string[] Sids; public uint Mask; public GlimAuthz.Checker Checker;
        public WalkResult Res = new WalkResult(); public bool First;
        public Dictionary<string, long> Dirs = new Dictionary<string, long>(StringComparer.Ordinal);   // folders queued: path -> id
        public HashSet<string> Hit = new HashSet<string>(StringComparer.Ordinal);      // reported already: each once
        public Queue<string> Q = new Queue<string>();
        public HashSet<string> Churn = new HashSet<string>(StringComparer.Ordinal);    // to check again
        public HashSet<string> Stale = new HashSet<string>(StringComparer.Ordinal);    // no longer what was checked, with all below
        public HashSet<string> Skip = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        public Dictionary<long, string> Lost = new Dictionary<long, string>();         // vanished: id -> last path

        static string Up(string p, string root) {
            int i = p.LastIndexOf('\\');
            string u = i > 0 ? p.Substring(0, i) : root;
            return u.Length < root.Length ? root : u;
        }

        // Something under `dir` vanished: the highest folder on the way down to
        // it that isn't the one that was checked is stale; its parent is listed
        // again (the folder itself if all are still the same).
        void Missing(string dir) {
            string stale = null;
            for (string c = dir; c != Root && c.Length > Root.Length; c = Up(c, Root)) {
                long id, had;
                bool same = FileId(c, out id) && Dirs.TryGetValue(c, out had) && had == id;
                if (!same) stale = c;
            }
            if (stale == null) { Churn.Add(dir); return; }
            Stale.Add(stale); Churn.Add(Up(stale, Root));
        }

        // What is wrong with an item with this descriptor ("" = nothing).
        string Why(byte[] sd, bool real) {
            if (Mode == "proof") {
                // what the checker gets on it now, and (a real folder) on a
                // file or folder created in it later
                uint now = Checker.Granted(sd) & Mask;
                uint later = real ? NewChildAccess(sd, Checker) & Mask : 0;
                return (now | later) != 0 ? "now 0x" + now.ToString("X") + ", new items 0x" + later.ToString("X") : "";
            }
            // a real folder that new items inside wouldn't get a deny from
            if (Mode == "nodeny") return real && !InhDeny(sd, Sids[0], Mask) ? "no inheritable deny" : "";
            if (Mode == "explicit") return ExplicitGrant(sd, Sids, Mask);
            uint g = Checker.Granted(sd) & Mask;
            return g != 0 ? "0x" + g.ToString("X") : "";
        }

        public void Judge(string dir) {
            var seen = new HashSet<string>(StringComparer.Ordinal);
            bool mine = false;   // this call alone put `dir` on Churn
            for (int pass = 0; pass < Passes; pass++) {
                int err; long did, was; var kids = List(dir, out err, out did);
                // Listed, but not the folder whose permissions were judged.
                if (kids != null && Dirs.TryGetValue(dir, out was) && did != was) { Res.Vanished++; Lost[was] = dir; Missing(dir); return; }
                if (kids == null) {
                    if (!Gone(err) || dir == Root) { if (Hit.Add("L" + dir)) Res.Unlistable.Add(dir + " (error " + err + ")"); return; }
                    long id;
                    if (Dirs.TryGetValue(dir, out id)) Lost[id] = dir;
                    Res.Vanished++; Missing(dir);
                    return;
                }
                bool lost = false;
                foreach (var k in kids) {
                    if (!seen.Add(k.Path)) continue;
                    if (Skip.Count > 0 && Skip.Contains(k.Path)) continue;
                    bool real = k.Dir && !k.Link;
                    long had;
                    if (real && Dirs.TryGetValue(k.Path, out had)) {
                        if (had != k.Id) { Stale.Add(k.Path); Churn.Add(dir); mine = false; }   // another folder under that name now
                        continue;
                    }
                    int e2; long kid; byte[] sd = ReadSd(k.Path, out e2, out kid);
                    // Not there, or another item under that name by now.
                    if ((sd == null && Gone(e2)) || (sd != null && kid != k.Id)) {
                        Res.Vanished++; seen.Remove(k.Path); lost = true; Lost[k.Id] = k.Path;
                        if (Exists(dir) == 0) { Missing(dir); return; }
                        continue;
                    }
                    if (real) { Dirs[k.Path] = k.Id; Q.Enqueue(k.Path); }
                    if (k.Link && Hit.Add("K" + k.Path)) Res.Links.Add(k.Path);
                    if (sd == null) { if (Hit.Add("U" + k.Path)) Res.Unreadable.Add(k.Path + " (error " + e2 + ")"); continue; }
                    if (First || real) Res.Items++;
                    string why = Why(sd, real);
                    if (why.Length > 0 && Hit.Add("H" + k.Path)) { Res.Hits.Add(k.Path); Res.Details.Add(why); Res.HitIsDir.Add(real); }
                }
                // A listing with nothing missing: settled, so an item missed by an
                // earlier pass of this call is no reason to check it again
                // (review 3 L-1; where that item went is looked up by its id).
                if (!lost) { if (mine) Churn.Remove(dir); return; }
                bool had0 = Churn.Contains(dir);
                Missing(dir);            // (its own path may hold another folder by now)
                if (!had0 && Churn.Contains(dir)) mine = true;
            }
        }

        // What vanished, by id: deleted, or where is it now?
        public void Resolve(bool last) {
            var still = new Dictionary<long, string>();
            IntPtr vol = CreateFileW(Raw(Root), 0x80, 7, IntPtr.Zero, 3, BACKUP | REPARSE, IntPtr.Zero);
            // "No such id" means deleted only where ids are what NTFS makes them.
            var fs = new System.Text.StringBuilder(64); uint x1, x2, x3;
            bool ntfs = vol != BAD && GetVolumeInformationByHandleW(vol, null, 0, out x1, out x2, out x3, fs, 64) && fs.ToString() == "NTFS";
            try {
                foreach (var l in Lost) {
                    string now = null; int e = 5; bool none = false;
                    if (vol != BAD) PathOfId(vol, l.Key, out now, out e, out none);
                    if (none && ntfs) continue;   // no such file any more: deleted
                    if (e != 0 || now == null) { if (last) Say(l.Value, "vanished; can't tell where it went (error " + e + ")"); else still[l.Key] = l.Value; continue; }
                    if (now == "") continue;   // deleted, still open somewhere
                    string r = Root.EndsWith("\\") ? Root : Root + "\\";
                    if (!now.StartsWith(r, StringComparison.OrdinalIgnoreCase)) {
                        // A file (a hard link losing a name here, or moved out),
                        // judged where it is now: nothing wrong = nothing to say.
                        int e3; long id3; byte[] sd3 = ReadSd(now, out e3, out id3);
                        uint at = GetFileAttributesW(Raw(now));
                        if (sd3 != null && id3 == l.Key && at != 0xFFFFFFFF && (at & 0x10) == 0 && Why(sd3, false) == "") continue;
                        Say(l.Value, "moved to " + now + " while it was checked"); continue;
                    }
                    // Under the root: in the spelling this walk uses for it.
                    now = r + now.Substring(r.Length);
                    Stale.Add(now); Churn.Add(Up(now, Root));
                }
            } finally { if (vol != BAD) CloseHandle(vol); }
            Lost = still;
            if (!last && still.Count > 0) foreach (var p in still.Values) Churn.Add(Root == Up(p, Root) || Exists(Up(p, Root)) != 1 ? Root : Up(p, Root));
        }
        public void Say(string path, string what) { if (Hit.Add("L" + path)) { Res.Unlistable.Add(path + " (" + what + ")"); Res.Unfinished.Add(path + " (" + what + ")"); } }

        // Folders no longer what was checked, and all below them: unknown again.
        public void Forget() {
            if (Stale.Count == 0) return;
            var drop = new List<string>();
            foreach (var d in Dirs.Keys)
                for (string c = d; c.Length > Root.Length; c = Up(c, Root)) if (Stale.Contains(c)) { drop.Add(d); break; }
            foreach (var d in drop) Dirs.Remove(d);
            Stale.Clear();
        }
    }

    [StructLayout(LayoutKind.Sequential)] struct FID { public uint Size; public int Type; public long Id; public long Pad; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool GetVolumeInformationByHandleW(IntPtr h, System.Text.StringBuilder name, uint nameLen, out uint serial, out uint maxComp, out uint flags, System.Text.StringBuilder fs, uint fsLen);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenFileById(IntPtr vol, ref FID id, uint access, uint share, IntPtr sa, uint flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint GetFinalPathNameByHandleW(IntPtr h, System.Text.StringBuilder buf, uint len, uint flags);

    // Where the file or folder with this id is now (the item itself, never a
    // link's target). `none` = opening by id said there is no such one (87, 2,
    // 3); the same codes from anything later mean nothing of the kind.
    static bool PathOfId(IntPtr vol, long id, out string path, out int error, out bool none) {
        path = null; error = 0; none = false;
        var d = new FID { Size = 24, Type = 0, Id = id };
        IntPtr h = OpenFileById(vol, ref d, 0x80, 7, IntPtr.Zero, BACKUP | REPARSE);
        if (h == BAD) { error = Marshal.GetLastWin32Error(); none = error == 87 || Gone(error); return false; }
        try {
            // Deleted but still open somewhere: no name left, or going.
            IntPtr st = Marshal.AllocHGlobal(24);   // FILE_STANDARD_INFO: sizes (16), NumberOfLinks, DeletePending, Directory
            try {
                if (GetFileInformationByHandleEx(h, 1, st, 24) && (Marshal.ReadInt32(st, 16) == 0 || Marshal.ReadByte(st, 20) != 0)) { path = ""; return true; }
            } finally { Marshal.FreeHGlobal(st); }
            var sb = new System.Text.StringBuilder(32768);
            uint n = GetFinalPathNameByHandleW(h, sb, 32768, 0);
            if (n == 0 || n >= 32768) { error = n == 0 ? Marshal.GetLastWin32Error() : 122; return false; }
            string p = sb.ToString();
            if (p.StartsWith(@"\\?\UNC\")) p = @"\\" + p.Substring(8);
            else if (p.StartsWith(@"\\?\")) p = p.Substring(4);
            path = p; return true;
        } finally { CloseHandle(h); }
    }
    // The id of what is at `path` now (a link itself).
    static bool FileId(string path, out long id) {
        id = 0;
        IntPtr h = CreateFileW(Raw(path), 0x80, 7, IntPtr.Zero, 3, BACKUP | REPARSE, IntPtr.Zero);
        if (h == BAD) return false;
        try {
            BHFI f; if (!GetFileInformationByHandle(h, out f)) return false;
            id = ((long)f.IdxHi << 32) | f.IdxLo; return true;
        } finally { CloseHandle(h); }
    }

    // "Not found": the file (2) or a folder on the way to it (3).
    public static bool Gone(int e) { return e == 2 || e == 3; }

    // What `checker` would get on a file or folder created in a folder with
    // descriptor `sd` (both, OR'd), by a service that takes the inherited
    // permissions: its inheritable entries as Windows hands them down, generic
    // rights mapped to file rights, owner SYSTEM. CREATOR OWNER becomes the
    // creator, who is never the one checked (it can't create there: its own
    // access to the folder is checked separately); CREATOR GROUP becomes the
    // creator's group, which the one checked may share (a local account's is
    // None, 513): counted as everyone. Entries not handled exactly count
    // against: conditional or object allows as plain allows; conditional or
    // object denies, and denies that stop one level down, as nothing. No inheritable entry = the
    // creator's own default permissions (a service's: SYSTEM, Administrators).
    public static uint NewChildAccess(byte[] sd, GlimAuthz.Checker checker) {
        var r = new RawSecurityDescriptor(sd, 0);
        if (r.DiscretionaryAcl == null) return 0xFFFFFFFF;
        var sys = new SecurityIdentifier("S-1-5-18");
        uint got = 0;
        foreach (AceFlags want in new[] { AceFlags.ObjectInherit, AceFlags.ContainerInherit }) {
            var acl = new RawAcl(GenericAcl.AclRevision, 8);
            foreach (GenericAce a in r.DiscretionaryAcl) {
                if ((a.AceFlags & want) == 0) continue;
                var q = a as QualifiedAce;
                if (q == null) return 0xFFFFFFFF;   // a kind we can't read: not proven
                if (q.SecurityIdentifier.Value == "S-1-3-0") continue;
                var who = q.SecurityIdentifier;
                if (who.Value == "S-1-3-1") { if (q.AceQualifier == AceQualifier.AccessDenied) continue; who = new SecurityIdentifier("S-1-1-0"); }
                if (q.AceQualifier == AceQualifier.AccessDenied && (a.AceFlags & AceFlags.NoPropagateInherit) != 0) continue;
                bool plain = a.AceType == AceType.AccessAllowed || a.AceType == AceType.AccessDenied;
                if (q.AceQualifier != AceQualifier.AccessAllowed && q.AceQualifier != AceQualifier.AccessDenied) continue;
                if (q.AceQualifier == AceQualifier.AccessDenied && !plain) continue;
                uint m = (uint)q.AccessMask;
                if ((m & 0x10000000) != 0) m |= 0x1F01FF;
                if ((m & 0x40000000) != 0) m |= 0x120116;
                if ((m & 0x80000000) != 0) m |= 0x120089;
                if ((m & 0x20000000) != 0) m |= 0x1200A0;
                m &= 0x0FFFFFFF;
                acl.InsertAce(acl.Count, new CommonAce(AceFlags.None, q.AceQualifier, (int)m, who, false, null));
            }
            if (acl.Count == 0) continue;
            var child = new RawSecurityDescriptor(ControlFlags.DiscretionaryAclPresent | ControlFlags.SelfRelative, sys, sys, null, acl);
            var b = new byte[child.BinaryLength]; child.GetBinaryForm(b, 0);
            got |= checker.Granted(b);
        }
        return got;
    }
}
'@
}


# Rights the checks care about.
$GlimRead = 0x1                                   # FILE_READ_DATA / FILE_LIST_DIRECTORY
$GlimWrite = 0x2 -bor 0x4 -bor 0x10000 -bor 0x40 -bor 0x40000 -bor 0x80000  # write/append (add file/subfolder), DELETE, DELETE_CHILD, WRITE_DAC, WRITE_OWNER

# GENERIC_READ / GENERIC_WRITE / GENERIC_ALL as stored in inheritable entries.
$GlimRead = $GlimRead -bor [int64]2147483648 -bor 0x10000000
$GlimWrite = $GlimWrite -bor 0x10 -bor 0x100 -bor 0x40000000 -bor 0x10000000

# Elevated: turn on the backup privilege once, so folders and permissions
# only SYSTEM can open can still be listed and read (review 7).
$GlimBackupOn = $false
try {
    $isAdm = (New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdm) { $GlimBackupOn = [GlimFs]::EnableBackup() }
} catch { }

# The four files Windows keeps open with no sharing at a drive root: nobody
# (glim-agent included) can open them, not even to read their permissions.
# They are reported by name as "in use by Windows", never as a failure.
$GlimInUse = 'pagefile.sys', 'hiberfil.sys', 'swapfile.sys', 'DumpStack.log.tmp'
function Test-GlimInUse([string]$Path) {
    (Split-Path -Parent $Path) -match '^[A-Za-z]:\\$' -and $GlimInUse -contains (Split-Path -Leaf $Path)
}

function Get-GlimAccess([string]$Sid, [string]$Path) {
    # The object's own owner, group and DACL (a link: the link's own).
    $e = 0
    $sd = [GlimFs]::ReadSd($Path, [ref]$e)
    if ($null -eq $sd) { throw "can't read the permissions of $Path (error $e)" }
    [GlimAuthz]::Granted($Sid, $sd)
}

# User rights glim-agent may hold (an allowlist: anything else is flagged),
# directly or through any SID its logon carries. Deny rights are fine (they
# only take away). Listing account rights needs elevation (LSA).
$GlimHarmless = 'SeChangeNotifyPrivilege', 'SeIncreaseWorkingSetPrivilege', 'SeTimeZonePrivilege', 'SeShutdownPrivilege', 'SeUndockPrivilege',
    'SeInteractiveLogonRight', 'SeNetworkLogonRight', 'SeBatchLogonRight', 'SeRemoteInteractiveLogonRight'

function Get-GlimPowerfulRights([string]$Sid, [string[]]$GroupSids) {
    $all = @($Sid) + @($GroupSids) + @([GlimAuthz]::LogonSids()) | Sort-Object -Unique
    foreach ($s in $all) {
        foreach ($r in [GlimAuthz]::Rights($s)) {
            if ($r -like 'SeDeny*' -or $GlimHarmless -contains $r) { continue }
            "$r (via $s)"
        }
    }
}
