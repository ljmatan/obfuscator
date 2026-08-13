import 'dart:io' as dart_io;

import 'package:analyzer/dart/analysis/utilities.dart' as analyzer_utilities;
import 'package:analyzer/dart/ast/ast.dart' as analyzer_ast;
import 'package:analyzer/dart/ast/token.dart' as analyzer_token;
import 'package:analyzer/dart/ast/visitor.dart' as analyzer_visitor;
import 'package:analyzer/dart/element/element.dart' as analyzer_element;
import 'package:obfuscator/src/collector.dart';
import 'package:obfuscator/src/config.dart';
import 'package:obfuscator/src/comments.dart';
import 'package:obfuscator/src/edits.dart';
import 'package:obfuscator/src/packages.dart';
import 'package:obfuscator/src/scope.dart';
import 'package:path/path.dart' as path;
import 'package:pubspec_parse/pubspec_parse.dart' as pubspec_parse;
import 'package:yaml/yaml.dart' as yaml;
import 'package:yaml_edit/yaml_edit.dart' as yaml_edit;

/// An external directive hoisted to the top of the merged library.
///
class _HoistedDirective {
  _HoistedDirective({
    required this.text,
    required this.uri,
    required this.prefix,
  });

  /// The directive, as written.
  ///
  final String text;

  /// The URI the directive points at.
  ///
  final String uri;

  /// The prefix the URI is imported under, if any.
  ///
  final String? prefix;
}

/// Records the qualifier ranges of references made through an import prefix.
///
/// Only the prefixes handed to it are recorded, and the element each reference
/// resolves to decides whether it is one of them — a local variable sharing a
/// prefix's name shadows it, and must not be mistaken for it.
///
class _PrefixQualifierCollector extends analyzer_visitor.RecursiveAstVisitor<void> {
  _PrefixQualifierCollector({
    required Set<analyzer_element.PrefixElement> prefixes,
    required List<SourceEdit> edits,
  }) : _prefixes = prefixes,
       _edits = edits;

  /// Prefixes whose qualifiers are to be removed.
  ///
  final Set<analyzer_element.PrefixElement> _prefixes;

  /// Collected removals, in the coordinates of the analysed contents.
  ///
  final List<SourceEdit> _edits;

  /// Records the removal of a qualifier spanning [offset] up to the end of [period].
  ///
  void _record({
    required analyzer_element.Element? element,
    required int offset,
    required analyzer_token.Token? period,
  }) {
    if (period == null) return;
    if (element is! analyzer_element.PrefixElement) return;
    if (!_prefixes.contains(element)) return;
    _edits.add(
      SourceEdit(offset: offset, end: period.end, replacement: ''),
    );
  }

  @override
  void visitPrefixedIdentifier(
    analyzer_ast.PrefixedIdentifier node,
  ) {
    _record(
      element: node.prefix.element,
      offset: node.prefix.offset,
      period: node.period,
    );
    super.visitPrefixedIdentifier(node);
  }

  @override
  void visitNamedType(
    analyzer_ast.NamedType node,
  ) {
    final importPrefix = node.importPrefix;
    if (importPrefix != null) {
      _record(
        element: importPrefix.element,
        offset: importPrefix.name.offset,
        period: importPrefix.period,
      );
    }
    super.visitNamedType(node);
  }

  @override
  void visitMethodInvocation(
    analyzer_ast.MethodInvocation node,
  ) {
    final target = node.target;
    if (target is analyzer_ast.SimpleIdentifier) {
      _record(
        element: target.element,
        offset: target.offset,
        period: node.operator,
      );
    }
    super.visitMethodInvocation(node);
  }
}

/// Merges the obfuscated libraries of a run into a single package.
///
/// The result is a library package holding every obfuscated declaration in one
/// `lib/merged.dart`. Two kinds of package stay out of it and import it instead:
///
/// - **Applications**, recognised by their `lib/main.dart`. An application selects
///   platform implementations through conditional imports, and only one branch of
///   such an import may be part of any one library.
/// - **Cleartext packages**, named with `--clear`. Their declarations were never
///   renamed, so they keep their own identity, assets and readability — which is how
///   a plugin is delivered as readable source over a merged, obfuscated framework.
///
class ProjectMerger {
  /// Merges the sources of the run described by [configuration].
  ///
  ProjectMerger({
    required Configuration configuration,
    required ObjectCollector collector,
    required Map<String, List<SourceEdit>> renameEdits,
  }) : _configuration = configuration,
       _collector = collector,
       _renameEdits = renameEdits;

  /// Object defining the basic input options for the obfuscation service.
  ///
  final Configuration _configuration;

  /// Property holding the value of the main object collector.
  ///
  final ObjectCollector _collector;

  /// Rename edits per file, in the coordinates of the analysed contents.
  ///
  final Map<String, List<SourceEdit>> _renameEdits;

  /// Identifier of the generated merged package.
  ///
  String get _mergeName {
    return _configuration.mergeName;
  }

  /// Packages whose sources are merged into a single library.
  ///
  /// Only obfuscated libraries are merged. A package kept readable with `--clear`
  /// stays a package of its own — its declarations were never renamed, so folding it
  /// into a shared scope could collide, and delivering it readable is the whole point
  /// of having asked for it.
  ///
  List<SourcePackage> get _libraryPackages {
    return _configuration.packages.where(
      (package) {
        return !_isApplication(package) && !package.isCleartext;
      },
    ).toList();
  }

  /// Packages kept beside the merged library rather than merged into it.
  ///
  /// Each keeps its own identity and assets, and has its references to the merged
  /// packages rewired onto the merged library.
  ///
  List<SourcePackage> get _retainedPackages {
    return _configuration.packages.where(
      (package) {
        return _isApplication(package) || package.isCleartext;
      },
    ).toList();
  }

