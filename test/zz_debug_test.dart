// Пакеты platform_interface — транзитивные зависимости path_provider; нужны
// только чтобы подменить каталог данных в тесте.
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/code_type.dart';
import 'package:honest_sign_manager/models/marking_code.dart';
import 'package:honest_sign_manager/models/upload_record.dart';
import 'package:honest_sign_manager/models/vault.dart';
import 'package:honest_sign_manager/services/code_processor.dart';
import 'package:honest_sign_manager/services/database_service.dart';
import 'package:honest_sign_manager/services/settings_service.dart';
import 'package:honest_sign_manager/services/terminal_api.dart';
import 'package:honest_sign_manager/services/vault_service.dart';
import 'package:honest_sign_manager/utils/terminal_address.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

const _productId = 77;
const _gs = '\x1D';

String _code(int i) =>
    '0104697951542015215${i.toString().padLeft(5, '0')}${_gs}91EE12${_gs}92CHECK$i=';

String _b64(String raw) => base64Encode(utf8.encode(raw));

String _kiOf(String raw) => raw.split(_gs).first;

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  final String dir;
  _FakePathProvider(this.dir);

  @override
  Future<String?> getApplicationSupportPath() async => dir;
}

class _FakeSettings extends SettingsService {
  final int batch;
  _FakeSettings({this.batch = 1000});

  @override
  Future<void> init() async {}

  @override
  String get token => 'test-token';

  @override
  String get storePath => '';

  @override
  int get batchSize => batch;
}

/// Поддельный терминал.
///
/// Свободные коды лежат списком, а не множеством: так видно, если один и тот
/// же код оказался загружен дважды. Напечатанные коды хранятся отдельно и
/// отдаются через историю печати. Терминал, как и настоящий, принимает любой
/// загружаемый код — именно поэтому возврат напечатанных кодов их «оживляет».
class FakeTerminal {
  final HttpServer _server;

  final List<String> free = [];
  final List<String> printedRaw = [];

  /// Напечатанные коды, которые ещё лежат на терминале (по КИ).
  final Set<String> printedPresent = {};

  int deleteCalls = 0;
  int uploadCalls = 0;
  final deletedKi = <String>[];

  bool failHistory = false;

  /// Терминал принимает запрос истории и не отвечает вовсе — так выглядит
  /// зависший сервис: соединение есть, тела нет.
  bool hangHistory = false;

  /// Номер страницы истории (с нуля), начиная с которой терминал молчит.
  /// Так выглядит медленный OFFSET: первые страницы отвечают, глубокая — нет.
  int? hangFromPage;

  /// Номер POST-запроса загрузки, который вернёт 500 (с единицы).
  int? failUploadOnCall;

  /// Отдавать в истории только код идентификации, без хвоста.
  bool historyWithoutTail = false;

  /// Имитация старой печати: при запросе с createdAtAfter терминал не отдаёт
  /// ни одной записи (все коды напечатаны раньше любого «разумного» периода).
  bool historyOnlyWithoutDateFilter = false;

  /// Значение createdAtAfter из последнего запроса истории.
  String? lastHistoryCreatedAtAfter;

  /// Был ли хотя бы один запрос истории с createdAtAfter.
  bool anyHistoryWithCreatedAtAfter = false;

  /// Значения поля `type` из всех элементов bulk-загрузки.
  final uploadedTypes = <String?>[];

  /// Сколько последних записей истории печати терминал «потерял» — так выглядит
  /// история, которая появилась позже части печати.
  int omitHistoryCount = 0;

  /// Сколько раз запрашивали счётчик свободных кодов.
  int countCalls = 0;

  /// Сколько раз запрашивали карточку отдельного кода.
  int codeLookups = 0;

  /// Ответ на карточку кода: null — обычное поведение, иначе HTTP-код отказа.
  /// Так выглядит терминал, который перестал отвечать по карточкам (429, 500).
  int? failCardsStatus;

  /// Сообщение в теле отказа карточки.
  String failCardsMessage = 'terminal is busy';

  /// Сколько первых запросов карточки по каждому коду терминал отбивает
  /// ошибкой 503, прежде чем ответить: так выглядит случайный обрыв.
  int failCardAttemptsOnce = 0;
  final Map<String, int> _cardFailures = {};

  /// Счётчик свободных кодов не отвечает вовсе.
  bool failCounts = false;

  /// Коды, которые терминал «не смог» удалить: считает их своими и после
  /// запроса на удаление отвечает 200, но код продолжает лежать свободным.
  final Set<String> undeletableKi = {};

  FakeTerminal._(this._server) {
    _server.listen(_handle);
  }

  static Future<FakeTerminal> start() async =>
      FakeTerminal._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  String get url => 'http://127.0.0.1:${_server.port}/api';

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final body = await utf8.decoder.bind(request).join();

