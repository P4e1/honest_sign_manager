import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/code_selection.dart';
import '../models/marking_code.dart';
import '../models/upload_record.dart';
import '../providers/history_provider.dart';
import 'widgets.dart';

/// Карточка записи истории: параметры выгрузки и список кодов.
///
/// Коды можно выбирать обычным кликом, а диапазон — через Shift+клик,
/// и удалять выбранные коды с терминала.
/// Возвращает 'delete', если нажали «Удалить с терминала»,
/// или 'changed', если удалили выбранные коды.
class RecordDetailsDialog extends StatefulWidget {
  final UploadRecord record;
  const RecordDetailsDialog({super.key, required this.record});

  @override
  State<RecordDetailsDialog> createState() => _RecordDetailsDialogState();
}

class _RecordDetailsDialogState extends State<RecordDetailsDialog> {
  final CodeSelection _selection = CodeSelection();
  List<MarkingCode>? _codes;
  Object? _loadError;
  bool _showBase64 = false;
  bool _deleting = false;

  @override
  void initState() {
    super.initState();
    _loadCodes();
  }

  Future<void> _loadCodes() async {
    try {
      final codes =
          await context.read<HistoryProvider>().codesOf(widget.record);
      if (!mounted) return;
      setState(() => _codes = codes);
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadError = e);
    }
  }

  void _toggle(int index) {
    setState(() {
      _selection.toggle(
        index,
        extend: HardwareKeyboard.instance.isShiftPressed,
      );
    });
  }

  Future<void> _copy(List<MarkingCode> codes) async {
    final text =
        codes.map((c) => _showBase64 ? c.base64 : c.raw).join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      showSnack(context, 'Скопировано кодов: ${codes.length}');
    }
  }

  Future<void> _deleteSelected(List<MarkingCode> codes) async {
    if (!widget.record.isLoaded || _deleting) return;
    final picked = <MarkingCode>[
      for (final i in _selection.ordered)
        if (i >= 0 && i < codes.length) codes[i],
    ];
    if (picked.isEmpty) return;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Удалить выбранные коды (${picked.length})?'),
        content: Text(
            '${picked.length} кодов будут удалены с терминала ${widget.record.terminalKey}.\n'
            'Товар: ${widget.record.productLabel}\n\n'
            'Действие запишется на компьютер: ${Platform.localHostname}.'),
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

    setState(() => _deleting = true);
    final error = await context
        .read<HistoryProvider>()
        .deleteSelectedCodes(widget.record, picked);
    if (!mounted) return;
    setState(() => _deleting = false);

    if (error != null) {
      showSnack(context, error, error: true);
      return;
    }
    Navigator.pop(context, 'changed');
  }

  Widget _info(String label, String value) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 170,
              child: Text(label,
                  style: const TextStyle(fontWeight: FontWeight.w600)),
            ),
            Expanded(child: SelectableText(value)),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final r = widget.record;
    return AlertDialog(
      title: Row(
        children: [
          Text('Запись №${r.id}'),
          const SizedBox(width: 12),
          StatusBadge(
            loaded: r.isLoaded,
            text: r.status,
          ),
        ],
      ),
      content: SizedBox(
        width: 860,
        height: 620,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _info('Дата выгрузки', formatDateTime(r.uploadedAt)),
            if (r.deletedAt != null)
              _info('Дата удаления', formatDateTime(r.deletedAt!)),
            _info('Терминал', '${r.terminalKey}   (${r.terminalUrl})'),
            _info('Товар', r.productLabel),
            _info('Файл', r.fileName),
            _info('Ответ терминала', 'HTTP ${r.httpStatus}'),
            _info('Кодов', '${r.codesCount}'),
            _info('Компьютер (выгрузка)',
                r.author.isEmpty ? '—' : r.author),
            _info('Компьютер (удаление)',
                r.deletedBy.isEmpty ? '—' : r.deletedBy),
            const Divider(height: 24),
            Expanded(child: _codesList()),
          ],
        ),
      ),
      actions: [
        if (r.isLoaded)
          TextButton.icon(
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            onPressed: () => Navigator.pop(context, 'delete'),
            icon: const Icon(Icons.delete_outline),
            label: const Text('Удалить с терминала'),
          ),
        FilledButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Закрыть'),
        ),
      ],
    );
  }

  Widget _codesList() {
    if (_loadError != null) {
      return Text('Ошибка чтения кодов: $_loadError',
          style: const TextStyle(color: Colors.red));
    }
    final codes = _codes;
    if (codes == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (codes.isEmpty) return const Text('Кодов нет');

    final canEdit = widget.record.isLoaded;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text('Коды (${codes.length})',
                style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(width: 12),
            if (_selection.length > 0)
              Text('Выбрано: ${_selection.length}',
                  style: TextStyle(
                      color: Theme.of(context).colorScheme.primary,
                      fontWeight: FontWeight.w600)),
            const Spacer(),
            const Text('Base64'),
            Switch(
              value: _showBase64,
              onChanged: (v) => setState(() => _showBase64 = v),
            ),
            TextButton.icon(
              onPressed: () => _copy(codes),
              icon: const Icon(Icons.copy, size: 18),
              label: const Text('Копировать все'),
            ),
          ],
        ),
        if (canEdit)
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton.icon(
                onPressed: () => setState(() => _selection.selectAll(codes.length)),
                icon: const Icon(Icons.select_all, size: 18),
                label: const Text('Выбрать все'),
              ),
              if (_selection.length > 0)
                TextButton.icon(
                  onPressed: () => setState(_selection.clear),
                  icon: const Icon(Icons.deselect, size: 18),
                  label: const Text('Снять выделение'),
                ),
              FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: Colors.red),
                onPressed: _selection.isEmpty || _deleting
                    ? null
                    : () => _deleteSelected(codes),
                icon: _deleting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.delete_outline, size: 18),
                label: Text(
                    'Удалить выбранные (${_selection.length})'),
              ),
              const Text('Shift+клик — выбрать диапазон',
                  style: TextStyle(fontSize: 12, color: Colors.grey)),
            ],
          ),
        const SizedBox(height: 4),
        Expanded(
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border.all(
                  color: Theme.of(context).colorScheme.outlineVariant),
              borderRadius: BorderRadius.circular(8),
            ),
            child: ListView.builder(
              padding: const EdgeInsets.all(8),
              itemCount: codes.length,
              itemBuilder: (_, i) {
                final c = codes[i];
                final selected = _selection.contains(i);
                final row = Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${(i + 1).toString().padLeft(5)}.  '
                        '${_showBase64 ? c.base64 : c.raw}',
                        style: monoStyle,
                      ),
                    ),
                  ],
                );
                if (!canEdit) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 4, vertical: 4),
                    child: row,
                  );
                }
                return Material(
                  color: selected
                      ? Theme.of(context).colorScheme.primaryContainer
                      : Colors.transparent,
                  child: InkWell(
                    onTap: () => _toggle(i),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Row(
                        children: [
                          Checkbox(
                            value: selected,
                            onChanged: (_) => _toggle(i),
                            visualDensity: VisualDensity.compact,
                          ),
                          Expanded(child: row),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}
