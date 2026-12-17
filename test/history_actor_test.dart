import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/marking_code.dart';
import 'package:honest_sign_manager/models/upload_record.dart';
import 'package:honest_sign_manager/providers/history_provider.dart';
import 'package:honest_sign_manager/services/database_service.dart';
import 'package:honest_sign_manager/services/settings_service.dart';
import 'package:honest_sign_manager/services/shared_store.dart';
import 'package:honest_sign_manager/services/sync_service.dart';

class _FakeSettings extends SettingsService {
  @override
  String get token => 'test-token';
  @override
  String get storePath => '';
  @override
  List<String> get recentUrls => const [];
  @override
  int get batchSize => 1000;
  @override
  int get threshold => 200;
  @override
  int get concurrency => 8;
}

UploadRecord _record(String storeId) => UploadRecord(
      storeId: storeId,
      terminalUrl: 'http://192.168.1.82:4001/api',
      terminalKey: '192.168.1.82:4001',
      productId: 13,
      productName: 'Колбаски',
      fileName: 'codes.xlsx',
      codesCount: 2,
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
        terminalKey: '192.168.1.82:4001',
      ),
      MarkingCode(
        recordId: 0,
        raw: 'raw-2',
        base64: 'YjY0LTI=',
        terminalKey: '192.168.1.82:4001',
      ),
    ];

Future<int> _seed(DatabaseService db, [String storeId = '20261110-100000-aaaa']) =>
    db.saveUpload(_record(storeId), _codes());

void main() {
  late Directory tmp;
  late DatabaseService db;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('history_actor_');
    db = DatabaseService();
    await db.init(databasePath: '${tmp.path}/cache.db');
  });

  tearDown(() async {
    await db.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('автор выгрузки сохраняется и читается из записи', () async {
    final id = await _seed(db);
    final record = (await db.getRecords()).firstWhere((r) => r.id == id);
    expect(record.author, 'PC-UPLOAD');
  });

  test('удаление записи запоминает компьютер, с которого удалили', () async {
    final id = await _seed(db);
    await db.markRecordDeleted(id, pendingTombstone: true);
    final record = (await db.getRecords()).single;
    expect(record.status, RecordStatus.deleted);
    expect(record.deletedBy, Platform.localHostname);
    expect(record.deletedBy, isNotEmpty);
  });

  test('удаление по storeId берёт компьютер из надгробия', () async {
    final id = await _seed(db);
    await db.markRecordDeletedByStoreId(
      '20261110-100000-aaaa',
      deletedBy: 'PC-7',
      deletedAt: DateTime(2026, 11, 11, 12, 30),
    );
    final record = (await db.getRecords()).firstWhere((r) => r.id == id);
    expect(record.status, RecordStatus.deleted);
    expect(record.deletedBy, 'PC-7');
    expect(record.deletedAt, DateTime(2026, 11, 11, 12, 30));
  });

  test('SyncService переносит компьютер удаления из надгробия', () async {
    const storeId = '20261110-100000-aaaa';
    await _seed(db, storeId);

    final storeRoot = Directory.systemTemp.createTempSync('store_actor_');
    addTearDown(() => storeRoot.deleteSync(recursive: true));
    final tombDir = Directory('${storeRoot.path}/store/tombstones')
      ..createSync(recursive: true);
    File('${tombDir.path}/$storeId.json').writeAsStringSync(jsonEncode({
      'storeId': storeId,
      'deletedAt': '2026-11-11T12:30:00.000',
      'machine': 'PC-OTHER',
    }));

    final result = await SyncService(db, SharedStore(storeRoot.path)).sync();
    expect(result.tombstoned, 1);

    final record = (await db.getRecords()).single;
    expect(record.status, RecordStatus.deleted);
    expect(record.deletedBy, 'PC-OTHER',
        reason: 'должен сохраниться компьютер того, кто удалил');
    expect(record.deletedAt, DateTime.parse('2026-11-11T12:30:00.000'));
  });

  test('SharedStore читает и пишет имя компьютера в надгробии', () async {
    final root = Directory.systemTemp.createTempSync('store_tomb_');
    addTearDown(() => root.deleteSync(recursive: true));

    final store = SharedStore(root.path);
    await store.writeTombstone('20261110-100000-aaaa', machine: 'PC-WRITER');
    final tombstones = await store.readTombstones();

    expect(tombstones, hasLength(1));
    expect(tombstones.single.storeId, '20261110-100000-aaaa');
    expect(tombstones.single.machine, 'PC-WRITER');
    expect(tombstones.single.deletedAt, isNotNull);
  });

  test('поиск истории находит запись по компьютеру удаления', () async {
    final id = await _seed(db);
    await db.markRecordDeleted(id, deletedBy: 'PC-42');
    final provider = HistoryProvider(db, _FakeSettings());
    await provider.load();

    provider.setSearch('PC-42');
    expect(provider.records, hasLength(1));
    expect(provider.records.single.id, id);

    provider.setSearch('PC-UPLOAD');
    expect(provider.records, hasLength(1),
        reason: 'поиск должен работать и по компьютеру выгрузки');
  });
}
