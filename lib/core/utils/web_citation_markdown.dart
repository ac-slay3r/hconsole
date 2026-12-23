import 'package:markdown/markdown.dart' as md;

const _id = r'\uE202?turn\d+(?:search|view)\d+';
const _wrapped =
    r'(?:\uE200(?:cite)?|cite(?=\uE202))'
    '(?:$_id)+'
    r'\uE201?';
const _bare = r'(?<![\w-])cite(?:turn\d+(?:search|view)\d+)+(?![\w-])';
const _partialHead = r'(?:\uE200(?:c(?:i(?:t(?:e)?)?)?)?|cite(?=\uE202))';
// Sentence and closing punctuation can remain outside a citation/URL on
// any locale. This lookahead does not consume the punctuation itself.
const _trailingPunctuation = r'''[.,;:!?*_~)\]}>”’»…"'、。，．；：！？）］｝〉》」』】〕〗〙〛]*''';
// Until the next token arrives, a suffix can be any prefix of an ID. Only
// hold it when introduced by a private-use delimiter and at a line's end.
final _partialKind =
    '${_prefixPattern('search', r'\d*')}|${_prefixPattern('view', r'\d*')}';
final _partial =
    '$_partialHead(?:$_id)*'
    r'\uE202?'
    '${_prefixPattern('turn', '(?:\\d+(?:$_partialKind))?')}'
    '(?=$_trailingPunctuation\$)';
final _candidate = RegExp('$_wrapped|$_bare');
final _streamingCandidate = RegExp('$_partial|$_wrapped|$_bare');

String _prefixPattern(String word, String tail) {
  for (var i = word.length - 1; i >= 0; i--) {
    tail = '(?:${word[i]}$tail)?';
  }
  return tail;
}

bool hasWebCitationMarker(String text, {bool allowPartial = false}) =>
    (allowPartial ? _streamingCandidate : _candidate).hasMatch(text);

/// Handle opaque citation tokens as Markdown syntax, not as a global text
/// replacement. The parser still owns links, code, and reference definitions.
List<md.InlineSyntax> webCitationSyntaxes(
  String text, {
  bool streaming = false,
}) => hasWebCitationMarker(text, allowPartial: streaming)
    ? [
        _LiteralCitationMathSyntax(),
        _CitedAutolinkSyntax(streaming: streaming),
        _WebCitationSyntax(streaming: streaming),
      ]
    : const [];

final class _WebCitationSyntax extends md.InlineSyntax {
  _WebCitationSyntax({required bool streaming})
    : super(streaming ? '$_partial|$_wrapped|$_bare' : '$_wrapped|$_bare');

  @override
  bool onMatch(md.InlineParser parser, Match match) => true;
}

final class _CitedAutolinkSyntax extends md.AutolinkExtensionSyntax {
  static const _completeSuffix = '(?:$_wrapped)+(?=$_trailingPunctuation\$)';
  static final _suffix = RegExp(_completeSuffix);
  static final _streamingSuffix = RegExp(
    '(?:$_wrapped)*$_partial|$_completeSuffix',
  );
  final bool streaming;

  _CitedAutolinkSyntax({required this.streaming});

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final url = match[0]!;
    final citation = (streaming ? _streamingSuffix : _suffix).firstMatch(url);
    if (match[1] == null || citation == null) {
      return super.onMatch(parser, match);
    }

    // GFM's bare URL matcher can absorb trailing private-use characters.
    // Reparse the clean prefix so that normal GFM punctuation and URL rules
    // still apply. Explicit Markdown destinations are not handled here.
    final prefix = url.substring(0, citation.start);
    final parsed = md.Document(
      extensionSet: md.ExtensionSet.gitHubFlavored,
      encodeHtml: parser.encodeHtml,
    ).parseInline(prefix);
    for (final node in parsed) {
      parser.addNode(node);
    }
    parser.consume(citation.end);
    return true;
  }
}

final class _LiteralCitationMathSyntax extends md.InlineSyntax {
  _LiteralCitationMathSyntax()
    : super(
        r'\\\([^\n]*?\\\)|\\\[[\s\S]*?\\\]|\$\$[\s\S]*?\$\$|\$(?![\d\s$])[^\n$]+?\$(?![\d$])',
      );

  @override
  bool tryMatch(md.InlineParser parser, [int? startMatchPos]) {
    final match = pattern.matchAsPrefix(
      parser.source,
      startMatchPos ?? parser.pos,
    );
    if (match == null || !_candidate.hasMatch(match[0]!)) return false;
    return super.tryMatch(parser, startMatchPos);
  }

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    parser.addNode(md.Text(match[0]!));
    return true;
  }
}
