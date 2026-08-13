import 'dart:io' as dart_io;

import 'package:path/path.dart' as path;
import 'package:obfuscator/src/config.dart' show skippedDirectoryNames;
import 'package:obfuscator/src/packages.dart';

/// Treatment applied to a source location by an obfuscation run.
///
enum SourceScope {
  /// Declarations are renamed, and comments may be stripped.
  ///
  obfuscated,

  /// Declarations keep their original names and comments, but references to
  /// obfuscated declarations are still rewritten so that the sources compile.
  ///
  cleartext,

  /// Third-party or SDK code, which is neither copied nor rewritten.
  ///
  /// Nothing declared here is ever renamed.
  ///
  external;

  /// Whether the location takes part in the run, i.e. its files are rewritten.
  ///
  bool get isFirstParty {
    return this != SourceScope.external;
  }
}

/// Resolves which treatment applies to a given file or library.
///
class ScopeResolver {
  /// Creates a resolver for the [packages] copied below [copyRoot].
  ///
  /// [cleartextSpecifications] holds package identifiers (e.g. `my_plugin`), or paths
  /// which may be absolute, relative to the working directory, or relative to the
  /// source root (e.g. `packages/my_plugin`, `packages/core/lib/src/models`).
  ///
  ScopeResolver({
    required List<SourcePackage> packages,
    required String copyRoot,
    required String sourceRoot,
    required List<String> cleartextSpecifications,
  }) : _packages = packages,
       _copyRoot = path.canonicalize(copyRoot),
       _cleartextPackageNames = <String>{},
       _cleartextPaths = <String>[] {
    for (final specification in cleartextSpecifications) {
      final trimmed = specification.trim();
      if (trimmed.isEmpty) continue;
      if (packages.any((package) => package.name == trimmed)) {
        _cleartextPackageNames.add(trimmed);
        continue;
      }
      _cleartextPaths.add(
        _resolveCleartextPath(
          specification: trimmed,
          sourceRoot: path.canonicalize(sourceRoot),
        ),
      );
    }
    for (final package in packages) {
      package.isCleartext = _isCleartextPath(
        relativePath: package.relativePath,
        packageName: package.name,
      );
    }
    for (final package in packages) {
      _packagesByName[package.name] = package;
    }
  }

  /// Packages taking part in the run.
  ///
  final List<SourcePackage> _packages;

  /// Directory holding the copied package sources.
  ///
  final String _copyRoot;

  /// Package identifiers whose declarations are kept readable.
  ///
  final Set<String> _cleartextPackageNames;

  /// Source-root relative paths whose declarations are kept readable.
  ///
  final List<String> _cleartextPaths;

  /// Run packages, keyed by their package identifier.
  ///
  final _packagesByName = <String, SourcePackage>{};

  /// Normalises a `--clear` path specification to a source-root relative path.
  ///
  /// A specification may be given as an absolute path, as a path relative to the
  /// working directory, or as a path relative to the resolved source root, so that
  /// `--clear=packages/my_plugin` reads the same whichever directory the run starts from.
  /// Specifications which do not point at anything on disk are kept as written and
  /// matched as plain relative paths.
  ///
  static String _resolveCleartextPath({
    required String specification,
    required String sourceRoot,
  }) {
    for (final candidate in <String>[
      specification,
      path.join(sourceRoot, specification),
    ]) {
      final absoluteCandidate = path.canonicalize(candidate);
      final exists = dart_io.Directory(absoluteCandidate).existsSync() || dart_io.File(absoluteCandidate).existsSync();
      if (!exists) continue;
      final relativePath = path.relative(absoluteCandidate, from: sourceRoot);
      if (relativePath == '..' || relativePath.startsWith('..${path.separator}')) continue;
      return path.normalize(relativePath);
    }
    return path.normalize(
      // A leading separator would make the value absolute and break `relative`.
      specification.startsWith(path.separator) ? specification.substring(1) : specification,
    );
  }

