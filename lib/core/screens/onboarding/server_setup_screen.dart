// Asistente progresivo para preparar Hermes o volver a mostrar su QR. Enseña
// una sola decisión y un solo artefacto cada vez; los puertos y servicios se
// relegan a detalles técnicos.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../l10n/app_localizations.dart';
import '../../services/connection_manager.dart';
import '../../services/pairing_link.dart';
import '../../services/server_setup_generator.dart';
import '../../theme/app_theme.dart';
import '../../widgets/hermes_app_bar.dart';
import '../../widgets/hermes_notice.dart';
import '../../widgets/hermes_ui.dart';
import '../instance_edit_screen.dart';
import '../qr_scan_screen.dart';

part 'server_setup_wizard.dart';

enum ServerSetupMode { prepare, showQr }

class ServerSetupScreen extends StatefulWidget {
  final ConnectionManager connManager;

  /// Se llama cuando se ha creado una conexión (para cerrar el onboarding).
  final VoidCallback? onDone;
  final ServerSetupMode mode;

  const ServerSetupScreen({
    required this.connManager,
    this.onDone,
    this.mode = ServerSetupMode.prepare,
    super.key,
  });

  @override
  State<ServerSetupScreen> createState() => _ServerSetupScreenState();
}

class _ServerSetupScreenState extends State<ServerSetupScreen> {
  ServerHostPlatform? _platform;

  void _copy(String text, String toast) {
    Clipboard.setData(ClipboardData(text: text));
    HermesNotice.of(context).showSnackBar(SnackBar(content: Text(toast)));
  }

  /// Única entrada del paso 3 (U-34): abre el escáner —que integra también
  /// "pegar del portapapeles" para quien recibe el enlace por texto— y conecta
  /// con el resultado precargando el alta.
  Future<void> _scanQr() async {
    final link = await Navigator.of(context).push<PairingLink>(
      MaterialPageRoute(builder: (_) => const QrScanScreen()),
    );
    if (link == null || !mounted) return;
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => InstanceEditScreen(
          connManager: widget.connManager,
          initialLink: link,
        ),
      ),
    );
    if (saved == true) widget.onDone?.call();
  }

  Future<void> _pasteLink() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final link = PairingLink.tryParse(data?.text?.trim() ?? '');
    if (!mounted) return;
    if (link == null) {
      HermesNotice.of(context).showSnackBar(
        SnackBar(content: Text(Strings.of(context).connectNoLinkInClipboard)),
        kind: HermesNoticeKind.warning,
      );
      return;
    }
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => InstanceEditScreen(
          connManager: widget.connManager,
          initialLink: link,
        ),
      ),
    );
    if (saved == true) widget.onDone?.call();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.mode == ServerSetupMode.prepare) {
      return _ServerSetupWizard(
        connManager: widget.connManager,
        onDone: widget.onDone,
      );
    }
    final colors = Theme.of(context).hermes;
    final str = Strings.of(context);
    final platform = _platform;
    final pairCommand = platform == null
        ? ''
        : ServerSetupGenerator.pairCommandFor(platform);
    return Scaffold(
      backgroundColor: colors.background,
      appBar: HermesAppBar(title: Text(str.setupShowQrTitle)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
          children: [
            _SetupDiagram(colors: colors),
            const SizedBox(height: 22),
            Text(
              str.setupShowQrIntro,
              style: TextStyle(
                fontSize: 15,
                height: 1.5,
                color: colors.textSecondary,
              ),
            ),
            _StepHeader(
              step: 1,
              total: 3,
              label: str.setupChooseServerPlatform,
            ),
            _PlatformSelector(
              colors: colors,
              selected: _platform,
              onSelected: (value) => setState(() => _platform = value),
            ),

            if (platform != null) ...[
              _StepHeader(step: 2, total: 3, label: str.setupCopyPairCommand),
              _ArtifactCard(colors: colors, text: pairCommand),
              if (platform == ServerHostPlatform.linux) ...[
                const SizedBox(height: 10),
                HermesPrimaryButton(
                  label: str.setupCopyCommand,
                  icon: Icons.copy_rounded,
                  onTap: () => _copy(pairCommand, str.qrCmdCopied),
                ),
                const SizedBox(height: 10),
                Text(str.setupRunPairBody),
              ],
              _StepHeader(step: 3, total: 3, label: str.setupSeeQr),
              Text(
                str.setupSeeQrBody,
                style: TextStyle(
                  fontSize: 14,
                  height: 1.5,
                  color: colors.textSecondary,
                ),
              ),
              const SizedBox(height: 12),
              HermesInfoBanner(
                str.setupPairingSecretAtEntry,
                icon: Icons.key_rounded,
                key: const ValueKey('setup-pairing-secret-at-entry'),
              ),
              const SizedBox(height: 12),
              HermesPrimaryButton(
                label: str.setupISeeQr,
                icon: Icons.qr_code_scanner_rounded,
                onTap: _scanQr,
              ),
              const SizedBox(height: 6),
              Center(
                child: TextButton.icon(
                  onPressed: _pasteLink,
                  icon: const Icon(Icons.content_paste_rounded, size: 17),
                  label: Text(str.qrPasteInstead),
                ),
              ),
            ],
            const SizedBox(height: 18),
            HermesInfoBanner(
              str.setupQrSecurity,
              icon: Icons.lock_outline_rounded,
            ),
            const SizedBox(height: 4),
          ],
        ),
      ),
    );
  }
}

