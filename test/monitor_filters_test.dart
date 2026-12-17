import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/product.dart';
import 'package:honest_sign_manager/models/terminal.dart';
import 'package:honest_sign_manager/providers/monitor_provider.dart';
import 'package:honest_sign_manager/services/database_service.dart';
import 'package:honest_sign_manager/services/settings_service.dart';

/// Заглушка БД: настоящий SQLite в тестах фильтров не нужен.
class _FakeDb extends DatabaseService {
  @override
  Future<List<Product>> getProducts() async => const [];

  @override
  Future<List<Terminal>> getTerminals() async => const [];

  @override
  Future<SnapshotData> loadSnapshot() async =>
      const SnapshotData(cells: {});

  @override
  Future<void> saveSnapshot(List<TerminalResult> results) async {}

  @override
  Future<void> replaceProducts(List<Product> products) async {}

  @override
  Future<int> insertTerminal(Terminal terminal) async => 1;

  @override
  Future<void> updateTerminal(Terminal terminal) async {}

  @override
  Future<void> deleteTerminal(int id) async {}
}

/// Заглушка настроек: без SharedPreferences.
class _FakeSettings extends SettingsService {
  @override
  String get token => 'test-token';

  @override
  int get threshold => 200;

  @override
  int get concurrency => 8;
}

