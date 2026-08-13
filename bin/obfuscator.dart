import 'dart:io' as dart_io;

import 'package:obfuscator/src/collector.dart';
import 'package:obfuscator/src/config.dart';
import 'package:obfuscator/src/generator.dart';
import 'package:obfuscator/src/merger.dart';
import 'package:obfuscator/src/renamer.dart';

void main(
  List<String> arguments,
) async {
  // Generate the runtime configuration.
  final configuration = Configuration.fromArguments(
    arguments: arguments,
  );

  try {
    // Copy the sources, resolve their dependencies, and set up the analysis contexts.
    await configuration.init();

    // Collect the declarations and identifier occurrences of the copied sources.
    final collector = ObjectCollector(
      configuration: configuration,
    );
    await collector.processUnits();

    // Resolve which declarations may be renamed, and to what.
    final renamer = Renamer(
      configuration: configuration,
      collector: collector,
    );
    renamer.resolve();

    // Rewrite the copied sources.
    final generator = Generator(
      configuration: configuration,
      collector: collector,
      renamer: renamer,
    );
    await generator.processCopiedSourceDirectories();
    await generator.writeRetainedIdentifiersReport();

    // Optionally merge the obfuscated sources into a single file.
    if (configuration.emitMergedFile) {
      await ProjectMerger(
        configuration: configuration,
        collector: collector,
        renameEdits: generator.renameEdits,
      ).generateMergedProject();
    }

    // The copied manifests are handed back exactly as they were written.
    configuration.restoreAnalysisOptions();

    print('');
    print('Obfuscated sources written to ${configuration.sourceDirectoriesCopy.path}.');
  } catch (e, stackTrace) {
    dart_io.stderr.writeln('Obfuscation failed: $e');
    dart_io.stderr.writeln(stackTrace);
    dart_io.exitCode = 1;
  }
}
