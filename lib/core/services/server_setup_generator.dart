import 'pairing_link.dart';
import 'server_setup_payload.g.dart';

/// Operating system of the computer that runs Hermes Agent, not the phone.
enum ServerHostPlatform { linux, macos, windows }

/// Generates copy-only commands with app-bundled Linux pairing helpers.
class ServerSetupGenerator {
  const ServerSetupGenerator();

  static const int gatewayPort = 8642;
  static const int dashboardPort = 9119;
  static const int bridgePort = 9131;

  static const String setupScriptName = 'hermes-mobile-setup.sh';
  static const String pairScriptName = 'hermes-pair.sh';
  static const String setupScriptSha256 = setupPayloadSha256;
  static const String pairScriptSha256 = pairPayloadSha256;

  static String _bundledCommand(
    String payload,
    String sha256, {
    String arguments = '',
  }) =>
      '(\nfile="\$(mktemp)" || exit 1\n'
      'trap \'rm -f -- "\$file"\' EXIT\n'
      'cat > "\$file" <<\'$setupPayloadDelimiter\' || exit 1\n'
      '$payload$setupPayloadDelimiter\n'
      'printf \'%s  %s\\n\' "$sha256" "\$file" | sha256sum -c - '
      '&& sh "\$file"$arguments\n)';

  static final String setupCommand = _bundledCommand(
    setupPayload,
    setupScriptSha256,
    arguments: ' --setup --show-link',
  );
  static final String pairCommand = _bundledCommand(
    pairPayload,
    pairScriptSha256,
  );
  static final String guideCommand = _bundledCommand(
    setupPayload,
    setupScriptSha256,
    arguments: ' --guide',
  );
  static final String pairWithLinkCommand = _bundledCommand(
    pairPayload,
    pairScriptSha256,
    arguments: ' --show-link',
  );

  static const String unsupportedPlatformCommand =
      'hconsole server pairing currently supports Linux with systemd user services only.';

  static String setupCommandFor(ServerHostPlatform platform) =>
      platform == ServerHostPlatform.linux
      ? setupCommand
      : unsupportedPlatformCommand;
  static String pairCommandFor(ServerHostPlatform platform) =>
      platform == ServerHostPlatform.linux
      ? pairCommand
      : unsupportedPlatformCommand;

  static String buildPairingLink({
    required String host,
    required int port,
    required String token,
    bool useHttps = false,
    String? dashboardUrl,
    String? bridgeUrl,
    String? bridgeToken,
    String? label,
  }) => PairingLink(
    host: host,
    port: port,
    token: token,
    label: label,
    useHttps: useHttps,
    dashboardUrl: dashboardUrl,
    bridgeUrl: bridgeUrl,
    bridgeToken: bridgeToken,
  ).build();

  static String agentPromptFor(ServerHostPlatform platform) {
    final platformName = switch (platform) {
      ServerHostPlatform.windows => 'Windows',
      ServerHostPlatform.macos => 'macOS',
      ServerHostPlatform.linux => 'Linux',
    };
    return 'Read-only setup guidance for hconsole on $platformName. Explain how '
        'the owner can prepare an existing Hermes server in a trusted terminal. '
        'Do not run commands, install, repair, configure, restart or expose '
        'services. Do not retrieve links, QR codes, tokens, keys, passwords, '
        'environment variables, configuration files or logs. Never ask the '
        'owner to paste them into chat. Do not construct pairing data.';
  }

  static final String agentPrompt = agentPromptFor(ServerHostPlatform.linux);
}
