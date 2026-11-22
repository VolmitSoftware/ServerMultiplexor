import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'pterodactyl_console_protocol.dart';
import 'pterodactyl_errors.dart';
import 'pterodactyl_models.dart';

final class PterodactylTransportRequest {
  const PterodactylTransportRequest({
    required this.method,
    required this.uri,
    required this.headers,
    this.body,
    this.bytes,
    this.timeout,
  });

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String? body;

  /// Binary body for uploads; mutually exclusive with [body].
  final List<int>? bytes;

  /// Overrides the transport's per-step timeout, for large uploads.
  final Duration? timeout;
}

final class PterodactylTransportResponse {
  const PterodactylTransportResponse({
    required this.statusCode,
    required this.body,
  });

  final int statusCode;
  final String body;
}

abstract interface class PterodactylTransport {
  Future<PterodactylTransportResponse> send(
    PterodactylTransportRequest request,
  );

  void close();
}

/// Why [path] cannot serve as a trusted CA file, or null when it is a usable
/// PEM certificate. Keychain Access exports DER `.cer` files by default, so
/// that case names the conversion command.
String? pterodactylCertificateFileProblem(String path) {
  final File file = File(path);
  if (!file.existsSync()) return 'CA certificate $path does not exist.';
  final List<int> bytes;
  try {
    bytes = file.readAsBytesSync();
  } on FileSystemException {
    return 'Cannot read CA certificate $path.';
  }
  if (!latin1
      .decode(bytes, allowInvalid: true)
      .contains('-----BEGIN CERTIFICATE-----')) {
    // 0x30 opens the ASN.1 SEQUENCE every DER certificate starts with.
    if (bytes.isNotEmpty && bytes.first == 0x30) {
      final String pem = path.toLowerCase().endsWith('.pem')
          ? '$path.converted.pem'
          : '${path.replaceFirst(RegExp(r'\.(cer|crt|der)$', caseSensitive: false), '')}.pem';
      return '$path is a DER certificate; Multiplexor needs PEM. Convert it '
          'with: openssl x509 -inform der -in $path -out $pem';
    }
    return '$path is not a PEM certificate.';
  }
  try {
    SecurityContext(withTrustedRoots: false).setTrustedCertificates(path);
  } on Exception {
    return 'Cannot read a PEM certificate from $path.';
  }
  return null;
}

/// A strict-TLS transport. Redirects are never followed and certificate
/// verification is never disabled.
final class DartIoPterodactylTransport implements PterodactylTransport {
  DartIoPterodactylTransport({
    String? trustedCertificatePath,
    this.timeout = const Duration(seconds: 15),
    this.maximumResponseBytes = 8 * 1024 * 1024,
    HttpClient Function(SecurityContext context)? clientFactory,
  }) : _client = _createClient(trustedCertificatePath, clientFactory);

  final HttpClient _client;
  final Duration timeout;
  final int maximumResponseBytes;

  static HttpClient _createClient(
    String? trustedCertificatePath,
    HttpClient Function(SecurityContext context)? clientFactory,
  ) {
    final SecurityContext context = SecurityContext(withTrustedRoots: true);
    if (trustedCertificatePath != null) {
      final String? problem = pterodactylCertificateFileProblem(
        trustedCertificatePath,
      );
      if (problem != null) {
        throw PterodactylConfigurationException(
          problem,
          certificatePath: trustedCertificatePath,
        );
      }
      context.setTrustedCertificates(trustedCertificatePath);
    }
    return clientFactory?.call(context) ?? HttpClient(context: context);
  }

