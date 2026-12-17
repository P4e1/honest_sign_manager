import 'package:flutter/material.dart';

import '../models/terminal.dart';
import '../utils/terminal_address.dart';

/// Результат диалога: название и адрес.
class TerminalForm {
  final String name;
  final String url;
  const TerminalForm(this.name, this.url);
}

/// Диалог добавления и изменения терминала.
class TerminalDialog extends StatefulWidget {
  final Terminal? terminal;
  const TerminalDialog({super.key, this.terminal});

  @override
  State<TerminalDialog> createState() => _TerminalDialogState();
}

class _TerminalDialogState extends State<TerminalDialog> {
  late final TextEditingController _name =
      TextEditingController(text: widget.terminal?.name ?? '');
  late final TextEditingController _url =
      TextEditingController(text: widget.terminal?.url ?? '');

  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    final url = _url.text.trim();

    if (name.isEmpty) {
      setState(() => _error = 'Введите название');
      return;
    }
    if (url.isEmpty) {
      setState(() => _error = 'Введите адрес');
      return;
    }

    // Проверяем адрес тем же разбором, что и при опросе: если он
    // не разбирается сейчас, не разберётся и потом.
    final parsed = TerminalAddress.tryParse(url);
    if (parsed == null) {
      setState(() => _error = 'Некорректный адрес. Пример: '
          'http://192.168.1.82:4001/api');
      return;
    }

    Navigator.of(context).pop(TerminalForm(name, url));
  }

  @override
  Widget build(BuildContext context) {
    final isEdit = widget.terminal != null;

    return AlertDialog(
      title: Text(isEdit ? 'Изменить терминал' : 'Новый терминал'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _name,
              autofocus: true,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: 'Название',
                hintText: 'Весы упаковки №1',
                helperText: 'Как терминал будет называться в таблице',
              ),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _url,
              decoration: InputDecoration(
                border: const OutlineInputBorder(),
                labelText: 'Адрес',
                hintText: 'http://192.168.1.82:4001/api',
                helperText: 'Такой же адрес, как в приложении выгрузки',
                errorText: _error,
              ),
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(isEdit ? 'Сохранить' : 'Добавить'),
        ),
      ],
    );
  }
}
