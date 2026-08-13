import 'dart:io' as dart_io;

import 'package:analyzer/dart/analysis/analysis_context_collection.dart' as analyzer_context;
import 'package:args/args.dart' as args;
import 'package:dart_style/dart_style.dart' as dart_style;
import 'package:path/path.dart' as path;
import 'package:obfuscator/src/annotation.dart';
import 'package:obfuscator/src/packages.dart';
import 'package:obfuscator/src/scope.dart';
import 'package:pubspec_parse/pubspec_parse.dart' as pubspec_parse;
import 'package:yaml/yaml.dart' as yaml;
import 'package:yaml_edit/yaml_edit.dart' as yaml_edit;

/// Names which are never renamed, because doing so changes runtime behaviour that
/// static analysis cannot verify.
///
/// - `main` is the program entry point, resolved by name by the Dart tooling.
/// - `call` may be invoked implicitly through a `Function`-typed reference.
/// - `toJson` is invoked reflectively by `dart:convert` when encoding objects.
/// - `fromJson` is the conventional counterpart, commonly referenced by generators.
/// - The `Object` protocol members may be invoked on `dynamic` receivers.
///
const reservedRuntimeIdentifiers = <String>{
  'main',
  'call',
  'toJson',
  'fromJson',
  'toString',
  'hashCode',
  'noSuchMethod',
  'runtimeType',
};

/// Directory names never copied into the output, as they hold build artefacts or
/// tooling state rather than sources.
///
const skippedDirectoryNames = <String>{
  '.dart_tool',
  '.git',
  '.github',
  '.idea',
  '.plugin_symlinks',
  '.symlinks',
  '.vscode',
  'build',
  'ephemeral',
};

/// File names never copied into the output, because they hold credentials.
///
/// A delivery is something handed to somebody else. These files are the ones a project
/// keeps out of version control precisely so they do not travel — a `.secrets` holding
/// a deployment token, a `.env` holding connection strings — and copying them into an
/// obfuscated tree quietly undoes that. None of them is needed to analyse or build.
///
/// Key material is deliberately not on this list: a server may need its certificate at
/// runtime, so dropping it would break the delivery. Those are reported instead.
///
const skippedCredentialFileNames = <String>{
  '.secrets',
  '.env',
  '.env.local',
  '.env.development',
  '.env.production',
  '.netrc',
  '.npmrc',
  'secrets.json',
  'credentials.json',
  'service-account.json',
};

/// File name suffixes which usually hold a private key or certificate.
///
/// Reported rather than skipped, since a delivery may legitimately need them.
///
const credentialFileSuffixes = <String>{
  '.pem',
  '.key',
  '.p12',
  '.pfx',
  '.jks',
  '.keystore',
};

/// Whether [fileName] names a credential file which is never copied.
///
/// A template is not a credential: `.secrets.example` documents the keys and is meant
/// to be delivered.
///
bool isSkippedCredentialFile(
  String fileName,
) {
  for (final suffix in const <String>['.example', '.sample', '.template', '.dist']) {
    if (fileName.endsWith(suffix)) return false;
  }
  return skippedCredentialFileNames.contains(fileName);
}

/// Ignore rules written into a delivered package which declares none.
///
/// Deliberately limited to build output and tooling state — the directories this tool
/// already refuses to copy. Anything an input chose to ignore for its own reasons is
/// carried over with its own file instead.
///
const defaultGitignoreContents = '''
# Dart and Flutter build output.
build/
.dart_tool/
.packages
.flutter-plugins
.flutter-plugins-dependencies

# Tooling and editor state.
.idea/
.vscode/
*.iml

# Operating system files.
.DS_Store
''';

/// Writes [defaultGitignoreContents] to [package], unless it already declares rules.
///
/// A package the run generates has nothing to carry rules over from, and an input
/// package may simply not have had any. Either way the result is a delivery whose
/// recipient commits `build/` and `.dart_tool/` on their first commit, so the rules
/// are written rather than left out. An existing file is never replaced: whatever the
/// input declared is what it meant.
///
void writeDefaultGitignore(
  dart_io.Directory package,
) {
  final file = dart_io.File(path.join(package.path, '.gitignore'));
  if (file.existsSync()) return;
  if (!package.existsSync()) return;
  file.writeAsStringSync(defaultGitignoreContents);
}

/// Object defining the basic input options for the obfuscation service.
///
class Configuration {
  /// Creates an instance of the obfuscation run configuration using the command line [arguments].
  ///
  Configuration.fromArguments({
    required List<String> arguments,
  }) : _arguments = arguments;

  /// Command line interface arguments.
  ///
  final List<String> _arguments;

  /// Identifier of the `--src` argument.
  ///
  static const _sourceDirectoriesId = 'sourceDirectories';

  /// Identifier of the `--out` argument.
  ///
  static const _outputDirectoryId = 'outputDirectory';

  /// Identifier of the `--pub` argument.
  ///
  static const _publicApiIdentifierId = 'publicApiIdentifiers';

  /// Identifier of the `--clear` argument.
  ///
  static const _cleartextId = 'cleartext';

  /// Identifier of the `--root` argument.
  ///
  static const _sourceRootId = 'sourceRoot';

  /// Identifier of the `--seed` argument.
  ///
  static const _seedId = 'seed';

  /// Identifier of the `--name-length` argument.
  ///
  static const _nameLengthId = 'nameLength';

