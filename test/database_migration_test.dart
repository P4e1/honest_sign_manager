import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:honest_sign_manager/models/upload_record.dart';
import 'package:honest_sign_manager/services/database_service.dart';

/// Схема версии 1 — до появления store_id, author, code_type и pending-флагов.
const _legacyV1 = '''
  CREATE TABLE products (
    id     INTEGER PRIMARY KEY,
    name   TEXT    NOT NULL,
    hidden INTEGER NOT NULL DEFAULT 0
  );
  CREATE TABLE upload_records (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    terminal_url TEXT   NOT NULL,
    terminal_key TEXT   NOT NULL,
    product_id   INTEGER NOT NULL,
    product_name TEXT   NOT NULL,
    file_name    TEXT   NOT NULL,
    codes_count  INTEGER NOT NULL,
    http_status  INTEGER NOT NULL,
    status       TEXT   NOT NULL,
    uploaded_at  TEXT   NOT NULL,
    deleted_at   TEXT
  );
  CREATE TABLE codes (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    record_id    INTEGER NOT NULL REFERENCES upload_records(id) ON DELETE CASCADE,
    raw          TEXT    NOT NULL,
    base64       TEXT    NOT NULL,
    terminal_key TEXT    NOT NULL,
    status       TEXT,
    created_at   TEXT
  );
''';

Future<void> _insertLegacyRecord(Database db, String fileName) async {
  await db.insert('upload_records', {
    'terminal_url': 'http://192.168.2.11:8080',
    'terminal_key': 'terminal-1',
    'product_id': 13,
    'product_name': 'Колбаски',
    'file_name': fileName,
    'codes_count': 10,
    'http_status': 200,
    'status': 'loaded',
    'uploaded_at': '2026-11-01T10:00:00.000',
  });
}

Future<Set<String>> _columns(Database db, String table) async {
  final rows = await db.rawQuery('PRAGMA table_info($table)');
  return {for (final r in rows) r['name'] as String};
}

