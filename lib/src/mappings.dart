/// A record of one renamed declaration, kept so that obfuscated output can be
/// traced back to the sources it was produced from.
///
class Mapping {
  /// Records the rename of [id] to [replacementId].
  ///
  Mapping({
    required this.id,
    required this.replacementId,
    required this.kind,
    required this.declarationFilePath,
    required this.declarationOffset,
    required this.occurrenceCount,
    required this.groupSize,
  });

  /// The original written identifier.
  ///
  final String id;

  /// The identifier written to the obfuscated output.
  ///
  final String replacementId;

  /// Category of the renamed declaration.
  ///
  final String kind;

  /// Source-root relative path of the file declaring the identifier.
  ///
  final String? declarationFilePath;

  /// Offset of the declared identifier within [declarationFilePath].
  ///
  final int? declarationOffset;

  /// Number of rewritten occurrences of the identifier.
  ///
  final int occurrenceCount;

  /// Number of declarations constrained to share the replacement identifier.
  ///
  final int groupSize;

  /// JSON representation of the record.
  ///
  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'replacementId': replacementId,
      'kind': kind,
      'declarationFilePath': declarationFilePath,
      'declarationOffset': declarationOffset,
      'occurrenceCount': occurrenceCount,
      'groupSize': groupSize,
    };
  }
}
