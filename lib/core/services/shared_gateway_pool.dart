import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/connection.dart';
import 'connection_manager.dart' show DashboardClient, DashboardPoolRevision;
import 'tui_gateway_client.dart';

/// Conexión Desktop compartida para observadores de solo lectura (inicio,
/// biblioteca de sesiones, mascota, salas, listener de fondo), igual que
/// Desktop comparte un único `HermesGateway` por backend+perfil en lugar de
/// abrir un WebSocket por pantalla. Cada usuario toma un [SharedGatewayLease]
/// y lo libera al terminar.
///
/// Con el último release el socket NO se cierra enseguida: queda
/// [idleLinger] a la espera del siguiente acquire (una pantalla que vuelve,
/// un one-shot de Mission Control, el siguiente tick). Así no se paga un
/// handshake + ticket del dashboard por cada uso breve. [disconnectIdle]
/// cierra ya los que no tienen préstamo (app en segundo plano sin servicio
/// que los necesite).
///
/// Los chats conservan su cliente propio: su ciclo de vida (resume, turnos,
/// liberación a Desktop) es por sesión y no se comparte.
class SharedGatewayPool {
  SharedGatewayPool._() : factory = null, linger = null;

  /// Pool aislado para tests (no comparte entradas con [instance]).
  @visibleForTesting
  SharedGatewayPool.forTesting({this.factory, this.linger = idleLinger});

  /// Global test hook: widget suites that never pump 5 min set this to
  /// [Duration.zero] (close on last release, as before) so no linger timer
  /// outlives the widget tree.
  @visibleForTesting
  static Duration? debugDefaultLinger;

  static final SharedGatewayPool instance = SharedGatewayPool._();

  /// Tiempo que un socket sin préstamos sigue abierto antes de cerrarse.
  static const idleLinger = Duration(minutes: 5);

  final TuiGatewayClient Function(SavedConnection connection)? factory;

  /// Per-pool linger override (tests); null uses the default.
  final Duration? linger;
  final Map<String, _PoolEntry> _entries = {};

  Duration get _effectiveLinger => linger ?? debugDefaultLinger ?? idleLinger;

  /// Número de sockets compartidos vivos (diagnóstico/tests).
  int get liveClientCount => _entries.length;

  /// Préstamos activos en total (diagnóstico/tests).
  int get leaseCount => _entries.values.fold(0, (sum, e) => sum + e.refs);

  SharedGatewayLease acquire(
    SavedConnection connection, {
    TuiGatewayClient Function(SavedConnection connection)? factory,
  }) {
    final id = connection.id;
    final revision = DashboardPoolRevision.capture(connection);
    final dashboardBase = DashboardClient.baseForConnection(connection);
    final identity = (
      dashboardBase: dashboardBase,
      dashboardAuth: connection.dashboardAuthMode,
      gatewayBase: connection.baseUrl,
      gatewayKey: connection.apiKey,
      kind: connection.kind,
      readOnly: connection.readOnly,
    );
    var entry = _entries[id];
    if (entry == null || entry.identity != identity || entry.client.isClosed) {
      if (entry != null) unawaited(_retire(id, entry));
      final clientFactory = factory ?? this.factory;
      final dashboard = clientFactory == null
          ? DashboardClient.lazy(connection, poolRevision: revision)
          : null;
      final client =
          clientFactory?.call(connection) ??
          TuiGatewayClient(
            connection.copyWith(dashboardUrl: dashboardBase),
            dashboard: dashboard,
          );
      late final _PoolEntry created;
      void invalidate() => unawaited(_retire(id, created));
      entry = created = _PoolEntry(
        identity,
        client,
        dashboard,
        revision,
        invalidate,
      );
      _entries[id] = entry;
      revision.addInvalidationListener(invalidate);
    }
    entry.linger?.cancel();
    entry.linger = null;
    entry.refs++;
    return SharedGatewayLease._(this, id, entry);
  }

  void _release(String key, _PoolEntry entry) {
    entry.refs--;
    if (entry.refs > 0) return;
    if (!identical(_entries[key], entry)) return;
    entry.linger?.cancel();
    final wait = _effectiveLinger;
    if (wait <= Duration.zero) {
      _closeEntry(key, entry);
      return;
    }
    entry.linger = Timer(wait, () => _closeEntry(key, entry));
  }

  void _closeEntry(String key, _PoolEntry entry) {
    if (entry.refs > 0 || !identical(_entries[key], entry)) return;
    unawaited(_retire(key, entry));
  }

  Future<void> _retire(String key, _PoolEntry entry) {
    if (!identical(_entries[key], entry)) return Future<void>.value();
    _entries.remove(key);
    entry.revision.removeInvalidationListener(entry.invalidate);
    entry.linger?.cancel();
    entry.linger = null;
    entry.dashboard?.close();
    return entry.client.close();
  }

  /// Cierra ya los sockets sin préstamo (los que solo estaban en linger).
  /// Pensado para la app en segundo plano cuando ningún servicio los usa.
  void disconnectIdle() {
    for (final entry in _entries.entries.toList()) {
      if (entry.value.refs <= 0) _closeEntry(entry.key, entry.value);
    }
  }

  /// Sondea cada socket vivo del pool (cambio de red). Un socket medio
  /// abierto cae por la ruta normal y su dueño aplica el backoff.
  Future<void> probeAll() async {
    await Future.wait([
      for (final entry in _entries.values.toList())
        if (!entry.client.isClosed)
          entry.client.probeNow().then<void>((_) {}, onError: (Object _) {}),
    ]);
  }

  /// Cierra todo (fin del isolate o tests).
  Future<void> closeAll() async {
    await Future.wait([
      for (final entry in _entries.entries.toList())
        _retire(entry.key, entry.value),
    ]);
  }
}

class _PoolEntry {
  _PoolEntry(
    this.identity,
    this.client,
    this.dashboard,
    this.revision,
    this.invalidate,
  );

  final Object identity;
  final TuiGatewayClient client;
  final DashboardClient? dashboard;
  final DashboardPoolRevision revision;
  final VoidCallback invalidate;
  int refs = 0;
  Timer? linger;
}

/// Préstamo de la conexión compartida. [release] es idempotente.
class SharedGatewayLease {
  SharedGatewayLease._(this._pool, this._key, this._entry);

  final SharedGatewayPool _pool;
  final String _key;
  final _PoolEntry _entry;
  bool _released = false;

  TuiGatewayClient get client => _entry.client;

  void release() {
    if (_released) return;
    _released = true;
    _pool._release(_key, _entry);
  }
}
