using System.Text.Json;

namespace Audio2TXT;

internal sealed record WindowsRelease(Version Version, Uri Page, Uri? Installer, string? Digest)
{
    internal const string Releases = "https://github.com/ivaschru/audio2txt/releases";

    internal int Beta { get; init; }
    internal string Display => Label(Version, Beta);
    internal static string Label(Version version, int beta) =>
        beta > 0 ? $"{version} бета {beta}" : version.ToString();

    // Стабильный выпуск завершает серию бет с тем же номером версии.
    // Незнакомые предварительные каналы в предложение не включаем.
    internal bool NewerThan(Version version, int beta) =>
        Version > version || Version == version && beta > 0 && (Beta == 0 || Beta > beta);

    internal static WindowsRelease? Latest(JsonElement releases, bool includeBeta = false)
    {
        WindowsRelease? latest = null;
        const string prefix = "windows-v";
        foreach (var release in releases.EnumerateArray())
        {
            var tag = release.GetProperty("tag_name").GetString();
            if (tag == null || !tag.StartsWith(prefix, StringComparison.Ordinal) ||
                release.GetProperty("draft").GetBoolean()) continue;
            bool preview = release.GetProperty("prerelease").GetBoolean();
            var parts = tag[prefix.Length..].Split("-beta.", StringSplitOptions.None);
            int beta = 0;
            if (preview && (!includeBeta || parts.Length != 2 ||
                !int.TryParse(parts[1], out beta) || beta <= 0)) continue;
            if (!Version.TryParse(parts[0], out var version) || version.Build < 0 || version.Revision >= 0 ||
                tag != prefix + version + (preview ? $"-beta.{beta}" : "")) continue;
            var candidate = new WindowsRelease(version, new Uri(Releases + "/tag/" + tag), null, null) { Beta = beta };
            if (latest != null && !candidate.NewerThan(latest.Version, latest.Beta)) continue;
            latest = candidate;
            // Для беты доступна только страница выпуска с ручной загрузкой.
            // Фоновая установка по-прежнему требует стабильного подписанного EXE.
            if (preview) continue;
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
