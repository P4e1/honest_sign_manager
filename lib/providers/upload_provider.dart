import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/code_position.dart';
import '../models/code_type.dart';
import '../models/marking_code.dart';
import '../models/product.dart';
import '../models/terminal.dart';
import '../models/upload_record.dart';
import '../services/code_processor.dart';
import '../services/database_service.dart';
import '../services/excel_service.dart';
import '../services/settings_service.dart';
import '../services/shared_store.dart';
import '../services/terminal_api.dart';
import '../utils/terminal_address.dart';

/// Дубликаты, найденные в истории для выбранного терминала.
class DuplicateCheck {
  /// Коды файла, которые уже загружены на этот терминал.
  final Set<String> codes;

  /// Записи истории, в которых они лежат, и сколько кодов в каждой.
  final List<DuplicateGroup> groups;

  const DuplicateCheck(this.codes, this.groups);

  bool get isEmpty => codes.isEmpty;
}

class DuplicateGroup {
  final UploadRecord record;
  final int count;
  const DuplicateGroup(this.record, this.count);
}

/// Итог выгрузки для вывода пользователю.
class UploadOutcome {
  final bool success;
  final String message;
  final int? statusCode;
  const UploadOutcome(this.success, this.message, [this.statusCode]);
}

class UploadProvider extends ChangeNotifier {
  final DatabaseService _db;
  final SettingsService _settings;

  UploadProvider(this._db, this._settings);

  // ------------------------------ состояние ------------------------------

  String? fileName;
  CodeParseResult? parsed;
  bool isReadingFile = false;

  /// Терминалы из вкладки «Терминалы»: выбор идёт по наименованию, а адрес
  /// хранится внутри выбранного терминала.
  List<Terminal> terminals = [];
  Terminal? selectedTerminal;

  List<Product> products = [];
  bool showHiddenProducts = false;
  Product? selectedProduct;

  /// Тип товара для выгрузки. Обязателен: пока не выбран, кнопка «Выгрузить»
  /// неактивна — терминал по-разному обрабатывает штучный и весовой товар.
  CodeType? codeType;

  bool isUploading = false;
  String? progressText;
  UploadOutcome? outcome;

  /// Товар был выбран автоматически по названию из файла — нужен для подсказки.
  bool productAutoSelected = false;

  /// Предупреждение о расхождении: название в файле не совпало с товаром
  /// в справочнике. Показывается рядом с кнопкой сброса файла.
  String? nameMismatchWarning;

  /// Все корректные коды файла.
  List<String> get allCodes => parsed?.codes ?? const [];

  /// Позиции (товары) файла в порядке появления.
  List<CodePosition> get positions => parsed?.positions ?? const [];

  /// В файле несколько позиций — выгрузка идёт по очереди, с подтверждением
  /// каждой позиции.
  bool get cycleMode => positions.length > 1;

  /// Цикл по позициям запущен кнопкой «Выгрузить».
  bool cycleActive = false;

  /// Номер текущей позиции цикла, с нуля. После последней позиции становится
  /// равен [positions.length] — это и есть конец цикла.
  int cycleIndex = 0;

  /// Конец цикла: все позиции выгружены, осталось нажать «Завершить выгрузку».
  bool get cycleFinished => cycleActive && cycleIndex >= positions.length;

  /// Текущая позиция цикла. null, пока цикл не запущен или уже закончен.
  CodePosition? get currentPosition {
    if (!cycleActive || cycleFinished) return null;
    return positions[cycleIndex];
  }

  /// Коды, которые уйдут в терминал сейчас: у цикла — коды текущей позиции,
  /// у файла с одной позицией — все коды файла.
  List<String> get codes => currentPosition?.codes ?? allCodes;

  TerminalAddress? get terminal => selectedTerminal == null
      ? null
      : TerminalAddress.tryParse(selectedTerminal!.url);

  bool get hasToken => _settings.token.isNotEmpty;

  List<Product> get visibleProducts => showHiddenProducts
      ? products
      : products.where((p) => !p.isHidden).toList();

  bool get canUpload =>
      !isUploading &&
      !cycleFinished &&
      codes.isNotEmpty &&
      terminal != null &&
      selectedProduct != null &&
      codeType != null &&
      (!cycleMode || cycleActive);

