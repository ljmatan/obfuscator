import 'dart:io' as dart_io;

import 'package:analyzer/dart/analysis/results.dart' as analyzer_results;
import 'package:analyzer/dart/ast/ast.dart' as analyzer_ast;
import 'package:analyzer/dart/ast/token.dart' as analyzer_token;
import 'package:analyzer/dart/ast/visitor.dart' as analyzer_visitor;
import 'package:analyzer/dart/element/element.dart' as analyzer_element;
import 'package:obfuscator/src/config.dart';
import 'package:path/path.dart' as path;
import 'package:obfuscator/src/declarations.dart';
import 'package:obfuscator/src/extensions.dart';
import 'package:obfuscator/src/references.dart';
import 'package:obfuscator/src/scope.dart';

/// Dart source code file reference.
///
class ObjectCollectorSource {
  /// Constructs a new reference of the object collector source [file].
  ///
  ObjectCollectorSource({
    required this.file,
    required this.resolvedUnitResult,
    required this.scope,
  });

  /// A reference to the source file on the file system.
  ///
  final dart_io.File file;

  /// The result of building a resolved AST for a source file.
  ///
  final analyzer_results.ResolvedUnitResult resolvedUnitResult;

  /// Treatment applied to the file by the run.
  ///
  final SourceScope scope;
}

/// Class implemented for collecting object declarations and their respective references.
///
/// Every analysed compilation unit is visited once. The visitor records a single
/// flat list of identifier occurrences, plus the subset of those occurrences which
/// declare something renameable — declarations decide *what* may be renamed, and
/// occurrences decide *where* the rewrite has to be applied.
///
class ObjectCollector {
  /// Generates a new instance of the object declaration collector.
  ///
  ObjectCollector({
    required Configuration configuration,
  }) : _configuration = configuration;

  /// Object defining the basic input options for the obfuscation service.
  ///
  final Configuration _configuration;

  /// Results of parsing the analysed Dart files.
  ///
  final objectCollectorSources = <ObjectCollectorSource>[];

  /// Renameable declarations discovered in the analysed sources.
  ///
  final declarations = <ObjectDeclaration>[];

  /// Every identifier occurrence discovered in the analysed sources.
  ///
  final references = <ObjectReference>[];

  /// Types declared by the analysed sources, used to form name groups along the
  /// type hierarchies they take part in.
  ///
  final declaredInterfaces = <analyzer_element.InterfaceElement>{};

  /// Executables declared by the analysed sources which accept named parameters.
  ///
  final declaredExecutables = <analyzer_element.ExecutableElement>{};

  /// Executables referenced as a value rather than invoked.
  ///
  /// A torn-off function is matched structurally against whatever function type it
  /// is assigned to, so its named parameters have to keep the names that type uses.
  ///
  final tornOffExecutables = <analyzer_element.ExecutableElement>{};

  /// For each file, the names every external library it imports without a prefix
  /// brings into scope, mapped to the library actually declaring each one.
  ///
  /// Two imports offering the same name are only ambiguous when they offer *different*
  /// declarations: Flutter re-exports much of `dart:ui`, and importing both is fine.
  /// Only the resolved element model tells those apart.
  ///
  final unprefixedExternalImports = <String, Map<String, Map<String, String>>>{};

  /// Top-level references into libraries outside the run.
  ///
  /// A merged output puts every library in one scope, where two imports declaring the
  /// same name become ambiguous. Qualifying such a reference needs to know which
  /// library it meant, which only the resolved element model can say.
  ///
  final externalTopLevelReferences = <ExternalReference>[];

  /// Names of external extensions, which cannot be hidden from an import.
  ///
  /// Hiding an extension would take away its implicit applicability, so an ambiguous
  /// extension name is left alone rather than disambiguated.
  ///
  final externalExtensionNames = <String>{};

  /// Pairs of elements which have to share one written identifier.
  ///
  /// A shorthand pattern field, `Foo(:final value)`, writes one token that is both the
  /// name of the field and the variable it binds, so the two cannot be renamed apart.
  ///
  final forcedUnions = <({analyzer_element.Element first, analyzer_element.Element second})>[];

  /// Groups of files which have to keep declaring the same identifiers.
  ///
  /// A conditional import or export selects one of several implementations of the
  /// same library at compile time. Analysis resolves a single branch, so the
  /// branches have no static relationship to each other, yet each one has to keep
  /// offering the identifiers its callers use.
  ///
  final conditionalDirectiveGroups = <Set<String>>[];

