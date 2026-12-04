import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:hydrogen_chloride_launcher/core/config/app_paths.dart';
import 'package:hydrogen_chloride_launcher/core/models/app_entry.dart';
import 'package:hydrogen_chloride_launcher/core/services/core_bridge.dart';
import 'package:hydrogen_chloride_launcher/core/services/version_isolation.dart';
import 'package:hydrogen_chloride_launcher/state/app_state.dart';

void main() {
  test(
    'versions found in a configured .minecraft directory join the library',
    () async {
      final Directory root = Directory.systemTemp.createTempSync('hcl-sync-');
      addTearDown(() => root.deleteSync(recursive: true));
      final Directory mc = Directory('${root.path}/mc')..createSync();
      final Directory second = Directory('${root.path}/mc2')..createSync();
      for (final (Directory dir, String id, String json)
          in <(Directory, String, String)>[
            (mc, '1.21.1', '{"id":"1.21.1"}'),
            (mc, '1.21.1-fabric', '{"inheritsFrom":"1.21.1"}'),
            (second, '1.20.4', '{"id":"1.20.4"}'),
          ]) {
        Directory('${dir.path}/versions/$id').createSync(recursive: true);
        File('${dir.path}/versions/$id/$id.json').writeAsStringSync(json);
      }

      final Directory cfg = Directory('${root.path}/cfg')..createSync();
      final AppState app = (await AppState.bootstrap(
        paths: AppPaths.forTesting(cfg),
        coreBridge: CoreBridge(explicitPath: '/nonexistent/hcl-core'),
        httpClient: MockClient(
          (http.Request request) async => http.Response('{}', 500),
        ),
        scanJavaOnStart: false,
      ));
      addTearDown(app.dispose);

      expect(app.visibleEntries, isEmpty);
      await app.setMinecraftDirs(<String>[mc.path, second.path]);

      expect(app.installedVersions.length, 3);
      final List<AppEntry> entries = app.visibleEntries;
      expect(entries.map((AppEntry e) => e.versionId).toSet(), <String>{
        '1.21.1',
        '1.21.1-fabric',
        '1.20.4',
      });
      final AppEntry fabric = entries.firstWhere(
        (AppEntry e) => e.versionId == '1.21.1-fabric',
      );
      expect(fabric.loader, 'Fabric');
      expect(fabric.minecraftVersion, '1.21.1');
      final AppEntry other = entries.firstWhere(
        (AppEntry e) => e.versionId == '1.20.4',
      );
      expect(VersionIsolation.minecraftRoot(other, app.settings), second.path);
      expect(VersionIsolation.minecraftRoot(fabric, app.settings), mc.path);

      await app.setVersionIsolation(false);
      expect(app.visibleEntries.every((AppEntry e) => !e.isolated), isTrue);
    },
  );
}