  /// Identifier of the `--follow-path-deps` flag.
  ///
  static const _followPathDependenciesId = 'follow-path-deps';

  /// Identifier of the `--strip-comments` flag.
  ///
  static const _stripCommentsId = 'strip-comments';

  /// Identifier of the `--rename-locals` flag.
  ///
  static const _renameLocalsId = 'rename-locals';

  /// Identifier of the `--format` flag.
  ///
  static const _formatId = 'format';

  /// Identifier of the `--pub-get` flag.
  ///
  static const _pubGetId = 'pub-get';

  /// Identifier of the `--merge` flag.
  ///
  static const _mergeId = 'merge';

  /// Identifier of the `--merge-name` argument.
  ///
  static const _mergeNameId = 'mergeName';

  /// Builds the command line argument parser.
  ///
  static args.ArgParser _buildArgumentParser() {
    final argumentParser = args.ArgParser(
      allowTrailingOptions: true,
    );
    for (final argument in <({String id, String alias, String help, bool mandatory})>[
      (
        id: _sourceDirectoriesId,
        alias: 'src',
        help:
            'Comma-separated package directories to be obfuscated (e.g., "./packages/my_app"). '
            'Each directory must hold a pubspec.yaml file.',
        mandatory: true,
      ),
      (
        id: _outputDirectoryId,
        alias: 'out',
        help: 'The output directory of the obfuscation command (e.g., "./build/obfuscated").',
        mandatory: true,
      ),
      (
        id: _publicApiIdentifierId,
        alias: 'pub',
        help:
            'Comma-separated annotation or declaration identifiers which are not to be obfuscated. '
            'Always includes the "NoObfuscation" annotation provided by this library, and the '
            '${reservedRuntimeIdentifiers.length} reserved runtime identifiers.',
        mandatory: false,
      ),
      (
        id: _cleartextId,
        alias: 'clear',
        help:
            'Comma-separated package identifiers or source-root relative paths whose declarations '
            'are kept readable (e.g., "packages/my_plugin"). References to obfuscated declarations are '
            'still rewritten so that the sources compile.',
        mandatory: false,
      ),
      (
        id: _sourceRootId,
        alias: 'root',
        help:
            'Directory the copied layout is anchored to, so that relative "path:" dependencies '
            'keep resolving. Defaults to the longest shared parent of all resolved packages.',
        mandatory: false,
      ),
      (
        id: _seedId,
        alias: 'seed',
        help: 'Integer seed for the replacement name generator, for reproducible output.',
        mandatory: false,
      ),
      (
        id: _nameLengthId,
        alias: 'name-length',
        help: 'Character count of the generated replacement identifiers. Defaults to 10.',
        mandatory: false,
      ),
      (
        id: _mergeNameId,
        alias: 'merge-name',
        help: 'Identifier of the package generated by --merge. Defaults to "merged_app".',
        mandatory: false,
      ),
    ]) {
      argumentParser.addOption(
        argument.id,
        aliases: [argument.alias],
        help: argument.help,
        mandatory: argument.mandatory,
      );
    }
    for (final flag in <({String id, String help, bool defaultsTo})>[
      (
        id: _followPathDependenciesId,
        help: 'Include the transitive relative "path:" dependencies of the requested packages.',
        defaultsTo: true,
      ),
      (
        id: _stripCommentsId,
        help: 'Remove comments from obfuscated sources. Cleartext sources keep their comments.',
        defaultsTo: true,
      ),
      (
        id: _renameLocalsId,
        help: 'Also rename local variables, local functions and their positional parameters.',
        defaultsTo: true,
      ),
      (
        id: _formatId,
        help: 'Format the rewritten sources with dart_style.',
        defaultsTo: true,
      ),
      (
        id: _pubGetId,
        help: 'Run "flutter pub get" for the copied sources before analysis.',
        defaultsTo: true,
      ),
      (
        id: _mergeId,
        help:
            'Additionally emit a merged library package holding every obfuscated library '
            'of the run in one file, with the applications rewired onto it. Requires that '
            'nothing is kept cleartext.',
        defaultsTo: false,
      ),
    ]) {
      argumentParser.addFlag(
        flag.id,
        help: flag.help,
        defaultsTo: flag.defaultsTo,
      );
    }
    argumentParser.addFlag(
      'help',
      abbr: 'h',
      negatable: false,
      help: 'Show usage information.',
    );
    return argumentParser;
  }

  /// Validate and retrieve the CLI arguments.
  ///
  args.ArgResults _processArguments(
    List<String> arguments,
  ) {
    final argumentParser = _buildArgumentParser();

    // If no arguments are specified or the `--help` flag is provided, print help and exit.
    if (arguments.isEmpty || arguments.contains('--help') || arguments.contains('-h')) {
      print('Dart Obfuscator CLI');
      print('');
      print('Usage: obfuscator --src=<directories> --out=<directory> [options]');
      print('');
      print(argumentParser.usage);
      dart_io.exit(0);
    }

    return argumentParser.parse(arguments);
  }

  /// Comma-separated values of the [argument], with empty entries discarded.
  ///
  static List<String> _splitOption(
    String? argument,
  ) {
    if (argument == null) return const [];
    return argument
        .split(',')
        .map(
          (value) {
            return value.trim();
          },
        )
        .where(
          (value) {
            return value.isNotEmpty;
          },
        )
        .toList();
  }