  /// Identifiers present in the analysed sources which are never renamed.
  ///
  /// The replacement name generator avoids these so that a generated identifier
  /// can never capture a name which stays in the sources.
  ///
  final retainedIdentifiers = <String>{};

  /// Every Dart file of the copied sources, in a stable order.
  ///
  /// The files are enumerated rather than taken from the analysis contexts: a project
  /// may exclude its generated sources from `analysis_options.yaml`, and a file
  /// excluded from linting is still compiled. Leaving such a file unrewritten while
  /// renaming what it declares elsewhere produces sources which do not compile.
  ///
  List<String> _dartFilesOfCopiedSources() {
    final filePaths = <String>[];
    void walk(
      dart_io.Directory directory,
    ) {
      for (final entity in directory.listSync(followLinks: false)) {
        final basename = path.basename(entity.path);
        if (entity is dart_io.Directory) {
          if (skippedDirectoryNames.contains(basename)) continue;
          if (_isForeignPackage(entity)) continue;
          walk(entity);
        } else if (entity is dart_io.File && basename.endsWith('.dart')) {
          filePaths.add(entity.path);
        }
      }
    }

    walk(_configuration.sourceDirectoriesCopy);
    return filePaths..sort();
  }

  /// Whether the directory is a package of its own which the run does not include.
  ///
  /// A vendored build tool sitting inside a package is nobody's dependency: it is
  /// never resolved, so its sources cannot be analysed and are left untouched.
  ///
  bool _isForeignPackage(
    dart_io.Directory directory,
  ) {
    if (!dart_io.File(path.join(directory.path, 'pubspec.yaml')).existsSync()) {
      return false;
    }
    final canonicalPath = path.canonicalize(directory.path);
    final owner = _configuration.scope.packageOfPath(canonicalPath);
    final isRunPackage = owner != null && path.canonicalize(owner.copyDirectory.path) == canonicalPath;
    if (!isRunPackage) {
      print(
        'Skipped ${path.relative(directory.path, from: _configuration.sourceDirectoriesCopy.path)}: '
        'a package which is not part of the run.',
      );
    }
    return !isRunPackage;
  }

  /// Collect and store source code information.
  ///
  Future<void> _collectSources() async {
    for (final filePath in _dartFilesOfCopiedSources()) {
      final scope = _configuration.scope.scopeOfPath(filePath);
      if (!scope.isFirstParty) continue;
      final analyzer_results.SomeResolvedUnitResult resolvedUnit;
      try {
        resolvedUnit = await _configuration.analysisContextCollection.contextFor(filePath).currentSession.getResolvedUnit(filePath);
      } catch (e) {
        // No context claims the file, so nothing can be resolved in it. Anything it
        // declares therefore keeps its name, and the file is left as written.
        print('No analysis context covers $filePath, leaving it as written.');
        continue;
      }
      if (resolvedUnit is! analyzer_results.ResolvedUnitResult) {
        print('Could not resolve $filePath, skipping.');
        continue;
      }
      objectCollectorSources.add(
        ObjectCollectorSource(
          file: dart_io.File(filePath),
          resolvedUnitResult: resolvedUnit,
          scope: scope,
        ),
      );
    }
  }

  /// Process source code information to extract any relevant data.
  ///
  void _visitUnits() {
    for (final source in objectCollectorSources) {
      final visitor = _SourceVisitor(
        collector: this,
        configuration: _configuration,
        source: source,
      );
      source.resolvedUnitResult.unit.accept(visitor);
    }
    if (declarations.isEmpty) {
      throw StateError(
        'No object declarations to obfuscate were found in the provided sources.',
      );
    }
  }

  /// Use the given `visitor` objects to visit all of the specified file contents.
  ///
  Future<void> processUnits() async {
    declarations.clear();
    references.clear();
    objectCollectorSources.clear();
    await _collectSources();
    print('Analysing ${objectCollectorSources.length} source file(s)...');
    _visitUnits();
    print(
      'Collected ${declarations.length} declaration(s) and '
      '${references.length} identifier occurrence(s).',
    );
    await _configuration.analysisContextCollection.dispose();
  }
}

/// Records identifier occurrences and renameable declarations for one compilation unit.
///
class _SourceVisitor extends analyzer_visitor.RecursiveAstVisitor<void> {
  _SourceVisitor({
    required ObjectCollector collector,
    required Configuration configuration,
    required ObjectCollectorSource source,
  }) : _collector = collector,
       _configuration = configuration,
       _source = source,
       _isCleartext = source.scope == SourceScope.cleartext;

  final ObjectCollector _collector;

  final Configuration _configuration;

  final ObjectCollectorSource _source;