  @override
  Future<PterodactylTransportResponse> send(
    PterodactylTransportRequest request,
  ) async {
    final Duration stepTimeout = request.timeout ?? timeout;
    try {
      final HttpClientRequest outgoing = await _client
          .openUrl(request.method, request.uri)
          .timeout(stepTimeout);
      outgoing.followRedirects = false;
      outgoing.maxRedirects = 0;
      request.headers.forEach(outgoing.headers.set);
      final String? body = request.body;
      final List<int>? bytes = request.bytes;
      if (body != null) {
        outgoing.add(utf8.encode(body));
      } else if (bytes != null) {
        outgoing.contentLength = bytes.length;
        outgoing.add(bytes);
      }
      final HttpClientResponse incoming = await outgoing.close().timeout(
        stepTimeout,
      );
      final BytesBuilder received = BytesBuilder(copy: false);
      await for (final List<int> chunk in incoming.timeout(stepTimeout)) {
        received.add(chunk);
        if (received.length > maximumResponseBytes) {
          throw const PterodactylProtocolException(
            'Panel response exceeded the permitted size.',
          );
        }
      }
      return PterodactylTransportResponse(
        statusCode: incoming.statusCode,
        body: utf8.decode(received.takeBytes(), allowMalformed: true),
      );
    } on PterodactylException {
      rethrow;
    } on TimeoutException catch (error) {
      throw PterodactylConnectionException(
        'The panel did not answer in ${_seconds(stepTimeout)}s '
        '(${request.uri.host}).',
        failure: PterodactylConnectionFailure.timeout,
        host: request.uri.host,
        cause: error,
      );
    } on TlsException catch (error) {
      if (pterodactylCertificateRejected(error)) {
        throw PterodactylConnectionException(
          'Certificate not trusted for ${request.uri.host}; use --ca <pem> '
          'with the certificate that signs it.',
          failure: PterodactylConnectionFailure.certificate,
          host: request.uri.host,
          cause: error,
        );
      }
      throw PterodactylConnectionException(
        'TLS handshake with ${request.uri.host} failed: '
        '${pterodactylTlsReason(error)}; is this the panel\'s HTTPS port?',
        failure: PterodactylConnectionFailure.tls,
        host: request.uri.host,
        cause: error,
      );
    } on SocketException catch (error) {
      throw _socketFailure(request.uri, error);
    } on IOException catch (error) {
      throw PterodactylConnectionException(
        'Cannot reach ${request.uri.host}.',
        host: request.uri.host,
        cause: error,
      );
    }
  }

  static int _seconds(Duration value) {
    final int seconds = (value.inMilliseconds / 1000).ceil();
    return seconds < 1 ? 1 : seconds;
  }

  static PterodactylConnectionException _socketFailure(
    Uri uri,
    SocketException error,
  ) {
    final String text = '${error.message} ${error.osError?.message ?? ''}'
        .toLowerCase();
    final int? code = error.osError?.errorCode;
    if (text.contains('host lookup') ||
        text.contains('nodename nor servname') ||
        text.contains('name or service not known')) {
      return PterodactylConnectionException(
        'Cannot resolve ${uri.host}.',
        failure: PterodactylConnectionFailure.dns,
        host: uri.host,
        cause: error,
      );
    }
    // ECONNREFUSED on macOS, Linux, and Windows respectively.
    if (code == 61 ||
        code == 111 ||
        code == 10061 ||
        text.contains('refused')) {
      return PterodactylConnectionException(
        'Cannot reach ${uri.host}:${uri.port} (connection refused).',
        failure: PterodactylConnectionFailure.refused,
        host: uri.host,
        cause: error,
      );
    }
    return PterodactylConnectionException(
      'Cannot reach ${uri.host}:${uri.port}.',
      host: uri.host,
      cause: error,
    );
  }

  @override
  void close() => _client.close(force: true);
}

/// A named file body for [PterodactylClient.uploadFiles].
final class PterodactylUploadFile {
  PterodactylUploadFile({required this.name, required this.bytes}) {
    requirePlainName(name);
  }

  final String name;
  final List<int> bytes;

  /// Rejects names that would break the multipart header or leave the
  /// target folder; callers check a whole batch before sending any of it.
  static void requirePlainName(String name) {
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        RegExp(r'[\x00-\x1f\x7f"/\\]').hasMatch(name)) {
      throw ArgumentError.value(name, 'name', 'is not a plain file name');
    }
  }
}

enum PterodactylClientServerScope {
  accessible,
  adminAll;

  Map<String, String> get query => switch (this) {
    accessible => const <String, String>{},
    adminAll => const <String, String>{'type': 'admin-all'},
  };
}

final class PterodactylClient {
  PterodactylClient({
    required Uri baseUri,
    String? clientKey,
    String? applicationKey,
    String? trustedCertificatePath,
    PterodactylTransport? transport,
    Duration timeout = const Duration(seconds: 15),
  }) : baseUri = _validateBaseUri(baseUri),
       _clientKey = _cleanKey(clientKey),
       _applicationKey = _cleanKey(applicationKey),
       _transport =
           transport ??
           DartIoPterodactylTransport(
             trustedCertificatePath: trustedCertificatePath,
             timeout: timeout,
           ),
       _ownsTransport = transport == null {
    if (_clientKey == null && _applicationKey == null) {
      throw const PterodactylConfigurationException(
        'At least one Pterodactyl API key is required.',
      );
    }
  }

  final Uri baseUri;
  final String? _clientKey;
  final String? _applicationKey;
  final PterodactylTransport _transport;
  final bool _ownsTransport;

