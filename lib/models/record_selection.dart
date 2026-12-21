/// Выбор записей в списке истории выгрузок.
///
/// Обычный клик переключает одну запись, Shift+клик выделяет диапазон от
/// записи-якоря до текущей. Используется для кнопки «Удалить коды».
class RecordSelection {
  final Set<int> _selected = <int>{};
  int? _anchorId;

  Set<int> get ids => Set.unmodifiable(_selected);
  bool get isEmpty => _selected.isEmpty;
  int get length => _selected.length;
  bool contains(int id) => _selected.contains(id);
  int? get anchorId => _anchorId;

  /// Переключает запись [id]. Повторный клик снимает выделение.
  void toggle(int id) {
    if (!_selected.remove(id)) _selected.add(id);
    _anchorId = id;
  }

  /// Shift+клик: добавляет все записи из [visibleOrder] между якорем и [id].
  void extendTo(int id, List<int> visibleOrder) {
    final anchor = _anchorId;
    final a = anchor == null ? -1 : visibleOrder.indexOf(anchor);
    final b = visibleOrder.indexOf(id);
    if (a < 0 || b < 0) {
      toggle(id);
      return;
    }
    final from = a < b ? a : b;
    final to = a < b ? b : a;
    for (var i = from; i <= to; i++) {
      _selected.add(visibleOrder[i]);
    }
  }

  /// Выделяет все переданные записи (кнопка «Выбрать все»).
  void selectAll(Iterable<int> ids) {
    _selected
      ..clear()
      ..addAll(ids);
    _anchorId = ids.isEmpty ? null : ids.first;
  }

  /// Убирает записи, которых больше нет в списке.
  void retainOnly(Iterable<int> ids) {
    final keep = ids.toSet();
    _selected.removeWhere((id) => !keep.contains(id));
    if (_anchorId != null && !keep.contains(_anchorId)) _anchorId = null;
  }

  void clear() {
    _selected.clear();
    _anchorId = null;
  }
}