  /// Whether the [package] is an application rather than a library.
  ///
  /// A `lib/main.dart` marks a Flutter application. Executables under `bin/` mark a
  /// command line one: pub resolves those by their path, and the merged library only
  /// ever holds what a package declares under `lib`. Folding such a package in would
  /// merge none of its sources and drop the rest, leaving a delivery with no entry
  /// point — so it is kept beside the merged library, obfuscated, importing it.
  ///
  bool _isApplication(
    SourcePackage package,
  ) {
    if (dart_io.File(path.join(package.copyDirectory.path, 'lib', 'main.dart')).existsSync()) {
      return true;
    }
    final binDirectory = dart_io.Directory(
      path.join(package.copyDirectory.path, 'bin'),
    );
    if (!binDirectory.existsSync()) return false;
    return binDirectory.listSync().any(
      (entity) {
        return entity is dart_io.File && entity.path.endsWith('.dart');
      },
    );
  }

  /// Directory the merged output is written to.
  ///
  late dart_io.Directory _mergedRoot;

  /// Directory of the generated merged package.
  ///
  late dart_io.Directory _mergedPackage;

  /// Files reached only through a conditional directive, which cannot be merged.
  ///
  /// Only one branch of a conditional directive is ever compiled, so the branches
  /// declare the same identifiers; merging them into one library would define each
  /// of those identifiers twice. The branches are copied beside the merged library
  /// instead, and the directive selecting between them is preserved.
  ///
  final _conditionalBranchFiles = <String>{};

  /// Basename each conditional branch file is copied under.
  ///
  final _conditionalBranchNames = <String, String>{};

  /// Resolves the conditional branch files of the library packages.
  ///
  void _resolveConditionalBranches() {
    for (final group in _collector.conditionalDirectiveGroups) {
      for (final filePath in group) {
        if (!_isLibrarySource(filePath)) continue;
        _conditionalBranchFiles.add(filePath);
        var basename = path.basename(filePath);
        if (_conditionalBranchNames.containsValue(basename)) {
          final package = _configuration.scope.packageOfPath(filePath);
          basename = '${package?.name ?? 'branch'}_$basename';
        }
        _conditionalBranchNames[filePath] = basename;
      }
    }
  }

  /// Copied file name of the conditional branch at [filePath], if it is one.
  ///
  String? _branchNameFor(
    String filePath,
  ) {
    final canonical = path.canonicalize(filePath);
    for (final entry in _conditionalBranchNames.entries) {
      if (path.canonicalize(entry.key) == canonical) return entry.value;
    }
    return null;
  }

  /// Whether the file at [filePath] belongs to the `lib` directory of a merged package.
  ///
  bool _isLibrarySource(
    String filePath,
  ) {
    final package = _configuration.scope.packageOfPath(path.canonicalize(filePath));
    if (package == null || _isApplication(package) || package.isCleartext) return false;
    return path.isWithin(
      path.join(package.copyDirectory.path, 'lib'),
      filePath,
    );
  }

  /// Whether the [uri] names one of the packages folded into the merged library.
  ///
  /// A URI naming a retained package is left alone: that package still exists in the
  /// merged output under its own name.
  ///
  bool _isMergedPackageUri(
    String uri,
  ) {
    if (!uri.startsWith('package:')) return false;
    final packageName = uri.substring('package:'.length).split('/').first;
    return _libraryPackages.any(
      (package) {
        return package.name == packageName;
      },
    );
  }

  /// Rewrites the package-qualified asset and font paths of [contents].
  ///
  /// An asset or font declared by a package is addressed as
  /// `packages/<package>/<path>`, and every such reference now resolves through the
  /// merged package instead.
  ///
  String _rewritePackageAssetPaths(
    String contents,
  ) {
    var result = contents;
    for (final package in _libraryPackages) {
      result = result.replaceAll('packages/${package.name}/', 'packages/$_mergeName/');
    }
    return result;
  }

  /// Whether the merge drops the [directive] rather than hoisting or preserving it.
  ///
  /// A directive naming a merged package, or one written relative to its own file,
  /// points at a library which ends up in the same file and so has nothing left to
  /// name. Everything else survives: `dart:` and external packages are hoisted, and a
  /// conditional directive is preserved with its branches beside the merged library.
  ///
  bool _mergeDropsDirective({
    required String? uri,
    required bool hasConfigurations,
  }) {
    if (uri == null || hasConfigurations) return false;
    if (uri.startsWith('dart:')) return false;
    if (uri.startsWith('package:')) return _isMergedPackageUri(uri);
    return true;
  }

  /// Edits removing the qualifier from references whose import the merge drops.
  ///
  /// An import of a merged package disappears, because the library it named is now
  /// part of the same file. Every reference written through its prefix has to lose
  /// that prefix with it: `model.RegisterDto` becomes `RegisterDto`, since no prefix
  /// declares it any more. Left alone, the merged library names a prefix which
  /// nothing declares.
  ///
  /// A prefix shared with an import which survives — the same name used for an
  /// external package — keeps both the prefix and its references.
  ///
  List<SourceEdit> _prefixQualifierEdits(
    analyzer_ast.CompilationUnit unit,
  ) {
    final dropped = <analyzer_element.PrefixElement>{};
    final kept = <analyzer_element.PrefixElement>{};
    for (final directive in unit.directives) {
      if (directive is! analyzer_ast.ImportDirective) continue;
      final element = directive.prefix?.element;
      if (element is! analyzer_element.PrefixElement) continue;
      final isDropped = _mergeDropsDirective(
        uri: directive.uri.stringValue,
        hasConfigurations: directive.configurations.isNotEmpty,
      );
      (isDropped ? dropped : kept).add(element);
    }
    for (final shared in dropped.intersection(kept)) {
      // The prefix has to stay for the import which survives, so the references it
      // made into the merged library cannot lose it. No rename repairs that.
      print(
        'Merged output: the prefix "${shared.name}" names both a merged library and one '
        'which is kept, so the references it makes into the merged library may not '
        'compile. Import them under a prefix of their own, or run without --merge.',
      );
    }
    final strippable = dropped.difference(kept);
    if (strippable.isEmpty) return const <SourceEdit>[];
    final edits = <SourceEdit>[];
    unit.accept(
      _PrefixQualifierCollector(prefixes: strippable, edits: edits),
    );
    return edits;
  }