  /// Можно начать цикл по позициям файла: терминал выбран, коды есть.
  bool get canStartCycle =>
      !isUploading &&
      cycleMode &&
      !cycleActive &&
      allCodes.isNotEmpty &&
      terminal != null;

  // ------------------------------ загрузка данных ------------------------------

  Future<void> init() async {
    await reloadTerminals();
    await reloadProducts();
  }

  /// Перечитывает список терминалов. Выбор сбрасывается, если терминал
  /// удалили — чтобы коды не ушли не на тот терминал.
  Future<void> reloadTerminals() async {
    final list = await _db.getTerminals();
    terminals = list;

    Terminal? found;
    final savedId = _settings.selectedTerminalId;
    if (savedId != null) {
      for (final t in list) {
        if (t.dbId == savedId) found = t;
      }
    }
    selectedTerminal = found;
    notifyListeners();
  }

  Future<void> reloadProducts() async {
    products = await _db.getProducts();
    if (selectedProduct != null && !products.contains(selectedProduct)) {
      selectedProduct = null;
    }
    notifyListeners();
  }

  // ------------------------------ ввод пользователя ------------------------------

  /// Выбор терминала по наименованию из зарегистрированного списка.
  void setSelectedTerminal(Terminal? terminal) {
    if (terminal?.dbId == selectedTerminal?.dbId) return;
    selectedTerminal = terminal;
    unawaited(_settings.setSelectedTerminalId(terminal?.dbId));
    notifyListeners();
  }

  void setProduct(Product? product) {
    if (product == selectedProduct) return;
    selectedProduct = product;
    productAutoSelected = false;
    nameMismatchWarning = null;
    notifyListeners();
  }

  void setShowHiddenProducts(bool value) {
    showHiddenProducts = value;
    notifyListeners();
  }

  /// Выбор типа товара. Сбросить в null нельзя: тип обязателен для выгрузки.
  void setCodeType(CodeType type) {
    if (type == codeType) return;
    codeType = type;
    notifyListeners();
  }

  void clearOutcome() {
    outcome = null;
    notifyListeners();
  }

  void clearFile() {
    fileName = null;
    parsed = null;
    nameMismatchWarning = null;
    productAutoSelected = false;
    codeType = null;
    cycleActive = false;
    cycleIndex = 0;
    notifyListeners();
  }

  // ------------------------------ цикл по позициям ------------------------------

  /// Запускает цикл: первая позиция файла подставляется в справочник,
  /// дальше человек подтверждает её кнопкой «Продолжить».
  void startCycle() {
    if (!cycleMode || cycleActive) return;
    cycleActive = true;
    cycleIndex = 0;
    outcome = null;
    _preparePosition();
    notifyListeners();
  }

  /// Завершает цикл и очищает файл.
  void finishCycle() {
    cycleActive = false;
    cycleIndex = 0;
    clearFile();
  }

  /// Готовит текущую позицию: товар подставляется по наименованию, если
  /// в справочнике нашлось однозначное совпадение, иначе человек выбирает сам.
  void _preparePosition() {
    selectedProduct = null;
    productAutoSelected = false;
    nameMismatchWarning = null;
    final pos = currentPosition;
    if (pos != null) _autoSelectByName(pos.name);
  }

  /// Переход к следующей позиции цикла после удачной выгрузки.
  void _advanceCycle() {
    cycleIndex++;
    if (cycleFinished) {
      selectedProduct = null;
      productAutoSelected = false;
      nameMismatchWarning = null;
      return;
    }
    _preparePosition();
  }

  /// Читает файл с кодами. Возвращает текст ошибки или null.
  Future<String?> loadFile(String path, String name) async {
    isReadingFile = true;
    outcome = null;
    notifyListeners();
    try {
      final result = await ExcelService.readCodes(path);
      fileName = name;
      parsed = result;
      cycleActive = false;
      cycleIndex = 0;
      // Тип выбирается осознанно для каждого файла — прошлый выбор не наследуем.
      codeType = null;

      // Подсказка из файла (F2) — чтобы человек не выбрал не тот товар.
      _autoSelectByName(result.productNameFromFile);

      return null;
    } catch (e) {
      fileName = null;
      parsed = null;
      nameMismatchWarning = null;
      return 'Не удалось прочитать файл: ${e is FormatException ? e.message : e}';
    } finally {
      isReadingFile = false;
      notifyListeners();
    }
  }

