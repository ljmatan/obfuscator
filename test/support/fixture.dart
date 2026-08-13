import 'dart:convert' as dart_convert;
import 'dart:io' as dart_io;

import 'package:path/path.dart' as path;

/// Root of the obfuscator package.
///
/// Resolved by walking up from the working directory: under `dart test`,
/// `Platform.script` points at a generated runner rather than at this file.
///
final String packageRoot = _resolvePackageRoot();

/// Finds the nearest enclosing directory holding the obfuscator entry point.
///
String _resolvePackageRoot() {
  var directory = dart_io.Directory.current.absolute.path;
  while (true) {
    if (dart_io.File(path.join(directory, 'bin', 'obfuscator.dart')).existsSync()) {
      return directory;
    }
    final parent = path.dirname(directory);
    if (parent == directory) {
      throw StateError(
        'Could not locate the obfuscator package root from ${dart_io.Directory.current.path}.',
      );
    }
    directory = parent;
  }
}

/// One renamed identifier, as recorded by a run.
///
class MappingEntry {
  MappingEntry(this.json);

  /// The raw record.
  ///
  final Map<String, dynamic> json;

  /// The original written identifier.
  ///
  String get id => '${json['id']}';

  /// The identifier written in its place.
  ///
  String get replacementId => '${json['replacementId']}';

  /// Category of the renamed declaration.
  ///
  String get kind => '${json['kind']}';

  /// Number of declarations constrained to share the replacement.
  ///
  int get groupSize => json['groupSize'] as int;

  /// Number of rewritten occurrences.
  ///
  int get occurrenceCount => json['occurrenceCount'] as int;
}

/// The output of one obfuscation run, with the readers the assertions need.
///
class ObfuscationResult {
  ObfuscationResult({
    required this.outputDirectory,
    required this.exitCode,
    required this.stdout,
    required this.stderr,
  });

  /// Directory the run wrote to.
  ///
  final String outputDirectory;

  /// Exit code of the command.
  ///
  final int exitCode;

  /// Standard output of the command.
  ///
  final String stdout;

  /// Standard error of the command.
  ///
  final String stderr;

  /// Whether the run succeeded.
  ///
  bool get succeeded => exitCode == 0;

  /// Contents of a file of the obfuscated source tree, by source-root relative path.
  ///
  String source(
    String relativePath,
  ) {
    final file = dart_io.File(
      path.join(outputDirectory, 'source', relativePath),
    );
    if (!file.existsSync()) {
      throw dart_io.FileSystemException('Not in the obfuscated output', file.path);
    }
    return file.readAsStringSync();
  }

  /// Whether the obfuscated source tree holds the given path.
  ///
  bool hasSource(
    String relativePath,
  ) {
    return dart_io.File(
      path.join(outputDirectory, 'source', relativePath),
    ).existsSync();
  }

  /// Contents of a file of the merged output, by merged-root relative path.
  ///
  String merged(
    String relativePath,
  ) {
    final file = dart_io.File(
      path.join(outputDirectory, 'merged', relativePath),
    );
    if (!file.existsSync()) {
      throw dart_io.FileSystemException('Not in the merged output', file.path);
    }
    return file.readAsStringSync();
  }

  /// Whether the merged output holds the given path.
  ///
  bool hasMerged(
    String relativePath,
  ) {
    return dart_io.FileSystemEntity.typeSync(
          path.join(outputDirectory, 'merged', relativePath),
        ) !=
        dart_io.FileSystemEntityType.notFound;
  }

  /// Every recorded rename.
  ///
  late final List<MappingEntry> mappings =
      (dart_convert.jsonDecode(
                dart_io.File(path.join(outputDirectory, 'mappings.json')).readAsStringSync(),
              )
              as List)
          .cast<Map<String, dynamic>>()
          .map(MappingEntry.new)
          .toList();