  /// Whether the declarations of this unit keep their original identifiers.
  ///
  final bool _isCleartext;

  /// Identifiers of declarations enclosing the node currently being visited which
  /// carry a public API annotation.
  ///
  /// A type marked as public API keeps the identifiers of all of its members, which
  /// is what makes the annotation usable for enums whose constant names are
  /// persisted, or for classes reached through dynamic dispatch.
  ///
  int _enclosingPublicApiDepth = 0;

  /// Whether an occurrence of the given [name] is worth recording.
  ///
  bool _isRenameableName(
    String? name,
  ) {
    return name != null && name.isNotEmpty && name != '_' && name != 'new';
  }

  /// Records an occurrence of [element] written at [token].
  ///
  void _recordOccurrence({
    required analyzer_element.Element? element,
    required analyzer_token.Token? token,
  }) {
    if (element == null || token == null) return;
    final lexeme = token.lexeme;
    if (!_isRenameableName(lexeme)) return;
    // A variable shared by the branches of a logical-or pattern is a join of the
    // variables each branch declares. The body refers to the join, the branches
    // declare their own, and all of them are written with the same name.
    if (element is analyzer_element.JoinPatternVariableElement) {
      for (final variable in element.variables) {
        _collector.forcedUnions.add(
          (first: element, second: variable),
        );
      }
    }
    final canonical = element.canonicalElement;
    _collector.references.add(
      ObjectReference(
        filePath: _source.file.path,
        element: canonical,
        lexeme: lexeme,
        offset: token.offset,
      ),
    );
  }

  /// Whether the [node] carries an annotation named by the public API identifiers.
  ///
  bool _hasPublicApiAnnotation(
    analyzer_ast.AnnotatedNode node,
  ) {
    for (final annotation in node.metadata) {
      final annotationName = annotation.name.name;
      final simpleName = annotationName.split('.').last;
      if (_configuration.publicApiIdentifiers.contains(simpleName) || _configuration.publicApiIdentifiers.contains(annotationName)) {
        return true;
      }
    }
    return false;
  }

  /// Whether a declaration written as [lexeme] must keep its identifier.
  ///
  bool _isPinnedByName(
    String lexeme,
  ) {
    return _configuration.publicApiIdentifiers.contains(lexeme);
  }

  /// Records a renameable declaration of [element] written at [token].
  ///
  void _recordDeclaration({
    required analyzer_element.Element? element,
    required analyzer_token.Token? token,
    required DeclarationKind kind,
    required analyzer_ast.AnnotatedNode? annotatedNode,
    String? pinReason,
  }) {
    if (element == null || token == null) return;
    final lexeme = token.lexeme;
    if (!_isRenameableName(lexeme)) return;
    final resolvedPinReason =
        pinReason ??
        (_isCleartext
            ? 'declared in a cleartext location'
            : _enclosingPublicApiDepth > 0 || _isPinnedByName(lexeme) || (annotatedNode != null && _hasPublicApiAnnotation(annotatedNode))
            ? 'marked as public API'
            : null);
    _collector.declarations.add(
      ObjectDeclaration(
        filePath: _source.file.path,
        element: element.canonicalElement,
        kind: kind,
        lexeme: lexeme,
        offset: token.offset,
        pinReason: resolvedPinReason,
      ),
    );
    if (resolvedPinReason != null) {
      _collector.retainedIdentifiers.add(lexeme);
    }
    _recordOccurrence(
      element: element,
      token: token,
    );
  }

  /// Visits [node] with the public API annotation state of its enclosing declaration applied.
  ///
  /// Naming a type with the `--pub` argument keeps the identifiers of its members
  /// too, which is what makes the argument usable for an enum whose constant names
  /// are persisted or sent over the wire.
  ///
  void _withPublicApiScope({
    required analyzer_ast.AnnotatedNode node,
    required void Function() body,
    analyzer_token.Token? typeName,
  }) {
    final isPublicApi =
        _hasPublicApiAnnotation(node) || (typeName != null && _configuration.publicApiIdentifiers.contains(typeName.lexeme));
    if (isPublicApi) _enclosingPublicApiDepth++;
    try {
      body();
    } finally {
      if (isPublicApi) _enclosingPublicApiDepth--;
    }
  }

  // ---------------------------------------------------------------------------
  // Directives.
  // ---------------------------------------------------------------------------

