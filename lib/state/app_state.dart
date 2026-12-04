import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'package:path/path.dart' show join, normalize;

import '../core/config/app_paths.dart';
import '../core/constants.dart';
import '../core/minecraft/download_manager.dart';
import '../core/minecraft/download_source.dart';
import '../core/minecraft/java_runtime_manager.dart';
import '../core/minecraft/loader_installer.dart';
import '../core/minecraft/minecraft_installer.dart';
import '../core/minecraft/modrinth_client.dart';
import '../core/models/account.dart';
import '../core/models/app_entry.dart';
import '../core/models/app_settings.dart';
import '../core/models/browse_item.dart';
import '../core/models/feed.dart';
import '../core/models/java_runtime.dart';
import '../core/models/plugin_manifest.dart';
import '../core/minecraft/version_manifest.dart';
import '../core/services/app_task.dart';
import '../core/services/browse_repository.dart';
import '../core/services/core_bridge.dart';
import '../core/services/cover_art_service.dart';
import '../core/services/feed_store.dart';
import '../core/services/launch_service.dart';
import '../core/services/install_host_adapter.dart';
import 'package:hcl_plugin_installer/installer_module.dart' as plugin;
import '../core/services/install_module_registry.dart';
import '../core/services/library_store.dart';
import '../core/services/microsoft_auth.dart';
import '../core/services/plugin_registry.dart';
import '../core/services/settings_store.dart';
import '../core/services/skin_service.dart';
import '../core/services/stats_service.dart';
import '../core/services/token_vault.dart';
import '../core/services/version_isolation.dart';
import '../core/services/version_scanner.dart';
import '../core/services/update_service.dart';

enum HomeTab { browse, library, community, account }

enum SettingsSection {
  account,
  personalization,
  plugins,
  java,
  versions,
  skins,
  statistics,
  about,
}

extension SettingsSectionLabel on SettingsSection {
  String get label {
    switch (this) {
      case SettingsSection.account:
        return '登录信息';
      case SettingsSection.personalization:
        return '个性化';
      case SettingsSection.plugins:
        return '插件管理';
      case SettingsSection.java:
        return 'Java 设置';
      case SettingsSection.versions:
        return '版本管理';
      case SettingsSection.skins:
        return '皮肤';
      case SettingsSection.statistics:
        return '统计信息';
      case SettingsSection.about:
        return '关于';
    }
  }

  String get description {
    switch (this) {
      case SettingsSection.account:
        return 'Microsoft 账户与 Minecraft 正版登录';
      case SettingsSection.personalization:
        return '主题、背景、明暗色与强调色';
      case SettingsSection.plugins:
        return '管理启动器插件与声明式页面';
      case SettingsSection.java:
        return 'Java 运行时、内存与 JVM 参数';
      case SettingsSection.versions:
        return '游戏版本、存储占用与最后启动时间';
      case SettingsSection.skins:
        return '全局皮肤库与上传';
      case SettingsSection.statistics:
        return '运行时长分布与可视化';
      case SettingsSection.about:
        return '开源许可、GitHub 与免责声明';
    }
  }
}

class AppState extends ChangeNotifier {
  AppState._({
    required this.paths,
    required this.settings,
    required this.library,
    required this.stats,
    required this.feeds,
    required this.plugins,
    required this.auth,
    required this.launcher,
    required this.core,
    required this.browse,
    required this.modrinth,
    required this.downloader,
    required this.updates,
    required this.covers,
    required this.skins,
    required this.installModules,
  });

  static Future<AppState> bootstrap({
    AppPaths? paths,
    CoreBridge? coreBridge,
    http.Client? httpClient,
    bool scanJavaOnStart = true,
  }) async {
    final AppPaths resolvedPaths = paths ?? AppPaths.platform();
    await resolvedPaths.ensure();
    final AppSettings settings = await SettingsStore(resolvedPaths).load();
    final LibraryStore library = LibraryStore(resolvedPaths);
    final StatsService stats = StatsService(resolvedPaths);
    final CoreBridge core = coreBridge ?? CoreBridge();
    final DownloadManager downloader = DownloadManager(client: httpClient);
    final FeedStore feeds = FeedStore(resolvedPaths, downloader: downloader);
    final PluginRegistry plugins = PluginRegistry(resolvedPaths);
    final TokenVault vault = TokenVault(paths: resolvedPaths, core: core);
    final MicrosoftAuthService auth = MicrosoftAuthService(
      paths: resolvedPaths,
      vault: vault,
      client: httpClient,
    );

    await library.load();
    await stats.load();
    await feeds.load();
    await plugins.load(includeDemo: settings.demoData);
    if (settings.demoData) {
      await library.addDemoEntries();
      await stats.addDemoSessions();
      await feeds.addDemoSources();
    }
    await auth.load();

    final AppState state = AppState._(
      paths: resolvedPaths,
      settings: settings,
      library: library,
      stats: stats,
      feeds: feeds,
      plugins: plugins,
      auth: auth,
      launcher: LaunchService(library: library, stats: stats),
      core: core,
      browse: BrowseRepository(),
      modrinth: ModrinthClient(downloader: downloader),
      downloader: downloader,
      updates: UpdateService(currentVersion: AppInfo.version),
      covers: CoverArtService(paths: resolvedPaths, downloader: downloader),
      skins: SkinService(downloader: downloader, dataDir: resolvedPaths.dataDir),
      installModules: InstallModuleRegistry(resolvedPaths),
    );
    state.installModules
      ..register(const BuiltinInstallerModule())
      ..addListener(state._childChanged);
    await state.installModules.load();
    state._vault = vault;

    library.addListener(state._childChanged);
    stats.addListener(state._childChanged);
    feeds.addListener(state._childChanged);
    plugins.addListener(state._childChanged);
    auth.addListener(state._childChanged);
    state.launcher.addListener(state._childChanged);
    state._selectDefaults();

    if (scanJavaOnStart) {
      unawaited(state.scanJava());
    }
    unawaited(state.ensureCoverArt());
    unawaited(state.scanVersions());
    if (auth.isLoggedIn && auth.account!.isExpired) {
      final String? clientId = state.effectiveClientId;
      if (clientId != null) {
        unawaited(auth.refreshIfNeeded(clientId: clientId));
      }
    }
    return state;
  }

