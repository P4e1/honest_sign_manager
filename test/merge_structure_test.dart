import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('код изъятия и старой страницы Остатки удалён', () {
    for (final path in const [
      'lib/services/vault_service.dart',
      'lib/providers/vault_provider.dart',
      'lib/screens/vault_panel.dart',
      'lib/models/vault.dart',
      'lib/providers/stock_provider.dart',
      'lib/screens/stock_screen.dart',
    ]) {
      expect(File(path).existsSync(), isFalse, reason: 'файл должен быть удалён: $path');
    }

    final main = File('lib/main.dart').readAsStringSync();
    expect(main, isNot(contains('VaultProvider')));
    expect(main, isNot(contains('StockProvider')));
  });

  test('модули мониторинга перенесены в менеджер', () {
    for (final path in const [
      'lib/providers/monitor_provider.dart',
      'lib/services/monitor_service.dart',
      'lib/services/poller.dart',
      'lib/services/stock_exporter.dart',
      'lib/screens/monitoring_screen.dart',
      'lib/screens/terminals_screen.dart',
      'lib/screens/report_screen.dart',
      'lib/screens/labeling_report_dialog.dart',
    ]) {
      expect(File(path).existsSync(), isTrue, reason: 'нет файла мониторинга: $path');
    }

    final app = File('lib/app.dart').readAsStringSync();
    expect(app, contains('MonitoringScreen'));
    expect(app, contains('TerminalsScreen'));
    expect(app, contains("label: Text('Мониторинг')"));
    expect(app, isNot(contains("Text('Остатки')")));
  });
}
