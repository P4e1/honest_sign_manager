import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/product.dart';
import '../models/terminal.dart';
import '../providers/monitor_provider.dart';
import '../services/settings_service.dart';
import 'labeling_report_dialog.dart';
import 'report_screen.dart';
import 'widgets.dart';

/// Главный экран: сколько кодов ЧЗ осталось на терминалах.
class MonitoringScreen extends StatelessWidget {
  const MonitoringScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final p = context.watch<MonitorProvider>();

    return Column(
      children: [
        _Toolbar(provider: p),
        if (p.error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: ResultBanner(
              success: false,
              message: p.error!,
            ),
          ),
        if (p.progressText != null && p.isLoading)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Row(
              children: [
                const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 12),
                Expanded(child: Text(p.progressText!)),
                TextButton(
                  onPressed: p.cancelPoll,
                  child: const Text('Остановить'),
                ),
              ],
            ),
          ),
        const Divider(height: 1),
        Expanded(child: _StockTable(provider: p)),
      ],
    );
  }
}

class _Toolbar extends StatelessWidget {
  final MonitorProvider provider;
  const _Toolbar({required this.provider});

  @override
  Widget build(BuildContext context) {
    final p = provider;
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  decoration: const InputDecoration(
                    isDense: true,
                    border: OutlineInputBorder(),
                    prefixIcon: Icon(Icons.search),
                    hintText: 'Поиск по ID или наименованию товара',
                  ),
                  onChanged: p.setSearch,
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                height: 44,
                child: FilledButton.icon(
                  onPressed: p.canPoll ? p.poll : null,
                  icon: p.isLoading
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.refresh),
                  label: Text(p.isLoading ? 'Опрос…' : 'Обновить остатки'),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                height: 44,
                child: OutlinedButton.icon(
                  onPressed: p.results.isEmpty
                      ? null
                      : () => Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => const ReportScreen(),
                            ),
                          ),
                  icon: const Icon(Icons.table_view),
                  label: const Text('Остатки'),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                height: 44,
                child: OutlinedButton.icon(
                  onPressed:
                      p.products.isEmpty || p.enabledTerminals.isEmpty
                          ? null
                          : () => showLabelingReport(context),
                  icon: const Icon(Icons.description_outlined),
                  label: const Text('Нанесение'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _FilterControls(provider: p),
              if (p.loadedAt != null)
                StatChip(
                  icon: Icons.schedule,
                  color: theme.colorScheme.primary,
                  text: 'Данные на ${formatDateTime(p.loadedAt!)}',
                ),
              if (p.belowThresholdCount > 0)
                StatChip(
                  icon: Icons.warning_amber,
                  color: Colors.orange,
                  text: 'Ниже порога: ${p.belowThresholdCount}',
                ),
              StatChip(
                icon: Icons.inventory_2_outlined,
                color: Colors.grey,
                text: 'Товаров: ${p.filteredProducts.length} '
                    'из ${p.visibleProducts.length}',
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _FilterControls extends StatelessWidget {
  final MonitorProvider provider;
  const _FilterControls({required this.provider});

  @override
  Widget build(BuildContext context) {
    final p = provider;

    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        SizedBox(
          width: 190,
          child: DropdownButtonFormField<int?>(
            // ignore: deprecated_member_use
            value: p.filterTerminalDbId,
            isExpanded: true,
            decoration: const InputDecoration(
              isDense: true,
              border: OutlineInputBorder(),
              labelText: 'Терминал',
            ),
            items: [
              const DropdownMenuItem(value: null, child: Text('Все терминалы')),
              for (final t in p.terminals)
                DropdownMenuItem(value: t.dbId, child: Text(t.name)),
            ],
            onChanged: p.setFilterTerminal,
          ),
        ),
        SizedBox(
          width: 190,
          child: DropdownButtonFormField<StockFilterMode>(
            // ignore: deprecated_member_use
            value: p.filterMode,
            isExpanded: true,
            decoration: const InputDecoration(
              isDense: true,
              border: OutlineInputBorder(),
              labelText: 'Остаток',
            ),
            items: [
              for (final mode in StockFilterMode.values)
                DropdownMenuItem(value: mode, child: Text(mode.label)),
            ],
            onChanged: (mode) =>
                mode == null ? null : p.setFilterMode(mode),
          ),
        ),
        if (p.filterMode == StockFilterMode.lessThan ||
            p.filterMode == StockFilterMode.moreThan)
          SizedBox(
            width: 110,
            child: _NumberField(
              initial: p.filterValue,
              label: 'Штук',
              onChanged: p.setFilterValue,
            ),
          ),
      ],
    );
  }
}

/// Числовое поле, которое не сбрасывает курсор при каждом нажатии.
class _NumberField extends StatefulWidget {
  final int initial;
  final String label;
  final ValueChanged<int> onChanged;

  const _NumberField({
    required this.initial,
    required this.label,
    required this.onChanged,
  });

  @override
  State<_NumberField> createState() => _NumberFieldState();
}

class _NumberFieldState extends State<_NumberField> {
  late final TextEditingController _ctrl =
      TextEditingController(text: widget.initial.toString());

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: _ctrl,
      keyboardType: TextInputType.number,
      decoration: InputDecoration(
        isDense: true,
        border: const OutlineInputBorder(),
        labelText: widget.label,
      ),
      onChanged: (value) {
        final parsed = int.tryParse(value);
        if (parsed != null) widget.onChanged(parsed);
      },
    );
  }
}