  /// Package directories requested with the `--src` argument.
  ///
  late List<dart_io.Directory> sourceDirectories;

  /// The output directory of the obfuscation command.
  ///
  late dart_io.Directory outputDirectory;

  /// Directory the copied sources are written to, mirroring the original layout.
  ///
  late dart_io.Directory sourceDirectoriesCopy;

  /// Directory the copied layout is anchored to.
  ///
  late String sourceRoot;

  /// Packages taking part in the obfuscation run.
  ///
  late List<SourcePackage> packages;

  /// Resolves the treatment applied to each copied source location.
  ///
  late ScopeResolver scope;

  /// File definition for object mappings.
  ///
  late dart_io.File outputMappingsFile;

  /// Annotation or declaration identifiers for the values marked as not to be obfuscated.
  ///
  /// Always includes the [NoObfuscation] annotation identifier provided by the library,
  /// along with the [reservedRuntimeIdentifiers].
  ///
  final publicApiIdentifiers = <String>{
    (NoObfuscation).toString(),
    ...reservedRuntimeIdentifiers,
  };

  /// Package identifiers or paths whose declarations are kept readable.
  ///
  final cleartextSpecifications = <String>[];

  /// Whether the transitive relative `path:` dependencies are included in the run.
  ///
  late bool followPathDependencies;

  /// Whether comments are removed from the obfuscated sources.
  ///
  late bool stripComments;

  /// Whether local variables, local functions and positional parameters are renamed.
  ///
  late bool renameLocals;

  /// Whether the rewritten sources are formatted.
  ///
  late bool formatOutput;

  /// Whether `flutter pub get` is run for the copied sources.
  ///
  late bool runPubGet;

  /// Whether a single-file merge of the obfuscated sources is emitted.
  ///
  late bool emitMergedFile;

  /// Seed for the replacement name generator, or `null` for a random one.
  ///
  int? seed;

  /// Character count of the generated replacement identifiers.
  ///
  int nameLength = 10;

  /// Identifier of the package generated by `--merge`.
  ///
  String mergeName = 'merged_app';

  /// Identifiers of the packages taking part in the run.
  ///
  List<String> get sourcePackages {
    return packages.map(
      (package) {
        return package.name;
      },
    ).toList();
  }

  /// Collection of dependencies defined with the source package implementations.
  ///
  final sourcePackageDependencies = <String, pubspec_parse.Dependency>{},
      sourcePackageDevDependencies = <String, pubspec_parse.Dependency>{},
      sourcePackageDependencyOverrides = <String, pubspec_parse.Dependency>{};

  /// Optional configuration specific to Flutter packages.
  ///
  /// May include assets and other settings.
  ///
  final sourcePackageFlutterConfigurations = <Map<String, dynamic>>[];

  /// Whether the filesystem supports copy-on-write clones, or `null` until tested.
  ///
  bool? _supportsCloning;

  /// Attempts to clone the [source] directory to the [destination] copy-on-write.
  ///
  /// A run copies the whole asset payload of every package, which for a project
  /// sharing one asset directory between plugins is far larger than its sources.
  /// APFS and Btrfs can clone that payload without duplicating any blocks, and a
  /// later write to a cloned file only allocates the blocks it changes, so the
  /// result is indistinguishable from a copy.
  ///
  bool _tryCloneDirectory({
    required dart_io.Directory source,
    required dart_io.Directory destination,
  }) {
    if (_supportsCloning == false) return false;
    if (!dart_io.Platform.isMacOS && !dart_io.Platform.isLinux) {
      _supportsCloning = false;
      return false;
    }
    // `cp -R` copies *into* an existing directory rather than replacing it, which
    // would nest the tree one level deeper.
    if (destination.existsSync()) destination.deleteSync(recursive: true);
    final arguments = dart_io.Platform.isMacOS
        ? <String>['-c', '-R', '-L', source.path, destination.path]
        : <String>['-R', '-L', '--reflink=always', source.path, destination.path];
    final result = dart_io.Process.runSync('cp', arguments);
    if (result.exitCode != 0) {
      if (_supportsCloning == null) {
        print('Copy-on-write cloning unavailable, falling back to plain copies.');
      }
      _supportsCloning = false;
      // A failed clone may have left a partial tree behind.
      if (destination.existsSync()) destination.deleteSync(recursive: true);
      return false;
    }
    _supportsCloning = true;
    return true;
  }

  /// Whether the [directory] subtree holds anything the run has to read or rewrite.
  ///
  /// A subtree of neither Dart sources nor skipped build output — an asset or font
  /// directory, typically — can be cloned wholesale instead of walked.
  ///
  bool _holdsSourcesOrSkippedOutput(
    dart_io.Directory directory,
  ) {
    try {
      for (final entity in directory.listSync(recursive: true, followLinks: false)) {
        if (entity is dart_io.Link) return true;
        final basename = path.basename(entity.path);
        if (entity is dart_io.Directory && skippedDirectoryNames.contains(basename)) return true;
        if (entity is dart_io.File && (basename.endsWith('.dart') || basename == 'pubspec.lock')) return true;
      }
    } catch (e) {
      return true;
    }
    return false;
  }

  /// Canonical source locations of the run packages.
  ///
  /// A package may sit inside another one — an application beside the library it
  /// implements, for instance. Each is copied on its own, so the enclosing package
  /// must not copy it a second time.
  ///
  final _packageSourcePaths = <String>{};

