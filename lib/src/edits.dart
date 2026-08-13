import 'dart:io' as dart_io;

import 'package:path/path.dart' as path;

/// A replacement of one range of a source file.
///
class SourceEdit {
  /// Replaces the range from [offset] to [end] with [replacement].
  ///
  SourceEdit({
    required this.offset,
    required this.end,
    required this.replacement,
  });

  /// Offset the replaced range starts at.
  ///
  final int offset;

  /// Offset the replaced range ends at.
  ///
  final int end;

  /// Text written in place of the range.
  ///
  final String replacement;
}

/// Applies [edits] to [contents].
///
/// Edits are applied from the end of the file backwards, so that the offsets of the
/// ones still to come stay valid. Two edits whose ranges overlap are reported through
/// [onConflict] and only the later one in the file is applied: a range cannot be
/// replaced twice, and writing one replacement into text the other already replaced
/// would corrupt the result rather than fail. Ranges which merely touch are applied,
/// since neither reaches into the other.
///
/// Edits agreeing exactly — the same offset and the same replacement, recorded twice —
/// are not reported, as there is no disagreement to surface.
///
String applySourceEdits({
  required String contents,
  required List<SourceEdit> edits,
  void Function(SourceEdit kept, SourceEdit dropped)? onConflict,
}) {
  if (edits.isEmpty) return contents;
  final ordered = List<SourceEdit>.of(edits)..sort((a, b) => b.offset.compareTo(a.offset));
  var result = contents;
  SourceEdit? previous;
  for (final edit in ordered) {
    if (previous != null && edit.end > previous.offset) {
      if (edit.offset != previous.offset || edit.replacement != previous.replacement) {
        onConflict?.call(previous, edit);
      }
      continue;
    }
    previous = edit;
    result = result.substring(0, edit.offset) + edit.replacement + result.substring(edit.end);
  }
  return result;
}

/// Recursively copies the [source] directory to the [destination].
///
/// Build artefacts and tooling state are skipped, and `pubspec.lock` files are left
/// behind so that the copy resolves its dependencies from scratch.
///
/// [skippedPaths] holds canonical directory paths to leave out. A package nested
/// inside the one being copied is written on its own — a nested application beside the
/// library it implements, typically — and copying it here as well would deliver it
/// twice, under two names the same manifest claims.
///
void copySourceDirectory({
  required dart_io.Directory source,
  required dart_io.Directory destination,
  required Set<String> skippedDirectoryNames,
  Set<String> skippedPaths = const <String>{},
}) {
  if (!destination.existsSync()) {
    destination.createSync(recursive: true);
  }
  for (final entity in source.listSync(followLinks: false)) {
    final basename = path.basename(entity.path);
    final newPath = path.join(destination.path, basename);
    if (entity is dart_io.File) {
      if (basename == 'pubspec.lock') continue;
      entity.copySync(newPath);
    } else if (entity is dart_io.Directory) {
      if (skippedDirectoryNames.contains(basename)) continue;
      if (skippedPaths.contains(path.canonicalize(entity.path))) continue;
      copySourceDirectory(
        source: entity,
        destination: dart_io.Directory(newPath),
        skippedDirectoryNames: skippedDirectoryNames,
        skippedPaths: skippedPaths,
      );
    }
  }
}
