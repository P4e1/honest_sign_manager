// Подбор формата запроса карточки кода.
//
// Живой терминал отвечает на карточку `400 BadRequestException: Invalid param
// option in Crud` — одинаково на любой код. Значит отклонён не код, а сам
// запрос: путь или параметр не тот, что ждёт прошивка. Здесь проверяется, что
// приложение находит рабочий вариант и изъятие после этого идёт как обычно, а
// если не подошёл ни один — честно останавливается и называет причину.

// Пакеты platform_interface — транзитивные зависимости path_provider; нужны
// только чтобы подменить каталог данных в тесте.
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/marking_code.dart';
import 'package:honest_sign_manager/models/upload_record.dart';
import 'package:honest_sign_manager/services/database_service.dart';
import 'package:honest_sign_manager/services/settings_service.dart';
import 'package:honest_sign_manager/services/terminal_api.dart';
import 'package:honest_sign_manager/services/vault_service.dart';
import 'package:honest_sign_manager/utils/terminal_address.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

const _productId = 77;
const _gs = '\x1D';

/// Коды короткие намеренно: их Base64 должен иметь выравнивание `=`, иначе
/// варианты `raw` и `urlsafe` выглядят в запросе одинаково и различить их
/// нельзя.
String _code(int i) =>
    '0104697951542015${i.toString().padLeft(3, '0')}${_gs}91EE12${_gs}92K$i=';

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
  @override
  Future<void> init() async {}

  @override
  String get token => 'test-token';

  @override
  String get storePath => '';

  @override
  int get batchSize => 1000;
}

/// Терминал, который понимает только один формат запроса карточки.
///
/// На остальные отвечает так же, как живой: `400` с текстом
/// `Invalid param option in Crud`.
class _CardTerminal {
  final HttpServer _server;

  _CardTerminal._(this._server);

  /// Какой формат принимается: `path`, `raw`, `urlsafe`, `query`, `by-code`.
  /// null — не принимается ни один.
  String? acceptedRoute;

  /// Ки свободных кодов.
  final Set<String> free = {};

  /// Ки напечатанных кодов.
  final Set<String> printed = {};

  /// Ки кодов, которых на терминале нет вовсе.
  final Set<String> absent = {};

  /// Base64 всех кодов, которые могут прийти в запросе карточки.
  final List<String> knownB64 = [];

  int cardCalls = 0;
  int badFormatHits = 0;
  int deleteCalls = 0;
  final List<String> deletedKi = [];

  String get url => 'http://127.0.0.1:${_server.port}';

  static Future<_CardTerminal> start() async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    final terminal = _CardTerminal._(server);
    unawaited(server.forEach(terminal._handle));
    return terminal;
  }

  Future<void> stop() => _server.close(force: true);

  /// Так выглядит запрос карточки в каждом формате.
  static String _expected(String route, String b64) {
    final encoded = Uri.encodeComponent(b64);
    final urlSafe = b64
        .replaceAll('+', '-')
        .replaceAll('/', '_')
        .replaceAll(RegExp(r'=+$'), '');
    return switch (route) {
      'path' => '/v1/honest-sign/codes/$encoded',
      'raw' => '/v1/honest-sign/codes/$b64',
      'urlsafe' => '/v1/honest-sign/codes/$urlSafe',
      'query' => '/v1/honest-sign/codes?code=$encoded',
      'by-code' => '/v1/honest-sign/codes/by-code/$encoded',
      _ => '',
    };
  }

  static const _routes = TerminalApi.codeRoutes;

  /// Какой формат и какой код пришли. null — запрос не про карточку.
  ({String route, String b64})? _parse(Uri uri) {
    final sent = uri.toString();
    for (final b64 in knownB64) {
      for (final route in _routes) {
        if (_expected(route, b64) == sent) return (route: route, b64: b64);
      }
    }
    return null;
  }

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final body = await utf8.decoder.bind(request).join();

    Future<void> reply(int status, Object json) async {
      request.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(json));
      await request.response.close();
    }

    if (request.method == 'GET' && path.endsWith('/labeling-history')) {
      // История печати пуста: товары не печатались, расхождение пойдёт
      // через счётчик.
      return reply(200, []);
    }

    final countMatch = RegExp(r'/codes/(\d+)/count$').firstMatch(path);
    if (request.method == 'GET' && countMatch != null) {
      print('COUNT -> ${free.length}');
      return reply(200, {'count': free.length});
    }

    if (request.method == 'DELETE' && path.endsWith('/codes/delete/bulk')) {
      deleteCalls++;
      for (final b64 in (jsonDecode(body)['codes'] as List).cast<String>()) {
        final ki = _kiOf(utf8.decode(base64Decode(b64)));
        deletedKi.add(ki);
        free.remove(ki);
        printed.remove(ki);
      }
      return reply(200, {});
    }

    if (request.method == 'POST' && path.endsWith('/codes/bulk')) {
      return reply(201, {});
    }

    final card = _parse(request.uri);
    if (request.method == 'GET' && card != null) {
      cardCalls++;
      if (acceptedRoute == null || card.route != acceptedRoute) {
        badFormatHits++;
        return reply(400, {
          'statusCode': 400,
          'error': {
            'name': 'BadRequestException',
            'message': 'Invalid param option in Crud',
          },
        });
      }
      final ki = _kiOf(utf8.decode(base64Decode(card.b64)));
      print('CARD route=${card.route} ki=$ki free=${free.contains(ki)} printed=${printed.contains(ki)}');
      if (free.contains(ki)) {
        return reply(200, {'status': 'NEW', 'productId': _productId});
      }
      if (printed.contains(ki)) {
        return reply(200, {'status': 'PRINTED', 'productId': _productId});
      }
      return reply(404, {'error': 'not found'});
    }

    return reply(404, {'error': 'unknown $path'});
  }
}

