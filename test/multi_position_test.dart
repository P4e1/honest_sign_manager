import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/code_type.dart';
import 'package:honest_sign_manager/models/marking_code.dart';
import 'package:honest_sign_manager/models/product.dart';
import 'package:honest_sign_manager/models/terminal.dart';
import 'package:honest_sign_manager/models/upload_record.dart';
import 'package:honest_sign_manager/providers/upload_provider.dart';
import 'package:honest_sign_manager/services/database_service.dart';
import 'package:honest_sign_manager/services/excel_service.dart';
import 'package:honest_sign_manager/services/settings_service.dart';

class _FakeDb extends DatabaseService {
  final List<Product> _products;
  _FakeDb(this._products);

  final List<UploadRecord> saved = [];
  int _nextId = 1;

  @override
  Future<List<Product>> getProducts() async => _products;

  @override
  Future<void> replaceProducts(List<Product> products) async {}

  @override
  Future<List<Terminal>> getTerminals() async => const [];

  @override
  Future<List<DuplicateHit>> findLoadedDuplicates(
          String terminalKey, List<String> raws) async =>
      const [];

  @override
  Future<List<UploadRecord>> getRecordsByIds(Iterable<int> ids) async => const [];

  @override
  Future<int> saveUpload(UploadRecord record, List<MarkingCode> codes) async {
    saved.add(record);
    return _nextId++;
  }

  @override
  Future<void> markRecordSynced(String storeId) async {}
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
  @override
  Future<void> addRecentUrl(String url) async {}
}

/// Поднимает настоящий HTTP-сервер вместо терминала и складывает тела
/// принятых запросов uploadCodes.
Future<HttpServer> _startTerminal(List<Map<String, dynamic>> bodies) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    final raw = await utf8.decoder.bind(req).join();
    if (raw.isNotEmpty) {
      bodies.add(jsonDecode(raw) as Map<String, dynamic>);
    }
    req.response
      ..statusCode = 201
      ..headers.contentType = ContentType.json
      ..write('[]');
    await req.response.close();
  });
  return server;
}

Terminal _terminal(HttpServer server) =>
    Terminal(dbId: 1, name: 'Терминал', url: 'http://127.0.0.1:${server.port}/api');

