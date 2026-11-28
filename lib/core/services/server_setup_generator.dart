import 'pairing_link.dart';

/// Operating system of the computer that runs Hermes Agent, not the phone.
enum ServerHostPlatform { linux, macos, windows }

/// Generates copy-only commands. Linux downloads the reviewed scripts from a
/// commit-pinned Daeroh repository origin and verifies their SHA-256 before use.
class ServerSetupGenerator {
  const ServerSetupGenerator();

  static const int gatewayPort = 8642;
  static const int dashboardPort = 9119;
  static const int bridgePort = 9131;

  /// Immutable source location. The SHA-256 pins below remain the execution
  /// authorization after download.
  static const String setupScriptOrigin =
      'https://raw.githubusercontent.com/ac-slay3r/Daeroh/a9351f49bb7c7c4b22fbe9ceec456c42f0d870e9/scripts';
  static const String pairScriptOrigin =
      'https://raw.githubusercontent.com/ac-slay3r/Daeroh/ec1438ce2e60a8cbc35f13e8285d13d34df9cce5/scripts';
  static const String setupScriptName = 'hermes-mobile-setup.sh';
  static const String pairScriptName = 'hermes-pair.sh';
  static const String setupScriptSha256 =
      '80d9b7b4dfca28acfcbc9726bbeee57d3ffae11051c890c9d389026077fe8f93';
  static const String pairScriptSha256 =
      'bccae7da2e5a49e2b36e37adf58636ea13c782b1ca4e9fd0cbe7fc97f451a910';

  static String _verifiedDownloadCommand(
    String origin,
    String name,
    String sha256, {
    String arguments = '',
  }) =>
      'file="\$(mktemp)"; trap \'rm -f "\$file"\' EXIT; '
      'curl --fail --location --proto \'=https\' --tlsv1.2 '
      '"$origin/$name" -o "\$file" && '
      'printf \'%s  %s\\n\' "$sha256" "\$file" | sha256sum -c - && sh "\$file"$arguments';

  static final String curlCommand = _verifiedDownloadCommand(
    setupScriptOrigin,
    setupScriptName,
    setupScriptSha256,
    arguments: ' --setup --show-link',
  );
  static final String pairCommand = _verifiedDownloadCommand(
    pairScriptOrigin,
    pairScriptName,
    pairScriptSha256,
  );
  static final String guideCommand = _verifiedDownloadCommand(
    setupScriptOrigin,
    setupScriptName,
    setupScriptSha256,
    arguments: ' --guide',
  );
  static final String pairWithLinkCommand = _verifiedDownloadCommand(
    pairScriptOrigin,
    pairScriptName,
    pairScriptSha256,
    arguments: ' --show-link',
  );

  static const String unsupportedPlatformCommand =
      'hconsole server pairing currently supports Linux with systemd user services only.';

  static String setupCommandFor(ServerHostPlatform platform) =>
      platform == ServerHostPlatform.linux
      ? curlCommand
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
