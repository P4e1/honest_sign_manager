import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:honest_sign_manager/services/poller.dart';
import 'package:honest_sign_manager/services/terminal_api.dart';
import 'package:honest_sign_manager/utils/terminal_address.dart';

/// Поддельный терминал.
///
/// [maxConcurrent] — сколько запросов устройство реально обрабатывает
/// одновременно; остальные ждут. Так ведёт себя слабое железо.
class MockTerminal {
  final HttpServer _server;
  final Duration latency;
  final int maxConcurrent;

  int requests = 0;

  /// Сколько запросов реально обрабатывается прямо сейчас.
  int active = 0;
  int peakActive = 0;

  /// Очередь ожидающих: семафор на [maxConcurrent] мест.
  final _waiting = <Completer<void>>[];

  MockTerminal._(this._server, this.latency, this.maxConcurrent) {
    _server.listen(_handle);
  }

  static Future<MockTerminal> start({
    Duration latency = const Duration(milliseconds: 10),
    int maxConcurrent = 4,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return MockTerminal._(server, latency, maxConcurrent);
  }

  String get url => 'http://127.0.0.1:${_server.port}/api';

  /// Захватывает место в семафоре. Ожидающие не считаются активными.
  Future<void> _acquire() async {
    if (active < maxConcurrent) {
      active++;
      peakActive = math.max(peakActive, active);
      return;
    }
    final completer = Completer<void>();
    _waiting.add(completer);
    await completer.future;
    // Место передаётся «из рук в руки»: active не уменьшался в _release.
    peakActive = math.max(peakActive, active);
  }

  void _release() {
    if (_waiting.isNotEmpty) {
      // Отдаём место следующему, не снижая счётчик.
      _waiting.removeAt(0).complete();
    } else {
      active--;
    }
  }

  Future<void> _handle(HttpRequest request) async {
    requests++;
    await _acquire();
    try {
      await Future<void>.delayed(latency);
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'count': 42}));
      await request.response.close();
    } finally {
      _release();
    }
  }

  void reset() {
    requests = 0;
    peakActive = 0;
  }

  Future<void> stop() async {
    for (final w in _waiting) {
      if (!w.isCompleted) w.complete();
    }
    await _server.close(force: true);
  }
}

Future<Duration> _poll({
  required String url,
  required int products,
  required int concurrency,
  required Dio dx,
}) async {
  final terminal = TerminalAddress.tryParse(url)!;
  final api = TerminalApi.withDio(dx);
  final poller = Poller(concurrency: concurrency, maxAttempts: 3);

  final watch = Stopwatch()..start();
  final results = await poller.map(
    List.generate(products, (i) => i + 1),
    (id) => api.countFreeCodes(terminal: terminal, productId: id),
    isSuccess: (r) => r.ok,
    errorOf: (r) => r.error ?? 'ошибка',
  );
  watch.stop();

  expect(results.where((r) => !r.ok).length, 0,
      reason: 'ни один запрос не должен падать');
  return watch.elapsed;
}

