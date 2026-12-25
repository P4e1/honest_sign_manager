import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:honest_sign_manager/models/code_type.dart';
import 'package:honest_sign_manager/models/marking_code.dart';
import 'package:honest_sign_manager/models/product.dart';
import 'package:honest_sign_manager/models/terminal.dart';
import 'package:honest_sign_manager/models/upload_record.dart';
import 'package:honest_sign_manager/providers/upload_provider.dart';
import 'package:honest_sign_manager/screens/upload_screen.dart';
import 'package:honest_sign_manager/services/database_service.dart';
import 'package:honest_sign_manager/services/settings_service.dart';

class _FakeDb extends DatabaseService {
  final List<Product> _products;
  _FakeDb(this._products);

  @override
  Future<List<Product>> getProducts() async => _products;

  @override
  Future<void> replaceProducts(List<Product> products) async {}

  @override
  Future<List<Terminal>> getTerminals() async => const [];

  @override
  Future<List<DuplicateHit>> findLoadedDuplicates(
          String terminalKey, List<String> raws) async =>
      const [];

  @override
  Future<List<UploadRecord>> getRecordsByIds(Iterable<int> ids) async => const [];

  @override
  Future<int> saveUpload(UploadRecord record, List<MarkingCode> codes) async => 1;

  @override
  Future<void> markRecordSynced(String storeId) async {}
}

class _FakeSettings extends SettingsService {
  @override
  Future<void> init() async {}
  @override
  String get token => 'test-token';
  @override
  List<String> get recentUrls => const [];
  @override
  String get storePath => '';
  @override
  int get batchSize => 1000;
  @override
  int? get selectedTerminalId => null;
  @override
  Future<void> setSelectedTerminalId(int? id) async {}
  @override
  Future<void> addRecentUrl(String url) async {}
}

/// Отдаёт несколько кадров вручную: у DropTarget и Autocomplete анимации
/// не затухают, поэтому pumpAndSettle здесь не годится.
Future<void> _frames(WidgetTester tester, [int count = 4]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  testWidgets('файл с заказом показывает позиции и кнопку запуска цикла',
      (tester) async {
    tester.view.physicalSize = const Size(1400, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final db = _FakeDb(const [
      Product(id: 100, name: 'Тушка куриная варено-копченая'),
      Product(id: 101, name: 'Колбаски Баварские'),
    ]);
    final provider = UploadProvider(db, _FakeSettings());
    await provider.reloadProducts();

    await tester.pumpWidget(
      MaterialApp(
        home: ChangeNotifierProvider<UploadProvider>.value(
          value: provider,
          child: const Scaffold(body: UploadScreen()),
        ),
      ),
    );
    await _frames(tester);

    // Чтение файла — настоящий ввод-вывод, во времени теста только через runAsync.
    final error = await tester.runAsync(
      () => provider.loadFile('test/fixtures/order_multi.xlsx', 'order.xlsx'),
    );
    expect(error, isNull);
    await _frames(tester);

    expect(find.textContaining('Позиций в файле: 10'), findsOneWidget);
    expect(find.text('3. Позиция из файла'), findsOneWidget);
    expect(find.textContaining('В файле 10 позиций'), findsOneWidget);
    expect(find.textContaining('позиций: 10'), findsOneWidget,
        reason: 'кнопка запускает цикл и говорит, сколько позиций в файле');
    expect(find.text('Завершить выгрузку'), findsNothing);
  });

  testWidgets('в цикле кнопка становится «Продолжить», в конце — «Завершить»',
      (tester) async {
    tester.view.physicalSize = const Size(1400, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final db = _FakeDb(const [
      Product(id: 100, name: 'Тушка куриная варено-копченая'),
    ]);
    final provider = UploadProvider(db, _FakeSettings());
    await provider.reloadProducts();
    provider.terminals = const [
      Terminal(dbId: 1, name: 'Терминал', url: 'http://127.0.0.1:1/api'),
    ];
    provider.setSelectedTerminal(provider.terminals.first);

    await tester.pumpWidget(
      MaterialApp(
        home: ChangeNotifierProvider<UploadProvider>.value(
          value: provider,
          child: const Scaffold(body: UploadScreen()),
        ),
      ),
    );
    await _frames(tester);

    final error = await tester.runAsync(
      () => provider.loadFile('test/fixtures/order_multi.xlsx', 'order.xlsx'),
    );
    expect(error, isNull);
    await _frames(tester);

    provider.startCycle();
    await _frames(tester);

    expect(find.text('Позиция 1 из 10'), findsOneWidget);
    expect(find.textContaining('Продолжить ('), findsOneWidget);
    expect(provider.selectedProduct?.id, 100,
        reason: 'первая позиция подставилась по наименованию');

    // Все позиции выгружены — ждём кнопку завершения.
    provider.cycleIndex = provider.positions.length;
    // Любое изменение настроек экрана перерисовывает его — состояние цикла
    // к этому моменту уже «все позиции выгружены».
    provider.setCodeType(CodeType.weighted);
    await _frames(tester);

    expect(find.text('Завершить выгрузку'), findsOneWidget);
    expect(find.textContaining('Все позиции файла выгружены'), findsOneWidget);
  });

  test('фикстура с заказом на месте', () {
    expect(File('test/fixtures/order_multi.xlsx').existsSync(), isTrue);
  });
}
