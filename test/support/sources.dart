/// Source files of the fixture used by most of the end-to-end tests.
///
/// The fixture is a three package project shaped like a real one: a core library, a
/// plugin depending on it through an **absolute** path, and an application nested
/// inside the plugin directory. Between them they exercise the constructs the rename
/// engine has to reason about — override chains, field and accessor pairs, named
/// parameters, function types, enums whose names are persisted, operators, import
/// prefixes and annotations.
///
library;

/// The core library package.
///
const fxCorePubspec = '''
name: fx_core
publish_to: none

environment:
  sdk: '>=3.10.0'

flutter:
  assets:
    - assets/images/logo.png
  fonts:
    - family: Fx
      fonts:
        - asset: assets/fonts/Fx-Regular.ttf
''';

/// The core library sources.
///
const fxCoreSource = r'''
import 'dart:convert' as convert;

/// Marks a declaration as one which must keep its identifier.
class NoObfuscation {
  const NoObfuscation();
}

/// Declares the members an implementation has to override.
abstract class FxService {
  /// Overridden by every implementation, so the name has to move as one.
  String get label;

  /// Overridden by every implementation, so the name has to move as one.
  void perform();

  /// Declared by `Object`, so the name cannot move at all.
  @override
  String toString() => 'FxService';

  /// Invoked by `dart:convert` without a static reference.
  Map<String, dynamic> toJson() => <String, dynamic>{'kind': label};

  /// Kept by the annotation rather than by any language rule.
  @NoObfuscation()
  void keepMe() {}

  /// Not annotated, so it is renamed.
  void dropMe() {}
}

/// Overrides the base members.
class FxServiceImpl extends FxService {
  @override
  String get label => 'impl';

  @override
  void perform() {}
}

/// The named parameter of a function type is matched structurally.
typedef FxHandler = void Function({required String message});

/// Constants persisted as storage keys, kept by naming the enum with `--pub`.
enum FxCacheEntry {
  sessionToken,
  themeMode;

  /// Derives the storage key from the constant name.
  String get cacheId => name;
}

/// Constants which are only ever compared, so they may be renamed.
enum FxMode { first, second }

/// Carries a field, its accessors, an initialising formal and a named argument.
class FxModel {
  FxModel({required this.title, this.count = 0});

  /// Set through an initialising formal and a named argument.
  final String title;

  /// Assigned and incremented through references.
  int count;

  String _secret = 'hidden';

  /// Reads the private field.
  String get secret => _secret;

  /// Writes the private field.
  set secret(String value) => _secret = value;

  /// Holds a function type, whose parameter name is part of the type.
  FxHandler? onMessage;

  /// Calls a function-typed value by its parameter name.
  void listen(FxHandler handler) => handler(message: 'hello');

  /// Reached through `jsonEncode`, which calls `toJson` dynamically.
  String encode() => convert.jsonEncode(toJson());

  /// Invoked by `dart:convert` without a static reference.
  Map<String, dynamic> toJson() => <String, dynamic>{'title': title, 'count': count};

  /// Resolved by symbol rather than by name.
  FxModel operator +(FxModel other) {
    return FxModel(title: title + other.title, count: count + other.count);
  }
}

/// A top-level function, renamed along with its call sites.
int fxAdd(int a, int b) => a + b;

/// An extension, whose member is statically dispatched.
extension FxStringX on String {
  /// Doubles the receiver.
  String twice() => this + this;
}
''';

/// The plugin package, depending on the core library by absolute path.
///
String fxPluginPubspec(
  String corePath,
) {
  return '''
name: fx_plugin
publish_to: none

environment:
  sdk: '>=3.10.0'

dependencies:
  fx_core:
    path: $corePath
''';
}

/// The plugin sources.
///
const fxPluginSource = r'''
import 'package:fx_core/core.dart';

// The barrel an application depends on, so the core declarations reach it through
// this package rather than directly.
export 'package:fx_core/core.dart';

/// Overrides a member declared two classes up.
class FxPlugin extends FxServiceImpl {
  @override
  String get label => 'plugin';

  @override
  void perform() {}

  /// Builds a model through a named argument and a top-level function.
  FxModel build() {
    return FxModel(title: 'from plugin', count: fxAdd(1, 2));
  }

  /// Reaches an extension member, an enum constant and a renamed method.
  String describe() {
    final model = build();
    return '${model.encode()}${'x'.twice()}${FxMode.first.name}';
  }
}
''';

/// The application package, nested inside the plugin directory.
///
const fxAppPubspec = '''
name: fx_app
publish_to: none

environment:
  sdk: '>=3.10.0'

dependencies:
  fx_plugin:
    path: ../
''';

