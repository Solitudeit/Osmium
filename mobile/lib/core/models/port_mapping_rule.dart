import 'package:osmium_mobile/core/i18n/osmium_l10n.dart';

/// One "listen locally, forward to the host" rule, matching the desktop
/// port mapping page so both platforms share TCP + UDP + LAN-bind semantics.
class PortMappingRule {
  const PortMappingRule({
    required this.id,
    required this.deviceId,
    required this.name,
    required this.localPort,
    required this.targetAddress,
    required this.targetPort,
    this.protocol = 'tcp',
    this.bindAddress = '127.0.0.1',
    this.autoStart = false,
    this.openScheme = '',
  });

  final String id;
  final String deviceId;
  final String name;
  final int localPort;
  final String targetAddress;
  final int targetPort;

  /// `'tcp'` or `'udp'`.
  final String protocol;

  /// `'127.0.0.1'` (default, device-local) or `'0.0.0.0'` (LAN-shared; auto-stopped on Wi-Fi change).
  final String bindAddress;
  final bool autoStart;

  /// Optional quick-launch scheme (`''`, `'http'`, `'https'`).
  final String openScheme;

  bool get isUdp => protocol.toLowerCase() == 'udp';
  bool get isWildcardBind =>
      bindAddress.trim() == '0.0.0.0' || bindAddress.trim() == '::';

  PortMappingRule copyWith({
    String? name,
    int? localPort,
    String? targetAddress,
    int? targetPort,
    String? protocol,
    String? bindAddress,
    bool? autoStart,
    String? openScheme,
  }) {
    return PortMappingRule(
      id: id,
      deviceId: deviceId,
      name: name ?? this.name,
      localPort: localPort ?? this.localPort,
      targetAddress: targetAddress ?? this.targetAddress,
      targetPort: targetPort ?? this.targetPort,
      protocol: protocol ?? this.protocol,
      bindAddress: bindAddress ?? this.bindAddress,
      autoStart: autoStart ?? this.autoStart,
      openScheme: openScheme ?? this.openScheme,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'deviceId': deviceId,
    'name': name,
    'localPort': localPort,
    'targetAddress': targetAddress,
    'targetPort': targetPort,
    'protocol': protocol,
    'bindAddress': bindAddress,
    'autoStart': autoStart,
    'openScheme': openScheme,
  };

  static PortMappingRule? fromJson(Map<String, dynamic> json) {
    final id = json['id']?.toString() ?? '';
    final deviceId = json['deviceId']?.toString() ?? '';
    final localPort = (json['localPort'] as num?)?.toInt() ?? 0;
    final targetPort = (json['targetPort'] as num?)?.toInt() ?? 0;
    if (id.isEmpty || localPort <= 0 || targetPort <= 0) return null;
    final rawProto = (json['protocol'] ?? 'tcp').toString().toLowerCase();
    final rawBind = (json['bindAddress'] ?? '127.0.0.1').toString().trim();
    return PortMappingRule(
      id: id,
      deviceId: deviceId,
      name: json['name']?.toString() ?? '',
      localPort: localPort,
      targetAddress: json['targetAddress']?.toString() ?? '127.0.0.1',
      targetPort: targetPort,
      protocol: rawProto == 'udp' ? 'udp' : 'tcp',
      bindAddress: rawBind.isEmpty ? '127.0.0.1' : rawBind,
      autoStart: json['autoStart'] == true,
      openScheme: (json['openScheme'] ?? '').toString().trim(),
    );
  }

  String get summary {
    final base = OsmiumI18n.current.portMappingSummary(
      localPort,
      targetAddress,
      targetPort,
    );
    final proto = isUdp ? '[UDP] ' : '[TCP] ';
    final bindTag = isWildcardBind ? ' (LAN 0.0.0.0)' : '';
    return '$proto$base$bindTag';
  }
}
