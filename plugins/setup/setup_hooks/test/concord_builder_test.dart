import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:setup_hooks/src/build.dart';
import 'package:setup_hooks/src/concord_builder.dart';
import 'package:setup_hooks/src/error.dart';
import 'package:setup_hooks/src/options.dart';
import 'package:setup_hooks/src/target.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('setup_concord_builder_');
    root = Directory(root.resolveSymbolicLinksSync());
    Directory(p.join(root.path, 'concord')).createSync();
  });

  tearDown(() => root.deleteSync(recursive: true));

  const config = BuildConfig(
    tags: 'with_gvisor',
    goLdflags: '-w -s',
    coreDir: 'core',
    coreName: 'FlClashCore',
    libName: 'libclash',
    outputDir: 'libclash',
    helperDir: 'services/helper',
    helperName: 'FlClashHelperService',
    desktopCore: 'concord',
    productName: 'FlClashYF',
  );

  Map<String, Object?> manifest({
    String core = 'concord.exe',
    String sha = '',
    String library = 'concord_tsnet.dll',
  }) => {
    'schema': 1,
    'target': 'x86_64-pc-windows-msvc',
    'version': '0.1.1',
    'core': {'file': core, 'sha256': sha},
    'tsnet': {'file': library, 'sha256': '00', 'pinned': true},
    'inputs': {
      'files': [p.join(root.path, 'concord', 'Cargo.toml')],
      'directories': [p.join(root.path, 'concord', 'crates')],
    },
  };

  group('ConcordDist.parse', () {
    test('reads a schema 1 manifest', () {
      final sha = 'a' * 64;
      final dist = ConcordDist.parse(
        jsonEncode(manifest(sha: sha)),
        source: 'dist.json',
      );
      expect(dist.coreFile, 'concord.exe');
      expect(dist.coreSha256, sha);
      expect(dist.libraryFile, 'concord_tsnet.dll');
      expect(dist.inputDirectories, hasLength(1));
    });

    test('refuses another schema, a bad hash and a path', () {
      expect(
        () => ConcordDist.parse(
          jsonEncode({...manifest(sha: 'a' * 64), 'schema': 2}),
          source: 'dist.json',
        ),
        throwsA(isA<BuildException>()),
      );
      expect(
        () => ConcordDist.parse(
          jsonEncode(manifest(sha: 'xyz')),
          source: 'dist.json',
        ),
        throwsA(isA<BuildException>()),
      );
      expect(
        () => ConcordDist.parse(
          jsonEncode(manifest(sha: 'a' * 64, library: '../evil.dll')),
          source: 'dist.json',
        ),
        throwsA(isA<BuildException>()),
      );
      expect(
        () => ConcordDist.parse('not json', source: 'dist.json'),
        throwsA(isA<BuildException>()),
      );
    });
  });

  group('ConcordBuilder', () {
    test(
      'runs xtask dist and publishes the Core under the Go Core name',
      () async {
        final coreBytes = utf8.encode('concord core bytes');
        final sha = sha256.convert(coreBytes).toString();
        final calls = <(String, List<String>, String?, Map<String, String>?)>[];
        final builder = ConcordBuilder(
          rootDir: root.path,
          config: config,
          command: (exe, args, {workingDirectory, environment}) async {
            calls.add((exe, args, workingDirectory, environment));
            final out = args[args.indexOf('--out') + 1];
            Directory(out).createSync(recursive: true);
            File(p.join(out, 'concord.exe')).writeAsBytesSync(coreBytes);
            File(p.join(out, 'concord_tsnet.dll')).writeAsStringSync('tsnet');
            File(
              p.join(out, 'dist.json'),
            ).writeAsStringSync(jsonEncode(manifest(sha: sha)));
          },
        );

        final result = await builder.build(Target.windowsAmd64);

        expect(calls, hasLength(1));
        final (exe, args, cwd, env) = calls.single;
        expect(exe, 'cargo');
        expect(cwd, p.join(root.path, 'concord'));
        expect(env, {'CONCORD_PRODUCT_NAME': 'FlClashYF'});
        expect(args.sublist(0, 7), [
          'run',
          '--locked',
          '--target',
          'host-tuple',
          '-p',
          'xtask',
          '--',
        ]);
        expect(args[args.indexOf('--target', 3) + 1], 'x86_64-pc-windows-msvc');
        final dir = p.join(root.path, 'libclash', 'windows');
        expect(result.corePath, p.join(dir, 'FlClashCore.exe'));
        expect(File(result.corePath).readAsBytesSync(), coreBytes);
        expect(
          File(p.join(dir, 'concord_tsnet.dll')).readAsStringSync(),
          'tsnet',
        );
        expect(result.coreSha256, sha);
        expect(result.libraryName, 'concord_tsnet.dll');
        expect(result.inputs, [p.join(root.path, 'concord', 'Cargo.toml')]);
      },
    );

    test('fails when the published Core is not what dist hashed', () async {
      final builder = ConcordBuilder(
        rootDir: root.path,
        config: config,
        command: (exe, args, {workingDirectory, environment}) async {
          final out = args[args.indexOf('--out') + 1];
          Directory(out).createSync(recursive: true);
          File(p.join(out, 'concord.exe')).writeAsStringSync('core');
          File(p.join(out, 'concord_tsnet.dll')).writeAsStringSync('tsnet');
          File(
            p.join(out, 'dist.json'),
          ).writeAsStringSync(jsonEncode(manifest(sha: 'b' * 64)));
        },
      );
      expect(
        () => builder.build(Target.windowsAmd64),
        throwsA(isA<BuildException>()),
      );
    });

    test('fails before cargo when the submodule is missing', () async {
      Directory(p.join(root.path, 'concord')).deleteSync();
      var ran = false;
      final builder = ConcordBuilder(
        rootDir: root.path,
        config: config,
        command: (exe, args, {workingDirectory, environment}) async {
          ran = true;
        },
      );
      expect(
        () => builder.build(Target.windowsAmd64),
        throwsA(isA<BuildException>()),
      );
      expect(ran, isFalse);
    });

    test('gives only the macOS Core an Info.plist with a dotted id', () {
      final builder = ConcordBuilder(rootDir: root.path, config: config);
      final windows = builder.distArguments(Target.windowsAmd64, 'out');
      expect(windows, isNot(contains('--macos-info-plist')));
      for (final target in [Target.macosArm64, Target.macosAmd64]) {
        final args = builder.distArguments(target, 'out');
        final plist = File(args[args.indexOf('--macos-info-plist') + 1]);
        expect(
          plist.readAsStringSync(),
          contains('<string>$concordCoreBundleId</string>'),
        );
      }
      expect(
        () => concordCoreInfoPlist('nodot'),
        throwsA(isA<BuildException>()),
      );
    });

    test('names the concord triple for every desktop target', () {
      expect(Target.windowsAmd64.concordTriple, 'x86_64-pc-windows-msvc');
      expect(Target.windowsArm64.concordTriple, 'aarch64-pc-windows-msvc');
      expect(Target.linuxAmd64.concordTriple, 'x86_64-unknown-linux-gnu');
      expect(Target.macosArm64.concordTriple, 'aarch64-apple-darwin');
      expect(Target.macosAmd64.concordTriple, 'x86_64-apple-darwin');
      expect(
        () => Target.androidArm64.concordTriple,
        throwsA(isA<BuildException>()),
      );
      expect(Target.androidArm64.isDesktop, isFalse);
      expect(Target.iosArm64.isDesktop, isFalse);
    });
  });

  group('BuildConfig', () {
    test('reads desktop_core and keeps Go as the default', () {
      expect(BuildConfig.load(rootDir: root.path).desktopCore, 'go');
      File(p.join(root.path, 'build_config.yaml')).writeAsStringSync(
        'desktop_core: concord\nconcord_dir: concord\nproduct_name: X\n',
      );
      final loaded = BuildConfig.load(rootDir: root.path);
      expect(loaded.concordDesktop, isTrue);
      expect(loaded.productName, 'X');
      File(
        p.join(root.path, 'build_config.yaml'),
      ).writeAsStringSync('desktop_core: rust\n');
      expect(
        () => BuildConfig.load(rootDir: root.path),
        throwsA(isA<BuildException>()),
      );
    });

    test('reads android_core and keeps Go as the default', () {
      expect(BuildConfig.load(rootDir: root.path).concordAndroid, isFalse);
      File(
        p.join(root.path, 'build_config.yaml'),
      ).writeAsStringSync('android_core: concord\n');
      final loaded = BuildConfig.load(rootDir: root.path);
      expect(loaded.concordAndroid, isTrue);
      expect(loaded.concordDesktop, isFalse);
      expect(loaded.toFingerprintMap()['android_core'], 'concord');
      File(
        p.join(root.path, 'build_config.yaml'),
      ).writeAsStringSync('android_core: rust\n');
      expect(
        () => BuildConfig.load(rootDir: root.path),
        throwsA(isA<BuildException>()),
      );
    });
  });

  group('buildPlatform android_core: concord', () {
    test('builds no Go Core and depends on build_config.yaml', () async {
      final configFile = p.join(root.path, 'build_config.yaml');
      File(configFile).writeAsStringSync('android_core: concord\n');
      final report = await buildPlatform(
        BuildRequest(
          rootDir: root.path,
          target: Target.androidArm64,
          androidToolchain: const AndroidToolchain(
            clangDirectory: 'ndk',
            apiLevel: 24,
          ),
        ),
      );
      expect(report.outputs, isEmpty);
      expect(report.rebuilt, isFalse);
      expect(report.inputs, [configFile]);
      expect(
        Directory(p.join(root.path, 'android')).existsSync(),
        isFalse,
      );
    });
  });

  group('buildPlatform ios_core: concord', () {
    test('builds no Go Core and depends on build_config.yaml', () async {
      final configFile = p.join(root.path, 'build_config.yaml');
      File(configFile).writeAsStringSync('ios_core: concord\n');
      final report = await buildPlatform(
        BuildRequest(rootDir: root.path, target: Target.iosArm64),
      );
      expect(report.outputs, isEmpty);
      expect(report.rebuilt, isFalse);
      expect(report.inputs, [configFile]);
      expect(
        BuildConfig.load(rootDir: root.path).toFingerprintMap()['ios_core'],
        'concord',
      );
    });
  });
}
