import 'dart:math';

import 'package:auto_route/auto_route.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';

import '../l10n/app_localizations.dart';
import '../models/place.dart';
import '../models/profile.dart';
import '../navigation/navigation_provider.dart';
import '../providers/location_sharing.dart';
import '../providers/planner.dart';
import '../providers/settings.dart';
import '../router/app_router.dart';
import '../screens/settings/category.dart';
import 'along_route_search.dart';
import 'map_widget.dart';
import 'navigation_bar.dart';
import 'step_list.dart';

/// What lies over the map during navigation: the instruction on top, arrival
/// and stop below; the map in between stays clear. Each block its own
/// interceptor: one over the whole screen would make the map unusable on the
/// web.
class NavigationOverlay extends ConsumerStatefulWidget {
  const NavigationOverlay(
    this.nav, {
    super.key,
    required this.wide,
    required this.following,
    required this.onFollowing,
    required this.onStopped,
    required this.fit,
  });

  final NavigationState nav;

  /// A wide screen: the blocks keep to the left.
  final bool wide;

  /// Does the camera follow along? If not, there is "Resume".
  final bool following;

  /// "Resume" (true), or the overview of the route (false).
  final ValueChanged<bool> onFollowing;

  /// Navigation was stopped from here.
  final VoidCallback onStopped;

  /// The map's [FitMap] at the moment it is asked for, or null as long as
  /// the map isn't there.
  final FitMap? Function() fit;

  @override
  ConsumerState<NavigationOverlay> createState() => _NavigationOverlayState();
}

