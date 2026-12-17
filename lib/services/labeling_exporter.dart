import 'dart:typed_data';

import '../models/labeling_record.dart';
import '../models/product.dart';
import '../models/stock_period.dart';
import '../models/terminal.dart';
import 'xlsx_writer.dart';

/// Отчёт о нанесении кодов ЧЗ по одному товару на одном терминале.
///
/// Логика взята из приложения выгрузки, но с одним отличием: там
/// в сводке была строка «свободные минус незапечатанные», потому что
/// приложение знало, сколько кодов оно само загрузило. Монитор кодов
/// не загружает, поэтому вместо этой проверки он пишет пояснение —
/// иначе расхождение показывало бы ерунду.
class LabelingExporter {
  static Uint8List buildReport({
    required Product product,
    required Terminal terminal,
    required int freeCount,
    required List<LabelingRecord> labeling,
    required StockPeriod period,
    required DateTime generatedAt,
  }) {
    final printed = labeling.where((r) => r.isPrinted).toList();
    final cancelled = labeling.where((r) => r.isCancelled).toList();
    final locked = labeling.where((r) => r.isLocked).toList();

    return XlsxWriter.build([
      _summary(
        product: product,
        terminal: terminal,
        freeCount: freeCount,
        printed: printed.length,
        cancelled: cancelled.length,
        locked: locked.length,
        period: period,
        generatedAt: generatedAt,
      ),
      _codesSheet(
        title: 'Напечатаны',
        note: 'Статус Ready — коды нанесены на товар',
        codes: printed,
      ),
      _codesSheet(
        title: 'Отменены',
        note: 'Статус Cancelled — печать отменена',
        codes: cancelled,
      ),
      _codesSheet(
        title: 'В обработке',
        note: 'Статус Locked — запись ещё обрабатывается станцией',
        codes: locked,
      ),
    ]);
  }

  static XlsxSheet _summary({
    required Product product,
    required Terminal terminal,
    required int freeCount,
    required int printed,
    required int cancelled,
    required int locked,
    required StockPeriod period,
    required DateTime generatedAt,
  }) {
    final rows = <List<Object?>>[
      ['Отчёт о нанесении кодов Честный Знак'],
      [],
      ['Товар', '${product.id} — ${product.name}'],
      ['Терминал', terminal.name],
      ['Адрес', terminal.url],
      ['Период', period.label],
      ['Сформирован', _dateTime(generatedAt)],
      [],
      ['Показатель', 'Значение', 'Пояснение'],
      [
        'Свободных кодов (NEW)',
        freeCount,
        'Остаток на терминале, доступен для нанесения',
      ],
      ['Напечатано (Ready)', printed, 'Коды реально нанесены'],
      ['Отменено (Cancelled)', cancelled, 'Печать отменена'],
      [
        'В обработке (Locked)',
        locked,
        'Запись ещё обрабатывается станцией',
      ],
      [],
      ['Всего записей за период', printed + cancelled + locked],
      [],
      [
        'Примечание',
        'Монитор не загружает коды на терминалы, поэтому проверка '
            '«свободные минус незапечатанные» здесь не считается. '
            'Для такой сверки используйте приложение выгрузки.',
      ],
    ];

    return XlsxSheet('Сводка', rows, columnWidths: const [30, 40, 52]);
  }

  static XlsxSheet _codesSheet({
    required String title,
    required String note,
    required List<LabelingRecord> codes,
  }) {
    final rows = <List<Object?>>[
      [title],
      [note],
      [],
      [
        '№',
        'Код',
        'Код (Base64)',
        'Статус',
        'Напечатан',
        'Создан',
        'Отменён',
        'Партия',
        'Дата производства',
        'Годен до',
        'Вес нетто',
        'Вес брутто',
        'Отпечатков',
        'Принтер',
      ],
    ];

    var n = 0;
    for (final r in codes) {
      n++;
      rows.add([
        n,
        r.codeRaw,
        r.codeBase64,
        r.statusLabel,
        _dateTime(r.printedAt),
        _dateTime(r.createdAt),
        _dateTime(r.cancelledAt),
        r.partNumber,
        r.productionDate,
        r.expirationDate,
        r.netWeight,
        r.grossWeight,
        r.printedCount,
        r.printerIndex,
      ]);
    }

    if (n == 0) {
      rows.add([
        '',
        'Нет кодов в этом статусе за выбранный период',
        '',
        '',
        '',
        '',
        '',
        '',
        '',
        '',
        '',
        '',
        '',
        '',
      ]);
    }

    return XlsxSheet(
      title,
      rows,
      columnWidths: const [6, 30, 44, 24, 20, 20, 20, 10, 18, 12, 11, 12, 8, 9],
      // Первые три строки — заголовок и пояснение, а не шапка таблицы.
      headerRow: false,
    );
  }

  static String _dateTime(DateTime? value) {
    if (value == null) return '';
    final local = value.toLocal();
    return '${_two(local.day)}.${_two(local.month)}.${local.year} '
        '${_two(local.hour)}:${_two(local.minute)}:${_two(local.second)}';
  }

  static String _two(int value) => value.toString().padLeft(2, '0');
}
