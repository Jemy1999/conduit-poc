import 'package:meta/meta.dart';

/// The httpOnly cookie Open WebUI 0.14.2+ uses for session authentication.
///
/// Its value is a JWT that the native cookie store can read even though the
/// WebView's `document.cookie` cannot. Browser probing on 0.14.2/0.14.3
/// confirmed this is the only cookie `/api/v1/auths/` accepts; `token` is
/// issued ~200ms after `/auth?oauth=1` when the OIDC exchange commits.
@visibleForTesting
const String ssoSessionCookieName = 'token';

/// The path-scoped cookie Open WebUI 0.14.3 reads to renew a browser session.
///
/// It is only sent to [ssoSessionRefreshPath] so a root-path read cannot see
/// it, and it is never a bearer credential itself: the refresh endpoint
/// trades it for a fresh short-lived `token` cookie.
@visibleForTesting
const String ssoRefreshCookieName = 'refresh_token';

/// The Open WebUI 0.14.3 endpoint that renews a browser session from its
/// path-scoped refresh cookie.
@visibleForTesting
const String ssoSessionRefreshPath = '/api/v1/auths/sessions/refresh/browser';

/// Legacy 0.14.1 cookie name, kept only to filter stale entries out of
/// captured cookies.
///
/// Real-device diagnostics plus browser probing proved 0.14.2/0.14.3 reject
/// `owui-session` as both Cookie and Bearer (401), while a fresh login replaces
/// it with `token`. Accepting it as a fallback made the cookie poll stop on a
/// leftover 835-char JWT before `token` was ever written, so it must never be
/// treated as a session credential.
@visibleForTesting
const String legacySsoSessionCookieName = 'owui-session';

/// Returns the original key of the accepted `token` cookie, or null.
///
/// Matching is case-insensitive and the value must be non-empty. Kept pure so
/// cookie recognition and diagnostics can be unit tested without a WebView.
@visibleForTesting
String? ssoAcceptedCookieName(Map<String, String> cookies) {
  for (final entry in cookies.entries) {
    if (entry.key.toLowerCase() == ssoSessionCookieName &&
        entry.value.trim().isNotEmpty) {
      return entry.key;
    }
  }
  return null;
}

/// Extracts the Open WebUI session cookie value from a cookie map.
///
/// Only `token` (0.14.2+) is a valid session credential. The legacy
/// `owui-session` cookie is deliberately ignored: real-device diagnostics
/// showed a leftover `owui-session` caused the bounded poll to stop on round
/// one and always failed validation with 401 on 0.14.3. Returns null when no
/// non-empty `token` cookie is present.
@visibleForTesting
String? ssoSessionCookieValue(Map<String, String> cookies) {
  final name = ssoAcceptedCookieName(cookies);
  return name == null ? null : cookies[name]!.trim();
}

/// Returns the value of the path-scoped refresh cookie in [cookies], or null.
///
/// Matching is case-insensitive and the value must be non-empty. Kept pure so
/// cookie reading and renewal can be unit tested without a WebView.
@visibleForTesting
String? ssoRefreshCookieValue(Map<String, String> cookies) {
  for (final entry in cookies.entries) {
    if (entry.key.toLowerCase() == ssoRefreshCookieName &&
        entry.value.trim().isNotEmpty) {
      return entry.value.trim();
    }
  }
  return null;
}

/// Merges the refresh-path cookie read into the root-path cookie map.
///
/// Root-path reads cannot see cookies the refresh endpoint is scoped to. Only
/// names the refresh read supplies are added, so a fresh root `token` is never
/// replaced by a stale one.
@visibleForTesting
Map<String, String> ssoCookiesWithRefreshPath(
  Map<String, String> rootCookies,
  Map<String, String> refreshPathCookies,
) {
  final merged = Map<String, String>.from(rootCookies);
  final refresh = ssoRefreshCookieValue(refreshPathCookies);
  if (refresh != null) {
    merged.removeWhere(
      (key, _) => key.toLowerCase() == ssoRefreshCookieName,
    );
    merged[ssoRefreshCookieName] = refresh;
  }
  return merged;
}

/// Drops legacy `owui-session` entries from captured cookies.
///
/// Prevents a stale 0.14.1 cookie from riding along in the merged `Cookie`
/// header next to the fresh `token` cookie.
@visibleForTesting
Map<String, String> ssoSessionCookiesWithoutLegacy(
  Map<String, String> cookies,
) =>
    Map<String, String>.from(cookies)
      ..removeWhere(
          (key, _) => key.toLowerCase() == legacySsoSessionCookieName);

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
    'acceptedCookieName': ssoAcceptedCookieName(cookies),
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