  /// Returns [contents] with its directives removed, hoisting the external ones.
  ///
  /// Directive ranges come from the parsed syntax tree rather than per-line matching:
  /// an `import` carrying a prefix or an `export` carrying a configuration is
  /// routinely wrapped across lines, and dropping only its first line would leave
  /// the remainder behind as invalid text.
  ///
  String _stripDirectives({
    required String filePath,
    required String contents,
    required List<_HoistedDirective> hoisted,
    required List<String> preserved,
  }) {
    final analyzer_ast.CompilationUnit unit;
    try {
      unit = analyzer_utilities
          .parseString(
            content: contents,
            throwIfDiagnostics: false,
          )
          .unit;
    } catch (e) {
      print('Could not parse $filePath for merging, keeping it as written: $e');
      return contents;
    }
    var result = contents;
    // Removed back to front so that the earlier offsets stay valid.
    for (final directive in unit.directives.reversed) {
      if (directive is analyzer_ast.NamespaceDirective) {
        final uri = directive.uri.stringValue;
        final text = contents.substring(directive.beginToken.offset, directive.end);
        if (directive.configurations.isNotEmpty) {
          // The directive selects between platform implementations, so it is kept
          // and its branches are copied beside the merged library — under their own
          // file names, which the directive has to be pointed at.
          preserved.add(
            _rewriteConditionalUris(
              directive: directive,
              contents: contents,
              filePath: filePath,
            ),
          );
        } else if (uri != null && !_mergeDropsDirective(uri: uri, hasConfigurations: false)) {
          final prefix = directive is analyzer_ast.ImportDirective ? directive.prefix?.name : null;
          hoisted.add(
            _HoistedDirective(
              text: text,
              uri: uri,
              prefix: prefix,
            ),
          );
        }
        // A relative directive, or one naming a package of the run, points at a
        // library which is merged too, so it is simply dropped.
      }
      // Every directive leaves the body: `library`, `part`, `part of`, `import` and
      // `export` all belong to the file they were written in, not to the merge.
      result = result.substring(0, directive.beginToken.offset) + result.substring(directive.end);
    }
    return result;
  }

  /// Resolves a directive URI to the file it names inside the copied sources.
  ///
  /// The merger reparses the rewritten sources for syntax only, so the resolution the
  /// analyzer would provide is not available here — a `package:` URI is mapped
  /// through the run packages, and a relative one against the importing file.
  ///
  String? _resolveDirectiveUri({
    required String uri,
    required String fromFilePath,
  }) {
    if (uri.startsWith('dart:')) return null;
    if (uri.startsWith('package:')) {
      final segments = uri.substring('package:'.length).split('/');
      final package = _configuration.scope.packageNamed(segments.first);
      if (package == null) return null;
      return path.canonicalize(
        path.joinAll(<String>[package.copyDirectory.path, 'lib', ...segments.skip(1)]),
      );
    }
    return path.canonicalize(path.join(path.dirname(fromFilePath), uri));
  }

  /// Rewrites the URIs of a conditional directive to the copied branch file names.
  ///
  String _rewriteConditionalUris({
    required analyzer_ast.NamespaceDirective directive,
    required String contents,
    required String filePath,
  }) {
    final start = directive.beginToken.offset;
    var text = contents.substring(start, directive.end);
    final replacements = <({int offset, int end, String replacement})>[];
    void record(
      analyzer_ast.StringLiteral literal,
    ) {
      final uri = literal.stringValue;
      if (uri == null) return;
      final resolvedPath = _resolveDirectiveUri(uri: uri, fromFilePath: filePath);
      final copiedName = resolvedPath == null ? null : _branchNameFor(resolvedPath);
      if (copiedName == null) return;
      replacements.add(
        (
          offset: literal.offset - start,
          end: literal.end - start,
          replacement: "'$copiedName'",
        ),
      );
    }

    record(directive.uri);
    for (final configuration in directive.configurations) {
      record(configuration.uri);
    }
    return applySourceEdits(
      contents: text,
      edits: <SourceEdit>[
        for (final replacement in replacements)
          SourceEdit(
            offset: replacement.offset,
            end: replacement.end,
            replacement: replacement.replacement,
          ),
      ],
    );
  }

  /// Reports the identifiers two unprefixed imports of the merged library share.
  ///
  /// Separate libraries may each import a different package offering the same name;
  /// once they share one scope the name is ambiguous, and the analyzer resolves it to
  /// whichever import it sees fit. Nothing in the rename engine can repair that, so
  /// it is called out rather than left to surface as a compile error.
  ///
  /// Names declared by more than one imported library, mapped to a prefix per
  /// declaring library.
  ///
  final _ambiguousNames = <String, Map<String, String>>{};

  /// Prefixed imports the merged library needs in order to name them apart.
  ///
  final _disambiguatingImports = <String, String>{};

