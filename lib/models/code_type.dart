/// Тип товара, который терминал требует указывать в каждом коде при выгрузке.
///
/// Терминал по-разному обрабатывает штучный (фиксированный вес) и весовой товар,
/// поэтому тип передаётся в каждом элементе bulk-запроса:
///
/// ```json
/// {"bulk": [{"code": "…", "productId": 13, "type": "FIXED"}]}
/// ```
///
/// Допустимые значения: `FIXED` — товар с фиксированным весом, `WEIGHT` —
/// весовой товар.
///
/// Поле обязательное: приложение не отправляет выгрузку, пока тип не выбран.
enum CodeType {
  /// Товар с фиксированным весом — обычная штучная единица.
  fixed(
    apiValue: 'FIXED',
    label: 'Товар с фиксированным весом',
    shortLabel: 'Фиксированный вес',
    description: 'Штучный товар: код наносится на конкретную единицу, '
        'вес не передаётся.',
  ),

  /// Весовой товар — код привязывается к взвешиваемой партии.
  weighted(
    apiValue: 'WEIGHT',
    label: 'Весовой товар',
    shortLabel: 'Весовой',
    description: 'Товар продаётся на вес: терминал учитывает код вместе '
        'с весом при взвешивании.',
  );

  const CodeType({
    required this.apiValue,
    required this.label,
    required this.shortLabel,
    required this.description,
  });

  /// Значение, которое уходит в терминал в поле `type`.
  final String apiValue;

  /// Подпись для интерфейса.
  final String label;

  /// Короткая подпись для плашек и истории.
  final String shortLabel;

  /// Пояснение для человека, который выбирает тип.
  final String description;

  /// Разбор значения из файла изъятия или из истории.
  static CodeType? fromApiValue(String? value) {
    final raw = value?.trim().toUpperCase();
    if (raw == null || raw.isEmpty) return null;
    // 'WEIGHTED' — старое написание весового товара: оно осталось в файлах
    // изъятия и в записях истории, сделанных предыдущими версиями приложения.
    final v = _legacyValues[raw] ?? raw;
    for (final type in CodeType.values) {
      if (type.apiValue == v) return type;
    }
    return null;
  }

  /// Написания поля `type`, которые приложение понимает, но само уже не пишет.
  static const _legacyValues = <String, String>{'WEIGHTED': 'WEIGHT'};

  /// Подпись по значению из истории; неизвестное значение показываем как есть.
  static String labelOf(String? apiValue) {
    final v = apiValue?.trim();
    if (v == null || v.isEmpty) return '';
    return fromApiValue(v)?.label ?? v;
  }
}
