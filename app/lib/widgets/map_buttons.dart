import 'package:auto_route/auto_route.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';

import '../l10n/app_localizations.dart';
import '../providers/location.dart';
import '../providers/settings.dart';
import '../router/app_router.dart';

/// The round buttons top right on the map: layers, my location, north up and
/// the settings.
class MapButtons extends ConsumerWidget {
  const MapButtons({
    super.key,
    required this.onMyLocation,
    required this.onNorthUp,
  });

  /// Asks for permission if needed and flies there; the map is the screen's.
  final VoidCallback onMyLocation;
  final VoidCallback onNorthUp;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final locationStatus = ref.watch(locationProvider.select((t) => t.status));
    return SafeArea(
      child: Align(
        alignment: Alignment.topRight,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: PointerInterceptor(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                LayersMenu(onMyLocation: onMyLocation),
                IconButton(
                  tooltip: l.myLocation,
                  icon: _RoundIcon(switch (locationStatus) {
                    LocationStatus.enabled => Icons.my_location,
                    LocationStatus.off ||
                    LocationStatus.searching => Icons.location_searching,
                    LocationStatus.notFound => Icons.gps_not_fixed,
                    _ => Icons.location_disabled,
                  }),
                  onPressed: onMyLocation,
                ),
                IconButton(
                  tooltip: l.northUp,
                  icon: const _RoundIcon(Icons.explore_outlined),
                  onPressed: onNorthUp,
                ),
                IconButton(
                  tooltip: l.settings,
                  icon: const _RoundIcon(Icons.settings_outlined),
                  onPressed: () => context.router.push(SettingsRoute()),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The layers button and its menu. Not only the style: traffic, cameras and
/// your location too.
class LayersMenu extends ConsumerWidget {
  const LayersMenu({super.key, required this.onMyLocation});

  /// Turning your location on goes the same way as the button below.
  final VoidCallback onMyLocation;

  /// The choices that turn the traffic layer, the speed cameras and your
  /// location on or off.
  static const _traffic = 'traffic';
  static const _cameras = 'cameras';
  static const _location = 'location';

  /// Choices for day or night with the "Map" style: `theme:` + [MapTheme].
  static const _theme = 'theme:';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final settings = ref.watch(settingsProvider);
    final locationStatus = ref.watch(locationProvider.select((t) => t.status));
    final locationEnabled =
        locationStatus == LocationStatus.enabled ||
        locationStatus == LocationStatus.searching ||
        locationStatus == LocationStatus.notFound;
    return PopupMenuButton<String>(
      tooltip: l.layers,
      icon: const _RoundIcon(Icons.layers_outlined),
      initialValue: settings.style,
      onSelected: (choice) {
        if (choice == _location) {
          locationEnabled
              ? ref.read(locationProvider.notifier).turnOff()
              : onMyLocation();
          return;
        }
        ref
            .read(settingsProvider.notifier)
            .modify(
              choice == _traffic
                  ? settings.copyWith(trafficOnMap: !settings.trafficOnMap)
                  : choice == _cameras
                  ? settings.copyWith(speedCameras: !settings.speedCameras)
                  : choice.startsWith(_theme)
                  ? settings.copyWith(
                      theme: MapTheme.values.byName(
                        choice.substring(_theme.length),
                      ),
                    )
                  : settings.copyWith(style: choice),
            );
      },
      itemBuilder: (_) => [
        for (final style in MapStyle.values)
          PopupMenuItem(
            value: style.id,
            child: PointerInterceptor(child: Text(style.label(l))),
          ),
        if (settings.style == MapStyle.map.id) ...[
          const PopupMenuDivider(),
          for (final theme in MapTheme.values)
            CheckedPopupMenuItem(
              value: '$_theme${theme.name}',
              checked: settings.theme == theme,
              child: PointerInterceptor(child: Text(theme.label(l))),
            ),
        ],
        const PopupMenuDivider(),
        CheckedPopupMenuItem(
          value: _traffic,
          checked: settings.trafficOnMap,
          child: PointerInterceptor(child: Text(l.trafficOnMap)),
        ),
        CheckedPopupMenuItem(
          value: _cameras,
          checked: settings.speedCameras,
          child: PointerInterceptor(child: Text(l.speedCameras)),
        ),
        CheckedPopupMenuItem(
          value: _location,
          checked: locationEnabled,
          child: PointerInterceptor(child: Text(l.myLocation)),
        ),
      ],
    );
  }
}

class _RoundIcon extends StatelessWidget {
  const _RoundIcon(this.icon);

  final IconData icon;

  @override
  Widget build(BuildContext context) => CircleAvatar(
    backgroundColor: Theme.of(context).colorScheme.surface,
    foregroundColor: Theme.of(context).colorScheme.onSurface,
    child: Icon(icon),
  );
}
