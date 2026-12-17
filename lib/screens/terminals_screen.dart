import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/terminal.dart';
import '../providers/monitor_provider.dart' show MonitorProvider;
import '../providers/monitor_provider.dart';
import 'terminal_dialog.dart';
import 'widgets.dart';

/// Список терминалов: добавить, изменить, удалить.
class TerminalsScreen extends StatelessWidget {
  const TerminalsScreen({super.key});

  Future<void> _add(BuildContext context) async {
    final provider = context.read<MonitorProvider>();
    final result = await showDialog<TerminalForm>(
      context: context,
      builder: (_) => const TerminalDialog(),
    );
    if (result == null) return;

    final error = await provider.addTerminal(result.name, result.url);
    if (error != null && context.mounted) {
      showSnack(context, error, error: true);
    }
  }

  Future<void> _edit(BuildContext context, Terminal terminal) async {
    final provider = context.read<MonitorProvider>();
    final result = await showDialog<TerminalForm>(
      context: context,
      builder: (_) => TerminalDialog(terminal: terminal),
    );
    if (result == null) return;

    await provider.updateTerminal(
      terminal.copyWith(name: result.name, url: result.url),
    );
  }

  Future<void> _delete(BuildContext context, Terminal terminal) async {
    final provider = context.read<MonitorProvider>();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Удалить терминал?'),
        content: Text('«${terminal.name}» будет убран из списка мониторинга. '
            'Остатки по нему перестанут опрашиваться.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (confirmed == true) await provider.deleteTerminal(terminal);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<MonitorProvider>();

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Терминалы, которые опрашиваются',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              FilledButton.icon(
                onPressed: () => _add(context),
                icon: const Icon(Icons.add),
                label: const Text('Добавить терминал'),
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (p.terminals.isEmpty)
            Expanded(
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.router_outlined,
                        size: 56,
                        color: Theme.of(context).colorScheme.outline),
                    const SizedBox(height: 16),
                    const Text('Терминалов пока нет'),
                    const SizedBox(height: 8),
                    const Text(
                      'Добавьте адреса весовых терминалов, например '
                      'http://192.168.1.82:4001/api',
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            )
          else
            Expanded(
              child: ListView.separated(
                itemCount: p.terminals.length,
                separatorBuilder: (context, index) => const Divider(height: 1),
                itemBuilder: (context, index) {
                  final terminal = p.terminals[index];
                  TerminalResult? result;
                  for (final r in p.results) {
                    if (r.terminal.dbId == terminal.dbId) {
                      result = r;
                      break;
                    }
                  }

                  return ListTile(
                    leading: Icon(
                      terminal.isEnabled ? Icons.router : Icons.router_outlined,
                      color: terminal.isEnabled
                          ? Theme.of(context).colorScheme.primary
                          : Theme.of(context).colorScheme.outline,
                    ),
                    title: Text(terminal.name),
                    subtitle: Text(terminal.url, style: monoStyle),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (result != null && result.fatalError != null)
                          const Tooltip(
                            message: 'Терминал не ответил при последнем опросе',
                            child: Icon(Icons.error_outline,
                                color: Colors.orange),
                          ),
                        if (result != null && result.ok)
                          Text(
                            '${result.knownCells} товаров за '
                            '${result.elapsed.inMilliseconds} мс',
                            style: TextStyle(
                              fontSize: 12,
                              color: Theme.of(context).colorScheme.outline,
                            ),
                          ),
                        const SizedBox(width: 8),
                        Switch(
                          value: terminal.isEnabled,
                          onChanged: (value) => p.updateTerminal(
                            terminal.copyWith(isEnabled: value),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.edit_outlined),
                          tooltip: 'Изменить',
                          onPressed: () => _edit(context, terminal),
                        ),
                        IconButton(
                          icon: const Icon(Icons.delete_outline),
                          tooltip: 'Удалить',
                          onPressed: () => _delete(context, terminal),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}
