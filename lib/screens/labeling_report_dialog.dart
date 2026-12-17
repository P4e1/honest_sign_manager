import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/product.dart';
import '../models/stock_period.dart';
import '../models/terminal.dart';
import '../providers/monitor_provider.dart';
import '../services/labeling_exporter.dart';
import '../services/monitor_service.dart';
import '../services/settings_service.dart';
import 'widgets.dart';

/// Выгрузка отчёта о нанесении по одному товару и терминалу.
class LabelingReportDialog extends StatefulWidget {
  const LabelingReportDialog({super.key});

  @override
  State<LabelingReportDialog> createState() => _LabelingReportDialogState();
}

class _LabelingReportDialogState extends State<LabelingReportDialog> {
  Product? _product;
  Terminal? _terminal;
  StockPeriod _period = StockPeriod.month;

  bool _loading = false;
  String? _error;
  String? _progress;

  Future<void> _build() async {
    final product = _product;
    final terminal = _terminal;
    if (product == null || terminal == null) return;

    setState(() {
      _loading = true;
      _error = null;
      _progress = 'Загрузка истории…';
    });

    try {
      final settings = context.read<SettingsService>();
      final service = MonitorService(settings);

      final result = await service.fetchLabeling(
        terminal: terminal,
        product: product,
        period: _period,
        onProgress: (loaded) {
          if (mounted) setState(() => _progress = 'Загружено записей: $loaded');
        },
      );

      if (!result.ok) {
        if (mounted) {
          setState(() {
            _error = result.error;
            _loading = false;
          });
        }
        return;
      }

      final freeCount = await service.fetchFreeCount(
        terminal: terminal,
        product: product,
      ) ??
          0;

      final bytes = LabelingExporter.buildReport(
        product: product,
        terminal: terminal,
        freeCount: freeCount,
        labeling: result.records!,
        period: _period,
        generatedAt: DateTime.now(),
      );

      if (!mounted) return;

      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Сохранить отчёт о нанесении',
        fileName: 'Нанесение_${product.id}_${_stamp()}.xlsx',
        type: FileType.custom,
        allowedExtensions: ['xlsx'],
      );
      if (path == null) {
        if (mounted) setState(() => _loading = false);
        return;
      }

      await File(path).writeAsBytes(bytes, flush: true);
      if (mounted) {
        Navigator.of(context).pop(
          'Отчёт сохранён: ${result.records!.length} записей',
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = 'Ошибка: $e';
          _loading = false;
        });
      }
    }
  }

  static String _stamp() {
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${now.year}-${two(now.month)}-${two(now.day)}';
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<MonitorProvider>();
    final terminals = p.enabledTerminals;
    final products = p.visibleProducts;

    return AlertDialog(
      title: const Text('Отчёт о нанесении'),
      content: SizedBox(
        width: 520,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Отчёт формируется по одному товару на одном терминале: '
              'API отдаёт историю целиком по терминалу, и товар '
              'отбирается уже на клиенте.',
              style: TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 16),
            _ProductPicker(
              products: products,
              selected: _product,
              onChanged: (value) => setState(() => _product = value),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<Terminal>(
              // ignore: deprecated_member_use
              value: _terminal,
              isExpanded: true,
              decoration: const InputDecoration(
                isDense: true,
                border: OutlineInputBorder(),
                labelText: 'Терминал',
              ),
              items: [
                for (final t in terminals)
                  DropdownMenuItem(value: t, child: Text(t.name)),
              ],
              onChanged: _loading ? null : (v) => setState(() => _terminal = v),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<StockPeriod>(
              // ignore: deprecated_member_use
              value: _period,
              isExpanded: true,
              decoration: const InputDecoration(
                isDense: true,
                border: OutlineInputBorder(),
                labelText: 'Период',
              ),
              items: [
                for (final period in StockPeriod.values)
                  DropdownMenuItem(value: period, child: Text(period.label)),
              ],
              onChanged: _loading
                  ? null
                  : (v) => setState(() => _period = v ?? StockPeriod.month),
            ),
            if (_progress != null) ...[
              const SizedBox(height: 16),
              Row(
                children: [
                  const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2)),
                  const SizedBox(width: 12),
                  Expanded(child: Text(_progress!)),
                ],
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 16),
              Text(_error!, style: const TextStyle(color: Colors.red)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _loading ? null : () => Navigator.of(context).pop(),
          child: const Text('Отмена'),
        ),
        FilledButton.icon(
          onPressed: _loading || _product == null || _terminal == null
              ? null
              : _build,
          icon: const Icon(Icons.description_outlined),
          label: Text(_loading ? 'Формирование…' : 'Сформировать'),
        ),
      ],
    );
  }
}

/// Поиск товара по ID или названию.
class _ProductPicker extends StatelessWidget {
  final List<Product> products;
  final Product? selected;
  final ValueChanged<Product?> onChanged;

  const _ProductPicker({
    required this.products,
    required this.selected,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Autocomplete<Product>(
      displayStringForOption: (p) => p.label,
      optionsBuilder: (value) {
        final query = value.text.trim().toLowerCase();
        if (query.isEmpty) return products;
        return products.where((p) =>
            p.id.toString().startsWith(query) ||
            p.name.toLowerCase().contains(query));
      },
      onSelected: onChanged,
      fieldViewBuilder: (context, controller, focus, onSubmit) => TextField(
        controller: controller,
        focusNode: focus,
        decoration: const InputDecoration(
          isDense: true,
          border: OutlineInputBorder(),
          labelText: 'Товар',
          prefixIcon: Icon(Icons.inventory_2_outlined),
        ),
      ),
    );
  }
}

/// Показывает итог диалога пользователю.
Future<void> showLabelingReport(BuildContext context) async {
  final message = await showDialog<String>(
    context: context,
    builder: (_) => const LabelingReportDialog(),
  );
  if (message != null && context.mounted) showSnack(context, message);
}
