import '../models/product.dart';
import '../models/terminal.dart';
import 'poller.dart';
import 'settings_service.dart';
import 'terminal_api.dart';
import '../models/labeling_record.dart';
import '../models/stock_period.dart';
import '../utils/terminal_address.dart';

/// Опрос всех терминалов по всем товарам.
///
/// В API нет массового запроса остатков, поэтому каждый остаток — отдельный
/// запрос GET /v1/honest-sign/codes/{productId}/count. При 4 терминалах и
/// 165 товарах это 660 запросов; замеры в тестах показывают ~1.6 с.
class MonitorService {
  final SettingsService _settings;

  MonitorService(this._settings);

  /// Опрашивает терминалы. Терминалы идут параллельно, внутри каждого —
  /// пул запросов [concurrency].
  Future<List<TerminalResult>> poll({
    required List<Terminal> terminals,
    required List<Product> products,
    void Function(String terminalName, int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final token = _settings.token;
    final concurrency = _settings.concurrency;

    final enabled = terminals.where((t) => t.isEnabled).toList();

    // Каждый терминал получает свой Dio: отдельный пул соединений и
    // keep-alive. Один общий Dio на всех ограничивал бы соединения
    // суммарно, а терминалы — разные хосты.
    return Future.wait([
      for (final terminal in enabled)
        _pollOne(
          terminal: terminal,
          products: products,
          token: token,
          concurrency: concurrency,
          onProgress: onProgress,
          isCancelled: isCancelled,
        ),
    ]);
  }

  Future<TerminalResult> _pollOne({
    required Terminal terminal,
    required List<Product> products,
    required String token,
    required int concurrency,
    void Function(String terminalName, int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final watch = Stopwatch()..start();
    final address = TerminalAddress.tryParse(terminal.url);

    if (address == null) {
      watch.stop();
      return TerminalResult(
        terminal: terminal,
        cells: const {},
        requests: 0,
        elapsed: watch.elapsed,
        fatalError: 'Некорректный адрес: ${terminal.url}',
      );
    }

    if (token.isEmpty) {
      watch.stop();
      return TerminalResult(
        terminal: terminal,
        cells: const {},
        requests: 0,
        elapsed: watch.elapsed,
        fatalError: 'Не задан токен (вкладка «Настройки»)',
      );
    }

    final dio = TerminalApi.createDio(token, maxConnectionsPerHost: concurrency);
    final api = TerminalApi.withDio(dio);
    final poller = Poller(concurrency: concurrency, maxAttempts: 3);

    final outcomes = await poller.map(
      products,
      (product) => api.countFreeCodes(
        terminal: address,
        productId: product.id,
      ),
      isSuccess: (r) => r.ok,
      errorOf: (r) => r.error ?? 'ошибка',
      onProgress: (done, total) => onProgress?.call(terminal.name, done, total),
      isCancelled: isCancelled,
    );

    dio.close(force: true);
    watch.stop();

    final cells = <int, CellValue>{};
    for (var i = 0; i < products.length; i++) {
      final outcome = outcomes[i];
      if (!outcome.ok) {
        cells[products[i].id] = CellValue.failure(outcome.error);
        continue;
      }
      final count = _extractCount(outcome.value!.data);
      cells[products[i].id] = count != null
          ? CellValue.count(count)
          : const CellValue.failure('Терминал вернул неожиданный ответ');
    }

    // Если не ответил ни один товар — считаем терминал недоступным целиком:
    // так пользователю понятнее, чем 165 одинаковых ошибок.
    final allFailed = cells.isNotEmpty && cells.values.every((c) => !c.ok);
    final firstError = allFailed ? cells.values.first.error : null;

    return TerminalResult(
      terminal: terminal,
      cells: cells,
      requests: products.length,
      elapsed: watch.elapsed,
      fatalError: allFailed ? firstError : null,
    );
  }


  /// Загружает историю нанесения по одному товару и терминалу.
  ///
  /// В API нет фильтра по товару: приходит вся история терминала, а нужный
  /// товар отбирается на клиенте (так же, как в приложении выгрузки).
  Future<LabelingFetchResult> fetchLabeling({
    required Terminal terminal,
    required Product product,
    required StockPeriod period,
    void Function(int loaded)? onProgress,
  }) async {
    final address = TerminalAddress.tryParse(terminal.url);
    if (address == null) {
      return const LabelingFetchResult.failure('Некорректный адрес терминала');
    }

    final token = _settings.token;
    if (token.isEmpty) {
      return const LabelingFetchResult.failure(
          'Не задан токен (вкладка «Настройки»)');
    }

    final api = TerminalApi.withDio(TerminalApi.createDio(token));

    final history = await api.getAllLabelingHistory(
      terminal: address,
      exportStatus: const ['Ready', 'Cancelled', 'Locked'],
      createdAtAfter: period.since,
      onProgress: onProgress,
    );

    if (!history.ok) {
      return LabelingFetchResult.failure(
        history.statusCode == null
            ? 'Не удалось загрузить историю: ${history.error}'
            : 'История — ошибка ${history.statusCode}: ${history.error}',
      );
    }

    final data = history.data;
    if (data is! List) {
      return const LabelingFetchResult.failure(
          'Терминал вернул неожиданный ответ');
    }

    final records = <LabelingRecord>[];
    for (final item in data) {
      if (item is! Map<String, dynamic>) continue;
      final record = LabelingRecord.fromJson(item);
      if (record == null) continue;
      if (record.productId == product.id) records.add(record);
    }

    return LabelingFetchResult.ok(records);
  }

  /// Остаток свободных кодов по одному товару.
  Future<int?> fetchFreeCount({
    required Terminal terminal,
    required Product product,
  }) async {
    final address = TerminalAddress.tryParse(terminal.url);
    final token = _settings.token;
    if (address == null || token.isEmpty) return null;

    final api = TerminalApi.withDio(TerminalApi.createDio(token));
    final result = await api.countFreeCodes(
      terminal: address,
      productId: product.id,
    );
    if (!result.ok) return null;
    return _extractCount(result.data);
  }

  /// Ответ /count: {"count": 42} либо число.
  int? _extractCount(dynamic data) {
    if (data is Map) {
      final value = data['count'];
      if (value is int) return value;
      if (value is num) return value.toInt();
      if (value is String) return int.tryParse(value);
    }
    if (data is int) return data;
    if (data is num) return data.toInt();
    if (data is String) return int.tryParse(data);
    return null;
  }
}

/// Результат загрузки истории нанесения.
class LabelingFetchResult {
  final List<LabelingRecord>? records;
  final String? error;

  const LabelingFetchResult.ok(List<LabelingRecord> this.records) : error = null;
  const LabelingFetchResult.failure(String this.error) : records = null;

  bool get ok => records != null;
}
