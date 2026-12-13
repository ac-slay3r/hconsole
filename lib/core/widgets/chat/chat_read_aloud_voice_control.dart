import 'package:flutter/material.dart';

import '../../../l10n/app_localizations.dart';
import '../../design/modal.dart';
import '../../services/voice/local_voice_profile.dart';
import '../hermes_notice.dart';

enum _VoiceStatus { standard, previous, loading, unavailable }

typedef _VoiceLabel = ({String? name, _VoiceStatus? status});

String _voiceLabel(_VoiceLabel value, Strings s) => switch (value.status) {
  _VoiceStatus.standard => s.chatReadAloudStandardVoice,
  _VoiceStatus.previous => s.chatReadAloudPreviousLocalVoice,
  _VoiceStatus.loading => s.chatReadAloudVoiceLoading,
  _VoiceStatus.unavailable => s.chatReadAloudVoiceUnavailable,
  null => value.name!,
};

typedef _VoiceChoice = ({String? profileId, bool manage});
const _manage = (profileId: null, manage: true);
const _restore = (profileId: null, manage: false);

typedef ChatReadAloudVoiceSelection =
    Future<bool> Function(
      String? profileId, {
      required bool Function() isCurrent,
    });

/// One display snapshot per Chat, shared by every reply's launcher. Listing
/// metadata is only needed to resolve an active profile's name or open a picker.
class ChatReadAloudVoicePreferences extends ValueNotifier<_VoiceLabel> {
  ChatReadAloudVoicePreferences({
    required this.studio,
    required this.usesPreviousLocalVoice,
    this.selectProfile,
  }) : super((name: null, status: _VoiceStatus.loading));

  final VoiceProfileStudio studio;
  final bool Function() usesPreviousLocalVoice;
  final ChatReadAloudVoiceSelection? selectProfile;
  Future<List<LocalVoiceProfile>>? _libraryRead;
  bool _disposed = false;

  _VoiceLabel get _previousLabel => (
    name: null,
    status: usesPreviousLocalVoice()
        ? _VoiceStatus.previous
        : _VoiceStatus.standard,
  );

  Future<List<LocalVoiceProfile>> _readLibrary() =>
      _libraryRead ??= Future.sync(studio.listProfiles).whenComplete(() {
        _libraryRead = null;
      });

  void _publish(String? id, List<LocalVoiceProfile> profiles) {
    if (_disposed || studio.activeProfileId != id) return;
    if (id == null) {
      value = _previousLabel;
      return;
    }
    for (final profile in profiles) {
      if (profile.id == id) {
        value = (name: profile.name, status: null);
        return;
      }
    }
    value = (name: null, status: _VoiceStatus.unavailable);
  }

