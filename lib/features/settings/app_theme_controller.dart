import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Persists and broadcasts the user's selected [ThemeMode] without modifying
/// the Drift database schema.
class AppThemeController extends ValueNotifier<ThemeMode> {
  AppThemeController({
    ThemeMode initialMode = ThemeMode.system,
    File? prefsFile,
    Future<Directory> Function()? directoryProvider,
  }) : _explicitPrefsFile = prefsFile,
       _directoryProvider =
           directoryProvider ?? getApplicationDocumentsDirectory,
       super(initialMode);

  static const String defaultFileName = 'offlink_ui_prefs.json';

  final File? _explicitPrefsFile;
  final Future<Directory> Function() _directoryProvider;
  File? _resolvedFile;
  Future<void> _writeChain = Future<void>.value();

  Future<void> initialize() async {
    try {
      final file = await _getPrefsFile();
      if (file == null || !await file.exists()) return;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        final modeName = decoded['themeMode'] as String?;
        final parsed = ThemeMode.values.where((m) => m.name == modeName);
        if (parsed.isNotEmpty) {
          value = parsed.first;
        }
      }
    } catch (_) {
      // Fall back to current theme mode if local prefs cannot be read.
    }
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    if (value == mode) return;
    value = mode;
    _writeChain = Zone.root.run(
      () => _writeChain.then((_) async {
        try {
          final file = await _getPrefsFile();
          if (file == null) return;
          if (!await file.parent.exists()) {
            await file.parent.create(recursive: true);
          }
          await file.writeAsString(
            jsonEncode({'themeMode': mode.name}),
            flush: true,
          );
        } catch (_) {
          // Ignore disk persistence failures in restricted environments.
        }
      }),
    );
    await _writeChain;
  }

  Future<File?> _getPrefsFile() async {
    if (_resolvedFile != null) return _resolvedFile;
    if (_explicitPrefsFile != null) {
      _resolvedFile = _explicitPrefsFile;
      return _resolvedFile;
    }
    try {
      final dir = await _directoryProvider();
      _resolvedFile = File(p.join(dir.path, defaultFileName));
      return _resolvedFile;
    } catch (_) {
      return null;
    }
  }
}