  /// Resolves the names two imported libraries both declare.
  ///
  /// Such a name is unambiguous while the libraries live in separate files and
  /// ambiguous once they share one. It is hidden from the unprefixed imports and every
  /// reference to it is qualified with a prefix for the library it meant, so the merged
  /// library says exactly what each file said. An ambiguous *extension* is left alone:
  /// hiding one would take away its implicit applicability.
  ///
  void _resolveAmbiguousImports() {
    // A name is ambiguous only when two imports offer *different* declarations of it:
    // Flutter re-exports much of `dart:ui`, and importing both is unambiguous.
    final declaringLibraries = <String, Set<String>>{};
    final providers = <String, String>{};
    _collector.unprefixedExternalImports.forEach(
      (filePath, imports) {
        if (!_isLibrarySource(filePath)) return;
        imports.forEach(
          (importedUri, names) {
            names.forEach(
              (name, declaringLibrary) {
                if (name.startsWith('_')) return;
                (declaringLibraries[name] ??= <String>{}).add(declaringLibrary);
                // The import that brought the declaration in is the one to prefix: the
                // declaring library itself may be a private implementation file.
                providers.putIfAbsent('$name|$declaringLibrary', () => importedUri);
              },
            );
          },
        );
      },
    );
    var nextPrefix = 0;
    final unresolved = <String>[];
    declaringLibraries.forEach(
      (name, libraries) {
        if (libraries.length < 2) return;
        if (_collector.externalExtensionNames.contains(name)) {
          unresolved.add(name);
          return;
        }
        final prefixes = <String, String>{};
        for (final library in libraries) {
          final importedUri = providers['$name|$library'];
          if (importedUri == null) continue;
          prefixes[library] = _disambiguatingImports.putIfAbsent(
            importedUri,
            () => '_obfuscated${nextPrefix++}',
          );
        }
        if (prefixes.length == libraries.length) {
          _ambiguousNames[name] = prefixes;
        } else {
          unresolved.add(name);
        }
      },
    );
    if (_ambiguousNames.isNotEmpty) {
      print(
        'Merged output: ${_ambiguousNames.length} identifier(s) are declared by more than '
        'one imported library; each reference to them is qualified with a prefix.',
      );
    }
    if (unresolved.isEmpty) return;
    final sorted = unresolved..sort();
    print(
      'Merged output: ${sorted.length} ambiguous identifier(s) could not be qualified, so '
      'the merged library may not compile — ${sorted.take(5).join(', ')}'
      '${sorted.length > 5 ? ', …' : ''}. Keep one of the packages using them readable '
      'with --clear, or run without --merge.',
    );
  }

  /// Qualification edits for one file, in the coordinates of its analysed contents.
  ///
  /// A name ambiguous across the merged libraries was unambiguous inside each file, so
  /// the library it meant there is whichever of that file's own imports declares it.
  ///
  List<SourceEdit> _qualificationEdits({
    required String filePath,
    required String contents,
  }) {
    if (_ambiguousNames.isEmpty) return const <SourceEdit>[];
    final edits = <SourceEdit>[];
    for (final reference in _collector.externalTopLevelReferences) {
      if (reference.filePath != filePath) continue;
      final prefix = _ambiguousNames[reference.lexeme]?[reference.declaringLibraryUri];
      if (prefix == null) continue;
      final end = reference.offset + reference.lexeme.length;
      if (end > contents.length || contents.substring(reference.offset, end) != reference.lexeme) {
        continue;
      }
      edits.add(
        SourceEdit(offset: reference.offset, end: end, replacement: '$prefix.${reference.lexeme}'),
      );
    }
    return edits;
  }

  /// Adds a `hide` clause for the ambiguous names an unprefixed import declares.
  ///
  String _withAmbiguousNamesHidden(
    _HoistedDirective directive,
  ) {
    if (directive.prefix != null || _ambiguousNames.isEmpty) return directive.text;
    final hidden = <String>{};
    _collector.unprefixedExternalImports.forEach(
      (filePath, imports) {
        final names = imports[directive.uri];
        if (names == null) return;
        for (final name in names.keys) {
          if (_ambiguousNames.containsKey(name)) hidden.add(name);
        }
      },
    );
    if (hidden.isEmpty) return directive.text;
    final sorted = hidden.toList()..sort();
    // The directive ends in a semicolon, which the clause goes in front of.
    return '${directive.text.substring(0, directive.text.length - 1)} hide ${sorted.join(', ')};';
  }

  /// Writes the merged library package.
  ///
  Future<void> _writeMergedPackage() async {
    final hoisted = <_HoistedDirective>[];
    final preserved = <String>[];
    final bodyBuffer = StringBuffer();

    for (final source in _collector.objectCollectorSources) {
      final filePath = source.file.path;
      if (!_isLibrarySource(filePath)) continue;
      if (_conditionalBranchFiles.contains(filePath)) continue;
      // Rewritten from the analysed contents rather than from the file on disk: the
      // renames and the qualifications have to be applied in one pass, and only the
      // analysed coordinates are shared by both.
      // A prefix the merge removes is deleted together with its qualifier, so the
      // rename recorded for that same token is superseded and has to make way for it.
      final prefixEdits = _prefixQualifierEdits(source.resolvedUnitResult.unit);
      final strippedOffsets = <int>{
        for (final edit in prefixEdits) edit.offset,
      };
      var contents = applySourceEdits(
        contents: source.resolvedUnitResult.content,
        edits: <SourceEdit>[
          ...?_renameEdits[filePath]?.where(
            (edit) {
              return !strippedOffsets.contains(edit.offset);
            },
          ),
          ..._qualificationEdits(filePath: filePath, contents: source.resolvedUnitResult.content),
          ...prefixEdits,
        ],
      );
      if (_configuration.stripComments && source.scope == SourceScope.obfuscated) {
        contents = CommentStripper.strip(contents);
      }
      bodyBuffer.writeln(
        _stripDirectives(
          filePath: filePath,
          contents: contents,
          hoisted: hoisted,
          preserved: preserved,
        ),
      );
      bodyBuffer.writeln();
    }

    // One directive per URI and prefix pair, so that repeated imports collapse.
    final seenDirectives = <String>{};
    final directiveBuffer = StringBuffer();
    final prefixUris = <String, String>{};
    for (final directive in hoisted) {
      if (!seenDirectives.add('${directive.uri}|${directive.prefix ?? ''}')) continue;
      final prefix = directive.prefix;
      if (prefix != null) {
        final existing = prefixUris[prefix];
        if (existing != null && existing != directive.uri) {
          print(
            'Merged output: the prefix "$prefix" is used for both $existing and '
            '${directive.uri}; the merged library keeps only the first.',
          );
          continue;
        }
        prefixUris[prefix] = directive.uri;
      }
      directiveBuffer.writeln(_withAmbiguousNamesHidden(directive));
    }
    _disambiguatingImports.forEach(
      (uri, prefix) {
        directiveBuffer.writeln("import '$uri' as $prefix;");
      },
    );
    for (final directive in preserved.toSet()) {
      directiveBuffer.writeln(directive);
    }

    var merged = '$directiveBuffer\n$bodyBuffer';
    merged = _rewritePackageAssetPaths(merged);
    merged = _consolidateIgnoreComments(merged);
    try {
      merged = _configuration.formatter.format(merged);
    } catch (e) {
      print('Could not format the merged output: $e');
    }

    final mergedFile = dart_io.File(
      path.join(_mergedPackage.path, 'lib', 'merged.dart'),
    );
    mergedFile.parent.createSync(recursive: true);
    await mergedFile.writeAsString(merged);

    // Copy the conditional branches beside the merged library, rewriting their own
    // references to the merged package.
    for (final entry in _conditionalBranchNames.entries) {
      var contents = await dart_io.File(entry.key).readAsString();
      contents = _rewriteRunPackageImports(contents);
      contents = _rewritePackageAssetPaths(contents);
      await dart_io.File(
        path.join(_mergedPackage.path, 'lib', entry.value),
      ).writeAsString(contents);
    }

    print(
      'Merged ${_libraryPackages.length} package(s) into '
      '${path.relative(mergedFile.path, from: _mergedRoot.path)} '
      '(${merged.split('\n').length} lines).',
    );
  }

