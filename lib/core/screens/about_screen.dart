import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/app_localizations.dart';
import '../theme/app_theme.dart';
import '../widgets/hermes_notice.dart';
import '../design/hermes_design.dart';

/// App identity, project status, and open-source licenses.
class AboutScreen extends StatefulWidget {
  const AboutScreen({super.key});

  @override
  State<AboutScreen> createState() => _AboutScreenState();
}

class _AboutScreenState extends State<AboutScreen> {
  static const _websiteUrl = 'https://github.com/ac-slay3r/hconsole';

  static bool _appLicensesRegistered = false;

  static const _upstreamMitNotice = '''
hermes-android
https://github.com/rusty4444/hermes-android

The upstream project declares the MIT license in its README.

MIT License

Copyright (c) rusty4444 and hermes-android contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
''';

  String _version = '…';

  Future<void> _openLink(String url) async {
    try {
      final ok = await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      );
      if (!ok) throw Exception('launchUrl=false');
    } catch (e) {
      debugPrint('[about] no se pudo abrir $url: $e');
      if (!mounted) return;
      HermesNotice.of(context).showSnackBar(
        SnackBar(content: Text(Strings.of(context).aboutLinkError)),
        kind: HermesNoticeKind.error,
      );
    }
  }

  Future<void> _openPrivacyNote() async {
    final note = await rootBundle.loadString('docs/PRIVACY.md');
    if (!mounted) return;
    await showHermesSurface<void>(
      context: context,
      surfaceKey: const ValueKey('hconsole-privacy-note'),
      maxHeightFactor: 0.85,
      builder: (dialogContext) => Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            HermesSurfaceHeader(
              title: Strings.of(dialogContext).aboutPrivacyPolicyTitle,
            ),
            Flexible(child: Markdown(data: note, shrinkWrap: true)),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text(
                  MaterialLocalizations.of(dialogContext).closeButtonLabel,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    if (!_appLicensesRegistered) {
      LicenseRegistry.addLicense(() async* {
        final projectLicense = await rootBundle.loadString('LICENSE');
        yield LicenseEntryWithLineBreaks(const [
          'hconsole',
          'Hermes Console (upstream)',
        ], projectLicense);
        yield const LicenseEntryWithLineBreaks([
          'hermes-android (upstream)',
        ], _upstreamMitNotice);
        final fontLicense = await rootBundle.loadString('assets/fonts/OFL.txt');
        yield LicenseEntryWithLineBreaks(const [
          'Inter',
          'Nunito',
          'Montserrat',
          'JetBrains Mono',
        ], fontLicense);
      });
      _appLicensesRegistered = true;
    }
    _loadVersion();
  }

  Future<void> _loadVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      setState(() => _version = '${info.version}+${info.buildNumber}');
    } catch (e) {
      debugPrint(
        '[about] excepción silenciada (se avisa al usuario y se sigue): $e',
      );
      if (mounted) setState(() => _version = '—');
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).hermes;
    final s = Strings.of(context);
    return HermesPage(
      title: s.aboutScreenTitle,
      children: [
        // Identidad
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
          child: Row(
            children: [
              CustomPaint(
                key: const ValueKey('hconsole-about-beacon'),
                size: const Size.square(56),
                painter: _BeaconMark(colors.accentText),
              ),
              const SizedBox(width: HermesSpace.x4),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'hconsole',
                      style: HermesType.display.copyWith(
                        color: colors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    HermesStatusText(
                      label: 'v$_version',
                      meta: s.aboutReleaseStatus,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 14, 4, 0),
          child: Text(
            s.aboutTagline,
            style: HermesType.text.copyWith(color: colors.textSecondary),
          ),
        ),
        HermesSectionHeader(s.aboutSectionLegal),
        HermesListGroup(
          children: [
            HermesListRow(
              icon: Icons.description_outlined,
              title: s.aboutLicensesTitle,
              subtitle: s.aboutThirdParty,
              onTap: () => showLicensePage(
                context: context,
                applicationName: 'hconsole',
                applicationVersion: 'v$_version',
              ),
            ),
            HermesListRow(
              icon: Icons.fork_right_outlined,
              title: s.aboutBaseProject,
              subtitle: s.aboutAttributions,
              subtitleMaxLines: 3,
            ),
            HermesListRow(
              icon: Icons.visibility_off_outlined,
              iconColor: colors.success,
              title: s.aboutPrivacyTitle,
              subtitle: s.aboutPrivacyBody,
              subtitleMaxLines: 6,
            ),
          ],
        ),
        // Privacy note is bundled locally; the private repo cannot serve
        // recipients of a development APK without GitHub access.
        HermesSectionHeader(s.aboutSectionLinks),
        HermesListGroup(
          children: [
            HermesListRow(
              icon: Icons.language_outlined,
              title: s.aboutWebsiteTitle,
              subtitle: s.aboutWebsiteSub,
              trailing: Icon(
                Icons.open_in_new,
                size: 18,
                color: colors.textDisabled,
              ),
              onTap: () => _openLink(_websiteUrl),
            ),
            HermesListRow(
              icon: Icons.policy_outlined,
              title: s.aboutPrivacyPolicyTitle,
              subtitle: s.aboutPrivacyPolicySub,
              onTap: _openPrivacyNote,
            ),
          ],
        ),
        // Nota de compatibilidad
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 16, 6, 0),
          child: Text(
            s.aboutUnofficial,
            style: HermesType.support.copyWith(color: colors.textDisabled),
          ),
        ),
      ],
    );
  }
}

/// The two diagonal 2×2 blocks used by the Android Beacon mark.
class _BeaconMark extends CustomPainter {
  final Color color;

  const _BeaconMark(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final spacing = size.shortestSide * .156;
    final paint = Paint()..color = color;
    for (final start in [0, 2]) {
      for (var row = start; row < start + 2; row++) {
        for (var col = start; col < start + 2; col++) {
          canvas.drawCircle(
            Offset(
              size.width / 2 + (col - 1.5) * spacing,
              size.height / 2 + (row - 1.5) * spacing,
            ),
            spacing * .385,
            paint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(_BeaconMark oldDelegate) => color != oldDelegate.color;
}