  /// Ищет товар по названию из файла и подставляет его, если нашёл
  /// однозначное совпадение. Иначе оставляет выбор человеку и предупреждает.
  void _autoSelectByName(String? nameFromFile) {
    nameMismatchWarning = null;
    productAutoSelected = false;

    if (nameFromFile == null || nameFromFile.trim().isEmpty) return;

    final key = normalizeProductName(nameFromFile);
    if (key.isEmpty) return;

    final matches = products
        .where((p) => normalizeProductName(p.name) == key)
        .toList();

    if (matches.length == 1) {
      selectedProduct = matches.single;
      productAutoSelected = true;
      return;
    }

    // Совпадения нет — не подставляем, но запоминаем, с чем сверять.
    if (matches.isEmpty) {
      final partial = products
          .where((p) => normalizeProductName(p.name).contains(key))
          .toList();
      if (partial.length == 1) {
        selectedProduct = partial.single;
        productAutoSelected = true;
        return;
      }
    }
  }

  /// Проверяет, совпадает ли выбранный товар с названием из файла.
  /// Возвращает текст предупреждения или null, если всё в порядке.
  String? get checkSelectedProductAgainstFile {
    final fromFile =
        currentPosition?.name ?? parsed?.productNameFromFile;
    final chosen = selectedProduct;

    if (fromFile == null || fromFile.isEmpty) return null;
    if (chosen == null) return null;

    final fileKey = normalizeProductName(fromFile);
    final chosenKey = normalizeProductName(chosen.name);

    if (fileKey == chosenKey) return null;
    if (chosenKey.contains(fileKey) || fileKey.contains(chosenKey)) return null;

    nameMismatchWarning =
        'В файле товар «$fromFile», а выбран «${chosen.label}»';
    return nameMismatchWarning;
  }

  // ------------------------------ дубликаты ------------------------------

  /// Проверка по истории: коды файла, уже загруженные на ЭТОТ терминал
  /// и не удалённые.
  Future<DuplicateCheck> checkDuplicates() async {
    final t = terminal;
    if (t == null || codes.isEmpty) return const DuplicateCheck({}, []);

    final hits = await _db.findLoadedDuplicates(t.key, codes);
    if (hits.isEmpty) return const DuplicateCheck({}, []);

    final perRecord = <int, Set<String>>{};
    for (final h in hits) {
      perRecord.putIfAbsent(h.recordId, () => {}).add(h.raw);
    }
    final records = await _db.getRecordsByIds(perRecord.keys);
    final groups = [
      for (final r in records) DuplicateGroup(r, perRecord[r.id]!.length),
    ];
    return DuplicateCheck(hits.map((h) => h.raw).toSet(), groups);
  }

  // ------------------------------ выгрузка ------------------------------

