import 'package:dio/dio.dart';

import 'package:osmium_mobile/core/constants/osmium_constants.dart';

class MobileUpdate {
  const MobileUpdate(
    this.version,
    this.announcementId,
    this.notes,
    this.downloadUri,
  );

  final String version;
  final String announcementId;
  final String notes;
  final Uri? downloadUri;
}

class IosUpdateUnavailable implements Exception {
  const IosUpdateUnavailable();
}

class MobileUpdateService {
  static final _client = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 8),
      followRedirects: true,
      maxRedirects: 3,
      headers: const {
        'Accept': 'application/vnd.github+json',
        'User-Agent': OsmiumConstants.userAgent,
      },
    ),
  );

  static final _tagRegex = RegExp(
    r'^[vV]?(\d+)\.(\d+)\.(\d+)(?:(?:\.|-plus\.)(\d+))?$',
  );

  /// Parses tags like `v1.3.0-plus.3`, `1.3.0.3`, or `v1.3.1` into a 4-tuple.
  static (int, int, int, int)? parseVersionTuple(String? raw) {
    if (raw == null) return null;
    final m = _tagRegex.firstMatch(raw.trim());
    if (m == null) return null;
    final maj = int.tryParse(m.group(1)!);
    final min = int.tryParse(m.group(2)!);
    final pat = int.tryParse(m.group(3)!);
    final rev = m.group(4) == null ? 0 : int.tryParse(m.group(4)!);
    if (maj == null || min == null || pat == null || rev == null) return null;
    return (maj, min, pat, rev);
  }

  static bool isNewerTag(String candidateTag, String currentTag) {
    final latest = parseVersionTuple(candidateTag);
    final current = parseVersionTuple(currentTag);
    if (latest == null || current == null) return false;
    if (latest.$1 != current.$1) return latest.$1 > current.$1;
    if (latest.$2 != current.$2) return latest.$2 > current.$2;
    if (latest.$3 != current.$3) return latest.$3 > current.$3;
    return latest.$4 > current.$4;
  }

  /// Checks Osmium Plus GitHub Releases (`Solitudeit/Osmium-Plus`) instead of
  /// the upstream official Osmium update feed.
  static Future<MobileUpdate?> check(
    int installedVersionCode, {
    required String baseUrl,
    required bool isIos,
  }) async {
    final response = await _client.get<Map<String, dynamic>>(
      OsmiumConstants.osmiumPlusLatestReleaseApiUrl,
    );
    final release = response.data;
    if (release == null) {
      throw const FormatException('Empty GitHub release response');
    }
    if (release['draft'] == true) return null;

    final tagName = (release['tag_name'] ?? '').toString().trim();
    if (tagName.isEmpty) {
      throw const FormatException('Missing tag_name in release');
    }
    if (!isNewerTag(tagName, OsmiumConstants.osmiumPlusReleaseTag)) {
      return null;
    }

    final assets = (release['assets'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .toList();

    final wantExt = isIos ? '.ipa' : '.apk';
    String? directUrl;
    for (final asset in assets) {
      final name = (asset['name'] ?? '').toString().toLowerCase();
      final url = (asset['browser_download_url'] ?? '').toString();
      if (name.endsWith(wantExt) && !name.contains('-test.') && url.isNotEmpty) {
        directUrl = url;
        break;
      }
    }

    if (isIos && directUrl == null) {
      throw const IosUpdateUnavailable();
    }

    final fallbackPage = (release['html_url'] ?? '').toString();
    final chosenUrl = directUrl ?? (fallbackPage.isNotEmpty ? fallbackPage : null);
    final uri = chosenUrl != null ? Uri.tryParse(chosenUrl) : null;
    final notes = (release['body'] ?? '').toString().trim();
    final displayVersion = tagName.replaceFirst(RegExp(r'^[vV]'), '');

    return MobileUpdate(
      displayVersion,
      tagName,
      notes,
      uri != null &&
              uri.scheme == 'https' &&
              uri.host.isNotEmpty &&
              uri.userInfo.isEmpty
          ? uri
          : null,
    );
  }
}
