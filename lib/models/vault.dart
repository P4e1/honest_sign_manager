/// Один код в файле изъятия.
class VaultCode {
  final String raw;
  final String base64;
  final int productId;
  final String productName;

  /// Запись истории, из которой код взят.
  final String storeId;
  final String uploadedAt;

  /// Тип товара, с которым код был выгружен ('FIXED' / 'WEIGHT').
  /// null — коды из старых файлов изъятия, где тип ещё не сохранялся.
  final String? type;

  const VaultCode({
    required this.raw,
    required this.base64,
    required this.productId,
    required this.productName,
    required this.storeId,
    required this.uploadedAt,
    this.type,
  });

  Map<String, Object?> toJson() => {
        'raw': raw,
        'base64': base64,
        'productId': productId,
        'productName': productName,
        'storeId': storeId,
        'uploadedAt': uploadedAt,
        'type': type,
      };

  factory VaultCode.fromJson(Map<String, dynamic> json) => VaultCode(
        raw: json['raw'] as String? ?? '',
        base64: json['base64'] as String? ?? '',
        productId: (json['productId'] as num?)?.toInt() ?? 0,
        productName: json['productName'] as String? ?? '',
        storeId: json['storeId'] as String? ?? '',
        uploadedAt: json['uploadedAt'] as String? ?? '',
        type: json['type'] as String?,
      );
}

/// Полное содержимое файла изъятия — со всеми кодами.
class VaultFile {
  final String withdrawalId;
  final String terminalKey;
  final String terminalUrl;
  final DateTime createdAt;
  final String author;
  final String machine;
  final String? reason;
  final List<VaultCode> codes;

  /// Сколько свободных кодов по каждому товару было на терминале перед изъятием:
  /// `{productId: количество}`. Снимается у терминала, а не считается по базе —
  /// это эталон, с которым сверяется остаток после возврата.
  ///
  /// Пустая карта — файл старого формата (или терминал не ответил на счётчик).
  final Map<int, int> productCounts;

  /// Когда снят замер `productCounts`.
  final DateTime? countsTakenAt;

  const VaultFile({
    required this.withdrawalId,
    required this.terminalKey,
    required this.terminalUrl,
    required this.createdAt,
    required this.author,
    required this.machine,
    required this.reason,
    required this.codes,
    this.productCounts = const {},
    this.countsTakenAt,
  });

  /// Замер по одному товару; null — по товару замера нет.
  int? countFor(int productId) => productCounts[productId];

  Map<String, Object?> toJson() => {
        'withdrawalId': withdrawalId,
        'terminalKey': terminalKey,
        'terminalUrl': terminalUrl,
        'createdAt': createdAt.toIso8601String(),
        'author': author,
        'machine': machine,
        'reason': reason,
        'codesCount': codes.length,
        'productCounts': {
          for (final entry in productCounts.entries) '${entry.key}': entry.value,
        },
        'countsTakenAt': countsTakenAt?.toIso8601String(),
        'codes': [for (final c in codes) c.toJson()],
      };

  factory VaultFile.fromJson(Map<String, dynamic> json) => VaultFile(
        withdrawalId: json['withdrawalId'] as String? ?? '',
        terminalKey: json['terminalKey'] as String? ?? '',
        terminalUrl: json['terminalUrl'] as String? ?? '',
        createdAt:
            DateTime.tryParse(json['createdAt'] as String? ?? '') ??
                DateTime.now(),
        author: json['author'] as String? ?? '',
        machine: json['machine'] as String? ?? '',
        reason: json['reason'] as String?,
        codes: [
          for (final item in (json['codes'] as List<dynamic>? ?? const []))
            if (item is Map<String, dynamic>) VaultCode.fromJson(item),
        ],
        productCounts: {
          for (final entry
              in (json['productCounts'] as Map<String, dynamic>? ?? const {})
                  .entries)
            if (int.tryParse(entry.key) != null && entry.value is num)
              int.parse(entry.key): (entry.value as num).toInt(),
        },
        countsTakenAt: json['countsTakenAt'] == null
            ? null
            : DateTime.tryParse(json['countsTakenAt'] as String),
      );
}

/// Запись об изъятии — метаданные, без кодов.
/// Читается из <id>.meta.json, чтобы не парсить файл с 25 000 кодов.
class Withdrawal {
  final String withdrawalId;
  final String terminalKey;
  final String terminalUrl;

  /// Путь к полному файлу с кодами.
  final String filePath;

  final int codesCount;
  final DateTime createdAt;
  final String author;
  final String? reason;
  final DateTime? restoredAt;

  /// Откуда взято: 'Локально' или 'Файловый сервер'.
  final String source;

  const Withdrawal({
    required this.withdrawalId,
    required this.terminalKey,
    required this.terminalUrl,
    required this.filePath,
    required this.codesCount,
    required this.createdAt,
    required this.author,
    this.reason,
    this.restoredAt,
    this.source = 'Локально',
  });

  bool get isRestored => restoredAt != null;

  Withdrawal copyWith({DateTime? restoredAt, String? source}) => Withdrawal(
        withdrawalId: withdrawalId,
        terminalKey: terminalKey,
        terminalUrl: terminalUrl,
        filePath: filePath,
        codesCount: codesCount,
        createdAt: createdAt,
        author: author,
        reason: reason,
        restoredAt: restoredAt ?? this.restoredAt,
        source: source ?? this.source,
      );

  Map<String, Object?> toJson() => {
        'withdrawalId': withdrawalId,
        'terminalKey': terminalKey,
        'terminalUrl': terminalUrl,
        'codesCount': codesCount,
        'createdAt': createdAt.toIso8601String(),
        'author': author,
        'reason': reason,
        'restoredAt': restoredAt?.toIso8601String(),
      };

  factory Withdrawal.fromJson(Map<String, dynamic> json,
          {String filePath = '', String source = 'Локально'}) =>
      Withdrawal(
        withdrawalId: json['withdrawalId'] as String? ?? '',
        terminalKey: json['terminalKey'] as String? ?? '',
        terminalUrl: json['terminalUrl'] as String? ?? '',
        filePath: filePath,
        codesCount: (json['codesCount'] as num?)?.toInt() ?? 0,
        createdAt:
            DateTime.tryParse(json['createdAt'] as String? ?? '') ??
                DateTime.now(),
        author: json['author'] as String? ?? '',
        reason: json['reason'] as String?,
        restoredAt: json['restoredAt'] == null
            ? null
            : DateTime.tryParse(json['restoredAt'] as String),
        source: source,
      );
}