  /// Canonical paths the package being copied declares as assets or fonts.
  ///
  final _declaredAssetPaths = <String>{};

  /// Canonical directories which contain a declared asset path.
  ///
  /// Pruning is confined to these. A package declaring nothing has none, so its files
  /// are all copied — the rule only ever removes what a manifest already excluded.
  ///
  final _assetRootPaths = <String>{};

  /// Number of files, and their total size, left out of the copy as undeclared assets.
  ///
  var _prunedAssetCount = 0;
  var _prunedAssetBytes = 0;

  /// Credential files left out of the copy, and key material copied but worth naming.
  ///
  final _skippedCredentialPaths = <String>[];
  final _reportedCredentialPaths = <String>[];

  /// Records which asset paths [package] declares, so the rest can be left behind.
  ///
  /// Flutter bundles an asset only when the manifest lists it, either under
  /// `flutter: assets:` or as a font. Anything else below an asset directory is
  /// unreachable at runtime — a sibling plugin's media sitting in a shared package, for
  /// instance — and copying it costs the delivery its size for nothing. `core/content`
  /// of one real workspace declares five font files and carries 1.1 GB of undeclared
  /// media beside them.
  ///
  /// Source and copy roots of the package being copied.
  ///
  /// The predicate works in copy coordinates, because `core/content/assets` of one real
  /// workspace is a symbolic link: once the walk follows it, the files it yields live
  /// under the link target, outside the package, and no comparison against the
  /// package's own asset paths can match them. The destination always mirrors the
  /// package layout, so mapping back from it is reliable where the source path is not.
  ///
  String _currentPackageSourceRoot = '';
  String _currentPackageCopyRoot = '';

  void _recordDeclaredAssets(
    SourcePackage package,
  ) {
    _declaredAssetPaths.clear();
    _assetRootPaths.clear();
    _currentPackageSourceRoot = path.canonicalize(package.sourceDirectory.path);
    _currentPackageCopyRoot = path.canonicalize(package.copyDirectory.path);

    final flutterConfiguration = package.pubspec.flutter;
    if (flutterConfiguration == null) return;

    final declared = <String>[];
    final assets = flutterConfiguration['assets'];
    if (assets is List) {
      declared.addAll(assets.map((asset) => '$asset'));
    }
    final fonts = flutterConfiguration['fonts'];
    if (fonts is List) {
      for (final family in fonts) {
        if (family is! Map) continue;
        final familyFonts = family['fonts'];
        if (familyFonts is! List) continue;
        for (final font in familyFonts) {
          if (font is Map && font['asset'] != null) declared.add('${font['asset']}');
        }
      }
    }
    if (declared.isEmpty) return;

    // Canonicalised, because every path it is compared against is — and on macOS a
    // temporary directory reaches the same place through a symbolic link, so an
    // uncanonicalised root silently matches nothing.
    final root = path.canonicalize(package.sourceDirectory.path);
    for (final entry in declared) {
      final resolved = path.canonicalize(path.join(root, entry));
      _declaredAssetPaths.add(resolved);
      // Every directory between the package root and the declaration is an asset
      // directory, and therefore a place where pruning applies.
      for (var parent = path.dirname(resolved); path.isWithin(root, parent); parent = path.dirname(parent)) {
        _assetRootPaths.add(parent);
      }
    }
  }

  /// The package-relative source path an entity written to [destinationPath] occupies.
  ///
  /// Returns `null` when the destination is outside the package being copied.
  ///
  String? _logicalSourcePath(
    String destinationPath,
  ) {
    final relative = path.relative(path.canonicalize(destinationPath), from: _currentPackageCopyRoot);
    if (relative.startsWith('..')) return null;
    return path.canonicalize(path.join(_currentPackageSourceRoot, relative));
  }

  /// Whether [destinationPath] is a directory holding a declared asset somewhere below.
  ///
  /// Keyed on the destination rather than on the directory being read, because an asset
  /// directory may be reached through a symbolic link — `core/content/assets` of one
  /// real workspace is one — and the link target says nothing about where the files
  /// belong in the package.
  ///
  bool _isAssetRootDestination(
    String destinationPath,
  ) {
    if (_assetRootPaths.isEmpty) return false;
    final logical = _logicalSourcePath(destinationPath);
    return logical != null && _assetRootPaths.contains(logical);
  }

  /// Whether the entity written to [destinationPath] is an undeclared asset.
  ///
  /// [destinationPath] is where the entity is about to be copied, which mirrors its
  /// position in the package regardless of any symbolic link followed to reach it.
  ///
  bool _isUndeclaredAsset(
    String destinationPath,
  ) {
    if (_assetRootPaths.isEmpty) return false;
    final logical = _logicalSourcePath(destinationPath);
    if (logical == null) return false;
    final canonical = logical;
    // Declared outright, or inside something declared.
    if (_declaredAssetPaths.contains(canonical)) return false;
    for (final declared in _declaredAssetPaths) {
      if (path.isWithin(declared, canonical)) return false;
    }
    // A directory on the way to a declaration has to be walked into.
    if (_assetRootPaths.contains(canonical)) return false;
    for (final declared in _declaredAssetPaths) {
      if (path.isWithin(canonical, declared)) return false;
    }
    // Only prune below an asset directory; the rest of the package is untouched.
    for (final root in _assetRootPaths) {
      if (path.isWithin(root, canonical)) return true;
    }
    return false;
  }