  Future<PterodactylAccount> getAccount() => _getItem<PterodactylAccount>(
    'api/client/account',
    key: _requireClientKey(),
    parser: PterodactylAccount.fromJson,
  );

  Future<List<PterodactylAccountSshKey>> listAccountSshKeys() async =>
      (await _getPage<PterodactylAccountSshKey>(
        'api/client/account/ssh-keys',
        key: _requireClientKey(),
        query: const <String, String>{},
        parser: PterodactylAccountSshKey.fromJson,
        paginationOptional: true,
      )).items;

  Future<PterodactylAccountSshKey> createAccountSshKey({
    required String name,
    required String publicKey,
  }) {
    final String normalizedName = name.trim();
    if (normalizedName.isEmpty ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(normalizedName)) {
      throw ArgumentError('name must contain printable characters.');
    }
    final String normalizedPublicKey =
        PterodactylAccountSshKey.normalizePublicKey(publicKey);
    return _sendItem<PterodactylAccountSshKey>(
      'POST',
      'api/client/account/ssh-keys',
      key: _requireClientKey(),
      body: <String, Object?>{
        'name': normalizedName,
        'public_key': normalizedPublicKey,
      },
      parser: PterodactylAccountSshKey.fromJson,
    );
  }

  Future<PterodactylPage<PterodactylClientServer>> listClientServers({
    int page = 1,
    int perPage = 100,
    PterodactylClientServerScope scope =
        PterodactylClientServerScope.accessible,
  }) async {
    final Map<String, String> query = <String, String>{
      ..._pageQuery(page, perPage),
      ...scope.query,
    };
    return _getPage<PterodactylClientServer>(
      'api/client',
      key: _requireClientKey(),
      query: query,
      parser: PterodactylClientServer.fromJson,
    );
  }

  Future<List<PterodactylClientServer>> listAllClientServers({
    PterodactylClientServerScope scope =
        PterodactylClientServerScope.accessible,
  }) => _collectPages<PterodactylClientServer>(
    (int page) => listClientServers(page: page, scope: scope),
  );

  Future<PterodactylClientServer> getClientServer(String identifier) =>
      _getItem<PterodactylClientServer>(
        'api/client/servers/${_segment(identifier, 'identifier')}',
        key: _requireClientKey(),
        parser: PterodactylClientServer.fromJson,
      );

  Future<PterodactylClientServerAccess> getClientServerAccess(
    String identifier,
  ) async {
    final String path =
        'api/client/servers/${_segment(identifier, 'identifier')}';
    final PterodactylTransportResponse response = await _request(
      'GET',
      path,
      key: _requireClientKey(),
    );
    try {
      final JsonObject root = _decodeObject(response.body);
      final PterodactylClientServer server = PterodactylClientServer.fromJson(
        _resourceAttributes(root),
      );
      final JsonObject meta = _optionalJsonObject(root, 'meta');
      return PterodactylClientServerAccess(
        server: server,
        isOwner: _optionalBoolean(meta, 'is_server_owner') ?? server.isOwner,
        permissions: _optionalStringList(meta, 'user_permissions'),
      );
    } on FormatException {
      throw PterodactylProtocolException(
        'Unexpected response shape for GET /$path.',
      );
    }
  }

  Future<PterodactylResourceUsage> getServerResources(String identifier) =>
      _getItem<PterodactylResourceUsage>(
        'api/client/servers/${_segment(identifier, 'identifier')}/resources',
        key: _requireClientKey(),
        parser: PterodactylResourceUsage.fromJson,
      );

  Future<PterodactylWebsocketCredentials> getServerWebsocketCredentials(
    String identifier,
  ) async {
    final String path =
        'api/client/servers/${_segment(identifier, 'identifier')}/websocket';
    final PterodactylTransportResponse response = await _request(
      'GET',
      path,
      key: _requireClientKey(),
    );
    try {
      final Object? data = _decodeObject(response.body)['data'];
      if (data is! Map<Object?, Object?>) {
        throw const FormatException();
      }
      return PterodactylWebsocketCredentials.fromJson(_asJsonObject(data));
    } on FormatException {
      throw PterodactylProtocolException(
        'Unexpected response shape for GET /$path.',
      );
    }
  }

  Future<List<PterodactylAllocation>> listServerAllocations(
    String identifier,
  ) async => (await _getPage<PterodactylAllocation>(
    'api/client/servers/${_segment(identifier, 'identifier')}/network/allocations',
    key: _requireClientKey(),
    query: const <String, String>{},
    parser: PterodactylAllocation.fromClientJson,
    paginationOptional: true,
  )).items;

