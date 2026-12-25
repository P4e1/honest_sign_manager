import 'dart:io';

import '../models/code_position.dart';
import '../models/product.dart';
import 'code_processor.dart';
import 'xlsx_reader.dart';

/// Чтение файлов Excel: коды маркировки и справочник товаров.
class ExcelService {
  /// Столбец с кодами маркировки.
  ///
  /// Это C, а не B. В выгрузках 1С столбец B — только код идентификации
  /// (`01`+GTIN+`21`+серийный, 24 символа). В столбце C лежит полная строка
  /// DataMatrix: тот же код идентификации, затем через разделитель GS
  /// код серии партии (AI 91) и код проверки (AI 92).
  /// Терминал принимает только полный вариант из C.
  static const codesColumn = 'C';

  /// Столбец с кодом идентификации — нужен только для диагностики,
  /// когда в C пусто: так понятно, что файл не той выгрузки.
  static const kiColumn = 'B';

  /// Первая строка — заголовок.
  static const headerRows = 1;

  /// Столбец с ГТИН товара — нужен для подписи позиции в файле с заказом.
  static const gtinColumn = 'D';

  /// Столбец с ID товара из 1С. По нему строки файла собираются в позиции.
  static const productIdColumn = 'E';

  /// Столбец с наименованием товара. По нему позиция подставляется в справочник.
  static const productNameColumn = 'F';

  /// Ячейка с наименованием товара: F2 (столбец 5, строка 2).
  static const productNameCell = (column: 5, row: 2);

  /// Ячейка с ID товара из 1С: E2 (столбец 4, строка 2).
  static const productIdCell = (column: 4, row: 2);

  /// Читает коды из столбца C и разбивает их на позиции (товары) файла.
  ///
  /// Позиция — строки с одним и тем же ID товара из 1С (столбец E). Если ID
  /// нет, позицией считается наименование (столбец F). В обычной выгрузке 1С
  /// позиция одна, поэтому список позиций состоит из одного элемента и порядок
  /// кодов тот же, что и порядок строк.
  static Future<CodeParseResult> readCodes(String path) async {
    final bytes = await File(path).readAsBytes();
    final sheet = XlsxReader.readFirstSheet(bytes);

    final codesCol = XlsxReader.columnIndexOf(codesColumn);
    final kiCol = XlsxReader.columnIndexOf(kiColumn);
    final gtinCol = XlsxReader.columnIndexOf(gtinColumn);
    final idCol = XlsxReader.columnIndexOf(productIdColumn);
    final nameCol = XlsxReader.columnIndexOf(productNameColumn);

    final codes = <String>[];
    final seen = <String>{};
    final errors = <String>[];
    final summary = <String, int>{};
    var duplicates = 0;
    final missingColumnC = <int>[];
    var hasKiButNoCode = 0;

    final builders = <String, _PositionBuilder>{};
    final order = <String>[];
    String? lastKey;

    final rowNumbers = sheet.keys.toList()..sort();
    for (final rowNum in rowNumbers) {
      if (rowNum <= headerRows) continue;
      final cells = sheet[rowNum]!;

      final code = cells[codesCol]?.trim();
      final ki = cells[kiCol]?.trim() ?? '';

      if (code == null || code.isEmpty) {
        // Строка заполнена по столбцу B, но C пуст — это почти наверняка
        // файл, где кодов с криптохвостом нет вовсе.
        if (ki.isNotEmpty) {
          hasKiButNoCode++;
          missingColumnC.add(rowNum);
        }
        continue;
      }

      final value = code.replaceAll('\r', '').replaceAll('\n', '').trim();
      final decoded = CodeProcessor.decode(value);
      if (decoded == null) {
        errors.add(
            'Строка $rowNum: неверный формат «${CodeProcessor.shorten(value)}»');
        continue;
      }

      if (!seen.add(value)) {
        duplicates++;
        continue;
      }

      codes.add(value);
      summary[decoded.structure] = (summary[decoded.structure] ?? 0) + 1;

      final id = (cells[idCol] ?? '').trim();
      final name = (cells[nameCol] ?? '').trim();
      final gtin = (cells[gtinCol] ?? '').trim();

      final String key;
      if (id.isNotEmpty) {
        key = 'id:$id';
      } else if (name.isNotEmpty) {
        key = 'name:${normalizeProductName(name)}';
      } else {
        // Пустые E и F — строка продолжает предыдущую позицию.
        key = lastKey ?? 'name:';
      }
      lastKey = key;

      final builder = builders.putIfAbsent(key, () {
        order.add(key);
        return _PositionBuilder(name, id.isEmpty ? null : id);
      });
      if (builder.name.isEmpty && name.isNotEmpty) builder.name = name;
      if (builder.gtin == null && gtin.isNotEmpty) builder.gtin = gtin;
      builder.codes.add(value);
    }

    final positions = [
      for (final key in order)
        CodePosition(
          name: builders[key]!.name,
          idFromFile: builders[key]!.idFromFile,
          gtin: builders[key]!.gtin,
          codes: List<String>.unmodifiable(builders[key]!.codes),
        ),
    ];

    // Если ни одного кода в C не нашлось, а в B они есть — файл не подходит:
    // объясняем это одной понятной строкой вместо сотни «пустая ячейка».
    if (codes.isEmpty && hasKiButNoCode > 0) {
      errors
        ..clear()
        ..add('В столбце C нет кодов, хотя столбец B заполнен '
            '($hasKiButNoCode строк). Похоже, это выгрузка без кодов '
            'DataMatrix — нужен файл, где в столбце C есть серия партии '
            'и код проверки.');
    } else if (missingColumnC.isNotEmpty) {
      // Часть строк заполнена только по B. Показываем первые, чтобы
      // не заваливать пользователя сотней одинаковых сообщений.
      const shown = 10;
      for (final rowNum in missingColumnC.take(shown)) {
        errors.add('Строка $rowNum: пустой столбец C '
            '(в B есть код идентификации, но нет серии и кода проверки)');
      }
      if (missingColumnC.length > shown) {
        errors.add('…и ещё ${missingColumnC.length - shown} строк '
            'с пустым столбцом C');
      }
    }

    return CodeParseResult(
      codes: codes,
      duplicatesInFile: duplicates,
      errors: errors,
      structureSummary: summary,
      positions: positions,
      productNameFromFile:
          _cellText(sheet, productNameCell.column, productNameCell.row),
      productIdFromFile:
          _cellText(sheet, productIdCell.column, productIdCell.row),
    );
  }