  /// Whether a package nested inside the copied layout consumes the run.
  ///
  /// A nested package which the run does not resolve is never analysed, so its
  /// sources keep every identifier as written. That is what a vendored build tool
  /// wants — it is nobody's dependency, and a build invokes it as it is. A package
  /// depending on one being obfuscated is the opposite case: each name it refers to
  /// is renamed underneath it, and copying it would deliver sources no build can
  /// resolve.
  ///
  /// The dependency closure is walked over `path:` dependencies, since a nested
  /// package may reach the run through a local package of its own.
  ///
  bool _consumesRunPackage(
    dart_io.Directory directory,
  ) {
    final runNames = <String>{
      for (final package in packages) package.name,
    };
    final pending = <String>[path.canonicalize(directory.path)];
    final visited = <String>{};
    while (pending.isNotEmpty) {
      final current = pending.removeLast();
      if (!visited.add(current)) continue;
      final pubspecFile = dart_io.File(path.join(current, 'pubspec.yaml'));
      if (!pubspecFile.existsSync()) continue;
      final pubspec_parse.Pubspec pubspec;
      try {
        pubspec = pubspec_parse.Pubspec.parse(pubspecFile.readAsStringSync());
      } catch (e) {
        // An unreadable manifest says nothing either way, and dropping a package
        // over it would be the more destructive guess.
        continue;
      }
      for (final dependencies in <Map<String, pubspec_parse.Dependency>>[
        pubspec.dependencies,
        pubspec.devDependencies,
        pubspec.dependencyOverrides,
      ]) {
        for (final entry in dependencies.entries) {
          if (runNames.contains(entry.key)) return true;
          final dependency = entry.value;
          if (dependency is pubspec_parse.PathDependency) {
            pending.add(
              path.canonicalize(path.join(current, dependency.path)),
            );
          }
        }
      }
    }
    return false;
  }

  /// Whether any package of the run depends on the [directory] by path.
  ///
  /// With `--no-follow-path-deps` a local dependency is copied without being
  /// obfuscated, and the copy has to keep it for the run's own `pub get` to resolve.
  ///
  bool _isDependencyOfRunPackage(
    dart_io.Directory directory,
  ) {
    final canonicalPath = path.canonicalize(directory.path);
    for (final package in packages) {
      for (final dependencies in <Map<String, pubspec_parse.Dependency>>[
        package.pubspec.dependencies,
        package.pubspec.devDependencies,
        package.pubspec.dependencyOverrides,
      ]) {
        for (final dependency in dependencies.values) {
          if (dependency is! pubspec_parse.PathDependency) continue;
          final resolved = path.canonicalize(
            path.join(package.sourceDirectory.path, dependency.path),
          );
          if (resolved == canonicalPath) return true;
        }
      }
    }
    return false;
  }

  /// Recursively copies the [source] directory contents to the [destination].
  ///
  /// Build artefacts and tooling state are skipped, and `pubspec.lock` files are
  /// left behind so that the copied sources resolve from scratch. Symbolic links
  /// are followed and their contents copied in place, because a link commonly
  /// points outside of the copied tree — a shared asset directory, for instance —
  /// and reproducing it would leave the output depending on the original checkout.
  ///
  void _copyDirectory({
    required dart_io.Directory source,
    required dart_io.Directory destination,
    Set<String>? ancestorPaths,
  }) {
    // Only the current recursion path is tracked, so that two links pointing at
    // the same directory both get copied while a cycle still terminates.
    final ancestors = ancestorPaths ?? <String>{};
    final resolvedSource = source.resolveSymbolicLinksSync();
    if (!ancestors.add(resolvedSource)) {
      print('Skipped ${source.path}: following the symbolic link would loop.');
      return;
    }
    if (!destination.existsSync()) {
      destination.createSync(recursive: true);
    }
    for (final entity in source.listSync(followLinks: false)) {
      final basename = path.basename(entity.path);
      final newPath = path.join(destination.path, basename);
      var resolved = entity;
      if (entity is dart_io.Link) {
        final String target;
        try {
          target = entity.resolveSymbolicLinksSync();
        } catch (e) {
          print('Skipped the broken symbolic link ${entity.path}.');
          continue;
        }
        resolved = dart_io.FileSystemEntity.isDirectorySync(target) ? dart_io.Directory(target) : dart_io.File(target);
      }
      if (resolved is dart_io.File) {
        if (basename == 'pubspec.lock') continue;
        if (isSkippedCredentialFile(basename)) {
          _skippedCredentialPaths.add(path.relative(entity.path, from: sourceRoot));
          continue;
        }
        for (final suffix in credentialFileSuffixes) {
          if (basename.endsWith(suffix)) {
            _reportedCredentialPaths.add(path.relative(entity.path, from: sourceRoot));
            break;
          }
        }
        if (_isUndeclaredAsset(newPath)) {
          _prunedAssetCount++;
          try {
            _prunedAssetBytes += resolved.lengthSync();
          } catch (e) {
            // A file whose size cannot be read is still not copied.
          }
          continue;
        }
        resolved.copySync(newPath);
      } else if (resolved is dart_io.Directory) {
        if (skippedDirectoryNames.contains(basename)) continue;
        if (_isUndeclaredAsset(newPath)) {
          for (final descendant in resolved.listSync(recursive: true, followLinks: false)) {
            if (descendant is! dart_io.File) continue;
            _prunedAssetCount++;
            try {
              _prunedAssetBytes += descendant.lengthSync();
            } catch (e) {
              // Counted as pruned regardless of whether its size could be read.
            }
          }
          continue;
        }
        final canonicalPath = path.canonicalize(resolved.path);
        if (canonicalPath != resolvedSource && _packageSourcePaths.contains(canonicalPath)) {
          // A nested run package, copied by its own pass.
          continue;
        }
        if (canonicalPath != resolvedSource &&
            !_packageSourcePaths.contains(canonicalPath) &&
            dart_io.File(path.join(resolved.path, 'pubspec.yaml')).existsSync() &&
            !_isDependencyOfRunPackage(resolved) &&
            _consumesRunPackage(resolved)) {
          print(
            'Skipped ${path.relative(resolved.path, from: sourceRoot)}: a package which is '
            'not part of the run, and which depends on one of its packages. Name it with '
            '--src to obfuscate it too.',
          );
          continue;
        }
        // A directory holding declared and undeclared assets side by side cannot be
        // cloned wholesale: the clone copies the subtree in one operation, which is
        // exactly what makes it cheap, and would carry the undeclared files with it.
        if (!_isAssetRootDestination(newPath) &&
            !_holdsSourcesOrSkippedOutput(resolved) &&
            _tryCloneDirectory(
              source: resolved,
              destination: dart_io.Directory(newPath),
            )) {
          continue;
        }
        _copyDirectory(
          source: resolved,
          destination: dart_io.Directory(newPath),
          ancestorPaths: ancestors,
        );
      }
    }
    ancestors.remove(resolvedSource);
  }

