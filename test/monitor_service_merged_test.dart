import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/product.dart';
import 'package:honest_sign_manager/models/stock_period.dart';
import 'package:honest_sign_manager/models/terminal.dart';
import 'package:honest_sign_manager/services/monitor_service.dart';
import 'package:honest_sign_manager/services/settings_service.dart';
import 'package:honest_sign_manager/services/terminal_api.dart';
import 'package:honest_sign_manager/utils/terminal_address.dart';

class _FakeSettings extends SettingsService {
  @override
  String get token => 'test-token';
  @override
  int get threshold => 200;
  @override
  int get concurrency => 2;
}

void main() {
  test('TerminalApi.createDio/withDio работают после объединения', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'count': 42}));
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));

    final address = TerminalAddress.tryParse(
        'http://127.0.0.1:${server.port}/api')!;
    final api = TerminalApi.withDio(TerminalApi.createDio('t'));
    final res = await api.countFreeCodes(terminal: address, productId: 77);

    expect(res.ok, isTrue);
    expect(TerminalApi.parseCount(res), 42);
  });

  test('мониторинг опрашивает терминал по всем товарам', () async {
    final paths = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      paths.add(req.uri.path);
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'count': 42}));
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));

    final service = MonitorService(_FakeSettings());
    final results = await service.poll(
      terminals: [
        Terminal(
          dbId: 1,
          name: 'Весы 1',
          url: 'http://127.0.0.1:${server.port}/api',
        ),
      ],
      products: const [Product(id: 77, name: 'Колбаса')],
    );

    expect(results, hasLength(1));
    expect(results.single.fatalError, isNull);
    expect(results.single.cells[77]!.count, 42);
    expect(paths, contains('/api/v1/honest-sign/codes/77/count'));
  });

  test('отчёт о нанесении забирает историю терминала', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode([
          {
            'id': 'rec-1',
            'exportStatus': 'Ready',
            'honestSignCode': 'MDEwNDY5Nzk1MTU0MjE1U2U8Qmc=',
            'honestSignCodeMeta': {'productId': 77},
            'product': {'name': 'Колбаса'},
            'generatedData': {'netWeight': '1.500'},
            'printedCount': 1,
          }
        ]));
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));

    final service = MonitorService(_FakeSettings());
    final result = await service.fetchLabeling(
      terminal: Terminal(
        dbId: 1,
        name: 'Весы 1',
        url: 'http://127.0.0.1:${server.port}/api',
      ),
      product: const Product(id: 77, name: 'Колбаса'),
      period: StockPeriod.month,
    );

    expect(result.ok, isTrue);
    expect(result.records, hasLength(1));
    expect(result.records!.single.productId, 77);
  });
}
