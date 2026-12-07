using System.Net.Http.Json;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using Osmium.Core.Models;

namespace Osmium.App.Services;

internal sealed record UpdateRelease(string Version, string? Notes, Dictionary<string, string>? Downloads)
{
    public Uri? GetDownloadUri(string kind)
    {
        return Downloads != null &&
               Downloads.TryGetValue(kind, out var link) &&
               Uri.TryCreate(link, UriKind.Absolute, out var uri) &&
               uri.Scheme == Uri.UriSchemeHttps &&
               uri.Host.Length > 0 && uri.UserInfo.Length == 0
            ? uri
            : null;
    }
}

internal static class UpdateService
{
    internal static readonly Uri OsmiumPlusLatestReleaseUri =
        new("https://api.github.com/repos/Solitudeit/Osmium-Plus/releases/latest");

    private sealed record GitHubAsset(
        [property: JsonPropertyName("name")] string? Name,
        [property: JsonPropertyName("browser_download_url")] string? BrowserDownloadUrl);

    private sealed record GitHubRelease(
        [property: JsonPropertyName("tag_name")] string? TagName,
        [property: JsonPropertyName("body")] string? Body,
        [property: JsonPropertyName("html_url")] string? HtmlUrl,
        [property: JsonPropertyName("draft")] bool Draft,
        [property: JsonPropertyName("prerelease")] bool Prerelease,
        [property: JsonPropertyName("assets")] GitHubAsset[]? Assets);

    private static readonly Regex PlusTagRegex = new(
        @"^[vV]?(?<maj>\d+)\.(?<min>\d+)\.(?<pat>\d+)(?:(?:\.|-plus\.)(?<rev>\d+))?$",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    private static readonly HttpClient Client = new(new HttpClientHandler
    {
        AllowAutoRedirect = true,
        MaxAutomaticRedirections = 3,
        Proxy = Osmium.Core.Network.LocalProxyPolicy.Instance
    })
    {
        Timeout = TimeSpan.FromSeconds(10),
        MaxResponseContentBufferSize = 512 * 1024
    };

    internal static Version? ParsePlusVersion(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var m = PlusTagRegex.Match(raw.Trim());
        if (!m.Success) return AppVersionInfo.ParseFourPart(raw);
        if (!int.TryParse(m.Groups["maj"].Value, out int maj) ||
            !int.TryParse(m.Groups["min"].Value, out int min) ||
            !int.TryParse(m.Groups["pat"].Value, out int pat))
        {
            return null;
        }

        int rev = 0;
        if (m.Groups["rev"].Success && !int.TryParse(m.Groups["rev"].Value, out rev))
        {
            return null;
        }

        return new Version(maj, min, pat, rev);
    }

    public static async Task<UpdateRelease?> CheckAsync(Uri endpoint, string currentVersion, CancellationToken token)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, endpoint);
        request.Headers.TryAddWithoutValidation("Accept", "application/vnd.github+json");
        request.Headers.TryAddWithoutValidation("User-Agent",
            $"OsmiumPlus/{(string.IsNullOrWhiteSpace(currentVersion) ? "1.3.1.1" : currentVersion.Trim())}");

        using var response = await Client.SendAsync(request, token).ConfigureAwait(false);
        response.EnsureSuccessStatusCode();

        var gh = await response.Content.ReadFromJsonAsync<GitHubRelease>(cancellationToken: token)
            .ConfigureAwait(false);
        if (gh == null || gh.Draft || string.IsNullOrWhiteSpace(gh.TagName))
        {
            return null;
        }

        var latest = ParsePlusVersion(gh.TagName);
        var current = ParsePlusVersion(currentVersion);
        if (latest == null || current == null)
        {
            throw new JsonException("The update version could not be read.");
        }

        if (latest <= current) return null;

        string archToken = RuntimeInformation.ProcessArchitecture == Architecture.Arm64 ? "arm64" : "x64";
        var assets = gh.Assets ?? [];
        string? installerUrl = FindAssetUrl(assets, ".exe", archToken) ?? FindAssetUrl(assets, ".exe", null);
        string? portableUrl = FindAssetUrl(assets, ".zip", archToken) ?? FindAssetUrl(assets, ".zip", null);

        var downloads = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (!string.IsNullOrWhiteSpace(installerUrl))
        {
            downloads["installer"] = installerUrl;
        }
        else if (!string.IsNullOrWhiteSpace(gh.HtmlUrl))
        {
            downloads["installer"] = gh.HtmlUrl;
        }

        if (!string.IsNullOrWhiteSpace(portableUrl))
        {
            downloads["portable"] = portableUrl;
        }

        string displayVersion = gh.TagName.Trim().TrimStart('v', 'V');
        return new UpdateRelease(displayVersion, gh.Body?.Trim(), downloads);
    }

    private static string? FindAssetUrl(GitHubAsset[] assets, string extension, string? archToken)
    {
        foreach (var asset in assets)
        {
            if (string.IsNullOrWhiteSpace(asset.Name) || string.IsNullOrWhiteSpace(asset.BrowserDownloadUrl))
                continue;
            if (!asset.Name.EndsWith(extension, StringComparison.OrdinalIgnoreCase))
                continue;
            if (archToken != null && !asset.Name.Contains(archToken, StringComparison.OrdinalIgnoreCase))
                continue;
            return asset.BrowserDownloadUrl;
        }

        return null;
    }
}
