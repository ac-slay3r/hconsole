import '../models/agent_profile.dart';
import 'connection_manager.dart';

part 'paired_server_features.dart';

final class ServerAdminUnconfirmed implements Exception {
  const ServerAdminUnconfirmed();
}

/// Narrow, typed admin client. The saved Hermes login is the only authority;
/// device Read-only is an opt-in safeguard, not a server role.
final class PairedServerAdmin {
  final DashboardClient _dashboard;
  final bool readOnly;
  PairedServerAdmin(this._dashboard, {required this.readOnly});

  static final _profileName = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');

  Future<({String user, String provider})> _principal() async {
    final identity = await _dashboard.apiGet('auth/me');
    final user = identity['user_id'];
    final provider = identity['provider'];
    if (user is! String ||
        user.trim().isEmpty ||
        provider is! String ||
        provider.trim().isEmpty) {
      throw const FormatException('Hermes did not confirm an identity');
    }
    return (user: user, provider: provider);
  }

  Future<List<AgentProfile>> profiles() async {
    await _principal();
    return _profiles();
  }

  Future<List<AgentProfile>> _profiles() async {
    final roster = await _dashboard.getProfiles();
    return roster
        .where(
          (profile) =>
              _profileName.hasMatch(profile.name) &&
              profile.name != 'current' &&
              profile.path.trim().isNotEmpty &&
              roster.where((other) => other.name == profile.name).length == 1,
        )
        .toList();
  }

  Future<void> _verifyTarget(AgentProfile target) async {
    final roster = await _profiles();
    if (!roster.any((p) => p.name == target.name && p.path == target.path)) {
      throw StateError('The selected Hermes profile is no longer available');
    }
  }

  String _query(AgentProfile profile) =>
      Uri(queryParameters: {'profile': profile.name}).query;
}
