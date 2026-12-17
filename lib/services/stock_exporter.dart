import 'dart:typed_data';

import '../models/product.dart';
import '../models/terminal.dart';
import 'xlsx_writer.dart';

/// Отчёт по остаткам: матрица «товар × терминал» плюс сводка.
///
/// Повторяет логику отчёта из приложения выгрузки, но по всем товарам
/// сразу, а не по одному: именно это нужно заказчику кодов.
class StockExporter {
  static Uint8List buildMatrix({
    required List<Product> products,
    required List<Terminal> terminals,
    required int? Function(int productId, Terminal terminal) countFor,
    required DateTime generatedAt,
    required int threshold,
  }) {
    final rows = <List<Object?>>[
      [
        'ID',
        'Товар',
        for (final t in terminals) t.name,
        'Всего',
        'Ниже порога',
      ],
    ];

    var lowCount = 0;

    for (final product in products) {
      var total = 0;
      var known = false;
      final cells = <Object?>[];

      for (final terminal in terminals) {
        final count = countFor(product.id, terminal);
        if (count == null) {
          cells.add('');
          continue;
        }
        cells.add(count);
        total += count;
        known = true;
      }

      final isLow = known && total < threshold;
      if (isLow) lowCount++;

      rows.add([
        product.id,
        product.name,
        ...cells,
        known ? total : '',
        isLow ? 'да' : '',
      ]);
    }

    final summary = <List<Object?>>[
      ['Отчёт по остаткам кодов ЧЗ'],
      ['Сформирован', _dateTime(generatedAt)],
      ['Терминалов', terminals.length],
      ['Товаров', products.length],
      ['Порог «пора заказывать»', 'меньше $threshold'],
      ['Товаров ниже порога', lowCount],
      [],
      ['Терминал', 'Адрес'],
      for (final t in terminals) [t.name, t.url],
    ];

    return XlsxWriter.build([
      XlsxSheet(
        'Сводка',
        summary,
        columnWidths: const [28, 42],
      ),
      XlsxSheet(
        'Остатки',
        rows,
        columnWidths: [
          8,
          46,
          for (var i = 0; i < terminals.length; i++) 14,
          12,
          14,
        ],
      ),
    ]);
  }

  static String _dateTime(DateTime dt) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(dt.day)}.${two(dt.month)}.${dt.year} '
        '${two(dt.hour)}:${two(dt.minute)}';
  }
}
