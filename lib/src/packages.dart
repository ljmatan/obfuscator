import 'dart:io' as dart_io;

import 'package:path/path.dart' as path;
import 'package:pubspec_parse/pubspec_parse.dart' as pubspec_parse;
import 'package:yaml/yaml.dart' as yaml;

/// A single Dart or Flutter package taking part in an obfuscation run.
///
/// The obfuscator never edits the original sources; every package is copied to
/// [copyDirectory] first, and all rewrites are applied to the copy.
///
class SourcePackage {
  /// Defines a package located at [sourceDirectory] and copied to [copyDirectory].
  ///
  SourcePackage({
    required this.name,
    required this.sourceDirectory,
    required this.copyDirectory,
    required this.relativePath,
    required this.pubspec,
    required this.declaresWorkspaceResolution,
    required this.isExplicitlyRequested,
  });

  /// Package identifier, as declared with the `name` field of its `pubspec.yaml` file.
  ///
  final String name;

  /// Original, never-modified location of the package.
  ///
  final dart_io.Directory sourceDirectory;

  /// Location the package sources are copied to, and where the rewrites are applied.
  ///
  final dart_io.Directory copyDirectory;

  /// Package location relative to the resolved source root, e.g. `packages/my_app`.
  ///
  /// The same relative layout is reproduced inside the output directory so that
  /// relative `path:` dependencies and workspace resolution keep working.
  ///
  final String relativePath;

  /// Parsed contents of the package `pubspec.yaml` file.
  ///
  final pubspec_parse.Pubspec pubspec;

  /// Whether the package `pubspec.yaml` file declares `resolution: workspace`.
  ///
  /// Such packages have to be listed by the `workspace` field of a root
  /// `pubspec.yaml` file, which is generated for the copied sources.
  ///
  final bool declaresWorkspaceResolution;

  /// Whether the package was named with the `--src` argument, as opposed to
  /// having been pulled in as a transitive `path:` dependency.
  ///
  final bool isExplicitlyRequested;

  /// Whether the package sources are kept readable (not obfuscated).
  ///
  /// Assigned once the scope specifications are resolved.
  ///
  bool isCleartext = false;

  /// Package-relative directory the Flutter tool writes localisation sources to,
  /// or `null` if the package does not ask for them to be generated.
  ///
  /// A package declaring `flutter: generate: true` has its localisation classes
  /// written by `pub get` and rewritten by every build, so whatever the obfuscator
  /// puts there is replaced before it is ever compiled.
  ///
  String? generatedLocalizationsDirectory;

  @override
  String toString() {
    return '$name ($relativePath)';
  }
}

/// Discovers the packages participating in an obfuscation run.
///
/// Given the directories requested with the `--src` argument, the resolver
/// optionally follows relative `path:` dependencies so that a single entry point
/// package is enough to describe a whole application.
///
class PackageResolver {
  /// Discovers packages starting from the [requestedDirectories].
  ///
  PackageResolver({
    required List<dart_io.Directory> requestedDirectories,
    required bool followPathDependencies,
  }) : _requestedDirectories = requestedDirectories,
       _followPathDependencies = followPathDependencies;

  /// Directories named with the `--src` argument.
  ///
  final List<dart_io.Directory> _requestedDirectories;

  /// Whether relative `path:` dependencies are resolved and included in the run.
  ///
  final bool _followPathDependencies;

  /// Reads and parses the `pubspec.yaml` file of the package at [directoryPath].
  ///
  /// Returns `null` if the directory holds no `pubspec.yaml` file.
  ///
  static ({pubspec_parse.Pubspec pubspec, bool workspaceResolution})? _readPubspec(
    String directoryPath,
  ) {
    final pubspecFile = dart_io.File(
      path.join(directoryPath, 'pubspec.yaml'),
    );
    if (!pubspecFile.existsSync()) return null;
    final contents = pubspecFile.readAsStringSync();
    final pubspec = pubspec_parse.Pubspec.parse(
      contents,
      lenient: true,
    );
    // `resolution` is not surfaced by `pubspec_parse`, so the raw document is inspected.
    bool workspaceResolution;
    try {
      final document = yaml.loadYaml(contents);
      workspaceResolution = document is yaml.YamlMap && document['resolution'] == 'workspace';
    } catch (e) {
      workspaceResolution = false;
    }
    return (
      pubspec: pubspec,
      workspaceResolution: workspaceResolution,
    );
  }

  /// Resolved package definitions, keyed by their canonical directory path.
  ///
  final _resolved = <String, ({pubspec_parse.Pubspec pubspec, bool workspaceResolution, bool requested})>{};

