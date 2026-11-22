import 'dart:io';

/// Base exception for failures while communicating with a Pterodactyl panel.
///
/// [message] is a complete sentence written for the operator, so callers can
/// print the exception directly.
sealed class PterodactylException implements Exception {
  const PterodactylException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The client was configured with an invalid or unsafe endpoint.
final class PterodactylConfigurationException extends PterodactylException {
  const PterodactylConfigurationException(
    super.message, {
    this.certificatePath,
  });

  /// Set when the trusted CA file is the problem, so a prompt can offer to
  /// replace or drop it.
  final String? certificatePath;
}

/// Why a panel or node could not be reached.
enum PterodactylConnectionFailure {
  certificate,

  /// The TLS handshake broke off for a reason other than trust, typically
  /// HTTPS sent to a plain HTTP port.
  tls,
  dns,
  timeout,
  refused,
  other,
}

/// The panel could not be reached before the request completed.
final class PterodactylConnectionException extends PterodactylException {
  const PterodactylConnectionException(
    super.message, {
    this.failure = PterodactylConnectionFailure.other,
    this.host,
    this.cause,
  });

  final PterodactylConnectionFailure failure;
  final String? host;
  final Object? cause;
}

/// The panel returned a non-successful HTTP response.
///
/// Only Pterodactyl's structured error summary (code and a bounded, sanitized
/// detail) is retained. Raw response bodies are discarded because they can
/// contain sensitive configuration values or third-party proxy output.
final class PterodactylApiException extends PterodactylException {
  const PterodactylApiException({
    required this.statusCode,
    required this.method,
    required this.uri,
    required String message,
    this.errorCode,
    this.detail,
  }) : super(message);

  final int statusCode;
  final String method;
  final Uri uri;
  final String? errorCode;
  final String? detail;

  /// Route-level denial: a rejected key (401) or a refused action (403).
  /// Used where either answer means "this credential cannot use this route".
  bool get isUnauthorized =>
      statusCode == HttpStatus.unauthorized ||
      statusCode == HttpStatus.forbidden;

  /// The panel does not accept the key at all; replacing it can help.
  bool get isKeyRejected => statusCode == HttpStatus.unauthorized;

  /// The key is valid but the panel refuses this caller, typically an API key
  /// IP allow-list or missing permission. A new key would not help.
  bool get isForbidden => statusCode == HttpStatus.forbidden;

  bool get isRateLimited => statusCode == HttpStatus.tooManyRequests;
}

/// A successful response did not match Pterodactyl's documented JSON shape.
final class PterodactylProtocolException extends PterodactylException {
  const PterodactylProtocolException(super.message);
}

/// An Application key cannot read one resource required to build the
/// zero-server creation catalog.
final class PterodactylCreationCatalogPermissionException
    extends PterodactylException {
  const PterodactylCreationCatalogPermissionException({
    required this.permission,
  }) : super(
         'Creation catalog requires Application API $permission permission.',
       );

  final String permission;
}

/// No server on the panel matches the selector the operator gave.
final class PterodactylServerNotFoundException extends PterodactylException {
  const PterodactylServerNotFoundException(this.selector)
    : super('No remote server matches: $selector');

  final String selector;
}

/// No profile or no saved Client key: the operator has to connect first.
final class PterodactylNotConnectedException extends PterodactylException {
  const PterodactylNotConnectedException(super.message);
}

/// The operator-facing sentence for an HTTP failure from the panel.
String pterodactylApiErrorMessage(int statusCode, String? detail) {
  final String? trimmed = detail != null && detail.endsWith('.')
      ? detail.substring(0, detail.length - 1)
      : detail;
  final String suffix = trimmed == null ? '' : ': $trimmed';
  return switch (statusCode) {
    HttpStatus.unauthorized =>
      'The panel rejected the API key (HTTP 401)$suffix.',
    HttpStatus.forbidden =>
      'The panel refused access (HTTP 403)$suffix. Check the API key\'s '
          'allowed IPs and the account\'s permissions.',
    HttpStatus.notFound => 'The panel has no such resource (HTTP 404)$suffix.',
    HttpStatus.tooManyRequests =>
      'The panel is rate limiting requests (HTTP 429). Wait a minute and '
          'retry.',
    _ when statusCode >= 500 =>
      'The panel failed with HTTP $statusCode$suffix.',
    _ => 'The panel answered HTTP $statusCode$suffix.',
  };
}

/// A few words for status lines, such as the disconnected dashboard.
String pterodactylFailureSummary(Object error) => switch (error) {
  PterodactylApiException(isKeyRejected: true) => 'key rejected',
  PterodactylApiException(isForbidden: true) => 'access refused by panel',
  PterodactylApiException(isRateLimited: true) => 'rate limited by panel',
  PterodactylApiException(:final int statusCode) when statusCode >= 500 =>
    'panel error (HTTP $statusCode)',
  PterodactylApiException(:final int statusCode) =>
    'panel answered HTTP $statusCode',
  PterodactylConnectionException(
    failure: PterodactylConnectionFailure.certificate,
  ) =>
    'certificate not trusted',
  PterodactylConnectionException(failure: PterodactylConnectionFailure.tls) =>
    'TLS handshake failed',
  PterodactylConnectionException(
    failure: PterodactylConnectionFailure.dns,
    :final String? host,
  ) =>
    host == null ? 'can\'t resolve panel host' : 'can\'t resolve $host',
  PterodactylConnectionException(
    failure: PterodactylConnectionFailure.timeout,
  ) =>
    'panel did not answer',
  PterodactylConnectionException() => 'can\'t reach panel',
  PterodactylNotConnectedException() => 'no API key saved',
  PterodactylProtocolException() => 'unexpected panel response',
  _ => 'connection failed',
};

/// Whether [error] means the peer's certificate failed verification, as
/// opposed to a handshake that never finished.
bool pterodactylCertificateRejected(TlsException error) {
  if (error is CertificateException) return true;
  return RegExp(
    r'certificate[_ ]verify[_ ]failed',
    caseSensitive: false,
  ).hasMatch('${error.message} ${error.osError?.message ?? ''}');
}

/// The TLS library's reason on one line, for messages like
/// `TLS handshake with host failed: reason`.
String pterodactylTlsReason(TlsException error) {
  final String os = error.osError?.message ?? '';
  final String text = os.isEmpty || error.message.contains(os)
      ? error.message
      : '${error.message} ($os)';
  final String reason = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return reason.isEmpty ? 'connection closed' : reason;
}
