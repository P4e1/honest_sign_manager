/// Выбор кодов в списке записи.
///
/// Обычный клик переключает один код, Shift+клик выделяет диапазон
/// от предыдущего клика (якоря) до текущего включительно.
class CodeSelection {
  final Set<int> _selected = <int>{};
  int? _anchor;

  Set<int> get selected => Set.unmodifiable(_selected);
  bool get isEmpty => _selected.isEmpty;
  int get length => _selected.length;
  bool contains(int index) => _selected.contains(index);
  int? get anchor => _anchor;

  /// Переключает код [index]. При [extend] = true (зажат Shift) добавляет
  /// в выделение весь диапазон от якоря до [index].
  void toggle(int index, {bool extend = false}) {
    final anchor = _anchor;
    if (extend && anchor != null) {
      final from = anchor < index ? anchor : index;
      final to = anchor < index ? index : anchor;
      for (var i = from; i <= to; i++) {
        _selected.add(i);
      }
      return;
    }

    if (_selected.contains(index)) {
      _selected.remove(index);
    } else {
      _selected.add(index);
    }
    _anchor = index;
  }

  /// Выделяет все коды (для кнопки «Выбрать все»).
  void selectAll(int count) {
    _selected
      ..clear()
      ..addAll(List<int>.generate(count, (i) => i));
    _anchor = count > 0 ? 0 : null;
  }

  void clear() {
    _selected.clear();
    _anchor = null;
  }

  /// Индексы в порядке возрастания.
  List<int> get ordered {
    final list = _selected.toList()..sort();
    return list;
  }
}