    Future<void> reply(int status, Object? json) async {
      request.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(json));
      await request.response.close();
    }

    if (request.method == 'GET' && path.endsWith('/labeling-history')) {
      lastHistoryCreatedAtAfter =
          request.uri.queryParameters['createdAtAfter'];
      if (lastHistoryCreatedAtAfter != null) {
        anyHistoryWithCreatedAtAfter = true;
      }
      if (failHistory) return reply(500, {'error': 'history down'});
      if (hangHistory) {
        // Ничего не отвечаем: клиент должен сам оборвать ожидание.
        await Completer<void>().future;
        return;
      }
      if (historyOnlyWithoutDateFilter && lastHistoryCreatedAtAfter != null) {
        return reply(200, []);
      }
      final skip = int.parse(request.uri.queryParameters['skip'] ?? '0');
      final take = int.parse(request.uri.queryParameters['take'] ?? '1000');
      final pageIndex = take <= 0 ? 0 : skip ~/ take;
      if (hangFromPage != null && pageIndex >= hangFromPage!) {
        await Completer<void>().future;
        return;
      }
      final events = omitHistoryCount <= 0
          ? printedRaw
          : printedRaw.sublist(
              printedRaw.length > omitHistoryCount
                  ? printedRaw.length - omitHistoryCount
                  : 0);
      final page = events.skip(skip).take(take).toList();
      return reply(200, [
        for (var i = 0; i < page.length; i++)
          {
            'id': 'h${skip + i}',
            'honestSignCode':
                _b64(historyWithoutTail ? _kiOf(page[i]) : page[i]),
            'honestSignCodeMeta': {'productId': _productId},
            'exportStatus': 'Ready',
          },
      ]);
    }

    // GET /codes/{productId}/count — сколько свободных кодов терминал считает.
    final countMatch = RegExp(r'/codes/(\d+)/count$').firstMatch(path);
    if (request.method == 'GET' && countMatch != null) {
      countCalls++;
      if (failCounts) {
        return reply(500, {
          'error': {'name': 'Error', 'message': 'count is unavailable'}
        });
      }
      final productId = int.parse(countMatch.group(1)!);
      return reply(200,
          {'count': productId == _productId ? free.length : 0});
    }

    // GET /codes/{code} — карточка кода: NEW / PRINTED или 404.
    final codeMatch =
        RegExp(r'/codes/(?!by-code/)(.+)$').firstMatch(Uri.decodeComponent(path));
    if (request.method == 'GET' && codeMatch != null) {
      codeLookups++;
      final ki = _kiOf(utf8.decode(base64Decode(_asB64(codeMatch.group(1)!))));
      if (failCardsStatus != null) {
        return reply(failCardsStatus!,
            {'error': {'name': 'Error', 'message': failCardsMessage}});
      }
      if (failCardAttemptsOnce > 0) {
        final attempts = _cardFailures[ki] ?? 0;
        if (attempts < failCardAttemptsOnce) {
          _cardFailures[ki] = attempts + 1;
          return reply(503, {'error': {'name': 'Error', 'message': 'busy'}});
        }
      }
      if (free.contains(ki)) {
        return reply(200, {'status': 'NEW', 'productId': _productId});
      }
      if (printedPresent.contains(ki)) {
        return reply(200, {'status': 'PRINTED', 'productId': _productId});
      }
      return reply(404, {'error': 'not found'});
    }

    if (request.method == 'DELETE' && path.endsWith('/codes/delete/bulk')) {
      deleteCalls++;
      final codes = (jsonDecode(body)['codes'] as List).cast<String>();
      for (final b64 in codes) {
        final ki = _kiOf(utf8.decode(base64Decode(b64)));
        deletedKi.add(ki);
        if (undeletableKi.contains(ki)) continue;
        final index = free.indexOf(ki);
        if (index >= 0) free.removeAt(index);
        printedPresent.remove(ki);
      }
      return reply(200, {});
    }

    if (request.method == 'POST' && path.endsWith('/codes/bulk')) {
      uploadCalls++;
      if (failUploadOnCall == uploadCalls) return reply(500, {'error': 'x'});
      final bulk = (jsonDecode(body)['bulk'] as List).cast<Map>();
      for (final item in bulk) {
        uploadedTypes.add(item['type'] as String?);
        final raw = utf8.decode(base64Decode(item['code'] as String));
        free.add(_kiOf(raw));
      }
      return reply(201, {});
    }

    print('DBG fake unknown path=$path full=${request.uri}');
    return reply(404, {'error': 'unknown $path'});
  }

  Future<void> stop() => _server.close(force: true);

  /// Коды, которые одновременно напечатаны и свободны, плюс повторы среди
  /// свободных. Любое значение больше нуля — это дубликат маркировки.
  int get duplicates {
    final printedKi = printedRaw.map(_kiOf).toSet();
    final aliveAgain = free.where(printedKi.contains).length;
    final repeated = free.length - free.toSet().length;
    return aliveAgain + repeated;
  }
}

