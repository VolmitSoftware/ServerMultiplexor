import '../utils/terminal/popup_menu.dart';
import '../utils/terminal/space.dart';

const String _scenePrefix = 'space:scene:';
const String _animatedId = 'space:animated';
const String _transparentId = 'space:transparent';

/// The background settings every dashboard offers.
List<PopupItem> spaceMenuItems(SpaceBackground space) => <PopupItem>[
  for (final SpaceScene scene in SpaceScene.values)
    PopupItem(
      id: '$_scenePrefix${scene.name}',
      label: scene.label,
      checked: scene == space.scene,
    ),
  const PopupItem.separator(),
  PopupItem(
    id: _animatedId,
    label: 'Animated',
    checked: space.animated,
    enabled: space.scene != SpaceScene.off,
  ),
  PopupItem(
    id: _transparentId,
    label: 'Transparent',
    checked: space.transparent,
  ),
];

/// Applies row [id] of [spaceMenuItems]. Returns false for any other id.
bool pressSpaceMenu(SpaceBackground space, String id) {
  switch (id) {
    case _animatedId:
      space.animated = !space.animated;
    case _transparentId:
      space.transparent = !space.transparent;
    default:
      if (!id.startsWith(_scenePrefix)) return false;
      space.scene = SpaceScene.values.byName(id.substring(_scenePrefix.length));
  }
  return true;
}
