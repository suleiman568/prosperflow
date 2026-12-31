import 'dart:async';

import 'package:http/http.dart' as http;

/// Gives up on a request the server never answers, and really ends it.
///
/// Only ceasing to wait would leave the request alive, free to arrive later:
/// an edit that turned up after a newer one had gone through would silently
/// put the old figures back. Ending it closes the connection, so what has not
/// been sent by then never is. A request that did arrive, with only its answer
/// lost, is safe to send again.
class TimeLimitClient extends http.BaseClient {
  TimeLimitClient(
    this._inner, {
    this.sendLimit = const Duration(minutes: 1),
    this.fetchLimit = const Duration(minutes: 2),
  });

  final http.Client _inner;

  /// Long, because on a slow line a late answer is still an answer. Longer
  /// for a fetch, which can bring a full page of records.
  final Duration sendLimit;
  final Duration fetchLimit;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    // Everything the app sends is a plain request; leave anything else alone.
    if (request is! http.Request) return _inner.send(request);

    final giveUp = Completer<void>();
    final timer = Timer(
      request.method == 'GET' ? fetchLimit : sendLimit,
      giveUp.complete,
    );
    final limited =
        http.AbortableRequest(
            request.method,
            request.url,
            abortTrigger: giveUp.future,
          )
          ..headers.addAll(request.headers)
          ..followRedirects = request.followRedirects
          ..maxRedirects = request.maxRedirects
          ..persistentConnection = request.persistentConnection
          ..bodyBytes = request.bodyBytes;
    final http.StreamedResponse response;
    try {
      response = await _inner.send(limited);
    } catch (_) {
      timer.cancel();
      rethrow;
    }
    return http.StreamedResponse(
      // The answer can stall half way as well, so the limit covers all of it.
      response.stream.transform(
        StreamTransformer.fromHandlers(
          handleDone: (sink) {
            timer.cancel();
            sink.close();
          },
        ),
      ),
      response.statusCode,
      contentLength: response.contentLength,
      request: request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  @override
  void close() => _inner.close();
}
