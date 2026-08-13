import 'package:test/test.dart';

import 'support/fixture.dart';
import 'support/sources.dart';

/// End-to-end tests of the rename engine.
///
/// Each group runs the CLI once against the shared three package fixture and asserts
/// against the rewritten sources and the reports, because what matters is the output
/// a delivery is cut from rather than any one internal step.
///
void main() {
  group('everything obfuscated', () {
    late Fixture fixture;
    late ObfuscationResult result;

    setUpAll(() {
      fixture = Fixture.createWith(builder: fxFiles);
      result = fixture.run(
        src: 'plugin/app',
        arguments: const <String>['--pub=FxCacheEntry'],
      );
    });

    tearDownAll(() => fixture.dispose());

    test('the run succeeds and resolves the whole path dependency closure', () {
      expect(result.succeeded, isTrue, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stdout, contains('fx_core'));
      expect(result.stdout, contains('fx_plugin'));
      expect(result.stdout, contains('fx_app'));
    });

    test('the output analyses without errors', () {
      for (final package in const <String>['core', 'plugin', 'plugin/app']) {
        expect(
          analyze('${result.outputDirectory}/source/$package'),
          isEmpty,
          reason: 'errors in $package',
        );
      }
    });

    test('an absolute path dependency is rewritten to resolve inside the copy', () {
      final pubspec = result.source('plugin/pubspec.yaml');
      expect(pubspec, isNot(contains(fixture.root)));
      expect(pubspec, contains('path: ../core'));
    });

    test('a package nested inside another is copied once', () {
      expect(result.hasSource('plugin/app/lib/main.dart'), isTrue);
      expect(
        result.hasSource('plugin/app/app/lib/main.dart'),
        isFalse,
        reason: 'the nested package was copied twice',
      );
    });

    test('every delivered package declares ignore rules', () {
      // A delivery whose recipient commits `build/` on their first commit is a defect,
      // so a package without rules is given them.
      expect(result.source('plugin/.gitignore'), contains('build/'));
      expect(result.source('plugin/app/.gitignore'), contains('.dart_tool/'));
    });

    test('only the assets a manifest declares are copied', () {
      // Declared: kept, or the delivery cannot render.
      expect(result.hasSource('core/assets/fonts/Fx-Regular.ttf'), isTrue);
      expect(result.hasSource('core/assets/images/logo.png'), isTrue);
      // Undeclared: Flutter never bundles it, so carrying it costs size for nothing.
      expect(
        result.hasSource('core/assets/other_plugin/huge.bin'),
        isFalse,
        reason: 'an undeclared asset was copied',
      );
      expect(result.hasSource('core/assets/other_plugin/nested/also_huge.bin'), isFalse);
      expect(result.hasSource('core/assets/README.md'), isFalse);
      // Reported rather than silently dropped.
      expect(result.stdout, contains('which no manifest declares'));
    });

    test('a package declaring no assets keeps every file', () {
      // Pruning applies only below a declared asset directory. `plugin` declares none,
      // so nothing of it may be left behind on asset grounds.
      expect(result.hasSource('plugin/lib/plugin.dart'), isTrue);
      expect(result.hasSource('plugin/pubspec.yaml'), isTrue);
    });

    test('a credential file is never copied into the delivery', () {
      // The whole point of a file the project refuses to commit is that it does not
      // travel; an obfuscated copy is still something handed to someone else.
      expect(
        result.hasSource('core/.secrets'),
        isFalse,
        reason: 'a credential file was copied into the delivery',
      );
      expect(result.stdout, contains('credential file(s)'));
      // A template is not a credential, and documents what has to be configured.
      expect(result.hasSource('core/.secrets.example'), isTrue);
    });

    test('the root of the copy declares ignore rules too', () {
      // `pub get` resolves from the root and writes `.dart_tool/` and `pubspec.lock`
      // there, which is outside every package and so covered by no package's rules.
      final root = result.source('.gitignore');
      expect(root, contains('.dart_tool/'));
      expect(root, contains('build/'));
    });

    test('ignore rules declared by the input are kept as written', () {
      final gitignore = result.source('core/.gitignore');
      expect(gitignore, contains('# fx_core rules'));
      expect(gitignore, contains('coverage/'));
      expect(
        gitignore,
        isNot(contains('Operating system files')),
        reason: 'the generated rules replaced the ones the input declared',
      );
    });

    test('a nested package consuming the run is left out of the output', () {
      // It is never analysed, so its references keep the identifiers the run
      // renamed. Copying it would deliver sources which cannot resolve them.
      expect(
        result.hasSource('core/consumer/lib/main.dart'),
        isFalse,
        reason: 'the nested consumer would be delivered referencing renamed identifiers',
      );
      expect(result.stdout, contains('Skipped core/consumer'));
      expect(result.stdout, contains('depends on one of its packages'));
    });

    test('a nested package independent of the run is copied as written', () {
      expect(
        result.hasSource('core/vendor/tool/lib/main.dart'),
        isTrue,
        reason: 'a vendored build tool has to survive the copy',
      );
      final tool = result.source('core/vendor/tool/lib/main.dart');
      expect(tool, contains('class FxVendoredTask'));
      expect(tool, contains('void runTask()'));
      // Untouched rather than merely unrenamed: its comments are still there.
      expect(tool, contains('Run by the build'));
    });

    test('types, members and top-level declarations are renamed', () {
      final core = result.source('core/lib/core.dart');
      for (final declaration in const <String>[
        'abstract class FxService',
        'class FxServiceImpl',
        'class FxModel',
        'enum FxMode',
        'extension FxStringX',
        'int fxAdd(',
        'void dropMe(',
      ]) {
        expect(core, isNot(contains(declaration)), reason: '"$declaration" survived');
      }
      for (final id in const <String>['FxService', 'FxModel', 'FxMode', 'FxStringX', 'fxAdd', 'dropMe', 'twice', 'encode']) {
        expect(result.mapping(id), isNotNull, reason: '$id was not renamed');
      }
      // The identifier survives inside a string literal, which is never edited.
      expect(core, contains("'FxService'"));
    });

    test('an override chain is renamed as one group', () {
      // Declared in FxService, overridden in FxServiceImpl and again in FxPlugin.
      for (final id in const <String>['label', 'perform']) {
        final entry = result.mapping(id)!;
        expect(entry.groupSize, greaterThanOrEqualTo(3), reason: '$id group: ${entry.groupSize}');
        expect(
          result.source('plugin/lib/plugin.dart'),
          contains(entry.replacementId),
          reason: 'the override in the plugin did not follow $id',
        );
      }
    });

    test('a member declared outside the run keeps its name', () {
      expect(result.mapping('toString'), isNull);
      expect(result.retained['toString'], isNotNull);
      expect(result.source('core/lib/core.dart'), contains('String toString()'));
    });

    test('the reserved runtime identifiers keep their names', () {
      for (final id in const <String>['toJson', 'main']) {
        expect(result.mapping(id), isNull, reason: '$id was renamed');
      }
      expect(result.source('core/lib/core.dart'), contains('toJson()'));
      expect(result.source('plugin/app/lib/main.dart'), contains('void main()'));
    });

    test('an annotated declaration keeps its name, an unannotated sibling does not', () {
      expect(result.mapping('keepMe'), isNull);
      expect(result.retained['keepMe'], contains('public API'));
      expect(result.mapping('dropMe'), isNotNull);
    });

    test('naming a type with --pub keeps its members too', () {
      expect(result.mapping('FxCacheEntry'), isNull);
      expect(result.mapping('sessionToken'), isNull, reason: 'a persisted key was renamed');
      expect(result.mapping('themeMode'), isNull, reason: 'a persisted key was renamed');
      final core = result.source('core/lib/core.dart');
      expect(core, contains('enum FxCacheEntry'));
      expect(core, contains('sessionToken'));
    });

    test('an enum which is only compared is renamed, constants included', () {
      expect(result.mapping('FxMode'), isNotNull);
      expect(result.mapping('first'), isNotNull);
      expect(result.mapping('second'), isNotNull);
    });

    test('a named parameter of a function type keeps its name', () {
      expect(result.mapping('message'), isNull);
      expect(result.retained['message'], contains('function type'));
      expect(result.source('core/lib/core.dart'), contains('String message'));
      expect(result.source('plugin/app/lib/main.dart'), contains('message'));
    });

    test('a field, its accessors and its initialising formal share one name', () {
      final title = result.mapping('title')!;
      final core = result.source('core/lib/core.dart');
      // The initialising formal and the field itself.
      expect(core, contains('this.${title.replacementId}'));
      // The named argument at the call sites in the other packages.
      expect(result.source('plugin/lib/plugin.dart'), contains('${title.replacementId}:'));
      expect(result.source('plugin/app/lib/main.dart'), contains('${title.replacementId}:'));
    });

    test('a private field stays private and its accessors follow', () {
      final secret = result.mapping('_secret')!;
      expect(secret.replacementId, startsWith('_'));
      final accessor = result.mapping('secret')!;
      expect(accessor.replacementId, isNot(startsWith('_')));
      expect(result.source('plugin/app/lib/main.dart'), contains(accessor.replacementId));
    });

    test('an assignment and an increment target are rewritten', () {
      final count = result.mapping('count')!;
      final app = result.source('plugin/app/lib/main.dart');
      expect(app, contains('${count.replacementId} = 3'));
      expect(app, contains('${count.replacementId}++'));
    });

    test('an operator keeps its symbol', () {
      expect(result.source('core/lib/core.dart'), contains('operator +'));
    });

    test('an import prefix is renamed', () {
      final core = result.source('core/lib/core.dart');
      expect(core, isNot(contains('as convert;')));
      expect(core, isNot(contains('convert.jsonEncode')));
      expect(core, contains('jsonEncode('));
      expect(result.mapping('convert')?.kind, 'importPrefixDeclaration');
    });

    test('comments are stripped from obfuscated sources', () {
      final core = result.source('core/lib/core.dart');
      expect(core, isNot(contains('Overridden by every implementation')));
      expect(core, isNot(contains('///')));
    });

    test('string literals are never edited', () {
      final core = result.source('core/lib/core.dart');
      // JSON keys are wire format and have to survive untouched.
      expect(core, contains("'title'"));
      expect(core, contains("'kind'"));
      expect(core, contains("'hidden'"));
    });

    test('the reports account for what happened', () {
      expect(result.mappings, isNotEmpty);
      expect(result.retained, isNotEmpty);
      for (final entry in result.mappings) {
        expect(entry.occurrenceCount, greaterThan(0), reason: '${entry.id} was never written');
        expect(entry.replacementId, isNot(entry.id));
      }
    });
  });

  group('a package kept cleartext', () {
    late Fixture fixture;
    late ObfuscationResult result;

    setUpAll(() {
      fixture = Fixture.createWith(builder: fxFiles);
      result = fixture.run(
        src: 'plugin/app',
        arguments: const <String>['--clear=plugin'],
      );
    });

    tearDownAll(() => fixture.dispose());

    test('the output analyses without errors', () {
      expect(result.succeeded, isTrue, reason: '${result.stdout}\n${result.stderr}');
      for (final package in const <String>['core', 'plugin', 'plugin/app']) {
        expect(analyze('${result.outputDirectory}/source/$package'), isEmpty, reason: 'errors in $package');
      }
    });

    test('cleartext declarations and comments are kept', () {
      final plugin = result.source('plugin/lib/plugin.dart');
      expect(plugin, contains('class FxPlugin'));
      expect(plugin, contains('describe()'));
      expect(plugin, contains('Builds a model through a named argument'));
      expect(result.mapping('FxPlugin'), isNull);
      expect(result.retained['FxPlugin'], contains('cleartext'));
    });

    test('cleartext references to obfuscated declarations are still rewritten', () {
      final plugin = result.source('plugin/lib/plugin.dart');
      expect(plugin, isNot(contains('FxServiceImpl')));
      expect(plugin, contains(result.replacementOf('FxServiceImpl')));
      expect(plugin, contains(result.replacementOf('fxAdd')));
    });

    test('a cleartext override pins the name through the whole hierarchy', () {
      // FxPlugin overrides label, and its declaration is kept, so the base
      // declarations in the obfuscated core have to keep the name as well.
      expect(result.mapping('label'), isNull);
      expect(result.source('core/lib/core.dart'), contains('label'));
    });

    test('obfuscated packages are still obfuscated', () {
      expect(result.mapping('FxModel'), isNotNull);
      expect(result.source('core/lib/core.dart'), isNot(contains('class FxModel')));
    });
  });

  group('reproducibility and flags', () {
    test('the same seed produces the same output', () {
      final first = Fixture.createWith(builder: fxFiles);
      final second = Fixture.createWith(builder: fxFiles);
      try {
        final a = first.run(src: 'plugin/app', arguments: const <String>['--seed=99']);
        final b = second.run(src: 'plugin/app', arguments: const <String>['--seed=99']);
        expect(a.succeeded && b.succeeded, isTrue);
        expect(
          a.mappings.map((entry) => '${entry.id}->${entry.replacementId}').toList(),
          b.mappings.map((entry) => '${entry.id}->${entry.replacementId}').toList(),
        );
      } finally {
        first.dispose();
        second.dispose();
      }
    });

    test('--no-strip-comments keeps the comments of obfuscated sources', () {
      final fixture = Fixture.createWith(builder: fxFiles);
      try {
        final result = fixture.run(
          src: 'plugin/app',
          arguments: const <String>['--no-strip-comments'],
        );
        expect(result.succeeded, isTrue);
        expect(result.source('core/lib/core.dart'), contains('///'));
      } finally {
        fixture.dispose();
      }
    });

    test('--no-rename-locals keeps local variables', () {
      final fixture = Fixture.createWith(builder: fxFiles);
      try {
        final result = fixture.run(
          src: 'plugin/app',
          arguments: const <String>['--no-rename-locals'],
        );
        expect(result.succeeded, isTrue);
        expect(result.source('plugin/app/lib/main.dart'), contains('final plugin ='));
        expect(result.source('plugin/lib/plugin.dart'), contains('final model ='));
      } finally {
        fixture.dispose();
      }
    });

    test('an output directory too close to the filesystem root is refused', () {
      final fixture = Fixture.createWith(builder: fxFiles);
      try {
        final result = fixture.run(
          src: 'plugin/app',
          out: '/tmp',
        );
        expect(result.succeeded, isFalse);
        expect('${result.stdout}${result.stderr}', contains('Refusing'));
      } finally {
        fixture.dispose();
      }
    });
  });
}
