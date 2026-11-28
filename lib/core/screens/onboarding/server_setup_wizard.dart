part of 'server_setup_screen.dart';

enum _WizardStep { readiness, server, pair, saved }

class _ServerSetupWizard extends StatefulWidget {
  const _ServerSetupWizard({required this.connManager, required this.onDone});

  final ConnectionManager connManager;
  final VoidCallback? onDone;

  @override
  State<_ServerSetupWizard> createState() => _ServerSetupWizardState();
}

class _ServerSetupWizardState extends State<_ServerSetupWizard> {
  _WizardStep _step = _WizardStep.readiness;
  bool _guided = false;
  bool _skippedServer = false;
  bool _importing = false;

  bool get _canStepBack =>
      _step == _WizardStep.server || _step == _WizardStep.pair;

  void _back() => setState(() {
    _step = _step == _WizardStep.pair && !_skippedServer
        ? _WizardStep.server
        : _WizardStep.readiness;
  });

  void _pair({required bool skipServer}) => setState(() {
    _skippedServer = skipServer;
    _step = _WizardStep.pair;
  });

  void _notice(String text) {
    HermesNotice.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _copyCommand(String text) async {
    final s = Strings.of(context);
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) _notice(s.wizardCopied);
    } on PlatformException {
      if (mounted) _notice(s.wizardClipboardUnavailable);
    }
  }

  Future<void> _openEditor({Future<PairingLink?> Function()? readLink}) async {
    if (_importing) return;
    _importing = true;
    try {
      final link = await readLink?.call();
      if (!mounted || _step != _WizardStep.pair) return;
      if (readLink != null && link == null) return;
      final saved = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => InstanceEditScreen(
            connManager: widget.connManager,
            initialLink: link,
          ),
        ),
      );
      if (mounted && saved == true) setState(() => _step = _WizardStep.saved);
    } finally {
      _importing = false;
    }
  }

  Future<PairingLink?> _scan() => Navigator.of(
    context,
  ).push<PairingLink>(MaterialPageRoute(builder: (_) => const QrScanScreen()));

  Future<PairingLink?> _paste() async {
    final s = Strings.of(context);
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final link = PairingLink.tryParse(data?.text ?? '');
      if (mounted && link == null) _notice(s.wizardNoLink);
      return link;
    } on PlatformException {
      if (mounted) _notice(s.wizardClipboardUnavailable);
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = Strings.of(context);
    final theme = Theme.of(context);
    final colors = theme.hermes;
    final heading = switch (_step) {
      _WizardStep.readiness => s.wizardGetReady,
      _WizardStep.server => s.wizardPrepare,
      _WizardStep.pair => s.wizardPair,
      _WizardStep.saved => s.wizardSaved,
    };
    return PopScope<void>(
      canPop: !_canStepBack,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _canStepBack) _back();
        final onDone = widget.onDone;
        if (didPop && _step == _WizardStep.saved && onDone != null) {
          // The callback may navigate; don't invoke it while the pop is locked.
          WidgetsBinding.instance.addPostFrameCallback((_) => onDone());
        }
      },
      child: Scaffold(
        backgroundColor: colors.background,
        appBar: HermesAppBar(
          title: Text(s.wizardTitle),
          leading: _canStepBack ? BackButton(onPressed: _back) : null,
        ),
        body: SafeArea(
          child: ListView(
            key: ValueKey(_step),
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
            children: [
              Semantics(
                header: true,
                child: Text(heading, style: theme.textTheme.titleLarge),
              ),
              const SizedBox(height: 14),
              ...switch (_step) {
                _WizardStep.readiness => _readiness(s),
                _WizardStep.server => _server(s, colors),
                _WizardStep.pair => _pairing(s),
                _WizardStep.saved => [
                  Text(s.wizardFinishBody),
                  const SizedBox(height: 18),
                  HermesPrimaryButton(
                    key: const ValueKey('wizard-done'),
                    label: s.wizardDone,
                    icon: Icons.check_rounded,
                    onTap: () => Navigator.of(context).maybePop(),
                  ),
                ],
              },
              if (_canStepBack)
                TextButton(
                  key: const ValueKey('wizard-back'),
                  onPressed: _back,
                  child: Text(s.wizardBack),
                ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _readiness(Strings s) => [
    Text(s.wizardRequirements),
    const SizedBox(height: 20),
    HermesPrimaryButton(
      key: const ValueKey('wizard-start'),
      label: s.wizardStart,
      icon: Icons.dns_rounded,
      onTap: () => setState(() => _step = _WizardStep.server),
    ),
    const SizedBox(height: 10),
    HermesSecondaryButton(
      key: const ValueKey('wizard-existing'),
      label: s.wizardExisting,
      onTap: () => _pair(skipServer: true),
    ),
    const SizedBox(height: 18),
    Text(s.wizardAlreadyConfigured),
    TextButton(
      onPressed: () => _pair(skipServer: true),
      child: Text(s.wizardSkip),
    ),
  ];

  List<Widget> _server(Strings s, HermesThemeColors colors) {
    final command = _guided
        ? ServerSetupGenerator.guideCommand
        : ServerSetupGenerator.curlCommand;
    final question = ServerSetupGenerator.agentPromptFor(
      ServerHostPlatform.linux,
    );
    return [
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          ChoiceChip(
            label: Text(s.wizardAutomatic),
            selected: !_guided,
            onSelected: (_) => setState(() => _guided = false),
          ),
          ChoiceChip(
            key: const ValueKey('wizard-guided'),
            label: Text(s.wizardGuided),
            selected: _guided,
            onSelected: (_) => setState(() => _guided = true),
          ),
        ],
      ),
      const SizedBox(height: 12),
      Text(_guided ? s.wizardGuideBody : s.wizardAutoBody),
      if (_guided) ...[
        const SizedBox(height: 12),
        Text(s.wizardManualChecklist),
      ],
      const SizedBox(height: 12),
      HermesInfoBanner(
        s.wizardSecret,
        icon: Icons.key_rounded,
        key: const ValueKey('wizard-private-output'),
      ),
      const SizedBox(height: 12),
      _ArtifactCard(colors: colors, text: command),
      const SizedBox(height: 10),
      HermesSecondaryButton(
        key: ValueKey(_guided ? 'wizard-copy-guide' : 'wizard-copy-setup'),
        label: _guided ? s.wizardCopyGuide : s.wizardCopySetup,
        icon: Icons.copy_rounded,
        onTap: () => _copyCommand(command),
      ),
      if (_guided) ...[
        const SizedBox(height: 10),
        HermesSecondaryButton(
          label: s.wizardCopyPair,
          icon: Icons.copy_rounded,
          onTap: () => _copyCommand(ServerSetupGenerator.pairWithLinkCommand),
        ),
      ],
      const SizedBox(height: 14),
      HermesPrimaryButton(
        key: const ValueKey('wizard-ready'),
        label: s.wizardReady,
        icon: Icons.arrow_forward_rounded,
        onTap: () => _pair(skipServer: false),
      ),
      ExpansionTile(
        key: const ValueKey('wizard-agent-help'),
        title: Text(s.wizardAgentHelp),
        children: [
          _ArtifactCard(colors: colors, text: question),
          TextButton(
            onPressed: () => _copyCommand(question),
            child: Text(s.wizardCopyQuestion),
          ),
        ],
      ),
    ];
  }

  List<Widget> _pairing(Strings s) => [
    Text(s.wizardPairBody),
    const SizedBox(height: 14),
    HermesInfoBanner(
      s.wizardSecret,
      icon: Icons.key_rounded,
      key: const ValueKey('setup-pairing-secret-at-entry'),
    ),
    const SizedBox(height: 14),
    HermesPrimaryButton(
      key: const ValueKey('wizard-scan'),
      label: s.wizardScan,
      icon: Icons.qr_code_scanner_rounded,
      onTap: () => _openEditor(readLink: _scan),
    ),
    const SizedBox(height: 10),
    HermesSecondaryButton(
      key: const ValueKey('wizard-paste'),
      label: s.wizardPaste,
      icon: Icons.content_paste_rounded,
      onTap: () => _openEditor(readLink: _paste),
    ),
    TextButton(
      key: const ValueKey('wizard-manual'),
      onPressed: () => _openEditor(),
      child: Text(s.wizardManual),
    ),
    const SizedBox(height: 10),
    Text(s.wizardOptional),
  ];
}
