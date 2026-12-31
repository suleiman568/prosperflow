import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:prosperflow/src/sync/time_limit_client.dart';

/// Against real sockets, because the point is what happens to the connection.
void main() {
  const limit = Duration(milliseconds: 200);

  TimeLimitClient client() {
    final client = TimeLimitClient(
      http.Client(),
      sendLimit: limit,
      fetchLimit: limit,
    );
    addTearDown(client.close);
    return client;
  }

  test(
    'a request with no answer fails, and its connection is closed',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final closed = Completer<void>();
      server.listen(
        (socket) => socket.listen(
          (_) {}, // Hears it, and says nothing.
          onDone: closed.complete,
          onError: (Object _) => closed.complete(),
        ),
      );

      await expectLater(
        client().patch(
          Uri.parse('http://127.0.0.1:${server.port}/'),
          body: 'x',
        ),
        throwsA(isA<http.ClientException>()),
      );

      // Still open, the old edit could arrive after a newer one.
      await closed.future.timeout(const Duration(seconds: 2));
    },
  );

  test('an answer that stalls half way fails too', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen(
      (socket) => socket.listen(
        (_) => socket.write('HTTP/1.1 200 OK\r\ncontent-length: 99\r\n\r\nhal'),
        onError: (Object _) {},
      ),
    );

    await expectLater(
      client().get(Uri.parse('http://127.0.0.1:${server.port}/')),
      throwsA(isA<http.ClientException>()),
    );
  });

  test('an answered request is passed on unchanged', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((request) async {
      final body = await utf8.decodeStream(request);
      request.response
        ..statusCode = 201
        ..write('${request.method} ${request.headers.value('x-key')} $body');
      await request.response.close();
    });

    final response = await client().post(
      Uri.parse('http://127.0.0.1:${server.port}/'),
      headers: {'x-key': 'k'},
      body: '₦5',
    );

    expect(response.statusCode, 201);
    expect(utf8.decode(response.bodyBytes), 'POST k ₦5');
  });
}