  final AppPaths paths;
  final LibraryStore library;
  final StatsService stats;
  final FeedStore feeds;
  final PluginRegistry plugins;
  final MicrosoftAuthService auth;
  final LaunchService launcher;
  final CoreBridge core;
  final BrowseRepository browse;
  final ModrinthClient modrinth;
  final DownloadManager downloader;
  final UpdateService updates;
  final CoverArtService covers;

  /// Resolves player skins from Mojang for the account page previews.
  final SkinService skins;
  final InstallModuleRegistry installModules;

  /// Whether the built-in installer module is enabled.
  bool get installModuleEnabled =>
      installModules.supportsVanilla || installModules.supportsLoader;
  late final TokenVault _vault;

  TokenVault get vault => _vault;

  AppSettings settings;

  HomeTab tab = HomeTab.browse;
  final List<HomeTab> _tabHistory = <HomeTab>[HomeTab.browse];
  int _tabHistoryIndex = 0;
  bool settingsOpen = false;
  SettingsSection settingsSection = SettingsSection.account;

  /// Selected library entry id. A plain ValueNotifier instead of a full
  /// [notifyListeners]: switching selection is page-local and must not
  /// rebuild the whole shell.
  final ValueNotifier<String?> librarySelection = ValueNotifier<String?>(null);

  String? communitySourceId;
  String? communityArticleId;
  String? lastError;

  List<JavaRuntime> javaRuntimes = <JavaRuntime>[];

  /// Long-running installs shown in the Steam-style bottom bar.
  final List<AppTask> tasks = <AppTask>[];

  /// Inline progress surfaces (install dialogs, embedded forms) showing a
  /// task's progress themselves. While any is attached the bottom bar stays
  /// hidden, so one install never paints two bars; it returns as a global
  /// fallback once every surface detaches.
  int _inlineProgressSurfaces = 0;

  void suspendTaskBar() {
    _inlineProgressSurfaces++;
    notifyListeners();
  }

  void resumeTaskBar() {
    if (_inlineProgressSurfaces > 0) _inlineProgressSurfaces--;
    notifyListeners();
  }

  /// Active or recently finished task driving the bottom progress bar.
  AppTask? get activeTask {
    if (_inlineProgressSurfaces > 0) return null;
    for (final AppTask task in tasks.reversed) {
      if (task.running) return task;
    }
    return null;
  }

  AppTask beginTask(String title) {
    final AppTask task = AppTask(title: title);
    tasks.add(task);
    notifyListeners();
    return task;
  }

  /// Kept for API compatibility; progress no longer notifies the whole
  /// shell — widgets that show progress listen to the [AppTask] itself.
  void updateTask(AppTask task) {}

  void finishTask(AppTask task, {bool success = true, String? error}) {
    task
      ..running = false
      ..fraction = 1
      ..error = error
      ..success = success;
    tasks.removeWhere(
      (AppTask t) =>
          !t.running && t != task && tasks.indexOf(t) < tasks.length - 4,
    );
    notifyListeners();
  }

  void dismissTask(AppTask task) {
    tasks.remove(task);
    notifyListeners();
  }

  /// Versions found across every configured `.minecraft` directory.
  List<InstalledVersion> installedVersions = <InstalledVersion>[];
  bool scanningVersions = false;
  bool _rescanVersionsRequested = false;
  Completer<void>? _scanInFlight;
  String javaBackend = '检测中…';
  bool scanningJava = false;
  StatsFilter statsFilter = const StatsFilter();

  bool _disposed = false;

  void _childChanged() {
    _visibleEntriesCache = null;
    if (!_disposed) notifyListeners();
  }

  void _selectDefaults() {
    final List<AppEntry> entries = visibleEntries;
    if (entries.isNotEmpty) {
      librarySelection.value ??= entries.first.id;
    }
    final List<FeedSource> sources = visibleFeedSources;
    if (sources.isNotEmpty) {
      communitySourceId ??= sources.first.id;
      final List<FeedArticle> articles = feeds.articlesFor(
        communitySourceId!,
        includeDemo: settings.demoData,
      );
      if (articles.isNotEmpty) {
        communityArticleId ??= articles.first.id;
      }
    }
  }

  String? get effectiveClientId {
    final String? fromSettings = settings.microsoftClientId;
    if (fromSettings != null && fromSettings.trim().isNotEmpty) {
      return fromSettings.trim();
    }
    final String fromEnv =
        Platform.environment[AppInfo.microsoftClientIdEnv] ?? '';
    if (fromEnv.trim().isNotEmpty) return fromEnv.trim();
    return null;
  }