  /// Текст ячейки по индексу столбца (с нуля) и номеру строки (с единицы).
  static String? _cellText(
      Map<int, Map<int, String>> sheet, int column, int row) {
    final value = sheet[row]?[column]?.trim();
    if (value == null || value.isEmpty) return null;
    return value;
  }

  /// Справочник: столбец A — ID (1…99999999), столбец B — наименование.
  /// Позиции с «#» в начале названия помечаются как скрытые.
  static Future<ProductImportResult> readProducts(String path) async {
    final bytes = await File(path).readAsBytes();
    final sheet = XlsxReader.readFirstSheet(bytes);

    final products = <int, Product>{};
    final errors = <String>[];

    final rowNumbers = sheet.keys.toList()..sort();
    for (final rowNum in rowNumbers) {
      if (rowNum <= headerRows) continue;
      final cells = sheet[rowNum]!;
      final idText = cells[0]?.trim() ?? '';
      final name = cells[1]?.trim() ?? '';
      if (idText.isEmpty && name.isEmpty) continue;

      final id = int.tryParse(idText) ?? double.tryParse(idText)?.toInt();
      if (id == null || id < 1 || id > 99999999) {
        errors.add('Строка $rowNum: некорректный ID «$idText»');
        continue;
      }
      if (name.isEmpty) {
        errors.add('Строка $rowNum: пустое наименование (ID $id)');
        continue;
      }
      products[id] = Product(id: id, name: name, isHidden: name.startsWith('#'));
    }

    return ProductImportResult(products.values.toList(), errors);
  }
}

class ProductImportResult {
  final List<Product> products;
  final List<String> errors;
  const ProductImportResult(this.products, this.errors);
}

/// Сборка одной позиции файла: коды копятся по мере обхода строк.
class _PositionBuilder {
  String name;
  final String? idFromFile;
  String? gtin;
  final List<String> codes = [];

  _PositionBuilder(this.name, this.idFromFile);
}
