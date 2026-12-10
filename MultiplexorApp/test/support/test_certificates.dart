import 'dart:io';

/// A throwaway CA and a leaf for 127.0.0.1. Generated per run because
/// macOS rejects long-lived server certificates and fixtures would expire.
final class TestCertificates {
  TestCertificates._(this._directory);

  final Directory _directory;

  String get authorityCertificate => '${_directory.path}/ca_cert.pem';
  String get leafCertificate => '${_directory.path}/leaf_cert.pem';
  String get leafKey => '${_directory.path}/leaf_key.pem';

  static Future<TestCertificates> create() async {
    final Directory directory = Directory.systemTemp.createTempSync(
      'multiplexor-tls-test-',
    );
    final String path = directory.path;
    // An inherited openssl.cnf can add CA extensions a second time, which
    // makes the root invalid under Apple's SSL policy.
    final String config = '$path/openssl.cnf';
    File(config).writeAsStringSync(
      '[req]\n'
      'distinguished_name=dn\n'
      '[dn]\n'
      '[ca_ext]\n'
      'subjectKeyIdentifier=hash\n'
      'basicConstraints=critical,CA:TRUE\n'
      'keyUsage=critical,keyCertSign,cRLSign\n'
      '[leaf_ext]\n'
      'subjectAltName=DNS:localhost,IP:127.0.0.1\n'
      'authorityKeyIdentifier=keyid:always\n'
      'extendedKeyUsage=serverAuth\n'
      'basicConstraints=CA:FALSE\n'
      'keyUsage=critical,digitalSignature,keyEncipherment\n',
    );
    final List<List<String>> steps = <List<String>>[
      <String>[
        'req', '-x509', '-newkey', 'rsa:2048', '-nodes', //
        '-keyout', '$path/ca_key.pem', '-out', '$path/ca_cert.pem',
        '-sha256', '-days', '2', '-subj', '/CN=Multiplexor Test CA',
        '-config', config, '-extensions', 'ca_ext',
      ],
      <String>[
        'req', '-newkey', 'rsa:2048', '-nodes', //
        '-keyout', '$path/leaf_key.pem', '-out', '$path/leaf.csr',
        '-subj', '/CN=localhost', '-config', config,
      ],
      <String>[
        'x509', '-req', '-in', '$path/leaf.csr', //
        '-CA', '$path/ca_cert.pem', '-CAkey', '$path/ca_key.pem',
        '-CAcreateserial', '-out', '$path/leaf_cert.pem', '-days', '2',
        '-sha256', '-extfile', config, '-extensions', 'leaf_ext',
      ],
    ];
    for (final List<String> step in steps) {
      final ProcessResult result = await Process.run('openssl', step);
      if (result.exitCode != 0) {
        throw StateError('openssl ${step.first} failed: ${result.stderr}');
      }
    }
    return TestCertificates._(directory);
  }

  void delete() => _directory.deleteSync(recursive: true);
}
