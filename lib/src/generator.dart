import 'dart:convert' as dart_convert;
import 'dart:io' as dart_io;

import 'package:path/path.dart' as path;
import 'package:obfuscator/src/collector.dart';
import 'package:obfuscator/src/comments.dart';
import 'package:obfuscator/src/config.dart';
import 'package:obfuscator/src/edits.dart';
import 'package:obfuscator/src/mappings.dart';
import 'package:obfuscator/src/renamer.dart';
import 'package:obfuscator/src/scope.dart';

/// Object utilised for rewriting the copied sources with the resolved replacement
/// identifiers.
///
class Generator {
  /// Generates an instance of the [collector] data generator with provided [configuration].
  ///
  Generator({
    required Configuration configuration,
    required ObjectCollector collector,
    required Renamer renamer,
  }) : _configuration = configuration,
       _collector = collector,
       _renamer = renamer;

  /// Object defining the basic input options for the obfuscation service.
  ///
  final Configuration _configuration;

  /// Property holding the value of the main object collector.
  ///
  final ObjectCollector _collector;

  /// Resolved replacement identifiers.
  ///
  final Renamer _renamer;

  /// Collection of unobfuscated names and their respective replacement mappings.
  ///
  final _mappings = <Mapping>[];

  /// Occurrences rewritten for each renamed group, keyed by the group root.
  ///
  final _rewriteCounts = <String, int>{};

  /// Occurrences which could not be rewritten, keyed by a human-readable reason.
  ///
  final skipped = <String, int>{};

  /// Rename edits per file, in the coordinates of the analysed contents.
  ///
  /// Exposed so that the merged output can apply them itself: it needs the analysed
  /// contents anyway, and rewriting from the same coordinates is the only way to
  /// combine renaming with anything else.
  ///
  late final Map<String, List<SourceEdit>> renameEdits = _computeRenameEdits();

  /// Resolves and verifies the rename edits of every analysed file.
  ///
  Map<String, List<SourceEdit>> _computeRenameEdits() {
    final contentsByFile = <String, String>{
      for (final source in _collector.objectCollectorSources) source.file.path: source.resolvedUnitResult.content,
    };
    final editsByFile = <String, List<SourceEdit>>{};
    for (final reference in _collector.references) {
      final group = _renamer.groupFor(reference.element);
      final replacement = group?.replacementName;
      if (group == null || replacement == null) continue;
      if (group.originalName != reference.lexeme) {
        // The written identifier disagrees with the one the group was formed around,
        // which means the occurrence was attributed to the wrong element.
        skipped['identifier mismatch'] = (skipped['identifier mismatch'] ?? 0) + 1;
        continue;
      }
      final contents = contentsByFile[reference.filePath];
      if (contents == null) continue;
      final end = reference.offset + reference.length;
      // An occurrence whose written text disagrees with what was analysed is left
      // alone: rewriting it would corrupt the file rather than rename anything.
      if (end > contents.length || contents.substring(reference.offset, end) != reference.lexeme) {
        skipped['unexpected file contents'] = (skipped['unexpected file contents'] ?? 0) + 1;
        print(
          'Skipped a rewrite of "${reference.lexeme}" at ${reference.filePath}:${reference.offset}: '
          'the file contents do not match the analysed sources.',
        );
        continue;
      }
      (editsByFile[reference.filePath] ??= <SourceEdit>[]).add(
        SourceEdit(offset: reference.offset, end: end, replacement: replacement),
      );
      _rewriteCounts[group.rootKey] = (_rewriteCounts[group.rootKey] ?? 0) + 1;
    }
    return editsByFile;
  }

