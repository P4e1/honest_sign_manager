import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

import '../models/code_type.dart';
import '../utils/app_log.dart';
import '../utils/terminal_address.dart';

/// Результат запроса к терминалу.
class ApiResult {
  final bool ok;

  /// HTTP-код; null — ответа не было (нет связи, таймаут).
  final int? statusCode;
  final dynamic data;
  final String? error;

  /// Ответ есть, но данные неполные: истёк отведённый срок, терминал отдаёт
  /// одну и ту же страницу или вернул больше записей, чем просили.
  /// Для истории печати это значит «список не исчерпывающий».
  final bool truncated;

  /// Машинная метка отказа: `timeout`, `refused`, `http429`…
  ///
  /// Нужна, чтобы сводка по тысячам запросов складывалась по видам, а не по
  /// текстам: у одного и того же отказа текст может отличаться словом.
  final String? errorKind;

  const ApiResult({
    required this.ok,
    this.statusCode,
    this.data,
    this.error,
    this.truncated = false,
    this.errorKind,
  });
}

/// HTTP-клиент терминала.
class TerminalApi {
  static const uploadPath = '/v1/honest-sign/codes/bulk';
  static const deletePath = '/v1/honest-sign/codes/delete/bulk';

  final Dio _dio;

  TerminalApi(String token) : _dio = _withLogging(createDio(token));

  /// Клиент поверх готового Dio.
  ///
  /// Нужен для мониторинга: 165 запросов к одному терминалу должны идти
  /// через общий пул соединений. Отдельный Dio на каждый запрос теряет
  /// keep-alive и открывает новое TCP-соединение — на замерах это в
  /// несколько раз медленнее.
  TerminalApi.withDio(Dio dio) : _dio = _withLogging(dio);

