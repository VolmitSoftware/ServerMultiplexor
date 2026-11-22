import 'package:path/path.dart' as p;

/// Non-secret connection settings for one Pterodactyl Panel.
///
/// API credentials deliberately do not belong to this model. They are resolved
/// separately through credential stores so profile files remain safe to keep
/// under `.multiplexor`.
final class PterodactylProfile {
  PterodactylProfile({
    required String id,
    required String name,
    required Uri panelUri,
    String? trustedCertificatePath,
  }) : id = normalizeId(id),
       name = _normalizeName(name),
       panelUri = _normalizePanelUri(panelUri),
       trustedCertificatePath = _normalizeCertificatePath(
         trustedCertificatePath,
       );

  /// The profile a connect request should write. Without an explicit [id],
  /// a profile already pointing at [origin] is reused, otherwise an ID is
  /// derived from the host. Name and trusted certificate carry over from the
  /// profile being replaced unless given; [keepTrustedCertificate] false
  /// drops a saved certificate the operator no longer wants.
  factory PterodactylProfile.forConnect({
    required Iterable<PterodactylProfile> existing,
    required Uri origin,
    String? id,
    String? name,
    String? trustedCertificatePath,
    bool keepTrustedCertificate = true,
  }) {
    final List<PterodactylProfile> profiles = existing.toList(growable: false);
    final String targetOrigin = _normalizePanelUri(origin).origin;
    final String targetId = id != null
        ? normalizeId(id)
        : profiles
                  .where(
                    (PterodactylProfile item) => item.origin == targetOrigin,
                  )
                  .firstOrNull
                  ?.id ??
              suggestId(
                origin,
                profiles.map((PterodactylProfile item) => item.id),
              );
    final PterodactylProfile? previous = profiles
        .where((PterodactylProfile item) => item.id == targetId)
        .firstOrNull;
    return PterodactylProfile(
      id: targetId,
      name: name ?? previous?.name ?? origin.host.toLowerCase(),
      panelUri: origin,
      trustedCertificatePath:
          trustedCertificatePath ??
          (keepTrustedCertificate ? previous?.trustedCertificatePath : null),
    );
  }

  static final RegExp _idPattern = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');
  static final RegExp _controlCharacterPattern = RegExp(r'[\x00-\x1f\x7f]');

  final String id;
  final String name;
  final Uri panelUri;

  /// Optional absolute PEM bundle used in addition to platform trust roots.
  final String? trustedCertificatePath;

  /// The exact HTTPS origin to which credentials may be sent.
  String get origin => panelUri.origin;

  static String normalizeId(String value) {
    final String normalized = value.trim().toLowerCase();
    if (!_idPattern.hasMatch(normalized)) {
      throw const FormatException(
        'Pterodactyl profile IDs must use 1-64 lowercase letters, digits, '
        'underscores, or hyphens, and must start with a letter or digit.',
      );
    }
    return normalized;
  }

  /// A readable, unused ID derived from the panel host, such as
  /// `panel-example-com`, so connecting never asks for one.
  static String suggestId(Uri panelUri, Iterable<String> takenIds) {
    final Set<String> taken = takenIds.toSet();
    String base = panelUri.host
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (base.isEmpty) base = 'remote';
    // Leave room for a "-NN" suffix inside the 64-character limit.
    if (base.length > 60) {
      base = base.substring(0, 60).replaceAll(RegExp(r'-+$'), '');
    }
    if (!taken.contains(base)) return base;
    for (int suffix = 2; ; suffix++) {
      final String candidate = '$base-$suffix';
      if (!taken.contains(candidate)) return candidate;
    }
  }

  static bool isValidId(String value) {
    try {
      normalizeId(value);
      return true;
    } on FormatException {
      return false;
    }
  }

  static String _normalizeName(String value) {
    final String normalized = value.trim();
    if (normalized.isEmpty ||
        normalized.length > 100 ||
        _controlCharacterPattern.hasMatch(normalized)) {
      throw const FormatException(
        'Pterodactyl profile names must contain 1-100 printable characters.',
      );
    }
    return normalized;
  }

  static Uri _normalizePanelUri(Uri value) {
    if (!value.hasScheme ||
        value.scheme.toLowerCase() != 'https' ||
        value.host.isEmpty) {
      throw const FormatException(
        'Pterodactyl Panel URLs must be absolute HTTPS URLs.',
      );
    }
    if (value.userInfo.isNotEmpty ||
        value.hasQuery ||
        value.hasFragment ||
        (value.path.isNotEmpty && value.path != '/')) {
      throw const FormatException(
        'Pterodactyl Panel URLs must contain only an HTTPS origin.',
      );
    }

    return Uri(
      scheme: 'https',
      host: value.host,
      port: value.hasPort && value.port != 443 ? value.port : null,
    );
  }

  static String? _normalizeCertificatePath(String? value) {
    if (value == null) {
      return null;
    }
    final String normalized = value.trim();
    if (normalized.isEmpty ||
        !p.isAbsolute(normalized) ||
        _controlCharacterPattern.hasMatch(normalized)) {
      throw const FormatException(
        'The trusted certificate path must be an absolute local path.',
      );
    }
    return p.normalize(normalized);
  }

  @override
  bool operator ==(Object other) {
    return other is PterodactylProfile &&
        other.id == id &&
        other.name == name &&
        other.panelUri == panelUri &&
        other.trustedCertificatePath == trustedCertificatePath;
  }

  @override
  int get hashCode => Object.hash(id, name, panelUri, trustedCertificatePath);

  @override
  String toString() => 'PterodactylProfile($id, $origin)';
}

/// A panel address typed or pasted by the operator, reduced to the HTTPS
/// origin that API keys may be sent to.
final class PterodactylPanelAddress {
  const PterodactylPanelAddress._(this.origin, this.serverIdentifier);

  /// Accepts a bare host, a full URL with any path, or a copied
  /// `/server/<id>` link, whose server ID is kept so it can be selected.
  factory PterodactylPanelAddress.parse(String input) {
    final String trimmed = input.trim();
    if (trimmed.isEmpty) {
      throw const FormatException(
        'Enter the panel address, for example panel.example.com.',
      );
    }
    final String withScheme = trimmed.contains('://')
        ? trimmed
        : 'https://$trimmed';
    final Uri? parsed = Uri.tryParse(withScheme);
    if (parsed == null) {
      throw FormatException('$trimmed is not a valid address.');
    }
    final String scheme = parsed.scheme.toLowerCase();
    if (scheme == 'http') {
      throw const FormatException(
        'Use https://. Multiplexor sends your API key with every request, '
        'and plain http would expose it on the network.',
      );
    }
    if (scheme != 'https') {
      throw FormatException('Use an https:// panel address, not $scheme://.');
    }
    if (parsed.host.isEmpty) {
      throw FormatException('$trimmed has no host name.');
    }
    final RegExpMatch? server = RegExp(
      r'^/server/([A-Za-z0-9-]{1,64})(?:/|$)',
    ).firstMatch(parsed.path);
    return PterodactylPanelAddress._(
      Uri(
        scheme: 'https',
        host: parsed.host.toLowerCase(),
        port: parsed.hasPort && parsed.port != 443 ? parsed.port : null,
      ),
      server?.group(1),
    );
  }

  final Uri origin;
  final String? serverIdentifier;
}
