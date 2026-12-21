import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/terminal.dart';
import '../providers/monitor_provider.dart' show MonitorProvider;
import '../providers/monitor_provider.dart';
import '../providers/upload_provider.dart';
import '../services/settings_service.dart';
import 'terminal_dialog.dart';
import 'widgets.dart';

/// Список терминалов: добавить, изменить, удалить.
class TerminalsScreen extends StatelessWidget {
  const TerminalsScreen({super.key});

  Future<void> _add(BuildContext context) async {
    if (!context.read<SettingsService>().adminMode) {
      showSnack(context, 'Добавлять терминалы может только администратор',
          error: true);
      return;
    }
    final provider = context.read<MonitorProvider>();
    final result = await showDialog<TerminalForm>(
      context: context,
      builder: (_) => const TerminalDialog(),
    );
    if (result == null) return;

    final error = await provider.addTerminal(result.name, result.url);
    if (!context.mounted) return;
    if (error != null) {
      showSnack(context, error, error: true);
    } else {
      await context.read<UploadProvider>().reloadTerminals();
    }
  }

  Future<void> _edit(BuildContext context, Terminal terminal) async {
    if (!context.read<SettingsService>().adminMode) {
      showSnack(context, 'Изменять терминалы может только администратор',
          error: true);
      return;
    }
    final provider = context.read<MonitorProvider>();
    final result = await showDialog<TerminalForm>(
      context: context,
      builder: (_) => TerminalDialog(terminal: terminal),
    );
    if (result == null) return;

    await provider.updateTerminal(
      terminal.copyWith(name: result.name, url: result.url),
    );
    if (context.mounted) {
      await context.read<UploadProvider>().reloadTerminals();
    }
  }

  Future<void> _delete(BuildContext context, Terminal terminal) async {
    if (!context.read<SettingsService>().adminMode) {
      showSnack(context, 'Удалять терминалы может только администратор',
          error: true);
      return;
    }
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
    if (confirmed == true) {
      await provider.deleteTerminal(terminal);
      if (context.mounted) {
        await context.read<UploadProvider>().reloadTerminals();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.watch<MonitorProvider>();
    final admin = context.watch<SettingsService>().adminMode;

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
                onPressed: admin ? () => _add(context) : null,
                icon: const Icon(Icons.add),
                label: const Text('Добавить терминал'),
              ),
            ],
          ),
          if (!admin) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.orange.withAlpha(20),
                border: Border.all(color: Colors.orange.withAlpha(120)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text(
                'Список терминалов меняет только администратор. Чтобы добавить, '
                'изменить или удалить терминал, включите «Режим администратора» '
                'на вкладке «Настройки».',
                style: TextStyle(color: Colors.deepOrange, fontSize: 12.5),
              ),
            ),
          ],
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
                          onChanged: admin
                              ? (value) => p.updateTerminal(
                                    terminal.copyWith(isEnabled: value),
                                  )
                              : null,
                        ),
                        IconButton(
                          icon: const Icon(Icons.edit_outlined),
                          tooltip: 'Изменить',
                          onPressed: admin ? () => _edit(context, terminal) : null,
                        ),
                        IconButton(
                          icon: const Icon(Icons.delete_outline),
                          tooltip: 'Удалить',
                          onPressed:
                              admin ? () => _delete(context, terminal) : null,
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
