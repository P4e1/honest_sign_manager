import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/product.dart';
import 'package:honest_sign_manager/models/terminal.dart';
import 'package:honest_sign_manager/services/database_service.dart';

void main() {
  late Directory tmp;
  late DatabaseService db;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('monitor_db_');
    db = DatabaseService();
    await db.init(databasePath: '${tmp.path}/cache.db');
  });

  tearDown(() async {
    await db.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('терминалы мониторинга добавляются, меняются и удаляются', () async {
    final id = await db.insertTerminal(const Terminal(
      name: 'Весы 1',
      url: 'http://192.168.1.82:4001/api',
    ));

    var terminals = await db.getTerminals();
    expect(terminals, hasLength(1));
    expect(terminals.single.name, 'Весы 1');
    expect(terminals.single.isEnabled, isTrue);

    await db.updateTerminal(
        terminals.single.copyWith(dbId: id, isEnabled: false));
    terminals = await db.getTerminals();
    expect(terminals.single.isEnabled, isFalse);

    await db.deleteTerminal(id);
    expect(await db.getTerminals(), isEmpty);
  });

  test('снимок остатков сохраняется и читается', () async {
    const terminal = Terminal(
      dbId: 1,
      name: 'Весы 1',
      url: 'http://192.168.1.82:4001/api',
    );
    await db.saveSnapshot([
      const TerminalResult(
        terminal: terminal,
        cells: {
          77: CellValue.count(42),
          78: CellValue.failure('таймаут'),
        },
        requests: 2,
        elapsed: Duration(milliseconds: 100),
      ),
    ]);

    final snapshot = await db.loadSnapshot();
    expect(snapshot.isEmpty, isFalse);
    expect(snapshot.loadedAt, isNotNull);
    final cells = snapshot.cells[terminal.key]!;
    expect(cells[77]!.count, 42);
    expect(cells[78]!.ok, isFalse);
    expect(cells[78]!.error, 'таймаут');

    await db.clearSnapshot();
    expect((await db.loadSnapshot()).isEmpty, isTrue);
  });

  test('справочник товаров общий для выгрузки и мониторинга', () async {
    await db.replaceProducts(const [
      Product(id: 77, name: 'Колбаса Ливерная'),
      Product(id: 78, name: '#удалено#', isHidden: true),
    ]);

    final products = await db.getProducts();
    expect(products, hasLength(2));
    expect(products.firstWhere((p) => p.id == 77).name, 'Колбаса Ливерная');
    expect(products.firstWhere((p) => p.id == 78).isHidden, isTrue);
  });
}
