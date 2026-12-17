import 'dart:io';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/marking_code.dart';
import '../models/product.dart';
import '../models/terminal.dart';
import '../models/upload_record.dart';

/// Совпадение кода с уже загруженным (для проверки дублей).
class DuplicateHit {
  final String raw;
  final int recordId;
  const DuplicateHit(this.raw, this.recordId);
}

/// Локальный SQLite-кеш.
/// Может быть полностью удалён и пересоздан из файлового сервера.
class DatabaseService {
  /// Версия схемы локального кеша.
  static const schemaVersion = 4;

  /// Колонки `upload_records`, которые должны существовать в любой версии схемы.
  /// Порядок и DDL важны: по ним чинятся базы с прерванной миграцией.
  static const _recordColumns = <String, String>{
    'store_id': 'TEXT NOT NULL DEFAULT ""',
    'author': 'TEXT NOT NULL DEFAULT ""',
    'code_type': 'TEXT',
    'deleted_by': 'TEXT NOT NULL DEFAULT ""',
    'pending_record': 'INTEGER NOT NULL DEFAULT 0',
    'pending_tombstone': 'INTEGER NOT NULL DEFAULT 0',
  };

  late final Database _db;
  late final String path;

  /// [databasePath] нужен только тестам и восстановлению: в обычной работе
  /// путь берётся из профиля пользователя.
  Future<void> init({String? databasePath}) async {
    sqfliteFfiInit();
    path = databasePath ??
        p.join((await getApplicationSupportDirectory()).path, 'cache.db');
    await Directory(p.dirname(path)).create(recursive: true);

    try {
      _db = await _open();
    } on DatabaseException catch (e) {
      // Прерванная миграция или битый файл. Кеш полностью восстанавливается
      // из истории на шаре, поэтому файл уводим в сторону и строим заново,
      // а не оставляем приложение без базы.
      await _quarantine(e);
      _db = await _open();
    }

    // Страховка от миграции, которая не дошла до конца: user_version уже
    // поднялся, а колонка не добавилась (и наоборот).
    await _ensureSchema(_db);
  }

