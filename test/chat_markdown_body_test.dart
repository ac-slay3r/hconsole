import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/core/widgets/chat/chat_markdown_body.dart';
import 'package:hermes_android/core/widgets/chat/chat_message_selection_area.dart';
import 'package:hermes_android/core/widgets/markdown_table.dart';
import 'package:hermes_android/l10n/app_localizations.dart';

Widget _host(Widget child) => MaterialApp(
  localizationsDelegates: Strings.localizationsDelegates,
  supportedLocales: Strings.supportedLocales,
  locale: const Locale('es'),
  theme: AppTheme.hermesRedDark,
  home: Scaffold(
    body: SingleChildScrollView(child: SizedBox(width: 360, child: child)),
  ),
);

TextStyle? _leafStyle(WidgetTester tester, String leafText) {
  TextStyle? found;
  void visit(InlineSpan span, TextStyle? inherited) {
    if (span is! TextSpan || found != null) return;
    final effective = inherited == null
        ? span.style
        : inherited.merge(span.style);
    if ((span.text ?? '').contains(leafText)) {
      found = effective ?? const TextStyle();
      return;
    }
    for (final child in span.children ?? const <InlineSpan>[]) {
      visit(child, effective);
    }
  }

  for (final widget in tester.widgetList<RichText>(find.byType(RichText))) {
    visit(widget.text, null);
    if (found != null) break;
  }
  return found;
}

void main() {
  const markdown = '''
## Título

Texto con `inline` y un [enlace](https://example.com).

- uno
- dos

```python
print("hola")
```

| A | B |
| --- | --- |
| 1 | 2 |
''';

  testWidgets('ChatMarkdownBody pinta un String sin ActiveChat', (
    tester,
  ) async {
    await tester.pumpWidget(_host(const ChatMarkdownBody(data: markdown)));
    final colors = AppTheme.hermesRedDark.hermes;

    expect(_leafStyle(tester, 'Título')?.fontSize, 16.5);
    expect(_leafStyle(tester, 'inline')?.fontFamily, 'monospace');
    expect(_leafStyle(tester, 'enlace')?.color, colors.secondary);
    expect(find.text('•'), findsNWidgets(2));
    expect(find.text('python'), findsOneWidget);
    expect(find.byType(MarkdownTable), findsOneWidget);
    expect(find.byType(ChatMessageSelectionArea), findsOneWidget);
    expect(find.byType(SelectionArea), findsOneWidget);
  });

  testWidgets('ChatMarkdownBody en streaming no activa la selección', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(const ChatMarkdownBody(data: 'Hola **mundo', isStreaming: true)),
    );
    expect(find.byType(ChatMessageSelectionArea), findsOneWidget);
    expect(find.byType(SelectionArea), findsNothing);
    expect(find.textContaining('**'), findsNothing);
  });

  testWidgets('streaming keeps incomplete transport citations hidden', (
    tester,
  ) async {
    for (final part in [
      '\uE200',
      '\uE200cite\uE202turn',
      '\uE200cite\uE202turn0se',
      '\uE200cite\uE202turn0search0\uE202turn',
      '\uE200cite\uE202turn0search0\uE202turn1vi',
      '\uE200cite\uE202turn0search0\uE202turn1view1\uE201',
    ]) {
      await tester.pumpWidget(
        _host(ChatMarkdownBody(data: 'Evidence.$part', isStreaming: true)),
      );
      expect(find.text('Evidence.'), findsOneWidget, reason: part);
    }
  });

  testWidgets('ChatMarkdownBody delega los enlaces en onLinkTap', (
    tester,
  ) async {
    String? tapped;
    await tester.pumpWidget(
      _host(
        ChatMarkdownBody(
          data: '[abrir](https://example.com/x)',
          selectable: false,
          onLinkTap: (href) => tapped = href,
        ),
      ),
    );
    expect(find.byType(ChatMessageSelectionArea), findsNothing);
    await tester.tap(find.textContaining('abrir'));
    expect(tapped, 'https://example.com/x');
  });

  testWidgets('ChatMarkdownBody vacío no ocupa espacio', (tester) async {
    await tester.pumpWidget(_host(const ChatMarkdownBody(data: '   ')));
    expect(find.byType(ChatMarkdownBlock), findsNothing);
  });

  testWidgets('hides opaque citations in prose and tables, not code', (
    tester,
  ) async {
    const marker = '\uE200cite\uE202turn179432view1\uE202turn748208view3\uE201';
    String? tapped;
    await tester.pumpWidget(
      _host(
        ChatMarkdownBody(
          data:
              'Verified.$marker\n\n| Source |\n| --- |\n'
              '| [Evidence$marker](https://example.com/evidence) |\n\n'
              '`literal $marker`',
          selectable: false,
          onLinkTap: (href) => tapped = href,
        ),
      ),
    );
    expect(find.text('Verified.'), findsOneWidget);
    expect(find.text('Evidence'), findsOneWidget);
    await tester.tap(find.text('Evidence'));
    expect(tapped, 'https://example.com/evidence');
    expect(_leafStyle(tester, 'literal $marker')?.fontFamily, 'monospace');
  });
}