  Future<PterodactylPage<PterodactylActivity>> listServerActivity(
    String identifier, {
    int page = 1,
    int perPage = 25,
  }) => _getPage<PterodactylActivity>(
    'api/client/servers/${_segment(identifier, 'identifier')}/activity',
    key: _requireClientKey(),
    query: <String, String>{..._pageQuery(page, perPage), 'sort': '-timestamp'},
    parser: PterodactylActivity.fromJson,
  );

  Future<List<PterodactylActivity>> listAllServerActivity(String identifier) =>
      _collectPages<PterodactylActivity>(
        (int page) => listServerActivity(identifier, page: page, perPage: 100),
      );

  Future<PterodactylServerStartup> getServerStartup(String identifier) async {
    final String path =
        'api/client/servers/${_segment(identifier, 'identifier')}/startup';
    final PterodactylTransportResponse response = await _request(
      'GET',
      path,
      key: _requireClientKey(),
    );
    try {
      final JsonObject root = _decodeObject(response.body);
      final Object? rawData = root['data'];
      if (rawData is! List<Object?>) throw const FormatException();
      final List<JsonObject> variables = rawData
          .map<JsonObject>((Object? resource) {
            if (resource is! Map<Object?, Object?>) {
              throw const FormatException();
            }
            return _resourceAttributes(_asJsonObject(resource));
          })
          .toList(growable: false);
      return PterodactylServerStartup.fromJson(
        _requiredJsonObject(root, 'meta'),
        variables,
      );
    } on FormatException {
      throw PterodactylProtocolException(
        'Unexpected response shape for GET /$path.',
      );
    }
  }

  Future<PterodactylStartupVariable> updateServerStartupVariable(
    String identifier, {
    required String key,
    required String value,
  }) {
    if (key.trim().isEmpty) {
      throw ArgumentError.value(key, 'key', 'must not be empty');
    }
    return _sendItem<PterodactylStartupVariable>(
      'PUT',
      'api/client/servers/${_segment(identifier, 'identifier')}/startup/variable',
      key: _requireClientKey(),
      body: <String, Object?>{'key': key, 'value': value},
      parser: PterodactylStartupVariable.fromJson,
    );
  }

  Future<void> renameServer(
    String identifier, {
    required String name,
    String? description,
  }) {
    if (name.trim().isEmpty) {
      throw ArgumentError.value(name, 'name', 'must not be empty');
    }
    return _sendNoContent(
      'POST',
      'api/client/servers/${_segment(identifier, 'identifier')}/settings/rename',
      key: _requireClientKey(),
      body: <String, Object?>{'name': name, 'description': ?description},
    );
  }

  Future<void> reinstallServer(String identifier) => _sendNoContent(
    'POST',
    'api/client/servers/${_segment(identifier, 'identifier')}/settings/reinstall',
    key: _requireClientKey(),
    body: const <String, Object?>{},
  );

  Future<void> setServerDockerImage(String identifier, String dockerImage) {
    if (dockerImage.trim().isEmpty) {
      throw ArgumentError.value(
        dockerImage,
        'dockerImage',
        'must not be empty',
      );
    }
    return _sendNoContent(
      'PUT',
      'api/client/servers/${_segment(identifier, 'identifier')}/settings/docker-image',
      key: _requireClientKey(),
      body: <String, Object?>{'docker_image': dockerImage},
    );
  }

  Future<void> sendPowerSignal(
    String identifier,
    PterodactylPowerSignal signal,
  ) => _sendNoContent(
    'POST',
    'api/client/servers/${_segment(identifier, 'identifier')}/power',
    key: _requireClientKey(),
    body: <String, Object?>{'signal': signal.wireValue},
  );

  Future<void> sendConsoleCommand(String identifier, String command) {
    if (command.trim().isEmpty) {
      throw ArgumentError.value(command, 'command', 'must not be empty');
    }
    return _sendNoContent(
      'POST',
      'api/client/servers/${_segment(identifier, 'identifier')}/command',
      key: _requireClientKey(),
      body: <String, Object?>{'command': command},
    );
  }

  Future<List<PterodactylFileEntry>> listFiles(
    String identifier, {
    required String directory,
  }) async => (await _getPage<PterodactylFileEntry>(
    'api/client/servers/${_segment(identifier, 'identifier')}/files/list',
    key: _requireClientKey(),
    query: <String, String>{'directory': directory},
    parser: PterodactylFileEntry.fromJson,
    paginationOptional: true,
  )).items;

