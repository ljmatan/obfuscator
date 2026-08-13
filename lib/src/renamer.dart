import 'dart:math' as dart_math;

import 'package:analyzer/dart/element/element.dart' as analyzer_element;
import 'package:obfuscator/src/collector.dart';
import 'package:obfuscator/src/config.dart';
import 'package:obfuscator/src/declarations.dart';
import 'package:obfuscator/src/extensions.dart';

/// Contextual and built-in language keywords.
///
/// Referenced in order to avoid disallowed replacement identifiers.
///
const _reservedKeywords = <String>{
  'abstract', 'as', 'assert', 'async', 'await', 'base', 'break', 'case', 'catch', 'class', 'const', //
  'continue', 'covariant', 'default', 'deferred', 'do', 'dynamic', 'else', 'enum', 'export', 'extends',
  'extension', 'external', 'factory', 'false', 'final', 'finally', 'for', 'Function', 'get', 'hide',
  'if', 'implements', 'import', 'in', 'interface', 'is', 'late', 'library', 'mixin', 'new', 'null',
  'of', 'on', 'operator', 'part', 'required', 'rethrow', 'return', 'sealed', 'set', 'show', 'static',
  'super', 'switch', 'sync', 'this', 'throw', 'true', 'try', 'type', 'typedef', 'var', 'void', 'when',
  'while', 'with', 'yield',
};

/// A set of declarations which are required to share one written identifier.
///
/// Overriding, implementing, and forwarding all constrain names to match: a
/// method and the interface member it implements, a field and its accessors, or an
/// initialising formal and the field behind it. Renaming any of them means
/// renaming all of them, and a single member outside the obfuscation scope pins
/// the whole set to its original identifier.
///
class RenameGroup {
  /// Defines a group identified by the union-find [rootKey].
  ///
  RenameGroup({
    required this.rootKey,
  });

  /// Canonical identity of the group.
  ///
  final String rootKey;

  /// Identity of every declaration taking part in the group.
  ///
  final memberKeys = <String>{};

  /// The written identifier shared by the group members.
  ///
  String? originalName;

  /// Category of the declaration, deciding the shape of the replacement identifier.
  ///
  DeclarationKind? kind;

  /// Why the group keeps its original identifier, or `null` if it is renamed.
  ///
  String? pinReason;

  /// Replacement identifier assigned to the group, or `null` if it is not renamed.
  ///
  String? replacementName;

  /// Whether the group keeps its original identifier.
  ///
  bool get isPinned {
    return pinReason != null;
  }
}

/// Assigns replacement identifiers to the declarations collected from the sources.
///
/// The analyzer may hand out several semantic models for one written identifier, so
/// every element is first reduced to a canonical identity string derived from the
/// file and offset of its declaration. That identity is stable across the separate
/// analysis contexts the analyzer creates for each package, which instance identity
/// is not.
///
class Renamer {
  /// Creates a renamer for the declarations gathered by the [collector].
  ///
  Renamer({
    required Configuration configuration,
    required ObjectCollector collector,
  }) : _configuration = configuration,
       _collector = collector,
       _random = configuration.seed == null ? dart_math.Random() : dart_math.Random(configuration.seed);

  /// Object defining the basic input options for the obfuscation service.
  ///
  final Configuration _configuration;

  /// Property holding the value of the main object collector.
  ///
  final ObjectCollector _collector;

  /// Replacement identifier generator.
  ///
  final dart_math.Random _random;

  /// Memoised canonical identities, keyed by element instance.
  ///
  final _elementKeys = <analyzer_element.Element, String>{};

  /// Elements observed for each canonical identity.
  ///
  final _keyElements = <String, analyzer_element.Element>{};

  /// Union-find parent links between canonical identities.
  ///
  final _parents = <String, String>{};

  /// Declarations recorded for each canonical identity.
  ///
  final _declarations = <String, ObjectDeclaration>{};

  /// Canonical identities which must keep their original identifier, and why.
  ///
  final _directPins = <String, String>{};

  /// Resolved rename groups, keyed by their union-find root.
  ///
  final groups = <String, RenameGroup>{};

