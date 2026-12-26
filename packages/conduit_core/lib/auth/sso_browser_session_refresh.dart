import 'package:meta/meta.dart';

import 'package:conduit_core/auth/sso_session_diagnostics.dart';

/// The cookies a successful Open WebUI 0.14.3 browser session refresh set.
///
/// Built from the refresh endpoint's `Set-Cookie` headers. [token] is the new
/// short-lived session credential; [refreshToken] is present only when the
/// server rotated it. No credential is ever logged or formatted into a
/// diagnostic.
final class SsoBrowserSessionRefresh {
  const SsoBrowserSessionRefresh({required this.cookies});

  /// The cookies the refresh response set, by name.
  final Map<String, String> cookies;

  /// The fresh `token` cookie value, or null when the response set none.
  String? get token => ssoSessionCookieValue(cookies);

  /// The rotated `refresh_token` cookie value, or null when it did not rotate.
  String? get refreshToken => ssoRefreshCookieValue(cookies);

  bool get isEmpty => cookies.isEmpty;
}

/// Parses `Set-Cookie` header values into a cookie map.
///
/// A `Set-Cookie` value looks like `token=<jwt>; Path=/; HttpOnly; Secure`.
/// Only the first name/value pair of each header is read; attributes and
/// unrelated cookies are ignored. Multiple cookies comma-joined into one
/// header value are split on a comma that is followed by another `name=value`
/// segment, as RFC 6265 permits when no `Expires` attribute contains one.
@visibleForTesting
Map<String, String> ssoCookiesFromSetCookieHeaders(
  Iterable<String> setCookieHeaders,
) {
  final cookies = <String, String>{};
  for (final header in setCookieHeaders) {
    for (final segment in _splitJoinedSetCookieHeader(header)) {
      final firstPart = segment.split(';').first.trim();
      final separator = firstPart.indexOf('=');
      if (separator <= 0) continue;
      final name = firstPart.substring(0, separator).trim();
      final value = firstPart.substring(separator + 1).trim();
      if (name.isEmpty || value.isEmpty) continue;
      cookies[name] = value;
    }
  }
  return cookies;
}

/// Splits a possibly comma-joined `Set-Cookie` header into single cookies.
///
/// A comma inside an `Expires=Wed, 21 Oct 2015 ...` attribute is not followed
/// by a `name=` token, so requiring a `=` before the next `;` keeps it intact.
Iterable<String> _splitJoinedSetCookieHeader(String header) {
  if (!header.contains(',')) return <String>[header];
  final segments = <String>[];
  final buffer = StringBuffer();
  for (var index = 0; index < header.length; index++) {
    final char = header[index];
    if (char == ',') {
      final rest = header.substring(index + 1);
      final nextSemicolon = rest.indexOf(';');
      final nextEquals = rest.indexOf('=');
      final looksLikeCookie =
          nextEquals > 0 && (nextSemicolon < 0 || nextEquals < nextSemicolon);
      if (looksLikeCookie) {
        segments.add(buffer.toString());
        buffer.clear();
        continue;
      }
    }
    buffer.write(char);
  }
  segments.add(buffer.toString());
  return segments;
}