  /// Rewrites the `path:` dependencies of the copied packages.
  ///
  /// The copy reproduces the original layout, so a relative `path:` dependency
  /// keeps resolving on its own. An absolute one does not: it would point back at
  /// the original checkout, and the copied package would be built against
  /// unobfuscated sources. Every dependency naming a package taking part in the run
  /// is therefore rewritten to a path relative to the copy.
  ///
  void _rewritePathDependencies() {
    for (final package in packages) {
      final pubspecFile = dart_io.File(
        path.join(package.copyDirectory.path, 'pubspec.yaml'),
      );
      if (!pubspecFile.existsSync()) continue;
      final editor = yaml_edit.YamlEditor(pubspecFile.readAsStringSync());
      var rewrittenAny = false;
      for (final section in const <String>['dependencies', 'dev_dependencies', 'dependency_overrides']) {
        final dependencies = switch (section) {
          'dependencies' => package.pubspec.dependencies,
          'dev_dependencies' => package.pubspec.devDependencies,
          _ => package.pubspec.dependencyOverrides,
        };
        for (final entry in dependencies.entries) {
          final dependency = entry.value;
          if (dependency is! pubspec_parse.PathDependency) continue;
          final resolvedTarget = path.canonicalize(
            path.join(package.sourceDirectory.path, dependency.path),
          );
          final target = packages.where(
            (candidate) {
              return path.canonicalize(candidate.sourceDirectory.path) == resolvedTarget;
            },
          ).firstOrNull;
          // A dependency on a package outside of the run keeps resolving against
          // the original checkout, so it is pinned to an absolute location.
          final rewritten = target == null
              ? resolvedTarget
              : path.relative(
                  target.copyDirectory.path,
                  from: package.copyDirectory.path,
                );
          if (rewritten == dependency.path) continue;
          editor.update(
            [section, entry.key, 'path'],
            path.split(rewritten).join('/'),
          );
          rewrittenAny = true;
          print(
            'Rewrote the ${package.name} dependency on ${entry.key}: '
            '${dependency.path} -> $rewritten',
          );
        }
      }
      if (rewrittenAny) {
        pubspecFile.writeAsStringSync(editor.toString());
      }
    }
  }

  /// Create and reset any current output directory state.
  ///
  void _initialiseOutputDirectory({
    required String outputDirectoryArg,
  }) {
    final resolvedPath = path.canonicalize(outputDirectoryArg);
    if (resolvedPath == path.canonicalize(path.rootPrefix(resolvedPath)) || path.split(resolvedPath).length < 3) {
      throw ArgumentError(
        'Refusing to use "$resolvedPath" as an output directory: the location is '
        'emptied before every run, so a dedicated nested directory is required.',
      );
    }
    outputDirectory = dart_io.Directory(resolvedPath);
    if (outputDirectory.existsSync()) {
      outputDirectory.deleteSync(
        recursive: true,
      );
    }
    outputDirectory.createSync(
      recursive: true,
    );
  }