  /// Merges an obfuscated application's own libraries into its entry point.
  ///
  /// An application is kept out of the merged library because it has to stay runnable,
  /// but its own sources are still a package of many files. Folding them into the file
  /// declaring `main` leaves the delivery as one readable-by-nobody entry point plus
  /// the merged library it imports.
  ///
  /// Skipped, with a reason, when the package declares no single entry point or uses a
  /// conditional directive: a conditional selects between files which cannot both be
  /// folded into one, and picking for the caller would change what gets compiled.
  ///
  Future<void> _mergeApplicationSources({
    required SourcePackage package,
    required dart_io.Directory destination,
  }) async {
    final sources = <dart_io.File>[];
    final testDirectory = path.join(destination.path, 'test');
    for (final entity in destination.listSync(recursive: true, followLinks: false)) {
      if (entity is! dart_io.File || !entity.path.endsWith('.dart')) continue;
      // Tests are not part of the program, and merging them would change what runs.
      if (path.isWithin(testDirectory, entity.path)) continue;
      sources.add(entity);
    }
    if (sources.length < 2) return;
    sources.sort((a, b) => a.path.compareTo(b.path));

    final contentsOf = <String, String>{
      for (final source in sources) source.path: source.readAsStringSync(),
    };

    final entryPoints = <String>[];
    for (final source in sources) {
      final analyzer_ast.CompilationUnit unit;
      try {
        unit = analyzer_utilities.parseString(content: contentsOf[source.path]!, throwIfDiagnostics: false).unit;
      } catch (e) {
        print('Merged output: could not parse ${path.basename(source.path)}, leaving ${package.name} unmerged.');
        return;
      }
      if (unit.directives.any((directive) => directive is analyzer_ast.NamespaceDirective && directive.configurations.isNotEmpty)) {
        print(
          'Merged output: ${package.name} selects a library with a conditional '
          'directive, so its own sources are kept as separate files.',
        );
        return;
      }
      final declaresMain = unit.declarations.any(
        (declaration) {
          return declaration is analyzer_ast.FunctionDeclaration && declaration.name.lexeme == 'main';
        },
      );
      if (declaresMain) entryPoints.add(source.path);
    }
    if (entryPoints.length != 1) {
      print(
        'Merged output: ${package.name} declares ${entryPoints.length} entry point(s), '
        'so its own sources are kept as separate files.',
      );
      return;
    }
    final entryPoint = entryPoints.single;

    // The entry point goes last, so `main` closes the file it is read from.
    final ordered = <String>[
      for (final source in sources)
        if (source.path != entryPoint) source.path,
      entryPoint,
    ];
    final hoisted = <_HoistedDirective>[];
    final preserved = <String>[];
    final bodyBuffer = StringBuffer();
    for (final filePath in ordered) {
      bodyBuffer.writeln(
        _stripDirectives(
          filePath: filePath,
          contents: contentsOf[filePath]!,
          hoisted: hoisted,
          preserved: preserved,
        ),
      );
      bodyBuffer.writeln();
    }

    final seenDirectives = <String>{};
    final directiveBuffer = StringBuffer();
    for (final directive in hoisted) {
      if (!seenDirectives.add('${directive.uri}|${directive.prefix ?? ''}')) continue;
      directiveBuffer.writeln(directive.text);
    }

    var merged = '$directiveBuffer\n$bodyBuffer';
    merged = _consolidateIgnoreComments(merged);
    try {
      merged = _configuration.formatter.format(merged);
    } catch (e) {
      print('Could not format the merged ${package.name} entry point: $e');
    }
    await dart_io.File(entryPoint).writeAsString(merged);

    // Anything still importing a file which was folded in — a test, typically — is
    // pointed at the entry point instead.
    final absorbed = <String>{
      for (final filePath in ordered)
        if (filePath != entryPoint) path.canonicalize(filePath),
    };
    for (final entity in destination.listSync(recursive: true, followLinks: false)) {
      if (entity is! dart_io.File || !entity.path.endsWith('.dart')) continue;
      if (path.canonicalize(entity.path) == path.canonicalize(entryPoint)) continue;
      if (absorbed.contains(path.canonicalize(entity.path))) continue;
      final original = entity.readAsStringSync();
      final rewritten = _repointAbsorbedImports(
        contents: original,
        fromFilePath: entity.path,
        absorbed: absorbed,
        entryPoint: entryPoint,
      );
      if (rewritten != original) entity.writeAsStringSync(rewritten);
    }

    for (final filePath in absorbed) {
      final file = dart_io.File(filePath);
      if (file.existsSync()) file.deleteSync();
    }
    _pruneEmptyDirectories(destination);

    print(
      'Merged ${absorbed.length + 1} source file(s) of ${package.name} into '
      '${path.relative(entryPoint, from: _mergedRoot.path)}.',
    );
  }

