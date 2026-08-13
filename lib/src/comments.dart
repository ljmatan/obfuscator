import 'package:analyzer/dart/analysis/utilities.dart' as analyzer_utilities;
import 'package:analyzer/dart/ast/token.dart' as analyzer_token;
import 'package:obfuscator/src/edits.dart';

/// Comment prefixes which change how the code is analysed or formatted, and are
/// therefore preserved even when comments are stripped.
///
const _preservedCommentPrefixes = <String>{
  'ignore:',
  'ignore_for_file:',
  'dart format',
  'coverage:',
  '@dart',
};

/// Removes comments from Dart source code.
///
/// Documentation comments describe intent far more directly than identifiers do,
/// so leaving them in place would undo most of the renaming. Comments carrying
/// analyzer or formatter directives are preserved, as removing them changes how
/// the sources are diagnosed.
///
class CommentStripper {
  /// Whether the comment written as [lexeme] must be preserved.
  ///
  static bool _isPreserved(
    String lexeme,
  ) {
    final content = lexeme.replaceFirst(RegExp(r'^(///|//|/\*+)'), '').trimLeft();
    for (final prefix in _preservedCommentPrefixes) {
      if (content.startsWith(prefix)) return true;
    }
    // A shebang line has to stay the very first line of the file.
    return lexeme.startsWith('#!');
  }

  /// Returns [contents] with its comments removed.
  ///
  /// Returns the input unchanged if it cannot be parsed.
  ///
  static String strip(
    String contents,
  ) {
    final parsed = analyzer_utilities.parseString(
      content: contents,
      throwIfDiagnostics: false,
    );
    final removals = <({int offset, int end, bool isBlock})>[];
    for (
      analyzer_token.Token? token = parsed.unit.beginToken;
      token != null;
      token = token.type == analyzer_token.TokenType.EOF ? null : token.next
    ) {
      for (analyzer_token.Token? comment = token.precedingComments; comment != null; comment = comment.next) {
        final lexeme = comment.lexeme;
        if (_isPreserved(lexeme)) continue;
        removals.add(
          (
            offset: comment.offset,
            end: comment.offset + comment.length,
            isBlock: lexeme.startsWith('/*'),
          ),
        );
      }
    }
    return applySourceEdits(
      contents: contents,
      edits: <SourceEdit>[
        for (final removal in removals)
          SourceEdit(
            offset: removal.offset,
            end: removal.end,
            // A block comment may sit between two tokens, so a separator is left.
            replacement: removal.isBlock ? ' ' : '',
          ),
      ],
    );
  }

  /// Collapses the blank lines left behind by comment removal.
  ///
  /// Only used when formatting is disabled; the formatter normalises whitespace on
  /// its own.
  ///
  static String tidy(
    String contents,
  ) {
    final lines = contents.split('\n');
    final result = <String>[];
    for (final line in lines) {
      final trimmed = line.trimRight();
      if (trimmed.isEmpty) {
        if (result.isEmpty || result.last.isEmpty) continue;
        result.add('');
      } else {
        result.add(trimmed);
      }
    }
    while (result.isNotEmpty && result.last.isEmpty) {
      result.removeLast();
    }
    return '${result.join('\n')}\n';
  }
}
