import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/code_type.dart';
import 'package:honest_sign_manager/models/product.dart';
import 'package:honest_sign_manager/models/terminal.dart';
import 'package:honest_sign_manager/providers/upload_provider.dart';
import 'package:honest_sign_manager/services/database_service.dart';
import 'package:honest_sign_manager/services/settings_service.dart';
import 'package:honest_sign_manager/services/terminal_api.dart';
import 'package:honest_sign_manager/utils/terminal_address.dart';

class _FakeDb extends DatabaseService {
  @override
  Future<List<Product>> getProducts() async =>
      const [Product(id: 13, name: 'Колбаса')];
}

class _FakeSettings extends SettingsService {
  @override
  Future<void> init() async {}
  @override
  String get token => 'test-token';
  @override
  List<String> get recentUrls => const [];
  @override
  String get storePath => '';
  @override
  int get batchSize => 1000;

  @override
  int? get selectedTerminalId => null;

  @override
  Future<void> setSelectedTerminalId(int? id) async {}
}

void main() {
  test('тело bulk-запроса содержит code, productId и type', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    Map<String, dynamic>? body;
    server.listen((req) async {
      body = jsonDecode(await utf8.decoder.bind(req).join())
          as Map<String, dynamic>;
      req.response
        ..statusCode = 201
        ..headers.contentType = ContentType.json
        ..write('{}');
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));

    final terminal =
        TerminalAddress.tryParse('http://127.0.0.1:${server.port}/api')!;
    for (final type in CodeType.values) {
      final res = await TerminalApi('t').uploadCodes(
        terminal: terminal,
        base64Codes: const ['MDEwNDYzMDAxODkzNDQ3IxNSVKeGVFHTkzdmRRQQ=='],
        productId: 13,
        codeType: type,
      );
      expect(res.ok, isTrue);
      expect(body, {
        'bulk': [
          {
            'code': 'MDEwNDYzMDAxODkzNDQ3IxNSVKeGVFHTkzdmRRQQ==',
            'productId': 13,
            'type': type.apiValue,
          },
        ],
      });
    }
  });

  test('значения type: FIXED и WEIGHT', () {
    expect(CodeType.fixed.apiValue, 'FIXED');
    expect(CodeType.weighted.apiValue, 'WEIGHT');
  });

  test('старое написание WEIGHTED читается как WEIGHT, но не отправляется', () {
    expect(CodeType.fromApiValue('WEIGHTED'), CodeType.weighted);
    expect(CodeType.fromApiValue('weighted'), CodeType.weighted);
    expect(CodeType.fromApiValue('WEIGHT'), CodeType.weighted);
    expect(CodeType.fromApiValue('FIXED'), CodeType.fixed);
    expect(CodeType.fromApiValue('что-то'), isNull);
  });

  test('«Выгрузить» недоступна, пока не выбран тип товара', () async {
    final p = UploadProvider(_FakeDb(), _FakeSettings());
    await p.reloadProducts();
    p.terminals = const [
      Terminal(dbId: 1, name: 'Тестовый терминал', url: 'http://127.0.0.1:1/api'),
    ];
    p.setSelectedTerminal(p.terminals.first);
    p.setProduct(p.products.first);
    await p.loadFile('test/fixtures/kolbaski.xlsx', 'kolbaski.xlsx');

    expect(p.codes, isNotEmpty);
    expect(p.codeType, isNull, reason: 'тип не выбран по умолчанию');
    expect(p.canUpload, isFalse);

    p.setCodeType(CodeType.weighted);
    expect(p.canUpload, isTrue);

    // Новый файл — тип нужно выбрать заново.
    await p.loadFile('test/fixtures/kolbaski.xlsx', 'kolbaski.xlsx');
    expect(p.codeType, isNull);
    expect(p.canUpload, isFalse);
  });
}
