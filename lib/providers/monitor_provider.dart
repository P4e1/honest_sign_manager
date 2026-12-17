import 'package:flutter/foundation.dart';

import '../models/product.dart';
import '../models/terminal.dart';
import '../services/excel_service.dart';
import '../services/database_service.dart';
import '../services/monitor_service.dart';
import '../services/settings_service.dart';

/// Условие фильтра по остатку.
enum StockFilterMode {
  any('Любой остаток'),
  lessThan('Меньше чем'),
  moreThan('Больше чем'),
  zero('Равно нулю');

  final String label;
  const StockFilterMode(this.label);
}

/// Раздел мониторинга: список остатков, фильтры, опрос.
class MonitorProvider extends ChangeNotifier {
  final DatabaseService _db;
  final SettingsService _settings;
  final MonitorService _service;

  MonitorProvider(this._db, this._settings)
      : _service = MonitorService(_settings);

  // ─────────────────────────── Состояние ───────────────────────────

  List<Terminal> terminals = [];
  List<Product> products = [];

  List<TerminalResult> results = [];

  DateTime? loadedAt;
  bool isLoading = false;
  bool isImporting = false;
  String? error;
  String? progressText;

  bool showHiddenProducts = false;

  // Фильтры
  String search = '';
  StockFilterMode filterMode = StockFilterMode.any;
  int filterValue = 200;

  /// Фильтр по конкретному терминалу: null — все.
  int? filterTerminalDbId;

  bool _cancelRequested = false;

  // ─────────────────────────── Вычисляемые ───────────────────────────

  List<Terminal> get enabledTerminals =>
      terminals.where((t) => t.isEnabled).toList();

  List<Product> get visibleProducts => showHiddenProducts
      ? products
      : products.where((p) => !p.isHidden).toList();

  bool get hasToken => _settings.token.isNotEmpty;

  bool get canPoll =>
      !isLoading && enabledTerminals.isNotEmpty && products.isNotEmpty;

  int get totalRequests => enabledTerminals.length * products.length;

  /// Остаток по паре товар/терминал. null — данных нет.
  int? countFor(int productId, Terminal terminal) {
    for (final result in results) {
      if (result.terminal.dbId == terminal.dbId) {
        return result.cells[productId]?.count;
      }
    }
    return null;
  }

  bool hasResultFor(int productId, Terminal terminal) {
    for (final result in results) {
      if (result.terminal.dbId == terminal.dbId) {
        return result.cells.containsKey(productId);
      }
    }
    return false;
  }

  int? totalFor(int productId) {
    var sum = 0;
    var found = false;
    for (final terminal in enabledTerminals) {
      final count = countFor(productId, terminal);
      if (count != null) {
        sum += count;
        found = true;
      }
    }
    return found ? sum : null;
  }

  /// Товары после фильтров.
  List<Product> get filteredProducts {
    final query = search.trim().toLowerCase();

    var list = visibleProducts;

    if (query.isNotEmpty) {
      list = list
          .where((p) =>
              p.id.toString().startsWith(query) ||
              p.name.toLowerCase().contains(query))
          .toList();
    }

    if (filterMode != StockFilterMode.any) {
      list = list.where(_passesStockFilter).toList();
    }

    return list;
  }

  /// Проверяет товар по выбранному условию остатка.
  ///
  /// Если задан конкретный терминал — смотрим только его остаток,
  /// иначе сумму по всем терминалам.
  bool _passesStockFilter(Product product) {
    if (filterTerminalDbId != null) {
      final terminal =
          terminals.firstWhere((t) => t.dbId == filterTerminalDbId,
              orElse: () => terminals.first);
      final count = countFor(product.id, terminal);
      return _matches(count);
    }
    return _matches(totalFor(product.id));
  }

  bool _matches(int? count) {
    // Товар без данных фильтром «меньше чем» не показываем: иначе
    // недоступность терминала выглядела бы как «остаток 0, пора заказывать».
    if (count == null) return false;
    return switch (filterMode) {
      StockFilterMode.any => true,
      StockFilterMode.lessThan => count < filterValue,
      StockFilterMode.moreThan => count > filterValue,
      StockFilterMode.zero => count == 0,
    };
  }

  /// Сколько товаров ниже порога — для подписи на кнопке.
  int get belowThresholdCount {
    final threshold = _settings.threshold;
    var count = 0;
    for (final product in visibleProducts) {
      final total = totalFor(product.id);
      if (total != null && total < threshold) count++;
    }
    return count;
  }

  // ─────────────────────────── Инициализация ───────────────────────────

