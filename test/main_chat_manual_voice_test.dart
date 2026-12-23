import 'main_chat_render_baseline_test.dart' as baseline;

// The real private library shares a serialization tail across store instances.
// Keep the two filesystem-backed widget scenarios in separate test isolates.
void main() => baseline.registerMainChatRenderTests(manualVoiceOnly: true);