  /// Repoints relative directives naming an [absorbed] file at the [entryPoint].
  ///
  String _repointAbsorbedImports({
    required String contents,
    required String fromFilePath,
    required Set<String> absorbed,
    required String entryPoint,
  }) {
    final analyzer_ast.CompilationUnit unit;
    try {
      unit = analyzer_utilities.parseString(content: contents, throwIfDiagnostics: false).unit;
    } catch (e) {
      return contents;
    }
    final replacement = path.split(path.relative(entryPoint, from: path.dirname(fromFilePath))).join('/');
    final edits = <SourceEdit>[];
    final seen = <String>{};
    for (final directive in unit.directives) {
      if (directive is! analyzer_ast.NamespaceDirective) continue;
      final uri = directive.uri.stringValue;
      if (uri == null || uri.startsWith('dart:') || uri.startsWith('package:')) continue;
      final resolved = path.canonicalize(path.join(path.dirname(fromFilePath), uri));
      if (!absorbed.contains(resolved)) continue;
      // Two absorbed files collapse onto one URI, so the second directive goes.
      final keyword = directive is analyzer_ast.ExportDirective ? 'export' : 'import';
      final text = seen.add('$keyword|$replacement') ? "$keyword '$replacement';" : '';
      edits.add(
        SourceEdit(offset: directive.beginToken.offset, end: directive.end, replacement: text),
      );
    }
    return applySourceEdits(contents: contents, edits: edits);
  }

  /// Removes directories left empty by the merge.
  ///
  void _pruneEmptyDirectories(
    dart_io.Directory root,
  ) {
    for (final entity in root.listSync(recursive: true, followLinks: false).reversed) {
      if (entity is! dart_io.Directory) continue;
      try {
        if (entity.listSync().isEmpty) entity.deleteSync();
      } catch (e) {
        // A directory which cannot be read is left alone.
      }
    }
  }

  /// Consolidates the analyzer ignore comments of the merged library.
  ///
  /// A file-level `ignore_for_file` applies to a whole library, so once the sources
  /// share one file the directives of every merged file cover all of it. They are
  /// collected into a single directive at the top, and the per-line `ignore`
  /// comments they subsume are dropped — the analyzer reports those as redundant.
  ///
  static String _consolidateIgnoreComments(
    String contents,
  ) {
    final analyzer_ast.CompilationUnit unit;
    try {
      unit = analyzer_utilities
          .parseString(
            content: contents,
            throwIfDiagnostics: false,
          )
          .unit;
    } catch (e) {
      return contents;
    }

    /// Diagnostic names listed by an ignore comment, or `null` if it is not one.
    ///
    List<String>? namesOf(
      String lexeme,
      String keyword,
    ) {
      final match = RegExp('^//+\\s*$keyword\\s*:(.*)\$').firstMatch(lexeme);
      if (match == null) return null;
      return match.group(1)!.split(',').map((name) => name.trim()).where((name) => name.isNotEmpty).toList();
    }

    final fileWide = <String>{};
    final edits = <({int offset, int end, String replacement})>[];
    for (var token = unit.beginToken; ; token = token.next!) {
      for (analyzer_token.Token? comment = token.precedingComments; comment != null; comment = comment.next) {
        final lexeme = comment.lexeme;
        final fileWideNames = namesOf(lexeme, 'ignore_for_file');
        if (fileWideNames != null) {
          fileWide.addAll(fileWideNames);
          edits.add((offset: comment.offset, end: comment.offset + comment.length, replacement: ''));
        }
      }
      if (token.type == analyzer_token.TokenType.EOF) break;
    }
    for (var token = unit.beginToken; ; token = token.next!) {
      for (analyzer_token.Token? comment = token.precedingComments; comment != null; comment = comment.next) {
        final names = namesOf(comment.lexeme, 'ignore');
        if (names == null) continue;
        final remaining = names.where((name) => !fileWide.contains(name)).toList();
        if (remaining.length == names.length) continue;
        edits.add(
          (
            offset: comment.offset,
            end: comment.offset + comment.length,
            replacement: remaining.isEmpty ? '' : '// ignore: ${remaining.join(', ')}',
          ),
        );
      }
      if (token.type == analyzer_token.TokenType.EOF) break;
    }

    final result = applySourceEdits(
      contents: contents,
      edits: <SourceEdit>[
        for (final edit in edits) SourceEdit(offset: edit.offset, end: edit.end, replacement: edit.replacement),
      ],
    );
    if (fileWide.isEmpty) return result;
    final sorted = fileWide.toList()..sort();
    return '// ignore_for_file: ${sorted.join(', ')}\n$result';
  }

  /// Rewrites the imports of run packages to point at the merged library.
  ///
  String _rewriteRunPackageImports(
    String contents,
  ) {
    final analyzer_ast.CompilationUnit unit;
    try {
      unit = analyzer_utilities
          .parseString(
            content: contents,
            throwIfDiagnostics: false,
          )
          .unit;
    } catch (e) {
      return contents;
    }
    var result = contents;
    var alreadyImported = false;
    final alreadyImportedPrefixes = <String>{};
    for (final directive in unit.directives.reversed) {
      if (directive is! analyzer_ast.NamespaceDirective) continue;
      final uri = directive.uri.stringValue;
      if (uri == null || !_isMergedPackageUri(uri)) continue;
      final keyword = directive is analyzer_ast.ExportDirective ? 'export' : 'import';
      final prefix = directive is analyzer_ast.ImportDirective ? directive.prefix?.name : null;
      final String replacement;
      if (prefix != null) {
        // The prefix is a declaration of this library, and its references were
        // rewritten to match it. Repointing the import at the merged library without
        // it would leave every one of those references naming nothing. Importing the
        // same library twice under different prefixes is allowed, so one directive per
        // prefix is kept.
        replacement = alreadyImportedPrefixes.add(prefix) ? "import 'package:$_mergeName/merged.dart' as $prefix;" : '';
      } else {
        // Several barrels of the merged packages collapse onto one library, so only
        // the first unprefixed reference to it is kept.
        replacement = alreadyImported && keyword == 'import' ? '' : "$keyword 'package:$_mergeName/merged.dart';";
        if (keyword == 'import') alreadyImported = true;
      }
      result = result.substring(0, directive.beginToken.offset) + replacement + result.substring(directive.end);
    }
    return result;
  }

