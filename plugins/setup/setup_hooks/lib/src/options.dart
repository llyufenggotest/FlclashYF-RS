import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'error.dart';

final _log = Logger('options');

class BuildConfig {
  const BuildConfig({
    required this.tags,
    required this.goLdflags,
    required this.coreDir,
    required this.coreName,
    required this.libName,
    required this.outputDir,
    required this.helperDir,
    required this.helperName,
    this.desktopCore = 'go',
    this.androidCore = 'go',
    this.iosCore = 'go',
    this.concordDir = 'concord',
    this.productName = 'FlClash',
  });

  final String tags;
  final String goLdflags;
  final String coreDir;
  final String coreName;
  final String libName;
  final String outputDir;
  final String helperDir;
  final String helperName;

  /// `concord` builds the desktop Core from [concordDir] with `xtask dist`;
  /// `go` keeps the Go Core from [coreDir]. Android and iOS build the Go Core.
  final String desktopCore;

  /// `concord` leaves the Android Core to the :core Gradle cargoCore task
  /// (libconcord.so + libcore_jni.so), so the hook builds no Go libclash.so;
  /// `go` keeps the Go Core.
  final String androidCore;

  /// `concord` links the prebuilt libconcord_ios.a (built by cargo for
  /// aarch64-apple-ios before the Xcode build), so the hook builds no Go
  /// libclash.a; `go` keeps the Go Core.
  final String iosCore;
  final String concordDir;
  final String productName;

  bool get concordDesktop => desktopCore == 'concord';
  bool get concordAndroid => androidCore == 'concord';
  bool get concordIos => iosCore == 'concord';

  static const _defaults = BuildConfig(
    tags: 'with_gvisor',
    goLdflags: '-w -s',
    coreDir: 'core',
    coreName: 'FlClashCore',
    libName: 'libclash',
    outputDir: 'libclash',
    helperDir: 'services/helper',
    helperName: 'FlClashHelperService',
  );

  static BuildConfig load({required String rootDir}) {
    final file = File(p.join(rootDir, 'build_config.yaml'));
    if (!file.existsSync()) {
      _log.fine('No build_config.yaml found, using defaults');
      return _defaults;
    }
    final yaml = loadYaml(file.readAsStringSync()) as YamlMap?;
    if (yaml == null) return _defaults;
    return BuildConfig(
      tags: yaml['tags'] as String? ?? _defaults.tags,
      goLdflags: yaml['go_ldflags'] as String? ?? _defaults.goLdflags,
      coreDir: yaml['core_dir'] as String? ?? _defaults.coreDir,
      coreName: yaml['core_name'] as String? ?? _defaults.coreName,
      libName: yaml['lib_name'] as String? ?? _defaults.libName,
      outputDir: yaml['output_dir'] as String? ?? _defaults.outputDir,
      helperDir: yaml['helper_dir'] as String? ?? _defaults.helperDir,
      helperName: yaml['helper_name'] as String? ?? _defaults.helperName,
      desktopCore: _core(yaml['desktop_core'], 'desktop_core'),
      androidCore: _core(yaml['android_core'], 'android_core'),
      iosCore: _core(yaml['ios_core'], 'ios_core'),
      concordDir: yaml['concord_dir'] as String? ?? _defaults.concordDir,
      productName: yaml['product_name'] as String? ?? _defaults.productName,
    );
  }

  static String _core(Object? value, String key) {
    if (value == null) return 'go';
    if (value == 'go' || value == 'concord') return value as String;
    throw BuildException('build_config.yaml $key must be go or concord');
  }

  Map<String, String> toFingerprintMap() => {
    'tags': tags,
    'go_ldflags': goLdflags,
    'core_dir': coreDir,
    'core_name': coreName,
    'lib_name': libName,
    'output_dir': outputDir,
    'helper_dir': helperDir,
    'helper_name': helperName,
    'desktop_core': desktopCore,
    'android_core': androidCore,
    'ios_core': iosCore,
    'concord_dir': concordDir,
    'product_name': productName,
  };
}