  Future<void> refresh() async {
    if (_disposed) return;
    final id = studio.activeProfileId;
    if (id == null) {
      _publish(null, const []);
      return;
    }
    try {
      _publish(id, await _readLibrary());
    } catch (_) {
      _publish(id, const []);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class ChatReadAloudVoiceControl extends StatefulWidget {
  const ChatReadAloudVoiceControl({
    super.key,
    required this.preferences,
    required this.buildVoiceLibrary,
    required this.onCoveringPageChanged,
  });

  final ChatReadAloudVoicePreferences preferences;
  final WidgetBuilder buildVoiceLibrary;
  final ValueChanged<bool> onCoveringPageChanged;

  @override
  State<ChatReadAloudVoiceControl> createState() =>
      _ChatReadAloudVoiceControlState();
}

class _ChatReadAloudVoiceControlState extends State<ChatReadAloudVoiceControl> {
  bool _busy = false;

  Future<void> _choose() async {
    final ownerRoute = ModalRoute.of(context);
    if (_busy || ownerRoute == null || !ownerRoute.isCurrent) return;
    final preferences = widget.preferences;
    final studio = preferences.studio;
    final strings = Strings.of(context);
    final coveringPageChanged = widget.onCoveringPageChanged;
    final navigator = Navigator.of(context);
    final activeId = studio.activeProfileId;
    var covered = false;
    bool ownsResult() =>
        mounted &&
        !covered &&
        identical(preferences, widget.preferences) &&
        ownerRoute.isCurrent;

    setState(() => _busy = true);
    try {
      List<LocalVoiceProfile> profiles = const [];
      final library = preferences._readLibrary().then<List<LocalVoiceProfile>?>(
        (result) {
          profiles = result;
          preferences._publish(activeId, result);
          return result;
        },
        // Consume the error even if the route is already gone when I/O ends.
        onError: (Object _, StackTrace _) => null,
      );
      final choice = await showHermesSurface<_VoiceChoice>(
        context: context,
        surfaceKey: const ValueKey('chat-read-aloud-voice-options'),
        maxWidth: 420,
        onCoveringPageChanged: (isCovered) {
          covered = isCovered;
          coveringPageChanged(isCovered);
        },
        builder: (context) => FutureBuilder<List<LocalVoiceProfile>?>(
          future: library,
          builder: (context, snapshot) {
            final options = [
              for (final profile
                  in snapshot.data ?? const <LocalVoiceProfile>[])
                HermesOption<_VoiceChoice>(
                  value: (profileId: profile.id, manage: false),
                  label: profile.name,
                ),
              if (activeId != null || snapshot.hasData)
                HermesOption<_VoiceChoice>(
                  value: _restore,
                  label: activeId == null
                      ? _voiceLabel(preferences._previousLabel, strings)
                      : strings.localVoiceProfilesPrevious,
                ),
              HermesOption<_VoiceChoice>(
                value: _manage,
                label: strings.chatReadAloudManageVoices,
                icon: Icons.settings_outlined,
              ),
            ];
            return HermesOptionList<_VoiceChoice>(
              title: strings.chatReadAloudSwitchVoice,
              subtitle: snapshot.connectionState != ConnectionState.done
                  ? strings.chatReadAloudVoiceLoading
                  : snapshot.hasData
                  ? strings.chatReadAloudSwitchVoiceHelp
                  : strings.localVoiceProfilesLibraryError,
              options: options,
              selected: (profileId: activeId, manage: false),
              searchable: options.length > 8,
              onSelected: (value) {
                if (ModalRoute.isCurrentOf(context) == true) {
                  Navigator.of(context).pop(value);
                }
              },
            );
          },
        ),
      );
      if (!ownsResult() || choice == null) return;
      if (choice.manage) {
        await navigator.push<void>(
          MaterialPageRoute<void>(builder: widget.buildVoiceLibrary),
        );
        return;
      }
      if (studio.activeProfileId != activeId || choice.profileId == activeId) {
        return;
      }
      final id = choice.profileId;
      if (id != null && !profiles.any((profile) => profile.id == id)) return;
      final selectProfile = preferences.selectProfile;
      if (selectProfile != null) {
        final saved = await selectProfile(
          id,
          isCurrent: () => ownsResult() && studio.activeProfileId == activeId,
        );
        if (!saved) return;
      } else if (id == null) {
        await studio.usePreviousVoice();
      } else {
        await studio.useProfile(id);
      }
      preferences._publish(id, profiles);
    } catch (_) {
      if (mounted && ownsResult()) {
        HermesNotice.of(context).showSnackBar(
          SnackBar(content: Text(strings.localVoiceProfilesActionError)),
          kind: HermesNoticeKind.warning,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<_VoiceLabel>(
    valueListenable: widget.preferences,
    builder: (context, display, _) {
      final s = Strings.of(context);
      final voice = _voiceLabel(display, s);
      final label = s.chatReadAloudSwitchVoiceLabel(voice);
      return Tooltip(
        message: label,
        excludeFromSemantics: true,
        child: TextButton(
          key: const ValueKey('chat-read-aloud-voice-button'),
          onPressed: _busy ? null : _choose,
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            padding: const EdgeInsets.symmetric(horizontal: 8),
          ),
          child: Text(
            voice,
            semanticsLabel: label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      );
    },
  );
}