  /// [maxConnectionsPerHost] ограничивает число одновременных соединений
  /// с одним терминалом. Ставить больше, чем терминал умеет обрабатывать,
  /// смысла нет: запросы встанут в очередь на его стороне.
  static Dio createDio(String token, {int maxConnectionsPerHost = 8}) {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 10),
        sendTimeout: const Duration(seconds: 60),
        receiveTimeout: const Duration(seconds: 120),
        contentType: Headers.jsonContentType,
        responseType: ResponseType.json,
        headers: {'Authorization': 'Bearer ${token.trim()}'},
        // Любой HTTP-код обрабатываем сами, без исключений.
        validateStatus: (_) => true,
      ),
    );

    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient();
        client.maxConnectionsPerHost = maxConnectionsPerHost;
        client.idleTimeout = const Duration(seconds: 15);
        return client;
      },
    );

    return dio;
  }

  /// Пишем в консоль весь обмен с терминалом. Без этого при разборе видно
  /// только итоговое сообщение, а причина (что именно ответило устройство) теряется.
  static Dio _withLogging(Dio dio) {
    dio.interceptors.add(InterceptorsWrapper(
      onRequest: (options, handler) {
        options.extra[_logStartedKey] = DateTime.now();
        logLine(LogTag.http, '→ ${options.method} ${options.uri}');
        handler.next(options);
      },
      onResponse: (response, handler) {
        final options = response.requestOptions;
        logLine(
          LogTag.http,
          '← ${response.statusCode} ${options.method} ${options.uri} '
          '(${_elapsedMs(options)} мс) ${logPreview(response.data)}',
        );
        handler.next(response);
      },
      onError: (error, handler) {
        final options = error.requestOptions;
        logLine(
          LogTag.http,
          '✗ ${options.method} ${options.uri} '
          '(${_elapsedMs(options)} мс) ${error.type.name}: ${error.message}',
        );
        handler.next(error);
      },
    ));
    return dio;
  }

  static const _logStartedKey = 'log_started';

  static String _elapsedMs(RequestOptions options) {
    final startedAt = options.extra[_logStartedKey];
    if (startedAt is! DateTime) return '?';
    return DateTime.now().difference(startedAt).inMilliseconds.toString();
  }

  /// POST /v1/honest-sign/codes/bulk → 201/200 при успехе.
  ///
  /// [codeType] обязателен и уходит в каждом элементе `bulk` в поле `type`:
  /// `{"bulk": [{"code": "…", "productId": 13, "type": "FIXED"}]}`.
  Future<ApiResult> uploadCodes({
    required TerminalAddress terminal,
    required List<String> base64Codes,
    required int productId,
    required CodeType codeType,
  }) {
    final body = {
      'bulk': [
        for (final code in base64Codes)
          {
            'code': code,
            'productId': productId,
            'type': codeType.apiValue,
          },
      ],
    };
    return _send(() => _dio.post(terminal.endpoint(uploadPath), data: body));
  }

  /// DELETE /v1/honest-sign/codes/delete/bulk → 200 при успехе.
  Future<ApiResult> deleteCodes({
    required TerminalAddress terminal,
    required List<String> base64Codes,
  }) {
    final body = {'codes': base64Codes};
    return _send(() => _dio.delete(terminal.endpoint(deletePath), data: body));
  }

  /// GET /v1/honest-sign/codes/{productId}/count
  /// Количество свободных (NEW) кодов по товару.
  Future<ApiResult> countFreeCodes({
    required TerminalAddress terminal,
    required int productId,
    Duration? receiveTimeout,
  }) {
    return _send(
      () => _dio.get(
        terminal.endpoint('/v1/honest-sign/codes/$productId/count'),
        // Счётчик — дешёвый запрос. Если терминал не ответил за несколько
        // секунд, он не ответит и за две минуты общего срока, а окно в это
        // время стоит.
        options: receiveTimeout == null
            ? null
            : Options(receiveTimeout: receiveTimeout),
      ),
    );
  }

  /// GET /v1/honest-sign/labeling-history — одна страница.
  ///
  /// В API нет фильтра по товару: только статус экспорта и дата создания.
  /// Поэтому фильтрация по productId делается на клиенте.
  Future<ApiResult> getLabelingHistory({
    required TerminalAddress terminal,
    required List<String> exportStatus,
    int skip = 0,
    int take = 1000,
    DateTime? createdAtAfter,
    Duration? receiveTimeout,
    CancelToken? cancelToken,
  }) {
    final query = <String, dynamic>{
      'skip': skip,
      'take': take,
      'exportStatus': exportStatus,
      if (createdAtAfter != null)
        'createdAtAfter': createdAtAfter.toUtc().toIso8601String(),
    };
    return _send(
      () => _dio.get(
        terminal.endpoint('/v1/honest-sign/labeling-history'),
        queryParameters: query,
        // История — единственный запрос, который может висеть: с общим
        // receiveTimeout 120 с приложение выглядит зависшим. Страница истории
        // должна отвечать быстро.
        options: receiveTimeout == null
            ? null
            : Options(receiveTimeout: receiveTimeout),
        cancelToken: cancelToken,
      ),
    );
  }

  /// Забирает все страницы истории: до неполной страницы, [maxPages] или
  /// [deadline].
  ///
  /// [deadline] — срок на всю историю. Раньше его не было, и запрос «за всё
  /// время» мог тянуться неограниченно: каждая страница ждала до 120 с
  /// (общий receiveTimeout), а цикл — до [maxPages] страниц. Для вызывающей
  /// стороны это выглядело как зависание. Теперь по истечении срока
  /// возвращается то, что успели, с `truncated: true`.
  Future<ApiResult> getAllLabelingHistory({
    required TerminalAddress terminal,
    required List<String> exportStatus,
    DateTime? createdAtAfter,
    int pageSize = 1000,
    int maxPages = 50,
    Duration deadline = const Duration(seconds: 45),
    Duration pageTimeout = const Duration(seconds: 20),
    int maxRecords = 200000,
    int concurrency = 1,
    bool collect = true,
    void Function(int loaded)? onProgress,
    void Function(int pageNumber, int count, Duration took)? onPage,
    void Function(List<dynamic> page)? onPageData,
    void Function(String text)? onStatus,
  }) async {
    final width = concurrency < 1 ? 1 : concurrency;
    final limit = maxPages < 1 ? 1 : maxPages;
    final pages = <int, List<dynamic>>{};
    final seenSignatures = <String>{};
    final tokens = <int, CancelToken>{};
    final started = Stopwatch()..start();

    var loaded = 0;
    var truncated = false;
    var complete = false;
    var next = 0;
    var stopAt = limit;
    var finished = false;
    ApiResult? failure;
    var failedPage = 0;

    Duration left() {
      final value = deadline - started.elapsed;
      return value.isNegative ? Duration.zero : value;
    }

    // Одна страница. Свой срок ставится здесь, а не только в Dio: receiveTimeout
    // отсчитывается от заголовков ответа, и терминал, который принял соединение
    // и молчит, иначе держал бы страницу бесконечно.
    Future<({int page, ApiResult res, Duration took})> fetch(int page) async {
      final cap = left();
      final wait = cap < pageTimeout ? cap : pageTimeout;
      if (wait <= Duration.zero) {
        return (
          page: page,
          res: ApiResult(
            ok: false,
            statusCode: null,
            data: null,
            error: 'страница ${page + 1}: срок вышел',
          ),
          took: Duration.zero,
        );
      }

      final watch = Stopwatch()..start();
      // Токен нужен, чтобы по истечении срока не просто перестать ждать, а
      // оборвать запрос: иначе терминал продолжает отдавать историю в сокет, и
      // приложение молча тянет мегабайты, пока показывало бы «0 страниц».
      final token = CancelToken();
      tokens[page] = token;
      try {
        final res = await getLabelingHistory(
          terminal: terminal,
          exportStatus: exportStatus,
          skip: page * pageSize,
          take: pageSize,
          createdAtAfter: createdAtAfter,
          receiveTimeout: wait,
          cancelToken: token,
        ).timeout(wait + _pageGrace);
        tokens.remove(page);
        watch.stop();
        return (page: page, res: res, took: watch.elapsed);
      } on TimeoutException {
        watch.stop();
        if (!token.isCancelled) token.cancel('история: страница ${page + 1}');
        return (
          page: page,
          res: ApiResult(
            ok: false,
            statusCode: null,
            data: null,
            error: 'страница ${page + 1}: нет ответа за ${wait.inSeconds} с',
          ),
          took: watch.elapsed,
        );
      }
    }

    // Страницу разбираем сразу, как только она ответила. Раньше итог волны
    // собирался целиком, и одна молчащая страница скрывала прогресс остальных:
    // на экране было «страниц 0, записей 0», хотя терминал отвечал.
    void absorb(({int page, ApiResult res, Duration took}) result) {
      final page = result.page;
      final res = result.res;

      if (!res.ok) {
        if (failure == null || page < failedPage) {
          failure = res;
          failedPage = page;
        }
        onStatus?.call('История печати: страница ${page + 1} не получена — '
            '${res.error}');
        return;
      }

      final data = res.data;
      if (data is! List) {
        if (failure == null) {
          failure = ApiResult(
            ok: false,
            statusCode: res.statusCode,
            data: null,
            error: 'терминал вернул неожиданный ответ на страницу '
                '${page + 1} истории печати',
          );
          failedPage = page;
        }
        return;
      }

      if (data.isEmpty) {
        stopAt = math.min(stopAt, page);
        complete = true;
        onStatus?.call('История печати: страница ${page + 1} пуста — конец, '
            '$loaded записей');
        return;
      }

      // Терминал игнорирует skip и отдаёт ту же страницу заново — иначе цикл
      // выкачивает одну и ту же тысячу до maxPages.
      final signature = _pageSignature(data);
      if (signature != null && !seenSignatures.add(signature)) {
        truncated = true;
        stopAt = math.min(stopAt, page);
        onStatus?.call('История печати: страница ${page + 1} повторяет '
            'предыдущую — терминал не поддерживает постраничную выдачу');
        return;
      }

      if (collect) pages[page] = data;
      onPageData?.call(data);
      loaded += data.length;
      onPage?.call(page + 1, data.length, result.took);
      onProgress?.call(loaded);

      // Терминал вернул больше, чем просили: постраничной выдачи нет, но
      // пришло всё. Листать дальше нельзя — каждая следующая страница вернула
      // бы тот же хвост заново, и объём вырос бы в разы.
      if (data.length > pageSize) {
        stopAt = math.min(stopAt, page + 1);
        complete = page == 0;
        return;
      }
      if (data.length == pageSize) return;

      // Неполная страница — последняя.
      stopAt = math.min(stopAt, page + 1);
      complete = true;
    }

    try {
      while (next < stopAt && next < limit) {
        if (left() <= Duration.zero) {
          truncated = true;
          break;
        }

        // Первую страницу просим одну: за ней самый дорогой OFFSET-запрос на
        // терминале, и четыре таких запроса параллельно только мешают друг
        // другу. Заодно первый ответ приходит максимально рано — сразу видно,
        // читается история или терминал молчит.
        final waveWidth = next == 0 ? 1 : width;
        final upto = math.min(math.min(stopAt, limit), next + waveWidth);
        final wave = <Future<void>>[
          for (var page = next; page < upto; page++)
            fetch(page).then((result) {
              if (!finished) absorb(result);
            }),
        ];
        next = upto;

        // Волна ограничена сроком ещё раз: даже если отдельная страница
        // почему-то не уложилась в свой таймаут, ждать её бесконечно нельзя.
        final answered = await Future.wait(wave)
            .then((_) => true)
            .timeout(left() + _waveGrace, onTimeout: () => false);
        if (!answered) {
          for (final token in tokens.values) {
            if (!token.isCancelled) token.cancel('история: срок вышел');
          }
          truncated = true;
          break;
        }

        final lost = failure;
        if (lost != null) {
          final detail = lost.statusCode == null
              ? lost.error
              : 'HTTP ${lost.statusCode}: ${lost.error}';
          // Номер страницы в тексте обязателен: по нему видно, насколько
          // глубоко терминал согласился листать историю.
          final where = 'страница ${failedPage + 1} не получена';
          return ApiResult(
            ok: false,
            statusCode: lost.statusCode,
            data: _inPageOrder(pages),
            error: loaded == 0 ? '$where: $detail' : '$where: $detail '
                '(загружено $loaded записей)',
            truncated: true,
          );
        }

        if (loaded >= maxRecords) {
          truncated = true;
          break;
        }
      }
    } finally {
      finished = true;
      for (final token in tokens.values) {
        if (!token.isCancelled) token.cancel('история: обход остановлен');
      }
    }

    if (!complete) truncated = true;
    if (loaded >= maxRecords) truncated = true;

    return ApiResult(
      ok: true,
      statusCode: 200,
      data: _inPageOrder(pages),
      truncated: truncated,
    );
  }

  /// Запас к сроку страницы: собственный таймаут срабатывает первым и даёт
  /// осмысленную ошибку, а не обрыв всего обхода.
  static const _pageGrace = Duration(seconds: 2);

  /// Запас к сроку волны — на случай, если таймаут страницы почему-то не сработал.
  static const _waveGrace = Duration(seconds: 3);

  /// Записи страниц в исходном порядке: терминал отдаёт историю от новых к
  /// старым, поэтому порядок страниц — часть результата.
  static List<dynamic> _inPageOrder(Map<int, List<dynamic>> pages) {
    final keys = pages.keys.toList()..sort();
    return [
      for (final key in keys) ...pages[key]!,
    ];
  }

  /// Отпечаток страницы: отличает новую страницу от повторной, когда терминал
  /// не поддерживает skip.
  static String? _pageSignature(List<dynamic> page) {
    if (page.isEmpty) return null;
    final first = _pageId(page.first);
    final last = _pageId(page.last);
    if (first == null || last == null) return null;
    return '${page.length}:$first:$last';
  }

  static String? _pageId(dynamic item) {
    if (item is! Map) return null;
    final id = item['id'];
    if (id != null) return id.toString();
    final code = item['honestSignCode'];
    if (code != null) return code.toString();
    return null;
  }

  /// Проверка связи: любой HTTP-ответ, даже 404, означает, что терминал в сети.
  /// Ошибка возвращается только при отсутствии ответа (таймаут, отказ, нет маршрута).
  static Future<ApiResult> ping(TerminalAddress terminal) async {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 5),
        receiveTimeout: const Duration(seconds: 5),
        validateStatus: (_) => true,
      ),
    );
    try {
      final response = await dio.get(terminal.baseUrl);
      return ApiResult(
          ok: true, statusCode: response.statusCode, data: response.data);
    } on DioException catch (e) {
      return ApiResult(ok: false, error: _describeDioError(e));
    } finally {
      dio.close();
    }
  }

  Future<ApiResult> _send(Future<Response<dynamic>> Function() request) async {
    try {
      final response = await request();
      final code = response.statusCode ?? 0;
      if (code == 200 || code == 201) {
        return ApiResult(ok: true, statusCode: code, data: response.data);
      }
      return ApiResult(
        ok: false,
        statusCode: code,
        data: response.data,
        error: _describeError(code, response.data),
        errorKind: 'http$code',
      );
    } on DioException catch (e) {
      return ApiResult(
        ok: false,
        error: _describeDioError(e),
        errorKind: _dioErrorKind(e),
      );
    } catch (e) {
      return ApiResult(
        ok: false,
        error: 'Непредвиденная ошибка: $e',
        errorKind: 'unknown',
      );
    }
  }

  /// Разбор ошибки NestJS:
  /// { statusCode, timestamp, path, error: { name, message, stack } }
  static String _describeError(int code, dynamic data) {
    String? message;
    String? name;

    if (data is Map) {
      final error = data['error'];
      if (error is Map) {
        message = _stringify(error['message']);
        name = error['name']?.toString();
      } else if (error is String && data['message'] == null) {
        message = error;
      }
      message ??= _stringify(data['message']);
    } else if (data is String && data.trim().isNotEmpty) {
      message = data.trim();
    }

    final hint = switch (code) {
      401 => 'Неверный или просроченный токен авторизации',
      403 => 'Доступ запрещён',
      404 => 'Метод не найден — проверьте адрес (нужен ли /api)',
      _ => null,
    };

    final parts = <String>[
      if (hint != null) hint,
      if (message != null && message.isNotEmpty)
        name != null ? '$name: $message' : message,
    ];
    return parts.isEmpty ? 'Ошибка HTTP $code' : parts.join('\n');
  }

  /// Разбор ответа `GET /v1/honest-sign/codes/{productId}/count`.
  ///
  /// Терминал отвечает либо числом, либо объектом с полем-счётчиком; точный
  /// формат зависит от прошивки, поэтому принимаем несколько вариантов.
  /// null — ответ не распознан (тогда сверка по товару просто не делается).
  static int? parseCount(ApiResult res) {
    if (!res.ok) return null;
    final value = _unwrap(res.data);
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
    if (value is Map) {
      for (final key in const ['count', 'free', 'freeCount', 'value', 'total', 'quantity']) {
        final v = value[key];
        if (v is num) return v.toInt();
        if (v is String) {
          final parsed = int.tryParse(v.trim());
          if (parsed != null) return parsed;
        }
      }
    }
    return null;
  }

  /// Достаёт полезную нагрузку из ответа: `{"data": ...}` или сам объект.
  static dynamic _unwrap(dynamic data) {
    if (data is Map) {
      final inner = data['data'] ?? data['result'];
      if (inner != null) return inner;
    }
    return data;
  }

  static String? _stringify(dynamic value) {
    if (value == null) return null;
    if (value is List) return value.join('; ');
    return value.toString();
  }

  /// Короткая метка вида отказа — для сводок вида «таймаут — 12, HTTP 429 — 2988».
  static String _dioErrorKind(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
        return 'connect-timeout';
      case DioExceptionType.sendTimeout:
        return 'send-timeout';
      case DioExceptionType.receiveTimeout:
        return 'timeout';
      case DioExceptionType.connectionError:
        return 'refused';
      case DioExceptionType.badCertificate:
        return 'tls';
      case DioExceptionType.cancel:
        return 'cancelled';
      default:
        return 'network';
    }
  }

  static String _describeDioError(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
        return 'Терминал не отвечает (таймаут подключения). Проверьте IP и порт.';
      case DioExceptionType.sendTimeout:
        return 'Таймаут отправки данных.';
      case DioExceptionType.receiveTimeout:
        return 'Терминал слишком долго обрабатывает запрос (таймаут ответа).';
      case DioExceptionType.connectionError:
        return 'Не удалось подключиться к терминалу. Проверьте IP, порт и сеть.';
      case DioExceptionType.badCertificate:
        return 'Ошибка сертификата HTTPS.';
      case DioExceptionType.cancel:
        return 'Запрос отменён.';
      default:
        return 'Ошибка сети: ${e.message ?? e.error}';
    }
  }
}
