import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/services/poller.dart';

void main() {
  group('Poller: ограничение параллельности', () {
    test('одновременно выполняется не больше заданного числа', () async {
      var active = 0;
      var peak = 0;

      const poller = Poller(concurrency: 4, maxAttempts: 1);

      await poller.map(
        List.generate(50, (i) => i),
        (item) async {
          active++;
          peak = peak < active ? active : peak;
          await Future<void>.delayed(const Duration(milliseconds: 5));
          active--;
          return item;
        },
      );

      expect(peak, lessThanOrEqualTo(4),
          reason: 'пул не должен превышать заданную параллельность');
      expect(peak, 4, reason: 'все 4 места должны использоваться');
    });

    test('результаты сохраняют порядок исходного списка', () async {
      const poller = Poller(concurrency: 8, maxAttempts: 1);
      final items = List.generate(30, (i) => i);

      final results = await poller.map(
        items,
        (item) async {
          // Разные задержки перемешивают завершение.
          await Future<void>.delayed(Duration(milliseconds: (30 - item) % 7));
          return item * 10;
        },
      );

      for (var i = 0; i < items.length; i++) {
        expect(results[i].value, items[i] * 10);
      }
    });

    test('пустой список не запускает ни одного задания', () async {
      const poller = Poller();
      var calls = 0;

      final results = await poller.map<int, int>(
        const [],
        (item) async {
          calls++;
          return item;
        },
      );

      expect(results, isEmpty);
      expect(calls, 0);
    });
  });

  group('Poller: повторы', () {
    test('задание, падающее дважды, выполняется с третьей попытки', () async {
      var attempts = 0;
      const poller = Poller(
        concurrency: 1,
        maxAttempts: 3,
        initialRetryDelay: Duration(milliseconds: 1),
      );

      final results = await poller.map([1], (item) async {
        attempts++;
        if (attempts < 3) throw Exception('сбой сети');
        return 42;
      });

      expect(results.single.ok, isTrue);
      expect(results.single.value, 42);
      expect(results.single.attempts, 3);
      expect(attempts, 3);
    });

    test('после всех попыток возвращается ошибка, а не исключение', () async {
      const poller = Poller(
        concurrency: 1,
        maxAttempts: 2,
        initialRetryDelay: Duration(milliseconds: 1),
      );

      final results = await poller.map([1], (item) async {
        throw Exception('терминал недоступен');
      });

      expect(results.single.ok, isFalse);
      expect(results.single.error, contains('терминал недоступен'));
      expect(results.single.attempts, 2);
    });

    test('неуспешный ответ повторяется, если задан isSuccess', () async {
      var attempts = 0;
      const poller = Poller(
        concurrency: 1,
        maxAttempts: 3,
        initialRetryDelay: Duration(milliseconds: 1),
      );

      final results = await poller.map(
        [1],
        (item) async {
          attempts++;
          // Первые два раза «HTTP 500», потом успех.
          return attempts < 3 ? 'ошибка' : 'ок';
        },
        isSuccess: (value) => value == 'ок',
        errorOf: (value) => 'получено: $value',
      );

      expect(results.single.ok, isTrue);
      expect(results.single.attempts, 3);
    });
  });

  group('Poller: отмена и прогресс', () {
    test('прогресс вызывается по каждому завершённому заданию', () async {
      const poller = Poller(concurrency: 2, maxAttempts: 1);
      final progress = <int>[];

      await poller.map(
        List.generate(10, (i) => i),
        (item) async => item,
        onProgress: (done, total) {
          expect(total, 10);
          progress.add(done);
        },
      );

      expect(progress.length, 10);
      expect(progress.last, 10);
    });

    test('отмена прекращает выдачу новых заданий', () async {
      var cancelled = false;
      var started = 0;
      const poller = Poller(concurrency: 2, maxAttempts: 1);

      await poller.map(
        List.generate(100, (i) => i),
        (item) async {
          started++;
          if (started > 6) cancelled = true;
          await Future<void>.delayed(const Duration(milliseconds: 1));
          return item;
        },
        isCancelled: () => cancelled,
      );

      expect(started, lessThan(100),
          reason: 'после отмены оставшиеся задания не должны запускаться');
    });
  });
}
