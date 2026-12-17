import 'package:flutter/material.dart';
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
  Map<int, String> get productsInHistory => const {13: 'Колбаски'};
}

UploadRecord _record({
  required int id,
  required String status,
  required String author,
  String deletedBy = '',
}) =>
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
      author: author,
      deletedBy: deletedBy,
    );

void main() {
  testWidgets('история показывает компьютер выгрузки и удаления', (tester) async {
    tester.view.physicalSize = const Size(1800, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final provider = _FakeHistoryProvider([
      _record(
        id: 1,
        status: RecordStatus.loaded,
        author: 'PC-UPLOAD',
      ),
      _record(
        id: 2,
        status: RecordStatus.deleted,
        author: 'PC-UPLOAD',
        deletedBy: 'PC-DELETER',
      ),
    ]);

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

    expect(find.text('Компьютер'), findsOneWidget);
    expect(find.text('Удалил (ПК)'), findsOneWidget);
    expect(find.text('PC-UPLOAD'), findsNWidgets(2));
    expect(find.text('PC-DELETER'), findsOneWidget);
    expect(find.text('—'), findsWidgets,
        reason: 'у незавершённой записи нет компьютера удаления');
  });
}
