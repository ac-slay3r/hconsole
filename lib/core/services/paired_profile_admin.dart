import '../models/agent_profile.dart';
import 'connection_manager.dart';

final class ProfileSoulSnapshot {
  const ProfileSoulSnapshot._(this.profile, this.content, this.exists);

  final AgentProfile profile;
  final String content;
  final bool exists;
}

/// Read-only profile inspection on the saved-credential lease for Server controls.
/// The caller owns the DashboardClient and closes it on pairing invalidation.
final class PairedProfileAdmin {
  PairedProfileAdmin(this._dashboard);

  final DashboardClient _dashboard;
  static final _id = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');
  static const _reserved = {'current', 'hermes', 'test', 'tmp', 'root', 'sudo'};

  static bool _validProfileName(String name) =>
      _id.matchAsPrefix(name)?.end == name.length && !_reserved.contains(name);

  Future<void> _confirmIdentity() async {
    final identity = await _dashboard.apiGet('auth/me');
    final user = identity['user_id'];
    final provider = identity['provider'];
    if (user is! String ||
        user.trim().isEmpty ||
        provider is! String ||
        provider.trim().isEmpty) {
      throw const FormatException('Hermes did not confirm an identity');
    }
  }

  Future<List<AgentProfile>> profiles() async {
    await _confirmIdentity();
    return _roster();
  }

  Future<List<AgentProfile>> _roster() async {
    final rows = (await _dashboard.apiGet('profiles'))['profiles'];
    if (rows is! List) {
      throw const FormatException('Invalid Hermes profile roster');
    }
    final names = <String>{};
    final result = <AgentProfile>[];
    for (final row in rows) {
      if (row is! Map<String, dynamic>) {
        throw const FormatException('Invalid Hermes profile row');
      }
      final name = row['name'];
      final path = row['path'];
      if (name is! String ||
          path is! String ||
          path.trim().isEmpty ||
          !names.add(name)) {
        throw const FormatException(
          'Missing or ambiguous Hermes profile identity',
        );
      }
      if (_validProfileName(name)) {
        result.add(AgentProfile.fromJson(row));
      }
    }
    return result;
  }

  Future<void> _verifyTarget(AgentProfile target) async {
    final roster = await _roster();
    if (!roster.any(
      (profile) => profile.name == target.name && profile.path == target.path,
    )) {
      throw StateError('The selected Hermes profile changed');
    }
  }

  // The installed Hermes route has no shell-alias opt-out for profile creation,
  // and SOUL writes have no exact profile incarnation or document precondition.
  // This client deliberately exposes neither write.
  Future<ProfileSoulSnapshot> readSoul(AgentProfile profile) async {
    await _confirmIdentity();
    await _verifyTarget(profile);
    final data = await _dashboard.apiGet(
      'profiles/${Uri.encodeComponent(profile.name)}/soul',
    );
    final content = data['content'];
    final exists = data['exists'];
    if (content is! String ||
        exists is! bool ||
        (!exists && content.isNotEmpty)) {
      throw const FormatException(
        'Hermes did not return a valid SOUL document',
      );
    }
    return ProfileSoulSnapshot._(profile, content, exists);
  }
}