  /// The rename recorded for [id], or `null` if it kept its name.
  ///
  MappingEntry? mapping(
    String id,
  ) {
    return mappings.where((entry) => entry.id == id).firstOrNull;
  }

  /// The replacement written for [id].
  ///
  String replacementOf(
    String id,
  ) {
    final entry = mapping(id);
    if (entry == null) {
      throw StateError('"$id" was not renamed by this run.');
    }
    return entry.replacementId;
  }

  /// Identifiers which kept their names, mapped to the recorded reason.
  ///
  late final Map<String, String> retained = {
    for (final entry
        in (dart_convert.jsonDecode(
                  dart_io.File(path.join(outputDirectory, 'retained.json')).readAsStringSync(),
                )
                as List)
            .cast<Map<String, dynamic>>())
      '${entry['id']}': '${entry['reason']}',
  };
}

/// A synthetic project the obfuscator is run against.
///
/// Fixtures are plain Dart with no hosted dependencies, so `pub get` resolves them
/// offline and a test costs a process start rather than a download.
///
class Fixture {
  Fixture._(this.root);

  /// Root directory of the fixture.
  ///
  final String root;

  /// Creates a fixture whose files are built from the resolved temporary root.
  ///
  /// The root is needed by any fixture declaring an absolute `path:` dependency.
  ///
  static Fixture createWith({
    required Map<String, String> Function(String root) builder,
    String? prefix,
  }) {
    final directory = dart_io.Directory.systemTemp.createTempSync(prefix ?? 'obfuscator_fixture');
    final fixture = Fixture._(directory.resolveSymbolicLinksSync());
    builder(fixture.root).forEach(
      (relativePath, contents) {
        final file = dart_io.File(path.join(fixture.root, relativePath));
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(contents);
      },
    );
    return fixture;
  }

  /// Absolute path of a fixture file.
  ///
  String pathOf(
    String relativePath,
  ) {
    return path.join(root, relativePath);
  }

  /// Runs the obfuscator against this fixture.
  ///
  ObfuscationResult run({
    required String src,
    List<String> arguments = const <String>[],
    String? out,
  }) {
    final outputDirectory = out ?? path.join(root, '_out');
    final result = dart_io.Process.runSync(
      dart_io.Platform.resolvedExecutable,
      <String>[
        'run',
        path.join(packageRoot, 'bin', 'obfuscator.dart'),
        '--src=${pathOf(src)}',
        '--out=$outputDirectory',
        '--root=$root',
        '--seed=5',
        ...arguments,
      ],
      workingDirectory: packageRoot,
    );
    return ObfuscationResult(
      outputDirectory: outputDirectory,
      exitCode: result.exitCode,
      stdout: '${result.stdout}',
      stderr: '${result.stderr}',
    );
  }

  /// Removes the fixture from disk.
  ///
  void dispose() {
    final directory = dart_io.Directory(root);
    if (directory.existsSync()) {
      directory.deleteSync(recursive: true);
    }
  }
}

/// Analyses a directory with the Dart analyzer, returning its errors.
///
/// Throws if the analyzer did not actually run. A mistyped argument makes
/// `dart analyze` print its usage instead of a report, which would otherwise read
/// as "no errors" and make every assertion built on it vacuous.
///
List<String> analyze(
  String directory,
) {
  final result = dart_io.Process.runSync(
    dart_io.Platform.resolvedExecutable,
    const <String>['analyze', '--no-fatal-warnings', '.'],
    workingDirectory: directory,
  );
  final output = '${result.stdout}${result.stderr}';
  // "No issues found.", "1 issue found." and "N issues found." are all reports; the
  // singular form is easy to miss, and treating it as no report at all turns a single
  // error into a thrown state rather than a readable failure.
  if (!output.contains('issue found') && !output.contains('issues found')) {
    throw StateError('dart analyze did not produce a report in $directory:\n$output');
  }
  return output.split('\n').where(
    (line) {
      return line.trimLeft().startsWith('error');
    },
  ).toList();
}