  /// Resolves the run packages and copies their sources to the output directory.
  ///
  void _initialiseSourceDirectoriesCopy({
    required String? sourceRootArg,
  }) {
    sourceDirectoriesCopy = dart_io.Directory(
      path.join(outputDirectory.path, 'source'),
    );
    sourceDirectoriesCopy.createSync(
      recursive: true,
    );
    final resolved =
        PackageResolver(
          requestedDirectories: sourceDirectories,
          followPathDependencies: followPathDependencies,
        ).resolve(
          copyRoot: sourceDirectoriesCopy.path,
          sourceRoot: sourceRootArg,
        );
    packages = resolved.packages;
    sourceRoot = resolved.sourceRoot;
    _packageSourcePaths
      ..clear()
      ..addAll(
        packages.map(
          (package) {
            return path.canonicalize(package.sourceDirectory.path);
          },
        ),
      );
    for (final package in packages) {
      _recordDeclaredAssets(package);
      _copyDirectory(
        source: package.sourceDirectory,
        destination: package.copyDirectory,
      );
      writeDefaultGitignore(package.copyDirectory);
    }
    if (_skippedCredentialPaths.isNotEmpty) {
      print(
        'Left out ${_skippedCredentialPaths.length} credential file(s), which a delivery '
        'must not carry: ${_skippedCredentialPaths.join(', ')}.',
      );
    }
    if (_reportedCredentialPaths.isNotEmpty) {
      print(
        'Copied ${_reportedCredentialPaths.length} file(s) which look like key material, '
        'because a delivery may need them at runtime — check before publishing: '
        '${_reportedCredentialPaths.join(', ')}.',
      );
    }
    if (_prunedAssetCount > 0) {
      print(
        'Left out $_prunedAssetCount file(s) below an asset directory which no manifest '
        'declares (${(_prunedAssetBytes / (1024 * 1024)).toStringAsFixed(1)} MiB). '
        'Flutter bundles only declared assets, so none of it was reachable.',
      );
    }

    // The root of the copy, not just the packages below it. `pub get` resolves from
    // here — a generated workspace manifest makes that explicit — and writes
    // `.dart_tool/` and `pubspec.lock` beside it, so without rules whoever commits the
    // delivery commits both. Written after the packages, so a package sitting at the
    // root keeps the rules it declared.
    writeDefaultGitignore(sourceDirectoriesCopy);
  }

  /// Generates the workspace root `pubspec.yaml` file for the copied sources.
  ///
  /// Packages declaring `resolution: workspace` have to be listed by a root
  /// `pubspec.yaml` file. The original root manifest is reused where available so
  /// that the SDK constraints of the project are preserved.
  ///
  void _initialiseWorkspaceRoot() {
    final workspaceMembers = packages
        .where(
          (package) {
            return package.declaresWorkspaceResolution;
          },
        )
        .map(
          (package) {
            return path.split(package.relativePath).join('/');
          },
        )
        .toList();
    if (workspaceMembers.isEmpty) return;
    final originalRootPubspec = dart_io.File(
      path.join(sourceRoot, 'pubspec.yaml'),
    );
    String contents;
    if (originalRootPubspec.existsSync()) {
      contents = originalRootPubspec.readAsStringSync();
      try {
        // `update` writes the key whether or not the manifest already declares it.
        final editor = yaml_edit.YamlEditor(contents)..update(['workspace'], workspaceMembers);
        contents = editor.toString();
      } catch (e) {
        print('Could not reuse the root pubspec.yaml file, generating one instead: $e');
        contents = _generatedWorkspaceRootContents(workspaceMembers);
      }
    } else {
      contents = _generatedWorkspaceRootContents(workspaceMembers);
    }
    dart_io.File(
      path.join(sourceDirectoriesCopy.path, 'pubspec.yaml'),
    ).writeAsStringSync(contents);
  }

  /// Minimal workspace root manifest listing the given [workspaceMembers].
  ///
  String _generatedWorkspaceRootContents(
    List<String> workspaceMembers,
  ) {
    return <String>[
      'name: obfuscated_workspace',
      '',
      'publish_to: none',
      '',
      'environment:',
      "  sdk: '>=3.10.0'",
      '',
      'workspace:',
      for (final member in workspaceMembers) '  - $member',
      '',
    ].join('\n');
  }

  /// Whether any of the run packages depends on the Flutter SDK.
  ///
  bool get _isFlutterProject {
    return packages.any(
      (package) {
        return package.pubspec.dependencies.containsKey('flutter') || package.pubspec.devDependencies.containsKey('flutter_test');
      },
    );
  }

  /// Runs `pub get` for the copied sources.
  ///
  /// The workspace root is resolved first, followed by every package resolving
  /// independently of it.
  ///
  Future<void> _runPubGet() async {
    final executable = _isFlutterProject ? 'flutter' : 'dart';
    final workingDirectories = <String>[
      if (dart_io.File(path.join(sourceDirectoriesCopy.path, 'pubspec.yaml')).existsSync()) sourceDirectoriesCopy.path,
      for (final package in packages)
        if (!package.declaresWorkspaceResolution) package.copyDirectory.path,
    ];
    for (final workingDirectory in workingDirectories) {
      print('Resolving dependencies in ${path.relative(workingDirectory, from: outputDirectory.path)}...');
      final result = await dart_io.Process.run(
        executable,
        const ['pub', 'get'],
        workingDirectory: workingDirectory,
      );
      if (result.exitCode != 0) {
        print('"$executable pub get" failed in $workingDirectory:\n${result.stdout}\n${result.stderr}');
      }
    }
  }

  /// Allocate output mappings file resources.
  ///
  void _initialiseOutputMappingsFile() {
    outputMappingsFile = dart_io.File(
      path.join(outputDirectory.path, 'mappings.json'),
    );
    outputMappingsFile.createSync(
      recursive: true,
    );
  }

  /// Collects the dependency specifications of the run packages.
  ///
  void _processYamlFiles() {
    for (final package in packages) {
      sourcePackageDependencies.addAll(
        package.pubspec.dependencies,
      );
      sourcePackageDevDependencies.addAll(
        package.pubspec.devDependencies,
      );
      sourcePackageDependencyOverrides.addAll(
        package.pubspec.dependencyOverrides,
      );
      final flutterConfiguration = package.pubspec.flutter;
      if (flutterConfiguration != null) {
        sourcePackageFlutterConfigurations.add(flutterConfiguration);
      }
    }
  }