  Future<void> init() async {
    filterValue = _settings.threshold;
    await Future.wait([reloadTerminals(), reloadProducts()]);
    await _restoreSnapshot();
  }

  Future<void> reloadTerminals() async {
    terminals = await _db.getTerminals();
    notifyListeners();
  }

  Future<void> reloadProducts() async {
    products = await _db.getProducts();
    notifyListeners();
  }

  /// Показывает прошлый снимок, чтобы не было пустого экрана до опроса.
  Future<void> _restoreSnapshot() async {
    final snapshot = await _db.loadSnapshot();
    if (snapshot.isEmpty) return;

    results = [
      for (final terminal in terminals)
        TerminalResult(
          terminal: terminal,
          cells: snapshot.cells[terminal.key] ?? const {},
          requests: 0,
          elapsed: Duration.zero,
        ),
    ];
    loadedAt = snapshot.loadedAt;
    notifyListeners();
  }

  // ─────────────────────────── Ввод ───────────────────────────

  void setSearch(String value) {
    if (search == value) return;
    search = value;
    notifyListeners();
  }

  void setFilterMode(StockFilterMode mode, {int? value}) {
    filterMode = mode;
    if (value != null) filterValue = value;
    notifyListeners();
  }

  void setFilterValue(int value) {
    filterValue = value;
    notifyListeners();
  }

  void setFilterTerminal(int? dbId) {
    filterTerminalDbId = dbId;
    notifyListeners();
  }

  void setShowHiddenProducts(bool value) {
    showHiddenProducts = value;
    notifyListeners();
  }

  // ─────────────────────────── Терминалы ───────────────────────────

  Future<String?> addTerminal(String name, String url) async {
    final trimmedUrl = url.trim();
    if (name.trim().isEmpty) return 'Введите название терминала';
    if (trimmedUrl.isEmpty) return 'Введите адрес терминала';

    final candidate = Terminal(name: name.trim(), url: trimmedUrl);
    final duplicate =
        terminals.any((t) => t.key == candidate.key);
    if (duplicate) {
      return 'Терминал с адресом ${candidate.key} уже есть в списке';
    }

    await _db.insertTerminal(candidate);
    await reloadTerminals();
    return null;
  }

  Future<void> updateTerminal(Terminal terminal) async {
    await _db.updateTerminal(terminal);
    await reloadTerminals();
  }

  Future<void> deleteTerminal(Terminal terminal) async {
    if (terminal.dbId == null) return;
    await _db.deleteTerminal(terminal.dbId!);
    if (filterTerminalDbId == terminal.dbId) filterTerminalDbId = null;
    await reloadTerminals();
  }

  // ─────────────────────────── Импорт справочника ───────────────────────────

  Future<String?> importProducts(String path) async {
    isImporting = true;
    notifyListeners();
    try {
      final result = await ExcelService.readProducts(path);
      if (result.products.isEmpty) {
        return 'В файле не найдено ни одного товара. '
            'Нужны столбцы: A — ID, B — наименование.';
      }
      await _db.replaceProducts(result.products);
      await reloadProducts();

      if (result.errors.isNotEmpty) {
        return 'Импортировано ${result.products.length}, '
            'пропущено строк с ошибками: ${result.errors.length}';
      }
      return null;
    } catch (e) {
      return 'Не удалось прочитать файл: '
          '${e is FormatException ? e.message : e}';
    } finally {
      isImporting = false;
      notifyListeners();
    }
  }

  // ─────────────────────────── Опрос ───────────────────────────

  void cancelPoll() {
    _cancelRequested = true;
    notifyListeners();
  }

  Future<void> poll() async {
    if (!canPoll) return;

    isLoading = true;
    error = null;
    _cancelRequested = false;
    progressText = 'Опрос терминалов…';
    notifyListeners();

    try {
      final polled = await _service.poll(
        terminals: enabledTerminals,
        products: visibleProducts,
        onProgress: (terminalName, done, total) {
          progressText = '$terminalName: $done из $total товаров';
          notifyListeners();
        },
        isCancelled: () => _cancelRequested,
      );

      results = polled;
      loadedAt = DateTime.now();

      // Недоступный терминал — это предупреждение, а не провал всего опроса.
      final broken = polled.where((r) => r.fatalError != null).toList();
      if (broken.isNotEmpty) {
        error = 'Не отвечают: ${broken.map((r) => r.terminal.name).join(', ')}';
      }

      await _db.saveSnapshot(polled);
    } catch (e) {
      error = 'Ошибка опроса: $e';
    } finally {
      isLoading = false;
      progressText = null;
      notifyListeners();
    }
  }
}