class _PlatformSelector extends StatelessWidget {
  const _PlatformSelector({
    required this.colors,
    required this.selected,
    required this.onSelected,
  });

  final HermesThemeColors colors;
  final ServerHostPlatform? selected;
  final ValueChanged<ServerHostPlatform> onSelected;

  @override
  Widget build(BuildContext context) {
    final str = Strings.of(context);
    final labels = <ServerHostPlatform, String>{
      ServerHostPlatform.linux: str.setupPlatformLinux,
      ServerHostPlatform.macos: str.setupPlatformMacos,
      ServerHostPlatform.windows: str.setupPlatformWindows,
    };
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: labels.entries
          .map(
            (entry) => ChoiceChip(
              label: Text(entry.value),
              selected: selected == entry.key,
              onSelected: (_) => onSelected(entry.key),
              selectedColor: colors.accent.withValues(alpha: 0.18),
              side: BorderSide(
                color: selected == entry.key ? colors.accent : colors.divider,
              ),
            ),
          )
          .toList(growable: false),
    );
  }
}

class _SetupDiagram extends StatelessWidget {
  const _SetupDiagram({required this.colors});

  final HermesThemeColors colors;

  @override
  Widget build(BuildContext context) {
    final str = Strings.of(context);
    return Semantics(
      label: str.connectDiagramSemantics,
      child: ExcludeSemantics(
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.dns_rounded, color: colors.accent, size: 32),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Icon(
                Icons.arrow_forward_rounded,
                color: colors.textDisabled,
                size: 20,
              ),
            ),
            Icon(Icons.qr_code_2_rounded, color: colors.accent, size: 44),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Icon(
                Icons.arrow_forward_rounded,
                color: colors.textDisabled,
                size: 20,
              ),
            ),
            Icon(Icons.smartphone_rounded, color: colors.accent, size: 32),
          ],
        ),
      ),
    );
  }
}

class _ArtifactCard extends StatelessWidget {
  const _ArtifactCard({required this.colors, required this.text});

  final HermesThemeColors colors;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      constraints: const BoxConstraints(maxHeight: 170),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colors.background.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(HermesRadii.field),
        border: Border.all(color: colors.divider.withValues(alpha: 0.3)),
      ),
      child: SingleChildScrollView(
        child: SelectionArea(
          child: Text(
            text,
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 11.5,
              height: 1.4,
              color: colors.accentHover,
            ),
          ),
        ),
      ),
    );
  }
}

/// Encabezado de paso numerado. Para TalkBack anuncia "Paso N de M" como
/// encabezado, de forma que el orden del flujo es navegable por cabeceras.
class _StepHeader extends StatelessWidget {
  final int step;
  final int total;
  final String label;

  const _StepHeader({
    required this.step,
    required this.total,
    required this.label,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      header: true,
      label: Strings.of(
        context,
      ).setupStepSemantics(step, total, label.split('·').last.trim()),
      child: ExcludeSemantics(
        child: HermesSectionHeader(
          label,
          padding: const EdgeInsets.fromLTRB(2, 24, 2, 10),
        ),
      ),
    );
  }
}