  /// Contents of the copied `analysis_options.yaml` files, before their exclusions
  /// were relaxed.
  ///
  final _analysisOptionsBackups = <String, String>{};

  /// Removes the `analyzer: exclude:` lists of the copied sources.
  ///
  /// A project commonly excludes its generated sources from `analysis_options.yaml`.
  /// That hides them from linting, and it also hides them from the analyzer session
  /// this tool needs — while the compiler still compiles them. Leaving such a file
  /// unrewritten produces sources which do not compile, so the exclusions are lifted
  /// for the duration of the run and [restoreAnalysisOptions] puts them back.
  ///
  void _relaxAnalysisOptionExcludes() {
    for (final package in packages) {
      final optionsFile = dart_io.File(
        path.join(package.copyDirectory.path, 'analysis_options.yaml'),
      );
      if (!optionsFile.existsSync()) continue;
      final contents = optionsFile.readAsStringSync();
      try {
        final document = yaml.loadYaml(contents);
        if (document is! yaml.YamlMap) continue;
        final analyzerSection = document['analyzer'];
        if (analyzerSection is! yaml.YamlMap || !analyzerSection.containsKey('exclude')) {
          continue;
        }
        final editor = yaml_edit.YamlEditor(contents)..remove(['analyzer', 'exclude']);
        _analysisOptionsBackups[optionsFile.path] = contents;
        optionsFile.writeAsStringSync(editor.toString());
      } catch (e) {
        print('Could not relax the analysis exclusions of ${optionsFile.path}: $e');
      }
    }
  }

  /// Restores the `analysis_options.yaml` files of the copied sources.
  ///
  void restoreAnalysisOptions() {
    _analysisOptionsBackups.forEach(
      (filePath, contents) {
        dart_io.File(filePath).writeAsStringSync(contents);
      },
    );
    _analysisOptionsBackups.clear();
  }

  /// A collection of analysis contexts.
  ///
  late analyzer_context.AnalysisContextCollection analysisContextCollection;

  /// Assign the analysis context collection values.
  ///
  /// A single included path lets the analyzer discover one context per copied
  /// package, matching the resolution the original project uses.
  ///
  void _initialiseAnalysisContextCollections() {
    analysisContextCollection = analyzer_context.AnalysisContextCollection(
      includedPaths: [
        sourceDirectoriesCopy.absolute.path,
      ],
    );
  }

  /// Dart code formatter.
  ///
  final formatter = dart_style.DartFormatter(
    lineEnding: '\n',
    trailingCommas: dart_style.TrailingCommas.preserve,
    languageVersion: dart_style.DartFormatter.latestLanguageVersion,
  );

  /// Instantiate required class resources.
  ///
  Future<void> init() async {
    final parsedArguments = _processArguments(_arguments);

    followPathDependencies = parsedArguments.flag(_followPathDependenciesId);
    stripComments = parsedArguments.flag(_stripCommentsId);
    renameLocals = parsedArguments.flag(_renameLocalsId);
    formatOutput = parsedArguments.flag(_formatId);
    runPubGet = parsedArguments.flag(_pubGetId);
    emitMergedFile = parsedArguments.flag(_mergeId);
    mergeName = parsedArguments.option(_mergeNameId) ?? mergeName;

    final seedArg = parsedArguments.option(_seedId);
    if (seedArg != null) {
      seed = int.parse(seedArg);
    }
    final nameLengthArg = parsedArguments.option(_nameLengthId);
    if (nameLengthArg != null) {
      nameLength = int.parse(nameLengthArg);
      if (nameLength < 4) {
        throw ArgumentError('--name-length must be at least 4.');
      }
    }

    sourceDirectories = _splitOption(parsedArguments.option(_sourceDirectoriesId)).map(
      (directoryPath) {
        return dart_io.Directory(directoryPath);
      },
    ).toList();
    if (sourceDirectories.isEmpty) {
      throw ArgumentError('At least one --src package directory is required.');
    }
    publicApiIdentifiers.addAll(
      _splitOption(parsedArguments.option(_publicApiIdentifierId)),
    );
    cleartextSpecifications.addAll(
      _splitOption(parsedArguments.option(_cleartextId)),
    );

    _initialiseOutputDirectory(
      outputDirectoryArg: parsedArguments.option(_outputDirectoryId)!,
    );
    _initialiseSourceDirectoriesCopy(
      sourceRootArg: parsedArguments.option(_sourceRootId),
    );
    _rewritePathDependencies();
    _initialiseWorkspaceRoot();
    scope = ScopeResolver(
      packages: packages,
      copyRoot: sourceDirectoriesCopy.path,
      sourceRoot: sourceRoot,
      cleartextSpecifications: cleartextSpecifications,
    );
    print('Resolved ${packages.length} package(s), source root $sourceRoot:');
    for (final package in packages) {
      print('  ${package.isCleartext ? 'cleartext ' : 'obfuscate '} ${package.name} (${package.relativePath})');
    }
    if (runPubGet) await _runPubGet();
    _relaxAnalysisOptionExcludes();
    _initialiseOutputMappingsFile();
    _processYamlFiles();
    _initialiseAnalysisContextCollections();
  }
}