  /// Отправляет коды на терминал пачками. [exclude] — коды-дубликаты,
  /// которые нужно пропустить.
  Future<UploadOutcome> upload({Set<String> exclude = const {}}) async {
    final t = terminal;
    final product = selectedProduct;
    final token = _settings.token;
    final type = codeType;

    if (t == null) return _finish(false, 'Некорректный адрес терминала');
    if (product == null) return _finish(false, 'Не выбран товар');
    if (type == null) {
      return _finish(false,
          'Не выбран тип товара: укажите «Весовой товар» или «Товар с фиксированным весом»');
    }
    if (token.isEmpty) {
      return _finish(false, 'Не задан токен авторизации (вкладка «Настройки»)');
    }

    final toSend = codes.where((c) => !exclude.contains(c)).toList();
    if (toSend.isEmpty) return _finish(false, 'Нет новых кодов для выгрузки');

    isUploading = true;
    outcome = null;
    notifyListeners();

    final api = TerminalApi(token);
    final batches = CodeProcessor.chunk(toSend, _settings.batchSize);
    final rawByBase64 = {for (final c in toSend) CodeProcessor.toBase64(c): c};

    final accepted = <MarkingCode>[];
    int? lastStatus;
    String? error;
    var sent = 0;

    for (var i = 0; i < batches.length; i++) {
      progressText = batches.length > 1
          ? 'Пачка ${i + 1} из ${batches.length}…'
          : 'Отправка ${toSend.length} кодов…';
      notifyListeners();

      final batch = batches[i];
      final b64 = batch.map(CodeProcessor.toBase64).toList();
      final res = await api.uploadCodes(
          terminal: t,
          base64Codes: b64,
          productId: product.id,
          codeType: type);
      lastStatus = res.statusCode;

      if (!res.ok) {
        error = res.statusCode == null
            ? res.error
            : 'Ошибка ${res.statusCode}: ${res.error}';
        break;
      }
      sent += batch.length;
      accepted.addAll(_acceptedFromResponse(res.data, b64, rawByBase64, t.key));
    }

    // Сохраняем в историю всё, что терминал принял (даже при частичном сбое).
    int? recordId;
    String? storeId;
    if (accepted.isNotEmpty) {
      final now = DateTime.now();
      storeId = SharedStore.generateStoreId(now);
      final record = UploadRecord(
        storeId: storeId,
        terminalUrl: t.baseUrl,
        terminalKey: t.key,
        productId: product.id,
        productName: product.name,
        fileName: fileName ?? 'без имени',
        codesCount: accepted.length,
        httpStatus: lastStatus ?? 201,
        status: RecordStatus.loaded,
        uploadedAt: now,
        author: Platform.localHostname,
        pendingRecord: true,
        codeType: type.apiValue,
      );
      recordId = await _db.saveUpload(record, accepted);

      // Пытаемся сразу записать на файловый сервер.
      final storePath = _settings.storePath;
      if (storePath.isNotEmpty) {
        try {
          final store = SharedStore(storePath);
          await store.writeRecord(record, accepted);
          await _db.markRecordSynced(storeId);
        } catch (_) {
          // Шара недоступна — запись в очереди, дойдёт при следующей синхронизации.
        }
      }
    }

    isUploading = false;
    progressText = null;

    if (error != null) {
      final saved = recordId == null
          ? ''
          : '\n\nДо ошибки принято ${accepted.length} кодов — сохранены в историю (запись №$recordId).';
      return _finish(false, '$error$saved', lastStatus);
    }

    final skipped = exclude.isEmpty ? '' : ', пропущено дублей: ${codes.length - toSend.length}';
    final partial = accepted.length < sent
        ? '\nВнимание: терминал вернул ${accepted.length} из $sent отправленных кодов.'
        : '';
    return _finish(
      true,
      'Загружено ${accepted.length} кодов (HTTP $lastStatus$skipped). Запись №$recordId.$partial',
      lastStatus,
    );
  }

  /// Коды, которые терминал вернул в ответе 201. Если ответ не похож на
  /// массив кодов — считаем принятыми все отправленные.
  List<MarkingCode> _acceptedFromResponse(dynamic data, List<String> sentB64,
      Map<String, String> rawByBase64, String terminalKey) {
    final details = <String, Map>{};
    if (data is List) {
      for (final item in data) {
        if (item is Map && item['code'] is String) {
          details[item['code'] as String] = item;
        }
      }
    }
    final acceptedB64 = details.isEmpty
        ? sentB64
        : sentB64.where(details.containsKey).toList();

    return [
      for (final b64 in acceptedB64)
        MarkingCode(
          recordId: 0, // проставится при сохранении
          raw: rawByBase64[b64] ?? CodeProcessor.fromBase64(b64),
          base64: b64,
          terminalKey: terminalKey,
          type: details[b64]?['type']?.toString(),
          status: details[b64]?['status']?.toString(),
          createdAt: details[b64]?['createdAt']?.toString(),
        ),
    ];
  }

  UploadOutcome _finish(bool success, String message, [int? status]) {
    isUploading = false;
    progressText = null;
    outcome = UploadOutcome(success, message, status);
    if (success) {
      if (cycleActive) {
        // В цикле файл остаётся: переходим к следующей позиции.
        _advanceCycle();
      } else {
        // После успешной выгрузки файл сбрасываем, чтобы не отправить повторно.
        fileName = null;
        parsed = null;
        codeType = null;
      }
    }
    notifyListeners();
    return outcome!;
  }
}
