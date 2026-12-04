import 'dart:io';

import 'package:path/path.dart' as p;

import '../config/app_paths.dart';
import '../models/app_entry.dart';
import '../models/app_settings.dart';

/// HMCL-style version isolation. When enabled, mods/config/saves live under
/// `versions/<version>/` instead of the shared `.minecraft` directories.
class VersionIsolation {
  VersionIsolation._();

  static String versionFolderName(AppEntry entry) {
    final String raw = entry.versionId ?? entry.name;
    return raw.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  }

  /// Resolves the `.minecraft` root directory that owns [entry].
  ///
  /// Uses the entry's recorded [AppEntry.minecraftDir] when present; otherwise
  /// searches all configured [AppSettings.minecraftDirs] for `versions/<id>`,
  /// falling back to the primary configured directory.
  static String minecraftRoot(AppEntry entry, AppSettings settings) {
    final String? own = entry.minecraftDir?.trim();
    if (own != null && own.isNotEmpty) return own;
    final String folder = versionFolderName(entry);
    for (final String dir in settings.minecraftDirs) {
      if (Directory(p.join(dir, 'versions', folder)).existsSync()) {
        return dir;
      }
    }
    return settings.minecraftDirs.isNotEmpty
        ? settings.minecraftDirs.first
        : AppPaths.defaultMinecraftDir();
  }

  static String gameDir(AppEntry entry, AppSettings settings) {
    return instanceDir(entry, settings);
  }

  /// The effective game directory: isolated version folder or the shared
  /// `.minecraft` root.
  static String instanceDir(AppEntry entry, AppSettings settings) {
    final String base = minecraftRoot(entry, settings);
    if (!entry.isolated) return base;
    return p.join(base, 'versions', versionFolderName(entry));
  }

  static Future<void> ensure(AppEntry entry, AppSettings settings) async {
    if (!entry.isolated || !entry.isMinecraft) return;
    final Directory root = Directory(gameDir(entry, settings));
    for (final String name in <String>[
      'mods',
      'config',
      'saves',
      'resourcepacks',
      'shaderpacks',
    ]) {
      await Directory(p.join(root.path, name)).create(recursive: true);
    }
  }
}