void main() {
  sqfliteFfiInit();

  late Directory tmp;
  late String dbPath;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('db_migration_');
    dbPath = '${tmp.path}/cache.db';
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  /// База версии 2, в которой колонка code_type уже есть.
  ///
  /// Ровно это состояние ловилось на Windows: миграция добавила колонку, но
  /// версия не поднялась (приложение закрыли посреди апгрейда). Следующий
  /// запуск пытался добавить code_type ещё раз и падал с
  /// «duplicate column name: code_type», после чего кеш не открывался вообще.
  Future<void> prepareV2WithCodeType() async {
    final db = await databaseFactoryFfi.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 2,
        onCreate: (db, _) async {
          for (final sql in _legacyV1.split(';')) {
            if (sql.trim().isEmpty) continue;
            await db.execute(sql);
          }
          await db.execute(
              'ALTER TABLE upload_records ADD COLUMN store_id TEXT NOT NULL DEFAULT ""');
          await db.execute('ALTER TABLE upload_records ADD COLUMN code_type TEXT');
          await db.execute(
              'ALTER TABLE upload_records ADD COLUMN author TEXT NOT NULL DEFAULT ""');
          await db.execute(
              'ALTER TABLE upload_records ADD COLUMN pending_record INTEGER NOT NULL DEFAULT 0');
          await db.execute(
              'ALTER TABLE upload_records ADD COLUMN pending_tombstone INTEGER NOT NULL DEFAULT 0');
          await _insertLegacyRecord(db, 'already_migrated.xlsx');
        },
      ),
    );
    await db.close();
  }

  test('колонка code_type уже есть — база всё равно открывается', () async {
    await prepareV2WithCodeType();

    final service = DatabaseService();
    await service.init(databasePath: dbPath);
    addTearDown(service.close);

    // Данные, а не только схема: кеш не должен пересоздаваться.
    final records = await service.getRecords();
    expect(records, hasLength(1));
    expect(records.single.fileName, 'already_migrated.xlsx');

    final raw = await databaseFactoryFfi.openDatabase(dbPath);
    addTearDown(raw.close);
    expect(await _columns(raw, 'upload_records'), contains('code_type'));
    final version =
        (await raw.rawQuery('PRAGMA user_version')).first.values.first as int;
    expect(version, DatabaseService.schemaVersion);
  });

  test('старая база версии 1 получает все колонки', () async {
    final legacy = await databaseFactoryFfi.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) async {
          for (final sql in _legacyV1.split(';')) {
            if (sql.trim().isEmpty) continue;
            await db.execute(sql);
          }
          await _insertLegacyRecord(db, 'old.xlsx');
        },
      ),
    );
    await legacy.close();

    final service = DatabaseService();
    await service.init(databasePath: dbPath);
    addTearDown(service.close);

    expect(await service.getRecords(), hasLength(1));

    final raw = await databaseFactoryFfi.openDatabase(dbPath);
    addTearDown(raw.close);
    expect(
      await _columns(raw, 'upload_records'),
      containsAll(<String>[
        'store_id',
        'author',
        'code_type',
        'deleted_by',
        'pending_record',
        'pending_tombstone',
      ]),
    );
  });

  test('запись с типом товара переживает миграцию', () async {
    await prepareV2WithCodeType();
    final raw = await databaseFactoryFfi.openDatabase(dbPath);
    await raw.update('upload_records', {'code_type': 'WEIGHT'},
        where: 'file_name = ?', whereArgs: ['already_migrated.xlsx']);
    await raw.close();

    final service = DatabaseService();
    await service.init(databasePath: dbPath);
    addTearDown(service.close);

    final records = await service.getRecords();
    expect(records.single.codeType, 'WEIGHT');
  });

  test('повторный запуск на уже поднятой базе ничего не ломает', () async {
    await prepareV2WithCodeType();

    final first = DatabaseService();
    await first.init(databasePath: dbPath);
    await first.close();

    final second = DatabaseService();
    await second.init(databasePath: dbPath);
    addTearDown(second.close);

    expect(await second.getRecords(), hasLength(1));
  });

  test('нечитаемый файл кеша уводится в сторону, приложение стартует', () async {
    File(dbPath).writeAsStringSync('не база данных');

    final service = DatabaseService();
    await service.init(databasePath: dbPath);
    addTearDown(service.close);

    expect(await service.getRecords(), isEmpty);

    final backups = tmp
        .listSync()
        .map((e) => e.path.split(Platform.pathSeparator).last)
        .where((name) => name.contains('cache.db.broken-'))
        .toList();
    expect(backups, isNotEmpty, reason: 'испорченный файл должен сохраниться');
  });

  test('старая база получает таблицы мониторинга и теряет статус «Изъят»', () async {
    final legacy = await databaseFactoryFfi.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) async {
          for (final sql in _legacyV1.split(';')) {
            if (sql.trim().isEmpty) continue;
            await db.execute(sql);
          }
          await _insertLegacyRecord(db, 'withdrawn.xlsx');
          await db.update('upload_records', {'status': 'Изъят'});
        },
      ),
    );
    await legacy.close();

    final service = DatabaseService();
    await service.init(databasePath: dbPath);
    addTearDown(service.close);

    final record = (await service.getRecords()).single;
    expect(record.status, RecordStatus.deleted,
        reason: 'функция изъятия удалена, старые записи считаем удалёнными');

    // Таблицы мониторинга создаются в старой базе.
    expect(await service.getTerminals(), isEmpty);
    expect((await service.loadSnapshot()).isEmpty, isTrue);

    final raw = await databaseFactoryFfi.openDatabase(dbPath);
    addTearDown(raw.close);
    expect(await _columns(raw, 'upload_records'), contains('deleted_by'));
    final tables = await raw.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table'");
    final names = tables.map((r) => r['name'] as String).toSet();
    expect(names, containsAll(['terminals', 'snapshot']));
  });
}
