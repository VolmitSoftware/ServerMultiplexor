import 'dart:io';

/// Whether [input] can name a local server on this machine.
bool isValidInstanceName(String input) {
  final String value = input.trim();
  if (!RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(value)) {
    return false;
  }
  if (value.endsWith('.') || value.endsWith(' ')) {
    return false;
  }
  if (!Platform.isWindows) {
    return true;
  }
  final String stem = value.split('.').first.toUpperCase();
  return stem != 'CON' &&
      stem != 'PRN' &&
      stem != 'AUX' &&
      stem != 'NUL' &&
      !RegExp(r'^COM[1-9]$').hasMatch(stem) &&
      !RegExp(r'^LPT[1-9]$').hasMatch(stem);
}

bool looksLikeMinecraftVersion(String input) =>
    RegExp(r'^\d+\.\d+(\.\d+)?$').hasMatch(input.trim());
