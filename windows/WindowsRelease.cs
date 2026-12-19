using System.Text.Json;

namespace Audio2TXT;

internal sealed record WindowsRelease(Version Version, Uri Page, Uri? Installer, string? Digest)
{
    internal const string Releases = "https://github.com/ivaschru/audio2txt/releases";

    internal static WindowsRelease? Latest(JsonElement releases)
    {
        WindowsRelease? latest = null;
        const string prefix = "windows-v";
        foreach (var release in releases.EnumerateArray())
        {
            var tag = release.GetProperty("tag_name").GetString();
            if (tag == null || !tag.StartsWith(prefix, StringComparison.Ordinal) ||
                release.GetProperty("draft").GetBoolean() || release.GetProperty("prerelease").GetBoolean() ||
                !Version.TryParse(tag[prefix.Length..], out var version) || tag != prefix + version ||
                version <= latest?.Version) continue;
            // Запускаем только полный x64-дистрибутив с закреплённого адреса.
            // Чужие ссылки из описания релиза и macOS-пакеты не используются.
            latest = new(version, new Uri(Releases + "/tag/" + tag), null, null);
            if (!release.TryGetProperty("assets", out var assets)) continue;
            string file = $"Audio2TXT-{version}-Windows-x64-Offline-Setup.exe";
            foreach (var asset in assets.EnumerateArray())
            {
                if (asset.GetProperty("name").GetString() != file ||
                    !asset.TryGetProperty("digest", out var digest) ||
                    digest.GetString() is not { Length: 71 } hash || !hash.StartsWith("sha256:", StringComparison.Ordinal)) continue;
                latest = latest with { Installer = new Uri(Releases + "/download/" + tag + "/" + file), Digest = hash[7..] };
            }
        }
        return latest;
    }
}
