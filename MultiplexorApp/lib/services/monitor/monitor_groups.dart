import '../../models/consumer_profile.dart';
import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/theme.dart';

String monitorConsumerLabel(ConsumerProfile consumer) => switch (consumer) {
  ConsumerProfile.plugin => 'Plugins',
  ConsumerProfile.fabric => 'Fabric',
  ConsumerProfile.forge => 'Forge',
  ConsumerProfile.neoforge => 'NeoForge',
};

String monitorConsumerTag(ConsumerProfile consumer, MonitorTheme theme) =>
    theme.paint(
      '[${consumer.shortName.toUpperCase()}]',
      monitorConsumerTone(consumer, theme),
    );

String monitorConsumerTone(ConsumerProfile consumer, MonitorTheme theme) =>
    switch (consumer) {
      ConsumerProfile.plugin => theme.accent,
      ConsumerProfile.forge => theme.warn,
      ConsumerProfile.fabric => theme.ok,
      ConsumerProfile.neoforge =>
        theme.depth == ColorDepth.truecolor
            ? Ansi.fgRgb(203, 172, 255)
            : theme.depth == ColorDepth.ansi256
            ? Ansi.fg256(183)
            : theme.danger,
    };
