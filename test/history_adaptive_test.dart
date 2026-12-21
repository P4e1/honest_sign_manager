import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:honest_sign_manager/models/upload_record.dart';
import 'package:honest_sign_manager/providers/history_provider.dart';
import 'package:honest_sign_manager/screens/history_screen.dart';
import 'package:honest_sign_manager/services/database_service.dart';
import 'package:honest_sign_manager/services/settings_service.dart';

class _FakeHistoryProvider extends HistoryProvider {
  _FakeHistoryProvider(this._items)
      : super(DatabaseService(), SettingsService());

  final List<UploadRecord> _items;

  @override
  List<UploadRecord> get records => _items;
  @override
  List<String> get terminalKeys => const ['192.168.1.82:4001'];
  @override
  Map<int, String> get productsInHistory =>
      const {13: 'Колбаски', 77: 'Ливерная'};
}

UploadRecord _record(int id, {String status = RecordStatus.loaded}) =>
    UploadRecord(
      id: id,
      storeId: '20261110-10000$id-aaaa',
      terminalUrl: 'http://192.168.1.82:4001/api',
      terminalKey: '192.168.1.82:4001',
      productId: 13,
      productName: 'Колбаски',
      fileName: 'codes.xlsx',
      codesCount: 10,
      httpStatus: 201,
      status: status,
      uploadedAt: DateTime(2026, 11, 10, 10),
      author: 'PC-UPLOAD',
      deletedBy: status == RecordStatus.loaded ? '' : 'PC-DELETER',
    );

Future<void> _pump(WidgetTester tester, Size size, HistoryProvider provider) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ChangeNotifierProvider<HistoryProvider>.value(
          value: provider,
          child: const HistoryScreen(),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('узкое окно — история карточками, кнопки действий видны',
      (tester) async {
    final provider = _FakeHistoryProvider([
      _record(1),
      _record(2, status: RecordStatus.deleted),
    ]);

    await _pump(tester, const Size(800, 900), provider);

    expect(tester.takeException(), isNull,
        reason: 'на узком окне не должно быть переполнения');
    expect(find.byIcon(Icons.list_alt), findsNWidgets(2));
    expect(find.byIcon(Icons.delete_outline), findsOneWidget,
        reason: 'кнопка удаления только у загруженной записи');
  });

  testWidgets('широкое окно — таблица; Shift+клик выделяет записи',
      (tester) async {
    final provider = _FakeHistoryProvider([
      _record(1),
      _record(2),
      _record(3),
    ]);

    await _pump(tester, const Size(1700, 900), provider);

    expect(tester.takeException(), isNull);
    expect(find.text('Компьютер'), findsOneWidget);
    expect(find.text('Удалил (ПК)'), findsOneWidget);

    // Шапка + 3 строки.
    expect(find.byType(Checkbox), findsNWidgets(4));

    await tester.tap(find.byType(Checkbox).at(1));
    await tester.pump();
    expect(find.text('Выбрано записей: 1'), findsOneWidget);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.tap(find.byType(Checkbox).at(3));
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);

    expect(find.text('Выбрано записей: 3'), findsOneWidget);
    expect(find.text('Удалить коды (3)'), findsOneWidget);
  });
}