  /// Copies the asset and font files declared by the merged packages.
  ///
  /// Paths are preserved as declared, so the generated `pubspec.yaml` keeps naming
  /// them exactly as the original manifests did.
  ///
  void _copyDeclaredAssets() {
    final copied = <String, String>{};
    for (final package in _libraryPackages) {
      final flutterConfiguration = package.pubspec.flutter;
      if (flutterConfiguration == null) continue;
      final declaredPaths = <String>[];
      final assets = flutterConfiguration['assets'];
      if (assets is List) {
        declaredPaths.addAll(assets.map((asset) => '$asset'));
      }
      final fonts = flutterConfiguration['fonts'];
      if (fonts is List) {
        for (final family in fonts) {
          if (family is! Map) continue;
          final familyFonts = family['fonts'];
          if (familyFonts is! List) continue;
          for (final font in familyFonts) {
            if (font is Map && font['asset'] != null) {
              declaredPaths.add('${font['asset']}');
            }
          }
        }
      }
      for (final declaredPath in declaredPaths.toSet()) {
        final source = path.join(package.copyDirectory.path, declaredPath);
        final destination = path.join(_mergedPackage.path, declaredPath);
        final owner = copied[declaredPath];
        if (owner != null && owner != package.name) {
          print(
            'Merged output: both $owner and ${package.name} declare the asset path '
            '"$declaredPath"; the one from $owner is kept.',
          );
          continue;
        }
        copied[declaredPath] = package.name;
        // A declaration ending in a separator names a whole directory.
        if (declaredPath.endsWith('/') || dart_io.FileSystemEntity.isDirectorySync(source)) {
          final sourceDirectory = dart_io.Directory(source);
          if (!sourceDirectory.existsSync()) continue;
          for (final entity in sourceDirectory.listSync()) {
            if (entity is! dart_io.File) continue;
            final target = dart_io.File(
              path.join(destination, path.basename(entity.path)),
            );
            target.parent.createSync(recursive: true);
            entity.copySync(target.path);
          }
        } else {
          final sourceFile = dart_io.File(source);
          if (!sourceFile.existsSync()) {
            print('Merged output: the declared asset "$declaredPath" of ${package.name} does not exist.');
            continue;
          }
          final target = dart_io.File(destination);
          target.parent.createSync(recursive: true);
          sourceFile.copySync(target.path);
        }
      }
    }
    if (copied.isNotEmpty) {
      print('Copied ${copied.length} declared asset path(s) into the merged package.');
    }
  }

  /// Convert a [pubspec_parse.Dependency] object into
  /// a format suitable for the `yaml_edit` package.
  ///
  dynamic _dependencyToYamlNode(
    pubspec_parse.Dependency dependency,
  ) {
    if (dependency is pubspec_parse.HostedDependency) {
      return dependency.version.toString();
    }
    if (dependency is pubspec_parse.PathDependency) {
      return {
        'path': dependency.path,
      };
    }
    if (dependency is pubspec_parse.GitDependency) {
      return {
        'git': {
          'url': dependency.url.toString(),
          if (dependency.ref != null) 'ref': dependency.ref,
          if (dependency.path != null) 'path': dependency.path,
        },
      };
    }
    if (dependency is pubspec_parse.SdkDependency) {
      return {
        'sdk': dependency.sdk,
      };
    }
    return {}; // Fallback for other types.
  }

  /// Generates the `pubspec.yaml` file of the merged package.
  ///
  void _writeMergedPubspec() {
    final editor = yaml_edit.YamlEditor(
      <String>[
        'name: $_mergeName',
        'description: Obfuscated merge of ${_libraryPackages.length} package(s).',
        'version: 1.0.0',
        "publish_to: 'none'",
        '',
        'environment:',
        "  sdk: '>=3.10.0'",
        '',
        'dependencies:',
        '  flutter:',
        '    sdk: flutter',
        '',
        'flutter:',
        '  uses-material-design: true',
      ].join('\n'),
    );

    for (final package in _libraryPackages) {
      package.pubspec.dependencies.forEach(
        (name, dependency) {
          // The merged packages become one library, so their dependencies on each
          // other disappear.
          if (_configuration.sourcePackages.contains(name)) return;
          editor.update(
            ['dependencies', name],
            _dependencyToYamlNode(dependency),
          );
        },
      );
    }

    // Merge the `flutter` sections, e.g. asset and font declarations.
    final assets = <String>{};
    final fonts = <dynamic>[];
    for (final package in _libraryPackages) {
      final flutterConfiguration = package.pubspec.flutter;
      if (flutterConfiguration == null) continue;
      final declaredAssets = flutterConfiguration['assets'];
      if (declaredAssets is List) {
        assets.addAll(declaredAssets.map((asset) => '$asset'));
      }
      final declaredFonts = flutterConfiguration['fonts'];
      if (declaredFonts is List) {
        fonts.addAll(declaredFonts);
      }
    }
    if (assets.isNotEmpty) {
      editor.update(['flutter', 'assets'], assets.toList());
    }
    if (fonts.isNotEmpty) {
      editor.update(['flutter', 'fonts'], fonts);
    }
    // Any other `flutter` entry of a merged package is carried over as written —
    // notably `plugin`, which registers native implementations and would otherwise
    // be silently dropped along with the package that declared it.
    for (final package in _libraryPackages) {
      final flutterConfiguration = package.pubspec.flutter;
      if (flutterConfiguration == null) continue;
      for (final entry in flutterConfiguration.entries) {
        if (const <String>{'assets', 'fonts', 'uses-material-design'}.contains(entry.key)) continue;
        if (entry.value == null) continue;
        editor.update(['flutter', entry.key], entry.value);
      }
    }

    dart_io.File(
        path.join(_mergedPackage.path, 'pubspec.yaml'),
      )
      ..createSync(recursive: true)
      ..writeAsStringSync(
        editor.toString(),
      );

    // The merged package is generated, so there is no input file to carry over.
    writeDefaultGitignore(_mergedPackage);
  }

