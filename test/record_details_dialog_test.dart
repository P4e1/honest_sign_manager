import 'package:flutter/material.dart';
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

  @override
  Future<List<MarkingCode>> codesOf(UploadRecord record) async => _codes;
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
  testWidgets('карточка записи показывает коды без выделения и удаления по Shift',
      (tester) async {
    tester.view.physicalSize = const Size(1800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final fake = _FakeHistoryProvider(_codes());
    await tester.pumpWidget(
      ChangeNotifierProvider<HistoryProvider>.value(
        value: fake,
        child: MaterialApp(
          home: Scaffold(body: RecordDetailsDialog(record: _record())),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('Коды (3)'), findsOneWidget);
    expect(find.textContaining('raw-1'), findsOneWidget);
    expect(find.byType(Checkbox), findsNothing,
        reason: 'выделять коды внутри записи больше нельзя');
    expect(find.textContaining('Удалить выбранные'), findsNothing);
    expect(find.textContaining('Shift+клик'), findsNothing);
  });
}