void main() {
  group('Фильтры в таблице остатков', () {
    late MonitorProvider provider;

    setUp(() {
      provider = MonitorProvider(_FakeDb(), _FakeSettings());
    });

    test('фильтр «меньше 200» показывает только дефицитные товары', () {
      // Готовим данные: три товара с разными остатками.
      provider.products = const [
        Product(id: 1, name: 'Много'),
        Product(id: 2, name: 'Мало'),
        Product(id: 3, name: 'Ноль'),
      ];
      provider.terminals = const [
        Terminal(dbId: 1, name: 'Весы 1', url: 'http://10.0.0.1:4001/api'),
      ];
      provider.results = [
        const TerminalResult(
          terminal: Terminal(
              dbId: 1, name: 'Весы 1', url: 'http://10.0.0.1:4001/api'),
          cells: {
            1: CellValue.count(500),
            2: CellValue.count(150),
            3: CellValue.count(0),
          },
          requests: 3,
          elapsed: Duration.zero,
        ),
      ];

      provider.setFilterMode(StockFilterMode.lessThan, value: 200);

      final visible = provider.filteredProducts.map((p) => p.id).toList();
      expect(visible, [2, 3], reason: '500 не должен попасть в фильтр');
    });

    test('фильтр «равно нулю» находит только нулевые остатки', () {
      provider.products = const [
        Product(id: 1, name: 'Есть'),
        Product(id: 2, name: 'Нет'),
      ];
      provider.terminals = const [
        Terminal(dbId: 1, name: 'Весы 1', url: 'http://10.0.0.1:4001/api'),
      ];
      provider.results = [
        const TerminalResult(
          terminal: Terminal(
              dbId: 1, name: 'Весы 1', url: 'http://10.0.0.1:4001/api'),
          cells: {1: CellValue.count(10), 2: CellValue.count(0)},
          requests: 2,
          elapsed: Duration.zero,
        ),
      ];

      provider.setFilterMode(StockFilterMode.zero);
      expect(provider.filteredProducts.map((p) => p.id), [2]);
    });

    test('товар без данных не считается нулём', () {
      provider.products = const [Product(id: 1, name: 'Неизвестно')];
      provider.terminals = const [
        Terminal(dbId: 1, name: 'Весы 1', url: 'http://10.0.0.1:4001/api'),
      ];
      // Терминал не ответил по этому товару.
      provider.results = [
        const TerminalResult(
          terminal: Terminal(
              dbId: 1, name: 'Весы 1', url: 'http://10.0.0.1:4001/api'),
          cells: {1: CellValue.failure('таймаут')},
          requests: 1,
          elapsed: Duration.zero,
        ),
      ];

      provider.setFilterMode(StockFilterMode.lessThan, value: 200);

      // Недоступность терминала не должна выглядеть как «пора заказывать».
      expect(provider.filteredProducts, isEmpty);
    });

    test('итог складывается по всем терминалам', () {
      provider.products = const [Product(id: 1, name: 'Товар')];
      provider.terminals = [
        const Terminal(dbId: 1, name: 'Весы 1', url: 'http://10.0.0.1:4001/api'),
        const Terminal(dbId: 2, name: 'Весы 2', url: 'http://10.0.0.2:4001/api'),
      ];
      provider.results = [
        const TerminalResult(
          terminal:
              Terminal(dbId: 1, name: 'Весы 1', url: 'http://10.0.0.1:4001/api'),
          cells: {1: CellValue.count(100)},
          requests: 1,
          elapsed: Duration.zero,
        ),
        const TerminalResult(
          terminal:
              Terminal(dbId: 2, name: 'Весы 2', url: 'http://10.0.0.2:4001/api'),
          cells: {1: CellValue.count(50)},
          requests: 1,
          elapsed: Duration.zero,
        ),
      ];

      expect(provider.totalFor(1), 150);
    });

    test('фильтр по конкретному терминалу смотрит только его остаток', () {
      provider.products = const [Product(id: 1, name: 'Товар')];
      provider.terminals = [
        const Terminal(dbId: 1, name: 'Весы 1', url: 'http://10.0.0.1:4001/api'),
        const Terminal(dbId: 2, name: 'Весы 2', url: 'http://10.0.0.2:4001/api'),
      ];
      provider.results = [
        const TerminalResult(
          terminal:
              Terminal(dbId: 1, name: 'Весы 1', url: 'http://10.0.0.1:4001/api'),
          cells: {1: CellValue.count(500)},
          requests: 1,
          elapsed: Duration.zero,
        ),
        const TerminalResult(
          terminal:
              Terminal(dbId: 2, name: 'Весы 2', url: 'http://10.0.0.2:4001/api'),
          cells: {1: CellValue.count(50)},
          requests: 1,
          elapsed: Duration.zero,
        ),
      ];

      // Сумма 500+50 = 550 — выше порога, под фильтр не попадает.
      provider.setFilterMode(StockFilterMode.lessThan, value: 200);
      expect(provider.filteredProducts, isEmpty);

      // Но на Весах 2 всего 50 — ниже порога, товар нужный.
      provider.setFilterTerminal(2);
      expect(provider.filteredProducts, isNotEmpty,
          reason: '50 < 200 — на этом терминале пора заказывать');

      // А на Весах 1 — 500, запас большой.
      provider.setFilterTerminal(1);
      expect(provider.filteredProducts, isEmpty);
    });

    test('поиск по названию и ID', () {
      provider.products = const [
        Product(id: 77, name: 'Колбаса Ливерная'),
        Product(id: 83, name: 'Колбаски из печи'),
        Product(id: 120, name: 'Сало солёное'),
      ];

      provider.setSearch('колбас');
      expect(provider.filteredProducts.length, 2);

      provider.setSearch('83');
      expect(provider.filteredProducts.single.id, 83);

      provider.setSearch('сало');
      expect(provider.filteredProducts.single.id, 120);
    });

    test('скрытые товары не показываются без флага', () {
      provider.products = const [
        Product(id: 1, name: 'Обычный'),
        Product(id: 2, name: '#удалено# Старый', isHidden: true),
      ];

      expect(provider.filteredProducts.length, 1);

      provider.setShowHiddenProducts(true);
      expect(provider.filteredProducts.length, 2);
    });

    test('число запросов считается как терминалы × товары', () {
      provider.products = List.generate(165, (i) => Product(id: i + 1, name: 'Т$i'));
      provider.terminals = List.generate(
        4,
        (i) => Terminal(dbId: i, name: 'В$i', url: 'http://10.0.0.$i:4001/api'),
      );

      expect(provider.totalRequests, 4 * 165);
    });
  });
}
