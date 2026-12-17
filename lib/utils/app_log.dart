import 'dart:io';

/// Подробный лог работы с терминалом.
///
/// Включается и выключается одной строкой — [kLogEnabled]. Когда он включён, в
/// консоль уходит каждый шаг изъятия и каждый HTTP-запрос к терминалу. Это
/// единственный способ увидеть, что именно происходит на живом терминале: в UI
/// попадает только итог, а причина отказа остаётся в ответе устройства.
///
/// Один и тот же вызов работает и в приложении, и в тестах: обычный print виден и
/// там, и там. Ничего не пишется в файл специально — при падении посреди изъятия
/// файл не нужен, нужен последний ответ терминала.
const bool kLogEnabled = true;

/// Сколько символов тела ответа печатать. Полная страница истории — сотни
/// килобайт, в консоли она бесполезна; причина отказа всегда в начале.
const int kLogBodyLimit = 300;

/// Сколько последних строк помнить в памяти — для кнопки «скопировать лог».
const int kLogRingLimit = 4000;

/// Теги, чтобы вывод можно было фильтровать в консоли по одному слову.
class LogTag {
  static const withdraw = 'ИЗЪЯТИЕ';
  static const history = 'ИСТОРИЯ';
  static const probe = 'КАРТОЧКИ';
  static const http = 'ТЕРМИНАЛ';
  static const routes = 'ФОРМАТ';
  static const count = 'СЧЁТЧИК';
  static const remove = 'УДАЛЕНИЕ';
  static const db = 'БАЗА';
}

final Stopwatch _clock = Stopwatch()..start();
final List<String> _ring = <String>[];

/// Одна строка лога. Метка времени считается от запуска процесса: по ней видно,
/// где именно изъятие простояло минуты.
void logLine(String tag, String message) {
  if (!kLogEnabled) return;
  final ms = _clock.elapsedMilliseconds;
  final mm = (ms ~/ 60000).toString().padLeft(2, '0');
  final ss = ((ms ~/ 1000) % 60).toString().padLeft(2, '0');
  final fff = (ms % 1000).toString().padLeft(3, '0');
  final line = '[$mm:$ss.$fff] ${tag.padRight(9)} ${message.replaceAll('\n', ' ⏎ ')}';
  // ignore: avoid_print
  print(line);
  _ring.add(line);
  if (_ring.length > kLogRingLimit) _ring.removeAt(0);
}

/// Заголовок этапа: по нему в консоли видно границы шагов изъятия.
void logStage(String tag, String title) =>
    logLine(tag, '──── $title ────');

/// Короткое представление тела ответа для лога.
String logPreview(Object? data) {
  if (data == null) return 'null';
  final text = data is String ? data : data.toString();
  if (text.length <= kLogBodyLimit) return text;
  return '${text.substring(0, kLogBodyLimit)}… (всего ${text.length} симв.)';
}

/// Весь накопленный лог — на случай, если оператору нужно переслать его целиком.
String get logDump => _ring.join('\n');

void logClear() => _ring.clear();

/// Пишет ли лог в файл — в приложении полезно при разборе после перезапуска, в
/// тестах не нужно. Включается переменной окружения HONEST_LOG_FILE.
const bool kLogToFile = false;

/// Дубль в файл рядом с приложением: консоль у оператора закрывается вместе с
/// программой, а файл остаётся.
void logToFile(String message) {
  if (!kLogToFile || !kLogEnabled) return;
  try {
    File('honest_sign_manager.log')
        .writeAsStringSync('${DateTime.now().toIso8601String()} $message\n',
            mode: FileMode.append, flush: true);
  } catch (_) {
    // Лог не должен ронять изъятие.
  }
}
