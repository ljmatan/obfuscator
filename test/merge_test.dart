import 'package:test/test.dart';

import 'support/fixture.dart';
import 'support/sources.dart';

/// Tests of the merged library package produced by `--merge`.
///
void main() {
  group('merged library package', () {
    late Fixture fixture;
    late ObfuscationResult result;

    setUpAll(() {
      fixture = Fixture.createWith(builder: fxMergeFiles);
      result = fixture.run(
        src: 'lib_b/app',
        arguments: const <String>['--merge'],
      );
    });

    tearDownAll(() => fixture.dispose());

    test('the libraries are merged and the application is kept beside them', () {
      expect(result.succeeded, isTrue, reason: '${result.stdout}\n${result.stderr}');
      expect(result.hasMerged('merged_app/lib/merged.dart'), isTrue);
      expect(result.hasMerged('merged_app/pubspec.yaml'), isTrue);
      expect(result.hasMerged('fx_merge_app/lib/main.dart'), isTrue);
      // The merged libraries are gone as packages of their own.
      expect(result.hasMerged('fx_a'), isFalse);
      expect(result.hasMerged('fx_b'), isFalse);
    });

    test('both packages of the merged output analyse without errors', () {
      for (final package in const <String>['merged_app', 'fx_merge_app']) {
        expect(
          analyze('${result.outputDirectory}/merged/$package'),
          isEmpty,
          reason: 'errors in $package',
        );
      }
    });

    test('the application depends on the merged library and imports it', () {
      final pubspec = result.merged('fx_merge_app/pubspec.yaml');
      expect(pubspec, contains('merged_app:'));
      expect(pubspec, contains('path: ../merged_app'));
      expect(pubspec, isNot(contains('fx_b:')));
      expect(
        result.merged('fx_merge_app/lib/main.dart'),
        contains("import 'package:merged_app/merged.dart'"),
      );
    });

    test('every package of the merged output declares ignore rules', () {
      // The merged package is generated, so nothing carries rules into it.
      expect(result.merged('merged_app/.gitignore'), contains('build/'));
      expect(result.merged('fx_merge_app/.gitignore'), contains('.dart_tool/'));
      // And the root the packages sit in, which is what a delivery is committed from.
      expect(result.merged('.gitignore'), contains('.dart_tool/'));
    });

    test('a prefix naming a merged library is dropped along with its references', () {
      // fx_b reached fx_a only through a prefix. The import is gone, so the prefix
      // declares nothing and every reference through it has to be unqualified.
      final merged = result.merged('merged_app/lib/merged.dart');
      final prefix = result.replacementOf('fx');
      expect(merged, isNot(contains('$prefix.')), reason: 'the prefix outlived its import');
      // The references themselves survive, unqualified.
      final thing = result.replacementOf('AThing');
      expect(merged, contains('$thing('));
    });

    test('a prefix naming the merged library from outside it is kept', () {
      // The application imported fx_b under a prefix, and its references were renamed
      // to match. Repointing that import without the prefix would orphan them.
      final prefix = result.replacementOf('fxb');
      expect(
        result.merged('fx_merge_app/lib/main.dart'),
        contains("import 'package:merged_app/merged.dart' as $prefix;"),
      );
      expect(result.merged('fx_merge_app/lib/main.dart'), contains('$prefix.'));
    });

    test('no directive of a merged library survives in the merged file', () {
      final merged = result.merged('merged_app/lib/merged.dart');
      expect(merged, isNot(contains('part of')));
      expect(merged, isNot(contains("part '")));
      expect(merged, isNot(contains('package:fx_a/')));
      expect(merged, isNot(contains('package:fx_b/')));
    });

    test('a declaration written in a part is inlined', () {
      // The part declares APartThing, which the merged library has to hold.
      final merged = result.merged('merged_app/lib/merged.dart');
      expect(merged, contains(result.replacementOf('APartThing')));
      expect(merged, contains(result.replacementOf('describe')));
    });

    test('a conditionally selected library is kept beside the merged file', () {
      // Both branches declare platformName, so neither may be merged in.
      expect(result.hasMerged('merged_app/lib/b_native.dart'), isTrue);
      expect(result.hasMerged('merged_app/lib/b_web.dart'), isTrue);
      final merged = result.merged('merged_app/lib/merged.dart');
      expect(merged, contains('if (dart.library.js_interop)'));
      expect(merged, contains("'b_native.dart'"));
    });

    test('the branches of a conditional directive share one name', () {
      final platformName = result.replacementOf('platformName');
      expect(result.merged('merged_app/lib/b_native.dart'), contains(platformName));
      expect(result.merged('merged_app/lib/b_web.dart'), contains(platformName));
      expect(result.merged('fx_merge_app/lib/main.dart'), contains(platformName));
    });

    test('declared assets are copied and their references rewritten', () {
      expect(result.hasMerged('merged_app/assets/logo.txt'), isTrue);
      expect(result.hasMerged('merged_app/assets/extra.txt'), isTrue);
      final merged = result.merged('merged_app/lib/merged.dart');
      expect(merged, contains("'packages/merged_app/assets/logo.txt'"));
      expect(merged, isNot(contains('packages/fx_a/')));
    });

    test('the asset and plugin configuration is carried into the merged pubspec', () {
      final pubspec = result.merged('merged_app/pubspec.yaml');
      expect(pubspec, contains('assets:'));
      expect(pubspec, contains('- assets/'));
      // A `plugin` declaration registers native code and cannot be dropped.
      expect(pubspec, contains('plugin:'));
      expect(pubspec, contains('SomePluginClass'));
    });

    test('the ignore directives are consolidated', () {
      final merged = result.merged('merged_app/lib/merged.dart');
      // One file-wide directive, hoisted to the top.
      expect(merged.split('\n').first, startsWith('// ignore_for_file:'));
      expect(merged, contains('unused_element'));
      expect(
        RegExp('ignore_for_file').allMatches(merged).length,
        1,
        reason: 'the file-wide directives were not consolidated',
      );
      // The per-line ignore the file-wide directive subsumes is dropped.
      expect(merged, isNot(contains('// ignore: unused_element')));
    });

    test('the obfuscated sources are still emitted alongside the merge', () {
      expect(result.hasSource('lib_a/lib/a.dart'), isTrue);
      expect(result.hasSource('lib_b/app/lib/main.dart'), isTrue);
    });
  });

  group('merged library with a package kept cleartext', () {
    late Fixture fixture;
    late ObfuscationResult result;

    setUpAll(() {
      fixture = Fixture.createWith(builder: fxMergeFiles);
      result = fixture.run(
        src: 'lib_b/app',
        arguments: const <String>['--merge', '--clear=lib_b'],
      );
    });

    tearDownAll(() => fixture.dispose());

    test('the cleartext package is kept beside the merged library', () {
      expect(result.succeeded, isTrue, reason: '${result.stdout}\n${result.stderr}');
      expect(result.hasMerged('fx_b/lib/b.dart'), isTrue);
      expect(result.hasMerged('merged_app/lib/merged.dart'), isTrue);
      // Only the obfuscated library was folded in.
      expect(result.stdout, contains('Merged 1 package(s)'));
    });

    test('every package of the merged output analyses without errors', () {
      for (final package in const <String>['merged_app', 'fx_b', 'fx_merge_app']) {
        expect(
          analyze('${result.outputDirectory}/merged/$package'),
          isEmpty,
          reason: 'errors in $package',
        );
      }
    });

    test('a package nested inside a retained one is not delivered twice', () {
      // The application sits inside the cleartext package in the input, and the merged
      // output is laid out flat, so it is written beside it. Copying it from inside the
      // cleartext package as well would put two packages claiming the same name into
      // one delivery, which no resolution can satisfy.
      expect(result.hasMerged('fx_merge_app/pubspec.yaml'), isTrue);
      expect(
        result.hasMerged('fx_b/app'),
        isFalse,
        reason: 'the nested application was copied into its parent as well',
      );
    });

    test('the cleartext package keeps its declarations and imports the merged library', () {
      final cleartext = result.merged('fx_b/lib/b.dart');
      expect(cleartext, contains('class BThing'));
      expect(cleartext, contains('describe()'));
      expect(cleartext, contains("import 'package:merged_app/merged.dart'"));
      expect(result.mapping('BThing'), isNull);
    });

    test('the cleartext package still refers to the merged declarations by their new names', () {
      final cleartext = result.merged('fx_b/lib/b.dart');
      expect(cleartext, contains(result.replacementOf('AThing')));
      expect(cleartext, isNot(contains('AThing(')));
    });

    test('the application depends on the cleartext package, not on the merged library', () {
      final pubspec = result.merged('fx_merge_app/pubspec.yaml');
      expect(pubspec, contains('fx_b:'));
      expect(pubspec, contains('path: ../fx_b'));
      expect(pubspec, isNot(contains('merged_app:')));
    });

    test('a conditional branch of a cleartext package stays with that package', () {
      expect(result.hasMerged('fx_b/lib/b_native.dart'), isTrue);
      expect(result.hasMerged('merged_app/lib/b_native.dart'), isFalse);
    });
  });

  group('merged library with a command line application', () {
    late Fixture fixture;
    late ObfuscationResult result;

    setUpAll(() {
      fixture = Fixture.createWith(builder: fxServerFiles);
      result = fixture.run(
        src: 'server',
        arguments: const <String>['--merge'],
      );
    });

    tearDownAll(() => fixture.dispose());

    test('a package whose entry point is in bin is kept beside the merged library', () {
      expect(result.succeeded, isTrue, reason: '${result.stdout}\n${result.stderr}');
      // Nothing it declares sits under `lib`, so merging it would have folded none of
      // its sources in and dropped the rest — a delivery with no entry point.
      expect(result.hasMerged('fx_server/bin/server.dart'), isTrue);
      expect(result.hasMerged('merged_app/lib/merged.dart'), isTrue);
    });

    test('the executable is obfuscated but still runnable', () {
      final executable = result.merged('fx_server/bin/server.dart');
      // `main` is reserved, so the entry point survives.
      expect(executable, contains('void main('));
      // What it calls into was renamed, and the reference follows.
      expect(executable, contains(result.replacementOf('FxServerRoutes')));
      expect(executable, isNot(contains('FxServerRoutes')));
      // Route paths and wire keys are string literals, so they are never touched.
      expect(executable, contains("'/api/v0/health'"));
    });

    test('the executable imports the merged library', () {
      expect(
        result.merged('fx_server/bin/server.dart'),
        contains("import 'package:merged_app/merged.dart'"),
      );
      final pubspec = result.merged('fx_server/pubspec.yaml');
      expect(pubspec, contains('merged_app:'));
      expect(pubspec, contains('path: ../merged_app'));
    });

    test('the merged output analyses without errors', () {
      for (final package in const <String>['merged_app', 'fx_server']) {
        expect(
          analyze('${result.outputDirectory}/merged/$package'),
          isEmpty,
          reason: 'errors in $package',
        );
      }
    });

    test("the application's own libraries are folded into its entry point", () {
      // An obfuscated application is delivered as one entry point rather than as a
      // tree of files; only a cleartext one stays readable and separate.
      expect(result.hasMerged('fx_server/bin/support/handler.dart'), isFalse);
      final executable = result.merged('fx_server/bin/server.dart');
      expect(executable, contains(result.replacementOf('FxServerHandler')));
      expect(executable, contains('void main('));
      // The directive naming the absorbed library goes with it.
      expect(executable, isNot(contains("import 'support/handler.dart'")));
    });

    test('a test importing an absorbed library is repointed at the entry point', () {
      final test = result.merged('fx_server/test/handler_test.dart');
      expect(test, contains("import '../bin/server.dart';"));
      expect(test, isNot(contains('support/handler.dart')));
    });
  });
}