class _NavigationOverlayState extends ConsumerState<NavigationOverlay> {
  @override
  Widget build(BuildContext context) {
    final nav = widget.nav;
    final l = AppLocalizations.of(context);
    final actions = ref.read(navigationProvider.notifier);
    final size = MediaQuery.sizeOf(context);
    Widget block(Widget child) => ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 460),
      child: PointerInterceptor(child: child),
    );
    final header = block(
      NavigationHeader(
        nav,
        onTap: nav.status == null || nav.arrived ? null : () => _showSteps(nav),
      ),
    );
    // Speed (car), with the camera or section sign above it.
    final speed =
        ref.watch(settingsProvider).profile == Profile.car && !nav.arrived
        ? PointerInterceptor(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (nav.camera != null || nav.section != null) ...[
                  CameraSign(camera: nav.camera, section: nav.section),
                  const SizedBox(height: 6),
                ],
                SpeedLimitSign(
                  limit: nav.limit,
                  source: nav.limitSource,
                  speed: nav.fix?.speed,
                ),
              ],
            ),
          )
        : null;
    // "Resume" when you're looking around yourself.
    final resume = !widget.following && !nav.arrived
        ? PointerInterceptor(
            child: FloatingActionButton.extended(
              onPressed: () => widget.onFollowing(true),
              icon: const Icon(Icons.navigation),
              label: Text(l.resume),
            ),
          )
        : null;
    final suggestion = switch (nav.suggestion) {
      final suggestion? => block(
        SuggestionCard(
          suggestion,
          onAccept: actions.acceptSuggestion,
          onIgnore: actions.ignoreSuggestion,
        ),
      ),
      null => null,
    };
    final sharingFails = _isSharing() ?? false;
    final footer = block(
      NavigationFooter(
        nav,
        onStop: () {
          // After arrival the route is done: back to an empty screen.
          // Stopping earlier keeps the route so you can resume it.
          if (nav.arrived) {
            ref.read(plannerProvider.notifier).clear();
          }
          actions.stop();
          widget.onStopped();
        },
        onMute: actions.mute,
        onMore: _menu,
        attention: sharingFails,
      ),
    );
    // A phone on its side: header, signs and footer don't fit above each
    // other in some 330 pixels. Instructions and footer on the left, the
    // signs bottom right, the map in between.
    if (size.height < 480) {
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: min(380, size.width * 0.5),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // What's left above the footer; a header with a road sign
                    // and lanes that needs more scrolls.
                    Expanded(
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: SingleChildScrollView(child: header),
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (suggestion != null) ...[
                      suggestion,
                      const SizedBox(height: 8),
                    ],
                    footer,
                  ],
                ),
              ),
              const Spacer(),
              Column(
                mainAxisAlignment: MainAxisAlignment.end,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  ?resume,
                  if (resume != null && speed != null)
                    const SizedBox(height: 8),
                  ?speed,
                ],
              ),
            ],
          ),
        ),
      );
    }
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          crossAxisAlignment: widget.wide
              ? CrossAxisAlignment.start
              : CrossAxisAlignment.stretch,
          children: [
            header,
            const Spacer(),
            // Bottom left: speed (car), and "Resume" when you're looking
            // around yourself.
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [?speed, const SizedBox(width: 8), ?resume],
              ),
            ),
            if (suggestion != null) ...[suggestion, const SizedBox(height: 8)],
            footer,
          ],
        ),
      ),
    );
  }

  /// "More" in the footer: what you need now and then while driving, as rows
  /// large enough to hit.
  void _menu() {
    final nav = ref.read(navigationProvider);
    if (nav == null) return;
    final l = AppLocalizations.of(context);
    final sharing = _isSharing();
    final next = nav.destinations.length > 1 ? nav.destinations.first : null;
    // Not ref inside the sheet: it may outlive this overlay.
    final providers = ProviderScope.containerOf(context, listen: false);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheet) {
        Widget row(
          IconData icon,
          String title,
          VoidCallback onTap, {
          String? subtitle,
          Color? color,
        }) => ListTile(
          minTileHeight: 60,
          leading: Icon(icon, color: color),
          title: Text(title),
          subtitle: subtitle == null ? null : Text(subtitle),
          onTap: () {
            Navigator.of(sheet).pop();
            // Navigation was stopped (from the car) with the menu open:
            // there is nothing left to do any of this to.
            if (mounted) onTap();
          },
        );
        return PointerInterceptor(
          child: SafeArea(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  row(Icons.route, l.routeOverview, _showOverview),
                  row(
                    Icons.local_gas_station_outlined,
                    l.alongTheRoute,
                    () => _searchAlongRoute(nav),
                  ),
                  if (next != null)
                    row(
                      Icons.skip_next,
                      l.skipStop(next.display(l)),
                      () => _skipStop(next),
                    ),
                  if (sharing != null)
                    row(
                      Icons.share_location,
                      l.locationSharing,
                      () => context.router.push(
                        SettingsCategoryRoute(
                          category: SettingsCategory.locationSharing.path,
                        ),
                      ),
                      subtitle: providers.read(locationSharerProvider).error,
                      color: sharing ? const Color(0xFFE65100) : null,
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// The whole rest of the route in view, north up. Following stops until
  /// "Resume".
  void _showOverview() {
    final nav = ref.read(navigationProvider);
    final fit = widget.fit();
    if (nav == null || fit == null) return;
    final status = nav.status;
    final rest = status == null
        ? nav.route.points
        : [status.onRoute, ...nav.route.points.skip(status.segment + 1)];
    if (rest.length < 2) return;
    widget.onFollowing(false);
    final low = MediaQuery.sizeOf(context).height < 480;
    fit(
      rest,
      // Clear of the header and the footer.
      EdgeInsets.fromLTRB(low ? 420 : 48, low ? 32 : 190, 48, low ? 32 : 170),
    );
  }

  /// The messenger and the notifier are taken before the wait: the answer is
  /// reported even if navigation has stopped by then, and this overlay with
  /// it.
  Future<void> _skipStop(Place stop) async {
    final messenger = ScaffoldMessenger.of(context);
    final l = AppLocalizations.of(context);
    final skipped = await ref.read(navigationProvider.notifier).skipStop();
    if (!messenger.mounted) return;
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          skipped ? l.stopSkipped(stop.display(l)) : l.stopNotSkipped,
        ),
      ),
    );
  }

  /// For the icon in the footer: null when location sharing is off, `true`
  /// when sending fails (the points then wait in the queue).
  bool? _isSharing() {
    if (!ref.watch(shareSettingsProvider).enabled) return null;
    return ref.watch(locationSharerProvider).error != null;
  }

  /// The rest of the directions, from the next maneuver.
  void _showSteps(NavigationState nav) {
    final status = nav.status;
    if (status == null) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => PointerInterceptor(
        child: SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.7,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    AppLocalizations.of(context).instructions,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  StepList(
                    nav.route,
                    startIndex: status.next,
                    toNext: status.toNext,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Search for a stop along the rest of the route. As in [_skipStop], what
  /// is needed after the waits is taken before them.
  Future<void> _searchAlongRoute(NavigationState nav) async {
    final messenger = ScaffoldMessenger.of(context);
    final l = AppLocalizations.of(context);
    final actions = ref.read(navigationProvider.notifier);
    final status = nav.status;
    final line = status == null
        ? nav.route.points
        : [status.onRoute, ...nav.route.points.skip(status.segment + 1)];
    final chosen = await showModalBottomSheet<Place>(
      context: context,
      isScrollControlled: true,
      builder: (context) => PointerInterceptor(
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: SingleChildScrollView(
              child: AlongRouteSearch(
                line: line,
                onChosen: (place) => Navigator.of(context).pop(place),
              ),
            ),
          ),
        ),
      ),
    );
    if (chosen == null || !messenger.mounted) return;
    // Only say it's added once the route through it is there.
    final added = await actions.addStop(chosen);
    if (!messenger.mounted) return;
    messenger.showSnackBar(
      SnackBar(
        content: Text(added ? l.stopAdded(chosen.label) : l.stopNotAdded),
      ),
    );
  }
}
