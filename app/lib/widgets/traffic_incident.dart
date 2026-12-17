import 'package:material_ui/material_ui.dart';
import 'package:intl/intl.dart';

import '../l10n/app_localizations.dart';
import '../utils/formatting.dart';

/// What is going on at a tapped part of the traffic layer, or a tapped speed
/// camera. The properties come from the importer: codes from NDW's feed or
/// OSM, translated here.
class TrafficIncident extends StatelessWidget {
  const TrafficIncident(this.properties, {super.key});

  final Map<String, dynamic> properties;

  /// Title and the lines below it; separate from [build] so it can be tested.
  static (String, List<String>) text(
    AppLocalizations l,
    String language,
    Map<String, dynamic> info,
  ) {
    final kind = info['kind'];
    final lines = <String>[];
    if (kind
        case 'speed_camera' ||
            'red_light' ||
            'section_start' ||
            'section_end') {
      if ((info['maxspeed'] as num?)?.toInt() case final kmh?) {
        lines.add(l.cameraChecks(limitIn(kmh), speedUnit(l)));
      }
      return (
        switch (kind) {
          'speed_camera' => l.cameraSpeed,
          'red_light' => l.cameraRedLight,
          'section_start' => l.cameraSectionStart,
          _ => l.cameraSectionEnd,
        },
        lines,
      );
    }
    if (kind case 'accident' || 'breakdown' || 'obstacle') {
      final since = DateTime.tryParse(info['since'] as String? ?? '');
      if (since != null) {
        lines.add(
          l.incidentSince(DateFormat.Hm(language).format(since.toLocal())),
        );
      }
      return (
        switch (kind) {
          'accident' => l.incidentAccident,
          'breakdown' => l.incidentBreakdown,
          _ => l.incidentObstacle,
        },
        lines,
      );
    }
    if (kind == 'jam' || kind == 'slow') {
      final delay = (info['delay_s'] as num?)?.toDouble() ?? 0;
      lines.add(
        l.trafficDelay(
          duration(delay, l),
          kmhIn((info['kph'] as num?) ?? 0),
          speedUnit(l),
        ),
      );
      return (kind == 'jam' ? l.trafficJam : l.trafficSlow, lines);
    }
    final title = kind == 'roadworks'
        ? l.trafficLaneClosed
        : info['whole_road'] == true
        ? l.trafficRoadClosed
        : switch (info['carriageway']) {
            'exitSlipRoad' => l.trafficExitClosed,
            'entrySlipRoad' => l.trafficOnRampClosed,
            'connectingCarriageway' => l.trafficConnectingRoadClosed,
            'parallelCarriageway' => l.trafficParallelRoadClosed,
            _ => l.trafficCarriagewayClosed,
          };
    final open = (info['lanes_open'] as num?)?.toInt();
    if (kind == 'roadworks' && open != null && open > 0) {
      lines.add(l.trafficLanesOpen(open));
    }
    final cause = switch (info['cause']) {
      'roadMaintenance' || 'constructionWork' => l.causeRoadworks,
      'accident' => l.causeAccident,
      'publicEvent' => l.causeEvent,
      _ => null,
    };
    if (cause != null) lines.add(cause);
    final until = DateTime.tryParse(info['until'] as String? ?? '');
    if (until != null) {
      lines.add(
        l.trafficUntil(
          DateFormat('EEE d MMM HH:mm', language).format(until.toLocal()),
        ),
      );
    }
    return (title, lines);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final language = Localizations.localeOf(context).languageCode;
    final (title, lines) = text(l, language, properties);
    final theme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: theme.titleMedium),
          for (final line in lines) ...[
            const SizedBox(height: 4),
            Text(line, style: theme.bodyMedium),
          ],
        ],
      ),
    );
  }
}

/// On the map when the traffic layer has no speeds (see [trafficSpeedsKnown]):
/// the closures are drawn, the jams are not.
class TrafficSpeedsUnknown extends StatelessWidget {
  const TrafficSpeedsUnknown({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      elevation: 4,
      color: colors.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.traffic_outlined, color: colors.onSurfaceVariant),
            const SizedBox(width: 12),
            Flexible(
              child: Text(
                AppLocalizations.of(context).trafficSpeedsUnknown,
                style: TextStyle(color: colors.onSurface),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