  /// Copies a package which is kept beside the merged library, rewiring it onto it.
  ///
  /// Retained packages are laid out flat and named after their package identifier, so
  /// a plugin and the application implementing it end up as siblings regardless of how
  /// they were nested in the input.
  ///
  Future<void> _writeRetainedPackage(
    SourcePackage package,
  ) async {
    final destination = dart_io.Directory(
      path.join(_mergedRoot.path, package.name),
    );
    copySourceDirectory(
      source: package.copyDirectory,
      destination: destination,
      skippedDirectoryNames: skippedDirectoryNames,
      // Every other package of the run is written on its own — a retained one beside
      // this directory, a merged one folded into the merged library. Copying it from
      // inside this package would deliver it a second time, under a name its manifest
      // also claims.
      skippedPaths: <String>{
        for (final other in _configuration.packages)
          if (other.name != package.name) path.canonicalize(other.copyDirectory.path),
      },
    );
    writeDefaultGitignore(destination);

    // Rewrite the sources onto the merged library.
    for (final entity in destination.listSync(recursive: true)) {
      if (entity is! dart_io.File || !entity.path.endsWith('.dart')) continue;
      var contents = entity.readAsStringSync();
      contents = _rewriteRunPackageImports(contents);
      contents = _rewritePackageAssetPaths(contents);
      entity.writeAsStringSync(contents);
    }

    // Repoint the dependencies: the merged packages collapse onto the merged
    // library, while the retained ones keep their own identity at a new location.
    final pubspecFile = dart_io.File(
      path.join(destination.path, 'pubspec.yaml'),
    );
    final editor = yaml_edit.YamlEditor(pubspecFile.readAsStringSync());
    final document = yaml.loadYaml(pubspecFile.readAsStringSync());
    var dependsOnMergedLibrary = false;
    for (final section in const <String>['dependencies', 'dev_dependencies', 'dependency_overrides']) {
      if (document is! yaml.YamlMap) break;
      final declared = document[section];
      if (declared is! yaml.YamlMap) continue;
      for (final name in declared.keys.toList()) {
        if (!_configuration.sourcePackages.contains('$name')) continue;
        final retained = _retainedPackages.where(
          (candidate) {
            return candidate.name == '$name';
          },
        ).firstOrNull;
        if (retained == null) {
          editor.remove([section, '$name']);
          if (section == 'dependencies') dependsOnMergedLibrary = true;
        } else {
          editor.update(
            [section, '$name', 'path'],
            path
                .split(
                  path.relative(
                    path.join(_mergedRoot.path, retained.name),
                    from: destination.path,
                  ),
                )
                .join('/'),
          );
        }
      }
    }
    // Only a package which actually referenced the merged sources depends on them.
    if (dependsOnMergedLibrary) {
      editor.update(
        ['dependencies', _mergeName],
        {
          'path': path.split(path.relative(_mergedPackage.path, from: destination.path)).join('/'),
        },
      );
    }
    // The merged output is resolved package by package, never as a workspace.
    if (document is yaml.YamlMap && document.containsKey('resolution')) {
      editor.remove(['resolution']);
    }
    pubspecFile.writeAsStringSync(editor.toString());
    print(
      'Wrote ${package.name} (${package.isCleartext ? 'cleartext' : 'application'}) '
      'to ${path.relative(destination.path, from: _mergedRoot.path)}.',
    );

    // A cleartext package is delivered readable, so its files stay as written. An
    // obfuscated application has no such reason to remain many files.
    if (!package.isCleartext) {
      await _mergeApplicationSources(
        package: package,
        destination: destination,
      );
    }
  }

  /// Outputs the merged library package, and the applications depending on it.
  ///
  Future<void> generateMergedProject() async {
    _mergedRoot = dart_io.Directory(
      path.join(_configuration.outputDirectory.path, 'merged'),
    )..createSync(recursive: true);
    _mergedPackage = dart_io.Directory(
      path.join(_mergedRoot.path, _mergeName),
    )..createSync(recursive: true);

    if (_libraryPackages.isEmpty) {
      print('No library packages to merge: every package of the run declares lib/main.dart.');
      return;
    }

    _resolveConditionalBranches();
    _resolveAmbiguousImports();
    await _writeMergedPackage();
    _writeMergedPubspec();
    _copyDeclaredAssets();
    for (final package in _retainedPackages) {
      await _writeRetainedPackage(package);
    }

    if (_configuration.runPubGet) {
      for (final directory in <String>[
        _mergedPackage.path,
        for (final package in _retainedPackages) path.join(_mergedRoot.path, package.name),
      ]) {
        final result = await dart_io.Process.run(
          'flutter',
          const ['pub', 'get'],
          workingDirectory: directory,
        );
        if (result.exitCode != 0) {
          print('"flutter pub get" failed in $directory:\n${result.stdout}\n${result.stderr}');
        }
      }
    }
    // The merged root holds the packages side by side and is where a delivery is
    // committed from, so it carries rules of its own as well as each package having
    // them. Resolution happens per package here, but a build still writes below it.
    writeDefaultGitignore(_mergedRoot);

    print('Merged output written to ${_mergedRoot.path}.');
  }
}
