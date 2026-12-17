/// Период, за который смотреть историю нанесения.
enum StockPeriod {
  day('За сутки', Duration(days: 1)),
  week('За неделю', Duration(days: 7)),
  month('За месяц', Duration(days: 30)),
  quarter('За 3 месяца', Duration(days: 90)),
  all('За всё время', null);

  final String label;
  final Duration? duration;

  const StockPeriod(this.label, this.duration);

  DateTime? get since =>
      duration == null ? null : DateTime.now().subtract(duration!);
}
