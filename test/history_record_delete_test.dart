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

List<MarkingCode> _codes(String rawPrefix) => [
      for (var i = 1; i <= 3; i++)
        MarkingCode(
          recordId: 0,
          raw: '$rawPrefix-$i',
          base64: base64Encode(utf8.encode('$rawPrefix-$i')),
          terminalKey: '127.0.0.1:4001',
        ),
    ];

void main() {
  late Directory tmp;
  late DatabaseService db;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('history_record_delete_');
    db = DatabaseService();
    await db.init(databasePath: '${tmp.path}/cache.db');
  });

  tearDown(() async {
    await db.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('удаляет коды у нескольких выбранных записей и ставит надгробия',
      () async {
    final requests = <Map<String, dynamic>>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      requests.add(
          jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>);
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write('{}');
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));

    final url = 'http://127.0.0.1:${server.port}/api';
    final storeRoot = Directory('${tmp.path}/store_root')..createSync();
    await db.saveUpload(_record('20261110-100000-aaaa', url), _codes('a'));
    await db.saveUpload(_record('20261110-100000-bbbb', url), _codes('b'));

    final records = await db.getRecords();
    final provider = HistoryProvider(db, _FakeSettings(storeRoot.path));

    final error = await provider.deleteCodesOfRecords(records);

    expect(error, isNull);
    expect(requests, hasLength(2),
        reason: 'по одному запросу на каждую выбранную запись');
    expect(requests[0]['codes'], hasLength(3));
    expect(requests[1]['codes'], hasLength(3));

    final after = await db.getRecords();
    expect(after.every((r) => r.status == RecordStatus.deleted), isTrue);
    for (final r in after) {
      expect(r.deletedBy, Platform.localHostname);
      final tombstone =
          File('${storeRoot.path}/store/tombstones/${r.storeId}.json');
      expect(tombstone.existsSync(), isTrue,
          reason: 'надгробие должно уйти на шару');
    }
  });

  test('среди выбранных только удалённые — запросов к терминалу нет', () async {
    const url = 'http://127.0.0.1:1/api';
    await db.saveUpload(_record('20261110-100000-cccc', url), _codes('c'));
    final record = (await db.getRecords()).single;
    await db.markRecordDeleted(record.id!, pendingTombstone: false);

    final provider = HistoryProvider(db, _FakeSettings(''));
    final deleted = (await db.getRecords()).single;

    final error = await provider.deleteCodesOfRecords([deleted]);

    expect(error, isNotNull);
    expect(error, contains('нет записей со статусом'));
  });

  test('ошибка терминала — запись и коды остаются на месте', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      req.response
        ..statusCode = 500
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'statusCode': 500, 'message': 'terminal is broken'}));
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));

    final url = 'http://127.0.0.1:${server.port}/api';
    final id = await db.saveUpload(
        _record('20261110-100000-dddd', url), _codes('d'));
    final record = (await db.getRecords()).single;

    final provider = HistoryProvider(db, _FakeSettings(''));
    final error = await provider.deleteCodesOfRecords([record]);

    expect(error, isNotNull);
    expect(error, contains('500'));
    expect(await db.getCodes(id), hasLength(3));
    final after = (await db.getRecords()).single;
    expect(after.status, RecordStatus.loaded);
    expect(after.codesCount, 3);
    expect(after.deletedBy, isEmpty);
  });
}
