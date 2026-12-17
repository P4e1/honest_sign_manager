import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/code_selection.dart';

void main() {
  group('CodeSelection: выделение кодов', () {
    test('обычный клик переключает один код и запоминает якорь', () {
      final s = CodeSelection();
      s.toggle(2);
      expect(s.selected, {2});
      expect(s.anchor, 2);

      s.toggle(2);
      expect(s.selected, isEmpty, reason: 'повторный клик снимает выбор');

      s.toggle(5);
      expect(s.selected, {5});
      expect(s.anchor, 5);
    });

    test('Shift+клик выделяет диапазон от якоря до текущего', () {
      final s = CodeSelection();
      s.toggle(1);
      s.toggle(4, extend: true);
      expect(s.selected, {1, 2, 3, 4});
      expect(s.anchor, 1, reason: 'якорь не сдвигается при Shift+клике');
    });

    test('Shift+клик назад выделяет тот же диапазон', () {
      final s = CodeSelection();
      s.toggle(4);
      s.toggle(1, extend: true);
      expect(s.selected, {1, 2, 3, 4});
    });

    test('повторный Shift+клик расширяет диапазон от того же якоря', () {
      final s = CodeSelection();
      s.toggle(0);
      s.toggle(2, extend: true);
      s.toggle(5, extend: true);
      expect(s.selected, {0, 1, 2, 3, 4, 5});
    });

    test('обычный клик после диапазона становится новым якорем', () {
      final s = CodeSelection();
      s.toggle(1);
      s.toggle(3, extend: true); // 1..3
      s.toggle(6); // якорь теперь 6
      expect(s.selected, {1, 2, 3, 6});
      s.toggle(4, extend: true); // диапазон 4..6
      expect(s.selected, {1, 2, 3, 4, 5, 6});
    });

    test('Shift+клик без якоря работает как обычный клик', () {
      final s = CodeSelection();
      s.toggle(3, extend: true);
      expect(s.selected, {3});
      expect(s.anchor, 3);
    });

    test('выбрать все и снять выделение', () {
      final s = CodeSelection();
      s.selectAll(4);
      expect(s.selected, {0, 1, 2, 3});

      s.clear();
      expect(s.selected, isEmpty);
      expect(s.anchor, isNull);

      s.selectAll(0);
      expect(s.selected, isEmpty);
      expect(s.anchor, isNull);
    });

    test('ordered возвращает индексы по возрастанию', () {
      final s = CodeSelection();
      s.toggle(5);
      s.toggle(1);
      s.toggle(3);
      expect(s.ordered, [1, 3, 5]);
    });
  });
}
