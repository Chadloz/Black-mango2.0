import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

/// Many providers block unknown apps, so identify like a common player.
const bmUserAgent = 'VLC/3.0.20 LibVLC/3.0.20';

/// A readable error message for the UI.
class BMError implements Exception {
  final String message;
  BMError(this.message);
  @override
  String toString() => message;
}

/// A load that was stopped on purpose: the Stop button, or a portal answering too slowly to be
/// worth the wait. Nothing went wrong, and the channels already saved are untouched.
class LoadStopped extends BMError {
  LoadStopped(super.message);
}

final _answered = RegExp(r'Server answered (\d{3})');

/// An error message in plain words: "Server answered 512" becomes what that number means.
String plainError(Object e) => '$e'.replaceAllMapped(_answered, (m) => explainHttp(int.parse(m[1]!)));

/// The same, cut to a few words for an account's card ("the provider refused it (error 512)").
String shortError(Object e) {
  final m = _answered.firstMatch('$e');
  if (m == null) {
    final s = '$e'.trim();
    return s.endsWith('.') ? s.substring(0, s.length - 1) : s;
  }
  final code = int.parse(m[1]!);
  return switch (code) {
    401 || 403 => 'the provider refused the login (error $code)',
    404 => "the provider's address wasn't found (error 404)",
    429 => 'the provider said too many requests (error 429)',
    500 || 502 || 503 || 504 => "the provider's server had trouble (error $code)",
    _ => 'the provider refused it (error $code)',
  };
}

/// What a provider's answer code means. Some (458, 509, 512...) aren't standard codes: the
/// provider's server picks them, and they mean it's refusing for its own reasons.
String explainHttp(int code) => switch (code) {
      401 || 403 => 'The provider refused the request (error $code). The login may be wrong, or the account blocked or expired.',
      404 => "The provider's address wasn't found (error 404). It may have moved: check the server address.",
      429 => 'The provider says too many requests (error 429). Wait a few minutes and try again.',
      500 || 502 || 503 || 504 => "The provider's server is having trouble (error $code). Try again later.",
      _ => "The provider refused it (error $code). That's on their side: the account may be blocked, expired or paused, "
          'or their server is having trouble. Try again later, or ask the provider.',
    };

Future<String> fetchText(Uri uri, {Duration timeout = const Duration(seconds: 60)}) async {
  final client = HttpClient()
    ..userAgent = bmUserAgent
    ..connectionTimeout = const Duration(seconds: 15);
  try {
    final req = await client.getUrl(uri);
    final res = await req.close().timeout(timeout);
    if (res.statusCode >= 400) throw BMError('Server answered ${res.statusCode}');
    return await res.transform(const Utf8Decoder(allowMalformed: true)).join().timeout(timeout);
  } on SocketException catch (e) {
    throw BMError('Could not reach the server (${e.osError?.message ?? e.message})');
  } on HandshakeException {
    throw BMError('Secure connection failed (SSL)');
  } finally {
    client.close(force: true);
  }
}

/// Downloads JSON and decodes it on a background worker so the UI never freezes.
Future<dynamic> fetchJson(Uri uri, {Duration timeout = const Duration(seconds: 90)}) async {
  final body = await fetchText(uri, timeout: timeout);
  return Isolate.run(() => jsonDecode(body));
}
