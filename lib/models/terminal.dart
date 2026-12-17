/// Терминал в списке мониторинга.
class Terminal {
  final int? dbId;
  final String name;
  final bool isEnabled;

  /// Адрес как ввёл пользователь: http://192.168.1.82:4001/api
  final String url;

  const Terminal({
    this.dbId,
    required this.name,
    required this.url,
    this.isEnabled = true,
  });

  /// Ключ «IP:порт» — не зависит от /api и завершающего слэша.
  String get key {
    final uri = Uri.tryParse(url.contains('://') ? url : 'http://$url');
    if (uri == null || uri.host.isEmpty) return url;
    final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
    return '${uri.host}:$port';
  }

  Terminal copyWith({
    int? dbId,
    String? name,
    String? url,
    bool? isEnabled,
  }) =>
      Terminal(
        dbId: dbId ?? this.dbId,
        name: name ?? this.name,
        url: url ?? this.url,
        isEnabled: isEnabled ?? this.isEnabled,
      );

  Map<String, Object?> toMap() => {
        if (dbId != null) 'id': dbId,
        'name': name,
        'url': url,
        'enabled': isEnabled ? 1 : 0,
      };

  factory Terminal.fromMap(Map<String, Object?> map) => Terminal(
        dbId: map['id'] as int?,
        name: (map['name'] ?? '') as String,
        url: (map['url'] ?? '') as String,
        isEnabled: ((map['enabled'] as int?) ?? 1) == 1,
      );

  @override
  String toString() => name;
}

/// Остаток по одному товару на одном терминале.
class CellValue {
  /// Свободные коды (статус NEW). null — не удалось получить.
  final int? count;
  final String? error;

  const CellValue.count(this.count) : error = null;
  const CellValue.failure(this.error) : count = null;

  bool get ok => count != null;
}

/// Результат опроса одного терминала.
class TerminalResult {
  final Terminal terminal;

  /// productId → остаток.
  final Map<int, CellValue> cells;

  /// Терминал не ответил вообще (нет сети, неверный адрес).
  final String? fatalError;

  final int requests;
  final Duration elapsed;

  const TerminalResult({
    required this.terminal,
    required this.cells,
    required this.requests,
    required this.elapsed,
    this.fatalError,
  });

  bool get ok => fatalError == null;

  int get failedCells => cells.values.where((c) => !c.ok).length;

  /// Сколько товаров с известным остатком.
  int get knownCells => cells.values.where((c) => c.ok).length;
}
