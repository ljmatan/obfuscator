import 'package:analyzer/dart/element/element.dart' as analyzer_element;

/// A single written occurrence of an identifier which resolves to a semantic element.
///
/// Both declarations and references produce occurrences: rewriting an identifier
/// means replacing the text of every occurrence resolving to the same element.
///
class ObjectReference {
  /// Records an occurrence of [element], written as [lexeme] at [offset] of [filePath].
  ///
  ObjectReference({
    required this.filePath,
    required this.element,
    required this.lexeme,
    required this.offset,
  });

  /// Path of the file containing the relevant occurrence.
  ///
  final String filePath;

  /// Semantic model of the referenced object, canonicalised by the collector.
  ///
  final analyzer_element.Element element;

  /// The identifier, as written in the sources.
  ///
  /// Recorded so that the rewrite can be verified against the file contents
  /// before anything is replaced.
  ///
  final String lexeme;

  /// Offset from the beginning of the file to the first character of the identifier.
  ///
  final int offset;

  /// Character count of the written identifier.
  ///
  int get length {
    return lexeme.length;
  }

  @override
  String toString() {
    return '$lexeme at $filePath:$offset';
  }
}

/// A reference to a top-level declaration of a library outside the run.
///
/// Recorded in the coordinates of the analysed contents, so that it can be applied
/// alongside the renames rather than against an already-rewritten file.
///
class ExternalReference {
  /// Records a reference to [lexeme] at [offset] of [filePath].
  ///
  ExternalReference({
    required this.filePath,
    required this.offset,
    required this.lexeme,
    required this.declaringLibraryUri,
  });

  /// Path of the file holding the reference.
  ///
  final String filePath;

  /// Offset of the identifier within the file.
  ///
  final int offset;

  /// The identifier, as written.
  ///
  final String lexeme;

  /// URI of the library declaring what the reference resolves to.
  ///
  final String declaringLibraryUri;
}
