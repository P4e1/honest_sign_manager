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