  Future<void> deleteFiles(
    String identifier, {
    required String root,
    required List<String> files,
  }) {
    if (files.isEmpty) {
      throw ArgumentError.value(files, 'files', 'must not be empty');
    }
    return _sendNoContent(
      'POST',
      'api/client/servers/${_segment(identifier, 'identifier')}/files/delete',
      key: _requireClientKey(),
      body: <String, Object?>{'root': root, 'files': files},
    );
  }

  /// A short-lived Wings URL that accepts one multipart upload.
  Future<Uri> getFileUploadUrl(String identifier) async {
    final String path =
        'api/client/servers/${_segment(identifier, 'identifier')}/files/upload';
    final PterodactylTransportResponse response = await _request(
      'GET',
      path,
      key: _requireClientKey(),
    );
    final Uri? url;
    try {
      final Object? raw = _resourceAttributes(
        _decodeObject(response.body),
      )['url'];
      url = raw is String ? Uri.tryParse(raw) : null;
    } on FormatException {
      throw PterodactylProtocolException(
        'Unexpected response shape for GET /$path.',
      );
    }
    if (url == null ||
        url.scheme != 'https' ||
        url.host.isEmpty ||
        url.userInfo.isNotEmpty) {
      throw const PterodactylProtocolException(
        'The panel returned an upload URL that is not HTTPS.',
      );
    }
    return url;
  }

  /// Posts [files] to a signed Wings URL. The URL's token is the only
  /// credential, so the panel API key is never sent to the node.
  Future<void> uploadFiles(
    Uri signedUrl, {
    required String directory,
    required List<PterodactylUploadFile> files,
  }) async {
    if (files.isEmpty) {
      throw ArgumentError.value(files, 'files', 'must not be empty');
    }
    final String boundary =
        'multiplexor-${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';
    final BytesBuilder body = BytesBuilder(copy: false);
    int payloadBytes = 0;
    for (final PterodactylUploadFile file in files) {
      // RFC 7578 sends the file name as raw UTF-8; Wings decodes it as such.
      body.add(
        utf8.encode(
          '--$boundary\r\n'
          'Content-Disposition: form-data; name="files"; '
          'filename="${file.name}"\r\n'
          'Content-Type: application/java-archive\r\n\r\n',
        ),
      );
      body.add(file.bytes);
      body.add(ascii.encode('\r\n'));
      payloadBytes += file.bytes.length;
    }
    body.add(ascii.encode('--$boundary--\r\n'));
    final Uri uri = signedUrl.replace(
      queryParameters: <String, String>{
        ...signedUrl.queryParameters,
        'directory': directory,
      },
    );
    final PterodactylTransportResponse response = await _transport.send(
      PterodactylTransportRequest(
        method: 'POST',
        uri: uri,
        headers: <String, String>{
          HttpHeaders.contentTypeHeader:
              'multipart/form-data; boundary=$boundary',
        },
        bytes: body.takeBytes(),
        // One minute plus a second per 256 KiB tolerates slow uplinks.
        timeout: Duration(seconds: 60 + payloadBytes ~/ (256 * 1024)),
      ),
    );
    _requireSuccess(response, 'POST', uri);
  }

  Future<PterodactylPage<PterodactylApplicationServer>> listApplicationServers({
    int page = 1,
    int perPage = 100,
  }) => _getPage<PterodactylApplicationServer>(
    'api/application/servers',
    key: _requireApplicationKey(),
    query: _pageQuery(page, perPage),
    parser: PterodactylApplicationServer.fromJson,
  );

  Future<List<PterodactylApplicationServer>> listAllApplicationServers() =>
      _collectPages<PterodactylApplicationServer>(
        (int page) => listApplicationServers(page: page),
      );

  Future<PterodactylApplicationServer> getApplicationServer(int id) =>
      _getItem<PterodactylApplicationServer>(
        'api/application/servers/${_positiveId(id)}',
        key: _requireApplicationKey(),
        parser: PterodactylApplicationServer.fromJson,
      );

  Future<PterodactylApplicationServer> createApplicationServer(
    PterodactylCreateServerRequest request,
  ) => _sendItem<PterodactylApplicationServer>(
    'POST',
    'api/application/servers',
    key: _requireApplicationKey(),
    body: request.toJson(),
    parser: PterodactylApplicationServer.fromJson,
  );

  Future<PterodactylApplicationServer> updateApplicationServerDetails(
    int id,
    PterodactylUpdateServerDetailsRequest request,
  ) => _sendItem<PterodactylApplicationServer>(
    'PATCH',
    'api/application/servers/${_positiveId(id)}/details',
    key: _requireApplicationKey(),
    body: request.toJson(),
    parser: PterodactylApplicationServer.fromJson,
  );

