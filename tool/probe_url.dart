// Проверка того, какой путь реально приходит на терминал при запросе карточки кода.
import 'dart:convert';
import 'dart:io';

import 'package:honest_sign_manager/services/terminal_api.dart';
import 'package:honest_sign_manager/utils/terminal_address.dart';

Future<void> main() async {
  final seen = <String>[];
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    seen.add('${request.method} raw=${request.uri.toString()} '
        'path=${request.uri.path} segs=${request.uri.pathSegments}');
    request.response.statusCode = 200;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode({'status': 'NEW', 'productId': 1}));
    await request.response.close();
  });

  final terminal =
      TerminalAddress.tryParse('http://127.0.0.1:${server.port}/api')!;
  final api = TerminalApi('token');

  // Разные байтовые наборы, включая base64 с «+», «/» и «=».
  final samples = <String>[
    'MDEwNDYzODI4MTg5NzIxODIxNQ==',
    'ab+cd/ef==',
    'a/b+c=',
    'AB1',
  ];

  for (final code in samples) {
    await api.getCode(terminal: terminal, base64Code: code);
    final last = seen.last;
    final path = Uri.parse('http://x${last.split('path=')[1].split(' ')[0]}');
    final decoded = Uri.decodeComponent('/${path.pathSegments.last}');
    print('code=$code');
    print('  -> $last');
    print('  decoded last segment: $decoded');
    print('  matches original: ${decoded == code}');
  }

  await server.close(force: true);
}
