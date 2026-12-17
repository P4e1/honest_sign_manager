import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/marking_code.dart';
import 'package:honest_sign_manager/models/upload_record.dart';
import 'package:honest_sign_manager/providers/history_provider.dart';
import 'package:honest_sign_manager/services/database_service.dart';
import 'package:honest_sign_manager/services/settings_service.dart';

class _FakeSettings extends SettingsService {
  _FakeSettings(this._storePath);
  final String _storePath;

  @override
  String get token => 'test-token';
  @override
  String get storePath => _storePath;
  @override
  List<String> get recentUrls => const [];
  @override
  int get batchSize => 1000;
  @override
  int get threshold => 200;
  @override
  int get concurrency => 8;
}

UploadRecord _record(String storeId, String url) => UploadRecord(
      storeId: storeId,
      terminalUrl: url,
      terminalKey: '127.0.0.1:4001',
      productId: 13,
      productName: 'Колбаски',
      fileName: 'codes.xlsx',
      codesCount: 3,
      httpStatus: 201,
      status: RecordStatus.loaded,
      uploadedAt: DateTime(2026, 11, 10, 10),
      author: 'PC-UPLOAD',
    );

List<MarkingCode> _codes() => const [
      MarkingCode(
        recordId: 0,
        raw: 'raw-1',
        base64: 'YjY0LTE=',
        terminalKey: '127.0.0.1:4001',
      ),
      MarkingCode(
        recordId: 0,
        raw: 'raw-2',
        base64: 'YjY0LTI=',
        terminalKey: '127.0.0.1:4001',
      ),
      MarkingCode(
        recordId: 0,
        raw: 'raw-3',
        base64: 'YjY0LTM=',
        terminalKey: '127.0.0.1:4001',
      ),
    ];

void main() {
  late Directory tmp;
  late DatabaseService db;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('delete_selected_');
    db = DatabaseService();
    await db.init(databasePath: '${tmp.path}/cache.db');
  });

  tearDown(() async {
    await db.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('выбранные коды уходят на терминал, остальные остаются', () async {
    final requests = <Map<String, dynamic>>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final raw = await utf8.decoder.bind(req).join();
      requests.add(jsonDecode(raw) as Map<String, dynamic>);
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write('{}');
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));

    final url = 'http://127.0.0.1:${server.port}/api';
    final storeRoot = Directory('${tmp.path}/store_root')..createSync();
    final id = await db.saveUpload(_record('20261110-100000-bbbb', url), _codes());

    final codes = await db.getCodes(id);
    final provider = HistoryProvider(db, _FakeSettings(storeRoot.path));
    final record = (await db.getRecords()).single;

    // Выбираем первый и третий код (как после выделения Shift).
    final error = await provider.deleteSelectedCodes(
        record, [codes[0], codes[2]]);

    expect(error, isNull);
    expect(requests, hasLength(1));
    expect(requests.single['codes'], ['YjY0LTE=', 'YjY0LTM='],
        reason: 'на терминал должны уйти только выбранные коды');

    final remaining = await db.getCodes(id);
    expect(remaining.map((c) => c.raw), ['raw-2']);

    final updated = (await db.getRecords()).single;
    expect(updated.status, RecordStatus.loaded,
        reason: 'после частичного удаления запись ещё загружена');
    expect(updated.codesCount, 1);

    // Теперь удаляем последний оставшийся код — запись становится удалённой.
    final error2 = await provider.deleteSelectedCodes(updated, remaining);
    expect(error2, isNull);

    final deleted = (await db.getRecords()).single;
    expect(deleted.status, RecordStatus.deleted);
    expect(deleted.deletedBy, Platform.localHostname);

    final tombstone =
        File('${storeRoot.path}/store/tombstones/${deleted.storeId}.json');
    expect(tombstone.existsSync(), isTrue,
        reason: 'надгробие должно уйти на шару');
    final tombJson =
        jsonDecode(tombstone.readAsStringSync()) as Map<String, dynamic>;
    expect(tombJson['machine'], Platform.localHostname);
  });

  test('ошибка терминала — запись и коды остаются на месте', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      req.response
        ..statusCode = 500
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'statusCode': 500,
          'message': 'terminal is broken',
        }));
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));

    final url = 'http://127.0.0.1:${server.port}/api';
    final id = await db.saveUpload(
        _record('20261110-100000-cccc', url), _codes());

    final codes = await db.getCodes(id);
    final provider = HistoryProvider(db, _FakeSettings(''));
    final record = (await db.getRecords()).single;

    final error = await provider.deleteSelectedCodes(record, [codes[0]]);

    expect(error, isNotNull);
    expect(error, contains('500'));
    expect((await db.getCodes(id)), hasLength(3));
    final after = (await db.getRecords()).single;
    expect(after.status, RecordStatus.loaded);
    expect(after.codesCount, 3);
    expect(after.deletedBy, isEmpty);
  });
}
