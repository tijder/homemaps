import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../l10n/app_localizations.dart';
import '../providers/services.dart';

/// On the map when the server doesn't answer: says so, where an empty map
/// would otherwise be all there is to see, with "Try again" (or the spinner
/// of an attempt under way).
class ServerUnreachable extends ConsumerWidget {
  const ServerUnreachable({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context);
    final server = ref.watch(mapServerProvider);
    return Material(
      elevation: 4,
      color: Theme.of(context).colorScheme.errorContainer,
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.cloud_off,
              color: Theme.of(context).colorScheme.onErrorContainer,
            ),
            const SizedBox(width: 12),
            Flexible(
              child: Text(
                l.serverUnreachable,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onErrorContainer,
                ),
              ),
            ),
            if (server.isLoading)
              const Padding(
                padding: EdgeInsets.all(14),
                child: SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              )
            else
              TextButton(
                onPressed: () => ref.invalidate(mapServerProvider),
                child: Text(l.tryAgain),
              ),
          ],
        ),
      ),
    );
  }
}
