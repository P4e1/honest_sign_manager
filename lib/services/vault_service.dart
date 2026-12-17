import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/code_type.dart';
import '../models/labeling_record.dart';
import '../models/marking_code.dart';
import '../models/vault.dart';
import '../services/code_processor.dart';
import '../services/database_service.dart';
import '../services/settings_service.dart';
import '../services/terminal_api.dart';
import '../utils/app_log.dart';
import '../utils/terminal_address.dart';

class VaultResult {
  final bool ok;
  final String message;
  final Withdrawal? withdrawal;

  const VaultResult(this.ok, this.message, [this.withdrawal]);
}

/// Изъятие кодов с терминала во временный файл и возврат обратно.
///
/// Зачем: терминал не даёт менять справочник товаров, пока на нём есть
/// загруженные коды. Поэтому коды снимаются, товары правятся, коды
/// возвращаются.
///
/// Где хранится файл:
///   <локально>/vault/<id>.json                    — всегда, сразу
///   <шара>/store/withdrawals/<id>.json            — если шара доступна
///   <шара>/store/withdrawals/<id>.restored.json   — отметка о возврате
///
/// Локальный файл пишется ДО удаления с терминала, чтобы коды не потерялись,
/// даже если связь оборвётся посреди операции.
class VaultService {
  final DatabaseService _db;
  final SettingsService _settings;

  VaultService(this._db, this._settings);

  // ─── Пути ───────────────────────────────────────────────────────────────────

