import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/models/attachment_draft.dart';
import 'package:hermes_android/core/models/prepared_turn.dart';
import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/turn_outbox_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'stale reclaim does not erase the canonical alias or release its follower',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final oldStore = TurnOutboxStore();
      final newStore = TurnOutboxStore();
      final now = DateTime.now().millisecondsSinceEpoch;
      PreparedTurn queue(String session, String id, {bool image = false}) =>
          PreparedTurn(
            connectionId: 'fixture',
            sessionId: session,
            clientTurnId: id,
            createdAtMs: now,
            updatedAtMs: now,
            text: id,
            model: '',
            profile: 'default',
            queueDashboardBase: 'http://localhost:1',
            queued: true,
            attachments: image
                ? const [
                    AttachmentDraft(
                      localId: 'screen',
                      type: AttachmentType.image,
                      name: 'screen.png',
                      mimeType: 'image/png',
                      sizeBytes: 8,
                      localPath: '/unused.png',
                    ),
                  ]
                : const [],
          );
      final head = await oldStore.appendSharedQueue(
        queue('mob-draft', 'screen', image: true),
      );
      final original = ActiveTurnDelivery(prepared: head, store: oldStore);
      expect(
        await original.beginTransport(PreparedTurnTransport.sharedImageStaging),
        isTrue,
      );
      final stale = (await newStore.readQueueIdentity(head))!;
      expect(stale.retryBoundary?.createdSessionId, isNull);
      expect(await original.recordCreatedSession('canonical-a'), isTrue);
      expect(
        (await newStore.readQueueIdentity(
          head,
        ))!.retryBoundary?.createdSessionId,
        'canonical-a',
      );
      final follower = await oldStore.appendSharedQueue(
        queue('canonical-a', 'follower'),
      );
      final reclaim = ActiveTurnDelivery(prepared: stale, store: newStore);
      final followerDelivery = ActiveTurnDelivery(
        prepared: follower,
        store: TurnOutboxStore(),
      );
      expect(
        await followerDelivery.beginTransport(PreparedTurnTransport.desktop),
        isFalse,
        reason: 'baseline: the provisional screenshot is still its predecessor',
      );
      final reclaimed = await reclaim.beginTransport(
        PreparedTurnTransport.sharedImageStaging,
      );
      final alias = (await newStore.readQueueIdentity(
        head,
      ))!.retryBoundary?.createdSessionId;
      final followerClaimed = await followerDelivery.beginTransport(
        PreparedTurnTransport.desktop,
      );
      expect(
        (alias, followerClaimed),
        ('canonical-a', false),
        reason:
            'reclaimed=$reclaimed; stale takeover must preserve canonical FIFO',
      );
    },
  );
}
