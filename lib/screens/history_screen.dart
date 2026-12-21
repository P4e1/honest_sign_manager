import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/record_selection.dart';
import '../models/upload_record.dart';
import '../providers/history_provider.dart';
import '../services/sync_service.dart';
import 'record_details_dialog.dart';
import 'widgets.dart';

class HistoryScreen extends StatefulWidget {
  const HistoryScreen({super.key});

  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  final _searchCtrl = TextEditingController();
  final RecordSelection _selection = RecordSelection();

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  List<int> _visibleIds(List<UploadRecord> records) =>
      [for (final r in records) if (r.id != null) r.id!];

  List<UploadRecord> _selectedLoaded(List<UploadRecord> records) => [
        for (final r in records)
          if (r.id != null && _selection.contains(r.id!) && r.isLoaded) r,
      ];

  void _clearSelection() {
    if (_selection.isEmpty) return;
    setState(_selection.clear);
  }

  void _toggleRecord(UploadRecord r, List<UploadRecord> records) {
    if (r.id == null || !r.isLoaded) return;
    final id = r.id!;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    setState(() {
      if (shift) {
        _selection.extendTo(id, _visibleIds(records));
      } else {
        _selection.toggle(id);
      }
    });
  }

  void _toggleAll(List<UploadRecord> records) {
    final ids = [for (final r in records) if (r.id != null && r.isLoaded) r.id!];
    if (ids.isEmpty) return;
    final allSelected = ids.every(_selection.contains);
    setState(() {
      if (allSelected) {
        _selection.clear();
      } else {
        _selection.selectAll(ids);
      }
    });
  }