  Future<PterodactylApplicationServer> updateApplicationServerBuild(
    int id,
    PterodactylUpdateServerBuildRequest request,
  ) => _sendItem<PterodactylApplicationServer>(
    'PATCH',
    'api/application/servers/${_positiveId(id)}/build',
    key: _requireApplicationKey(),
    body: request.toJson(),
    parser: PterodactylApplicationServer.fromJson,
  );

  Future<PterodactylApplicationServer> updateApplicationServerStartup(
    int id,
    PterodactylUpdateServerStartupRequest request,
  ) => _sendItem<PterodactylApplicationServer>(
    'PATCH',
    'api/application/servers/${_positiveId(id)}/startup',
    key: _requireApplicationKey(),
    body: request.toJson(),
    parser: PterodactylApplicationServer.fromJson,
  );

  Future<void> reinstallApplicationServer(int id) => _sendNoContent(
    'POST',
    'api/application/servers/${_positiveId(id)}/reinstall',
    key: _requireApplicationKey(),
    body: const <String, Object?>{},
  );

  Future<void> deleteApplicationServer(int id, {bool force = false}) =>
      _sendNoContent(
        'DELETE',
        'api/application/servers/${_positiveId(id)}${force ? '/force' : ''}',
        key: _requireApplicationKey(),
      );

  Future<PterodactylPage<PterodactylNode>> listApplicationNodes({
    int page = 1,
    int perPage = 100,
  }) => _getPage<PterodactylNode>(
    'api/application/nodes',
    key: _requireApplicationKey(),
    query: _pageQuery(page, perPage),
    parser: PterodactylNode.fromJson,
  );

  Future<List<PterodactylNode>> listAllApplicationNodes() =>
      _collectPages<PterodactylNode>(
        (int page) => listApplicationNodes(page: page),
      );

  Future<PterodactylPage<PterodactylAllocation>> listNodeAllocations(
    int nodeId, {
    int page = 1,
    int perPage = 100,
  }) => _getPage<PterodactylAllocation>(
    'api/application/nodes/${_positiveId(nodeId)}/allocations',
    key: _requireApplicationKey(),
    query: _pageQuery(page, perPage),
    parser: PterodactylAllocation.fromApplicationJson,
  );

  Future<List<PterodactylAllocation>> listAllNodeAllocations(int nodeId) =>
      _collectPages<PterodactylAllocation>(
        (int page) => listNodeAllocations(nodeId, page: page),
      );

  Future<PterodactylPage<PterodactylUser>> listApplicationUsers({
    int page = 1,
    int perPage = 100,
  }) => _getPage<PterodactylUser>(
    'api/application/users',
    key: _requireApplicationKey(),
    query: _pageQuery(page, perPage),
    parser: PterodactylUser.fromJson,
  );

  Future<List<PterodactylUser>> listAllApplicationUsers() =>
      _collectPages<PterodactylUser>(
        (int page) => listApplicationUsers(page: page),
      );

  Future<PterodactylPage<PterodactylNest>> listApplicationNests({
    int page = 1,
    int perPage = 100,
  }) => _getPage<PterodactylNest>(
    'api/application/nests',
    key: _requireApplicationKey(),
    query: _pageQuery(page, perPage),
    parser: PterodactylNest.fromJson,
  );

  Future<List<PterodactylNest>> listAllApplicationNests() =>
      _collectPages<PterodactylNest>(
        (int page) => listApplicationNests(page: page),
      );

  Future<PterodactylPage<PterodactylEgg>> listNestEggs(
    int nestId, {
    int page = 1,
    int perPage = 100,
  }) => _getPage<PterodactylEgg>(
    'api/application/nests/${_positiveId(nestId)}/eggs',
    key: _requireApplicationKey(),
    query: <String, String>{
      ..._pageQuery(page, perPage),
      'include': 'variables',
    },
    parser: PterodactylEgg.fromJson,
    paginationOptional: true,
  );

  Future<List<PterodactylEgg>> listAllNestEggs(int nestId) =>
      _collectPages<PterodactylEgg>(
        (int page) => listNestEggs(nestId, page: page),
      );

  void close() {
    if (_ownsTransport) _transport.close();
  }

  Future<PterodactylPage<T>> _getPage<T>(
    String path, {
    required String key,
    required Map<String, String> query,
    required T Function(JsonObject) parser,
    bool paginationOptional = false,
  }) async {
    final PterodactylTransportResponse response = await _request(
      'GET',
      path,
      key: key,
      query: query,
    );
    return _parsePage<T>(response.body, parser, paginationOptional);
  }

  Future<T> _getItem<T>(
    String path, {
    required String key,
    required T Function(JsonObject) parser,
  }) => _sendItem<T>('GET', path, key: key, parser: parser);