  /// Identities which could not be made stable across analysis contexts.
  ///
  /// The groups they take part in are kept as written: a rename that only some of
  /// the analysed packages agree on would produce sources which do not compile.
  ///
  final _unstableKeys = <String>{};

  /// Canonical identity of an [element], stable across analysis contexts.
  ///
  /// The analyzer creates one context per package resolution, and a package reached
  /// as a dependency of another context is linked from a summary rather than from its
  /// sources — its elements carry neither a file path nor a name offset. Identity is
  /// therefore built from the library URI and the chain of enclosing names, which
  /// every context agrees on.
  ///
  /// Locally scoped elements are exempt: two variables of the same name in different
  /// blocks of one function share a qualified name, and a local is only ever seen
  /// from the one context that owns its file, so its file and offset identify it.
  ///
  String keyOf(
    analyzer_element.Element element,
  ) {
    final memoised = _elementKeys[element];
    if (memoised != null) return memoised;
    final key = _computeKey(element);
    _elementKeys[element] = key;
    _keyElements.putIfAbsent(key, () => element);
    _parents.putIfAbsent(key, () => key);
    return key;
  }

  /// Identity derived from the file and offset the element is written at.
  ///
  String _offsetKey(
    analyzer_element.Element element,
  ) {
    final fragment = element.firstFragment;
    final sourcePath = fragment.libraryFragment?.source.fullName;
    int? offset = fragment.nameOffset;
    if (offset == null) {
      // A fragment with no written name may not have an offset either, and asks to
      // be asked for one no further.
      try {
        offset = fragment.offset;
      } catch (e) {
        offset = null;
      }
    }
    // The element identifier is unique within one analysis context, which is all the
    // fallback has to be: an element reaching it is never renamed.
    return '${element.kind.displayName}|$sourcePath@${offset ?? 'element${element.id}'}';
  }

  /// Library URI and chain of enclosing names of an [element], or `null` when any
  /// link of the chain is unnamed.
  ///
  /// The whole chain is walked rather than just the immediate parent, so that the
  /// same-named parameters of two same-named methods of different classes stay
  /// distinct.
  ///
  String? _qualifiedName(
    analyzer_element.Element element,
  ) {
    final libraryUri = element.library?.uri;
    if (libraryUri == null) return null;
    final segments = <String>[];
    analyzer_element.Element? current = element;
    // Bounded so that a malformed enclosing chain cannot loop forever.
    for (int depth = 0; depth < 32 && current != null && current is! analyzer_element.LibraryElement; depth++) {
      final name = current.name;
      // An unnamed extension, or a closure parameter, has no qualified path.
      if (name == null || name.isEmpty) return null;
      segments.add(name);
      current = current.enclosingElement;
    }
    return '$libraryUri::${segments.reversed.join('.')}';
  }

  /// Resolves the canonical identity of an [element].
  ///
  String _computeKey(
    analyzer_element.Element element,
  ) {
    final fragment = element.firstFragment;
    final sourcePath = fragment.libraryFragment?.source.fullName;
    final nameOffset = fragment.nameOffset;
    // Two contexts building a model for the same file agree on its path and offsets,
    // which identifies anything actually written in the analysed sources.
    if (sourcePath != null && nameOffset != null) {
      return '${element.kind.displayName}|$sourcePath@$nameOffset';
    }
    // A synthesised element has nothing written to point at, so it is identified by
    // the name it is reachable under.
    final qualifiedName = _qualifiedName(element);
    if (qualifiedName != null) {
      return '${element.kind.displayName}|$qualifiedName';
    }
    final key = _offsetKey(element);
    _unstableKeys.add(key);
    return key;
  }

  /// Resolves the union-find root of the given [key].
  ///
  String _find(
    String key,
  ) {
    var root = key;
    while (true) {
      final parent = _parents[root];
      if (parent == null || parent == root) break;
      root = parent;
    }
    // Path compression, so repeated lookups stay effectively constant time.
    var current = key;
    while (true) {
      final parent = _parents[current];
      if (parent == null || parent == current) break;
      _parents[current] = root;
      current = parent;
    }
    return root;
  }

