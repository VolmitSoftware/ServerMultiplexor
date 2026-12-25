import '../../models/consumer_profile.dart';
import '../../utils/input_rules.dart';
import 'machine.dart';

/// Names one server on any machine: `plugin/lobby` on this computer and
/// `pc:plugin/lobby` on the machine with the ID `pc`.
final class ServerId {
  const ServerId(this.profile, this.name, {this.machine});

  static ServerId? tryParse(String value) {
    final int colon = value.indexOf(':');
    final int slash = value.indexOf('/', colon + 1);
    if (slash < 0) return null;
    final String? machine = colon < 0 ? null : value.substring(0, colon);
    final ConsumerProfile? profile = ConsumerProfile.values
        .where(
          (ConsumerProfile profile) =>
              profile.shortName == value.substring(colon + 1, slash),
        )
        .firstOrNull;
    final String name = value.substring(slash + 1);
    if (profile == null ||
        !_isFolderName(name) ||
        machine != null &&
            !(Machine.isValidId(machine) && isValidInstanceName(name))) {
      return null;
    }
    return ServerId(profile, name, machine: machine);
  }

  /// A folder made by hand may have a name Multiplexor would not give it.
  static bool _isFolderName(String name) =>
      name.trim().isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !RegExp(r'[\x00-\x1f\x7f/\\]').hasMatch(name);

  /// Null for a server on this computer.
  final String? machine;
  final ConsumerProfile profile;
  final String name;

  @override
  bool operator ==(Object other) =>
      other is ServerId &&
      other.machine == machine &&
      other.profile == profile &&
      other.name == name;

  @override
  int get hashCode => Object.hash(machine, profile, name);

  @override
  String toString() =>
      '${machine == null ? '' : '$machine:'}${profile.shortName}/$name';
}
