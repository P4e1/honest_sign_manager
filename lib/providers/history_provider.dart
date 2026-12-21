import 'dart:io';

import 'package:flutter/material.dart';

import '../models/marking_code.dart';
import '../models/upload_record.dart';
import '../services/database_service.dart';
import '../services/settings_service.dart';
import '../services/shared_store.dart';
import '../services/sync_service.dart';
import '../services/terminal_api.dart';
import '../utils/terminal_address.dart';

class HistoryProvider extends ChangeNotifier {
  final DatabaseService _db;
  final SettingsService _settings;

  HistoryProvider(this._db, this._settings);

  List<UploadRecord> _all = [];
  bool isLoading = false;
  final Set<int> deletingIds = <int>{};

  bool get isDeleting => deletingIds.isNotEmpty;

  /// Наименования терминалов (IP:порт → имя из вкладки «Терминалы»).
  Map<String, String> _terminalNames = {};

  String terminalLabel(String key) => _terminalNames[key] ?? key;

  /// Результат последней синхронизации.
  SyncResult? lastSync;
  DateTime? lastSyncAt;

  // ─── Фильтры ─────────────────────────────────────────────────────────────────

  String search = '';
  String? terminalKey;
  int? productId;
  String? status;
  DateTimeRange? dateRange;

  bool get hasFilters =>
      search.isNotEmpty ||
      terminalKey != null ||
      productId != null ||
      status != null ||
      dateRange != null;

  List<String> get terminalKeys =>
      (_all.map((r) => r.terminalKey).toSet().toList()..sort());

  Map<int, String> get productsInHistory {
    final map = <int, String>{};
    for (final r in _all) {
      map.putIfAbsent(r.productId, () => r.productName);
    }
    final ids = map.keys.toList()..sort();
    return {for (final id in ids) id: map[id]!};
  }

  List<UploadRecord> get records {
    final q = search.trim().toLowerCase();
    return _all.where((r) {
      if (terminalKey != null && r.terminalKey != terminalKey) return false;
      if (productId != null && r.productId != productId) return false;
      if (status != null && r.status != status) return false;
      if (dateRange != null) {
        final from = DateUtils.dateOnly(dateRange!.start);
        final to = DateUtils.dateOnly(dateRange!.end)
            .add(const Duration(days: 1));
        if (r.uploadedAt.isBefore(from) || !r.uploadedAt.isBefore(to)) {
          return false;
        }
      }
      if (q.isNotEmpty) {
        final haystack = [
          r.productName,
          r.productId.toString(),
          r.terminalKey,
          r.terminalUrl,
          _terminalNames[r.terminalKey] ?? '',
          r.fileName,
          r.author,
          r.deletedBy,
          r.storeId,
        ].join(' ').toLowerCase();
        if (!haystack.contains(q)) return false;
      }
      return true;
    }).toList();
  }

  // ─── Изменение фильтров ──────────────────────────────────────────────────────

  void setSearch(String v) { search = v; notifyListeners(); }
  void setTerminalKey(String? v) { terminalKey = v; notifyListeners(); }
  void setProductId(int? v) { productId = v; notifyListeners(); }
  void setStatus(String? v) { status = v; notifyListeners(); }
  void setDateRange(DateTimeRange? v) { dateRange = v; notifyListeners(); }

  void clearFilters() {
    search = '';
    terminalKey = null;
    productId = null;
    status = null;
    dateRange = null;
    notifyListeners();
  }

  // ─── Загрузка данных ─────────────────────────────────────────────────────────

  /// Синхронизирует с шарой, потом читает кеш.
  Future<void> load() async {
    isLoading = true;
    notifyListeners();
    try {
      await _sync();
      _all = await _db.getRecords();
      await _loadTerminalNames();
    } finally {
      isLoading = false;
      notifyListeners();
    }
  }

  /// Только обновить из локального кеша, без обращения к шаре.
  Future<void> reload() async {
    _all = await _db.getRecords();
    await _loadTerminalNames();
    notifyListeners();
  }

  Future<void> _loadTerminalNames() async {
    try {
      final terminals = await _db.getTerminals();
      _terminalNames = {for (final t in terminals) t.key: t.name};
    } catch (_) {
      // Список терминалов недоступен — в интерфейсе останется ключ IP:порт.
    }
  }

  Future<void> _sync() async {
    final storePath = _settings.storePath;
    if (storePath.isEmpty) return;

    final store = SharedStore(storePath);
    final sync = SyncService(_db, store);
    lastSync = await sync.sync();
    lastSyncAt = DateTime.now();
  }

  Future<List<MarkingCode>> codesOf(UploadRecord record) =>
      _db.getCodes(record.id!);

  // ─── Удаление с терминала ────────────────────────────────────────────────────

  /// Возвращает текст ошибки или null при успехе.
  Future<String?> deleteFromTerminal(UploadRecord record) =>
      _deleteRecordCodes(record);

  /// Удаляет коды всех выбранных записей с их терминалов.
  /// Возвращает текст ошибки или null, если удалось всё.
  Future<String?> deleteCodesOfRecords(List<UploadRecord> records) async {
    final loaded = records
        .where((r) => r.isLoaded && r.id != null)
        .toList();
    if (records.isEmpty) return 'Не выбрано ни одной записи';
    if (loaded.isEmpty) {
      return 'Среди выбранных нет записей со статусом «${RecordStatus.loaded}»';
    }

    final failures = <String>[];
    for (final record in loaded) {
      final error = await _deleteRecordCodes(record);
      if (error != null) failures.add('№${record.id} — $error');
    }
    if (failures.isEmpty) return null;
    return 'Не удалось удалить коды (${failures.length}):\n${failures.join('\n')}';
  }

  Future<String?> _deleteRecordCodes(UploadRecord record) async {
    if (record.id == null) return 'Запись ещё не сохранена';
    final token = _settings.token;
    if (token.isEmpty) {
      return 'Не задан токен авторизации (вкладка «Настройки»). Обратитесь к администратору';
    }

    final terminal = TerminalAddress.tryParse(record.terminalUrl);
    if (terminal == null) {
      return 'Некорректный адрес терминала в записи';
    }

    deletingIds.add(record.id!);
    notifyListeners();

    try {
      final codes = await _db.getCodes(record.id!);
      if (codes.isEmpty) return 'В записи нет кодов';

      final res = await TerminalApi(token).deleteCodes(
        terminal: terminal,
        base64Codes: codes.map((c) => c.base64).toList(),
      );

      if (!res.ok) {
        return res.statusCode == null
            ? res.error
            : 'Ошибка ${res.statusCode}: ${res.error}';
      }

      // Сохраняем локально и запоминаем компьютер, с которого удалили.
      final machine = Platform.localHostname;
      await _db.markRecordDeleted(record.id!,
          pendingTombstone: true, deletedBy: machine);

      // Пробуем сразу дослать надгробие на шару.
      await _writeTombstone(record.storeId, machine);

      _all = await _db.getRecords();
      return null;
    } finally {
      deletingIds.remove(record.id!);
      notifyListeners();
    }
  }

  /// Пишет надгробие на шару; при недоступности оставляет в очереди.
  Future<void> _writeTombstone(String storeId, String machine) async {
    final storePath = _settings.storePath;
    if (storePath.isEmpty) return;
    try {
      final store = SharedStore(storePath);
      await store.writeTombstone(storeId, machine: machine);
      await _db.markTombstoneSynced(storeId);
    } catch (_) {
      // Шара недоступна — надгробие в очереди, дойдёт при синхронизации.
    }
  }
}
