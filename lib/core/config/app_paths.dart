import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Platform-specific locations for configuration, user data and plugins.
class AppPaths {
  const AppPaths({required this.configDir, required this.dataDir});

  factory AppPaths.platform() {
    final Map<String, String> env = Platform.environment;
    final String home =
        env['HOME'] ?? env['USERPROFILE'] ?? Directory.current.path;
    if (Platform.isWindows) {
      final String roaming =
          env['APPDATA'] ?? p.join(home, 'AppData', 'Roaming');
      final String local =
          env['LOCALAPPDATA'] ?? p.join(home, 'AppData', 'Local');
      return AppPaths(
        configDir: Directory(
          p.join(roaming, 'HyaLab', 'HydrogenChlorideLauncher'),
        ),
        dataDir: Directory(p.join(local, 'HyaLab', 'HydrogenChlorideLauncher')),
      );
    }
    final String configHome = env['XDG_CONFIG_HOME'] ?? p.join(home, '.config');
    final String dataHome =
        env['XDG_DATA_HOME'] ?? p.join(home, '.local', 'share');
    return AppPaths(
      configDir: Directory(
        p.join(configHome, 'hyalab', 'hydrogen-chloride-launcher'),
      ),
      dataDir: Directory(
        p.join(dataHome, 'hyalab', 'hydrogen-chloride-launcher'),
      ),
    );
  }

  /// Isolated layout used by tests and portable previews.
  factory AppPaths.forTesting(Directory root) {
    return AppPaths(
      configDir: Directory(p.join(root.path, 'config')),
      dataDir: Directory(p.join(root.path, 'data')),
    );
  }

  final Directory configDir;
  final Directory dataDir;

  Directory get pluginsDir => Directory(p.join(dataDir.path, 'plugins'));
  Directory get logsDir => Directory(p.join(dataDir.path, 'logs'));
  Directory get backgroundsDir =>
      Directory(p.join(dataDir.path, 'backgrounds'));

  File get settingsFile => File(p.join(configDir.path, 'settings.json'));
  File get accountFile => File(p.join(configDir.path, 'account.json'));
  File get libraryFile => File(p.join(configDir.path, 'library.json'));
  File get sessionsFile => File(p.join(configDir.path, 'sessions.json'));
  File get feedsFile => File(p.join(configDir.path, 'feeds.json'));
  File get pluginStateFile => File(p.join(configDir.path, 'plugin_state.json'));
  File get installModuleStateFile =>
      File(p.join(configDir.path, 'install_modules.json'));

  Future<void> ensure() async {
    await configDir.create(recursive: true);
    await dataDir.create(recursive: true);
    await pluginsDir.create(recursive: true);
    await logsDir.create(recursive: true);
    await backgroundsDir.create(recursive: true);
    if (Platform.isLinux) await registerDesktopEntry();
  }

  static const String _desktopEntryId = 'dev.hyalab.hydrogen_chloride_launcher';

  /// Registers the bundled `.desktop` file in the user's applications directory
  /// with absolute `Exec`/`Icon` paths. Wayland taskbars pick a window's icon
  /// from the desktop entry matching its app id, so a portable bundle that was
  /// never installed would otherwise show the generic icon.
  static Future<void> registerDesktopEntry() async {
    try {
      final String bundleDir = p.dirname(Platform.resolvedExecutable);
      final String share = p.join(bundleDir, 'share');
      final File source = File(
        p.join(share, 'applications', '$_desktopEntryId.desktop'),
      );
      final File icon = File(
        p.join(
          share,
          'icons',
          'hicolor',
          '256x256',
          'apps',
          '$_desktopEntryId.png',
        ),
      );
      if (!await source.exists()) return;
      final Map<String, String> env = Platform.environment;
      final String home = env['HOME'] ?? '';
      if (home.isEmpty) return;
      final String dataHome =
          env['XDG_DATA_HOME'] ?? p.join(home, '.local', 'share');
      final String iconPath = await icon.exists()
          ? icon.path
          : _desktopEntryId;
      final List<String> lines = const LineSplitter().convert(
        await source.readAsString(),
      );
      final StringBuffer content = StringBuffer();
      for (final String line in lines) {
        if (line.startsWith('Exec=')) {
          content.writeln('Exec=${Platform.resolvedExecutable}');
        } else if (line.startsWith('Icon=')) {
          content.writeln('Icon=$iconPath');
        } else {
          content.writeln(line);
        }
      }
      final Directory targetDir = Directory(p.join(dataHome, 'applications'));
      final File target = File(p.join(targetDir.path, source.uri.pathSegments.last));
      String? existing;
      if (await target.exists()) {
        existing = await target.readAsString();
      }
      if (existing == content.toString()) return;
      await targetDir.create(recursive: true);
      await target.writeAsString(content.toString());
    } on Object {
      // A read-only home or a missing bundle layout: the icon falls back.
    }
  }

  static String defaultMinecraftDir() {
    final Map<String, String> env = Platform.environment;
    final String home = env['HOME'] ?? env['USERPROFILE'] ?? '';
    if (Platform.isWindows) {
      final String roaming =
          env['APPDATA'] ?? p.join(home, 'AppData', 'Roaming');
      return p.join(roaming, '.minecraft');
    }
    return p.join(home, '.minecraft');
  }
}
