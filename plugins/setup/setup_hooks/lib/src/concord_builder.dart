import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'error.dart';
import 'options.dart';
import 'target.dart';
import 'util.dart';

final _log = Logger('concord_builder');

/// The bundle id the macOS Core carries in its embedded Info.plist.
const concordCoreBundleId = 'cc.llyufeng.flclash.core';

/// A non-root Core sees other sockets on macOS 27 only under a dotted id.
String concordCoreInfoPlist(String bundleId) {
  if (!RegExp(r'^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$').hasMatch(bundleId)) {
    throw BuildException(
      'The Core bundle id must be a reverse-DNS name with a dot: $bundleId',
    );
  }
  return '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
\t<key>CFBundleIdentifier</key>
\t<string>$bundleId</string>
</dict>
</plist>
''';
}

/// What `xtask dist` published for one target: the Core, the Tailscale library
/// it pins, and the files and directories the build read.
class ConcordDist {
  const ConcordDist({
    required this.coreFile,
    required this.coreSha256,
    required this.libraryFile,
    required this.inputFiles,
    required this.inputDirectories,
  });

  final String coreFile;
  final String coreSha256;
  final String libraryFile;
  final List<String> inputFiles;
  final List<String> inputDirectories;

  static ConcordDist parse(String text, {required String source}) {
    final Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException catch (error) {
      throw BuildException('$source is not JSON: ${error.message}');
    }
    if (json case {
      'schema': 1,
      'core': {'file': final String coreFile, 'sha256': final String coreSha},
      'tsnet': {'file': final String library},
      'inputs': {
        'files': final List<Object?> files,
        'directories': final List<Object?> directories,
      },
    } when [...files, ...directories].every((name) => name is String)) {
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(coreSha)) {
        throw BuildException('$source names an invalid Core SHA256: $coreSha');
      }
      for (final name in [coreFile, library]) {
        if (name.isEmpty || p.basename(name) != name) {
          throw BuildException('$source names a file outside its set: $name');
        }
      }
      return ConcordDist(
        coreFile: coreFile,
        coreSha256: coreSha,
        libraryFile: library,
        inputFiles: files.cast<String>(),
        inputDirectories: directories.cast<String>(),
      );
    }
    throw BuildException('$source is not a schema 1 dist manifest');
  }
}

/// The published desktop Core: the Core under the app's own Core name and the
/// Tailscale library beside it, where the Core looks for it.
class ConcordExecution {
  const ConcordExecution({
    required this.corePath,
    required this.coreSha256,
    required this.libraryName,
    required this.inputs,
    required this.inputDirectories,
    required this.outputs,
  });

  final String corePath;
  final String coreSha256;
  final String libraryName;
  final List<String> inputs;
  final List<String> inputDirectories;
  final List<String> outputs;
}

typedef DistCommand =
    Future<void> Function(
      String executable,
      List<String> arguments, {
      String? workingDirectory,
      Map<String, String>? environment,
    });

/// Builds the concord desktop Core with the workspace's own `xtask dist`, the
/// way upstream FlClash does, and publishes it where the Go Core went, under the
/// same name, so the launcher, the Helper and the installers are unchanged.
class ConcordBuilder {
  ConcordBuilder({
    required this.rootDir,
    required this.config,
    this.command = runCommandStream,
  });

  final String rootDir;
  final BuildConfig config;
  final DistCommand command;

  String get _workspace => p.join(rootDir, config.concordDir);

  String distOut(Target target) => p.join(
    rootDir,
    '.dart_tool',
    'setup_build_cache',
    'concord-dist',
    '${target.platformDir}-${target.goarch}',
  );

  /// Rewritten only when its content changes, as the Core relinks on its time.
  String writeInfoPlist() {
    final file = File(
      p.join(rootDir, '.dart_tool', 'setup_build_cache', 'core-info.plist'),
    );
    final content = concordCoreInfoPlist(concordCoreBundleId);
    if (!file.existsSync() || file.readAsStringSync() != content) {
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(content, flush: true);
    }
    return file.path;
  }

  List<String> distArguments(Target target, String out) => [
    'run',
    '--locked',
    '--target',
    'host-tuple',
    '-p',
    'xtask',
    '--',
    'dist',
    '--target',
    target.concordTriple,
    '--out',
    out,
    '--remap',
    '$rootDir=.',
    if (target.goos == 'darwin') ...['--macos-info-plist', writeInfoPlist()],
  ];

  Map<String, String> distEnvironment() => {
    'CONCORD_PRODUCT_NAME': config.productName,
  };

  Future<ConcordExecution> build(Target target) async {
    if (!Directory(_workspace).existsSync()) {
      throw BuildException(
        'The concord workspace ${config.concordDir} is missing from $rootDir; '
        'run `git submodule update --init ${config.concordDir}`',
      );
    }
    final out = distOut(target);
    _log.info('Building the concord Core: $target');
    await command(
      'cargo',
      distArguments(target, out),
      workingDirectory: _workspace,
      environment: distEnvironment(),
    );
    final manifestPath = p.join(out, 'dist.json');
    final manifestFile = File(manifestPath);
    if (!manifestFile.existsSync()) {
      throw BuildException('xtask dist wrote no $manifestPath');
    }
    final dist = ConcordDist.parse(
      manifestFile.readAsStringSync(),
      source: manifestPath,
    );

    final destDir = p.join(rootDir, config.outputDir, target.platformDir);
    final corePath = p.join(
      destDir,
      '${config.coreName}${target.executableExtension}',
    );
    final libraryPath = p.join(destDir, dist.libraryFile);
    _publish(p.join(out, dist.coreFile), corePath);
    _publish(p.join(out, dist.libraryFile), libraryPath);
    final published = await calcSha256(corePath);
    if (published != dist.coreSha256) {
      throw BuildException(
        '$corePath hashes to $published, not the ${dist.coreSha256} '
        'xtask dist reported',
      );
    }
    _log.info('Built: $corePath, $libraryPath');
    return ConcordExecution(
      corePath: corePath,
      coreSha256: dist.coreSha256,
      libraryName: dist.libraryFile,
      inputs: dist.inputFiles,
      inputDirectories: dist.inputDirectories,
      outputs: [corePath, libraryPath],
    );
  }

  /// An unchanged file keeps its modification time, so the installers and the
  /// hook runner see nothing new.
  void _publish(String source, String destination) {
    final src = File(source);
    if (!src.existsSync()) {
      throw BuildException('xtask dist did not publish $source');
    }
    final dest = File(destination);
    if (dest.existsSync() &&
        dest.lengthSync() == src.lengthSync() &&
        _sameBytes(dest, src)) {
      return;
    }
    copyFile(source, destination);
  }

  bool _sameBytes(File a, File b) {
    final left = a.readAsBytesSync();
    final right = b.readAsBytesSync();
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      if (left[i] != right[i]) return false;
    }
    return true;
  }
}