void main() {
  late Directory tmp;
  late DatabaseService db;
  late FakeTerminal terminal;
  late TerminalAddress address;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('vault_test_');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    db = DatabaseService();
    await db.init();
    terminal = await FakeTerminal.start();
    address = TerminalAddress.tryParse(terminal.url)!;
  });

  tearDown(() async {
    await terminal.stop();
    await db.close();
  });

  /// В приложении числятся [total] кодов, из них [printed] первых уже
  /// напечатаны на терминале. На терминале свободны остальные.
  Future<List<String>> seed({
    required int total,
    required int printed,
    String storeId = '20261110-100000-aaaa',
    String? recordType = 'FIXED',
    bool spreadPrinted = false,
  }) async {
    final raws = [for (var i = 0; i < total; i++) _code(i)];

    await db.saveUpload(
      UploadRecord(
        storeId: storeId,
        terminalUrl: terminal.url,
        terminalKey: address.key,
        productId: _productId,
        productName: 'Колбаса',
        fileName: 'codes.xlsx',
        codesCount: total,
        httpStatus: 201,
        status: RecordStatus.loaded,
        uploadedAt: DateTime(2026, 11, 10, 10),
        codeType: recordType,
      ),
      [
        for (final raw in raws)
          MarkingCode(
            recordId: 0,
            raw: raw,
            base64: _b64(raw),
            terminalKey: address.key,
          ),
      ],
    );

    final printedIndexes = spreadPrinted
        ? [for (var i = 0; i < printed; i++) (i * total) ~/ printed]
        : [for (var i = 0; i < printed; i++) i];
    final printedSet = printedIndexes.toSet();

    terminal.printedRaw.addAll([for (final i in printedIndexes) raws[i]]);
    terminal.printedPresent.addAll(printedIndexes.map((i) => _kiOf(raws[i])));
    terminal.free.addAll([
      for (var i = 0; i < total; i++)
        if (!printedSet.contains(i)) _kiOf(raws[i]),
    ]);
    return raws;
  }

  test('история печати на несколько страниц собирается целиком и по порядку',
      () async {
    await seed(total: 40, printed: 25);
    final api = TerminalApi(_FakeSettings().token);

    final res = await api.getAllLabelingHistory(
      terminal: address,
      exportStatus: const ['Ready', 'Cancelled', 'Locked'],
      pageSize: 10,
      maxPages: 50,
      concurrency: 4,
      deadline: const Duration(seconds: 20),
      pageTimeout: const Duration(seconds: 10),
    );

    expect(res.ok, isTrue, reason: res.error);
    expect(res.truncated, isFalse, reason: 'история дочитана до конца');
    expect(res.data.length, 25, reason: 'все страницы, ни одной записи дважды');

    // Страницы забираются параллельно, но записи идут в исходном порядке.
    final decoded = [
      for (final item in res.data as List)
        utf8.decode(base64Decode((item as Map)['honestSignCode'] as String)),
    ];
    expect(decoded, terminal.printedRaw);
  });

  test('потоковая выдача: записи не копятся в памяти, но все учтены', () async {
    await seed(total: 40, printed: 25);
    final api = TerminalApi(_FakeSettings().token);
    final streamed = <String>[];

    final res = await api.getAllLabelingHistory(
      terminal: address,
      exportStatus: const ['Ready', 'Cancelled', 'Locked'],
      pageSize: 10,
      maxPages: 50,
      concurrency: 4,
      collect: false,
      deadline: const Duration(seconds: 20),
      pageTimeout: const Duration(seconds: 10),
      onPageData: (page) => streamed.addAll(
          page.map((item) => (item as Map)['honestSignCode'] as String)),
    );

    expect(res.ok, isTrue, reason: res.error);
    expect(res.truncated, isFalse);
    expect(res.data, isEmpty, reason: 'страницы не удерживаются');
    expect(streamed, hasLength(25));
  });

  test('изъятие на терминале с историей в несколько тысяч записей', () async {
    // История — 2100 напечатанных кодов, это три страницы по 1000.
    await seed(total: 2400, printed: 2100, spreadPrinted: true);

    final statuses = <String>[];
    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(
      terminal: address,
      onStatus: statuses.add,
    );

    expect(out.ok, isTrue, reason: out.message);
    expect(out.message, isNot(contains('История печати не загрузилась')),
        reason: 'история должна была загрузиться, карточки — запасной путь');
    expect(
        statuses.any((s) =>
            s.contains('История печати загружена: 2100 записей')),
        isTrue,
        reason: statuses.join('\n'));

    final vault = await service.loadVault(out.withdrawal!);
    expect(vault!.codes, hasLength(300),
        reason: 'напечатанные коды в файл не попали');
    expect(terminal.duplicates, 0);
  });

  test('молчащая первая страница видна в статусе, обход не висит', () async {
    await seed(total: 40, printed: 30);
    // Страницы 1..3 отвечают, четвёртая молчит.
    terminal.hangFromPage = 3;

    // Строка статуса должна показать, что страницы читаются, а не
    // «страниц 0, записей 0».
    VaultService.historyDeadline = const Duration(seconds: 6);
    VaultService.historyPageTimeout = const Duration(milliseconds: 1500);
    VaultService.historyPageSize = 10;
    addTearDown(() {
      VaultService.historyDeadline = const Duration(seconds: 150);
      VaultService.historyPageTimeout = const Duration(seconds: 25);
      VaultService.historyPageSize = 1000;
    });

    final statuses = <String>[];
    final watch = Stopwatch()..start();
    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(
      terminal: address,
      onStatus: statuses.add,
    );
    watch.stop();

    expect(out.message, contains('История печати не загрузилась'),
        reason: 'обход обязан закончиться ошибкой, а не ждать вечно');
    expect(out.message, contains('страница 4 не получена'));
    expect(watch.elapsed, lessThan(const Duration(seconds: 15)));
    expect(
        statuses.any((s) => s.contains('страниц 3') && s.contains('записей 30')),
        isTrue,
        reason: 'три страницы пришли, пока четвёртая молчала, — это должно '
            'быть видно\n${statuses.join('\n')}');
  });

  test('первая страница не ответила — ошибка называет страницу и срок', () async {
    await seed(total: 40, printed: 30);
    terminal.hangFromPage = 0;

    final api = TerminalApi(_FakeSettings().token);
    final seen = <int>[];
    final notes = <String>[];
    final watch = Stopwatch()..start();

    final res = await api.getAllLabelingHistory(
      terminal: address,
      exportStatus: const ['Ready', 'Cancelled', 'Locked'],
      pageSize: 10,
      maxPages: 50,
      concurrency: 4,
      deadline: const Duration(seconds: 10),
      pageTimeout: const Duration(milliseconds: 400),
      onPage: (page, count, took) => seen.add(page),
      onStatus: notes.add,
    );
    watch.stop();

    expect(res.ok, isFalse);
    expect(res.error, contains('страница 1 не получена'));
    // Первую страницу просим одну: если она молчит, остальные уже не помогут.
    expect(seen, isEmpty, reason: 'дальше обход не идёт');
    expect(notes.any((s) => s.contains('страница 1 не получена')), isTrue,
        reason: notes.join('\n'));
    expect(watch.elapsed, lessThan(const Duration(seconds: 6)),
        reason: 'ждут не дольше своего срока, а не 10 с общего дедлайна');
  });

  test('сценарий из отчёта: 1000 в истории, 20 напечатаны — возвращается 980',
      () async {
    await seed(total: 1000, printed: 20);
    expect(terminal.free.length, 980);

    final service = VaultService(db, _FakeSettings());

    final out = await service.withdraw(terminal: address);
    expect(out.ok, isTrue, reason: out.message);
    expect(terminal.free, isEmpty, reason: 'свободные коды сняты');
    expect(terminal.deletedKi.length, 1000,
        reason: 'напечатанные коды тоже снимаются, иначе товары не изменить');
    expect(terminal.printedPresent, isEmpty);
    expect(out.message, contains('20'), reason: 'пользователь видит, что 20 не тронуты');

    final vault = await service.loadVault(out.withdrawal!);
    expect(vault!.codes.length, 980);

    final back = await service.restore(withdrawal: out.withdrawal!);
    expect(back.ok, isTrue, reason: back.message);

    expect(terminal.free.length, 980,
        reason: 'на терминале должно быть ровно столько же, сколько было');
    expect(terminal.duplicates, 0,
        reason: 'ни один напечатанный код не должен ожить');
  });

  test('коды, которых терминал не считает свободными, в файл не попадают — остаток не растёт',
      () async {
    await seed(total: 100, printed: 10);
    // История печати сохранила только часть печати: пять кодов на терминале уже
    // PRINTED, а в базе они по-прежнему свободные — ровно тот случай, когда
    // возврат «оживлял» напечатанное и остаток на терминале прибавлялся.
    terminal.omitHistoryCount = 5;

    final service = VaultService(db, _FakeSettings());

    final out = await service.withdraw(terminal: address);
    expect(out.ok, isTrue, reason: out.message);
    expect(terminal.countCalls, greaterThan(0),
        reason: 'перед изъятием снимается счётчик свободных кодов');

    final vault = await service.loadVault(out.withdrawal!);
    expect(vault!.codes.length, 90,
        reason: 'в файл попадают только коды, которые терминал подтвердил как свободные');
    expect(vault.productCounts[_productId], 90,
        reason: 'замер остатка сохраняется в файле изъятия');
    expect(terminal.free, isEmpty, reason: 'с терминала снимаются все коды');

    final back = await service.restore(withdrawal: out.withdrawal!);
    expect(back.ok, isTrue, reason: back.message);

    expect(terminal.free.length, 90,
        reason: 'после возврата свободных кодов столько же, сколько было до изъятия');
    expect(terminal.duplicates, 0,
        reason: 'ни один напечатанный код не должен снова стать свободным');
    expect(back.message, contains('совпали'),
        reason: 'пользователь видит результат сверки остатков');
  });

  test('история печати без хвоста кода тоже сопоставляется по КИ', () async {
    await seed(total: 100, printed: 10);
    terminal.historyWithoutTail = true;

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isTrue, reason: out.message);
    expect((await service.loadVault(out.withdrawal!))!.codes.length, 90);
  });

  test('сверка с историей печати всегда «За всё время» — без createdAtAfter',
      () async {
    await seed(total: 50, printed: 5);

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);
    expect(out.ok, isTrue, reason: out.message);

    final back = await service.restore(withdrawal: out.withdrawal!);
    expect(back.ok, isTrue, reason: back.message);

    expect(terminal.anyHistoryWithCreatedAtAfter, isFalse,
        reason: 'любой период оставляет часть напечатанных кодов на терминале');
  });

  test('код, напечатанный задолго до выгрузки (>3 мес.), тоже удаляется',
      () async {
    // Терминал отдаёт историю без фильтра; если бы приложение ограничивало
    // период, фейк вернул бы пустую страницу и напечатанный код остался бы.
    await seed(total: 30, printed: 30);
    terminal.historyOnlyWithoutDateFilter = true;

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isTrue, reason: out.message);
    expect(terminal.printedPresent, isEmpty,
        reason: 'все напечатанные коды должны быть удалены с терминала');
  });

  test('возврат отправляет type из файла изъятия', () async {
    await seed(total: 40, printed: 0, recordType: 'WEIGHT');
    final service = VaultService(db, _FakeSettings());

    final out = await service.withdraw(terminal: address);
    expect(out.ok, isTrue, reason: out.message);
    final vault = await service.loadVault(out.withdrawal!);
    expect(vault!.codes.every((c) => c.type == 'WEIGHT'), isTrue);

    final back = await service.restore(withdrawal: out.withdrawal!);
    expect(back.ok, isTrue, reason: back.message);
    expect(terminal.uploadedTypes, hasLength(40));
    expect(terminal.uploadedTypes.toSet(), {'WEIGHT'});
  });

  test('устаревшее написание WEIGHTED в файле изъятия читается как WEIGHT',
      () async {
    await seed(total: 30, printed: 0, recordType: 'WEIGHT');
    final service = VaultService(db, _FakeSettings());

    final out = await service.withdraw(terminal: address);
    expect(out.ok, isTrue, reason: out.message);

    // Правим файл так, как его записала бы предыдущая версия приложения.
    final file = File(out.withdrawal!.filePath);
    final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    for (final item in (json['codes'] as List)) {
      (item as Map<String, dynamic>)['type'] = 'WEIGHTED';
    }
    await file.writeAsString(jsonEncode(json));

    final back = await service.restore(withdrawal: out.withdrawal!);
    expect(back.ok, isTrue, reason: back.message);
    expect(terminal.uploadedTypes.toSet(), {'WEIGHT'},
        reason: 'старое значение приводится к актуальному полю type');
  });

  test('старое изъятие без типа: без выбора не возвращается, с выбором — да',
      () async {
    await seed(total: 20, printed: 0, recordType: null);
    final service = VaultService(db, _FakeSettings());

    final out = await service.withdraw(terminal: address);
    expect(out.ok, isTrue, reason: out.message);
    expect(await service.untypedCount(out.withdrawal!), 20);

    final refused = await service.restore(withdrawal: out.withdrawal!);
    expect(refused.ok, isFalse);
    expect(refused.message, contains('тип'));
    expect(terminal.uploadCalls, 0, reason: 'без типа терминал не трогаем');

    final back = await service.restore(
        withdrawal: out.withdrawal!, fallbackType: CodeType.fixed);
    expect(back.ok, isTrue, reason: back.message);
    expect(terminal.uploadedTypes.toSet(), {'FIXED'});
  });

  test('статус изъятия показывает время каждой страницы истории', () async {
    await seed(total: 50, printed: 5);
    final statuses = <String>[];

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(
      terminal: address,
      onStatus: statuses.add,
    );

    expect(out.ok, isTrue, reason: out.message);
    expect(statuses.any((s) => s.contains('История печати загружена: 5 записей')),
        isTrue, reason: statuses.join('\n'));
    expect(statuses.any((s) => s.startsWith('Из базы прочитано кодов: 50')),
        isTrue, reason: statuses.join('\n'));
  });

  test('история печати недоступна — изъятие идёт по карточкам кодов', () async {
    await seed(total: 50, printed: 5);
    terminal.failHistory = true;

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isTrue, reason: out.message);
    expect(out.message, contains('История печати не загрузилась'));
    // Напечатанные отсеяны карточками, а не историей.
    expect(terminal.codeLookups, greaterThanOrEqualTo(50));
    expect(terminal.deletedKi.length, 50, reason: 'с терминала сняты все коды');

    final list = await service.listWithdrawals();
    expect(list, hasLength(1));
    final vault = await service.loadVault(list.single);
    expect(vault!.codes, hasLength(45),
        reason: 'в файл попали только подтверждённо свободные коды');
    expect(terminal.duplicates, 0);
  });

  test('история печати висит — изъятие не ждёт дольше срока', () async {
    await seed(total: 20, printed: 2);
    terminal.hangHistory = true;

    VaultService.historyDeadline = const Duration(milliseconds: 600);
    VaultService.historyPageTimeout = const Duration(milliseconds: 300);
    addTearDown(() {
      VaultService.historyDeadline = const Duration(seconds: 150);
      VaultService.historyPageTimeout = const Duration(seconds: 25);
    });

    final watch = Stopwatch()..start();
    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);
    watch.stop();

    expect(out.ok, isTrue, reason: out.message);
    expect(out.message, contains('История печати не загрузилась'));
    expect(watch.elapsed, lessThan(const Duration(seconds: 15)),
        reason: 'ожидание терминала ограничено сроком истории');

    final vault = await service.loadVault(out.withdrawal!);
    expect(vault!.codes, hasLength(18),
        reason: 'два напечатанных кода в файл не попали');
  });

  test('история печати недоступна — возврат всё равно проходит', () async {
    await seed(total: 50, printed: 5);
    final service = VaultService(db, _FakeSettings());

    final out = await service.withdraw(terminal: address);
    expect(out.ok, isTrue, reason: out.message);

    terminal.failHistory = true;
    final back = await service.restore(withdrawal: out.withdrawal!);

    expect(back.ok, isTrue, reason: back.message);
    expect(back.message, contains('История печати не загрузилась'));
    expect(terminal.free.length, 45);
    expect(terminal.duplicates, 0);
  });

  test('старый файл изъятия с напечатанными кодами не оживляет их', () async {
    // Файл, созданный до исправления: в нём все 1000 кодов, в том числе
    // 20 уже напечатанных.
    final raws = await seed(total: 1000, printed: 20);
    final service = VaultService(db, _FakeSettings());

    final legacy = VaultFile(
      withdrawalId: '20261111-090000-beef',
      terminalKey: address.key,
      terminalUrl: terminal.url,
      createdAt: DateTime(2026, 11, 11, 9),
      author: 'test',
      machine: 'pc',
      reason: null,
      codes: [
        for (final raw in raws)
          VaultCode(
            raw: raw,
            base64: _b64(raw),
            productId: _productId,
            productName: 'Колбаса',
            storeId: '20261110-100000-aaaa',
            uploadedAt: '',
          ),
      ],
    );
    final vaultDir = Directory('${tmp.path}/vault')..createSync(recursive: true);
    final file = File('${vaultDir.path}/${legacy.withdrawalId}.json')
      ..writeAsStringSync(jsonEncode(legacy.toJson()));

    terminal.free.clear(); // как после изъятия
    final withdrawal = Withdrawal.fromJson(legacy.toJson(), filePath: file.path);

    final back = await service.restore(withdrawal: withdrawal);

    expect(back.ok, isTrue, reason: back.message);
    expect(terminal.free.length, 980);
    expect(terminal.duplicates, 0);
    expect(back.message, contains('уже напечатаны'));
  });

  test('обрыв возврата и повтор не загружают принятые коды второй раз',
      () async {
    await seed(total: 250, printed: 0);
    final service = VaultService(db, _FakeSettings(batch: 100));

    final out = await service.withdraw(terminal: address);
    expect(out.ok, isTrue, reason: out.message);
    expect(terminal.free, isEmpty);

    // Первая пачка проходит, вторая падает.
    terminal.failUploadOnCall = 2;
    final failed = await service.restore(withdrawal: out.withdrawal!);
    expect(failed.ok, isFalse);
    expect(terminal.free.length, 100);

    // Повтор: терминал снова доступен.
    terminal.failUploadOnCall = null;
    final retried = await service.restore(withdrawal: out.withdrawal!);

    expect(retried.ok, isTrue, reason: retried.message);
    expect(terminal.free.length, 250,
        reason: 'ровно 250: первые 100 повторно не загружаются');
    expect(terminal.duplicates, 0);
  });

  test('повтор одного кода в истории выгрузок не попадает в файл дважды',
      () async {
    final raws = await seed(total: 30, printed: 0);

    // Вторая выгрузка того же файла: те же коды в другой записи.
    await db.saveUpload(
      UploadRecord(
        storeId: '20261110-110000-bbbb',
        terminalUrl: terminal.url,
        terminalKey: address.key,
        productId: _productId,
        productName: 'Колбаса',
        fileName: 'codes.xlsx',
        codesCount: 5,
        httpStatus: 201,
        status: RecordStatus.loaded,
        uploadedAt: DateTime(2026, 11, 10, 11),
      ),
      [
        for (final raw in raws.take(5))
          MarkingCode(
            recordId: 0,
            raw: raw,
            base64: _b64(raw),
            terminalKey: address.key,
          ),
      ],
    );

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isTrue, reason: out.message);
    final vault = (await service.loadVault(out.withdrawal!))!;
    expect(vault.codes.length, 30);
    expect(
      vault.codes.map((c) => CodeProcessor.kiOf(c.raw)).toSet().length,
      30,
    );
  });

  test('если все коды напечатаны — они удаляются, файл изъятия не создаётся',
      () async {
    await seed(total: 20, printed: 20);

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isTrue, reason: out.message);
    expect(terminal.printedPresent, isEmpty);
    expect(await service.listWithdrawals(), isEmpty);
  });

  test('напечатанные коды, оставшиеся после прошлого изъятия, удаляются',
      () async {
    await seed(total: 100, printed: 10);
    await db.markWithdrawn({'20261110-100000-aaaa'});
    terminal.free.clear();

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isTrue, reason: out.message);
    expect(terminal.printedPresent, isEmpty,
        reason: 'иначе терминал не даст изменить товары');
    expect(terminal.deletedKi.length, 10);
    expect(await service.listWithdrawals(), isEmpty);
  });

  test('в следующем цикле удалённые напечатанные коды не удаляются снова',
      () async {
    await seed(total: 100, printed: 10);
    final service = VaultService(db, _FakeSettings());

    final first = await service.withdraw(terminal: address);
    expect(first.ok, isTrue, reason: first.message);
    final back = await service.restore(withdrawal: first.withdrawal!);
    expect(back.ok, isTrue, reason: back.message);
    expect(terminal.free.length, 90);

    terminal.deletedKi.clear();
    final second = await service.withdraw(terminal: address);

    expect(second.ok, isTrue, reason: second.message);
    expect(terminal.deletedKi.length, 90);
    expect(terminal.duplicates, 0);
  });

  test('проверка доходит до конца списка: напечатанные коды в глубине не попадают в файл',
      () async {
    // 1000 кодов, 20 напечатаны вразброс, а история терминала потеряла 10 записей.
    // Перебор «не больше 400 проверок на товар» находил только часть
    // напечатанных кодов: они оставались в файле изъятия, при возврате снова
    // становились свободными, и остаток на терминале рос на 5–20 кодов за цикл.
    await seed(total: 1000, printed: 20, spreadPrinted: true);
    terminal.omitHistoryCount = 10;

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isTrue, reason: out.message);
    expect(terminal.codeLookups, greaterThan(400),
        reason: 'проверка обязана пройти дальше прежнего предела в 400 запросов');

    final vault = (await service.loadVault(out.withdrawal!))!;
    expect(vault.codes.length, 980,
        reason: 'в файле только коды, которые терминал подтвердил как свободные');

    final back = await service.restore(withdrawal: out.withdrawal!);
    expect(back.ok, isTrue, reason: back.message);
    expect(terminal.free.length, 980,
        reason: 'после возврата свободных кодов столько же, сколько было');
    expect(terminal.duplicates, 0,
        reason: 'ни один напечатанный код не должен снова стать свободным');
  });

  test('коды, которые терминал не удалил, в файл не попадают — остаток не растёт',
      () async {
    final raws = await seed(total: 40, printed: 0);

    // Терминал отвечает на удаление успешно, но три кода оставляет у себя.
    terminal.undeletableKi.addAll(raws.take(3).map(_kiOf));

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isTrue, reason: out.message);
    expect(terminal.free.length, 3, reason: 'три кода остались на терминале');
    expect(out.message, contains('не удалил 3'),
        reason: 'пользователь видит, что терминал не снял три кода');

    final vault = (await service.loadVault(out.withdrawal!))!;
    expect(vault.codes.length, 37,
        reason: 'код, оставшийся на терминале, нельзя записывать в файл');

    final back = await service.restore(withdrawal: out.withdrawal!);
    expect(back.ok, isTrue, reason: back.message);
    expect(terminal.free.length, 40,
        reason: 'три кода уже были на терминале — второй раз их не загружаем');
    expect(terminal.duplicates, 0);
  });

  // ─── Терминал перестал отвечать на карточки кодов ─────────────────────────

  test('карточки кодов отбиваются ошибкой — изъятие останавливается и называет причину',
      () async {
    await seed(total: 60, printed: 6);
    terminal.failHistory = true;
    terminal.failCardsStatus = 500;
    terminal.failCardsMessage = 'database is locked';

    VaultService.probeRetryPause = const Duration(milliseconds: 20);
    addTearDown(() {
      VaultService.probeRetryPause = const Duration(milliseconds: 600);
    });

    final statuses = <String>[];
    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address, onStatus: statuses.add);

    expect(out.ok, isFalse);
    expect(out.message, contains('ни один код не тронут'));
    expect(out.message, contains('HTTP 500'),
        reason: 'оператор должен видеть, чем именно ответил терминал');
    expect(out.message, contains('database is locked'),
        reason: 'текст ошибки терминала доходит до экрана');
    expect(out.message, contains('История печати:'),
        reason: 'причина, по которой понадобилась проверка карточками');

    // Серия отказов подряд останавливает проверку: по мёртвому терминалу не
    // гоняем тысячи запросов, но и не выдаём ошибку «на глазок».
    expect(terminal.codeLookups, lessThanOrEqualTo(32),
        reason: 'проверка остановлена после серии отказов, а не после 60 кодов');

    // Живой счётчик по тому же товару — это и есть диагноз: терминал отвечает,
    // сломались карточки кодов.
    expect(out.message, contains('счётчик по товару'),
        reason: 'видно, что терминал вообще-то отвечает');

    expect(statuses.any((s) => s.contains('отказов') && s.contains('HTTP 500')),
        isTrue, reason: statuses.join('\n'));

    expect(await service.listWithdrawals(), isEmpty,
        reason: 'файл изъятия не создавался');
    expect(terminal.deleteCalls, 0, reason: 'ни один код не тронут');
  });

  test('случайный обрыв карточки повторяется и не мешает изъятию', () async {
    await seed(total: 20, printed: 2);
    terminal.failHistory = true;
    // Каждый код падает один раз (503), со второго раза отвечает.
    terminal.failCardAttemptsOnce = 1;

    VaultService.probeRetryPause = const Duration(milliseconds: 20);
    addTearDown(() {
      VaultService.probeRetryPause = const Duration(milliseconds: 600);
    });

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isTrue, reason: out.message);
    final vault = await service.loadVault(out.withdrawal!);
    expect(vault!.codes, hasLength(18),
        reason: 'повтор после обрыва вернул ответ по всем кодам');
    expect(terminal.duplicates, 0);
  });

  test('истории нет и счётчик молчит — изъятие не начинается', () async {
    await seed(total: 30, printed: 3);
    terminal.failHistory = true;
    terminal.failCounts = true;

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);
    print('DBG ok=${out.ok} lookups=${terminal.codeLookups} deleted=${terminal.deletedKi.length} msg=?');
    print('DBG MSG: ${out.message}');

    expect(out.ok, isFalse);
    expect(out.message, contains('терминал не отвечает'));
    expect(out.message, contains('HTTP 500'));
    expect(terminal.codeLookups, 0,
        reason: 'карточки не проверяются, если терминал молчит целиком');
    expect(await service.listWithdrawals(), isEmpty);
  });

  test('история загрузилась, но карточки не проверить — непроверенное в файл не '
      'попадает', () async {
    await seed(total: 30, printed: 0);
    // Терминал считает свободными меньше, чем есть в базе: три кода придётся
    // проверять карточкой.
    terminal.free.removeRange(0, 3);
    terminal.failCardsStatus = 500;
    terminal.failCardsMessage = 'database is locked';

    VaultService.probeRetryPause = const Duration(milliseconds: 20);
    addTearDown(() {
      VaultService.probeRetryPause = const Duration(milliseconds: 600);
    });

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isFalse, reason: out.message);
    expect(out.message, contains('ни один код не тронут'));
    expect(out.message, contains('напечатанный код'),
        reason: 'оператору нужно объяснить, чем плохо писать непроверенное');
    expect(terminal.codeLookups, greaterThan(0),
        reason: 'подозрительные коды обязаны проверяться карточкой');
    expect(terminal.deletedKi, isEmpty);
    expect(await service.listWithdrawals(), isEmpty,
        reason: 'файл не создаётся, если часть кодов осталась непроверенной');
  });

  test('карточка отклонена по существу (HTTP 400) — проверка встаёт сразу и '
      'называет не связь, а формат запроса', () async {
    await seed(total: 60, printed: 6);
    terminal.failHistory = true;
    // Так ответил живой терминал: 400 на карточку любого кода, одинаково.
    terminal.failCardsStatus = 400;
    terminal.failCardsMessage = 'BadRequestException: Invalid param option in Crud';

    VaultService.probeRetryPause = const Duration(milliseconds: 20);
    addTearDown(() {
      VaultService.probeRetryPause = const Duration(milliseconds: 600);
    });

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);
    print('DBG ok=${out.ok} lookups=${terminal.codeLookups} deleted=${terminal.deletedKi.length} msg=?');
    print('DBG MSG: ${out.message}');

    expect(out.ok, isFalse);
    expect(out.message, contains('ни один код не тронут'));
    expect(out.message, contains('отклоняет запрос карточки кода'),
        reason: 'терминал отвечает — писать «не ответил» нельзя');
    expect(out.message, contains('Это ошибка в самом запросе'),
        reason: 'оператор не должен идти повторять то, что не изменится');
    expect(out.message, contains('HTTP 400'));
    expect(out.message, contains('Invalid param option in Crud'),
        reason: 'текст ответа терминала доходит до экрана');

    // Отклонённый запрос не повторяют и не рассылают по всем кодам: терминал ответит
    // то же самое, поэтому серия отказов тут не нужна.
    expect(terminal.codeLookups, lessThanOrEqualTo(8),
        reason: 'одного отказа достаточно: 60 карточек гонять незачем');
    expect(terminal.deletedKi, isEmpty);
    expect(await service.listWithdrawals(), isEmpty,
        reason: 'файл не создаётся, если не удалось подтвердить ни один код');
  });
}

/// Код приходит в base64 с padding и без (вариант base64url): перед разбором
/// дополняем строку. Без этого тестовый терминал падал на собственном запросе
/// приложения с FormatException, и настоящая причина отказа терялась.
String _asB64(String value) {
  var text = value.replaceAll('-', '+').replaceAll('_', '/');
  final missing = text.length % 4;
  if (missing != 0) text = text.padRight(text.length + (4 - missing), '=');
  return text;
}
