import 'package:meta/meta.dart';

/// The httpOnly cookie Open WebUI 0.14.2+ uses for session authentication.
///
/// Its value is a JWT that the native cookie store can read even though the
/// WebView's `document.cookie` cannot.
@visibleForTesting
const String ssoSessionCookieName = 'token';

/// The 0.14.1 session cookie, kept as a fallback for older servers.
@visibleForTesting
const String legacySsoSessionCookieName = 'owui-session';

/// Extracts the Open WebUI session cookie value from a cookie map.
///
/// The primary `token` cookie (0.14.2+) wins over the legacy `owui-session`
/// cookie (0.14.1). Cookie names are matched case-insensitively and the value
/// is trimmed; returns null when neither cookie is present or both are empty.
/// Kept pure so cookie recognition can be unit tested without a WebView or
/// native channel.
@visibleForTesting
String? ssoSessionCookieValue(Map<String, String> cookies) {
  const names = [ssoSessionCookieName, legacySsoSessionCookieName];
  for (final name in names) {
    for (final entry in cookies.entries) {
      if (entry.key.toLowerCase() == name) {
        final value = entry.value.trim();
        if (value.isNotEmpty) return value;
      }
    }
  }
  return null;
}

/// Non-secret diagnostics for a captured SSO cookie set.
///
/// Only names, presence, count and a short non-identifying prefix of the
/// session value are reported; the token itself is a credential and must
/// never reach the logs or the on-screen diagnostic block. Kept pure so real
/// device captures can be reasoned about in unit tests without a WebView.
@visibleForTesting
Map<String, Object?> ssoCookieDiagnostics(Map<String, String> cookies) {
  final token = ssoSessionCookieValue(cookies);
  final names = cookies.keys.toList()..sort();
  return <String, Object?>{
    'cookieCount': cookies.length,
    'cookieNames': names,
    'hasSessionCookie': token != null,
    'sessionValueLength': token?.length ?? 0,
    // A JWT header starts with "eyJ"; three chars identify the shape without
    // exposing enough of the credential to be useful to a log reader.
    'sessionValuePrefix':
        token == null || token.length < 3 ? '' : token.substring(0, 3),
  };
}

/// Builds the full redacted diagnostic snapshot shown on the SSO error page.
///
/// Combines the cookie capture diagnostics with the validation hop's transport
/// facts (`cookieHeaderPresent`, `sessionTokenLength`) and outcome metadata
/// (`captureStage`, `statusCode`, `errorType`). [sessionToken] is used only to
/// derive its length; no credential value is ever included in the result.
@visibleForTesting
Map<String, Object?> ssoSessionValidationDiagnostics({
  required Map<String, String> cookies,
  required String sessionToken,
  bool cookieHeaderPresent = false,
  String captureStage = 'validation-start',
  int? statusCode,
  String? errorType,
}) {
  return <String, Object?>{
    ...ssoCookieDiagnostics(cookies),
    'cookieHeaderPresent': cookieHeaderPresent,
    'sessionTokenLength': sessionToken.length,
    'captureStage': captureStage,
    'statusCode': statusCode,
    'errorType': errorType,
  };
}

/// Formats [diagnostics] as stable, copyable `key: value` lines.
///
/// Lists are flattened with `, ` and null values render as `null`. The input
/// is expected to come from [ssoSessionValidationDiagnostics] and therefore to
/// contain only redacted metadata.
@visibleForTesting
String formatSsoSessionDiagnostics(Map<String, Object?> diagnostics) {
  final keys = diagnostics.keys.toList()..sort();
  return keys.map((key) {
    final value = diagnostics[key];
    final rendered = value is List
        ? value.map((item) => item.toString()).join(', ')
        : value?.toString() ?? 'null';
    return '$key: $rendered';
  }).join('\n');
}