  /// Joins the groups of [a] and [b].
  ///
  void _union(
    analyzer_element.Element a,
    analyzer_element.Element b,
  ) {
    final rootA = _find(keyOf(a));
    final rootB = _find(keyOf(b));
    if (rootA == rootB) return;
    _parents[rootB] = rootA;
  }

  /// Registers the declarations collected from the sources.
  ///
  void _registerDeclarations() {
    for (final declaration in _collector.declarations) {
      final key = keyOf(declaration.element);
      // A single element may be declared more than once, e.g. a field with both an
      // explicit getter and setter; the first record wins.
      _declarations.putIfAbsent(key, () => declaration);
      final pinReason = declaration.pinReason;
      if (pinReason != null) {
        _directPins.putIfAbsent(key, () => pinReason);
      }
    }
  }

  /// Forms the name groups constrained by the analysed type hierarchies.
  ///
  /// For every type declared by the sources, the members of the type and of all of
  /// its supertypes are grouped by written name. Same-named members have to keep
  /// sharing an identifier, whether the relationship comes from overriding a
  /// superclass member, implementing an interface, or applying a mixin.
  ///
  void _unionInterfaceMembers() {
    for (final interface in _collector.declaredInterfaces) {
      final membersByName = <String, List<analyzer_element.Element>>{};
      void collect(
        analyzer_element.InterfaceElement type,
      ) {
        for (final member in type.declaredMembers) {
          final canonical = member.canonicalElement;
          final name = canonical.name;
          if (name == null || name.isEmpty) continue;
          (membersByName[name] ??= <analyzer_element.Element>[]).add(canonical);
        }
      }

      collect(interface);
      for (final supertype in interface.allSupertypes) {
        collect(supertype.element);
      }
      for (final entry in membersByName.entries) {
        if (entry.value.length < 2) continue;
        if (entry.key.startsWith('_')) {
          // Private members only collide within the library declaring them, so
          // grouping across libraries would pin names for no reason.
          final byLibrary = <analyzer_element.LibraryElement?, List<analyzer_element.Element>>{};
          for (final member in entry.value) {
            (byLibrary[member.library] ??= <analyzer_element.Element>[]).add(member);
          }
          for (final members in byLibrary.values) {
            for (int index = 1; index < members.length; index++) {
              _union(members.first, members[index]);
            }
          }
        } else {
          for (int index = 1; index < entry.value.length; index++) {
            _union(entry.value.first, entry.value[index]);
          }
        }
      }
    }
  }

  /// Forms the name groups constrained by conditional imports and exports.
  ///
  /// Only one branch of a conditional directive is resolved during analysis, so the
  /// branches share no elements. They do share an interface: whichever branch the
  /// compiler picks has to declare the identifiers the callers use, which means
  /// same-named declarations across the branches are renamed together, and a branch
  /// which is never analysed pins the group.
  ///
  void _unionConditionalDirectiveBranches() {
    if (_collector.conditionalDirectiveGroups.isEmpty) return;
    final declarationsByFile = <String, Map<String, List<analyzer_element.Element>>>{};
    for (final declaration in _collector.declarations) {
      ((declarationsByFile[declaration.filePath] ??= <String, List<analyzer_element.Element>>{})[declaration.lexeme] ??=
              <analyzer_element.Element>[])
          .add(declaration.element);
    }
    for (final group in _collector.conditionalDirectiveGroups) {
      final analysedBranches = group.where(declarationsByFile.containsKey).toList();
      if (analysedBranches.length != group.length) {
        // A branch outside of the analysed sources decides the identifiers, so
        // every declaration reachable through this directive is kept as written.
        for (final filePath in analysedBranches) {
          for (final declarations in declarationsByFile[filePath]!.values) {
            for (final declaration in declarations) {
              _directPins.putIfAbsent(
                keyOf(declaration),
                () => 'reached through a conditional directive with an unanalysed branch',
              );
            }
          }
        }
        continue;
      }
      final byName = <String, List<analyzer_element.Element>>{};
      for (final filePath in analysedBranches) {
        declarationsByFile[filePath]!.forEach(
          (lexeme, elements) {
            (byName[lexeme] ??= <analyzer_element.Element>[]).addAll(elements);
          },
        );
      }
      for (final elements in byName.values) {
        for (int index = 1; index < elements.length; index++) {
          _union(elements.first, elements[index]);
        }
      }
    }
  }