  Future<T> _sendItem<T>(
    String method,
    String path, {
    required String key,
    required T Function(JsonObject) parser,
    JsonObject? body,
  }) async {
    final PterodactylTransportResponse response = await _request(
      method,
      path,
      key: key,
      body: body,
    );
    try {
      return parser(_resourceAttributes(_decodeObject(response.body)));
    } on FormatException {
      throw PterodactylProtocolException(
        'Unexpected response shape for $method /$path.',
      );
    }
  }

  Future<void> _sendNoContent(
    String method,
    String path, {
    required String key,
    JsonObject? body,
  }) async {
    await _request(method, path, key: key, body: body);
  }

  Future<PterodactylTransportResponse> _request(
    String method,
    String path, {
    required String key,
    Map<String, String> query = const <String, String>{},
    JsonObject? body,
  }) async {
    final Uri uri = baseUri
        .resolve(path)
        .replace(queryParameters: query.isEmpty ? null : query);
    final PterodactylTransportResponse response = await _transport.send(
      PterodactylTransportRequest(
        method: method,
        uri: uri,
        headers: <String, String>{
          HttpHeaders.authorizationHeader: 'Bearer $key',
          HttpHeaders.acceptHeader: 'application/json',
          if (body != null) HttpHeaders.contentTypeHeader: 'application/json',
        },
        body: body == null ? null : jsonEncode(body),
      ),
    );
    _requireSuccess(response, method, uri);
    return response;
  }

  static void _requireSuccess(
    PterodactylTransportResponse response,
    String method,
    Uri uri,
  ) {
    final int status = response.statusCode;
    if (status >= 200 && status < 300) return;
    // 4xx details explain the refusal (IP allow-lists, missing permissions);
    // 5xx details can carry stack or configuration text and are dropped.
    final String? detail = status >= 400 && status < 500
        ? _safeErrorDetail(response.body)
        : null;
    throw PterodactylApiException(
      statusCode: status,
      method: method,
      // Signed node URLs carry their token in the query string.
      uri: Uri(
        scheme: uri.scheme,
        host: uri.host,
        port: uri.port,
        path: uri.path,
      ),
      message: pterodactylApiErrorMessage(status, detail),
      errorCode: _safeErrorCode(response.body),
      detail: detail,
    );
  }

  PterodactylPage<T> _parsePage<T>(
    String body,
    T Function(JsonObject) parser,
    bool paginationOptional,
  ) {
    try {
      final JsonObject root = _decodeObject(body);
      final Object? data = root['data'];
      if (data is! List<Object?>) throw const FormatException();
      final List<T> items = data
          .map<T>((Object? value) {
            if (value is! Map<Object?, Object?>) throw const FormatException();
            return parser(_resourceAttributes(_asJsonObject(value)));
          })
          .toList(growable: false);
      final Object? pagination = _objectAt(root, 'meta', 'pagination');
      if (pagination == null && paginationOptional) {
        return PterodactylPage<T>(
          items: items,
          pagination: PterodactylPagination(
            total: items.length,
            count: items.length,
            perPage: items.length,
            currentPage: 1,
            totalPages: 1,
          ),
        );
      }
      if (pagination is! Map<Object?, Object?>) throw const FormatException();
      final JsonObject page = _asJsonObject(pagination);
      return PterodactylPage<T>(
        items: items,
        pagination: PterodactylPagination(
          total: _number(page, 'total'),
          count: _number(page, 'count'),
          perPage: _number(page, 'per_page'),
          currentPage: _number(page, 'current_page'),
          totalPages: _number(page, 'total_pages'),
        ),
      );
    } on FormatException {
      throw const PterodactylProtocolException(
        'Unexpected collection response shape from the panel.',
      );
    }
  }

  Future<List<T>> _collectPages<T>(
    Future<PterodactylPage<T>> Function(int page) loader,
  ) async {
    final List<T> result = <T>[];
    int pageNumber = 1;
    while (true) {
      final PterodactylPage<T> page = await loader(pageNumber);
      if (page.pagination.currentPage != pageNumber) {
        throw const PterodactylProtocolException(
          'Panel pagination did not advance as requested.',
        );
      }
      result.addAll(page.items);
      if (!page.pagination.hasNextPage) return List<T>.unmodifiable(result);
      pageNumber++;
    }
  }

  String _requireClientKey() =>
      _clientKey ??
      (throw const PterodactylConfigurationException(
        'A Client API key is required for this operation.',
      ));