  Future<Database> _open() => databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: schemaVersion,
          onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON'),
          onCreate: _onCreate,
          onUpgrade: _onUpgrade,
        ),
      );

  /// Убирает неоткрывшийся файл кеша, чтобы следующий запуск создал чистый.
  Future<void> _quarantine(Object error) async {
    final stamp = DateTime.now()
        .toIso8601String()
        .replaceAll(RegExp(r'[:.]'), '-')
        .substring(0, 19);
    final broken = '$path.broken-$stamp';
    for (final suffix in const ['', '-wal', '-shm']) {
      final src = File('$path$suffix');
      if (!await src.exists()) continue;
      try {
        await src.rename('$broken$suffix');
      } catch (_) {
        // Файл занят (Windows любит держать его после неудачного open).
        // Кеш всё равно нечитаем, поэтому второй попытки rename достаточно,
        // чтобы удалить файл и дать собрать базу заново.
        try {
          await src.delete();
        } catch (_) {
          // Совсем не отдаёт — пусть openDatabase падает с исходной ошибкой.
        }
      }
    }
    stderr.writeln('Локальный кеш не открылся ($error). '
        'Файл сохранён рядом как $broken, кеш будет построен заново из истории.');
  }

  Future<void> _onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE products (
        id     INTEGER PRIMARY KEY,
        name   TEXT    NOT NULL,
        hidden INTEGER NOT NULL DEFAULT 0
      )''');

    await db.execute('''
      CREATE TABLE upload_records (
        id                INTEGER PRIMARY KEY AUTOINCREMENT,
        store_id          TEXT    NOT NULL UNIQUE,
        terminal_url      TEXT    NOT NULL,
        terminal_key      TEXT    NOT NULL,
        product_id        INTEGER NOT NULL,
        product_name      TEXT    NOT NULL,
        file_name         TEXT    NOT NULL,
        codes_count       INTEGER NOT NULL,
        http_status       INTEGER NOT NULL,
        status            TEXT    NOT NULL,
        uploaded_at       TEXT    NOT NULL,
        deleted_at        TEXT,
        author            TEXT    NOT NULL DEFAULT '',
        code_type         TEXT,
        deleted_by        TEXT    NOT NULL DEFAULT '',
        pending_record    INTEGER NOT NULL DEFAULT 0,
        pending_tombstone INTEGER NOT NULL DEFAULT 0
      )''');

    await db.execute('''
      CREATE TABLE codes (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        record_id    INTEGER NOT NULL REFERENCES upload_records(id) ON DELETE CASCADE,
        raw          TEXT    NOT NULL,
        base64       TEXT    NOT NULL,
        terminal_key TEXT    NOT NULL,
        type         TEXT,
        status       TEXT,
        created_at   TEXT
      )''');

    await db.execute(
        'CREATE INDEX idx_codes_terminal_raw ON codes(terminal_key, raw)');
    await db.execute('CREATE INDEX idx_codes_record ON codes(record_id)');
    await db.execute(
        'CREATE UNIQUE INDEX idx_records_store_id ON upload_records(store_id)');

    await _createMonitorTables(db);
  }

  /// Создаёт таблицы мониторинга, если их ещё нет (например, в старой базе).
  static Future<void> _createMonitorTables(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS terminals (
        id      INTEGER PRIMARY KEY AUTOINCREMENT,
        name    TEXT    NOT NULL,
        url     TEXT    NOT NULL UNIQUE,
        enabled INTEGER NOT NULL DEFAULT 1
      )''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS snapshot (
        product_id   INTEGER NOT NULL,
        terminal_key TEXT    NOT NULL,
        count        INTEGER,
        error        TEXT,
        loaded_at    TEXT    NOT NULL,
        PRIMARY KEY (product_id, terminal_key)
      )''');
  }

  Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    // ALTER TABLE в SQLite не идемпотентен: повторный запуск падает с
    // «duplicate column name» и база перестаёт открываться вовсе. Поэтому
    // перед каждой колонкой сверяемся с PRAGMA table_info, а не с номером версии.
    if (oldVersion < 2) {
      await _addColumn(
          db, 'upload_records', 'store_id', _recordColumns['store_id']!);
      await _addColumn(db, 'upload_records', 'author', _recordColumns['author']!);
      await _addColumn(db, 'upload_records', 'pending_record',
          _recordColumns['pending_record']!);
      await _addColumn(db, 'upload_records', 'pending_tombstone',
          _recordColumns['pending_tombstone']!);
    }
    if (oldVersion < 3) {
      // Тип товара, с которым коды ушли на терминал ('FIXED' / 'WEIGHT').
      await _addColumn(
          db, 'upload_records', 'code_type', _recordColumns['code_type']!);
    }
    if (oldVersion < 4) {
      // Кто удалил запись: имя компьютера.
      await _addColumn(
          db, 'upload_records', 'deleted_by', _recordColumns['deleted_by']!);
      // Функция «Изъятие» удалена: старые записи в этом статусе — удалённые.
      await db.update(
        'upload_records',
        {'status': RecordStatus.deleted},
        where: 'status = ?',
        whereArgs: ['Изъят'],
      );
      await _createMonitorTables(db);
    }
  }

  /// Доводит схему до актуальной независимо от `user_version`.
  ///
  /// Закрывает случай, когда миграция оборвалась посередине: колонка добавилась,
  /// а версия не поднялась, или наоборот. Работает и на свежей базе — там всё
  /// уже есть и запросы ничего не меняют.
  Future<void> _ensureSchema(Database db) async {
    for (final entry in _recordColumns.entries) {
      await _addColumn(db, 'upload_records', entry.key, entry.value);
    }
    await _addColumn(db, 'codes', 'type', 'TEXT');

    // Таблицы мониторинга должны быть и в старой базе после объединения.
    await _createMonitorTables(db);

    // «Изъятие» удалено из приложения — старый статус больше не поддерживаем.
    await db.update(
      'upload_records',
      {'status': RecordStatus.deleted},
      where: 'status = ?',
      whereArgs: ['Изъят'],
    );

    // Индексы могли не создаться, если onCreate прошёл, а миграция — нет.
    for (final sql in const [
      'CREATE INDEX IF NOT EXISTS idx_codes_terminal_raw ON codes(terminal_key, raw)',
      'CREATE INDEX IF NOT EXISTS idx_codes_record ON codes(record_id)',
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_records_store_id ON upload_records(store_id)',
    ]) {
      try {
        await db.execute(sql);
      } on DatabaseException catch (e) {
        // Дубль непустых store_id из очень старой базы: без индекса работать
        // можно, а открытие кеша из-за него ронять нельзя.
        stderr.writeln('Индекс не создан ($sql): $e');
      }
    }
  }

  /// Добавляет колонку, только если её действительно нет.
  static Future<void> _addColumn(
      DatabaseExecutor db, String table, String column, String ddl) async {
    final rows = await db.rawQuery('PRAGMA table_info($table)');
    if (rows.isEmpty) return; // таблицы нет — её создаст onCreate
    for (final row in rows) {
      if (row['name'] == column) return;
    }
    await db.execute('ALTER TABLE $table ADD COLUMN $column $ddl');
  }

  // ──────────────────────── ТОВАРЫ ────────────────────────

  Future<void> replaceProducts(List<Product> products) async {
    await _db.transaction((txn) async {
      await txn.delete('products');
      final batch = txn.batch();
      for (final product in products) {
        batch.insert('products', product.toMap(),
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
    });
  }

  Future<List<Product>> getProducts() async {
    final rows = await _db.query('products', orderBy: 'id');
    return rows.map(Product.fromMap).toList();
  }

  // ──────────────────────── ЗАПИСИ ────────────────────────

  /// Сохраняет запись и её коды; возвращает rowid.
  Future<int> saveUpload(UploadRecord record, List<MarkingCode> codes) {
    return _db.transaction((txn) async {
      final recordId = await txn.insert('upload_records', record.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace);
      final batch = txn.batch();
      for (final code in codes) {
        batch.insert('codes', code.toMap()..['record_id'] = recordId,
            conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      await batch.commit(noResult: true);
      return recordId;
    });
  }

  /// Вставляет записи из файлового сервера; пропускает уже существующие.
  Future<void> upsertFromStore(
      UploadRecord record, List<MarkingCode> codes) async {
    await _db.transaction((txn) async {
      final existing = await txn.query('upload_records',
          where: 'store_id = ?', whereArgs: [record.storeId]);
      if (existing.isNotEmpty) return;
      final recordId = await txn.insert('upload_records', record.toMap());
      final batch = txn.batch();
      for (final code in codes) {
        batch.insert('codes', code.toMap()..['record_id'] = recordId,
            conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      await batch.commit(noResult: true);
    });
  }

  Future<List<UploadRecord>> getRecords() async {
    final rows =
        await _db.query('upload_records', orderBy: 'uploaded_at DESC');
    return rows.map(UploadRecord.fromMap).toList();
  }

  Future<List<UploadRecord>> getRecordsByIds(Iterable<int> ids) async {
    final list = ids.toList();
    if (list.isEmpty) return [];
    final ph = List.filled(list.length, '?').join(',');
    final rows = await _db.query('upload_records',
        where: 'id IN ($ph)', whereArgs: list);
    return rows.map(UploadRecord.fromMap).toList();
  }

  Future<Set<String>> getAllStoreIds() async {
    final rows =
        await _db.query('upload_records', columns: ['store_id']);
    return rows.map((r) => r['store_id'] as String).toSet();
  }

  /// Помечает запись удалённой и запоминает компьютер, с которого удалили.
  Future<void> markRecordDeleted(int recordId,
      {bool pendingTombstone = false, String? deletedBy}) async {
    final machine = (deletedBy == null || deletedBy.trim().isEmpty)
        ? Platform.localHostname
        : deletedBy.trim();
    await _db.update(
      'upload_records',
      {
        'status': RecordStatus.deleted,
        'deleted_at': DateTime.now().toIso8601String(),
        'deleted_by': machine,
        'pending_tombstone': pendingTombstone ? 1 : 0,
      },
      where: 'id = ?',
      whereArgs: [recordId],
    );
  }

  Future<void> markTombstoneSynced(String storeId) async {
    await _db.update(
      'upload_records',
      {'pending_tombstone': 0},
      where: 'store_id = ?',
      whereArgs: [storeId],
    );
  }

  Future<void> markRecordSynced(String storeId) async {
    await _db.update(
      'upload_records',
      {'pending_record': 0},
      where: 'store_id = ?',
      whereArgs: [storeId],
    );
  }

  /// Все записи, не сохранённые на шару.
  Future<List<UploadRecord>> getPendingRecords() async {
    final rows = await _db.query('upload_records',
        where: 'pending_record = 1');
    return rows.map(UploadRecord.fromMap).toList();
  }

  /// Все надгробия, не доставленные на шару.
  Future<List<UploadRecord>> getPendingTombstones() async {
    final rows = await _db.query('upload_records',
        where: 'pending_tombstone = 1');
    return rows.map(UploadRecord.fromMap).toList();
  }

  // ──────────────────────── КОДЫ ────────────────────────

  /// Удаляет коды из локального кеша (после удаления с терминала).
  Future<void> deleteCodesByIds(List<int> ids) async {
    if (ids.isEmpty) return;
    const chunk = 400;
    for (var i = 0; i < ids.length; i += chunk) {
      final part =
          ids.sublist(i, (i + chunk < ids.length) ? i + chunk : ids.length);
      final ph = List.filled(part.length, '?').join(',');
      await _db.delete('codes', where: 'id IN ($ph)', whereArgs: part);
    }
  }

  /// Обновляет число кодов в записи после частичного удаления.
  Future<void> updateRecordCodesCount(int recordId, int codesCount) async {
    await _db.update(
      'upload_records',
      {'codes_count': codesCount},
      where: 'id = ?',
      whereArgs: [recordId],
    );
  }

  Future<List<MarkingCode>> getCodes(int recordId) async {
    final rows = await _db.query('codes',
        where: 'record_id = ?', whereArgs: [recordId], orderBy: 'id');
    return rows.map(MarkingCode.fromMap).toList();
  }

  Future<MarkingCode?> getCodeByRecordAndRaw(
      int recordId, String raw) async {
    final rows = await _db.query('codes',
        where: 'record_id = ? AND raw = ?', whereArgs: [recordId, raw]);
    return rows.isEmpty ? null : MarkingCode.fromMap(rows.first);
  }

  /// Ищет коды, уже загруженные на [terminalKey] со статусом «Загружено».
  Future<List<DuplicateHit>> findLoadedDuplicates(
      String terminalKey, List<String> raws) async {
    final hits = <DuplicateHit>[];
    const chunkSize = 500;
    for (var i = 0; i < raws.length; i += chunkSize) {
      final part = raws.sublist(
          i, (i + chunkSize < raws.length) ? i + chunkSize : raws.length);
      final ph = List.filled(part.length, '?').join(',');
      final rows = await _db.rawQuery('''
        SELECT c.raw, c.record_id
        FROM codes c
        JOIN upload_records r ON r.id = c.record_id
        WHERE c.terminal_key = ?
          AND r.status = ?
          AND c.raw IN ($ph)
      ''', [terminalKey, RecordStatus.loaded, ...part]);
      for (final row in rows) {
        hits.add(
            DuplicateHit(row['raw'] as String, row['record_id'] as int));
      }
    }
    return hits;
  }

  Future<UploadRecord?> getRecordByStoreId(String storeId) async {
    final rows = await _db.query('upload_records',
        where: 'store_id = ?', whereArgs: [storeId]);
    return rows.isEmpty ? null : UploadRecord.fromMap(rows.first);
  }

  Future<void> markRecordDeletedByStoreId(
    String storeId, {
    String? deletedBy,
    DateTime? deletedAt,
  }) async {
    final machine = deletedBy?.trim() ?? '';
    await _db.update(
      'upload_records',
      {
        'status': RecordStatus.deleted,
        'deleted_at': (deletedAt ?? DateTime.now()).toIso8601String(),
        'deleted_by': machine,
        'pending_tombstone': 0,
      },
      where: 'store_id = ?',
      whereArgs: [storeId],
    );
  }


  // ─────────────────────────── ТЕРМИНАЛЫ МОНИТОРИНГА ───────────────────────────

  Future<List<Terminal>> getTerminals() async {
    final rows = await _db.query('terminals', orderBy: 'id');
    return rows.map(Terminal.fromMap).toList();
  }

  Future<int> insertTerminal(Terminal terminal) =>
      _db.insert('terminals', terminal.toMap()..remove('id'));

  Future<void> updateTerminal(Terminal terminal) async {
    await _db.update(
      'terminals',
      terminal.toMap()..remove('id'),
      where: 'id = ?',
      whereArgs: [terminal.dbId],
    );
  }

  Future<void> deleteTerminal(int id) async {
    await _db.delete('terminals', where: 'id = ?', whereArgs: [id]);
  }

  // ─────────────────────────── СНИМОК ОСТАТКОВ ───────────────────────────

  /// Сохраняет результаты опроса, заменяя прошлые значения по тем же парам.
  Future<void> saveSnapshot(List<TerminalResult> results) async {
    final now = DateTime.now().toIso8601String();
    await _db.transaction((txn) async {
      await txn.delete('snapshot');
      final batch = txn.batch();
      for (final result in results) {
        for (final entry in result.cells.entries) {
          batch.insert('snapshot', {
            'product_id': entry.key,
            'terminal_key': result.terminal.key,
            'count': entry.value.count,
            'error': entry.value.error,
            'loaded_at': now,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }
      await batch.commit(noResult: true);
    });
  }

  /// Последний сохранённый снимок: terminalKey → (productId → ячейка).
  Future<SnapshotData> loadSnapshot() async {
    final rows = await _db.query('snapshot');
    final data = <String, Map<int, CellValue>>{};
    DateTime? loadedAt;

    for (final row in rows) {
      final key = row['terminal_key'] as String;
      final productId = row['product_id'] as int;
      final count = row['count'] as int?;
      final error = row['error'] as String?;

      data.putIfAbsent(key, () => {})[productId] =
          count != null ? CellValue.count(count) : CellValue.failure(error);

      final at = DateTime.tryParse((row['loaded_at'] ?? '') as String);
      if (at != null && (loadedAt == null || at.isAfter(loadedAt))) {
        loadedAt = at;
      }
    }

    return SnapshotData(cells: data, loadedAt: loadedAt);
  }

  Future<void> clearSnapshot() => _db.delete('snapshot');

  Future<void> close() => _db.close();
}


/// Снимок остатков, сохранённый между запусками мониторинга.
class SnapshotData {
  final Map<String, Map<int, CellValue>> cells;
  final DateTime? loadedAt;

  const SnapshotData({required this.cells, this.loadedAt});

  bool get isEmpty => cells.isEmpty;
}