  Future<void> _pickDates(HistoryProvider h) async {
    final now = DateTime.now();
    final range = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2020),
      lastDate: DateTime(now.year + 1),
      initialDateRange: h.dateRange,
    );
    if (range != null) {
      _clearSelection();
      h.setDateRange(range);
    }
  }

  Future<void> _showDetails(UploadRecord r) async {
    final action = await showDialog<String>(
      context: context,
      builder: (_) => RecordDetailsDialog(record: r),
    );
    if (action == 'delete' && mounted) await _delete(r);
  }

  Future<void> _delete(UploadRecord r) async {
    final label = context.read<HistoryProvider>().terminalLabel(r.terminalKey);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Удалить запись №${r.id} с терминала?'),
        content: Text(
            '${r.codesCount} кодов будут удалены с терминала $label.\n'
            'Товар: ${r.productLabel}\n\n'
            'Запись останется в истории со статусом «${RecordStatus.deleted}».'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Отмена')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    final error = await context.read<HistoryProvider>().deleteFromTerminal(r);
    if (!mounted) return;
    if (error == null) {
      showSnack(context, 'Запись №${r.id}: коды удалены с терминала');
    } else {
      showSnack(context, error, error: true);
    }
  }

  Future<void> _deleteSelected(
      HistoryProvider h, List<UploadRecord> records) async {
    if (h.isDeleting) return;
    final picked = _selectedLoaded(records);
    if (picked.isEmpty) {
      showSnack(context, 'Среди выбранных нет записей со статусом «Загружено»',
          error: true);
      return;
    }

    final totalCodes = picked.fold<int>(0, (sum, r) => sum + r.codesCount);
    final preview = picked.take(8).map((r) {
      final name = h.terminalLabel(r.terminalKey);
      return '№${r.id} — ${r.productName} — ${r.codesCount} кодов — $name';
    }).join('\n');
    final rest = picked.length > 8 ? '\n… и ещё ${picked.length - 8}' : '';

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.delete_forever, color: Colors.red, size: 36),
        title: Text('Удалить коды у ${picked.length} записей?'),
        content: SizedBox(
          width: 560,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('С выбранных терминалов будет удалено $totalCodes кодов:\n'),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 200),
                child: SingleChildScrollView(
                  child: Text(preview + rest, style: const TextStyle(fontSize: 13)),
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                'Записи останутся в истории со статусом «Удалён». '
                'Действие нельзя отменить.',
                style: TextStyle(color: Colors.red),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Отмена')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('Удалить коды (${picked.length})'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    final error = await h.deleteCodesOfRecords(picked);
    if (!mounted) return;
    if (error == null) {
      setState(_selection.clear);
      showSnack(context,
          'Коды удалены с терминалов у ${picked.length} записей');
    } else {
      showSnack(context, error, error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final h = context.watch<HistoryProvider>();
    final records = h.records;
    if (_searchCtrl.text != h.search) _searchCtrl.text = h.search;

    final selectedLoaded = _selectedLoaded(records);

    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('История выгрузок',
                    style: Theme.of(context).textTheme.headlineSmall),
              ),
              IconButton(
                tooltip: 'Обновить',
                onPressed: h.load,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          const SizedBox(height: 12),
          _buildFilters(h),
          const SizedBox(height: 8),
          Wrap(
            spacing: 16,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('Найдено записей: ${records.length}',
                  style: Theme.of(context).textTheme.bodySmall),
              _buildSyncStatus(h),
            ],
          ),
          if (selectedLoaded.isNotEmpty) ...[
            const SizedBox(height: 8),
            _buildSelectionBar(h, selectedLoaded),
          ],
          const SizedBox(height: 8),
          Expanded(
            child: h.isLoading && records.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : records.isEmpty
                    ? const Center(child: Text('Записей нет'))
                    : Card(
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            final w = constraints.maxWidth;
                            if (w >= 1400) {
                              return _buildWideTable(h, records);
                            }
                            if (w >= 860) {
                              return _buildCompactTable(h, records);
                            }
                            return _buildCards(h, records);
                          },
                        ),
                      ),
          ),
        ],
      ),
    );
  }

  Widget _buildSelectionBar(HistoryProvider h, List<UploadRecord> picked) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: scheme.primaryContainer.withAlpha(120),
        border: Border.all(color: scheme.primary.withAlpha(80)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Wrap(
        spacing: 12,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text('Выбрано записей: ${picked.length}',
              style: TextStyle(
                  color: scheme.primary, fontWeight: FontWeight.w600)),
          OutlinedButton.icon(
            onPressed: h.isDeleting ? null : _clearSelection,
            icon: const Icon(Icons.deselect, size: 18),
            label: const Text('Снять выделение'),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: h.isDeleting
                ? null
                : () => _deleteSelected(h, h.records),
            icon: h.isDeleting
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.delete_outline, size: 18),
            label: Text('Удалить коды (${picked.length})'),
          ),
          const Text(
            'Shift+клик — выделить диапазон записей',
            style: TextStyle(fontSize: 12, color: Colors.grey),
          ),
        ],
      ),
    );
  }

  /// Строка состояния синхронизации с файловым сервером.
  Widget _buildSyncStatus(HistoryProvider h) {
    final sync = h.lastSync;
    final at = h.lastSyncAt;

    final (IconData icon, Color color, String text) = switch (sync) {
      null => (Icons.cloud_queue, Colors.grey, 'Синхронизация не выполнялась'),
      SyncResult(storeError: final String e) =>
        (Icons.cloud_off, Colors.orange, 'Нет связи с файловым сервером'),
      _ when sync.hasChanges =>
        (Icons.cloud_done, Colors.green, sync.summary),
      _ => (Icons.cloud_done, Colors.green, 'Данные актуальны'),
    };

    final time = at == null ? '' : ' · ${formatDateTime(at)}';
    final hint = sync?.storeError;

    return Tooltip(
      message: hint ?? 'История на файловом сервере',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 4),
          Text('$text$time',
              style: TextStyle(fontSize: 12, color: color)),
        ],
      ),
    );
  }

  Widget _buildFilters(HistoryProvider h) {
    final products = h.productsInHistory;
    return Wrap(
      spacing: 12,
      runSpacing: 12,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 320),
          child: SizedBox(
            width: 320,
            child: TextField(
              controller: _searchCtrl,
              onChanged: (v) {
                _clearSelection();
                h.setSearch(v);
              },
              decoration: const InputDecoration(
                isDense: true,
                border: OutlineInputBorder(),
                prefixIcon: Icon(Icons.search),
                labelText: 'Поиск: товар, ID, терминал, файл, компьютер, №',
              ),
            ),
          ),
        ),
        SizedBox(
          width: 240,
          child: DropdownButtonFormField<String?>(
            // ignore: deprecated_member_use
            value: h.terminalKey,
            isExpanded: true,
            decoration: const InputDecoration(
                isDense: true,
                border: OutlineInputBorder(),
                labelText: 'Терминал'),
            items: [
              const DropdownMenuItem(value: null, child: Text('Все')),
              for (final k in h.terminalKeys)
                DropdownMenuItem(
                  value: k,
                  child: Text(h.terminalLabel(k),
                      overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (v) {
              _clearSelection();
              h.setTerminalKey(v);
            },
          ),
        ),
        SizedBox(
          width: 320,
          child: DropdownButtonFormField<int?>(
            // ignore: deprecated_member_use
            value: products.containsKey(h.productId) ? h.productId : null,
            isExpanded: true,
            decoration: const InputDecoration(
                isDense: true,
                border: OutlineInputBorder(),
                labelText: 'Товар'),
            items: [
              const DropdownMenuItem(value: null, child: Text('Все')),
              for (final e in products.entries)
                DropdownMenuItem(
                  value: e.key,
                  child: Text('${e.key} — ${e.value}',
                      overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (v) {
              _clearSelection();
              h.setProductId(v);
            },
          ),
        ),
        SizedBox(
          width: 170,
          child: DropdownButtonFormField<String?>(
            // ignore: deprecated_member_use
            value: h.status,
            isExpanded: true,
            decoration: const InputDecoration(
                isDense: true,
                border: OutlineInputBorder(),
                labelText: 'Статус'),
            items: const [
              DropdownMenuItem(value: null, child: Text('Все')),
              DropdownMenuItem(
                  value: RecordStatus.loaded, child: Text(RecordStatus.loaded)),
              DropdownMenuItem(
                  value: RecordStatus.deleted,
                  child: Text(RecordStatus.deleted)),
            ],
            onChanged: (v) {
              _clearSelection();
              h.setStatus(v);
            },
          ),
        ),
        OutlinedButton.icon(
          onPressed: () => _pickDates(h),
          icon: const Icon(Icons.date_range),
          label: Text(h.dateRange == null
              ? 'Период'
              : '${formatDate(h.dateRange!.start)} – ${formatDate(h.dateRange!.end)}'),
        ),
        if (h.hasFilters)
          TextButton.icon(
            onPressed: () {
              _searchCtrl.clear();
              _clearSelection();
              h.clearFilters();
            },
            icon: const Icon(Icons.filter_alt_off),
            label: const Text('Сбросить фильтры'),
          ),
      ],
    );
  }

  // ─────────────────────────── адаптивные таблицы ───────────────────────────

  Widget _cell(Widget child, {int? flex, double? width}) {
    final padded = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Align(alignment: Alignment.centerLeft, child: child),
    );
    if (flex != null) return Expanded(flex: flex, child: padded);
    return SizedBox(width: width ?? 0, child: padded);
  }

  Widget _headW(Widget text, {double? width}) =>
      SizedBox(width: width ?? 0, child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Align(alignment: Alignment.centerLeft, child: text),
      ));

  Widget _textCell(UploadRecord r) => Text(
        r.productName,
        overflow: TextOverflow.ellipsis,
      );

  Widget _selectAllBox(List<UploadRecord> records) {
    final ids = [
      for (final r in records)
        if (r.id != null && r.isLoaded) r.id!
    ];
    final selectedCount = ids.where(_selection.contains).length;
    final value = ids.isEmpty
        ? false
        : selectedCount == ids.length
            ? true
            : selectedCount > 0
                ? null
                : false;
    return Checkbox(
      tristate: true,
      value: value,
      onChanged: ids.isEmpty ? null : (_) => _toggleAll(records),
    );
  }

  Widget _rowCheckbox(UploadRecord r, List<UploadRecord> records) => Checkbox(
        value: r.id != null && _selection.contains(r.id!),
        onChanged: r.isLoaded && r.id != null
            ? (_) => _toggleRecord(r, records)
            : null,
      );

  Widget _buildWideTable(HistoryProvider h, List<UploadRecord> records) {
    Widget header() => Container(
          padding: const EdgeInsets.symmetric(vertical: 8),
          decoration: BoxDecoration(
            border: Border(
                bottom: BorderSide(
                    color: Theme.of(context).colorScheme.outlineVariant)),
          ),
          child: Row(
            children: [
              SizedBox(width: 44, child: Center(child: _selectAllBox(records))),
              _headW(const Text('№', style: TextStyle(fontWeight: FontWeight.w600)), width: 56),
              _headW(const Text('Дата', style: TextStyle(fontWeight: FontWeight.w600)), width: 150),
              _cell(const Text('Терминал', style: TextStyle(fontWeight: FontWeight.w600)), flex: 2),
              _headW(const Text('ID', style: TextStyle(fontWeight: FontWeight.w600)), width: 64),
              _cell(const Text('Товар', style: TextStyle(fontWeight: FontWeight.w600)), flex: 3),
              _cell(const Text('Файл', style: TextStyle(fontWeight: FontWeight.w600)), flex: 2),
              _headW(const Text('Кодов', style: TextStyle(fontWeight: FontWeight.w600)), width: 64),
              _headW(const Text('HTTP', style: TextStyle(fontWeight: FontWeight.w600)), width: 60),
              _headW(const Text('Статус', style: TextStyle(fontWeight: FontWeight.w600)), width: 120),
              _cell(const Text('Компьютер', style: TextStyle(fontWeight: FontWeight.w600)), flex: 2),
              _cell(const Text('Удалил (ПК)', style: TextStyle(fontWeight: FontWeight.w600)), flex: 2),
              const SizedBox(width: 96),
            ],
          ),
        );

    return Column(
      children: [
        header(),
        Expanded(
          child: ListView.separated(
            itemCount: records.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (_, i) => _wideRow(h, records, records[i], i),
          ),
        ),
      ],
    );
  }

  Widget _wideRow(
      HistoryProvider h, List<UploadRecord> records, UploadRecord r, int i) {
    final selected = r.id != null && _selection.contains(r.id!);
    return Material(
      color: selected
          ? Theme.of(context).colorScheme.primaryContainer.withAlpha(90)
          : Colors.transparent,
      child: InkWell(
        onTap: () => _showDetails(r),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              SizedBox(
                  width: 44,
                  child: Center(child: _rowCheckbox(r, records))),
              _cell(Text('${r.id}'), width: 56),
              _cell(Text(formatDateTime(r.uploadedAt)), width: 150),
              _cell(Text(h.terminalLabel(r.terminalKey),
                  overflow: TextOverflow.ellipsis), flex: 2),
              _cell(Text('${r.productId}'), width: 64),
              _cell(_textCell(r), flex: 3),
              _cell(Text(r.fileName, overflow: TextOverflow.ellipsis), flex: 2),
              _cell(Text('${r.codesCount}'), width: 64),
              _cell(Text('${r.httpStatus}'), width: 60),
              _cell(_statusBadge(r), width: 120),
              _cell(Text(r.author.isEmpty ? '—' : r.author,
                  overflow: TextOverflow.ellipsis), flex: 2),
              _cell(Text(r.deletedBy.isEmpty ? '—' : r.deletedBy,
                  overflow: TextOverflow.ellipsis), flex: 2),
              SizedBox(width: 96, child: _rowActions(h, r)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCompactTable(HistoryProvider h, List<UploadRecord> records) {
    Widget header() => Container(
          padding: const EdgeInsets.symmetric(vertical: 8),
          decoration: BoxDecoration(
            border: Border(
                bottom: BorderSide(
                    color: Theme.of(context).colorScheme.outlineVariant)),
          ),
          child: Row(
            children: [
              SizedBox(width: 44, child: Center(child: _selectAllBox(records))),
              _headW(const Text('Дата', style: TextStyle(fontWeight: FontWeight.w600)), width: 150),
              _cell(const Text('Терминал', style: TextStyle(fontWeight: FontWeight.w600)), flex: 2),
              _cell(const Text('Товар', style: TextStyle(fontWeight: FontWeight.w600)), flex: 3),
              _headW(const Text('Кодов', style: TextStyle(fontWeight: FontWeight.w600)), width: 64),
              _headW(const Text('Статус', style: TextStyle(fontWeight: FontWeight.w600)), width: 120),
              const SizedBox(width: 96),
            ],
          ),
        );

    return Column(
      children: [
        header(),
        Expanded(
          child: ListView.separated(
            itemCount: records.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (_, i) {
              final r = records[i];
              final selected = r.id != null && _selection.contains(r.id!);
              return Material(
                color: selected
                    ? Theme.of(context)
                        .colorScheme
                        .primaryContainer
                        .withAlpha(90)
                    : Colors.transparent,
                child: InkWell(
                  onTap: () => _showDetails(r),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        SizedBox(
                            width: 44,
                            child: Center(
                                child: _rowCheckbox(r, records))),
                        _cell(Text(formatDateTime(r.uploadedAt)),
                            width: 150),
                        _cell(Text(h.terminalLabel(r.terminalKey),
                            overflow: TextOverflow.ellipsis), flex: 2),
                        _cell(_textCell(r), flex: 3),
                        _cell(Text('${r.codesCount}'), width: 64),
                        _cell(_statusBadge(r), width: 120),
                        SizedBox(width: 96, child: _rowActions(h, r)),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  /// Узкое окно — записи карточками, чтобы функциональные кнопки не обрезались.
  Widget _buildCards(HistoryProvider h, List<UploadRecord> records) {
    return ListView.separated(
      itemCount: records.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (_, i) {
        final r = records[i];
        final selected = r.id != null && _selection.contains(r.id!);
        return Material(
          color: selected
              ? Theme.of(context).colorScheme.primaryContainer.withAlpha(90)
              : Colors.transparent,
          child: InkWell(
            onTap: () => _showDetails(r),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _rowCheckbox(r, records),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '№${r.id} · ${r.productName}',
                          style: const TextStyle(fontWeight: FontWeight.w600),
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${formatDateTime(r.uploadedAt)} · '
                          '${h.terminalLabel(r.terminalKey)}',
                          style: const TextStyle(fontSize: 12.5),
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          'Файл: ${r.fileName} · кодов: ${r.codesCount} · '
                          'HTTP ${r.httpStatus}',
                          style: const TextStyle(fontSize: 12.5),
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          'Компьютер: ${r.author.isEmpty ? '—' : r.author} · '
                          'удалил: ${r.deletedBy.isEmpty ? '—' : r.deletedBy}',
                          style: const TextStyle(fontSize: 12.5),
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            _statusBadge(r),
                            const Spacer(),
                            _rowActions(h, r),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _statusBadge(UploadRecord r) => StatusBadge(
        loaded: r.isLoaded,
        text: r.status,
      );

  Widget _rowActions(HistoryProvider h, UploadRecord r) {
    if (r.id != null && h.deletingIds.contains(r.id)) {
      return const Center(
        child: SizedBox(
            width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          tooltip: 'Коды записи',
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
          icon: const Icon(Icons.list_alt),
          onPressed: () => _showDetails(r),
        ),
        if (r.isLoaded)
          IconButton(
            tooltip: 'Удалить с терминала',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
            icon: const Icon(Icons.delete_outline, color: Colors.red),
            onPressed: h.isDeleting ? null : () => _delete(r),
          ),
      ],
    );
  }
}