  /// Whether the source-root relative [relativePath] is marked as cleartext.
  ///
  bool _isCleartextPath({
    required String relativePath,
    required String? packageName,
  }) {
    if (packageName != null && _cleartextPackageNames.contains(packageName)) {
      return true;
    }
    final normalised = path.normalize(relativePath);
    for (final cleartextPath in _cleartextPaths) {
      if (normalised == cleartextPath || path.isWithin(cleartextPath, normalised)) {
        return true;
      }
    }
    return false;
  }

  /// Cache of the resolved scopes, keyed by absolute file path.
  ///
  final _scopeCache = <String, SourceScope>{};

  /// Resolves the scope of an absolute [filePath] pointing inside the copied sources.
  ///
  SourceScope scopeOfPath(
    String filePath,
  ) {
    final cached = _scopeCache[filePath];
    if (cached != null) return cached;
    late SourceScope scope;
    if (!path.isWithin(_copyRoot, filePath) || _isGeneratedOutput(filePath) || _isGeneratedLocalisation(filePath)) {
      scope = SourceScope.external;
    } else {
      final relativePath = path.relative(filePath, from: _copyRoot);
      final package = packageOfPath(filePath);
      scope = package == null
          ? SourceScope.external
          : package.isCleartext ||
                _isCleartextPath(
                  relativePath: relativePath,
                  packageName: package.name,
                )
          ? SourceScope.cleartext
          : SourceScope.obfuscated;
    }
    _scopeCache[filePath] = scope;
    return scope;
  }

  /// Whether the path sits in a directory holding build output or tooling state.
  ///
  /// A Dart file may well be generated below one of those — `pub get` writes the
  /// localisation and asset classes of a Flutter application into `.dart_tool`, and
  /// the next build writes them again. Renaming a declaration there would be undone
  /// by that regeneration while the rewritten references kept pointing at the new
  /// name, so the whole directory is treated as somebody else's code.
  ///
  static bool _isGeneratedOutput(
    String filePath,
  ) {
    return path.split(filePath).any(skippedDirectoryNames.contains);
  }

  /// Whether the path sits in a directory the Flutter tool writes localisations to.
  ///
  bool _isGeneratedLocalisation(
    String filePath,
  ) {
    for (final package in _packages) {
      final outputDirectory = package.generatedLocalizationsDirectory;
      if (outputDirectory == null) continue;
      if (path.isWithin(
        path.canonicalize(path.join(package.copyDirectory.path, outputDirectory)),
        filePath,
      )) {
        return true;
      }
    }
    return false;
  }

  /// Resolves the package owning the absolute [filePath], if any.
  ///
  SourcePackage? packageOfPath(
    String filePath,
  ) {
    SourcePackage? best;
    for (final package in _packages) {
      final packagePath = path.canonicalize(package.copyDirectory.path);
      if (filePath == packagePath || path.isWithin(packagePath, filePath)) {
        // Nested packages (e.g. `packages/my_plugin` and `packages/my_app`) are
        // disambiguated by preferring the longest matching directory.
        if (best == null || package.copyDirectory.path.length > best.copyDirectory.path.length) {
          best = package;
        }
      }
    }
    return best;
  }

  /// Resolves the package matching the given [packageName], if any.
  ///
  SourcePackage? packageNamed(
    String packageName,
  ) {
    return _packagesByName[packageName];
  }

  /// Resolves the scope of a library, identified by its [libraryUri].
  ///
  SourceScope scopeOfLibraryUri(
    Uri libraryUri,
  ) {
    switch (libraryUri.scheme) {
      case 'package':
        final segments = libraryUri.pathSegments;
        if (segments.isEmpty) return SourceScope.external;
        final package = packageNamed(segments.first);
        if (package == null) return SourceScope.external;
        return scopeOfPath(
          path.canonicalize(
            path.joinAll(
              [
                package.copyDirectory.path,
                'lib',
                ...segments.skip(1),
              ],
            ),
          ),
        );
      case 'file':
        return scopeOfPath(
          path.canonicalize(
            libraryUri.toFilePath(),
          ),
        );
      default:
        return SourceScope.external;
    }
  }
}