  /// Members observed for each union-find root.
  ///
  Map<String, List<analyzer_element.Element>> _membersByRoot() {
    final byRoot = <String, List<analyzer_element.Element>>{};
    for (final entry in _keyElements.entries) {
      (byRoot[_find(entry.key)] ??= <analyzer_element.Element>[]).add(entry.value);
    }
    return byRoot;
  }

  /// Joins the pairs of elements the sources require to share one identifier.
  ///
  void _unionForcedPairs() {
    for (final pair in _collector.forcedUnions) {
      _union(pair.first.canonicalElement, pair.second.canonicalElement);
    }
  }

  /// Forms the name groups constrained by named parameters.
  ///
  /// A named argument is bound by name, so every executable sharing a name group
  /// has to keep sharing the identifiers of its named parameters. Redirecting
  /// factories are subject to the same constraint.
  ///
  void _unionNamedParameters() {
    for (final members in _membersByRoot().values) {
      final executables = members.whereType<analyzer_element.ExecutableElement>().toList();
      if (executables.length > 1) {
        final parametersByName = <String, List<analyzer_element.FormalParameterElement>>{};
        for (final executable in executables) {
          for (final parameter in executable.formalParameters) {
            if (!parameter.isNamed) continue;
            final name = parameter.name;
            if (name == null || name.isEmpty) continue;
            (parametersByName[name] ??= <analyzer_element.FormalParameterElement>[]).add(parameter);
          }
        }
        for (final parameters in parametersByName.values) {
          for (int index = 1; index < parameters.length; index++) {
            _union(
              parameters.first.canonicalElement,
              parameters[index].canonicalElement,
            );
          }
        }
      }
    }
    for (final executable in _collector.declaredExecutables) {
      if (executable is! analyzer_element.ConstructorElement) continue;
      final redirected = executable.redirectedConstructor?.baseElement;
      if (redirected == null) continue;
      for (final parameter in executable.formalParameters) {
        if (!parameter.isNamed) continue;
        final counterpart = redirected.formalParameters.where(
          (candidate) {
            return candidate.isNamed && candidate.name == parameter.name;
          },
        ).firstOrNull;
        if (counterpart == null) continue;
        _union(
          parameter.canonicalElement,
          counterpart.canonicalElement,
        );
      }
    }
  }

  /// Identities of the executables referenced as a value rather than invoked.
  ///
  late final Set<String> _tornOffKeys = _collector.tornOffExecutables.map(keyOf).toSet();

  /// Resolves the rename groups and the reasons any of them keep their identifiers.
  ///
  void _resolveGroups() {
    for (final entry in _membersByRoot().entries) {
      final group = RenameGroup(rootKey: entry.key);
      groups[entry.key] = group;
      for (final member in entry.value) {
        final key = keyOf(member);
        group.memberKeys.add(key);
        final declaration = _declarations[key];
        if (declaration == null) {
          // Nothing in the analysed sources declares this member: it belongs to a
          // third-party package, the SDK, or is synthesised by the analyzer.
          group.pinReason ??= member.library == null
              ? 'synthesised by the analyzer'
              : 'declared outside of the obfuscated sources (${member.library?.uri})';
          group.originalName ??= member.name;
          continue;
        }
        group.originalName ??= declaration.lexeme;
        // A type-like declaration decides the replacement shape for the group.
        if (group.kind == null || declaration.kind.isTypeLike) {
          group.kind = declaration.kind;
        }
        final directPin = _directPins[key];
        if (directPin != null) group.pinReason ??= directPin;
        if (_configuration.publicApiIdentifiers.contains(declaration.lexeme)) {
          group.pinReason ??= 'a reserved or requested public identifier';
        }
      }
      if (group.originalName == null || group.kind == null) {
        group.pinReason ??= 'no declaration was found in the analysed sources';
      }
      // A named parameter of a torn-off function is matched structurally against
      // the function type it is assigned to, which the rename cannot follow.
      for (final member in entry.value) {
        if (member is! analyzer_element.FormalParameterElement || !member.isNamed) continue;
        final enclosing = member.enclosingElement;
        if (enclosing is analyzer_element.ExecutableElement && _tornOffKeys.contains(keyOf(enclosing.baseElement))) {
          group.pinReason ??= 'a named parameter of a function used as a value';
        }
      }
      // A rename only some of the analysed packages agree on would not compile.
      if (group.memberKeys.any(_unstableKeys.contains)) {
        group.pinReason ??= 'no identity stable across the analysis contexts';
      }
    }
  }

