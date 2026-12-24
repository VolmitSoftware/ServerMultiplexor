/// Server software by the name it is stored under.
const Map<String, String> _names = <String, String>{
  'paper': 'Paper',
  'purpur': 'Purpur',
  'folia': 'Folia',
  'canvas': 'Canvas',
  'leaf': 'Leaf',
  'spigot': 'Spigot',
  'craftbukkit': 'CraftBukkit',
  'forge': 'Forge',
  'mohist': 'Mohist',
  'fabric': 'Fabric',
  'neoforge': 'NeoForge',
  'velocity': 'Velocity',
};

String serverTypeLabel(String type, {String? unknown}) =>
    _names[type] ?? unknown ?? type;
