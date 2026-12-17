import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/terminal.dart';
import 'package:honest_sign_manager/utils/terminal_address.dart';

void main() {
  group('Терминал', () {
    test('ключ не зависит от /api и завершающего слэша', () {
      const a = Terminal(name: 'A', url: 'http://192.168.1.82:4001/api');
      const b = Terminal(name: 'B', url: 'http://192.168.1.82:4001/');
      const c = Terminal(name: 'C', url: '192.168.1.82:4001');

      expect(a.key, '192.168.1.82:4001');
      expect(b.key, a.key);
      expect(c.key, a.key);
    });

    test('copyWith меняет только указанное поле', () {
      const original =
          Terminal(dbId: 5, name: 'Весы 1', url: 'http://10.0.0.1:4001/api');
      final changed = original.copyWith(isEnabled: false);

      expect(changed.dbId, 5);
      expect(changed.name, 'Весы 1');
      expect(changed.url, original.url);
      expect(changed.isEnabled, isFalse);
      expect(original.isEnabled, isTrue, reason: 'исходный не меняется');
    });

    test('сохраняется и читается из БД без потерь', () {
      const terminal = Terminal(
        dbId: 7,
        name: 'Весы упаковки',
        url: 'http://192.168.1.90:4001/api',
        isEnabled: false,
      );

      final restored = Terminal.fromMap(terminal.toMap()..remove('id'));

      expect(restored.name, terminal.name);
      expect(restored.url, terminal.url);
      expect(restored.isEnabled, terminal.isEnabled);
    });
  });

  group('Разбор адреса', () {
    test('принимает все привычные формы ввода', () {
      for (final input in const [
        'http://192.168.1.82:4001/api',
        'http://192.168.1.82:4001',
        '192.168.1.82:4001',
        '192.168.1.82:4001/api',
      ]) {
        final parsed = TerminalAddress.tryParse(input);
        expect(parsed, isNotNull, reason: 'не разобран адрес «$input»');
        expect(parsed!.key, '192.168.1.82:4001');
      }
    });

    test('отклоняет мусор', () {
      for (final input in const ['', '   ', 'ftp://1.2.3.4', 'http://']) {
        expect(TerminalAddress.tryParse(input), isNull,
            reason: 'должен быть отклонён «$input»');
      }
    });

    test('путь /api сохраняется в запросе', () {
      final parsed = TerminalAddress.tryParse('http://192.168.1.82:4001/api')!;
      expect(
        parsed.endpoint('/v1/honest-sign/codes/77/count'),
        'http://192.168.1.82:4001/api/v1/honest-sign/codes/77/count',
      );
    });
  });
}
