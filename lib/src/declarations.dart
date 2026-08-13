import 'package:analyzer/dart/element/element.dart' as analyzer_element;

/// Category of a renameable source declaration.
///
/// The category decides the shape of the generated replacement identifier, and
/// which declarations may be renamed at all.
///
enum DeclarationKind {
  /// A class declaration.
  ///
  classDeclaration(isTypeLike: true),

  /// A mixin declaration.
  ///
  mixinDeclaration(isTypeLike: true),

  /// An enum declaration.
  ///
  enumDeclaration(isTypeLike: true),

  /// An extension declaration.
  ///
  extensionDeclaration(isTypeLike: true),

  /// An extension type declaration.
  ///
  extensionTypeDeclaration(isTypeLike: true),

  /// A `typedef` declaration.
  ///
  typeAliasDeclaration(isTypeLike: true),

  /// A named constructor declaration.
  ///
  constructorDeclaration(isTypeLike: false),

  /// An instance or static method, getter, or setter declaration.
  ///
  methodDeclaration(isTypeLike: false),

  /// A top-level function, getter, or setter declaration.
  ///
  functionDeclaration(isTypeLike: false),

  /// An instance or static field declaration.
  ///
  fieldDeclaration(isTypeLike: false),

  /// A top-level variable declaration.
  ///
  topLevelVariableDeclaration(isTypeLike: false),

  /// An enum constant declaration.
  ///
  enumConstantDeclaration(isTypeLike: false),

  /// A named formal parameter declaration.
  ///
  namedParameterDeclaration(isTypeLike: false),

  /// A local variable, local function, or positional formal parameter declaration.
  ///
  localDeclaration(isTypeLike: false),

  /// An import prefix declaration.
  ///
  importPrefixDeclaration(isTypeLike: false);

  /// Defines a declaration category.
  ///
  const DeclarationKind({
    required this.isTypeLike,
  });

  /// Whether the declaration names a type, and therefore takes an upper camel case
  /// replacement identifier.
  ///
  final bool isTypeLike;
}

/// A renameable declaration discovered in the copied sources.
///
class ObjectDeclaration {
  /// Records a declaration of [element], written as [lexeme] at [offset] of [filePath].
  ///
  ObjectDeclaration({
    required this.filePath,
    required this.element,
    required this.kind,
    required this.lexeme,
    required this.offset,
    required this.pinReason,
  });

  /// Path of the file holding the declaration.
  ///
  final String filePath;

  /// Semantic model of the declared object, canonicalised by the collector.
  ///
  final analyzer_element.Element element;

  /// Category of the declaration.
  ///
  final DeclarationKind kind;

  /// The declared identifier, as written in the sources.
  ///
  final String lexeme;

  /// Offset from the beginning of the file to the first character of the identifier.
  ///
  final int offset;

  /// Why the declaration keeps its original identifier, or `null` if it may be renamed.
  ///
  final String? pinReason;

  /// Whether the declaration must keep its original identifier.
  ///
  bool get isPinned {
    return pinReason != null;
  }

  @override
  String toString() {
    return '$lexeme (${kind.name}) at $filePath:$offset';
  }
}
