import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/models/record_selection.dart';

void main() {
  group('RecordSelection: выделение записей истории', () {
    test('обычный клик переключает одну запись и запоминает якорь', () {
      final s = RecordSelection();
      s.toggle(2);
      expect(s.ids, {2});
      expect(s.anchorId, 2);

      s.toggle(2);
      expect(s.ids, isEmpty);
      expect(s.anchorId, 2, reason: 'якорь остаётся для следующего Shift+клика');

      s.toggle(5);
      expect(s.ids, {5});
      expect(s.anchorId, 5);
    });

    test('Shift+клик выделяет диапазон от якоря до текущей записи', () {
      final s = RecordSelection();
      s.toggle(10);
      s.extendTo(40, [10, 20, 30, 40]);
      expect(s.ids, {10, 20, 30, 40});
      expect(s.anchorId, 10);
    });

    test('Shift+клик назад выделяет тот же диапазон', () {
      final s = RecordSelection();
      s.toggle(40);
      s.extendTo(10, [10, 20, 30, 40]);
      expect(s.ids, {10, 20, 30, 40});
    });

    test('повторный Shift+клик расширяет диапазон от того же якоря', () {
      final s = RecordSelection();
      final order = [1, 2, 3, 4, 5];
      s.toggle(2);
      s.extendTo(3, order);
      expect(s.ids, {2, 3});
      s.extendTo(5, order);
      expect(s.ids, {2, 3, 4, 5});
    });

    test('selectAll выделяет все видимые записи и снимает выделение', () {
      final s = RecordSelection();
      s.selectAll([7, 8, 9]);
      expect(s.ids, {7, 8, 9});
      s.clear();
      expect(s.ids, isEmpty);
      expect(s.anchorId, isNull);
    });

    test('retainOnly убирает записи, скрывшиеся после фильтра', () {
      final s = RecordSelection();
      s.selectAll([1, 2, 3]);
      s.retainOnly([2, 3]);
      expect(s.ids, {2, 3});
    });
  });
}
