import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:honest_sign_manager/models/marking_code.dart';
import 'package:honest_sign_manager/models/upload_record.dart';
import 'package:honest_sign_manager/providers/history_provider.dart';
import 'package:honest_sign_manager/screens/record_details_dialog.dart';
import 'package:honest_sign_manager/services/database_service.dart';
import 'package:honest_sign_manager/services/settings_service.dart';

class _FakeHistoryProvider extends HistoryProvider {
  _FakeHistoryProvider(this._codes)
      : super(DatabaseService(), SettingsService());

  final List<MarkingCode> _codes;
  List<MarkingCode>? deleted;

  @override
  Future<List<MarkingCode>> codesOf(UploadRecord record) async => _codes;

  @override
  Future<String?> deleteSelectedCodes(
      UploadRecord record, List<MarkingCode> selected) async {
    deleted = selected;
    return null;
  }
}

UploadRecord _record() => UploadRecord(
      id: 1,
      storeId: '20261110-100000-aaaa',
      terminalUrl: 'http://192.168.1.82:4001/api',
      terminalKey: '192.168.1.82:4001',
      productId: 13,
      productName: 'Колбаски',
      fileName: 'codes.xlsx',
      codesCount: 3,
      httpStatus: 201,
      status: RecordStatus.loaded,
      uploadedAt: DateTime(2026, 11, 10, 10),
      author: 'PC-UPLOAD',
    );

List<MarkingCode> _codes() => const [
      MarkingCode(
        id: 1,
        recordId: 1,
        raw: 'raw-1',
        base64: 'YjY0LTE=',
        terminalKey: '192.168.1.82:4001',
      ),
      MarkingCode(
        id: 2,
        recordId: 1,
        raw: 'raw-2',
        base64: 'YjY0LTI=',
        terminalKey: '192.168.1.82:4001',
      ),
      MarkingCode(
        id: 3,
        recordId: 1,
        raw: 'raw-3',
        base64: 'YjY0LTM=',
        terminalKey: '192.168.1.82:4001',
      ),
    ];

void main() {
  testWidgets('Shift+клик выбирает диапазон кодов и удаляет его', (tester) async {
    tester.view.physicalSize = const Size(1800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final record = _record();
    final fake = _FakeHistoryProvider(_codes());

    await tester.pumpWidget(
      ChangeNotifierProvider<HistoryProvider>.value(
        value: fake,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => RecordDetailsDialog(record: record),
                  ),
                  child: const Text('Открыть'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Открыть'));
    await tester.pumpAndSettle();

    expect(find.text('Компьютер (выгрузка)'), findsOneWidget);
    expect(find.text('PC-UPLOAD'), findsOneWidget);
    expect(find.byType(Checkbox), findsNWidgets(3));

    // Клик по первому коду, затем Shift+клик по третьему — выделится 0..2.
    await tester.tap(find.byType(Checkbox).at(0));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.tap(find.byType(Checkbox).at(2));
    await tester.pump();
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);

    expect(find.text('Выбрано: 3'), findsOneWidget);
    expect(find.text('Удалить выбранные (3)'), findsOneWidget);

    await tester.tap(find.text('Удалить выбранные (3)'));
    await tester.pumpAndSettle();
    expect(find.text('Удалить выбранные коды (3)?'), findsOneWidget);

    await tester.tap(find.text('Удалить'));
    await tester.pumpAndSettle();

    expect(fake.deleted, isNotNull);
    expect(fake.deleted!.map((c) => c.raw).toSet(), {'raw-1', 'raw-2', 'raw-3'});
  });
}
