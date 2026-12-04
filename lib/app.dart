import 'dart:async';
import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:window_manager/window_manager.dart';

import 'core/constants.dart';
import 'core/models/app_settings.dart';
import 'state/app_scope.dart';
import 'state/app_state.dart';
import 'theme/fluent_theme.dart';
import 'ui/shell/home_shell.dart';
import 'ui/shell/splash_screen.dart';

class HclApp extends StatefulWidget {
  const HclApp({super.key, this.showSplash = true});

  /// Disabled by widget tests so they can assert the main shell directly.
  final bool showSplash;

  @override
  State<HclApp> createState() => _HclAppState();
}

class _HclAppState extends State<HclApp> {
  Timer? _splashTimer;
  late bool _showSplash = widget.showSplash;

  /// The theme only depends on theme mode + accent color. FluentThemeData has
  /// no operator ==, so rebuilding it per build handed every dependent widget
  /// a fresh instance and re-themed the whole app on every state tick; reuse
  /// the same instances until those two settings change.
  AppThemeMode? _themeMode;
  int? _accentColorValue;
  FluentThemeData? _lightTheme;
  FluentThemeData? _darkTheme;

  @override
  void initState() {
    super.initState();
    if (_showSplash) {
      _splashTimer = Timer(const Duration(milliseconds: 1500), () {
        if (mounted) setState(() => _showSplash = false);
      });
    }
  }

  @override
  void dispose() {
    _splashTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppState app = AppScope.of(context);
    if (_themeMode != app.settings.themeMode ||
        _accentColorValue != app.settings.accentColorValue) {
      _themeMode = app.settings.themeMode;
      _accentColorValue = app.settings.accentColorValue;
      _lightTheme = buildFluentTheme(
        settings: app.settings,
        platformBrightness: Brightness.light,
      );
      _darkTheme = buildFluentTheme(
        settings: app.settings,
        platformBrightness: Brightness.dark,
      );
    }
    return FluentApp(
      title: AppInfo.name,
      debugShowCheckedModeBanner: false,
      locale: const Locale('zh'),
      supportedLocales: const <Locale>[Locale('zh'), Locale('en', 'US')],
      theme: _lightTheme,
      darkTheme: _darkTheme,
      themeMode: switch (app.settings.themeMode) {
        AppThemeMode.system => ThemeMode.system,
        AppThemeMode.light => ThemeMode.light,
        AppThemeMode.dark => ThemeMode.dark,
      },
      home: _WindowFrame(
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 420),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (Widget child, Animation<double> animation) {
            final Animation<double> curved = CurvedAnimation(
              parent: animation,
              curve: Curves.easeOutCubic,
            );
            return FadeTransition(
              opacity: curved,
              child: ScaleTransition(
                scale: Tween<double>(begin: 0.985, end: 1).animate(curved),
                child: child,
              ),
            );
          },
          child: _showSplash
              ? const SplashScreen(key: ValueKey<String>('splash'))
              : const HomeShell(key: ValueKey<String>('home')),
        ),
      ),
    );
  }
}

/// Applies Windows 11-matched 8px rounded corners to the window surface on
/// platforms without native DWM corner clipping (Linux). On Windows 11, DWM
/// clips and borders the window natively via `DWMWA_WINDOW_CORNER_PREFERENCE`
/// so no redundant Flutter clip layer is added.
class _WindowFrame extends StatefulWidget {
  const _WindowFrame({required this.child});

  final Widget child;

  @override
  State<_WindowFrame> createState() => _WindowFrameState();
}

class _WindowFrameState extends State<_WindowFrame> with WindowListener {
  bool _maximizedOrFullScreen = false;

  bool get _needsSoftwareRounding => !kIsWeb && Platform.isLinux;

  @override
  void initState() {
    super.initState();
    if (_needsSoftwareRounding) {
      windowManager.addListener(this);
      _syncWindowState();
    }
  }

  Future<void> _syncWindowState() async {
    try {
      final bool maxed = await windowManager.isMaximized();
      final bool full = await windowManager.isFullScreen();
      if (mounted && (maxed || full) != _maximizedOrFullScreen) {
        setState(() => _maximizedOrFullScreen = maxed || full);
      }
    } on Object {
      // Widget test host has no window_manager plugin.
    }
  }

  @override
  void onWindowMaximize() {
    if (mounted) setState(() => _maximizedOrFullScreen = true);
  }

  @override
  void onWindowUnmaximize() {
    if (mounted) setState(() => _maximizedOrFullScreen = false);
  }

  @override
  void onWindowEnterFullScreen() {
    if (mounted) setState(() => _maximizedOrFullScreen = true);
  }

  @override
  void onWindowLeaveFullScreen() {
    if (mounted) setState(() => _maximizedOrFullScreen = false);
  }

  @override
  void dispose() {
    if (_needsSoftwareRounding) {
      windowManager.removeListener(this);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_needsSoftwareRounding) {
      return widget.child;
    }
    final FluentPalette palette = FluentColors.of(context).palette;
    final bool rounded = !_maximizedOrFullScreen;
    final BorderRadius radius = rounded
        ? BorderRadius.circular(FluentTokens.windowCornerRadius)
        : BorderRadius.zero;
    return ClipRRect(
      borderRadius: radius,
      clipBehavior: rounded ? Clip.antiAlias : Clip.none,
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: radius,
          border: rounded ? Border.all(color: palette.border) : null,
        ),
        child: widget.child,
      ),
    );
  }
}