void main() {
  const productCount = 165;

  test('Нагрузка: подбор параллельности', () async {
    final t = await MockTerminal.start(
      latency: const Duration(milliseconds: 10),
      maxConcurrent: 4,
    );
    addTearDown(t.stop);

    // ignore: avoid_print
    print('\n=== $productCount товаров, задержка терминала 10 мс, '
        'устройство держит 4 запроса ===');

    final timings = <int, Duration>{};
    // ignore: avoid_print
    print('  пул |    время | пик на устройстве | ускорение');
    for (final c in [1, 2, 4, 8, 16]) {
      t.reset();
      final elapsed = await _poll(
        url: t.url,
        products: productCount,
        concurrency: c,
        dx: TerminalApi.createDio('test-token'),
      );
      timings[c] = elapsed;
      final speedup = (timings[1]!.inMilliseconds / elapsed.inMilliseconds);
      // ignore: avoid_print
      print('  ${c.toString().padLeft(3)} | '
          '${elapsed.inMilliseconds.toString().padLeft(6)} мс | '
          '${t.peakActive.toString().padLeft(17)} | '
          '${speedup.toStringAsFixed(1)}x');
    }

    // Параллельность обязана давать выигрыш.
    expect(timings[4]!.inMilliseconds, lessThan(timings[1]!.inMilliseconds));
    expect(timings[8]!.inMilliseconds, lessThan(timings[1]!.inMilliseconds));

    // Выше 4 (предел устройства) выигрыша почти нет — это и есть вывод
    // для архитектуры: пул больше возможностей терминала бесполезен.
    final t8 = timings[8]!.inMilliseconds;
    final t16 = timings[16]!.inMilliseconds;
    expect(t16, greaterThan(t8 * 0.7),
        reason: 'выше предела устройства время не улучшается');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('Нагрузка: 4 терминала × 165 товаров = 660 запросов', () async {
    final terminals = <MockTerminal>[];
    for (var i = 0; i < 4; i++) {
      terminals.add(await MockTerminal.start(
        latency: const Duration(milliseconds: 20),
        maxConcurrent: 4,
      ));
    }
    addTearDown(() async {
      for (final t in terminals) {
        await t.stop();
      }
    });

    final watch = Stopwatch()..start();

    // По терминалу на «воркер»: у каждого свой Dio и свой пул.
    await Future.wait([
      for (final t in terminals)
        () async {
          final api = TerminalApi.withDio(TerminalApi.createDio('test-token'));
          const poller = Poller(concurrency: 4, maxAttempts: 3);
          final address = TerminalAddress.tryParse(t.url)!;
          final res = await poller.map(
            List.generate(productCount, (i) => i + 1),
            (id) => api.countFreeCodes(terminal: address, productId: id),
            isSuccess: (r) => r.ok,
            errorOf: (r) => r.error ?? 'ошибка',
          );
          expect(res.where((r) => !r.ok).length, 0);
        }(),
    ]);

    watch.stop();

    final total = terminals.fold<int>(0, (a, t) => a + t.requests);
    // ignore: avoid_print
    print('\n=== 4 терминала × $productCount товаров = $total запросов ===');
    // ignore: avoid_print
    print('  всего времени: ${watch.elapsed.inMilliseconds} мс');
    // ignore: avoid_print
    print('  на терминал: ~${(watch.elapsed.inMilliseconds / 4).round()} мс');

    expect(total, 4 * productCount);
    expect(watch.elapsed.inSeconds, lessThan(30));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('Повторы: каждый сбой чинится повтором', () async {
    // Каждый уникальный путь падает ровно один раз, потом отвечает успешно.
    // Так проверяется именно механизм повтора, без случайности.
    final failedOnce = <String>{};
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    var attemptsTotal = 0;
    server.listen((request) async {
      attemptsTotal++;
      final path = request.uri.path;
      if (failedOnce.add(path)) {
        request.response.statusCode = 500;
        await request.response.close();
        return;
      }
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'count': 7}));
      await request.response.close();
    });

    final address =
        TerminalAddress.tryParse('http://127.0.0.1:${server.port}/api')!;
    final api = TerminalApi.withDio(TerminalApi.createDio('test-token'));
    const poller = Poller(
      concurrency: 4,
      maxAttempts: 3,
      initialRetryDelay: Duration(milliseconds: 10),
    );

    const count = 30;
    final results = await poller.map(
      List.generate(count, (i) => i + 1),
      (id) => api.countFreeCodes(terminal: address, productId: id),
      isSuccess: (r) => r.ok,
      errorOf: (r) => r.error ?? 'ошибка',
    );

    final failed = results.where((r) => !r.ok).length;
    final retried = results.where((r) => r.attempts > 1).length;

    // ignore: avoid_print
    print('\n=== Повторы после сбоя ===');
    // ignore: avoid_print
    print('  заданий: $count, сбоев после повторов: $failed');
    // ignore: avoid_print
    print('  сбой с первого раза у: $retried');
    // ignore: avoid_print
    print('  всего HTTP-запросов: $attemptsTotal');

    expect(failed, 0, reason: 'один сбой должен чиниться повтором');
    expect(retried, count, reason: 'каждое задание падало ровно раз');
    expect(results.every((r) => r.attempts == 2), isTrue);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('Отмена: опрос останавливается по флагу', () async {
    final t = await MockTerminal.start(
      latency: const Duration(milliseconds: 5),
      maxConcurrent: 2,
    );
    addTearDown(t.stop);

    var cancelled = false;
    final api = TerminalApi.withDio(TerminalApi.createDio('test-token'));
    final address = TerminalAddress.tryParse(t.url)!;
    const poller = Poller(concurrency: 2, maxAttempts: 1);

    final watch = Stopwatch()..start();
    await poller.map(
      List.generate(productCount, (i) => i + 1),
      (id) async {
        if (watch.elapsedMilliseconds > 60) cancelled = true;
        return api.countFreeCodes(terminal: address, productId: id);
      },
      isSuccess: (r) => r.ok,
      errorOf: (r) => r.error ?? 'ошибка',
      isCancelled: () => cancelled,
    );

    // ignore: avoid_print
    print('\n=== Отмена ===');
    // ignore: avoid_print
    print('  успели запросить: ${t.requests} из $productCount');
    expect(t.requests, lessThan(productCount),
        reason: 'после отмены запросы не должны продолжаться');
  }, timeout: const Timeout(Duration(minutes: 2)));
}
