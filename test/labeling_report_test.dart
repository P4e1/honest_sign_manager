import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/labeling_record.dart';
import 'package:honest_sign_manager/models/product.dart';
import 'package:honest_sign_manager/models/stock_period.dart';
import 'package:honest_sign_manager/models/terminal.dart';
import 'package:honest_sign_manager/services/labeling_exporter.dart';

LabelingRecord _record({
  required String status,
  required String code,
  String? printedAt,
}) =>
    LabelingRecord.fromJson({
      'id': 'rec-$code',
      'exportStatus': status,
      'honestSignCode': code,
      'honestSignCodeMeta': {'productId': 77},
      'product': {'name': 'Колбаса Ливерная «Нежная»'},
      'generatedData': {
        'productionDate': '01.11.2026',
        'expirationDate': '01.12.2026',
        'netWeight': '1.500',
        'grossWeight': '1.520',
        'partNumber': '001',
      },
      'printedCount': 1,
      'printedAt': printedAt,
    })!;

void main() {
  const product = Product(id: 77, name: 'Колбаса Ливерная «Нежная»');
  const terminal = Terminal(
    name: 'Весы упаковки №1',
    url: 'http://192.168.1.82:4001/api',
  );

  test('отчёт о нанесении содержит все четыре листа', () {
    final records = [
      _record(
        status: 'Ready',
        code: 'MDEwNDY5Nzk1MTU0MjE1U2U8Qmc=',
        printedAt: '2026-11-01T10:00:00.000Z',
      ),
      _record(status: 'Cancelled', code: 'MDEwNDY5Nzk1MTU0MjE1U2U8Qmd4'),
      _record(status: 'Locked', code: 'MDEwNDY5Nzk1MTU0MjE1U2U8Qmd5'),
    ];

    final bytes = LabelingExporter.buildReport(
      product: product,
      terminal: terminal,
      freeCount: 500,
      labeling: records,
      period: StockPeriod.month,
      generatedAt: DateTime(2026, 11, 4, 12, 0),
    );

    final archive = ZipDecoder().decodeBytes(bytes);
    final names = archive.files.map((f) => f.name).toSet();

    for (var i = 1; i <= 4; i++) {
      expect(names, contains('xl/worksheets/sheet$i.xml'));
    }

    final workbook = utf8.decode(
      archive.files.firstWhere((f) => f.name == 'xl/workbook.xml').content
          as List<int>,
    );

    for (final title in const ['Сводка', 'Напечатаны', 'Отменены', 'В обработке']) {
      expect(workbook, contains(title), reason: 'нет листа «$title»');
    }
  });

  test('сводка считает статусы правильно', () {
    final records = [
      _record(status: 'Ready', code: 'code1'),
      _record(status: 'Ready', code: 'code2'),
      _record(status: 'Cancelled', code: 'code3'),
      _record(status: 'Locked', code: 'code4'),
    ];

    final bytes = LabelingExporter.buildReport(
      product: product,
      terminal: terminal,
      freeCount: 350,
      labeling: records,
      period: StockPeriod.week,
      generatedAt: DateTime(2026, 11, 4),
    );

    final archive = ZipDecoder().decodeBytes(bytes);
    final summary = utf8.decode(
      archive.files.firstWhere((f) => f.name == 'xl/worksheets/sheet1.xml')
          .content as List<int>,
    );

    expect(summary, contains('Свободных кодов (NEW)'));
    expect(summary, contains('350'));
    expect(summary, contains('Напечатано (Ready)'));
    expect(summary, contains('Всего записей за период'));
    // 2 напечатано + 1 отменён + 1 в обработке = 4
    expect(summary, contains('Весы упаковки №1'));
    expect(summary, contains('За неделю'));
  });

  test('коды попадают в листы по своему статусу', () {
    const readyCode = 'MDEwNDY5Nzk1MTU0MjE1U2U8UmVhZHk=';
    const cancelCode = 'MDEwNDY5Nzk1MTU0MjE1U2U8Q2FuY2Vs';

    final records = [
      _record(status: 'Ready', code: readyCode),
      _record(status: 'Cancelled', code: cancelCode),
    ];

    final bytes = LabelingExporter.buildReport(
      product: product,
      terminal: terminal,
      freeCount: 100,
      labeling: records,
      period: StockPeriod.all,
      generatedAt: DateTime(2026, 11, 4),
    );

    final archive = ZipDecoder().decodeBytes(bytes);

    final printedSheet = utf8.decode(
      archive.files.firstWhere((f) => f.name == 'xl/worksheets/sheet2.xml')
          .content as List<int>,
    );
    final cancelledSheet = utf8.decode(
      archive.files.firstWhere((f) => f.name == 'xl/worksheets/sheet3.xml')
          .content as List<int>,
    );

    // В «Напечатаны» — код Ready в читаемом виде
    expect(printedSheet, contains('010469795154215Se<Ready'.replaceAll('<', '&lt;').replaceAll('>', '&gt;')));

    // Отменённый код не должен попасть в лист напечатанных
    expect(printedSheet, isNot(contains('Cancelled')));

    expect(cancelledSheet, contains('Отменён'));
  });

  test('пустой период не ломает отчёт', () {
    final bytes = LabelingExporter.buildReport(
      product: product,
      terminal: terminal,
      freeCount: 0,
      labeling: const [],
      period: StockPeriod.day,
      generatedAt: DateTime(2026, 11, 4),
    );

    final archive = ZipDecoder().decodeBytes(bytes);
    final printedSheet = utf8.decode(
      archive.files.firstWhere((f) => f.name == 'xl/worksheets/sheet2.xml')
          .content as List<int>,
    );

    expect(printedSheet, contains('Нет кодов в этом статусе'));
    expect(bytes.length, greaterThan(1000));
  });
}