  /// Identifiers which the generator must not produce.
  ///
  final _takenNames = <String>{..._reservedKeywords};

  /// Collects every identifier which stays in the rewritten sources.
  ///
  void _collectTakenNames() {
    _takenNames.addAll(_configuration.publicApiIdentifiers);
    _takenNames.addAll(_collector.retainedIdentifiers);
    for (final group in groups.values) {
      if (group.isPinned && group.originalName != null) {
        _takenNames.add(group.originalName!);
      }
    }
  }

  /// Generates an unused replacement identifier.
  ///
  String _generateName({
    required bool firstLetterUppercase,
    required bool privateIdentifier,
  }) {
    const letters = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ';
    const characters = '${letters}0123456789';
    var length = dart_math.max(
      2,
      _configuration.nameLength - (privateIdentifier ? 1 : 0),
    );
    // A longer name is tried once the shorter ones run out, so that a small
    // --name-length on a large codebase widens the search instead of spinning.
    for (int attempt = 1; ; attempt++) {
      if (attempt % 2000 == 0) length++;
      final buffer = StringBuffer();
      for (int index = 0; index < length; index++) {
        final selection = index == 0 ? letters : characters;
        buffer.write(selection[_random.nextInt(selection.length)]);
      }
      var value = buffer.toString();
      value = (firstLetterUppercase ? value[0].toUpperCase() : value[0].toLowerCase()) + value.substring(1);
      final candidate = privateIdentifier ? '_$value' : value;
      // The reserved words are already in the taken set, so the candidate itself is
      // the only thing worth comparing.
      if (_takenNames.contains(candidate)) continue;
      _takenNames.add(candidate);
      return candidate;
    }
  }

  /// Assigns a replacement identifier to every group which is not pinned.
  ///
  void _assignNames() {
    // Sorted so that a given seed always produces the same output.
    final sortedGroups = groups.values.toList()
      ..sort(
        (a, b) {
          return a.rootKey.compareTo(b.rootKey);
        },
      );
    for (final group in sortedGroups) {
      if (group.isPinned) continue;
      final originalName = group.originalName!;
      group.replacementName = _generateName(
        firstLetterUppercase: group.kind!.isTypeLike,
        // Privacy is preserved: turning a private declaration public would widen
        // the API surface, and the reverse would break cross-library references.
        privateIdentifier: originalName.startsWith('_'),
      );
    }
  }

  /// Resolves the replacement identifiers for the collected declarations.
  ///
  void resolve() {
    _registerDeclarations();
    _unionInterfaceMembers();
    _unionForcedPairs();
    _unionConditionalDirectiveBranches();
    _unionNamedParameters();
    _resolveGroups();
    _collectTakenNames();
    _assignNames();
    final renamed = groups.values.where((group) => !group.isPinned).length;
    print(
      'Resolved ${groups.length} name group(s): $renamed renamed, '
      '${groups.length - renamed} kept.',
    );
  }

  /// The group the given [element] takes part in, if any.
  ///
  RenameGroup? groupFor(
    analyzer_element.Element element,
  ) {
    final key = _elementKeys[element] ?? keyOf(element);
    if (!_parents.containsKey(key)) return null;
    return groups[_find(key)];
  }

  /// Declaration recorded for the given canonical identity, if any.
  ///
  ObjectDeclaration? declarationOf(
    String key,
  ) {
    return _declarations[key];
  }
}
