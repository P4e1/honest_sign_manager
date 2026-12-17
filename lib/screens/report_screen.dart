import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/product.dart';
import '../models/terminal.dart';
import '../providers/monitor_provider.dart';
import '../services/settings_service.dart';
import '../services/stock_exporter.dart';
import 'widgets.dart';

/// Предпросмотр отчёта и сохранение в .xlsx.
class ReportScreen extends StatelessWidget {
  const ReportScreen({super.key});

  Future<void> _save(BuildContext context) async {
    final provider = context.read<MonitorProvider>();
    final settings = context.read<SettingsService>();

    final path = await FilePicker.platform.saveFile(
      dialogTitle: 'Сохранить отчёт по остаткам',
      fileName: 'Остатки_остатки_ЧЗ_${_stamp()}.xlsx',
      type: FileType.custom,
      allowedExtensions: ['xlsx'],
    );
    if (path == null) return;

    try {
      final bytes = StockExporter.buildMatrix(
        products: provider.filteredProducts,
        terminals: provider.enabledTerminals,
        countFor: provider.countFor,
        generatedAt: DateTime.now(),
        threshold: settings.threshold,
      );
      await File(path).writeAsBytes(bytes, flush: true);
      if (context.mounted) {
        showSnack(context, 'Отчёт сохранён: $path');
      }
    } catch (e) {
      if (context.mounted) {
        showSnack(context, 'Не удалось сохранить: $e', error: true);
      }
    }
  }

  static String _stamp() {
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${now.year}-${two(now.month)}-${two(now.day)}_'
        '${two(now.hour)}${two(now.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<MonitorProvider>();
    final threshold = context.read<SettingsService>().threshold;
    final terminals = p.enabledTerminals;
    final products = p.filteredProducts;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Отчёт по остаткам'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton.icon(
              onPressed: products.isEmpty ? null : () => _save(context),
              icon: const Icon(Icons.save_alt),
              label: const Text('Сохранить в Excel'),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                StatChip(
                  icon: Icons.inventory_2_outlined,
                  color: Colors.indigo,
                  text: 'Товаров: ${products.length}',
                ),
                StatChip(
                  icon: Icons.router,
                  color: Colors.indigo,
                  text: 'Терминалов: ${terminals.length}',
                ),
                StatChip(
                  icon: Icons.warning_amber,
                  color: Colors.orange,
                  text: 'Порог: меньше $threshold',
                ),
                if (p.loadedAt != null)
                  StatChip(
                    icon: Icons.schedule,
                    color: Colors.grey,
                    text: 'Данные на ${formatDateTime(p.loadedAt!)}',
                  ),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'В файл попадут товары и терминалы с учётом текущих фильтров. '
                'Лист «Сводка» — итоги, лист «Остатки» — таблица по каждому товару.',
                style: TextStyle(fontSize: 12),
              ),
            ),
          ),
          const SizedBox(height: 12),
          const Divider(height: 1),
          Expanded(
            child: _Preview(
              products: products,
              terminals: terminals,
              provider: p,
              threshold: threshold,
            ),
          ),
        ],
      ),
    );
  }
}

class _Preview extends StatelessWidget {
  final List<Product> products;
  final List<Terminal> terminals;
  final MonitorProvider provider;
  final int threshold;

  const _Preview({
    required this.products,
    required this.terminals,
    required this.provider,
    required this.threshold,
  });

  @override
  Widget build(BuildContext context) {
    return Scrollbar(
      child: SingleChildScrollView(
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: DataTable(
            headingRowHeight: 48,
            dataRowMinHeight: 32,
            dataRowMaxHeight: 40,
            columns: [
              const DataColumn(label: Text('ID')),
              const DataColumn(label: Text('Товар')),
              for (final t in terminals) DataColumn(label: Text(t.name)),
              const DataColumn(label: Text('Всего')),
            ],
            rows: [
              for (final product in products)
                DataRow(
                  cells: [
                    DataCell(Text('${product.id}', style: monoStyle)),
                    DataCell(SizedBox(
                      width: 300,
                      child: Text(product.name,
                          overflow: TextOverflow.ellipsis),
                    )),
                    for (final terminal in terminals)
                      DataCell(Text(
                        provider.countFor(product.id, terminal)?.toString() ??
                            '',
                      )),
                    DataCell(Text(
                      provider.totalFor(product.id)?.toString() ?? '',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    )),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}
