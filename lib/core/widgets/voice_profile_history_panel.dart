import 'package:flutter/material.dart';

import '../services/voice/local_voice_profile.dart';
import 'hermes_ui.dart';

/// Reusable contents for a Voice Studio history route or disclosure. The host
/// owns loading, action errors, route authority and removal confirmation.
class VoiceProfileHistoryPanel extends StatelessWidget {
  const VoiceProfileHistoryPanel({
    super.key,
    required this.original,
    required this.versions,
    required this.manualProfileId,
    required this.onUse,
    this.retrySelected = false,
    this.protectedIds = const {},
    this.onRequestDelete,
  });

  final LocalVoiceProfile original;
  final List<LocalVoiceProfile> versions;

  /// Pass the effective (acknowledged) Manual Read Aloud choice.
  final String? manualProfileId;

  /// Null while actions are unavailable or an explicit choice is pending.
  final ValueChanged<String>? onUse;
  final bool retrySelected;

  /// Other routes' selected IDs, which cannot be removed from this panel.
  final Set<String> protectedIds;

  /// Null when deletion is unavailable, independently of [onUse].
  final ValueChanged<String>? onRequestDelete;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const HermesSectionHeader('Voice history'),
      const Text(
        'Saving does not change playback. Choosing a version changes only future Manual Read Aloud.',
      ),
      const SizedBox(height: 8),
      _entry(context, original, isOriginal: true),
      if (versions.isEmpty)
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 8),
          child: Text('No saved versions or styles yet.'),
        ),
      for (final version in versions)
        if (version.version?.parentId == original.id) _entry(context, version),
    ],
  );

  Widget _entry(
    BuildContext context,
    LocalVoiceProfile profile, {
    bool isOriginal = false,
  }) {
    final selected = profile.id == manualProfileId;
    final canRemove =
        !isOriginal && !selected && !protectedIds.contains(profile.id);
    final info = profile.version;
    final saved = info?.savedAt.toLocal();
    final label = isOriginal
        ? 'Original profile'
        : info?.style == null
        ? 'Reference version'
        : 'Saved style';
    final material = MaterialLocalizations.of(context);
    return Card(
      key: ValueKey('voice-history-${profile.id}'),
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(profile.name, style: Theme.of(context).textTheme.titleSmall),
            Text(
              saved == null
                  ? label
                  : '$label · ${material.formatShortDate(saved)} ${material.formatTimeOfDay(TimeOfDay.fromDateTime(saved))}',
            ),
            if (selected)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text('Using for Manual Read Aloud'),
              ),
            if (!selected || retrySelected)
              Wrap(
                spacing: 8,
                children: [
                  OutlinedButton(
                    onPressed: onUse == null ? null : () => onUse!(profile.id),
                    child: Text(
                      selected
                          ? 'Retry voice selection'
                          : isOriginal
                          ? 'Use original'
                          : 'Use this version',
                    ),
                  ),
                  if (canRemove && onRequestDelete != null)
                    TextButton(
                      onPressed: () => onRequestDelete!(profile.id),
                      child: const Text('Remove'),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
