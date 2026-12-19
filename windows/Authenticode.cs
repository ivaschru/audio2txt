using System.Runtime.InteropServices;
using System.Security.Cryptography.X509Certificates;

namespace Audio2TXT;

// Извлечение сертификата из PE само по себе не проверяет целостность.
// WinVerifyTrust проверяет подпись файла и цепочку доверия по правилам
// Windows. Издателя читаем именно из результата этой проверки.
internal static class Authenticode
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct FileInfo
    {
        internal uint Size;
        [MarshalAs(UnmanagedType.LPWStr)] internal string Path;
        internal IntPtr Handle, Subject;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TrustData
    {
        internal uint Size;
        internal IntPtr Policy, Client;
        internal uint UI, Revocation, Choice;
        internal IntPtr File;
        internal uint Action;
        internal IntPtr State, Url;
        internal uint Flags, Context;
        internal IntPtr SignatureSettings;
    }

    // Первые поля CRYPT_PROVIDER_CERT. Владелец указателя на сертификат
    // остаётся WinTrust до WTD_STATEACTION_CLOSE в блоке finally.
    [StructLayout(LayoutKind.Sequential)]
    private struct ProviderCert { internal uint Size; internal IntPtr Certificate; }

    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern int WinVerifyTrust(IntPtr owner, ref Guid action, ref TrustData data);
    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern IntPtr WTHelperProvDataFromStateData(IntPtr state);
    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern IntPtr WTHelperGetProvSignerFromChain(IntPtr data, uint index, int counterSigner, uint counterIndex);
    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern IntPtr WTHelperGetProvCertFromChain(IntPtr signer, uint index);

    internal static string? Publisher(string path)
    {
        Guid action = new("00AAC56B-CD44-11D0-8CC2-00C04FC295EE"); // GENERIC_VERIFY_V2
        var info = new FileInfo { Size = (uint)Marshal.SizeOf<FileInfo>(), Path = path };
        var data = new TrustData
        {
            Size = (uint)Marshal.SizeOf<TrustData>(), File = Marshal.AllocHGlobal((int)info.Size),
            UI = 2, Choice = 1, Action = 1, Revocation = 1 // NONE, FILE, VERIFY, WHOLECHAIN
        };
        Marshal.StructureToPtr(info, data.File, false);
        try
        {
            if (WinVerifyTrust(new IntPtr(-1), ref action, ref data) != 0) return null;
            var provider = WTHelperProvDataFromStateData(data.State);
            if (provider == IntPtr.Zero) return null;
            var signer = WTHelperGetProvSignerFromChain(provider, 0, 0, 0);
            if (signer == IntPtr.Zero) return null;
            var cert = WTHelperGetProvCertFromChain(signer, 0);
            if (cert == IntPtr.Zero) return null;
            using var leaf = new X509Certificate2(Marshal.PtrToStructure<ProviderCert>(cert).Certificate);
            // У облачной подписи короткоживущие сертификаты. Сверяем
            // удостоверенную личность и УЦ, серийный номер может меняться.
            return Convert.ToHexString(leaf.SubjectName.RawData) + "/" + Convert.ToHexString(leaf.IssuerName.RawData);
        }
        finally
        {
            data.Action = 2;
            WinVerifyTrust(new IntPtr(-1), ref action, ref data);
            Marshal.DestroyStructure<FileInfo>(data.File);
            Marshal.FreeHGlobal(data.File);
        }
    }
}