  /// Sorted visible library entries, cached until the library (or the demo
  /// filter) changes. A library-page build used to re-copy and re-sort this
  /// list several times per frame.
  List<AppEntry>? _visibleEntriesCache;

  List<AppEntry> get visibleEntries {
    final List<AppEntry>? cached = _visibleEntriesCache;
    if (cached != null) return cached;
    final List<AppEntry> entries = library.entries
        .where((AppEntry entry) => settings.demoData || !entry.isDemo)
        .toList(growable: false);
    final List<AppEntry> sorted = List<AppEntry>.of(entries);
    sorted.sort((AppEntry a, AppEntry b) {
      final DateTime? left = a.lastPlayed;
      final DateTime? right = b.lastPlayed;
      if (left != null && right != null) {
        final int byDate = right.compareTo(left);
        if (byDate != 0) return byDate;
      } else if (left != null) {
        return -1;
      } else if (right != null) {
        return 1;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    _visibleEntriesCache = sorted;
    return sorted;
  }

  AppEntry? get selectedEntry {
    final List<AppEntry> entries = visibleEntries;
    if (entries.isEmpty) return null;
    final String? selectedId = librarySelection.value;
    for (final AppEntry entry in entries) {
      if (entry.id == selectedId) return entry;
    }
    return entries.first;
  }

  List<FeedSource> get visibleFeedSources =>
      feeds.visibleSources(settings.demoData);

  FeedSource? get selectedFeedSource {
    final List<FeedSource> sources = visibleFeedSources;
    if (sources.isEmpty) return null;
    for (final FeedSource source in sources) {
      if (source.id == communitySourceId) return source;
    }
    return sources.first;
  }

  List<FeedArticle> get currentArticles {
    final FeedSource? source = selectedFeedSource;
    if (source == null) return const <FeedArticle>[];
    return feeds.articlesFor(source.id, includeDemo: settings.demoData);
  }

  FeedArticle? get selectedArticle {
    final List<FeedArticle> articles = currentArticles;
    if (articles.isEmpty) return null;
    for (final FeedArticle article in articles) {
      if (article.id == communityArticleId) return article;
    }
    return articles.first;
  }

  StatsSummary get statsSummary =>
      stats.summary(includeDemo: settings.demoData, filter: statsFilter);

  bool get isAuthenticated => auth.isLoggedIn;

  String get accountDisplayName => auth.account?.name ?? '登录';

  bool get canGoBack => _tabHistoryIndex > 0;

  bool get canGoForward => _tabHistoryIndex < _tabHistory.length - 1;

  void selectTab(HomeTab next) {
    if (next == tab) return;
    if (_tabHistoryIndex < _tabHistory.length - 1) {
      _tabHistory.removeRange(_tabHistoryIndex + 1, _tabHistory.length);
    }
    _tabHistory.add(next);
    _tabHistoryIndex = _tabHistory.length - 1;
    if (_tabHistory.length > 24) {
      _tabHistory.removeAt(0);
      _tabHistoryIndex--;
    }
    tab = next;
    if (next == HomeTab.community) _selectDefaults();
    notifyListeners();
  }

  void goBack() {
    if (!canGoBack) return;
    _tabHistoryIndex--;
    tab = _tabHistory[_tabHistoryIndex];
    if (tab == HomeTab.community) _selectDefaults();
    notifyListeners();
  }

  void goForward() {
    if (!canGoForward) return;
    _tabHistoryIndex++;
    tab = _tabHistory[_tabHistoryIndex];
    if (tab == HomeTab.community) _selectDefaults();
    notifyListeners();
  }

  void openSettings([SettingsSection? section]) {
    if (section != null) settingsSection = section;
    settingsOpen = true;
    notifyListeners();
  }

  void closeSettings() {
    settingsOpen = false;
    notifyListeners();
  }

  void selectSettingsSection(SettingsSection section) {
    settingsSection = section;
    notifyListeners();
  }

  void focusAccountLogin() {
    settingsSection = SettingsSection.account;
    settingsOpen = true;
    notifyListeners();
  }

  void selectLibraryEntry(String id) {
    librarySelection.value = id;
  }

  void selectFeedSource(String id) {
    communitySourceId = id;
    final List<FeedArticle> articles = feeds.articlesFor(
      id,
      includeDemo: settings.demoData,
    );
    communityArticleId = articles.isEmpty ? null : articles.first.id;
    notifyListeners();
  }

  Future<void> selectArticle(String id) async {
    communityArticleId = id;
    notifyListeners();
    await feeds.markRead(id);
  }

  Future<void> updateSettings(AppSettings next, {bool persist = true}) async {
    final bool demoChanged = next.demoData != settings.demoData;
    settings = next;
    if (persist) {
      await SettingsStore(paths).save(settings);
    }
    if (demoChanged) {
      if (settings.demoData) {
        await library.addDemoEntries();
        await stats.addDemoSessions();
        await feeds.addDemoSources();
      } else {
        await library.removeDemoEntries();
        await stats.removeDemoSessions();
        await feeds.removeDemoSources();
        final String? selectedId = librarySelection.value;
        if (selectedId != null && library.byId(selectedId) == null) {
          librarySelection.value = null;
        }
      }
      await plugins.load(includeDemo: settings.demoData);
      _selectDefaults();
    }
    _visibleEntriesCache = null;
    notifyListeners();
  }

  Future<void> setThemeMode(AppThemeMode mode) =>
      updateSettings(settings.copyWith(themeMode: mode));

  Future<void> setAccentColor(int color) =>
      updateSettings(settings.copyWith(accentColorValue: color));

  Future<void> setBackgroundImage(String? path) =>
      updateSettings(settings.copyWith(backgroundImagePath: path));

  Future<void> setBackgroundOpacity(double value) =>
      updateSettings(settings.copyWith(backgroundOpacity: value));

  Future<void> setBackgroundBlur(bool enabled) =>
      updateSettings(settings.copyWith(backgroundBlur: enabled));

  Future<void> setBackgroundBlurMode(BackgroundBlurMode mode) =>
      updateSettings(settings.copyWith(backgroundBlurMode: mode));

  Future<void> setDemoData(bool enabled) =>
      updateSettings(settings.copyWith(demoData: enabled));

  Future<void> setMicrosoftClientId(String? value) => updateSettings(
    settings.copyWith(
      microsoftClientId: value == null || value.trim().isEmpty
          ? null
          : value.trim(),
    ),
  );

  Future<void> setDefaultJavaPath(String? path) =>
      updateSettings(settings.copyWith(defaultJavaPath: path));

  Future<void> setDefaultMemory(int megabytes) =>
      updateSettings(settings.copyWith(defaultMemoryMb: megabytes));

  Future<void> setDefaultJvmArgs(String arguments) =>
      updateSettings(settings.copyWith(defaultJvmArgs: arguments));

  Future<void> setMinecraftDirs(List<String> directories) async {
    await updateSettings(settings.copyWith(minecraftDirs: directories));
    await scanVersions();
  }

  Future<void> setVersionIsolation(bool enabled) async {
    await updateSettings(settings.copyWith(versionIsolation: enabled));
    await library.updateAll((List<AppEntry> entries) {
      bool changed = false;
      for (int i = 0; i < entries.length; i++) {
        final AppEntry entry = entries[i];
        if (!entry.isMinecraft || entry.isDemo) continue;
        if (entry.isolated != enabled) {
          entries[i] = entry.copyWith(isolated: enabled);
          changed = true;
        }
      }
      return changed;
    });
  }

  Future<void> setMetaDownloadSource(DownloadSource source) =>
      updateSettings(settings.copyWith(metaDownloadSource: source));

  Future<void> setFileDownloadSource(DownloadSource source) =>
      updateSettings(settings.copyWith(fileDownloadSource: source));

  Future<void> setAutoDownloadJava(bool enabled) =>
      updateSettings(settings.copyWith(autoDownloadJava: enabled));

  Future<void> setUpdates({String? manifestUrl, bool? checkOnStart}) =>
      updateSettings(
        settings.copyWith(
          updateManifestUrl: manifestUrl,
          checkUpdatesOnStart: checkOnStart,
        ),
      );

  /// Rescans all configured Minecraft directories and synchronizes discovered
  /// versions into the library so existing `.minecraft` installations appear
  /// immediately on the Library page as well as in Settings.
  Future<void> scanVersions() async {
    // A scan is already running: ask it to go around again with the current
    // settings and wait for it, so callers never observe a stale result.
    if (scanningVersions) {
      _rescanVersionsRequested = true;
      return _scanInFlight!.future;
    }
    scanningVersions = true;
    final Completer<void> done = Completer<void>();
    _scanInFlight = done;
    notifyListeners();
    try {
      do {
        _rescanVersionsRequested = false;
        try {
          installedVersions = await VersionScanner.scan(settings.minecraftDirs);
        } on Object {
          installedVersions = <InstalledVersion>[];
        }
        if (_disposed) return;
        await _syncScannedVersionsToLibrary(installedVersions);
        if (_disposed) return;
      } while (_rescanVersionsRequested);
    } finally {
      if (!_disposed) {
        scanningVersions = false;
        notifyListeners();
      }
      done.complete();
    }
  }

  static String _pathKey(String path) {
    final String normalized = normalize(path);
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  static String _versionKey(String rootDir, String versionId) {
    final String idKey = Platform.isWindows
        ? versionId.toLowerCase()
        : versionId;
    return '${_pathKey(rootDir)}::$idKey';
  }

  static String _scannedEntryId(InstalledVersion version) {
    final String rootHash = _pathKey(version.rootDir).hashCode
        .toUnsigned(32)
        .toRadixString(16);
    return 'scanned-$rootHash-${version.id}';
  }

  Future<void> _syncScannedVersionsToLibrary(
    List<InstalledVersion> scanned,
  ) async {
    final Set<String> configuredRoots = settings.minecraftDirs
        .map(_pathKey)
        .toSet();
    final Set<String> scannedKeys = scanned
        .map((InstalledVersion v) => _versionKey(v.rootDir, v.id))
        .toSet();

    await library.updateAll((List<AppEntry> entries) {
      bool changed = false;

      // Remove auto-tracked entries whose .minecraft directory was removed or
      // whose version folder no longer exists on disk.
      final int beforeCount = entries.length;
      entries.removeWhere((AppEntry entry) {
        if (!entry.isMinecraft || entry.isDemo) return false;
        final String? dir = entry.minecraftDir;
        if (dir == null || dir.isEmpty) return false;
        if (!configuredRoots.contains(_pathKey(dir))) return true;
        final String? vid = entry.versionId;
        if (vid != null && !scannedKeys.contains(_versionKey(dir, vid))) {
          return true;
        }
        return false;
      });
      if (entries.length != beforeCount) changed = true;

      for (final InstalledVersion version in scanned) {
        if (!version.hasJson) continue;
        final String targetKey = _versionKey(version.rootDir, version.id);
        final int existingIndex = entries.indexWhere((AppEntry entry) {
          if (!entry.isMinecraft || entry.isDemo) return false;
          final String? vid = entry.versionId;
          if (vid == null) return false;
          final bool sameId = Platform.isWindows
              ? vid.toLowerCase() == version.id.toLowerCase()
              : vid == version.id;
          if (!sameId) return false;
          if (entry.minecraftDir == null || entry.minecraftDir!.isEmpty) {
            return true;
          }
          return _versionKey(entry.minecraftDir!, vid) == targetKey;
        });

        if (existingIndex >= 0) {
          final AppEntry existing = entries[existingIndex];
          if (existing.minecraftDir == null || existing.minecraftDir!.isEmpty) {
            entries[existingIndex] = existing.copyWith(
              minecraftDir: version.rootDir,
            );
            changed = true;
          }
          continue;
        }

        entries.add(
          AppEntry(
            id: _scannedEntryId(version),
            name: version.id,
            subtitle: version.loader == 'Vanilla'
                ? '原版 · ${version.minecraftVersion}'
                : '${version.loader} · ${version.minecraftVersion}',
            description: '',
            kind: AppKind.minecraft,
            versionId: version.id,
            loader: version.loader,
            minecraftVersion: version.minecraftVersion,
            minecraftDir: version.rootDir,
            isolated: settings.versionIsolation,
          ),
        );
        changed = true;
      }

      return changed;
    });

    final String? selectedId = librarySelection.value;
    if (selectedId == null || library.byId(selectedId) == null) {
      librarySelection.value = null;
      _selectDefaults();
    }
  }

  Future<void> ensureCoverArt() async {
    try {
      await covers.ensure();
      notifyListeners();
    } on Object {
      // Offline or blocked network: keep the placeholder artwork.
    }
  }

  /// Builds the module context for one install run.
  InstallHostAdapter _moduleContext(
    AppTask task, {
    void Function(String stage, double fraction, String detail)? onProgress,
    bool Function()? isCancelled,
    required Future<String?> Function(String version) downloader,
    Future<String?> Function(String loader, String game, String build)?
    loader,
    Future<String?> Function(String pack, String dir)? modpack,
  }) {
    return InstallHostAdapter(
      root: minecraftRoot,
      isCancelled: isCancelled,
      onProgress: (String stage, double fraction, String detail) {
        task.update(stage: stage, detail: detail, fraction: fraction);
        onProgress?.call(stage, fraction, detail);
      },
      downloadVanilla: downloader,
      installLoader:
          loader ?? (String _, String _, String _) async => null,
      installModpackHandler: modpack ?? (String _, String _) async => null,
    );
  }

  /// Ends a task the user cancelled: downloads already stopped, so the task
  /// disappears instead of lingering as a failed bar.
  void _cancelTask(AppTask task) {
    task.running = false;
    tasks.remove(task);
    notifyListeners();
  }

  Future<void> scanJava() async {
    if (scanningJava) return;
    scanningJava = true;
    notifyListeners();
    final JavaScanResult result = await core.scanJava();
    javaRuntimes = List<JavaRuntime>.of(result.runtimes);
    javaBackend = result.backend;
    if (_disposed) return;
    scanningJava = false;
    notifyListeners();
  }

  /// Launch progress shown by the library hero button while Java resolves
  /// and the process starts. Null when idle.
  String? launchStage;
  double launchFraction = 0;
  bool _launching = false;

  bool get launching => _launching;

  /// Game directory for an entry, respecting version isolation.
  String gameDirectory(AppEntry entry) =>
      VersionIsolation.instanceDir(entry, settings);

  String get minecraftRoot => settings.minecraftDirs.isNotEmpty
      ? settings.minecraftDirs.first
      : AppPaths.defaultMinecraftDir();

  DownloadMirror get downloadMirror => settings.mirror;

  MinecraftInstaller get vanillaInstaller => MinecraftInstaller(
    root: minecraftRoot,
    mirror: downloadMirror,
    downloader: downloader,
  );

  LoaderInstaller get loaderInstaller => LoaderInstaller(
    root: minecraftRoot,
    mirror: downloadMirror,
    downloader: downloader,
  );

  JavaRuntimeManager javaManagerFor(String root) => JavaRuntimeManager(
    root: root,
    mirror: downloadMirror,
    downloader: downloader,
  );

  LaunchContext get launchContext => LaunchContext(
    settings: settings,
    account: auth.account,
    javaRuntimes: javaRuntimes,
    javaManagerFor: javaManagerFor,
  );

  Future<void> launch(AppEntry entry) async {
    if (_launching) return;
    lastError = null;
    try {
      if (entry.isMinecraft) {
        final String? problem = await auth.prepareForLaunch(
          clientId: effectiveClientId,
        );
        if (problem != null) {
          lastError = problem;
          focusAccountLogin();
          notifyListeners();
          return;
        }
      }
      _launching = true;
      launchStage = entry.isMinecraft ? '检查版本与 Java' : '启动进程';
      launchFraction = 0.05;
      notifyListeners();
      await launcher.start(
        entry,
        authenticated: isAuthenticated,
        context: launchContext,
        onProgress: (String stage, double fraction) {
          launchStage = stage;
          launchFraction = fraction;
          notifyListeners();
        },
      );
      notifyListeners();
    } on NotAuthenticatedException catch (error) {
      lastError = error.toString();
      focusAccountLogin();
    } on StateError catch (error) {
      lastError = error.message;
      notifyListeners();
    } on Object catch (error) {
      lastError = error.toString();
      notifyListeners();
    } finally {
      _launching = false;
      launchStage = null;
      launchFraction = 0;
      notifyListeners();
    }
  }

  Future<void> stopActive() async {
    await launcher.stop();
    notifyListeners();
  }

  /// Starts the browser (loopback) sign-in used by PCL2/HMCL. The caller
  /// opens [BrowserSignInTicket.url] and then awaits [BrowserSignInTicket.finish].
  Future<BrowserSignInTicket> beginBrowserLogin({
    void Function(String status)? onStatus,
    bool Function()? isCancelled,
  }) async {
    final String? clientId = effectiveClientId;
    if (clientId == null) {
      throw const MicrosoftAuthException(
        '请填写 Azure 应用 client ID，或设置 HCL_MS_CLIENT_ID 环境变量。',
        code: 'missing_client_id',
      );
    }
    return auth.beginBrowserSignIn(
      clientId,
      onStatus: onStatus,
      isCancelled: isCancelled,
    );
  }

  Future<DeviceCodeInfo> beginLogin() async {
    final String? clientId = effectiveClientId;
    if (clientId == null) {
      throw const MicrosoftAuthException(
        '请填写 Azure 应用 client ID，或设置 HCL_MS_CLIENT_ID 环境变量。',
        code: 'missing_client_id',
      );
    }
    return auth.requestDeviceCode(clientId);
  }

  Future<MinecraftAccount?> completeLogin(
    DeviceCodeInfo info, {
    void Function(String status)? onStatus,
    bool Function()? isCancelled,
  }) async {
    final String? clientId = effectiveClientId;
    if (clientId == null) return null;
    try {
      final MinecraftAccount account = await auth.waitForLogin(
        info,
        clientId: clientId,
        onStatus: onStatus,
        isCancelled: isCancelled,
      );
      lastError = null;
      notifyListeners();
      if (!account.ownsMinecraft) {
        lastError = '登录成功，但该账户没有 Minecraft: Java Edition 档案。';
      }
      return account;
    } on MicrosoftAuthException catch (error) {
      lastError = error.message;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> logout() async {
    await auth.logout();
    notifyListeners();
  }

  Future<void> reloadPlugins() => plugins.load(includeDemo: settings.demoData);

  Future<void> setPluginEnabled(String id, bool enabled) =>
      plugins.setEnabled(id, enabled);

  Future<PluginManifest?> installPlugin(Directory directory) async {
    try {
      final PluginManifest manifest = await plugins.installFromDirectory(
        directory,
      );
      lastError = null;
      notifyListeners();
      return manifest;
    } on FormatException catch (error) {
      lastError = error.message;
      notifyListeners();
      return null;
    }
  }

  Future<void> uninstallPlugin(String id) async {
    try {
      await plugins.uninstall(id);
      lastError = null;
      notifyListeners();
    } on FormatException catch (error) {
      lastError = error.message;
      notifyListeners();
    }
  }

  Future<void> addFeed({
    required String title,
    required String url,
    required bool isFeed,
  }) async {
    final FeedSource source = await feeds.addSource(
      title: title,
      url: url,
      isFeed: isFeed,
    );
    communitySourceId = source.id;
    communityArticleId = null;
    _selectDefaults();
    notifyListeners();
  }

  Future<void> addEntry(AppEntry entry) async {
    await library.add(entry);
    librarySelection.value = entry.id;
    notifyListeners();
  }

  Future<void> updateEntry(AppEntry entry) async {
    await library.update(entry);
    notifyListeners();
  }

  Future<void> removeEntry(String id) async {
    if (launcher.activeApp?.id == id) return;
    await library.remove(id);
    if (librarySelection.value == id) {
      librarySelection.value = null;
      _selectDefaults();
    }
    notifyListeners();
  }

  /// Removes [entry] from the library AND wipes the version it points at
  /// from disk (`versions/<folder>` — which, for isolated instances, also
  /// carries its mods/saves/config). Irreversible; the caller confirms.
  Future<String?> deleteVersionCompletely(AppEntry entry) async {
    if (launcher.activeApp?.id == entry.id) {
      return '该条目正在运行，请先停止再删除。';
    }
    if (!entry.isMinecraft) {
      await removeEntry(entry.id);
      return null;
    }
    final Directory versionDir = Directory(
      join(
        VersionIsolation.minecraftRoot(entry, settings),
        'versions',
        VersionIsolation.versionFolderName(entry),
      ),
    );
    try {
      if (versionDir.existsSync()) {
        await versionDir.delete(recursive: true);
      }
    } on FileSystemException catch (error) {
      return '删除版本文件夹失败：${error.message}';
    }
    await removeEntry(entry.id);
    await scanVersions();
    return null;
  }

  // ---------------------------------------------------------------- 版本安装

  VersionManifest? _manifest;

  VersionManifest? get manifest => _manifest;

  Future<VersionManifest> loadManifest({bool force = false}) async {
    final VersionManifest manifest = await vanillaInstaller.fetchManifest(
      force: force,
    );
    _manifest = manifest;
    notifyListeners();
    return manifest;
  }

  /// Installs a vanilla version and adds a library entry for it.
  Future<AppEntry?> installVersion(
    String versionId, {
    void Function(String stage, double fraction, String detail)? onProgress,
    bool Function()? isCancelled,
  }) async {
    lastError = null;
    notifyListeners();
    if (!installModuleEnabled) {
      lastError = '安装模块已停用，请在「插件管理」中启用。';
      notifyListeners();
      return null;
    }
    bool cancelled() => isCancelled?.call() ?? false;
    final AppTask task = beginTask('安装 Minecraft $versionId');
    try {
      final String? moduleError = await plugin.runInstall(
        plugin.InstallRequest(
          capability: plugin.InstallCapability.vanilla,
          version: versionId,
        ),
        _moduleContext(
          task,
          isCancelled: cancelled,
          onProgress: onProgress,
          downloader: (String v) async {
            await vanillaInstaller.installVanilla(
              v,
              isCancelled: cancelled,
              onProgress: (InstallProgress progress) {
                // The module only reports coarse phase boundaries (2% → 100%);
                // forward the installer's fine-grained progress to both the
                // bottom task bar and the calling dialog.
                task.update(
                  stage: progress.stage,
                  detail: progress.detail,
                  fraction: progress.fraction,
                );
                onProgress?.call(progress.stage, progress.fraction, progress.detail);
              },
            );
            return null;
          },
        ),
      );
      if (cancelled()) {
        throw const InstallCancelled();
      }
      if (moduleError != null) {
        throw InstallException(moduleError);
      }
      final AppEntry entry = AppEntry(
        id: 'vanilla-$versionId',
        name: 'Minecraft $versionId',
        subtitle: '原版 · $versionId',
        description: '',
        kind: AppKind.minecraft,
        versionId: versionId,
        loader: 'Vanilla',
        minecraftVersion: versionId,
        minecraftDir: minecraftRoot,
        isolated: settings.versionIsolation,
      );
      final AppEntry created = await _upsertEntry(entry);
      await scanVersions();
      finishTask(task);
      notifyListeners();
      return created;
    } on InstallCancelled {
      _cancelTask(task);
      return null;
    } on Object catch (error) {
      lastError = error.toString();
      finishTask(task, success: false, error: lastError);
      notifyListeners();
      return null;
    }
  }

  /// Installs a loader build and adds a library entry. The vanilla version is
  /// installed first when missing.
  Future<AppEntry?> installLoader(
    LoaderKind loader,
    String gameVersion,
    String loaderVersion, {
    void Function(String stage, double fraction, String detail)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (_launching) return null;
    _launching = true;
    lastError = null;
    notifyListeners();
    if (!installModuleEnabled) {
      lastError = '安装模块已停用，请在「插件管理」中启用。';
      notifyListeners();
      return null;
    }
    final AppTask task = beginTask('安装 ${loader.label} $gameVersion');
    bool cancelled() => isCancelled?.call() ?? false;
    try {
      JavaRuntime? java = javaManagerFor(minecraftRoot).pickInstalled(
        javaRuntimes,
        defaultPath: settings.defaultJavaPath,
        requiredMajor: _majorFor(gameVersion),
      );
      late final LoaderInstallResult result;
      final String? moduleError = await plugin.runInstall(
        plugin.InstallRequest(
          capability: plugin.InstallCapability.loader,
          version: gameVersion,
          loader: loader.slug,
          loaderVersion: loaderVersion,
        ),
        _moduleContext(
          task,
          isCancelled: cancelled,
          onProgress: onProgress,
          downloader: (String _) async => null,
          loader: (String _, String _, String _) async {
            result = await loaderInstaller.install(
              loader,
              gameVersion,
              loaderVersion,
              javaExecutable: java?.path,
              isCancelled: cancelled,
              onProgress: (InstallProgress progress) {
                task.update(
                  stage: progress.stage,
                  detail: progress.detail,
                  fraction: progress.fraction,
                );
                onProgress?.call(progress.stage, progress.fraction, progress.detail);
              },
            );
            return null;
          },
        ),
      );
      if (cancelled()) {
        throw const InstallCancelled();
      }
      if (moduleError != null) {
        throw InstallException(moduleError);
      }
      if (result.warnings.isNotEmpty) {
        lastError = result.warnings.join(' ');
      }
      final AppEntry entry = AppEntry(
        id: '${result.loader.slug}-${result.gameVersion}-${result.loaderVersion}',
        name: result.loader.slug == 'fabric'
            ? 'Fabric ${result.loaderVersion}'
            : '${result.loader.label} ${result.loaderVersion}',
        subtitle: '${result.loader.label} · ${result.gameVersion}',
        description: '',
        kind: AppKind.minecraft,
        versionId: result.versionId,
        loader: result.loader.label,
        minecraftVersion: result.gameVersion,
        minecraftDir: minecraftRoot,
        isolated: settings.versionIsolation,
      );
      final AppEntry created = await _upsertEntry(entry);
      finishTask(task);
      notifyListeners();
      return created;
    } on InstallCancelled {
      _cancelTask(task);
      return null;
    } on Object catch (error) {
      lastError = error.toString();
      finishTask(task, success: false, error: lastError);
      notifyListeners();
      return null;
    } finally {
      _launching = false;
      notifyListeners();
    }
  }

  /// Java major used to run a loader installer for [gameVersion].
  static int _majorFor(String gameVersion) {
    final Match? match = RegExp(r'^1\.(\d+)(?:\.(\d+))?')
        .firstMatch(gameVersion);
    if (match == null) return 17;
    final int minor = int.parse(match.group(1)!);
    if (minor >= 20) return 21;
    if (minor >= 18) return 17;
    if (minor == 17) return 16;
    return 8;
  }

  Future<AppEntry> _upsertEntry(AppEntry entry) async {
    for (final AppEntry existing in library.entries) {
      if (existing.id == entry.id) {
        await library.update(entry);
        librarySelection.value = entry.id;
        return entry;
      }
    }
    await library.add(entry);
    librarySelection.value = entry.id;
    return entry;
  }

  // ------------------------------------------------------------- Modrinth

  Future<List<BrowseItem>> searchModrinth({
    required BrowseCategory category,
    String query = '',
    String? loader,
    BrowseSort sort = BrowseSort.popular,
    int offset = 0,
  }) => modrinth.search(
    category: category,
    query: query,
    loader: loader,
    sort: sort,
    offset: offset,
  );

  /// Downloads the newest compatible file of [item] into [entry]'s instance.
  /// `.mrpack` projects are installed as a full modpack.
  Future<String?> installFromModrinth({
    required BrowseItem item,
    required AppEntry entry,
    void Function(String stage, double fraction)? onProgress,
  }) async {
    lastError = null;
    notifyListeners();
    try {
      final String? loader = entry.isolated ? _loaderSlug(entry.loader) : null;
      final String gameVersion = entry.minecraftVersion ?? '';
      final List<ModrinthVersion> versions = await modrinth.versions(
        item.id,
        gameVersion: gameVersion.isEmpty ? null : gameVersion,
        loader: loader,
      );
      final ModrinthVersion? version = ModrinthClient.pick(
        versions,
        gameVersion: gameVersion,
        loader: loader,
      );
      if (version == null) {
        lastError = '${item.name} 没有适用于该实例的版本。';
        notifyListeners();
        return null;
      }
      final String gameDir = gameDirectory(entry);
      final String subdir = switch (item.category) {
        BrowseCategory.shader => 'shaderpacks',
        BrowseCategory.modpack => '',
        _ => 'mods',
      };
      final File file = await modrinth.download(
        version,
        join(gameDir, subdir),
        onProgress: onProgress,
      );
      if (item.category == BrowseCategory.modpack ||
          file.path.toLowerCase().endsWith('.mrpack')) {
        final ModpackInstaller pack = ModpackInstaller(downloader: downloader);
        final ModpackManifest manifest = await pack.install(
          file,
          gameDir,
          onProgress: (String stage, double fraction, String detail) {
            onProgress?.call(stage, fraction);
          },
        );
        notifyListeners();
        return '已安装整合包 ${manifest.name} ${manifest.versionId}';
      }
      notifyListeners();
      return '已安装 ${version.fileName}';
    } on Object catch (error) {
      lastError = error.toString();
      notifyListeners();
      return null;
    }
  }

  static String? _loaderSlug(String? loader) {
    switch (loader?.toLowerCase()) {
      case 'fabric':
        return 'fabric';
      case 'forge':
        return 'forge';
      case 'neoforge':
        return 'neoforge';
      default:
        return null;
    }
  }

  // ------------------------------------------------------------ 社区

  Future<void> refreshFeeds([String? sourceId]) async {
    await feeds.refresh(sourceId);
    notifyListeners();
  }

  Future<void> removeFeedSource(String id) async {
    await feeds.removeSource(id);
    if (communitySourceId == id) {
      communitySourceId = null;
      _selectDefaults();
    }
    notifyListeners();
  }

  // ------------------------------------------------------------ 皮肤

  Future<String?> uploadSkin(File file, {String variant = 'classic'}) async {
    lastError = null;
    try {
      await auth.uploadSkin(file, variant: variant);
      return null;
    } on MicrosoftAuthException catch (error) {
      lastError = error.message;
      notifyListeners();
      return error.message;
    } on Object catch (error) {
      lastError = error.toString();
      notifyListeners();
      return error.toString();
    }
  }

  // ------------------------------------------------------------ 更新

  Future<UpdateCheckResult> checkForUpdates() async {
    final UpdateCheckResult result = await updates.check(
      settings.updateManifestUrl,
    );
    notifyListeners();
    return result;
  }

  Future<File?> downloadUpdate(UpdateRelease release) async {
    final File? file = await updates.download(release);
    notifyListeners();
    return file;
  }

  Future<void> applyUpdate(File file, {String? executableName}) =>
      updates.apply(file, executableName: executableName);

  void setStatsFilter(StatsFilter filter) {
    statsFilter = filter;
    notifyListeners();
  }

  void clearError() {
    lastError = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    library.removeListener(_childChanged);
    stats.removeListener(_childChanged);
    feeds.removeListener(_childChanged);
    plugins.removeListener(_childChanged);
    auth.removeListener(_childChanged);
    installModules.removeListener(_childChanged);
    launcher.removeListener(_childChanged);
    launcher.dispose();
    librarySelection.dispose();
    library.dispose();
    stats.dispose();
    feeds.dispose();
    plugins.dispose();
    auth.dispose();
    super.dispose();
  }
}
