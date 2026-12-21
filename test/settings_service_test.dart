import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('настройки мониторинга имеют значения по умолчанию', () async {
    final settings = SettingsService();
    await settings.init();

    expect(settings.threshold, SettingsService.defaultThreshold);
    expect(settings.threshold, 200);
    expect(settings.concurrency, SettingsService.defaultConcurrency);
    expect(settings.concurrency, 8);
  });

  test('порог и параллельность сохраняются', () async {
    final settings = SettingsService();
    await settings.init();

    await settings.setThreshold(150);
    await settings.setConcurrency(4);

    final again = SettingsService();
    await again.init();
    expect(again.threshold, 150);
    expect(again.concurrency, 4);
  });

  test('режим администратора по умолчанию выключен и сохраняется', () async {
    final settings = SettingsService();
    await settings.init();
    expect(settings.adminMode, isFalse);

    await settings.setAdminMode(true);
    final again = SettingsService();
    await again.init();
    expect(again.adminMode, isTrue);
  });

  test('выбранный терминал выгрузки сохраняется', () async {
    final settings = SettingsService();
    await settings.init();
    expect(settings.selectedTerminalId, isNull);

    await settings.setSelectedTerminalId(5);
    final again = SettingsService();
    await again.init();
    expect(again.selectedTerminalId, 5);

    await again.setSelectedTerminalId(null);
    expect(again.selectedTerminalId, isNull);
  });

  test('существующие настройки выгрузки не сломаны', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = SettingsService();
    await settings.init();

    await settings.setToken('  abc  ');
    await settings.setBatchSize(250);

    expect(settings.token, 'abc');
    expect(settings.batchSize, 250);
    expect(settings.recentUrls, isEmpty);
  });
}
