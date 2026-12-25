import 'dart:convert';

import 'monitor/monitor_network_tree.dart';

class WizardNetwork {
  const WizardNetwork({
    required this.name,
    required this.proxy,
    required this.bind,
    required this.port,
    required this.onlineMode,
    required this.defaultServer,
    required this.fallbackServers,
    required this.members,
  });

  factory WizardNetwork.fromJson(Object? value) {
    if (value case {
      'name': final String name,
      'proxy': final String proxy,
      'bind': final String bind,
      'port': final int port,
      'onlineMode': final bool onlineMode,
      'defaultServer': final String defaultServer,
      'fallbackServers': final List<Object?> fallbacks,
      'members': final List<Object?> members,
    }) {
      return WizardNetwork(
        name: name,
        proxy: proxy,
        bind: bind,
        port: port,
        onlineMode: onlineMode,
        defaultServer: defaultServer,
        fallbackServers: <String>[
          for (final Object? fallback in fallbacks)
            if (fallback is String)
              fallback
            else
              throw const FormatException('Invalid network fallback.'),
        ],
        members: <WizardNetworkMember>[
          for (final Object? member in members)
            WizardNetworkMember.fromJson(member),
        ],
      );
    }
    throw const FormatException('Invalid network response.');
  }

  final String name;
  final String proxy;
  final String bind;
  final int port;
  final bool onlineMode;
  final String defaultServer;
  final List<String> fallbackServers;
  final List<WizardNetworkMember> members;

  String get address => '${bind == '0.0.0.0' ? 'LAN address' : bind}:$port';

  MonitorNetworkGroup get monitorGroup => MonitorNetworkGroup(
    name: name,
    proxy: proxy,
    port: port,
    members: <MonitorNetworkMember>[
      for (final WizardNetworkMember member in members)
        MonitorNetworkMember(
          instance: member.instance,
          alias: member.alias,
          port: member.port,
        ),
    ],
  );

  static List<WizardNetwork> parseList(String source) {
    final Object? decoded = jsonDecode(source);
    if (decoded is! List<Object?>) {
      throw const FormatException('Invalid network list.');
    }
    return decoded.map(WizardNetwork.fromJson).toList(growable: false);
  }
}

class WizardNetworkMember {
  const WizardNetworkMember({
    required this.instance,
    required this.alias,
    required this.port,
  });

  factory WizardNetworkMember.fromJson(Object? value) {
    if (value case {
      'instance': final String instance,
      'alias': final String alias,
      'port': final int port,
    }) {
      return WizardNetworkMember(instance: instance, alias: alias, port: port);
    }
    throw const FormatException('Invalid network member.');
  }

  final String instance;
  final String alias;
  final int port;
}
