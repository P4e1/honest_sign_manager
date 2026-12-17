import 'dart:async';
import 'dart:math' as math;

/// Итог одного задания: значение либо ошибка после всех попыток.
class Outcome<R> {
  final R? value;
  final String? error;

  /// Сколько попыток понадобилось. 1 — успех с первого раза.
  final int attempts;

  const Outcome.ok(this.value, this.attempts) : error = null;
  const Outcome.fail(this.error, this.attempts) : value = null;

  bool get ok => error == null;
}

/// Выполняет задания с ограничением параллельности и повторами при сбоях.
///
/// Зачем ограничение: терминал — это слабое устройство (весы с Android).
/// Если отправить в него сразу 165 запросов, он начнёт отваливаться по
/// таймауту, и опрос станет только медленнее. Замеры в
/// test/poller_benchmark_test.dart показывают, где предел.
///
/// Зачем повторы: сеть на производстве нестабильная. Один потерянный пакет
/// не должен портить весь опрос — повторяем с нарастающей паузой.
class Poller {
  /// Сколько заданий выполняется одновременно.
  final int concurrency;

  /// Всего попыток на задание, включая первую.
  final int maxAttempts;

  final Duration initialRetryDelay;
  final Duration maxRetryDelay;

  const Poller({
    this.concurrency = 4,
    this.maxAttempts = 3,
    this.initialRetryDelay = const Duration(milliseconds: 300),
    this.maxRetryDelay = const Duration(seconds: 3),
  });

  /// Прогоняет [task] по всем [items], сохраняя порядок результатов.
  ///
  /// [isSuccess] позволяет считать ответ неуспешным и повторить его,
  /// даже если исключения не было (например, HTTP 500).
  /// [errorOf] достаёт текст ошибки из неуспешного значения.
  Future<List<Outcome<R>>> map<T, R>(
    List<T> items,
    Future<R> Function(T item) task, {
    bool Function(R value)? isSuccess,
    String Function(R value)? errorOf,
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final total = items.length;
    if (total == 0) return const [];

    final results = List<Outcome<R>?>.filled(total, null);
    var next = 0;
    var done = 0;

    final workers = math.min(concurrency, total);
    Future<void> worker() async {
      while (true) {
        if (isCancelled?.call() ?? false) return;
        // В Dart один изолят, переключения между операторами нет —
        // инкремент безопасен без блокировок.
        final index = next++;
        if (index >= total) return;

        results[index] = await _attempt(
          items[index],
          task,
          isSuccess: isSuccess,
          errorOf: errorOf,
          isCancelled: isCancelled,
        );

        done++;
        onProgress?.call(done, total);
      }
    }

    await Future.wait(List.generate(workers, (_) => worker()));
    return results.cast<Outcome<R>>();
  }

  Future<Outcome<R>> _attempt<T, R>(
    T item,
    Future<R> Function(T item) task, {
    bool Function(R value)? isSuccess,
    String Function(R value)? errorOf,
    bool Function()? isCancelled,
  }) async {
    var delay = initialRetryDelay;
    String? lastError;

    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        final value = await task(item);

        if (isSuccess == null || isSuccess(value)) {
          return Outcome.ok(value, attempt);
        }
        lastError = errorOf?.call(value) ?? 'неуспешный ответ';
      } catch (e) {
        lastError = e.toString();
      }

      if (attempt == maxAttempts) break;
      if (isCancelled?.call() ?? false) break;

      await Future<void>.delayed(delay);
      // Нарастающая пауза, но не больше maxRetryDelay.
      final grown = delay * 2;
      delay = grown > maxRetryDelay ? maxRetryDelay : grown;
    }

    return Outcome.fail(lastError ?? 'неизвестная ошибка', maxAttempts);
  }
}
