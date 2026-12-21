import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Локальные настройки приложения.
class SettingsService extends ChangeNotifier {
  static const _kToken = 'token';
  static const _kRecentUrls = 'recent_terminal_urls';
  static const _kBatchSize = 'batch_size';
  static const _kStorePath = 'store_path';
  static const _kThreshold = 'threshold';
  static const _kConcurrency = 'concurrency';
  static const _kAdminMode = 'admin_mode';
  static const _kSelectedTerminal = 'selected_terminal_id';

  /// Порог «пора заказывать» — из мониторинга остатков.
  static const defaultThreshold = 200;

  /// Сколько запросов одновременно отправлять одному терминалу при мониторинге.
  /// Значение взято из замеров в test/poller_benchmark_test.dart.
  static const defaultConcurrency = 8;

  static const defaultStorePath =
      r'\\192.168.2.11\obmen\Работа\HonestSignManager для весовых терминалов';
  static const maxRecentUrls = 10;
  static const defaultBatchSize = 1000;

  late final SharedPreferences _prefs;

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
  }

  // ─── Токен ───────────────────────────────────────────────────────────────────

  String get token => _prefs.getString(_kToken) ?? '';
  Future<void> setToken(String value) =>
      _prefs.setString(_kToken, value.trim());

  // ─── Последние адреса ────────────────────────────────────────────────────────

  List<String> get recentUrls => _prefs.getStringList(_kRecentUrls) ?? [];

  Future<void> addRecentUrl(String url) async {
    final list = recentUrls..remove(url);
    list.insert(0, url);
    if (list.length > maxRecentUrls) list.removeRange(maxRecentUrls, list.length);
    await _prefs.setStringList(_kRecentUrls, list);
  }

  Future<void> removeRecentUrl(String url) async {
    final list = recentUrls..remove(url);
    await _prefs.setStringList(_kRecentUrls, list);
  }

  Future<void> clearRecentUrls() => _prefs.remove(_kRecentUrls);

  // ─── Размер пачки ────────────────────────────────────────────────────────────

  int get batchSize => _prefs.getInt(_kBatchSize) ?? defaultBatchSize;
  Future<void> setBatchSize(int value) => _prefs.setInt(_kBatchSize, value);

  // ─── Путь к файловому серверу ────────────────────────────────────────────────

  String get storePath => _prefs.getString(_kStorePath) ?? defaultStorePath;
  Future<void> setStorePath(String value) =>
      _prefs.setString(_kStorePath, value.trim());

  // ─── Мониторинг остатков ───────────────────────────────────────────────────

  int get threshold => _prefs.getInt(_kThreshold) ?? defaultThreshold;
  Future<void> setThreshold(int value) => _prefs.setInt(_kThreshold, value);

  int get concurrency => _prefs.getInt(_kConcurrency) ?? defaultConcurrency;
  Future<void> setConcurrency(int value) =>
      _prefs.setInt(_kConcurrency, value);

  // ─── Режим администратора ─────────────────────────────────────────────────────

  /// Включает редактирование критичных настроек: токен, справочник товаров,
  /// путь к файловому серверу, размер пачки, порог мониторинга и терминалы.
  bool get adminMode => _prefs.getBool(_kAdminMode) ?? false;

  Future<void> setAdminMode(bool value) async {
    await _prefs.setBool(_kAdminMode, value);
    notifyListeners();
  }

  // ─── Выбранный терминал на вкладке «Выгрузка» ─────────────────────────────────────

  int? get selectedTerminalId => _prefs.getInt(_kSelectedTerminal);

  Future<void> setSelectedTerminalId(int? id) async {
    if (id == null) {
      await _prefs.remove(_kSelectedTerminal);
    } else {
      await _prefs.setInt(_kSelectedTerminal, id);
    }
  }
}
