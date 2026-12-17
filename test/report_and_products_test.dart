import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/product.dart';
import 'package:honest_sign_manager/models/terminal.dart';
import 'package:honest_sign_manager/services/excel_service.dart';
import 'package:honest_sign_manager/services/stock_exporter.dart';

void main() {
  group('Справочник товаров', () {
    test('читается из настоящего файла 1С', () async {
      final result = await ExcelService.readProducts('test/fixtures/products.xlsx');

      expect(result.products, isNotEmpty);
      // 9 товаров, из них 4 скрытых (#удалено#, #дубликат#)
      expect(result.products.length, 9);
      expect(result.products.where((p) => p.isHidden).length, 4);
      expect(result.errors, isEmpty);
    });

    test('скрытые товары помечаются по решётке в начале', () async {
      final result = await ExcelService.readProducts('test/fixtures/products.xlsx');
      for (final product in result.products) {
        expect(product.isHidden, product.name.startsWith('#'),
            reason: 'товар «${product.name}» размечен неверно');
      }
    });
  });

  group('Адрес терминала', () {
    test('ключ не зависит от /api и слэша', () {
      const a = Terminal(name: 'A', url: 'http://192.168.1.82:4001/api');
      const b = Terminal(name: 'B', url: 'http://192.168.1.82:4001/');
      const c = Terminal(name: 'C', url: '192.168.1.82:4001');

      expect(a.key, '192.168.1.82:4001');
      expect(b.key, a.key);
      expect(c.key, a.key);
    });

    test('разные порты дают разные ключи', () {
      const a = Terminal(name: 'A', url: 'http://192.168.1.82:4001/api');
      const b = Terminal(name: 'B', url: 'http://192.168.1.82:4002/api');
      expect(a.key, isNot(b.key));
    });
  });

  group('Отчёт по остаткам', () {
    test('матрица содержит все терминалы и итоги', () {
      const products = [
        Product(id: 1, name: 'Колбаса Ливерная'),
        Product(id: 2, name: 'Колбаски из печи'),
      ];
      const terminals = [
        Terminal(name: 'Весы 1', url: 'http://10.0.0.1:4001/api'),
        Terminal(name: 'Весы 2', url: 'http://10.0.0.2:4001/api'),
      ];

      final counts = <int, List<int>>{
        1: [500, 300],
        2: [50, 20],
      };

      int? countFor(int productId, Terminal terminal) {
        final index = terminals.indexWhere((t) => t.name == terminal.name);
        return counts[productId]![index];
      }

      final bytes = StockExporter.buildMatrix(
        products: products,
        terminals: terminals,
        countFor: countFor,
        generatedAt: DateTime(2026, 11, 4, 12, 0),
        threshold: 200,
      );

      // Файл — корректный xlsx
      final archive = ZipDecoder().decodeBytes(bytes);
      final names = archive.files.map((f) => f.name).toSet();
      expect(names, contains('xl/worksheets/sheet1.xml'));
      expect(names, contains('xl/worksheets/sheet2.xml'));

      final workbook = utf8.decode(
        archive.files.firstWhere((f) => f.name == 'xl/workbook.xml').content
            as List<int>,
      );
      expect(workbook, contains('Сводка'));
      expect(workbook, contains('Остатки'));

      // Товар 1: 500+300=800 — выше порога
      // Товар 2: 50+20=70 — ниже порога
      final sheet2 = utf8.decode(
        archive.files.firstWhere((f) => f.name == 'xl/worksheets/sheet2.xml')
            .content as List<int>,
      );
      expect(sheet2, contains('Колбаски из печи'));
      expect(sheet2, contains('800'));
      expect(sheet2, contains('70'));
      // Метка «ниже порога» стоит только у второго товара
      // Строки пишутся как inline-строки с сохранением пробелов
      expect('<t xml:space="preserve">да</t>'.allMatches(sheet2).length, 1);
    });

    test('отсутствующие данные не попадают в сумму как ноль', () {
      const products = [Product(id: 1, name: 'Товар')];
      const terminals = [
        Terminal(name: 'Весы 1', url: 'http://10.0.0.1:4001/api'),
        Terminal(name: 'Весы 2', url: 'http://10.0.0.2:4001/api'),
      ];

      // Первый терминал ответил, второй — нет
      int? countFor(int productId, Terminal terminal) =>
          terminal.name == 'Весы 1' ? 150 : null;

      final bytes = StockExporter.buildMatrix(
        products: products,
        terminals: terminals,
        countFor: countFor,
        generatedAt: DateTime(2026, 11, 4),
        threshold: 200,
      );

      final archive = ZipDecoder().decodeBytes(bytes);
      final sheet2 = utf8.decode(
        archive.files.firstWhere((f) => f.name == 'xl/worksheets/sheet2.xml')
            .content as List<int>,
      );

      // Всего = 150, а не 150+0
      expect(sheet2, contains('150'));
      expect(sheet2, contains('да'), reason: '150 < 200 — ниже порога');
    });
  });
}
