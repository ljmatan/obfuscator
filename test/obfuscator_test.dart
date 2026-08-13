import 'dart:io' as dart_io;

import 'package:obfuscator/src/comments.dart';
import 'package:obfuscator/src/packages.dart';
import 'package:obfuscator/src/scope.dart';
import 'package:path/path.dart' as path;
import 'package:pubspec_parse/pubspec_parse.dart' as pubspec_parse;
import 'package:test/test.dart';

/// Builds a package definition for the scope resolution tests.
///
SourcePackage _package({
  required String name,
  required String relativePath,
  required String sourceRoot,
  required String copyRoot,
}) {
  return SourcePackage(
    name: name,
    sourceDirectory: dart_io.Directory(path.join(sourceRoot, relativePath)),
    copyDirectory: dart_io.Directory(path.join(copyRoot, relativePath)),
    relativePath: relativePath,
    pubspec: pubspec_parse.Pubspec.parse('name: $name'),
    declaresWorkspaceResolution: true,
    isExplicitlyRequested: false,
  );
}

void main() {
  group('PackageResolver.commonRootOf', () {
    test('returns the shared parent of several paths', () {
      expect(
        PackageResolver.commonRootOf(
          <String>[
            '/repo/apps/storefront',
            '/repo/packages/storefront_ui',
            '/repo/packages/core',
          ],
        ),
        path.canonicalize('/repo'),
      );
    });

    test('returns the path itself for a single entry', () {
      expect(
        PackageResolver.commonRootOf(
          <String>['/repo/core/api'],
        ),
        path.canonicalize('/repo/core/api'),
      );
    });
  });

  group('ScopeResolver', () {
    final sourceRoot = path.canonicalize('/repo');
    final copyRoot = path.canonicalize('/out/source');
    final packages = <SourcePackage>[
      _package(name: 'acme_core', relativePath: path.join('packages', 'core'), sourceRoot: sourceRoot, copyRoot: copyRoot),
      _package(name: 'acme_ui', relativePath: path.join('packages', 'ui'), sourceRoot: sourceRoot, copyRoot: copyRoot),
      _package(name: 'acme_app', relativePath: path.join('packages', 'ui', 'app'), sourceRoot: sourceRoot, copyRoot: copyRoot),
    ];

    ScopeResolver resolverWith(
      List<String> cleartextSpecifications,
    ) {
      for (final package in packages) {
        package.isCleartext = false;
      }
      return ScopeResolver(
        packages: packages,
        copyRoot: copyRoot,
        sourceRoot: sourceRoot,
        cleartextSpecifications: cleartextSpecifications,
      );
    }

    test('obfuscates everything when nothing is marked as cleartext', () {
      final resolver = resolverWith(const <String>[]);
      expect(
        resolver.scopeOfPath(path.join(copyRoot, 'packages', 'core', 'lib', 'core.dart')),
        SourceScope.obfuscated,
      );
      expect(
        resolver.scopeOfPath(path.join(copyRoot, 'packages', 'ui', 'lib', 'ui.dart')),
        SourceScope.obfuscated,
      );
    });

    test('marks a directory and everything below it as cleartext', () {
      final resolver = resolverWith(<String>[path.join('packages', 'ui')]);
      expect(
        resolver.scopeOfPath(path.join(copyRoot, 'packages', 'ui', 'lib', 'ui.dart')),
        SourceScope.cleartext,
      );
      // A nested package below a cleartext path is covered as well.
      expect(
        resolver.scopeOfPath(path.join(copyRoot, 'packages', 'ui', 'app', 'lib', 'main.dart')),
        SourceScope.cleartext,
      );
      expect(
        resolver.scopeOfPath(path.join(copyRoot, 'packages', 'core', 'lib', 'core.dart')),
        SourceScope.obfuscated,
      );
    });

    test('marks a named package as cleartext', () {
      final resolver = resolverWith(const <String>['acme_core']);
      expect(
        resolver.scopeOfPath(path.join(copyRoot, 'packages', 'core', 'lib', 'core.dart')),
        SourceScope.cleartext,
      );
      expect(
        resolver.scopeOfPath(path.join(copyRoot, 'packages', 'ui', 'lib', 'ui.dart')),
        SourceScope.obfuscated,
      );
    });

    test('marks a subdirectory of a package as cleartext', () {
      final resolver = resolverWith(<String>[path.join('packages', 'core', 'lib', 'src', 'models')]);
      expect(
        resolver.scopeOfPath(path.join(copyRoot, 'packages', 'core', 'lib', 'src', 'models', 'model.dart')),
        SourceScope.cleartext,
      );
      expect(
        resolver.scopeOfPath(path.join(copyRoot, 'packages', 'core', 'lib', 'src', 'service.dart')),
        SourceScope.obfuscated,
      );
    });

    test('treats generated build output as external', () {
      final resolver = resolverWith(const <String>[]);
      // `pub get` writes the localisation and asset classes of a Flutter app here,
      // and the next build writes them again, so a rename would not survive.
      expect(
        resolver.scopeOfPath(path.join(copyRoot, 'packages', 'core', '.dart_tool', 'flutter_gen', 'gen_l10n', 'app_localizations.dart')),
        SourceScope.external,
      );
      expect(
        resolver.scopeOfPath(path.join(copyRoot, 'packages', 'core', 'build', 'generated', 'thing.dart')),
        SourceScope.external,
      );
      // A generated file committed to `lib` is a source like any other.
      expect(
        resolver.scopeOfPath(path.join(copyRoot, 'packages', 'core', 'lib', 'models.g.dart')),
        SourceScope.obfuscated,
      );
    });

    test('treats anything outside of the copied sources as external', () {
      final resolver = resolverWith(const <String>[]);
      expect(
        resolver.scopeOfPath(path.join('/elsewhere', 'lib', 'other.dart')),
        SourceScope.external,
      );
      expect(
        resolver.scopeOfLibraryUri(Uri.parse('package:flutter/material.dart')),
        SourceScope.external,
      );
      expect(
        resolver.scopeOfLibraryUri(Uri.parse('dart:core')),
        SourceScope.external,
      );
    });

    test('resolves the scope of a first-party library URI', () {
      final resolver = resolverWith(<String>[path.join('packages', 'ui')]);
      expect(
        resolver.scopeOfLibraryUri(Uri.parse('package:acme_core/src/service.dart')),
        SourceScope.obfuscated,
      );
      expect(
        resolver.scopeOfLibraryUri(Uri.parse('package:acme_ui/ui.dart')),
        SourceScope.cleartext,
      );
    });
  });

  group('CommentStripper', () {
    test('removes documentation and line comments', () {
      final stripped = CommentStripper.strip('''
/// Explains exactly what the renamed class is for.
class Value {
  // Trailing detail.
  final int amount = 0; // Another detail.
}
''');
      expect(stripped, isNot(contains('Explains')));
      expect(stripped, isNot(contains('Trailing detail')));
      expect(stripped, isNot(contains('Another detail')));
      expect(stripped, contains('class Value'));
      expect(stripped, contains('final int amount = 0;'));
    });

    test('keeps analyzer and formatter directives', () {
      final stripped = CommentStripper.strip('''
// ignore_for_file: library_private_types_in_public_api
/// Describes the value.
class Value {
  // ignore: unused_field
  final int _amount = 0;
}
''');
      expect(stripped, contains('ignore_for_file: library_private_types_in_public_api'));
      expect(stripped, contains('ignore: unused_field'));
      expect(stripped, isNot(contains('Describes the value')));
    });

    test('leaves a separator where a block comment joined two tokens', () {
      expect(
        CommentStripper.strip('const int value = 1/* note */+ 2;'),
        'const int value = 1 + 2;',
      );
    });

    test('returns unparseable input unchanged', () {
      const contents = 'class {{{';
      expect(CommentStripper.strip(contents), contents);
    });

    test('collapses the blank lines comment removal leaves behind', () {
      expect(
        CommentStripper.tidy('class Value {}\n\n\n\n'),
        'class Value {}\n',
      );
      expect(
        CommentStripper.tidy('\n\nclass Value {}\n\n\nclass Other {}\n'),
        'class Value {}\n\nclass Other {}\n',
      );
    });
  });
}