  @override
  void visitImportDirective(
    analyzer_ast.ImportDirective node,
  ) {
    final importedLibrary = node.libraryImport?.importedLibrary;
    // An import prefix is renamed like any other declaration. It is visible only
    // within its own library, so renaming is always safe — and leaving it as written
    // would both name the package it points at and, once a merged output puts every
    // library in one scope, collide with any retained identifier of the same name.
    _recordDeclaration(
      element: node.prefix?.element,
      token: node.prefix?.token,
      kind: DeclarationKind.importPrefixDeclaration,
      annotatedNode: null,
    );
    _recordCombinators(
      library: importedLibrary,
      combinators: node.combinators,
    );
    _recordConditionalDirective(
      resolvedUri: node.libraryImport?.uri,
      configurations: node.configurations,
    );
    // Recorded here because the merger reparses without resolution.
    if (node.prefix == null && importedLibrary != null && node.configurations.isEmpty) {
      final uri = importedLibrary.uri.toString();
      if (!_configuration.scope.scopeOfLibraryUri(importedLibrary.uri).isFirstParty) {
        try {
          final declaringLibraries = <String, String>{};
          importedLibrary.exportNamespace.definedNames2.forEach(
            (name, element) {
              final declaring = element.library?.uri.toString();
              if (declaring == null) return;
              declaringLibraries[name] = declaring;
              if (element is analyzer_element.ExtensionElement) {
                _collector.externalExtensionNames.add(name);
              }
            },
          );
          (_collector.unprefixedExternalImports[_source.file.path] ??= <String, Map<String, String>>{})[uri] = declaringLibraries;
        } catch (e) {
          // A library whose namespace cannot be read simply is not compared.
        }
      }
    }
    super.visitImportDirective(node);
  }

  @override
  void visitExportDirective(
    analyzer_ast.ExportDirective node,
  ) {
    _recordCombinators(
      library: node.libraryExport?.exportedLibrary,
      combinators: node.combinators,
    );
    _recordConditionalDirective(
      resolvedUri: node.libraryExport?.uri,
      configurations: node.configurations,
    );
    super.visitExportDirective(node);
  }

  /// Records the branches of a conditional import or export directive.
  ///
  void _recordConditionalDirective({
    required analyzer_element.DirectiveUri? resolvedUri,
    required List<analyzer_ast.Configuration> configurations,
  }) {
    if (configurations.isEmpty) return;
    final filePaths = <String>{
      for (final uri in <analyzer_element.DirectiveUri?>[
        resolvedUri,
        for (final configuration in configurations) configuration.resolvedUri,
      ])
        if (uri is analyzer_element.DirectiveUriWithSource) uri.source.fullName,
    };
    // A branch resolving outside of the run cannot be renamed, and neither can the
    // ones it has to agree with, which the renamer works out from the group.
    if (filePaths.length > 1) {
      _collector.conditionalDirectiveGroups.add(filePaths);
    }
  }