  /// Recursively collects a package and, optionally, its relative `path:` dependencies.
  ///
  void _collect({
    required String directoryPath,
    required bool requested,
  }) {
    final canonicalPath = path.canonicalize(directoryPath);
    final existing = _resolved[canonicalPath];
    if (existing != null) {
      if (requested && !existing.requested) {
        _resolved[canonicalPath] = (
          pubspec: existing.pubspec,
          workspaceResolution: existing.workspaceResolution,
          requested: true,
        );
      }
      return;
    }
    if (!dart_io.Directory(canonicalPath).existsSync()) {
      throw dart_io.FileSystemException(
        'Source package directory not found',
        canonicalPath,
      );
    }
    final parsed = _readPubspec(canonicalPath);
    if (parsed == null) {
      throw dart_io.FileSystemException(
        'No pubspec.yaml file found for the source package',
        canonicalPath,
      );
    }
    _resolved[canonicalPath] = (
      pubspec: parsed.pubspec,
      workspaceResolution: parsed.workspaceResolution,
      requested: requested,
    );
    _localizationDirectories[canonicalPath] = _readLocalizationsDirectory(
      directoryPath: canonicalPath,
      pubspec: parsed.pubspec,
    );
    if (!_followPathDependencies) return;
    for (final dependencies in <Map<String, pubspec_parse.Dependency>>[
      parsed.pubspec.dependencies,
      parsed.pubspec.dependencyOverrides,
    ]) {
      for (final dependency in dependencies.values) {
        if (dependency is pubspec_parse.PathDependency) {
          _collect(
            directoryPath: path.normalize(
              path.join(canonicalPath, dependency.path),
            ),
            requested: false,
          );
        }
      }
    }
  }

  /// Localisation output directory of each resolved package.
  ///
  final _localizationDirectories = <String, String?>{};

  /// Resolves the directory the Flutter tool generates localisation sources into.
  ///
  /// Returns `null` unless the package asks for them with `flutter: generate: true`.
  /// The location comes from `l10n.yaml`, defaulting to the same `lib/l10n` the
  /// Flutter tool defaults to.
  ///
  static String? _readLocalizationsDirectory({
    required String directoryPath,
    required pubspec_parse.Pubspec pubspec,
  }) {
    if (pubspec.flutter?['generate'] != true) return null;
    var outputDirectory = path.join('lib', 'l10n');
    final configurationFile = dart_io.File(
      path.join(directoryPath, 'l10n.yaml'),
    );
    if (configurationFile.existsSync()) {
      try {
        final document = yaml.loadYaml(configurationFile.readAsStringSync());
        if (document is yaml.YamlMap) {
          final configured = document['output-dir'] ?? document['arb-dir'];
          if (configured is String && configured.isNotEmpty) {
            outputDirectory = path.normalize(configured);
          }
        }
      } catch (e) {
        // The default location is the better guess than nothing.
      }
    }
    return outputDirectory;
  }

  /// Longest directory path shared by all of the [paths].
  ///
  static String commonRootOf(
    Iterable<String> paths,
  ) {
    final segmentLists = paths.map(
      (candidate) {
        return path.split(
          path.canonicalize(candidate),
        );
      },
    ).toList();
    if (segmentLists.isEmpty) return path.current;
    if (segmentLists.length == 1) {
      return path.joinAll(segmentLists.first);
    }
    final shared = <String>[];
    final shortest = segmentLists.map((segments) => segments.length).reduce((a, b) => a < b ? a : b);
    for (int index = 0; index < shortest; index++) {
      final segment = segmentLists.first[index];
      if (segmentLists.every((segments) => segments[index] == segment)) {
        shared.add(segment);
      } else {
        break;
      }
    }
    return path.joinAll(shared);
  }

  /// Resolves the run packages, copying them below [copyRoot].
  ///
  /// [sourceRoot] anchors the relative layout reproduced inside [copyRoot]. When
  /// omitted, the longest shared parent directory of all resolved packages is used.
  ///
  ({List<SourcePackage> packages, String sourceRoot}) resolve({
    required String copyRoot,
    String? sourceRoot,
  }) {
    _resolved.clear();
    for (final directory in _requestedDirectories) {
      _collect(
        directoryPath: directory.path,
        requested: true,
      );
    }
    final resolvedSourceRoot = path.canonicalize(
      sourceRoot ?? commonRootOf(_resolved.keys),
    );
    final packages = <SourcePackage>[];
    for (final entry in _resolved.entries) {
      final relativePath = path.relative(
        entry.key,
        from: resolvedSourceRoot,
      );
      if (relativePath == '..' || relativePath.startsWith('..${path.separator}')) {
        throw ArgumentError(
          'Package "${entry.value.pubspec.name}" at ${entry.key} sits outside of the '
          'resolved source root $resolvedSourceRoot. Pass an explicit --root value.',
        );
      }
      packages.add(
        SourcePackage(
          name: entry.value.pubspec.name,
          sourceDirectory: dart_io.Directory(entry.key),
          copyDirectory: dart_io.Directory(
            path.normalize(
              path.join(copyRoot, relativePath),
            ),
          ),
          relativePath: path.normalize(relativePath),
          pubspec: entry.value.pubspec,
          declaresWorkspaceResolution: entry.value.workspaceResolution,
          isExplicitlyRequested: entry.value.requested,
        )..generatedLocalizationsDirectory = _localizationDirectories[entry.key],
      );
    }
    packages.sort(
      (a, b) {
        return a.relativePath.compareTo(b.relativePath);
      },
    );
    return (
      packages: packages,
      sourceRoot: resolvedSourceRoot,
    );
  }
}