/// The application sources.
///
const fxAppSource = r'''
import 'package:fx_plugin/plugin.dart';

void main() {
  final plugin = FxPlugin();
  plugin.perform();
  plugin.keepMe();
  plugin.dropMe();

  final model = FxModel(title: 'app');
  model.count = 3;
  model.count++;
  model.secret = 'set';
  model.onMessage = ({required String message}) {};
  model.listen(({required String message}) {});

  final sum = model + FxModel(title: 'other', count: 1);

  print('${plugin.describe()}${plugin.label}${model.secret}${sum.title}');
  print(FxCacheEntry.sessionToken.cacheId);
  print(FxMode.second.name);
}
''';

/// Manifest of a second application nested inside the core package.
///
/// Nothing the run resolves depends on it, so it is never analysed — but it consumes
/// the core library, and the identifiers it refers to are renamed.
///
const fxNestedConsumerPubspec = '''
name: fx_nested_consumer
publish_to: none

environment:
  sdk: '>=3.10.0'

dependencies:
  fx_core:
    path: ../
''';

/// The nested application's sources.
///
const fxNestedConsumerSource = r'''
import 'package:fx_core/core.dart';

void main() {
  final service = FxServiceImpl();
  service.perform();
  print(service.label);
}
''';

/// Manifest of a tool vendored inside the core package.
///
/// Shaped like a build tool checked into a dependency: it carries its own manifest,
/// is nobody's dependency, and depends on nothing of the project. A build may invoke
/// it, so it has to survive the copy exactly as written.
///
const fxVendoredToolPubspec = '''
name: fx_vendored_tool
publish_to: none

environment:
  sdk: '>=3.10.0'
''';

/// The vendored tool's sources.
///
const fxVendoredToolSource = r'''
/// Run by the build rather than by the program, and self-contained.
class FxVendoredTask {
  /// Kept as written, since the run never resolves this package.
  void runTask() {}
}

void main() {
  FxVendoredTask().runTask();
}
''';

/// Files of the three package fixture, keyed by their path below the fixture root.
///
Map<String, String> fxFiles(
  String fixtureRoot,
) {
  return <String, String>{
    'core/pubspec.yaml': fxCorePubspec,
    'core/lib/core.dart': fxCoreSource,
    // The manifest declares one font and one asset file. Everything else below
    // `assets/` is unreachable at runtime, and must not be carried into the delivery —
    // in a real workspace that difference was 1.1 GB of a sibling plugin's media.
    'core/assets/fonts/Fx-Regular.ttf': 'font',
    'core/assets/images/logo.png': 'logo',
    'core/assets/other_plugin/huge.bin': 'not declared, not reachable',
    'core/assets/other_plugin/nested/also_huge.bin': 'not declared either',
    'core/assets/README.md': 'not declared',
    // A credential the project keeps out of version control. Copying it into a
    // delivery hands it to whoever receives the delivery.
    'core/.secrets': "TOKEN='super-secret-value'\n",
    // Its template, which documents the keys and is meant to travel.
    'core/.secrets.example': "TOKEN=''\n",
    // Declared by the input, so the run has to carry it over rather than replace it.
    // `plugin` declares none, and has to be delivered with rules regardless.
    'core/.gitignore': '# fx_core rules\nbuild/\ncoverage/\n',
    // A package nested inside the run which consumes it, and one which does not.
    // The first cannot be delivered as written, the second has to be.
    'core/consumer/pubspec.yaml': fxNestedConsumerPubspec,
    'core/consumer/lib/main.dart': fxNestedConsumerSource,
    'core/vendor/tool/pubspec.yaml': fxVendoredToolPubspec,
    'core/vendor/tool/lib/main.dart': fxVendoredToolSource,
    // Declared as an absolute path, which the copy has to rewrite to stay inside it.
    'plugin/pubspec.yaml': fxPluginPubspec('$fixtureRoot/core'),
    'plugin/lib/plugin.dart': fxPluginSource,
    'plugin/app/pubspec.yaml': fxAppPubspec,
    'plugin/app/lib/main.dart': fxAppSource,
  };
}