/// Таблица: строки — товары, столбцы — терминалы.
class _StockTable extends StatelessWidget {
  final MonitorProvider provider;
  const _StockTable({required this.provider});

  @override
  Widget build(BuildContext context) {
    final p = provider;

    if (p.products.isEmpty) {
      return const _EmptyState(
        icon: Icons.inventory_2_outlined,
        title: 'Справочник товаров не загружен',
        text: 'Откройте «Настройки» и импортируйте файл со столбцами '
            'A — ID, B — наименование.',
      );
    }

    if (p.enabledTerminals.isEmpty) {
      return const _EmptyState(
        icon: Icons.router_outlined,
        title: 'Нет терминалов',
        text: 'Добавьте терминалы на вкладке «Терминалы» — без них '
            'опрашивать нечего.',
      );
    }

    final terminals = p.enabledTerminals;
    final products = p.filteredProducts;
    final threshold = context.read<SettingsService>().threshold;

    if (products.isEmpty) {
      return const _EmptyState(
        icon: Icons.filter_alt_off,
        title: 'Ничего не подходит под фильтр',
        text: 'Измените условие по остатку или поисковый запрос.',
      );
    }

    return Scrollbar(
      child: SingleChildScrollView(
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: DataTable(
            headingRowHeight: 52,
            dataRowMinHeight: 36,
            dataRowMaxHeight: 44,
            columnSpacing: 20,
            columns: [
              const DataColumn(label: Text('ID')),
              const DataColumn(label: Text('Товар')),
              for (final t in terminals)
                DataColumn(
                  label: Tooltip(
                    message: t.url,
                    child: Text(t.name),
                  ),
                ),
              const DataColumn(label: Text('Всего')),
            ],
            rows: [
              for (final product in products)
                _row(context, p, product, terminals, threshold),
            ],
          ),
        ),
      ),
    );
  }

  DataRow _row(
    BuildContext context,
    MonitorProvider p,
    Product product,
    List<Terminal> terminals,
    int threshold,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final total = p.totalFor(product.id);

    return DataRow(
      cells: [
        DataCell(Text('${product.id}', style: monoStyle)),
        DataCell(
          SizedBox(
            width: 320,
            child: Text(
              product.name,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: product.isHidden ? scheme.outline : null,
                fontStyle: product.isHidden ? FontStyle.italic : null,
              ),
            ),
          ),
        ),
        for (final terminal in terminals)
          _cell(context, p, product, terminal, threshold),
        DataCell(
          Text(
            total == null ? '—' : '$total',
            style: TextStyle(
              fontWeight: FontWeight.bold,
              color: total == null
                  ? scheme.outline
                  : total < threshold
                      ? Colors.red.shade700
                      : null,
            ),
          ),
        ),
      ],
    );
  }

  DataCell _cell(
    BuildContext context,
    MonitorProvider p,
    Product product,
    Terminal terminal,
    int threshold,
  ) {
    if (!p.hasResultFor(product.id, terminal)) {
      final outline = Theme.of(context).colorScheme.outline;
      return DataCell(Text('—', style: TextStyle(color: outline)));
    }

    final count = p.countFor(product.id, terminal);
    if (count == null) {
      return const DataCell(Tooltip(
        message: 'Не удалось получить остаток',
        child: Icon(Icons.error_outline, size: 18, color: Colors.orange),
      ));
    }

    final low = count < threshold;
    return DataCell(
      Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: low ? Colors.red.shade50 : null,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Text(
          '$count',
          style: TextStyle(
            fontWeight: low ? FontWeight.bold : FontWeight.normal,
            color: low ? Colors.red.shade700 : null,
          ),
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String text;

  const _EmptyState({
    required this.icon,
    required this.title,
    required this.text,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 56, color: scheme.outline),
            const SizedBox(height: 16),
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            SizedBox(
              width: 420,
              child: Text(
                text,
                textAlign: TextAlign.center,
                style: TextStyle(color: scheme.outline),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