void main() {
  late Directory tmp;
  late DatabaseService db;
  late _CardTerminal terminal;
  late TerminalAddress address;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('card_route_test_');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    db = DatabaseService();
    await db.init();
    terminal = await _CardTerminal.start();
    address = TerminalAddress.tryParse(terminal.url)!;
  });

  tearDown(() async {
    TerminalApi.forgetCodeRoute(address.key);
    await terminal.stop();
    await db.close();
  });

  /// В базе 8 кодов, на терминале свободны все кроме [absent] первых: по ним
  /// счётчик расходится с базой, и приложение обязано проверить их карточкой.
  Future<List<String>> seed({int total = 8, int absent = 2}) async {
    final raws = [for (var i = 0; i < total; i++) _code(i)];

    await db.saveUpload(
      UploadRecord(
        storeId: '20261202-100000-aaaa',
        terminalUrl: terminal.url,
        terminalKey: address.key,
        productId: _productId,
        productName: 'Колбаса',
        fileName: 'codes.xlsx',
        codesCount: total,
        httpStatus: 201,
        status: RecordStatus.loaded,
        uploadedAt: DateTime(2026, 12, 2, 10),
        codeType: 'FIXED',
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

    for (var i = 0; i < total; i++) {
      final ki = _kiOf(raws[i]);
      if (i < absent) {
        terminal.absent.add(ki);
      } else {
        terminal.free.add(ki);
      }
    }
    terminal.knownB64
      ..addAll(raws.map(_b64))
      ..add(TerminalApi.absentCode);
    return raws;
  }

  Future<int> withdrawn(VaultService service) async =>
      (await service.listWithdrawals())
          .fold<int>(0, (sum, w) => sum + w.codesCount);

  test('терминал понимает percent-encoded путь — как есть, без подбора',
      () async {
    terminal.acceptedRoute = 'path';
    await seed();

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    print('MSG: ${out.message}');
    print('cardCalls=${terminal.cardCalls} deletes=${terminal.deletedKi.length}');
    expect(out.ok, isTrue, reason: out.message);
    expect(terminal.badFormatHits, 0,
        reason: 'рабочий формат выбран по умолчанию — отказов быть не должно');
    expect(terminal.deleteCalls, 1);
    expect(terminal.deletedKi.length, 6,
        reason: 'два кода терминал свободными не считает — их не трогаем');
  });

  test('терминал понимает только «сырой» Base64 в пути — формат подбирается',
      () async {
    terminal.acceptedRoute = 'raw';
    await seed();

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isTrue, reason: out.message);
    expect(TerminalApi.codeRouteFor(address.key), 'raw');
    expect(terminal.deletedKi.length, 6);
    expect(terminal.badFormatHits, 1,
        reason: 'отказ по формату — один на весь терминал, а не на каждый код');
  });

  test('терминал понимает только параметр ?code= — формат подбирается',
      () async {
    terminal.acceptedRoute = 'query';
    await seed();

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isTrue, reason: out.message);
    expect(TerminalApi.codeRouteFor(address.key), 'query');
    expect(terminal.deletedKi.length, 6);
  });

  test('терминал понимает только Base64url — формат подбирается', () async {
    terminal.acceptedRoute = 'urlsafe';
    await seed();

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isTrue, reason: out.message);
    expect(TerminalApi.codeRouteFor(address.key), 'urlsafe');
    expect(terminal.deletedKi.length, 6);
  });

  test('ни один формат не подошёл — изъятие стоит, причина на экране', () async {
    terminal.acceptedRoute = null;
    await seed();

    final service = VaultService(db, _FakeSettings());
    final out = await service.withdraw(terminal: address);

    expect(out.ok, isFalse);
    expect(out.message, contains('ни один код не тронут'));
    expect(out.message, contains('Invalid param option in Crud'),
        reason: 'оператор должен видеть, что именно ответил терминал');
    expect(terminal.deletedKi, isEmpty);
    expect(await service.listWithdrawals(), isEmpty,
        reason: 'файл не создаётся, если не подтверждён ни один код');
    expect(terminal.badFormatHits, lessThanOrEqualTo(_CardTerminal._routes.length + 1),
        reason: 'перебор форматов идёт один раз, а не на каждый код');
  });

  test('подобранный формат запоминается и второй раз не подбирается', () async {
    terminal.acceptedRoute = 'raw';
    await seed();

    final service = VaultService(db, _FakeSettings());
    final first = await service.withdraw(terminal: address);
    expect(first.ok, isTrue, reason: first.message);

    final hitsAfterFirst = terminal.badFormatHits;
    final second = await service.withdraw(terminal: address);

    expect(second.ok, isFalse,
        reason: 'снимать больше нечего — коды уже изъяты');
    expect(terminal.badFormatHits, hitsAfterFirst,
        reason: 'формат уже известен: новых отказов по формату быть не должно');
  });
}