/// Files of a fixture exercising the merged output: declared assets, a
/// package-qualified asset reference, and a library selected by a conditional import.
///
Map<String, String> fxMergeFiles(
  String fixtureRoot,
) {
  return <String, String>{
    'lib_a/pubspec.yaml': '''
name: fx_a
publish_to: none

environment:
  sdk: '>=3.10.0'

flutter:
  assets:
    - assets/
  plugin:
    platforms:
      some_platform:
        pluginClass: SomePluginClass
''',
    'lib_a/assets/logo.txt': 'logo',
    'lib_a/assets/extra.txt': 'extra',
    'lib_a/lib/a.dart': r'''
// ignore_for_file: unused_element

/// Names its own asset the way a package has to.
const aLogoPath = 'packages/fx_a/assets/logo.txt';

/// A declaration reached from the other library.
class AThing {
  AThing(this.tag);

  final String tag;

  // ignore: unused_element
  String _unused() => tag;
}

part 'a_part.dart';
''',
    'lib_a/lib/a_part.dart': r'''
part of 'a.dart';

/// Declared in a part, so the merge has to inline it.
class APartThing {
  String describe() => 'part';
}
''',
    'lib_b/pubspec.yaml': '''
name: fx_b
publish_to: none

environment:
  sdk: '>=3.10.0'

dependencies:
  fx_a:
    path: ../lib_a
''',
    'lib_b/lib/b.dart': r'''
import 'package:fx_a/a.dart';

export 'package:fx_a/a.dart';

/// Selects a platform implementation, so both branches declare `platformName`.
export 'b_native.dart' if (dart.library.js_interop) 'b_web.dart';

export 'b_prefixed.dart';

class BThing {
  AThing build() => AThing('b');

  String describe() => APartThing().describe() + aLogoPath;
}
''',
    // Reaches the other merged library only through a prefix. The merge drops the
    // import that declares it, so every reference has to lose the prefix with it.
    'lib_b/lib/b_prefixed.dart': r'''
import 'package:fx_a/a.dart' as fx;

class BPrefixed {
  fx.AThing build() => fx.AThing('prefixed');

  String describe() => fx.APartThing().describe() + fx.aLogoPath;
}
''',
    'lib_b/lib/b_native.dart': r'''
/// The branch chosen away from the web.
String platformName() => 'native';
''',
    'lib_b/lib/b_web.dart': r'''
/// The branch chosen on the web.
String platformName() => 'web';
''',
    // Nested inside the package it consumes, the way an application sits beside the
    // plugin it implements. The merged output is laid out flat, so it has to be written
    // once — beside its plugin, not also inside it.
    'lib_b/app/pubspec.yaml': '''
name: fx_merge_app
publish_to: none

environment:
  sdk: '>=3.10.0'

dependencies:
  fx_b:
    path: ../
''',
    // The prefixed import is repointed at the merged library, which has to keep the
    // prefix: it is a declaration of this file, and its references were renamed to it.
    'lib_b/app/lib/main.dart': r'''
import 'package:fx_b/b.dart';
import 'package:fx_b/b.dart' as fxb;

void main() {
  final thing = BThing();
  final prefixed = fxb.BPrefixed();
  print('${thing.describe()}${thing.build().tag}${platformName()}$aLogoPath${prefixed.describe()}');
}
''',
  };
}

/// Files of a fixture shaped like a server: a library package, and an application
/// whose entry point sits in `bin/` rather than at `lib/main.dart`.
///
/// Pure Dart, so the suite can analyse it without a Flutter toolchain.
///
Map<String, String> fxServerFiles(
  String fixtureRoot,
) {
  return <String, String>{
    'core/pubspec.yaml': '''
name: fx_server_core
publish_to: none

environment:
  sdk: '>=3.10.0'
''',
    'core/lib/core.dart': r'''
/// Routing table the executable reads, renamed along with its references.
class FxServerRoutes {
  const FxServerRoutes();

  /// A path published to callers, so it is written as a literal.
  String get health => '/api/v0/health';

  /// Reached from the executable.
  String describe() => 'routes';
}
''',
    // No `lib/` at all, exactly like a server package whose sources live in `bin/`.
    'server/pubspec.yaml': '''
name: fx_server
publish_to: none

environment:
  sdk: '>=3.10.0'

dependencies:
  fx_server_core:
    path: ../core
''',
    'server/bin/server.dart': r'''
import 'package:fx_server_core/core.dart';

import 'support/handler.dart';

void main(List<String> arguments) {
  const routes = FxServerRoutes();
  print('${routes.describe()}${routes.health}');
  print(FxServerHandler().handle());
  print('/api/v0/health');
}
''',
    // A second library of the application itself, which the merge folds into the entry
    // point rather than delivering beside it.
    'server/bin/support/handler.dart': r'''
import 'package:fx_server_core/core.dart';

class FxServerHandler {
  String handle() => const FxServerRoutes().describe();
}
''',
    // Imports a library the merge absorbs, so its directive has to be repointed.
    'server/test/handler_test.dart': r'''
import '../bin/support/handler.dart';

void main() {
  print(FxServerHandler().handle());
}
''',
  };
}