  String _requireApplicationKey() =>
      _applicationKey ??
      (throw const PterodactylConfigurationException(
        'An Application API key is required for this operation.',
      ));

  static Uri _validateBaseUri(Uri uri) {
    if (uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const PterodactylConfigurationException(
        'Panel URL must be an HTTPS origin without credentials, query, or fragment.',
      );
    }
    final String path = uri.path.endsWith('/') ? uri.path : '${uri.path}/';
    return uri.replace(path: path, query: null, fragment: null);
  }

  static String? _cleanKey(String? value) {
    final String? key = value?.trim();
    return key == null || key.isEmpty ? null : key;
  }
}

Map<String, String> _pageQuery(int page, int perPage) {
  if (page < 1) throw RangeError.range(page, 1, null, 'page');
  if (perPage < 1 || perPage > 100) {
    throw RangeError.range(perPage, 1, 100, 'perPage');
  }
  return <String, String>{'page': '$page', 'per_page': '$perPage'};
}

int _positiveId(int id) {
  if (id < 1) throw RangeError.range(id, 1, null, 'id');
  return id;
}

String _segment(String value, String name) {
  final String cleaned = value.trim();
  if (cleaned.isEmpty) {
    throw ArgumentError.value(value, name, 'must not be empty');
  }
  return Uri.encodeComponent(cleaned);
}

JsonObject _decodeObject(String body) {
  final Object? decoded;
  try {
    decoded = jsonDecode(body);
  } on FormatException {
    throw const FormatException();
  }
  if (decoded is! Map<Object?, Object?>) {
    throw const FormatException();
  }
  return _asJsonObject(decoded);
}

JsonObject _asJsonObject(Map<Object?, Object?> value) =>
    value.map<String, Object?>(
      (Object? key, Object? item) =>
          MapEntry<String, Object?>(key is String ? key : key.toString(), item),
    );

JsonObject _requiredJsonObject(JsonObject root, String key) {
  final Object? value = root[key];
  if (value is! Map<Object?, Object?>) throw const FormatException();
  return _asJsonObject(value);
}

JsonObject _optionalJsonObject(JsonObject root, String key) {
  final Object? value = root[key];
  if (value == null) return <String, Object?>{};
  if (value is! Map<Object?, Object?>) throw const FormatException();
  return _asJsonObject(value);
}

bool? _optionalBoolean(JsonObject root, String key) {
  final Object? value = root[key];
  if (value == null) return null;
  if (value is! bool) throw const FormatException();
  return value;
}

List<String> _optionalStringList(JsonObject root, String key) {
  final Object? value = root[key];
  if (value == null) return const <String>[];
  if (value is! List<Object?> || value.any((Object? item) => item is! String)) {
    throw const FormatException();
  }
  return value.cast<String>().toList(growable: false);
}

JsonObject _resourceAttributes(JsonObject resource) {
  final Object? attributes = resource['attributes'];
  if (attributes is! Map<Object?, Object?>) throw const FormatException();
  final JsonObject result = _asJsonObject(attributes);
  final Object? relationships = resource['relationships'];
  if (relationships != null) result['relationships'] = relationships;
  return result;
}

Object? _objectAt(JsonObject root, String first, String second) {
  final Object? value = root[first];
  return value is Map<Object?, Object?> ? value[second] : null;
}

int _number(JsonObject json, String key) {
  final Object? value = json[key];
  if (value is! num) throw const FormatException();
  return value.toInt();
}

String? _safeErrorDetail(String body) {
  try {
    final JsonObject root = _decodeObject(body);
    Object? detail = root['error'];
    final Object? errors = root['errors'];
    if (errors is List<Object?> && errors.isNotEmpty) {
      final Object? first = errors.first;
      if (first is Map<Object?, Object?>) detail = first['detail'];
    }
    if (detail is! String) return null;
    String text = PterodactylConsoleSanitizer.text(
      detail,
    ).replaceAll(RegExp(r'\s+'), ' ').trim();
    while (text.endsWith('.')) {
      text = text.substring(0, text.length - 1);
    }
    if (text.isEmpty) return null;
    return text.length <= 200 ? '$text.' : '${text.substring(0, 199)}…';
  } on FormatException {
    return null;
  }
}

String? _safeErrorCode(String body) {
  try {
    final JsonObject root = _decodeObject(body);
    final Object? errors = root['errors'];
    if (errors is! List<Object?> || errors.isEmpty) return null;
    final Object? first = errors.first;
    if (first is! Map<Object?, Object?>) return null;
    final Object? code = first['code'];
    if (code is! String || code.length > 80) return null;
    return RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(code) ? code : null;
  } on FormatException {
    return null;
  }
}