  Future<Directory> _localDir() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory(p.join(base.path, 'vault'));
    await dir.create(recursive: true);
    return dir;
  }

  Directory? _sharedDir() {
    final root = _settings.storePath.trim();
    if (root.isEmpty) return null;
    return Directory(p.join(root, 'store', 'withdrawals'));
  }

  // ─── Список изъятий ─────────────────────────────────────────────────────────

  /// Все изъятия: локальные + с шары. При совпадении ID побеждает шара.
  Future<List<Withdrawal>> listWithdrawals() async {
    final byId = <String, Withdrawal>{};

    Future<void> scan(Directory dir, String source) async {
      if (!await dir.exists()) return;
      await for (final e in dir.list()) {
        if (e is! File) continue;
        final name = p.basename(e.path);
        if (!name.endsWith('.json')) continue;
        if (name.endsWith('.restored.json')) continue;
        if (name.endsWith('.progress.json')) continue;

        try {
          final json = jsonDecode(await e.readAsString(encoding: utf8))
              as Map<String, dynamic>;
          final id = json['withdrawalId'] as String? ??
              p.basenameWithoutExtension(name);
          final restoredFile =
              File(p.join(dir.path, '$id.restored.json'));
          final restoredAt = await restoredFile.exists()
              ? DateTime.tryParse(
                  (jsonDecode(await restoredFile.readAsString(encoding: utf8))
                          as Map<String, dynamic>)['restoredAt']
                      as String? ??
                  '')
              : null;

          byId[id] = Withdrawal.fromJson(
            json,
            filePath: e.path,
            source: source,
          ).copyWith(restoredAt: restoredAt);
        } catch (_) {
          // Битый файл — пропускаем.
        }
      }
    }

    await scan(await _localDir(), 'Локально');
    final shared = _sharedDir();
    if (shared != null) await scan(shared, 'Файловый сервер');

    final list = byId.values.toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return list;
  }

  Future<List<Withdrawal>> withdrawalsFor(String terminalKey) async =>
      (await listWithdrawals())
          .where((w) => w.terminalKey == terminalKey)
          .toList();

  /// Полное содержимое изъятия — вместе с кодами.
  Future<VaultFile?> loadVault(Withdrawal withdrawal) async {
    final candidates = <String>[
      withdrawal.filePath,
      if (_sharedDir() != null)
        p.join(_sharedDir()!.path, '${withdrawal.withdrawalId}.json'),
      p.join((await _localDir()).path, '${withdrawal.withdrawalId}.json'),
    ];

    for (final path in candidates) {
      if (path.isEmpty) continue;
      final file = File(path);
      if (!await file.exists()) continue;
      try {
        final json = jsonDecode(await file.readAsString(encoding: utf8))
            as Map<String, dynamic>;
        return VaultFile.fromJson(json);
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  /// Сколько кодов в изъятии не имеют типа товара — ни в файле, ни в записи
  /// истории. Если больше нуля, перед возвратом нужно выбрать тип вручную.
  Future<int> untypedCount(Withdrawal withdrawal) async {
    final vault = await loadVault(withdrawal);
    if (vault == null) return 0;
    final records = await _db.getRecordsByStoreIds(
        vault.codes.map((c) => c.storeId).where((s) => s.isNotEmpty).toSet());
    final typed = {
      for (final r in records)
        if (CodeType.fromApiValue(r.codeType) != null) r.storeId,
    };
    return vault.codes
        .where((c) =>
            CodeType.fromApiValue(c.type) == null && !typed.contains(c.storeId))
        .length;
  }

  // ─── Изъятие ────────────────────────────────────────────────────────────────

  /// Снимает с терминала все коды, известные по истории выгрузок,
  /// и сохраняет их в файл. Возвращает результат с созданным изъятием.
  Future<VaultResult> withdraw({
    required TerminalAddress terminal,
    String? reason,
    void Function(int done, int total)? onProgress,
    void Function(String text)? onStatus,
  }) async {
    final token = _settings.token;
    if (token.isEmpty) {
      return const VaultResult(false, 'Не задан токен авторизации');
    }

    final api = TerminalApi(token);
    // Формат запроса карточки подбирается заново на каждое изъятие: терминал могли
    // перепрошить, а закэшированный промах иначе тянулся бы через все запуски.
    TerminalApi.forgetCodeRoute(terminal.key);
    logStage(LogTag.withdraw, 'изъятие на ${terminal.baseUrl}');

    // 1. Кандидаты — все коды из истории выгрузок этого терминала.
    onStatus?.call('Чтение кодов из локальной базы…');
    final dbWatch = Stopwatch()..start();
    final loaded = await _db.getLoadedCodesForTerminal(terminal.key);
    final known = await _db.getKnownCodesForTerminal(terminal.key);
    dbWatch.stop();
    onStatus?.call('Из базы прочитано кодов: ${loaded.length}, '
        '${dbWatch.elapsedMilliseconds} мс');
    logLine(LogTag.db, 'кодов в базе: загруженных ${loaded.length}, '
        'известных ${known.length}, за ${dbWatch.elapsedMilliseconds} мс');
    if (known.isEmpty) {
      logLine(LogTag.withdraw, 'останов: на терминале нет кодов в истории');
      return const VaultResult(
          false, 'На этом терминале нет кодов в истории — снимать нечего');
    }

    // 2. Оставляем только то, что на терминале ещё не использовано.
    //
    // История выгрузок хранит всё, что мы когда-либо загрузили, а часть
    // этих кодов терминал уже напечатал на товаре. Если снять и потом
    // вернуть их, напечатанные коды снова станут свободными — это и есть
    // дубликаты. Поэтому всё, что есть в истории печати терминала
    // (Ready, Locked, Cancelled), не трогаем. Если историю получить не
    // удалось, изымать нельзя: иначе проверка бессмысленна.
    //
    // Историю берём ЗА ВСЁ ВРЕМЯ, без ограничения по дате: печать могла
    // случиться раньше самой старой загрузки этого терминала, и любой
    // отсекающий период оставлял бы часть напечатанных кодов снятыми.
    final used = await _fetchUsedKi(
      api,
      terminal,
      onStatus: onStatus,
    );
    // История печати — не единственный способ отличить свободный код от
    // напечатанного: то же самое умеет карточка кода (GET /codes/{code}).
    // Поэтому неудача с историей больше не блокирует изъятие: ниже каждый код
    // проверяется карточкой, просто это дольше.
    final historyMissing = used.ki == null;
    logLine(
      LogTag.history,
      historyMissing
          ? 'история печати НЕ загрузилась: ${used.error} — проверяем карточками'
          : 'история печати: ${used.ki!.length} напечатанных кодов',
    );
    String? historyNote;
    final usedKi = used.ki ?? const <String>{};
    if (historyMissing) {
      historyNote = 'История печати не загрузилась (${used.error}). '
          'Коды проверены поштучно карточками — это дольше, но так же точно.';
      onStatus?.call(historyNote);
    }

    final seen = <String>{};
    final codes = <MarkingCode>[];
    var skippedDuplicates = 0;
    for (final code in loaded) {
      final ki = CodeProcessor.kiOf(code.raw);
      if (usedKi.contains(ki)) {
        continue;
      } else if (!seen.add(ki)) {
        skippedDuplicates++;
      } else {
        codes.add(code);
      }
    }

    // Напечатанные коды тоже нужно убрать с терминала: пока они там, он не даёт
    // удалять товары (внешний ключ honest_sign_code → product). В файл они
    // не пишутся и не возвращаются, поэтому дубликатов не будет.
    final printedSeen = <String>{};
    final printed = <MarkingCode>[];
    for (final code in known) {
      final ki = CodeProcessor.kiOf(code.raw);
      if (usedKi.contains(ki) && printedSeen.add(ki)) printed.add(code);
    }

    if (codes.isEmpty) {
      if (printed.isEmpty) {
        return const VaultResult(
            false, 'Снимать нечего: на терминале нет кодов из истории выгрузок.');
      }
      final res = await _deletePrinted(api, terminal, printed, onStatus);
      if (res.error != null) {
        return VaultResult(
          false,
          'Свободных кодов нет. Напечатанные удалены не все: '
          '${res.deleted} из ${printed.length} (${res.error}).\n'
          'Повторите «Снять все коды в файл» — удалятся только оставшиеся.',
        );
      }
      return VaultResult(
        true,
        'Свободных кодов на терминале нет — файл изъятия не создан.\n'
        'Удалено напечатанных кодов: ${res.deleted}. Возвращать их не нужно.',
      );
    }

    final records = {
      for (final r in await _db.getRecordsByIds(
          codes.map((c) => c.recordId).toSet()))
        r.id!: r,
    };

    final now = DateTime.now();
    final withdrawalId = _newId(now);

    final vaultCodes = <VaultCode>[];
    for (final code in codes) {
      final record = records[code.recordId];
      vaultCodes.add(VaultCode(
        raw: code.raw,
        base64: code.base64,
        productId: record?.productId ?? 0,
        productName: record?.productName ?? '',
        storeId: record?.storeId ?? '',
        uploadedAt: record?.uploadedAt.toIso8601String() ?? '',
        type: record?.codeType,
      ));
    }

    // 2а. Сверка с терминалом: сколько свободных кодов он сам считает по товарам.
    //
    // Проверка выше отсекает напечатанное по истории печати, но история может быть
    // неполной: код напечатан раньше, чем появилась история, помечен дефектным или
    // израсходован другим устройством. Такой код оставался в базе свободным,
    // попадал в файл, а после возврата снова становился NEW — остаток на терминале
    // вырастал. Поэтому снимаем счётчик свободных кодов по каждому товару и там,
    // где база считает больше терминала, проверяем коды поштучно карточкой кода.
    // В файл попадают только коды, которые терминал подтвердил как свободные.
    onStatus?.call('Сверка остатков с терминалом…');
    final counts =
        await _readFreeCounts(api, terminal, vaultCodes, onStatus: onStatus);
    final freeCounts = counts.counts;
    logLine(
      LogTag.count,
      'счётчик свободных: опрошено ${counts.total} товаров, отказов ${counts.failed}'
      '${freeCounts.isEmpty ? '' : ', свободных ${freeCounts.values.fold<int>(0, (a, b) => a + b)}'}'
      '${counts.diag == null ? '' : ' — ${counts.diag}'}',
    );

    // Истории нет и терминал не ответил ни на один счётчик — проверять карточки
    // бессмысленно: это тысячи запросов к устройству, которое уже молчит.
    // Когда история загрузилась, счётчик нужен только для сверки остатка, и его
    // молчание изъятие не отменяет.
    if (historyMissing && counts.total > 0 && counts.failed == counts.total) {
      return VaultResult(
        false,
        'Изъятие не выполнено, ни один код не тронут: терминал не отвечает.\n'
        '${counts.diag}\n'
        'Повторите операцию — проверка начнётся заново, файл не создавался.',
      );
    }

    logStage(LogTag.probe,
        'сверка карточками: кандидатов ${vaultCodes.length}, '
        'полная проверка ${historyMissing ? 'да (истории нет)' : 'нет'}');
    final check = await _verifyFreeCodes(
      api: api,
      terminal: terminal,
      codes: vaultCodes,
      freeCounts: freeCounts,
      // Истории нет — счётчику верить недостаточно: он показывает, сколько
      // свободных кодов на терминале, но не какие именно. Проверяем все.
      verifyAll: historyMissing,
      onStatus: onStatus,
      onProgress: onProgress,
    );
    // Непроверенный код не «свободен». Раньше отказ карточки оставлял его в файле, и
    // напечатанный код мог уехать в изъятие как свободный — это ошибка маркировки,
    // а не простой. Поэтому любой невыясненный код останавливает изъятие целиком,
    // была история печати или нет.
    logLine(
      LogTag.probe,
      'сверка готова: проверено ${check.checked}, '
      'отказов ${check.failed}${check.rejected ? ' (запрос отклонён терминалом)' : ''}, '
      'не свободны ${check.excluded.length}, '
      'напечатанных КИ ${check.printedKi.length}, остановлено ${check.aborted}'
      '${check.diag == null ? '' : ' — ${check.diag!.replaceAll('\n', ' / ')}'}',
    );
    if (check.failed > 0) {
      logLine(LogTag.withdraw, 'изъятие остановлено на сверке: ни один код не будет снят');
      final head = check.rejected
          ? 'Изъятие не выполнено, ни один код не тронут: терминал отвечает, но '
              'отклоняет запрос карточки кода — ${check.failed} из ${check.checked}. '
              'Это ошибка в самом запросе, а не в связи: повтор и более медленный '
              'темп ничего не изменят.'
          : 'Изъятие не выполнено, ни один код не тронут: терминал не ответил по '
              '${check.failed} из ${check.checked} кодов.';
      final why = historyMissing
          ? 'Без истории печати состояние этих кодов иначе не узнать.'
          : 'В файл они попали бы как свободные, а это может быть напечатанный код.';
      final parts = <String>[
        '$head $why',
        if (check.diag != null) check.diag!,
        if (historyMissing && used.error != null)
          'История печати: ${used.error}.',
        check.rejected
            ? 'Файл не создавался. Покажите это сообщение разработчику: по коду '
                'ответа терминала видно, какое поле запроса он не принимает.'
            : 'Повторите операцию — проверка начнётся заново, файл не создавался.',
      ];
      return VaultResult(false, parts.join('\n'));
    }
    if (check.excluded.isNotEmpty) {
      vaultCodes.removeWhere((c) => check.excluded.contains(c.base64));
    }

    if (vaultCodes.isEmpty) {
      final res =
          await _deletePrinted(api, terminal, [...codes, ...printed], onStatus);
      final detail = res.error == null
          ? 'Удалено с терминала кодов: ${res.deleted}.'
          : 'Удалено кодов: ${res.deleted} из ${codes.length + printed.length} '
              '(${res.error}).';
      return VaultResult(
        res.error == null,
        'После сверки с терминалом свободных кодов не осталось: все коды из базы '
        'он считает напечатанными или бракованными.\n'
        '$detail\n'
        'Файл изъятия не создан — возвращать нечего.',
      );
    }

    final vault = VaultFile(
      withdrawalId: withdrawalId,
      terminalKey: terminal.key,
      terminalUrl: terminal.baseUrl,
      createdAt: now,
      author: _userName(),
      machine: Platform.localHostname,
      reason: (reason != null && reason.trim().isNotEmpty)
          ? reason.trim()
          : null,
      codes: vaultCodes,
      productCounts: freeCounts,
      countsTakenAt: now,
    );

    // 3. Сначала сохраняем файл — до любого удаления.
    final localFile = File(
        p.join((await _localDir()).path, '$withdrawalId.json'));
    var sharedWritten = await _writeVaultFiles(vault);

    // 4. Удаляем коды с терминала пачками.
    //
    // Удаляем ровно то, что записали в файл ([vaultCodes]), а не весь список из
    // базы: коды, которые сверка признала напечатанными или неподтверждёнными,
    // остаются на терминале. Раньше в удаление уходил [codes], и такие коды
    // исчезали с терминала, не попав ни в файл, ни в возврат — потеря маркировки.
    final batchSize = _settings.batchSize;
    final batches = CodeProcessor.chunk(vaultCodes, batchSize);

    var deleted = 0;
    logStage(LogTag.remove,
        'удаление: ${vaultCodes.length} кодов, пачка $batchSize, пачек ${batches.length}');
    for (var i = 0; i < batches.length; i++) {
      final batch = batches[i];
      final res = await api.deleteCodes(
        terminal: terminal,
        base64Codes: batch.map((c) => c.base64).toList(),
      );
      logLine(
        LogTag.remove,
        'пачка ${i + 1}/${batches.length} (${batch.length} кодов) → '
        '${res.ok ? 'ок' : 'ОТКАЗ ${res.statusCode ?? '—'}: ${res.error}'}',
      );

      if (!res.ok) {
        // Не удалось — убираем файл, чтобы не путать с успешным изъятием.
        // Коды остаются в базе, повтор можно сделать сразу.
        await _deleteFiles(withdrawalId);
        final detail = res.statusCode == null
            ? res.error
            : 'HTTP ${res.statusCode}: ${res.error}';
        return VaultResult(
          false,
          'Удаление прервалось на пачке ${i + 1} из ${batches.length} '
          '($detail).\n'
          'Уже удалено кодов: $deleted из ${codes.length}.\n'
          'Файл изъятия не создан, повторите операцию — '
          'она обработает оставшиеся коды.',
        );
      }

      deleted += batch.length;
      onProgress?.call(deleted, codes.length);
    }

    // 5. Помечаем записи как изъятые.
    // Проверяем, что терминал действительно удалил коды: «успешный» ответ
    // ещё не значит, что код снят (например, он занят заданием печати).
    var notDeleted = 0;
    final stayed = await _verifyDeletion(
      api: api,
      terminal: terminal,
      codes: vaultCodes,
      freeCounts: freeCounts,
      onStatus: onStatus,
    );
    logLine(
      LogTag.remove,
      'проверка удаления: осталось на терминале ${stayed.left.length}, '
      'отказов ${stayed.failed} из ${stayed.checked}',
    );
    if (stayed.left.isNotEmpty) {
      notDeleted = stayed.left.length;
      vaultCodes.removeWhere((c) => stayed.left.contains(c.base64));
      sharedWritten = await _writeVaultFiles(vault);
    }

    if (vaultCodes.isEmpty) {
      await _deleteFiles(withdrawalId);
      return const VaultResult(
        false,
        'Терминал не удалил ни один снятый код — файл изъятия не создан.\n'
        'Коды остались на терминале, остаток по ним не изменился. '
        'Повторите изъятие; если ошибка повторяется, проверьте, не висит ли '
        'задание печати.',
      );
    }

    await _db.markWithdrawn(
        vaultCodes.map((c) => c.storeId).where((s) => s.isNotEmpty).toSet());

    logLine(LogTag.remove, 'удаление напечатанных: ${printed.length} кодов');
    // Коды, которые карточка признала занятыми (напечатаны или брак), в файл не
    // попадают, но остаться на терминале не должны: пока на нём есть хоть один код,
    // товары править нельзя — а изъятие делается ровно ради этого.
    final cardPrinted = <MarkingCode>[];
    final cardPrintedKi = <String>{};
    for (final code in codes) {
      final ki = CodeProcessor.kiOf(code.raw);
      if (!check.notFree.contains(code.base64)) continue;
      if (cardPrintedKi.add(ki)) cardPrinted.add(code);
    }
    logLine(LogTag.remove,
        'карточка признала занятыми ${cardPrinted.length} кодов — тоже снимаем');
    final printedResult = await _deletePrinted(
        api, terminal, [...printed, ...cardPrinted], onStatus);

    final skippedNote = StringBuffer();
    if (notDeleted > 0) {
      skippedNote.write('Терминал не удалил $notDeleted кодов — они остались на '
          'нём и в файл не записаны, их остаток не менялся.\n');
    }
    if (printed.isNotEmpty) {
      skippedNote.write('Удалено напечатанных: ${printedResult.deleted} из '
          '${printed.length} — в файл не записаны и возвращены не будут.\n');
    }
    if (printedResult.error != null) {
      skippedNote.write('Напечатанные удалены не все (${printedResult.error}). '
          'Повторите «Снять все коды в файл» — удалятся только оставшиеся.\n');
    }
    if (skippedDuplicates > 0) {
      skippedNote.write('Пропущено повторов в истории: $skippedDuplicates.\n');
    }

    final checkNote = StringBuffer();
    if (historyNote != null) checkNote.write('$historyNote\n');
    if (check.checked > 0) {
      checkNote.write('Сверка с терминалом: проверено карточек кодов '
          '${check.checked}, свободными признаны не все.\n');
    }
    if (check.excluded.isNotEmpty) {
      checkNote.write('Не записано в файл (терминал считает напечатанными или '
          'бракованными): ${check.excluded.length} — иначе после возврата остаток '
          'стал бы больше.\n');
    }
    if (check.failed > 0) {
      checkNote.write('Не удалось проверить карточек: ${check.failed} — оставлены '
          'как свободные.\n');
    }
    if (freeCounts.isNotEmpty) {
      final totalFree = freeCounts.values.fold<int>(0, (a, b) => a + b);
      checkNote.write('Терминал считает свободными: $totalFree '
          'по ${freeCounts.length} товар(ам).\n');
    }

    logLine(
      LogTag.withdraw,
      'итог: снято $deleted, в файле ${vaultCodes.length}, '
      'не удалено терминалом $notDeleted, '
      'напечатанные удалены ${printedResult.error == null ? 'да' : 'НЕТ: ${printedResult.error}'}',
    );
    return VaultResult(
      printedResult.error == null,
      'Снято кодов: $deleted.\n'
      '$skippedNote'
      '$checkNote'
      'Файл: ${localFile.path}\n'
      '${sharedWritten ? 'Скопировано на файловый сервер.' : 'Файловый сервер недоступен — файл только локально.'}',
      Withdrawal(
        withdrawalId: withdrawalId,
        terminalKey: terminal.key,
        terminalUrl: terminal.baseUrl,
        filePath: localFile.path,
        codesCount: vaultCodes.length,
        createdAt: now,
        author: _userName(),
        reason: vault.reason,
        source: sharedWritten ? 'Файловый сервер' : 'Локально',
      ),
    );
  }

  // ─── Возврат ────────────────────────────────────────────────────────────────

  /// Возвращает коды изъятия на терминал, группируя их по товарам.
  Future<VaultResult> restore({
    required Withdrawal withdrawal,
    CodeType? fallbackType,
    void Function(int done, int total)? onProgress,
    void Function(String text)? onStatus,
  }) async {
    final token = _settings.token;
    if (token.isEmpty) {
      return const VaultResult(false, 'Не задан токен авторизации');
    }
    if (withdrawal.isRestored) {
      return VaultResult(false,
          'Эти коды уже возвращены ${_fmt(withdrawal.restoredAt!)}');
    }

    final terminal = TerminalAddress.tryParse(withdrawal.terminalUrl) ??
        TerminalAddress.tryParse(withdrawal.terminalKey);
    if (terminal == null) {
      return const VaultResult(false, 'Некорректный адрес терминала в изъятии');
    }

    final vault = await loadVault(withdrawal);
    if (vault == null || vault.codes.isEmpty) {
      return const VaultResult(false,
          'Файл изъятия не найден или пуст. Проверьте папку vault.');
    }

    final api = TerminalApi(token);

    // Файлы изъятия, созданные до исправления, могут содержать коды,
    // которые к тому моменту уже были напечатаны. Возвращать их нельзя:
    // они снова станут свободными и будут нанесены повторно. Поэтому
    // сверяемся с историей печати терминала и при возврате.
    final used = await _fetchUsedKi(api, terminal, onStatus: onStatus);

    // Без истории возвращать нельзя вслепую: уже напечатанный код снова стал бы
    // свободным. Но карточка кода отвечает на тот же вопрос, поэтому при
    // неудаче проверяем каждый код поштучно, а не отказываемся от возврата.
    String? historyNote;
    Set<String> usedKi;
    if (used.ki != null) {
      usedKi = used.ki!;
    } else {
      final probe = await _verifyFreeCodes(
        api: api,
        terminal: terminal,
        codes: vault.codes,
        freeCounts: const {},
        verifyAll: true,
        onStatus: onStatus,
      );
      if (probe.failed > 0) {
        return VaultResult(
          false,
          'Возврат не выполнен, на терминал ничего не загружено: терминал не '
          'ответил по ${probe.failed} из ${probe.checked} кодов, а без истории '
          'печати их состояние иначе не узнать.\n'
          'История печати: ${used.error}. Повторите операцию позже.',
        );
      }
      usedKi = probe.printedKi;
      historyNote = 'История печати не загрузилась (${used.error}). '
          'Коды проверены поштучно карточками: напечатанные пропущены, '
          'остальные возвращены.';
      onStatus?.call(historyNote);
    }

    // Коды, которые терминал принял при прошлой, прерванной попытке.
    final alreadyAccepted = await _readProgress(withdrawal.withdrawalId);

    // Не возвращаем коды тех записей, которые успели удалить в истории.
    final records = await _db.getRecordsByStoreIds(
        vault.codes.map((c) => c.storeId).where((s) => s.isNotEmpty).toSet());
    final deletedStoreIds = {
      for (final r in records)
        if (r.isDeleted) r.storeId,
    };

    // Тип товара обязателен в каждом коде. Берём его из файла изъятия, затем
    // из записи истории; для старых файлов, где тип не сохранялся, — тот,
    // что пользователь выбрал при возврате.
    final typeByStoreId = {
      for (final r in records)
        if (CodeType.fromApiValue(r.codeType) != null)
          r.storeId: CodeType.fromApiValue(r.codeType)!,
    };
    CodeType? typeOf(VaultCode c) =>
        CodeType.fromApiValue(c.type) ?? typeByStoreId[c.storeId] ?? fallbackType;

    final seen = <String>{};
    final toRestore = <VaultCode>[];
    final acceptedBefore = <VaultCode>[];
    var skippedDeleted = 0;
    var skippedPrinted = 0;
    var skippedDuplicates = 0;
    for (final code in vault.codes) {
      final ki = CodeProcessor.kiOf(code.raw);
      if (deletedStoreIds.contains(code.storeId)) {
        skippedDeleted++;
      } else if (usedKi.contains(ki)) {
        skippedPrinted++;
      } else if (!seen.add(ki)) {
        skippedDuplicates++;
      } else if (alreadyAccepted.contains(ki)) {
        acceptedBefore.add(code);
      } else {
        toRestore.add(code);
      }
    }

    final untyped = toRestore.where((c) => typeOf(c) == null).length;
    if (untyped > 0) {
      return VaultResult(
        false,
        'Возврат не выполнен: у $untyped код(ов) в файле изъятия не указан тип '
        'товара. Выберите «Весовой товар» или «Товар с фиксированным весом» '
        'и повторите возврат.',
      );
    }

    if (toRestore.isEmpty && acceptedBefore.isEmpty) {
      return VaultResult(
          false,
          'Возвращать нечего. Удалены в истории: $skippedDeleted, '
          'уже напечатаны на терминале: $skippedPrinted.');
    }

    // Группируем по товару: терминал принимает productId в каждом элементе.
    // Группы по паре (товар, тип): тип уходит в каждом элементе bulk.
    final byProduct = <(int, CodeType), List<VaultCode>>{};
    for (final code in toRestore) {
      byProduct.putIfAbsent((code.productId, typeOf(code)!), () => []).add(code);
    }

    final batchSize = _settings.batchSize;
    var restored = 0;
    final accepted = <VaultCode>[...acceptedBefore];

    // Замеры остатков вокруг возврата. Эталон — счётчик свободных кодов терминала:
    // после возврата их должно стать столько же, сколько было перед изъятием.
    // Считать «сколько загрузили» недостаточно: терминал мог не принять часть
    // кодов или принять их как новые, и остаток уезжал незамеченным.
    final preCounts = vault.productCounts;
    final countBefore = <int, int?>{};
    final countAfter = <int, int?>{};
    final uploadedByProduct = <int, int>{};

    for (final entry in byProduct.entries) {
      final (productId, codeType) = entry.key;
      if (productId <= 0) continue;
      final batches = CodeProcessor.chunk(entry.value, batchSize);

      if (!countBefore.containsKey(productId)) {
        countBefore[productId] = TerminalApi.parseCount(
          await api.countFreeCodes(terminal: terminal, productId: productId),
        );
      }

      for (var i = 0; i < batches.length; i++) {
        final batch = batches[i];
        final res = await api.uploadCodes(
          terminal: terminal,
          base64Codes: batch.map((c) => c.base64).toList(),
          productId: productId,
          codeType: codeType,
        );

        if (!res.ok) {
          final detail = res.statusCode == null
              ? res.error
              : 'HTTP ${res.statusCode}: ${res.error}';
          // Запоминаем принятое, чтобы повтор не загрузил эти коды второй раз.
          await _writeProgress(
            withdrawal.withdrawalId,
            {for (final c in accepted) CodeProcessor.kiOf(c.raw)},
          );
          return VaultResult(
            false,
            'Возврат прервался на товаре $productId (${codeType.apiValue}) '
            '(пачка ${i + 1} из ${batches.length}): $detail\n'
            'Возвращено кодов: ${accepted.length} из '
            '${toRestore.length + acceptedBefore.length}.\n'
            'Отметка о возврате не поставлена — можно повторить. '
            'Принятые терминалом коды запомнены и при повторе '
            'загружены не будут.',
          );
        }

        restored += batch.length;
        accepted.addAll(batch);
        uploadedByProduct.update(productId, (v) => v + batch.length,
            ifAbsent: () => batch.length);
        countAfter[productId] = TerminalApi.parseCount(
          await api.countFreeCodes(terminal: terminal, productId: productId),
        );
        onProgress?.call(restored, toRestore.length);
      }
    }

    // Отметка о возврате — и локально, и на шаре.
    await _writeRestoreMarker(withdrawal.withdrawalId, accepted.length);

    final storeIds =
        accepted.map((c) => c.storeId).where((s) => s.isNotEmpty).toSet();
    await _db.markRestored(storeIds);

    final skippedNote = StringBuffer();
    if (skippedPrinted > 0) {
      skippedNote.write('\nНе возвращено (уже напечатаны на терминале): '
          '$skippedPrinted.');
    }
    if (skippedDeleted > 0) {
      skippedNote.write('\nПропущено (записи удалены в истории): '
          '$skippedDeleted.');
    }
    if (skippedDuplicates > 0) {
      skippedNote.write('\nПропущено повторов в файле изъятия: '
          '$skippedDuplicates.');
    }
    if (acceptedBefore.isNotEmpty) {
      skippedNote.write('\nУже были приняты при прошлой попытке: '
          '${acceptedBefore.length}.');
    }
    final verifyNote = StringBuffer();
    if (uploadedByProduct.isNotEmpty) {
      final names = <int, String>{};
      for (final code in vault.codes) {
        if (code.productId > 0 && code.productName.isNotEmpty) {
          names.putIfAbsent(code.productId, () => code.productName);
        }
      }
      final mismatches = <String>[];
      var matched = 0;
      for (final entry in uploadedByProduct.entries) {
        final productId = entry.key;
        final after = countAfter[productId];
        if (after == null) continue;
        final before = countBefore[productId];
        final expected = preCounts[productId] ??
            (before == null ? null : before + entry.value);
        if (expected == null) continue;
        if (after == expected) {
          matched++;
          continue;
        }
        final delta = after - expected;
        final name = names[productId];
        mismatches.add('товар $productId${name == null ? '' : ' «$name»'}: '
            'ожидали $expected, на терминале $after '
            '(${delta > 0 ? '+' : ''}$delta)');
      }
      if (mismatches.isEmpty) {
        if (matched > 0) {
          verifyNote.write('\nОстатки после возврата совпали с замером: '
              '$matched товар(ов).');
        }
      } else {
        verifyNote.write('\nСверка остатков после возврата — расхождения:\n'
            '${mismatches.take(10).join('\n')}');
        if (mismatches.length > 10) {
          verifyNote.write('\n…и ещё ${mismatches.length - 10}.');
        }
      }
      if (preCounts.isEmpty) {
        verifyNote.write('\nВ файле изъятия нет замера остатков (старый формат): '
            'сверка идёт по числу загруженных кодов.');
      }
    }

    final historyNoteText = historyNote == null ? '' : '\n$historyNote';

    return VaultResult(
      true,
      'Возвращено кодов: ${accepted.length} на терминал '
      '${terminal.key}.$skippedNote$verifyNote$historyNoteText',
      withdrawal.copyWith(restoredAt: DateTime.now()),
    );
  }

  /// Сколько свободных кодов терминал считает по каждому товару.
  ///
  /// Это единственный независимый от базы источник правды об остатке: история
  /// выгрузок и история печати могут быть неполными, а счётчик — нет.
  ///
  /// Товары, по которым счётчик не ответил, в карту не попадают: сверка по ним
  /// просто не делается, поведение остаётся прежним. Вместе с картой отдаётся
  /// статистика отказов: если счётчик не ответил ни по одному товару, терминал
  /// не отвечает вообще, и проверять после этого тысячи карточек бессмысленно.
  Future<({Map<int, int> counts, int failed, int total, String? diag})>
      _readFreeCounts(
    TerminalApi api,
    TerminalAddress terminal,
    List<VaultCode> codes, {
    void Function(String text)? onStatus,
  }) async {
    final productIds = <int>{
      for (final code in codes)
        if (code.productId > 0) code.productId,
    };
    if (productIds.isEmpty) {
      return (counts: const <int, int>{}, failed: 0, total: 0, diag: null);
    }

    final counts = <int, int>{};
    final reasons = <String, int>{};
    var failed = 0;
    var done = 0;
    for (final productId in productIds) {
      final res = await api.countFreeCodes(
        terminal: terminal,
        productId: productId,
        receiveTimeout: probeTimeout,
      );
      final count = TerminalApi.parseCount(res);
      if (count == null) {
        failed++;
        _addReason(reasons, res, timeout: probeTimeout);
      } else {
        counts[productId] = count;
      }
      done++;
      if (done % 10 == 0) {
        onStatus?.call('Сверка остатков: $done из ${productIds.length} товаров');
      }
    }

    if (failed == 0) {
      return (
        counts: counts,
        failed: 0,
        total: productIds.length,
        diag: null,
      );
    }

    final diag = 'Счётчик свободных кодов не ответил по $failed из '
        '${productIds.length} товаров: ${_reasonsSummary(reasons)}';
    onStatus?.call(failed == productIds.length
        ? 'Терминал не отвечает: $diag'
        : '$diag — сверка по этим товарам не делалась');

    return (
      counts: counts,
      failed: failed,
      total: productIds.length,
      diag: diag,
    );
  }


  /// Сколько запросов карточек кодов выполняется одновременно.
  ///
  /// Терминал — слабое устройство: на восьми параллельных запросах он начинал
  /// отказывать на все подряд, и оператор видел «терминал не ответил по 3000 из
  /// 3000 кодов». Четыре запроса с паузой он держит.
  static int probeConcurrency = 4;

  /// До скольких запросов карточек разрешено разгоняться, если терминал отвечает без
  /// отказов.
  ///
  /// Старт всегда с [probeConcurrency]: сразу на восьми потоках терминал начинал
  /// отказывать. Дальше по одному: сорок ответов подряд без отказа — плюс поток,
  /// любой отказ — возврат к [probeConcurrency]. Так темп подстраивается под
  /// конкретный терминал, а не под худший из встречавшихся.
  static int probeMaxConcurrency = 10;

  /// Сколько ответов подряд без отказа нужно, чтобы добавить один поток.
  static const probeRampBatch = 40;

  /// Бюджет времени на одну карточку при расчёте срока на всю проверку.
  static const probeBudgetPerCode = Duration(milliseconds: 120);

  /// Нижняя граница срока на всю проверку карточками. «Сколько должно хватить»
  /// считается по [probeBudgetPerCode]; здесь только пол, чтобы короткая проверка не
  /// обрывалась из-за старого значения в десять минут.
  static Duration probeDeadline = const Duration(minutes: 10);

  /// Срок на проверку [total] карточек: [probeDeadline] или по бюджету на код, что
  /// больше.
  ///
  /// На 36 000 кодов это около 72 минут: раньше проверка вставала на десятой минуте,
  /// успев обойти три сотни, и оператор видел «не уложились в 10 мин».
  static Duration probeDeadlineFor(int total) {
    final budget = probeBudgetPerCode * (total < 1 ? 1 : total);
    return budget > probeDeadline ? budget : probeDeadline;
  }

  /// Пауза между запросами карточек в одном потоке. При отказе она растёт (см.
  /// `_CodeProbe._pause`), на чистом ходе держим её короткой: двадцать миллисекунд на
  /// быстром терминале заметно удлиняли обход.
  static Duration probePause = const Duration(milliseconds: 5);

  /// Пауза перед повтором отказавшего запроса.
  static Duration probeRetryPause = const Duration(milliseconds: 600);

  /// Сколько раз повторяем запрос карточки, прежде чем записать его в отказы.
  /// Один повтор лечит случайные обрывы, но не превращает мёртвый терминал в
  /// живой.
  static const probeRetries = 1;

  /// Серия отказов подряд, после которой проверка останавливается: терминал
  /// лёг, и остальные запросы вернут то же самое — нет смысла гонять их тысячи.
  static int probeMaxFailStreak = 12;

  /// Предел на всю проверку карточками — на случай, если терминал «жуёт»
  /// каждый запрос по полминуты.
  /// Срок ответа на один запрос карточки кода или счётчика.
  ///
  /// Отдельно от [historyPageTimeout]: странице истории 60 с нормально, а карточка,
  /// которая не ответила за 25 с, не ответит и за минуту — только задержит проверку.
  static Duration probeTimeout = const Duration(seconds: 25);

  /// Проверяет карточками кодов те товары, где база считает свободных больше,
  /// чем терминал.
  ///
  /// Проверяется не весь товар, а пока не найдётся ровно столько «не свободных»
  /// кодов, сколько составляет расхождение (`база − терминал`): этого
  /// достаточно, чтобы понять, кого исключить.
  ///
  /// Отдельного предела «не больше N проверок на товар» здесь нет намеренно:
  /// из-за него напечатанные коды, разбросанные по тысяче позиций, не успевали
  /// находиться — они оставались в файле изъятия, при возврате снова
  /// загружались свободными и остаток на терминале рос с каждым циклом
  /// изъятие → возврат.
  ///
  /// Исключаем код только при явном ответе терминала: 404 (кода нет — значит он
  /// и не был свободным) или известный статус напечатанного/брака. Любая
  /// неопределённость (сеть, неизвестный статус) оставляет код в файле:
  /// потерять свободный код хуже, чем вернуть лишний.
  ///
  /// Отказы терминала не сваливаются в одно «не ответил»: они считаются по
  /// видам (`summary`), а серия отказов подряд останавливает проверку, чтобы
  /// не гонять тысячи заведомо неуспешных запросов по мёртвому устройству.
  Future<({
    Set<String> excluded,
    Set<String> notFree,
    Set<String> printedKi,
    int checked,
    int failed,
    bool aborted,
    bool rejected,
    String? diag,
  })> _verifyFreeCodes({
    required TerminalApi api,
    required TerminalAddress terminal,
    required List<VaultCode> codes,
    required Map<int, int> freeCounts,
    bool verifyAll = false,
    void Function(String text)? onStatus,
    void Function(int done, int total)? onProgress,
  }) async {
    final dbCounts = <int, int>{};
    for (final code in codes) {
      if (code.productId <= 0) continue;
      dbCounts.update(code.productId, (v) => v + 1, ifAbsent: () => 1);
    }

    final missing = <int, int>{};
    if (verifyAll) {
      missing.addAll(dbCounts);
    } else {
      for (final entry in dbCounts.entries) {
        final onTerminal = freeCounts[entry.key];
        if (onTerminal == null) continue;
        final diff = entry.value - onTerminal;
        if (diff > 0) missing[entry.key] = diff;
      }
    }
    if (missing.isEmpty) {
      return (
        excluded: const <String>{},
        notFree: const <String>{},
        printedKi: const <String>{},
        checked: 0,
        failed: 0,
        aborted: false,
        rejected: false,
        diag: null,
      );
    }

    final total = missing.values.fold<int>(0, (a, b) => a + b);
    onStatus?.call(verifyAll
        ? 'Истории печати нет — проверяем карточкой каждый код ($total). '
            'Это дольше, но напечатанные в файл не попадут…'
        : 'На терминале на $total свободных кодов меньше, чем в базе. '
            'Проверяем каждый код — лишние в файл не попадут…');

    final left = Map<int, int>.from(missing);
    final queue = <VaultCode>[
      for (final code in codes)
        if ((left[code.productId] ?? 0) > 0) code,
    ];

    final excluded = <String>{};

    /// Коды, про которые терминал ответил «есть, но не свободен» — в отличие от
    /// отсутствующих (404), их надо снять с устройства: пока там есть хоть один код,
    /// товары править нельзя, а в файл они не попадают.
    final notFree = <String>{};
    final printedKi = <String>{};
    var next = 0;
    final probe = _CodeProbe(api, terminal,
        total: queue.length, onStatus: onStatus, onProgress: onProgress);

    Future<void> worker() async {
      while (true) {
        if (probe.stopped) return;
        if (next >= queue.length) return;
        await probe.slot();
        try {
          if (probe.stopped) return;
          if (next >= queue.length) return;
          final code = queue[next++];
          if ((left[code.productId] ?? 0) <= 0) continue;

          final res = await probe.card(code.base64);
          if (res == null) continue;
          if (!res.ok) {
            // 404 — кода на терминале нет, значит свободным он быть не может.
            excluded.add(code.base64);
            _decrease(left, code.productId);
            continue;
          }

          final state = TerminalApi.parseCodeState(res);
          if (!state.present || !state.free) {
            excluded.add(code.base64);
            if (state.present) notFree.add(code.base64);
            printedKi.add(CodeProcessor.kiOf(code.raw));
            _decrease(left, code.productId);
          }
        } finally {
          probe.release();
        }
      }
    }

    // Потоков заводим по потолку, а сколько работает одновременно — решает пул внутри
    // [_CodeProbe]: он добавляет поток на чистых ответах и откатывается на отказах.
    await Future.wait([
      for (var i = 0; i < probeMaxConcurrency; i++) worker(),
    ]);

    final unresolved = _positive(left);

    // Что именно отвечал терминал и отвечает ли он сейчас хоть на что-то:
    // без этого «терминал не ответил» ничего не говорит о причине.
    final diag = <String>[];
    if (probe.failed > 0) {
      diag.add('Отказы карточек кодов: ${probe.summary}');
      final health = await probe.health(
        codes.map((c) => c.productId).firstWhere((id) => id > 0,
            orElse: () => 0),
      );
      if (health.isNotEmpty) diag.add('Терминал сейчас: $health');
    }
    final abort = probe.abortNote;
    if (abort != null) diag.add(abort);

    if (unresolved > 0) {
      onStatus?.call(verifyAll
          ? 'Проверено ${probe.checked} кодов. Состояние $unresolved из них выяснить '
              'не удалось${probe.failed > 0 ? ' (отказов ${probe.failed})' : ''} — '
              'в файл попадают только подтверждённые свободные коды.'
          : 'Проверено ${probe.checked} кодов. Счётчик терминала расходится с '
              'фактическими карточками кодов на $unresolved — на изъятие это не '
              'влияет, в файл попадают только подтверждённые свободные коды.');
    }

    return (
      excluded: excluded,
      notFree: notFree,
      printedKi: printedKi,
      checked: probe.checked,
      failed: probe.failed,
      aborted: probe.stopped,
      rejected: probe.rejected > 0,
      diag: diag.isEmpty ? null : diag.join('\n'),
    );
  }
  /// Проверяет, что терминал действительно удалил коды, и возвращает те, что
  /// остались на нём.
  ///
  /// Бывает, что удаление проходит «успешно» (HTTP 200), а код продолжает
  /// лежать на терминале — например, он занят заданием печати. Такой код
  /// попадал в файл изъятия, при возврате загружался снова и создавал второй
  /// свободный код: остаток на терминале прибавлялся с каждым циклом.
  Future<({Set<String> left, int checked, int failed})> _verifyDeletion({
    required TerminalApi api,
    required TerminalAddress terminal,
    required List<VaultCode> codes,
    required Map<int, int> freeCounts,
    void Function(String text)? onStatus,
  }) async {
    final byProduct = <int, List<VaultCode>>{};
    for (final code in codes) {
      if (code.productId <= 0) continue;
      byProduct.putIfAbsent(code.productId, () => []).add(code);
    }
    if (byProduct.isEmpty) {
      return (left: const <String>{}, checked: 0, failed: 0);
    }

    // Сколько кодов по каждому товару терминал, судя по счётчику, оставил у себя.
    final quota = <int, int>{};
    final suspect = <VaultCode>[];
    for (final entry in byProduct.entries) {
      final before = freeCounts[entry.key];
      final after = TerminalApi.parseCount(
        await api.countFreeCodes(terminal: terminal, productId: entry.key),
      );
      if (before == null || after == null) {
        // Счётчик недоступен — проверяем все коды товара: это единственная
        // возможность узнать, что код не снят.
        quota[entry.key] = entry.value.length;
        suspect.addAll(entry.value);
        continue;
      }
      final remained = after - (before - entry.value.length);
      if (remained > 0) {
        quota[entry.key] = remained;
        suspect.addAll(entry.value);
      }
    }
    if (suspect.isEmpty) {
      return (left: const <String>{}, checked: 0, failed: 0);
    }

    onStatus?.call('Счётчик терминала снизился не на все снятые коды. Проверяем '
        '${suspect.length} кодов, чтобы они не попали в файл…');

    final left = <String>{};
    final found = <int, int>{};
    var next = 0;

    bool doneFor(int productId) =>
        (found[productId] ?? 0) >= (quota[productId] ?? 0);

    final probe =
        _CodeProbe(api, terminal, total: suspect.length, onStatus: onStatus);

    Future<void> worker() async {
      while (true) {
        if (probe.stopped) return;
        if (next >= suspect.length) return;
        await probe.slot();
        try {
          if (probe.stopped) return;
          if (next >= suspect.length) return;
          final code = suspect[next++];
          if (code.productId > 0 && doneFor(code.productId)) continue;

          final res = await probe.card(code.base64);
          if (res == null || !res.ok) continue;

          final state = TerminalApi.parseCodeState(res);
          if (state.present) {
            left.add(code.base64);
            found.update(code.productId, (v) => v + 1, ifAbsent: () => 1);
          }
        } finally {
          probe.release();
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < probeMaxConcurrency; i++) worker(),
    ]);

    if (probe.failed > 0) {
      onStatus?.call('Не удалось проверить ${probe.failed} из '
          '${probe.checked} кодов: ${probe.summary}');
    }

    return (left: left, checked: probe.checked, failed: probe.failed);
  }

  static int _positive(Map<int, int> values) =>
      values.values.fold<int>(0, (a, b) => a + (b > 0 ? b : 0));

  static void _decrease(Map<int, int> values, int key) {
    final next = (values[key] ?? 0) - 1;
    values[key] = next > 0 ? next : 0;
  }

  Future<({int deleted, String? error})> _deletePrinted(
    TerminalApi api,
    TerminalAddress terminal,
    List<MarkingCode> printed,
    void Function(String text)? onStatus,
  ) async {
    var deleted = 0;
    for (final batch in CodeProcessor.chunk(printed, _settings.batchSize)) {
      onStatus?.call(
          'Удаление напечатанных кодов: $deleted из ${printed.length}');
      final res = await api.deleteCodes(
        terminal: terminal,
        base64Codes: batch.map((c) => c.base64).toList(),
      );
      if (!res.ok) {
        final detail = res.statusCode == null
            ? res.error
            : 'HTTP ${res.statusCode}: ${res.error}';
        return (deleted: deleted, error: detail);
      }
      await _db.markCodesPrintedDeleted(
          [for (final c in batch) if (c.id != null) c.id!]);
      deleted += batch.length;
    }
    return (deleted: deleted, error: null);
  }

  // ─── Сверка с историей печати ────────────────────────────────────────

  /// Сколько записей просим за одну страницу истории. В тестах уменьшается.
  ///
  /// 1 000 оказалось слишком много: терминал собирал такую страницу дольше нашего
  /// срока ответа (на живом устройстве — больше 25 с), и история «не загружалась»
  /// целиком. Мелкая страница отдаётся быстрее; страниц становится больше, но ход
  /// обхода виден на экране.
  static int historyPageSize = 250;

  /// Предел обхода: 1 000 страниц по 1 000 записей — миллион записей истории.
  /// Если на терминале больше, обход прерывается и коды проверяются карточками.
  static const _historyMaxPages = 1000;

  /// Сколько страниц истории запрашивается одновременно. Страницы независимы,
  /// а на крупном терминале глубокие страницы отвечают секундами — по очереди
  /// обход не укладывается в срок и выглядит как зависание.
  static const _historyConcurrency = 2;

  /// Сколько всего отводится на загрузку истории печати.
  ///
  /// Ожидаемо это 10–30 секунд; 150 — предел, после которого честнее сказать
  /// «не загрузилось» и проверить коды карточками, чем держать окно
  /// в неопределённости. Ход обхода виден на экране: счётчик секунд, страниц и
  /// записей обновляется каждую секунду. В тестах значение уменьшается.
  static Duration historyDeadline = const Duration(seconds: 300);

  /// Срок ответа на одну страницу истории.
  ///
  /// На живом терминале первая страница отвечала около 27 с: устройство честно
  /// работало, а мы уже обрывали запрос. 60 с — с запасом на медленную выборку.
  /// Карточки и счётчики ждут меньше: у них свой срок, [probeTimeout].
  static Duration historyPageTimeout = const Duration(seconds: 60);

  /// Коды, которые терминал уже использовал при печати: статусы
  /// Ready, Locked и Cancelled. Возвращает коды идентификации (до GS).
  ///
  /// История запрашивается ЗА ВСЁ ВРЕМЯ — без `createdAtAfter`. Код мог быть
  /// напечатан когда угодно, и любое ограничение периода (месяц, 3 месяца,
  /// «с первой выгрузки») оставляет часть напечатанных кодов неопознанными:
  /// они не удаляются с терминала при изъятии и «оживают» при возврате.
  /// Параметра периода у метода нет намеренно — сузить сверку нельзя.
  ///
  /// При любой неопределённости — ошибка сети, неполная история,
  /// неожиданный ответ — возвращается [error], а не частичный результат:
  /// неполный список привёл бы к тому, что напечатанный код сочли бы
  /// свободным.
  Future<({Set<String>? ki, String? error})> _fetchUsedKi(
    TerminalApi api,
    TerminalAddress terminal, {
    void Function(String text)? onStatus,
  }) async {
    final watch = Stopwatch()..start();
    var pagesDone = 0;
    var loaded = 0;
    String? note;

    // Коды разбираем сразу по страницам: история за всё время на крупном
    // терминале — это сотни тысяч записей, и держать их целиком в памяти
    // незачем. Здесь нужен только набор напечатанных КИ.
    final ki = <String>{};

    // Что показываем, пока ждём. Строка обновляется каждую секунду и всегда
    // содержит время, число страниц и записей: по ней видно, читается история
    // или терминал молчит.
    String describe() {
      final parts = [
        '${watch.elapsed.inSeconds} с',
        'страниц $pagesDone',
        'записей $loaded',
      ];
      final tail = note == null ? '' : ' — $note';
      return 'История печати (за всё время): ${parts.join(', ')}$tail';
    }

    onStatus?.call('История печати (за всё время): запрашиваем первую страницу…');

    final ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      onStatus?.call(describe());
    });

    final ApiResult res;
    try {
      res = await api.getAllLabelingHistory(
        terminal: terminal,
        exportStatus: const ['Ready', 'Cancelled', 'Locked'],
        // createdAtAfter не передаётся: сверка всегда «За всё время».
        pageSize: historyPageSize,
        maxPages: _historyMaxPages,
        maxRecords: _historyMaxPages * historyPageSize,
        concurrency: _historyConcurrency,
        collect: false,
        deadline: historyDeadline,
        pageTimeout: historyPageTimeout,
        onStatus: (text) => note = _shortNote(text),
        onPageData: (items) {
          for (final item in items) {
            final value = _kiFromHistoryItem(item);
            if (value != null) ki.add(value);
          }
        },
        // Страницы приходят вразнобой (они загружаются параллельно), поэтому
        // считаем именно полученные, а не номер последней.
        onPage: (pageNumber, count, took) => pagesDone++,
        onProgress: (n) => loaded = n,
      );
    } finally {
      ticker.cancel();
    }

    if (!res.ok) {
      final detail = res.statusCode == null
          ? res.error
          : 'HTTP ${res.statusCode}: ${res.error}';
      return (
        ki: null,
        error: 'не удалось получить историю печати с терминала '
            '($detail, ${watch.elapsed.inSeconds} с)',
      );
    }

    if (res.data is! List) {
      return (
        ki: null,
        error: 'терминал вернул неожиданный ответ на запрос истории печати',
      );
    }
    if (res.truncated) {
      // Неполный список опасен: напечатанный код, которого нет в выборке,
      // сочли бы свободным. Ошибка честнее.
      return (
        ki: null,
        error: 'история печати не загружена целиком за '
            '${historyDeadline.inSeconds} с (получено $loaded '
            'записей, страниц $pagesDone, ${watch.elapsed.inSeconds} с)',
      );
    }

    onStatus?.call('История печати загружена: $loaded записей, '
        '${ki.length} напечатанных кодов, ${watch.elapsed.inSeconds} с');
    return (ki: ki, error: null);
  }

  /// Строка состояния для экрана: без общего начала, чтобы суть влезала
  /// в одну строку рядом со счётчиками.
  static String _shortNote(String text) {
    const prefix = 'История печати: ';
    return text.startsWith(prefix) ? text.substring(prefix.length) : text;
  }

  /// Код идентификации из записи истории.
  ///
  /// Полный [LabelingRecord.fromJson] здесь не нужен: для сверки достаточно
  /// `honestSignCode`, а на сотнях тысяч записей разбор всех полей заметно
  /// тормозил бы интерфейс.
  static String? _kiFromHistoryItem(dynamic item) {
    if (item is! Map) return null;
    var code = item['honestSignCode']?.toString() ?? '';
    if (code.isEmpty) {
      final meta = item['honestSignCodeMeta'];
      if (meta is Map) code = meta['code']?.toString() ?? '';
    }
    if (code.isEmpty) return null;
    String raw;
    try {
      raw = utf8.decode(base64Decode(code));
    } catch (_) {
      raw = code;
    }
    return CodeProcessor.kiOf(raw);
  }

  // ─── Прогресс возврата ───────────────────────────────────────────────

  /// Коды (по КИ), которые терминал принял при прерванном возврате.
  Future<Set<String>> _readProgress(String withdrawalId) async {
    final result = <String>{};
    final shared = _sharedDir();
    final dirs = <Directory>[await _localDir(), if (shared != null) shared];

    for (final dir in dirs) {
      try {
        final file = File(p.join(dir.path, '$withdrawalId.progress.json'));
        if (!await file.exists()) continue;
        final json = jsonDecode(await file.readAsString(encoding: utf8))
            as Map<String, dynamic>;
        for (final item in (json['acceptedKi'] as List<dynamic>? ?? const [])) {
          if (item is String) result.add(item);
        }
      } catch (_) {
        // Повреждённый файл прогресса пропускаем.
      }
    }
    return result;
  }

  Future<void> _writeProgress(String withdrawalId, Set<String> acceptedKi) async {
    final text = jsonEncode({
      'withdrawalId': withdrawalId,
      'updatedAt': DateTime.now().toIso8601String(),
      'acceptedKi': acceptedKi.toList(),
    });

    try {
      await File(p.join((await _localDir()).path, '$withdrawalId.progress.json'))
          .writeAsString(text, encoding: utf8, flush: true);
    } catch (_) {}

    final shared = _sharedDir();
    if (shared != null) {
      try {
        await shared.create(recursive: true);
        await File(p.join(shared.path, '$withdrawalId.progress.json'))
            .writeAsString(text, encoding: utf8, flush: true);
      } catch (_) {}
    }
  }

  Future<void> _writeRestoreMarker(String withdrawalId, int count) async {
    final payload = {
      'withdrawalId': withdrawalId,
      'restoredAt': DateTime.now().toIso8601String(),
      'restoredCount': count,
      'author': _userName(),
      'machine': Platform.localHostname,
    };
    final text = const JsonEncoder.withIndent('  ').convert(payload);

    try {
      await File(p.join((await _localDir()).path, '$withdrawalId.restored.json'))
          .writeAsString(text, encoding: utf8, flush: true);
    } catch (_) {}

    final shared = _sharedDir();
    if (shared != null) {
      try {
        await shared.create(recursive: true);
        await File(p.join(shared.path, '$withdrawalId.restored.json'))
            .writeAsString(text, encoding: utf8, flush: true);
      } catch (_) {}
    }
  }

  /// Пишет файл изъятия: всегда локально, и на файловый сервер, если шара
  /// доступна. Возвращает true, если запись на шару удалась.
  Future<bool> _writeVaultFiles(VaultFile vault) async {
    final json = const JsonEncoder.withIndent('  ').convert(vault.toJson());

    final local = File(
        p.join((await _localDir()).path, '${vault.withdrawalId}.json'));
    await local.writeAsString(json, encoding: utf8, flush: true);

    final shared = _sharedDir();
    if (shared == null) return false;
    try {
      await shared.create(recursive: true);
      await File(p.join(shared.path, '${vault.withdrawalId}.json'))
          .writeAsString(json, encoding: utf8, flush: true);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _deleteFiles(String withdrawalId) async {
    try {
      final file = File(p.join((await _localDir()).path, '$withdrawalId.json'));
      if (await file.exists()) await file.delete();
    } catch (_) {}
    final shared = _sharedDir();
    if (shared != null) {
      try {
        final file = File(p.join(shared.path, '$withdrawalId.json'));
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }

  // ─── Утилиты ────────────────────────────────────────────────────────────────

  static String _newId(DateTime at) {
    final rand = math.Random().nextInt(0xffff).toRadixString(16).padLeft(4, '0');
    return '${at.year}'
        '${at.month.toString().padLeft(2, '0')}'
        '${at.day.toString().padLeft(2, '0')}'
        '-'
        '${at.hour.toString().padLeft(2, '0')}'
        '${at.minute.toString().padLeft(2, '0')}'
        '${at.second.toString().padLeft(2, '0')}'
        '-$rand';
  }

  static String _userName() {
    final user = Platform.environment['USERNAME'] ??
        Platform.environment['USER'] ??
        '';
    return user;
  }

  // ─── Сводка отказов ───────────────────────────────────────────────────────

  /// Короткая подпись отказа терминала: по ней складывается сводка по сотням
  /// запросов. Полный текст ошибки слишком длинный для строки состояния, а
  /// одна и та же причина в нём бывает описана разными словами.
  static String _reasonLabel(ApiResult res, {Duration? timeout}) {
    final code = res.statusCode;
    if (code != null) {
      final text = _oneLine(res.error ?? '');
      return text.isEmpty ? 'HTTP $code' : 'HTTP $code — ${_clip(text, 90)}';
    }
    final wait = timeout ?? historyPageTimeout;
    return switch (res.errorKind) {
      'timeout' => 'нет ответа за ${wait.inSeconds} с',
      'connect-timeout' => 'нет подключения за 10 с',
      'refused' => 'соединение отклонено',
      'tls' => 'ошибка сертификата',
      'cancelled' => 'запрос отменён',
      _ => 'ошибка сети',
    };
  }

  static void _addReason(Map<String, int> reasons, ApiResult res,
      {Duration? timeout}) {
    final label = _reasonLabel(res, timeout: timeout);
    reasons.update(label, (v) => v + 1, ifAbsent: () => 1);
  }

  /// «HTTP 429 — 2988, нет ответа за 25 с — 12»: по убыванию частоты, не длиннее
  /// трёх причин — остальное в строку состояния всё равно не влезет.
  static String _reasonsSummary(Map<String, int> reasons, {int limit = 3}) {
    if (reasons.isEmpty) return 'причина не определена';
    final parts = reasons.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return parts.take(limit).map((e) => '${e.key} × ${e.value}').join(', ');
  }

  static String _oneLine(String text) =>
      text.replaceAll(RegExp(r'\s+'), ' ').trim();

  static String _clip(String text, int max) =>
      text.length <= max ? text : '${text.substring(0, max - 1)}…';


  static String _fmt(DateTime dt) {
    final l = dt.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(l.day)}.${two(l.month)}.${l.year} '
        '${two(l.hour)}:${two(l.minute)}';
  }
}

/// Проверка карточек кодов: темп, повторы и сводка причин отказа.
///
/// Зачем отдельный объект: терминал — слабое устройство, и когда он начинает
/// отказывать, долбить его тысячами запросов бессмысленно. Здесь копится серия
/// отказов: паузы между запросами растут, каждый отказ повторяется один раз, а
/// после [VaultService.probeMaxFailStreak] отказов подряд проверка
/// останавливается совсем — с сохранённой причиной, чтобы оператор увидел, что
/// именно случилось с терминалом, а не «не ответил по 3000 из 3000».
class _CodeProbe {
  _CodeProbe(
    this.api,
    this.terminal, {
    required this.total,
    this.onStatus,
    this.onProgress,
  }) : _slots = _ProbeSlots(VaultService.probeConcurrency);

  final TerminalApi api;
  final TerminalAddress terminal;

  /// Сколько кодов предстоит проверить — только для строки состояния.
  final int total;
  final void Function(String text)? onStatus;

  /// Сколько проверено из [total]: по этим числам двигается полоса прогресса. Текст
  /// состояния для неё не годится — его приходится разбирать.
  final void Function(int done, int total)? onProgress;

  /// Сколько кодов уже спросили (включая те, по которым терминал отказал).
  int checked = 0;

  /// Сколько кодов так и осталось непроверенным.
  int failed = 0;

  /// Сколько отказов пришло не по связи, а по существу запроса (HTTP 4xx).
  int rejected = 0;

  final Map<String, int> _reasons = <String, int>{};
  final Stopwatch _watch = Stopwatch()..start();

  /// Сколько запросов к терминалу идёт прямо сейчас. Размер пула меняется по ходу
  /// проверки: [VaultService.probeConcurrency] — старт, [VaultService.probeMaxConcurrency]
  /// — потолок.
  final _ProbeSlots _slots;

  /// Ответов подряд без отказа: по нему решается, можно ли добавить поток.
  int _cleanRun = 0;

  int _streak = 0;
  bool _stopped = false;
  String? _stopReason;
  String _lastReason = '';

  /// Проверка остановлена: терминал лёг или вышел срок.
  bool get stopped => _stopped;

  String get summary => VaultService._reasonsSummary(_reasons);

  /// Сколько запросов выполняется одновременно сейчас.
  int get concurrency => _slots.limit;

  /// Сколько карточек в секунду успеваем проверять. null — считать ещё нечего.
  double? get rate {
    final ms = _watch.elapsedMilliseconds;
    if (checked < 2 || ms < 500) return null;
    return checked * 1000 / ms;
  }

  /// Сколько ещё ждать при текущем темпе. null — темп ещё не набрался.
  String? get eta {
    final speed = rate;
    if (speed == null || speed <= 0) return null;
    final remain = total - checked;
    if (remain <= 0) return null;
    return _fmtDuration(Duration(milliseconds: (remain / speed * 1000).round()));
  }

  /// Первые символы base64: по ним код узнаётся в логе, но строка не распухает.
  static String _short(String base64Code) =>
      base64Code.length <= 12 ? base64Code : '${base64Code.substring(0, 12)}…';

  static String _fmtDuration(Duration d) {
    if (d.inSeconds < 60) return '${d.inSeconds} с';
    final h = d.inHours;
    final m = d.inMinutes % 60;
    if (h <= 0) return '$m мин';
    return m == 0 ? '$h ч' : '$h ч $m мин';
  }

  /// Место в пуле: лишние потоки спят, пока терминал не разгонится.
  Future<void> slot() async {
    if (_stopped) return;
    await _slots.acquire();
  }

  void release() => _slots.release();

  /// Ответ без отказа: после [VaultService.probeRampBatch] таких подряд добавляем
  /// поток, если потолок ещё не достигнут.
  void _clean() {
    _streak = 0;
    _cleanRun++;
    if (_cleanRun >= VaultService.probeRampBatch &&
        _slots.limit < VaultService.probeMaxConcurrency) {
      _cleanRun = 0;
      _slots.setLimit(_slots.limit + 1);
    }
  }

  /// Отказ: разгон отменяется, а если потоков уже больше стартовых — откатываемся к
  /// [VaultService.probeConcurrency]. Терминал на разгоне начал отказывать — значит
  /// больше ему не даём.
  void _dirty() {
    _cleanRun = 0;
    if (_slots.limit > VaultService.probeConcurrency) {
      _slots.setLimit(VaultService.probeConcurrency);
    }
  }

  String get lastReason => _lastReason;

  String? get abortNote =>
      _stopReason == null ? null : 'Проверка остановлена: $_stopReason.';

  /// Один код: пауза по темпу, запрос, при отказе — один повтор.
  ///
  /// null — код проверить не удалось (или проверка уже остановлена).
  Future<ApiResult?> card(String base64Code) async {
    if (_stopped) return null;

    final deadline = VaultService.probeDeadlineFor(total);
    if (_watch.elapsed > deadline) {
      _stop('не уложились в ${_fmtDuration(deadline)}');
      return null;
    }

    await _pause();
    var res = await _request(base64Code);

    for (var attempt = 0; attempt < VaultService.probeRetries; attempt++) {
      if (res.ok || res.statusCode == 404) break;
      // Отказ по существу запроса повтором не лечится — повторяем только сеть и 5xx.
      if (_isRejected(res)) break;
      if (_stopped) return null;
      await Future<void>.delayed(VaultService.probeRetryPause);
      await _pause();
      res = await _request(base64Code);
    }

    checked++;
    if (res.ok || res.statusCode == 404) {
      // Каждый код в консоль не пишем — на 36 тысячах это нечитаемо. Раз в 500 хватает,
      // чтобы видеть, что обход идёт и что терминал отвечает.
      if (checked % 500 == 0) {
        logLine(LogTag.probe,
            '$checked/$total — ${_short(base64Code)} → '
            '${res.statusCode == 404 ? 'кода на терминале нет' : 'карточка получена'}');
      }
      _clean();
      _report();
      return res;
    }

    failed++;
    _streak++;
    _dirty();
    // Отказы пишем все: их единицы, и именно они объясняют остановку.
    logLine(
      LogTag.probe,
      'ОТКАЗ $checked/$total ${_short(base64Code)} → '
      '${res.statusCode == null ? 'нет ответа' : 'HTTP ${res.statusCode}'}'
      '${res.error == null ? '' : ': ${res.error}'} '
      '(подряд $_streak, потоков $concurrency)',
    );
    _lastReason =
        VaultService._reasonLabel(res, timeout: VaultService.probeTimeout);
    VaultService._addReason(_reasons, res, timeout: VaultService.probeTimeout);
    _report(force: failed == 1);

    // Терминал отвечает, но не принимает сам запрос: следующие коды получат тот же
    // HTTP-код, и 12 повторов подряд ничего не добавят. Останавливаемся сразу.
    if (_isRejected(res)) {
      rejected++;
      _stop('терминал отклонил запрос карточки кода: $_lastReason');
      _report(force: true);
      return null;
    }

    if (_streak >= VaultService.probeMaxFailStreak) {
      _stop('$_streak отказов подряд ($_lastReason)');
      _report(force: true);
    }
    return null;
  }

  /// Терминал отказал по существу запроса, а не по связи.
  ///
  /// 404 — нормальный ответ «такого кода нет», 408 и 429 — про срок и темп, их
  /// повторять и правда стоит. Любой другой 4xx означает, что устройство не
  /// понимает запрос, и это не лечится ни повтором, ни паузой.
  static bool _isRejected(ApiResult res) {
    final code = res.statusCode;
    if (code == null) return false;
    if (code < 400 || code >= 500) return false;
    return code != 404 && code != 408 && code != 429;
  }

  Future<ApiResult> _request(String base64Code) => api.getCode(
        terminal: terminal,
        base64Code: base64Code,
        receiveTimeout: VaultService.probeTimeout,
      );

  /// Чем больше отказов подряд, тем длиннее пауза: терминал успевает разгрести
  /// очередь, а мы не забиваем её новой работой.
  Future<void> _pause() async {
    final base = VaultService.probePause.inMilliseconds;
    final ms = _streak <= 0 ? base : math.min(base + _streak * 250, 2000);
    if (ms > 0) await Future<void>.delayed(Duration(milliseconds: ms));
  }

  void _report({bool force = false}) {
    // Первый отказ и остановку показываем сразу: по ним оператор понимает,
    // что именно происходит с терминалом, не дожидаясь 25-го запроса.
    if (!force && checked != total && checked % 25 != 0) return;
    onProgress?.call(checked, total);
    final tail = _lastReason.isEmpty ? '' : ' — $_lastReason';
    // Оператор стоит у экрана: одного счётчика мало, «100 из 36223» ничего не говорит
    // о том, сколько ещё ждать. Потоки показываем только когда их больше стартовых —
    // это признак того, что терминал тянет разгон.
    final speed = rate;
    final pace = speed == null ? '' : ', ${speed.toStringAsFixed(1)} код/с';
    final eta = this.eta;
    final left = eta == null ? '' : ', осталось ≈ $eta';
    final ramp = concurrency > VaultService.probeConcurrency
        ? ', потоков $concurrency'
        : '';
    onStatus?.call('Проверка карточек кодов: $checked из $total$pace$left$ramp, '
        'отказов $failed$tail');
  }

  void _stop(String reason) {
    if (_stopped) return;
    _stopped = true;
    _stopReason = reason;
  }

  /// Отвечает ли терминал хоть на что-то: дешёвый запрос счётчика.
  ///
  /// Это и есть ответ на вопрос «терминал лёг или сломался только поиск
  /// карточек»: счётчик по тому же товару ходит в тот же сервис.
  Future<String> health(int productId) async {
    if (productId <= 0) return '';
    final res = await api.countFreeCodes(
      terminal: terminal,
      productId: productId,
      receiveTimeout: VaultService.probeTimeout,
    );
    final count = TerminalApi.parseCount(res);
    return count == null
        ? 'счётчик по товару $productId тоже не ответил '
            '(${VaultService._reasonLabel(res, timeout: VaultService.probeTimeout)})'
        : 'счётчик по товару $productId отвечает: свободных $count';
  }
}

/// Ограничитель одновременных запросов карточек с изменяемым размером.
///
/// Размер меняется на ходу: проверка начинается с [VaultService.probeConcurrency]
/// запросов и разгоняется, пока терминал отвечает без отказов. Менять число потоков
/// в [Future.wait] на ходу нельзя, поэтому потоков заводится по потолку, а работают
/// они только те, кому пул выдал место.
class _ProbeSlots {
  _ProbeSlots(this._limit);

  int _limit;
  int _busy = 0;
  final List<Completer<void>> _waiting = <Completer<void>>[];

  int get limit => _limit;

  void setLimit(int value) {
    final next = value < 1 ? 1 : value;
    if (next == _limit) return;
    _limit = next;
    _drain();
  }

  Future<void> acquire() {
    if (_busy < _limit) {
      _busy++;
      return Future<void>.value();
    }
    final waiter = Completer<void>();
    _waiting.add(waiter);
    return waiter.future;
  }

  void release() {
    if (_busy > 0) _busy--;
    _drain();
  }

  void _drain() {
    while (_waiting.isNotEmpty && _busy < _limit) {
      _busy++;
      _waiting.removeAt(0).complete();
    }
  }
}