void main() {
  group('Файл с общим заказом: разбор позиций', () {
    test('коды делятся на позиции по товару, порядок сохраняется', () async {
      final r = await ExcelService.readCodes('test/fixtures/order_multi.xlsx');

      expect(r.errors, isEmpty);
      expect(r.codes.length, 71);
      expect(r.positions.length, 10);

      expect(r.hasMultiplePositions, isTrue);
      expect(r.positions.first.name, 'Тушка куриная варено-копченая');
      expect(r.positions.first.idFromFile, '1127704506');
      expect(r.positions.first.gtin, '04697951542466');
      expect(r.positions.first.codes.length, 2);

      final karpaccio =
          r.positions.firstWhere((p) => p.name == 'Карпаччо из вырезки');
      expect(karpaccio.codes.length, 15);
      expect(karpaccio.idFromFile, '1129003446');

      // Все коды файла попали в позиции и не потерялись.
      final fromPositions =
          r.positions.expand((p) => p.codes).toList(growable: false);
      expect(fromPositions.length, r.codes.length);
      expect(fromPositions, r.codes);
      expect(r.positions.expand((p) => p.codes).toSet().length, 71);
    });

    test('обычная выгрузка 1С — одна позиция, поведение прежнее', () async {
      final r = await ExcelService.readCodes('test/fixtures/kolbaski.xlsx');

      expect(r.codes.length, 500);
      expect(r.positions.length, 1);
      expect(r.positions.single.codes.length, 500);
      expect(r.hasMultiplePositions, isFalse);
      expect(r.positions.single.name, r.productNameFromFile);
    });

    test('файл со структурой 01+91+92 — тоже одна позиция', () async {
      final r = await ExcelService.readCodes('test/fixtures/codes_91_92.xlsx');

      expect(r.codes.length, 652);
      expect(r.positions.length, 1);
      expect(r.structureSummary, {'01+21+91+92': 652});
    });
  });

  group('Цикл выгрузки по позициям', () {
    test('каждая позиция уходит на терминал отдельной записью истории',
        () async {
      final parsed = await ExcelService.readCodes('test/fixtures/order_multi.xlsx');
      final positions = parsed.positions;

      final bodies = <Map<String, dynamic>>[];
      final server = await _startTerminal(bodies);
      addTearDown(() => server.close(force: true));

      final db = _FakeDb([
        for (var i = 0; i < positions.length; i++)
          Product(id: 100 + i, name: positions[i].name),
      ]);
      final p = UploadProvider(db, _FakeSettings());
      await p.reloadProducts();
      p.terminals = [_terminal(server)];
      p.setSelectedTerminal(p.terminals.first);

      final error = await p.loadFile('test/fixtures/order_multi.xlsx', 'order.xlsx');
      expect(error, isNull);

      expect(p.cycleMode, isTrue);
      expect(p.cycleActive, isFalse);
      expect(p.canUpload, isFalse, reason: 'до запуска цикла выгрузка недоступна');
      expect(p.canStartCycle, isTrue);

      p.setCodeType(CodeType.weighted);
      p.startCycle();

      expect(p.cycleActive, isTrue);
      expect(p.cycleIndex, 0);
      expect(p.currentPosition!.name, positions.first.name);
      expect(p.selectedProduct!.id, 100,
          reason: 'первая позиция подставляется по наименованию');
      expect(p.codes.length, positions.first.codes.length);

      for (var i = 0; i < positions.length; i++) {
        expect(p.cycleIndex, i);
        expect(p.currentPosition!.name, positions[i].name);
        expect(p.selectedProduct?.id, 100 + i,
            reason: 'позиция №${i + 1} должна подставиться сама');
        expect(p.codes, positions[i].codes);

        final outcome = await p.upload();
        expect(outcome.success, isTrue, reason: outcome.message);

        final bulk = (bodies.last['bulk'] as List).cast<Map<String, dynamic>>();
        expect(bulk.length, positions[i].codes.length);
        expect(bulk.every((e) => e['productId'] == 100 + i), isTrue);
        expect(bulk.every((e) => e['type'] == 'WEIGHT'), isTrue);
      }

      // Каждая позиция — своя запись истории.
      expect(db.saved.length, positions.length);
      expect(db.saved.map((r) => r.productId).toList(),
          [for (var i = 0; i < positions.length; i++) 100 + i]);
      expect(db.saved.map((r) => r.codesCount).toList(),
          positions.map((p) => p.codes.length).toList());
      expect(bodies.length, positions.length);

      expect(p.cycleFinished, isTrue);
      expect(p.currentPosition, isNull);
      expect(p.canUpload, isFalse);

      p.finishCycle();
      expect(p.cycleActive, isFalse);
      expect(p.cycleIndex, 0);
      expect(p.parsed, isNull, reason: '«Завершить выгрузку» очищает файл');
      expect(p.fileName, isNull);
    });

    test('если позиции нет в справочнике — товар выбирается вручную', () async {
      final parsed = await ExcelService.readCodes('test/fixtures/order_multi.xlsx');
      final positions = parsed.positions;

      final bodies = <Map<String, dynamic>>[];
      final server = await _startTerminal(bodies);
      addTearDown(() => server.close(force: true));

      // В справочнике есть только первая позиция.
      final db = _FakeDb([Product(id: 100, name: positions.first.name)]);
      final p = UploadProvider(db, _FakeSettings());
      await p.reloadProducts();
      p.terminals = [_terminal(server)];
      p.setSelectedTerminal(p.terminals.first);
      await p.loadFile('test/fixtures/order_multi.xlsx', 'order.xlsx');

      p.setCodeType(CodeType.fixed);
      p.startCycle();
      expect(p.selectedProduct?.id, 100);

      final outcome = await p.upload();
      expect(outcome.success, isTrue, reason: outcome.message);

      // Следующая позиция: товара нет в справочнике — ждём ручной выбор.
      expect(p.cycleActive, isTrue);
      expect(p.cycleIndex, 1);
      expect(p.currentPosition!.name, positions[1].name);
      expect(p.selectedProduct, isNull);
      expect(p.canUpload, isFalse);

      p.setProduct(Product(id: 13, name: 'Колбаса'));
      expect(p.canUpload, isTrue);
    });

    test('ошибка терминала не сдвигает цикл', () async {
      final parsed = await ExcelService.readCodes('test/fixtures/order_multi.xlsx');

      // Сервер отвечает 500 — выгрузка не удалась.
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        await utf8.decoder.bind(req).join();
        req.response
          ..statusCode = 500
          ..headers.contentType = ContentType.json
          ..write('{"message":"terminal is broken"}');
        await req.response.close();
      });
      addTearDown(() => server.close(force: true));

      final db = _FakeDb([Product(id: 100, name: parsed.positions.first.name)]);
      final p = UploadProvider(db, _FakeSettings());
      await p.reloadProducts();
      p.terminals = [_terminal(server)];
      p.setSelectedTerminal(p.terminals.first);
      await p.loadFile('test/fixtures/order_multi.xlsx', 'order.xlsx');

      p.setCodeType(CodeType.weighted);
      p.startCycle();

      final outcome = await p.upload();
      expect(outcome.success, isFalse);
      expect(p.cycleIndex, 0, reason: 'позиция остаётся текущей');
      expect(p.currentPosition!.name, parsed.positions.first.name);
      expect(db.saved, isEmpty);
      expect(p.cycleFinished, isFalse);
    });
  });

  group('Файл с одной позицией — прежнее поведение', () {
    test('цикл не включается, после выгрузки файл сбрасывается', () async {
      final bodies = <Map<String, dynamic>>[];
      final server = await _startTerminal(bodies);
      addTearDown(() => server.close(force: true));

      final db = _FakeDb([Product(id: 13, name: 'Колбаски из печи')]);
      final p = UploadProvider(db, _FakeSettings());
      await p.reloadProducts();
      p.terminals = [_terminal(server)];
      p.setSelectedTerminal(p.terminals.first);

      await p.loadFile('test/fixtures/kolbaski.xlsx', 'kolbaski.xlsx');

      expect(p.cycleMode, isFalse);
      expect(p.canStartCycle, isFalse);
      expect(p.positions.length, 1);
      expect(p.selectedProduct?.id, 13);

      p.setCodeType(CodeType.weighted);
      expect(p.canUpload, isTrue);

      final outcome = await p.upload();
      expect(outcome.success, isTrue, reason: outcome.message);
      expect(db.saved.length, 1);
      expect(db.saved.single.codesCount, 500);
      expect(p.parsed, isNull, reason: 'после успешной выгрузки файл сбрасывается');
      expect(p.cycleActive, isFalse);
    });
  });
}