  /// Records the identifiers listed by `show` and `hide` combinators.
  ///
  /// Combinator names are not resolved by the analyzer, so they are looked up in
  /// the export namespace of the target library.
  ///
  void _recordCombinators({
    required analyzer_element.LibraryElement? library,
    required List<analyzer_ast.Combinator> combinators,
  }) {
    if (library == null || combinators.isEmpty) return;
    if (!_configuration.scope.scopeOfLibraryUri(library.uri).isFirstParty) return;
    for (final combinator in combinators) {
      final names = switch (combinator) {
        analyzer_ast.ShowCombinator() => combinator.shownNames,
        analyzer_ast.HideCombinator() => combinator.hiddenNames,
      };
      for (final name in names) {
        _recordOccurrence(
          element: library.exportNamespace.get2(name.name),
          token: name.token,
        );
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Type declarations.
  // ---------------------------------------------------------------------------

  @override
  void visitClassDeclaration(
    analyzer_ast.ClassDeclaration node,
  ) {
    final element = node.declaredFragment?.element;
    if (element != null) _collector.declaredInterfaces.add(element);
    _recordDeclaration(
      element: element,
      token: node.namePart.typeName,
      kind: DeclarationKind.classDeclaration,
      annotatedNode: node,
    );
    _withPublicApiScope(
      node: node,
      typeName: node.namePart.typeName,
      body: () => super.visitClassDeclaration(node),
    );
  }

  @override
  void visitClassTypeAlias(
    analyzer_ast.ClassTypeAlias node,
  ) {
    final element = node.declaredFragment?.element;
    if (element != null) _collector.declaredInterfaces.add(element);
    _recordDeclaration(
      element: element,
      token: node.name,
      kind: DeclarationKind.classDeclaration,
      annotatedNode: node,
    );
    _withPublicApiScope(
      node: node,
      typeName: node.name,
      body: () => super.visitClassTypeAlias(node),
    );
  }

  @override
  void visitMixinDeclaration(
    analyzer_ast.MixinDeclaration node,
  ) {
    final element = node.declaredFragment?.element;
    if (element != null) _collector.declaredInterfaces.add(element);
    _recordDeclaration(
      element: element,
      token: node.name,
      kind: DeclarationKind.mixinDeclaration,
      annotatedNode: node,
    );
    _withPublicApiScope(
      node: node,
      typeName: node.name,
      body: () => super.visitMixinDeclaration(node),
    );
  }

  @override
  void visitEnumDeclaration(
    analyzer_ast.EnumDeclaration node,
  ) {
    final element = node.declaredFragment?.element;
    if (element != null) _collector.declaredInterfaces.add(element);
    _recordDeclaration(
      element: element,
      token: node.namePart.typeName,
      kind: DeclarationKind.enumDeclaration,
      annotatedNode: node,
    );
    _withPublicApiScope(
      node: node,
      typeName: node.namePart.typeName,
      body: () => super.visitEnumDeclaration(node),
    );
  }

  @override
  void visitExtensionDeclaration(
    analyzer_ast.ExtensionDeclaration node,
  ) {
    _recordDeclaration(
      element: node.declaredFragment?.element,
      token: node.name,
      kind: DeclarationKind.extensionDeclaration,
      annotatedNode: node,
    );
    _withPublicApiScope(
      node: node,
      typeName: node.name,
      body: () => super.visitExtensionDeclaration(node),
    );
  }

  @override
  void visitExtensionTypeDeclaration(
    analyzer_ast.ExtensionTypeDeclaration node,
  ) {
    final element = node.declaredFragment?.element;
    if (element != null) _collector.declaredInterfaces.add(element);
    _recordDeclaration(
      element: element,
      token: node.namePart.typeName,
      kind: DeclarationKind.extensionTypeDeclaration,
      annotatedNode: node,
    );
    _withPublicApiScope(
      node: node,
      typeName: node.namePart.typeName,
      body: () => super.visitExtensionTypeDeclaration(node),
    );
  }

  @override
  void visitFunctionTypeAlias(
    analyzer_ast.FunctionTypeAlias node,
  ) {
    _recordDeclaration(
      element: node.declaredFragment?.element,
      token: node.name,
      kind: DeclarationKind.typeAliasDeclaration,
      annotatedNode: node,
    );
    _withPublicApiScope(
      node: node,
      body: () => super.visitFunctionTypeAlias(node),
    );
  }

  @override
  void visitGenericTypeAlias(
    analyzer_ast.GenericTypeAlias node,
  ) {
    final fragment = node.declaredFragment;
    _recordDeclaration(
      element: fragment is analyzer_element.TypeAliasFragment ? fragment.element : null,
      token: node.name,
      kind: DeclarationKind.typeAliasDeclaration,
      annotatedNode: node,
    );
    _withPublicApiScope(
      node: node,
      body: () => super.visitGenericTypeAlias(node),
    );
  }

  // ---------------------------------------------------------------------------
  // Member declarations.
  // ---------------------------------------------------------------------------

  @override
  void visitConstructorDeclaration(
    analyzer_ast.ConstructorDeclaration node,
  ) {
    final element = node.declaredFragment?.element;
    if (element != null) _collector.declaredExecutables.add(element);
    // Only named constructors carry a renameable identifier; the unnamed one has
    // no name token at all, and `Foo.new` must keep resolving to it.
    _recordDeclaration(
      element: element,
      token: node.name,
      kind: DeclarationKind.constructorDeclaration,
      annotatedNode: node,
    );
    _withPublicApiScope(
      node: node,
      body: () => super.visitConstructorDeclaration(node),
    );
  }

  @override
  void visitMethodDeclaration(
    analyzer_ast.MethodDeclaration node,
  ) {
    final element = node.declaredFragment?.element;
    if (element is analyzer_element.ExecutableElement) {
      _collector.declaredExecutables.add(element);
    }
    // Operators keep their identifiers: the language resolves them by symbol.
    if (!node.isOperator) {
      _recordDeclaration(
        element: element,
        token: node.name,
        kind: DeclarationKind.methodDeclaration,
        annotatedNode: node,
      );
    }
    _withPublicApiScope(
      node: node,
      body: () => super.visitMethodDeclaration(node),
    );
  }

  @override
  void visitFunctionDeclaration(
    analyzer_ast.FunctionDeclaration node,
  ) {
    final element = node.declaredFragment?.element;
    if (element is analyzer_element.ExecutableElement) {
      _collector.declaredExecutables.add(element);
    }
    final isTopLevel = node.parent is analyzer_ast.CompilationUnit;
    if (isTopLevel) {
      _recordDeclaration(
        element: element,
        token: node.name,
        kind: DeclarationKind.functionDeclaration,
        annotatedNode: node,
      );
    } else if (_configuration.renameLocals) {
      _recordDeclaration(
        element: element,
        token: node.name,
        kind: DeclarationKind.localDeclaration,
        annotatedNode: node,
      );
    }
    _withPublicApiScope(
      node: node,
      body: () => super.visitFunctionDeclaration(node),
    );
  }

  @override
  void visitFieldDeclaration(
    analyzer_ast.FieldDeclaration node,
  ) {
    for (final variable in node.fields.variables) {
      _recordDeclaration(
        element: variable.declaredFragment?.element,
        token: variable.name,
        kind: DeclarationKind.fieldDeclaration,
        annotatedNode: node,
      );
    }
    _withPublicApiScope(
      node: node,
      body: () => super.visitFieldDeclaration(node),
    );
  }

  @override
  void visitTopLevelVariableDeclaration(
    analyzer_ast.TopLevelVariableDeclaration node,
  ) {
    for (final variable in node.variables.variables) {
      _recordDeclaration(
        element: variable.declaredFragment?.element,
        token: variable.name,
        kind: DeclarationKind.topLevelVariableDeclaration,
        annotatedNode: node,
      );
    }
    _withPublicApiScope(
      node: node,
      body: () => super.visitTopLevelVariableDeclaration(node),
    );
  }

  @override
  void visitEnumConstantDeclaration(
    analyzer_ast.EnumConstantDeclaration node,
  ) {
    _recordDeclaration(
      element: node.declaredFragment?.element,
      token: node.name,
      kind: DeclarationKind.enumConstantDeclaration,
      annotatedNode: node,
    );
    super.visitEnumConstantDeclaration(node);
  }

  // ---------------------------------------------------------------------------
  // Formal parameters and local declarations.
  // ---------------------------------------------------------------------------

  /// Whether the named parameters of the given [node] may be renamed.
  ///
  /// A named argument is bound by name, so a named parameter can only be renamed
  /// when every call reaching it is resolved statically to the declaration written
  /// here. That holds for methods, constructors, and top-level functions.
  ///
  /// It does not hold for the named parameters written as part of a function type —
  /// a `typedef`, a function-typed field, or a closure. Those names are matched
  /// structurally against any conforming function, including ones declared outside
  /// of the obfuscated sources, so they are kept as written.
  ///
  static bool _namedParametersAreRenameable(
    analyzer_ast.FormalParameterList node,
  ) {
    final parent = node.parent;
    if (parent is analyzer_ast.MethodDeclaration ||
        parent is analyzer_ast.ConstructorDeclaration ||
        parent is analyzer_ast.PrimaryConstructorDeclaration) {
      return true;
    }
    if (parent is analyzer_ast.FunctionExpression) {
      final grandparent = parent.parent;
      return grandparent is analyzer_ast.FunctionDeclaration && grandparent.parent is analyzer_ast.CompilationUnit;
    }
    return false;
  }

  @override
  void visitFormalParameterList(
    analyzer_ast.FormalParameterList node,
  ) {
    final namedParametersAreRenameable = _namedParametersAreRenameable(node);
    for (final parameter in node.parameters) {
      final element = parameter.declaredFragment?.element;
      final canonical = element?.canonicalElement;
      if (element == null || canonical == null) continue;
      // An initialising or super formal resolves onto the field or parameter it
      // forwards to, which is declared elsewhere; the identifier written here is
      // only an occurrence of that declaration.
      final isForwarding =
          canonical != element.baseElement ||
          parameter is analyzer_ast.FieldFormalParameter ||
          parameter is analyzer_ast.SuperFormalParameter;
      if (isForwarding) {
        _recordOccurrence(
          element: element,
          token: parameter.name,
        );
      } else if (parameter.isNamed) {
        _recordDeclaration(
          element: element,
          token: parameter.name,
          kind: DeclarationKind.namedParameterDeclaration,
          annotatedNode: parameter,
          pinReason: namedParametersAreRenameable ? null : 'a named parameter of a function type',
        );
      } else if (_configuration.renameLocals) {
        _recordDeclaration(
          element: element,
          token: parameter.name,
          kind: DeclarationKind.localDeclaration,
          annotatedNode: parameter,
        );
      }
    }
    super.visitFormalParameterList(node);
  }

  @override
  void visitVariableDeclaration(
    analyzer_ast.VariableDeclaration node,
  ) {
    // Fields and top-level variables are recorded by their enclosing declaration.
    if (_configuration.renameLocals) {
      final element = node.declaredFragment?.element;
      if (element is analyzer_element.LocalVariableElement) {
        _recordDeclaration(
          element: element,
          token: node.name,
          kind: DeclarationKind.localDeclaration,
          annotatedNode: node,
        );
      }
    }
    super.visitVariableDeclaration(node);
  }

  @override
  void visitDeclaredIdentifier(
    analyzer_ast.DeclaredIdentifier node,
  ) {
    if (_configuration.renameLocals) {
      _recordDeclaration(
        element: node.declaredFragment?.element,
        token: node.name,
        kind: DeclarationKind.localDeclaration,
        annotatedNode: node,
      );
    }
    super.visitDeclaredIdentifier(node);
  }

  @override
  void visitDeclaredVariablePattern(
    analyzer_ast.DeclaredVariablePattern node,
  ) {
    final parent = node.parent;
    // A shorthand pattern field declares its variable through the same token that
    // names the field, and is recorded by [visitPatternField] instead.
    if (parent is analyzer_ast.PatternField && _isShorthandPatternField(parent)) {
      super.visitDeclaredVariablePattern(node);
      return;
    }
    if (_configuration.renameLocals) {
      _recordDeclaration(
        element: node.declaredFragment?.element,
        token: node.name,
        kind: DeclarationKind.localDeclaration,
        annotatedNode: null,
      );
    }
    super.visitDeclaredVariablePattern(node);
  }

  @override
  void visitCatchClauseParameter(
    analyzer_ast.CatchClauseParameter node,
  ) {
    if (_configuration.renameLocals) {
      _recordDeclaration(
        element: node.declaredFragment?.element,
        token: node.name,
        kind: DeclarationKind.localDeclaration,
        annotatedNode: null,
      );
    }
    super.visitCatchClauseParameter(node);
  }

  // ---------------------------------------------------------------------------
  // References.
  // ---------------------------------------------------------------------------

  @override
  void visitSimpleIdentifier(
    analyzer_ast.SimpleIdentifier node,
  ) {
    _recordOccurrence(
      element: node.element,
      token: node.token,
    );
    final parent = node.parent;
    _recordExternalReference(
      element: node.element,
      token: node.token,
      // `p.Name` is already qualified, and a member is reached through its receiver.
      isQualified:
          (parent is analyzer_ast.PrefixedIdentifier && parent.identifier == node) ||
          (parent is analyzer_ast.PropertyAccess && parent.propertyName == node) ||
          (parent is analyzer_ast.MethodInvocation && parent.methodName == node && parent.target != null),
    );
    _recordTearOff(node);
    super.visitSimpleIdentifier(node);
  }

  /// Records an executable referenced as a value rather than invoked.
  ///
  void _recordTearOff(
    analyzer_ast.SimpleIdentifier node,
  ) {
    final element = node.element;
    if (element is! analyzer_element.ExecutableElement) return;
    final parent = node.parent;
    // `foo()`, `a.foo()` and `A.foo()` all reach the callee through a method
    // invocation; anything else uses the function as a value.
    if (parent is analyzer_ast.MethodInvocation && parent.methodName == node) return;
    // A documentation reference names the function without using it.
    for (analyzer_ast.AstNode? ancestor = parent; ancestor != null; ancestor = ancestor.parent) {
      if (ancestor is analyzer_ast.CommentReference) return;
      if (ancestor is analyzer_ast.Declaration) break;
    }
    _collector.tornOffExecutables.add(element.baseElement);
  }

  @override
  void visitImportPrefixReference(
    analyzer_ast.ImportPrefixReference node,
  ) {
    // The `p` of `p.SomeType`, which is a token rather than an identifier and so is
    // not reached through [visitSimpleIdentifier].
    _recordOccurrence(
      element: node.element,
      token: node.name,
    );
    super.visitImportPrefixReference(node);
  }

  @override
  void visitNamedType(
    analyzer_ast.NamedType node,
  ) {
    _recordOccurrence(
      element: node.element,
      token: node.name,
    );
    _recordExternalReference(
      element: node.element,
      token: node.name,
      isQualified: node.importPrefix != null,
    );
    super.visitNamedType(node);
  }

  /// Records a reference to a top-level declaration of a library outside the run.
  ///
  void _recordExternalReference({
    required analyzer_element.Element? element,
    required analyzer_token.Token? token,
    required bool isQualified,
  }) {
    if (element == null || token == null || isQualified) return;
    // Only what an import brings into scope can become ambiguous.
    if (element.enclosingElement is! analyzer_element.LibraryElement) return;
    final library = element.library;
    if (library == null) return;
    if (_configuration.scope.scopeOfLibraryUri(library.uri).isFirstParty) return;
    _collector.externalTopLevelReferences.add(
      ExternalReference(
        filePath: _source.file.path,
        offset: token.offset,
        lexeme: token.lexeme,
        declaringLibraryUri: library.uri.toString(),
      ),
    );
  }

  @override
  void visitNamedArgument(
    analyzer_ast.NamedArgument node,
  ) {
    _recordOccurrence(
      element: node.correspondingParameter,
      token: node.name,
    );
    super.visitNamedArgument(node);
  }

  /// Name token of the assignment target described by [expression], if it has one.
  ///
  analyzer_token.Token? _writeTargetToken(
    analyzer_ast.Expression expression,
  ) {
    return switch (expression) {
      analyzer_ast.SimpleIdentifier() => expression.token,
      analyzer_ast.PrefixedIdentifier() => expression.identifier.token,
      analyzer_ast.PropertyAccess() => expression.propertyName.token,
      _ => null,
    };
  }

  /// Records the target of an assignment, increment, or decrement.
  ///
  /// The analyzer resolves those targets onto the enclosing expression rather than
  /// the identifier, so `value++` and `value = 1` are not reachable through
  /// [visitSimpleIdentifier].
  ///
  void _recordWriteTarget({
    required analyzer_ast.CompoundAssignmentExpression node,
    required analyzer_ast.Expression target,
  }) {
    _recordOccurrence(
      element: node.writeElement ?? node.readElement,
      token: _writeTargetToken(target),
    );
  }

  @override
  void visitAssignmentExpression(
    analyzer_ast.AssignmentExpression node,
  ) {
    _recordWriteTarget(
      node: node,
      target: node.leftHandSide,
    );
    super.visitAssignmentExpression(node);
  }

  @override
  void visitPrefixExpression(
    analyzer_ast.PrefixExpression node,
  ) {
    _recordWriteTarget(
      node: node,
      target: node.operand,
    );
    super.visitPrefixExpression(node);
  }

  @override
  void visitPostfixExpression(
    analyzer_ast.PostfixExpression node,
  ) {
    _recordWriteTarget(
      node: node,
      target: node.operand,
    );
    super.visitPostfixExpression(node);
  }

  @override
  void visitAssignedVariablePattern(
    analyzer_ast.AssignedVariablePattern node,
  ) {
    _recordOccurrence(
      element: node.element,
      token: node.name,
    );
    super.visitAssignedVariablePattern(node);
  }

  @override
  void visitConstructorFieldInitializer(
    analyzer_ast.ConstructorFieldInitializer node,
  ) {
    _recordOccurrence(
      element: node.fieldName.element,
      token: node.fieldName.token,
    );
    super.visitConstructorFieldInitializer(node);
  }

  /// Whether the [node] is written in the shorthand form, `(:final value)`.
  ///
  /// The shorthand writes one token which is both the field name and the variable it
  /// binds, so the two cannot be renamed apart.
  ///
  static bool _isShorthandPatternField(
    analyzer_ast.PatternField node,
  ) {
    final fieldName = node.name;
    return fieldName != null && fieldName.name == null;
  }

  @override
  void visitPatternField(
    analyzer_ast.PatternField node,
  ) {
    final fieldName = node.name;
    if (fieldName != null) {
      if (_isShorthandPatternField(node)) {
        // The single token has to follow the field it destructures rather than be
        // renamed as the variable it also declares. For a record that means leaving it
        // alone, since the element behind a record field is not a declaration at all.
        final pattern = node.pattern;
        final field = node.element;
        if (pattern is analyzer_ast.DeclaredVariablePattern) {
          _recordOccurrence(
            element: field,
            token: pattern.name,
          );
          // The variable is referenced by that same name throughout the body, so it
          // has to be renamed along with the field rather than on its own.
          final variable = pattern.declaredFragment?.element;
          if (field != null && variable != null) {
            _collector.forcedUnions.add(
              (first: field, second: variable),
            );
          }
        }
      } else if (node.parent is! analyzer_ast.RecordPattern) {
        // A record's field names are part of its type, matched structurally against
        // every record of that shape, so they are left as written — an object pattern
        // names a real getter and is renamed with it.
        _recordOccurrence(
          element: node.element,
          token: fieldName.name,
        );
      }
    }
    super.visitPatternField(node);
  }
}
