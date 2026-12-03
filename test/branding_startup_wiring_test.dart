import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/home_dashboard_screen.dart';
import 'package:hermes_android/core/screens/splash_screen.dart';
import 'package:hermes_android/core/services/active_chat_service.dart';
import 'package:hermes_android/core/services/app_lock.dart';
import 'package:hermes_android/core/services/approval_policy.dart';
import 'package:hermes_android/core/services/bridge_manager.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/font_size_service.dart';
import 'package:hermes_android/core/services/notifications/notification_service.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/sftp_transfer_service.dart';
import 'package:hermes_android/core/services/ssh_manager.dart';
import 'package:hermes_android/core/services/ssh_session_service.dart';
import 'package:hermes_android/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final reduced in [false, true]) {
    testWidgets('startup has no branding wait (reduced motion: $reduced)', (
      tester,
    ) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          FakeAccessibilityFeatures(disableAnimations: reduced);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      SharedPreferences.setMockInitialValues({'onboarding_done': true});
      final prefs = await SharedPreferences.getInstance();
      final manager = await ConnectionManager.create(prefs);
      final notifications = NotificationService(prefs);
      final policy = ApprovalPolicyService(prefs);
      final activeChats = ActiveChatService(
        notifications: notifications,
        policy: policy,
        prefs: prefs,
      );
      addTearDown(activeChats.dispose);
      final secure = SecureStorage();
      final ssh = SshManager(secure, manager);
      await tester.pumpWidget(
        HermesApp(
          connManager: manager,
          appLock: AppLockService(prefs),
          approvalPolicy: policy,
          fontSize: FontSizeService(prefs),
          bridgeManager: BridgeManager(secure, manager),
          sshManager: ssh,
          sftpTransfers: SftpTransferService(ssh, notifications),
          sshSessions: SshSessionService(ssh),
          notifications: notifications,
          activeChats: activeChats,
        ),
      );
      await tester.pump();
      expect(find.byType(HomeDashboardScreen), findsOneWidget);
      final home = tester.widget<HomeDashboardScreen>(
        find.byType(HomeDashboardScreen),
      );
      home.onInitialLoadComplete!();
      await tester.pump();
      await tester.pump();
      expect(find.byType(SplashScreen), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  }
}