  /// Replaces the copied file contents with the resolved replacement identifiers.
  ///
  Future<void> processCopiedSourceDirectories() async {
    int processed = 0;
    for (final source in _collector.objectCollectorSources) {
      final filePath = source.file.path;
      var contents = applySourceEdits(
        contents: source.resolvedUnitResult.content,
        edits: renameEdits[filePath] ?? const <SourceEdit>[],
        onConflict: (kept, dropped) {
          skipped['conflicting rewrites'] = (skipped['conflicting rewrites'] ?? 0) + 1;
          print(
            'Two rewrites disagree at $filePath:${kept.offset}: '
            '"${kept.replacement}" was kept over "${dropped.replacement}".',
          );
        },
      );
      // Comments are only stripped where the sources are being obfuscated; a
      // cleartext location is meant to stay readable.
      if (_configuration.stripComments && source.scope == SourceScope.obfuscated) {
        contents = CommentStripper.strip(contents);
        if (!_configuration.formatOutput) {
          contents = CommentStripper.tidy(contents);
        }
      }
      if (_configuration.formatOutput) {
        try {
          contents = _configuration.formatter.format(contents);
        } catch (e) {
          print('Could not format $filePath, writing it unformatted: $e');
        }
      }
      await source.file.writeAsString(contents);
      processed++;
      if (processed % 100 == 0) {
        print('Rewrote $processed/${_collector.objectCollectorSources.length} file(s)...');
      }
    }
    print('Rewrote $processed file(s).');
    await _recordMappings();
    if (skipped.isNotEmpty) {
      print('Skipped occurrences: ${skipped.entries.map((entry) => '${entry.key} (${entry.value})').join(', ')}.');
    }
  }

  /// Records the source code mappings to the output mappings file.
  ///
  Future<void> _recordMappings() async {
    for (final group in _renamer.groups.values) {
      final replacement = group.replacementName;
      if (replacement == null) continue;
      final declaration =
          _renamer.declarationOf(group.rootKey) ??
          group.memberKeys
              .map(
                (key) {
                  return _renamer.declarationOf(key);
                },
              )
              .where(
                (candidate) {
                  return candidate != null;
                },
              )
              .firstOrNull;
      _mappings.add(
        Mapping(
          id: group.originalName!,
          replacementId: replacement,
          kind: group.kind!.name,
          declarationFilePath: declaration == null
              ? null
              : path.relative(
                  declaration.filePath,
                  from: _configuration.sourceDirectoriesCopy.path,
                ),
          declarationOffset: declaration?.offset,
          occurrenceCount: _rewriteCounts[group.rootKey] ?? 0,
          groupSize: group.memberKeys.length,
        ),
      );
    }
    _mappings.sort(
      (a, b) {
        return a.id.compareTo(b.id);
      },
    );
    await _configuration.outputMappingsFile.writeAsString(
      const dart_convert.JsonEncoder.withIndent('  ').convert(
        _mappings.map(
          (mapping) {
            return mapping.toJson();
          },
        ).toList(),
      ),
    );
    print('Recorded ${_mappings.length} mapping(s) to ${_configuration.outputMappingsFile.path}.');
  }

  /// Writes a report of the declarations which kept their original identifiers.
  ///
  Future<void> writeRetainedIdentifiersReport() async {
    final reportFile = dart_io.File(
      path.join(_configuration.outputDirectory.path, 'retained.json'),
    );
    final retained = <Map<String, dynamic>>[];
    for (final group in _renamer.groups.values) {
      if (!group.isPinned) continue;
      final declaration = group.memberKeys
          .map(
            (key) {
              return _renamer.declarationOf(key);
            },
          )
          .where(
            (candidate) {
              return candidate != null;
            },
          )
          .firstOrNull;
      // Only declarations found in the analysed sources are worth reporting;
      // third-party members were never candidates for renaming.
      if (declaration == null) continue;
      retained.add(
        {
          'id': group.originalName,
          'reason': group.pinReason,
          'declarationFilePath': path.relative(
            declaration.filePath,
            from: _configuration.sourceDirectoriesCopy.path,
          ),
        },
      );
    }
    retained.sort(
      (a, b) {
        return '${a['id']}'.compareTo('${b['id']}');
      },
    );
    await reportFile.writeAsString(
      const dart_convert.JsonEncoder.withIndent('  ').convert(retained),
    );
    print('Recorded ${retained.length} retained identifier(s) to ${reportFile.path}.');
  }
}
