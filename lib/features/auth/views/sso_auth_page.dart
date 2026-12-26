import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:go_router/go_router.dart';

import '../../../core/auth/native_cookie_manager.dart';
import '../../../core/auth/sso_credentials_store.dart'
    show SsoCredentials, SsoCredentialsStore, ssoCredentialsKeyFor;
import '../../../platform/webview_cookie_helper.dart';

import 'package:conduit_core/auth/sso_session_diagnostics.dart';
import 'package:conduit_core/auth/webview_origin.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';

import 'package:conduit_core/providers/app_providers.dart';

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/server_version_compat.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';

import 'package:conduit/l10n/app_localizations.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

import '../../../shared/widgets/connection_components.dart';

// Keep the pure cookie/diagnostics helpers available to callers importing this
// page (including its unit tests) without duplicating their implementation.
export 'package:conduit_core/auth/sso_session_diagnostics.dart';

/// Whether an SSO page is allowed to expose cookies or localStorage tokens.
@visibleForTesting
bool isTrustedSsoTokenCaptureUrl({
  required String pageUrl,
  required String serverUrl,
}) => webViewUrlHasTrustedServerOrigin(pageUrl, serverUrl);

@visibleForTesting
bool isExpectedSsoRefreshLoadStart({
  required String startedUrl,
  required String expectedUrl,
}) {
  final started = Uri.tryParse(startedUrl);
  final expected = Uri.tryParse(expectedUrl);
  return started != null &&
      expected != null &&
      started.path == expected.path &&
      webViewUrlHasExactServerOrigin(startedUrl, expectedUrl);
}

/// Runs the retry path appropriate for the current WebView lifecycle.
///
/// Cleanup failures happen before a controller is created, so retry must run
/// full initialization again. Existing WebViews retain the cheaper reload
/// path and clear their current sign-in cookies first.
@visibleForTesting
Future<void> refreshSsoAuthWebView<Controller>({
  required Controller? controller,
  required Future<void> Function() initialize,
  required Future<void> Function(
    Controller controller,
    void Function() releaseSessionReset,
  )
  reload,
  required void Function(bool inProgress) setSessionResetInProgress,
}) async {
  // This callback is intentionally synchronous before the first await. Token
  // capture callbacks from the outgoing document must be fenced before cookie
  // clearing begins, and remain fenced until replacement loading has started.
  setSessionResetInProgress(true);
  var resetReleased = false;
  void releaseSessionReset() {
    if (resetReleased) return;
    resetReleased = true;
    setSessionResetInProgress(false);
  }

  try {
    if (controller == null) {
      await initialize();
      releaseSessionReset();
      return;
    }
    await reload(controller, releaseSessionReset);
  } catch (_) {
    releaseSessionReset();
    rethrow;
  }
}

/// Prepares the SSO WebView without destroying a still-valid identity
/// provider session.
///
/// Only an explicit sign-out or account switch clears WebView data; that is
/// the incomplete-logout fence [WebViewCookieHelper.ensurePendingLogoutDataCleared]
/// drains before the page is created. Keeping the identity provider's cookies
/// lets a returning user pass the OIDC redirect without typing a password
/// again, and keeps Open WebUI 0.14.3's path-scoped `refresh_token` cookie
/// alive for silent session renewal.
@visibleForTesting
Future<bool> prepareSsoWebViewSession({
  Future<bool> Function()? ensurePendingLogoutDataCleared,
}) async {
  return await (ensurePendingLogoutDataCleared ??
      WebViewCookieHelper.ensurePendingLogoutDataCleared)();
}

/// Reads Open WebUI 0.14.3's path-scoped session renewal cookie.
///
/// `refresh_token` is scoped to [ssoSessionRefreshPath], so a root-path cookie
/// read cannot see it. Both the refresh path and `/api/v1/auths/` are tried
/// because a platform cookie store may scope differently. Failures are logged
/// and yield an empty map: a missing refresh cookie never blocks sign-in.
@visibleForTesting
Future<Map<String, String>> readSsoRefreshPathCookies({
  required String serverUrl,
  Future<Map<String, String>> Function(String url)? readCookies,
}) async {
  final reader = readCookies ?? NativeCookieManager.getCookiesForUrl;
  final base = serverUrl.endsWith('/')
      ? serverUrl.substring(0, serverUrl.length - 1)
      : serverUrl;
  final candidates = <String>[
    '$base$ssoSessionRefreshPath',
    '$base/api/v1/auths/',
  ];
  for (final url in candidates) {
    try {
      final cookies = await reader(url);
      if (ssoRefreshCookieValue(cookies) != null) return cookies;
    } catch (error) {
      DebugLogger.log(
        'sso-refresh-cookie-read-failed',
        scope: 'auth/sso',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }
  return const <String, String>{};
}

/// Claims a new refresh generation unless token handling already owns the flow.
@visibleForTesting
int? nextSsoAuthRefreshGeneration({
  required bool tokenCaptureStarted,
  required bool sessionResetInProgress,
  required int currentGeneration,
}) => tokenCaptureStarted || sessionResetInProgress
    ? null
    : currentGeneration + 1;

/// Bounded poll budget for the httpOnly session cookie read.
///
/// `WKHTTPCookieStore.getAllCookies` can race the Set-Cookie committed by the
/// OIDC redirect: an `onLoadStop` / trusted-origin navigation may be observed
/// before the cookie store has the new token. A single read can therefore
/// come back empty or stale. Keep re-reading within this budget while the
/// capture still owns the trusted origin.
@visibleForTesting
const Duration ssoSessionCookiePollTimeout = Duration(seconds: 4);
@visibleForTesting
const Duration ssoSessionCookiePollInterval = Duration(milliseconds: 250);

/// Number of poll attempts a [timeout] budget allows at [interval].
///
/// At least one read is always attempted. Kept pure so the retry budget is
/// unit-testable without a WebView or real delays.
@visibleForTesting
int ssoSessionCookiePollAttempts({
  Duration timeout = ssoSessionCookiePollTimeout,
  Duration interval = ssoSessionCookiePollInterval,
}) {
  if (interval <= Duration.zero) return 1;
  final attempts = timeout.inMilliseconds ~/ interval.inMilliseconds;
  return attempts < 1 ? 1 : attempts;
}

/// Delays (in milliseconds) after `onLoadStop` for the bounded IdP form probe.
///
/// The IdP is a Vue SPA: its inputs appear asynchronously after page load.
/// Four attempts cover a slow render without clicking submit twice.
@visibleForTesting
const List<int> ssoAutoFillRetryDelaysMs = <int>[400, 800, 1500, 2500];

/// Whether a WebView page can be the saved-credentials IdP login form.
///
/// The known i-school.net hosts are tried directly; any other external
/// HTTPS/HTTP page is probed by the injected JS, which only acts when the
/// expected account and password inputs exist.
@visibleForTesting
bool ssoAutoFillPageMatches({
  required String url,
  required String serverUrl,
}) {
  final lower = url.toLowerCase();
  if (lower.contains('static.i-school.net') ||
      lower.contains('sso.i-school.net')) {
    return true;
  }
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !uri.hasScheme ||
      (uri.scheme.toLowerCase() != 'https' &&
          uri.scheme.toLowerCase() != 'http')) {
    return false;
  }
  return !webViewUrlHasTrustedServerOrigin(url, serverUrl);
}

/// The page identity used to keep one auto-submit per IdP login document.
///
/// Mirrors `location.origin + location.pathname` in the injected script so
/// hash-only SPA route changes cannot cause a second click.
@visibleForTesting
String ssoAutoFillPageKey(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return url;
  return '${uri.origin}${uri.path}';
}

/// JavaScript that clicks the configured SSO provider button on `/auth`.
///
/// The button is a `button` whose text contains the provider name
/// ("Continue with 爱上学"). A `window` flag keyed by origin + pathname keeps
/// one click per loaded page. Returns a short status token, never a credential.
@visibleForTesting
String ssoContinueWithProviderScript() => '''
(function() {
  var submittedKey = '__conduitSsoProviderClickSubmitted';
  var pageKey = location.origin + location.pathname;
  if (window[submittedKey] === pageKey) return 'already';
  var buttons = document.querySelectorAll('button');
  for (var i = 0; i < buttons.length; i++) {
    var text = (buttons[i].innerText || buttons[i].textContent || '')
        .replace(/\\s+/g, '')
        .toLowerCase();
    if (text.indexOf('爱上学') >= 0) {
      window[submittedKey] = pageKey;
      buttons[i].click();
      return 'submitted';
    }
  }
  return 'missing-button';
})()
''';

/// JavaScript that fills and submits the Vue IdP login form once.
///
/// Credentials are serialized with [jsonEncode] so quotes, backslashes and
/// newlines cannot break the script or inject code. Vue's `v-model` is driven
/// through the native value setter plus `input`/`change` events. A window
/// flag keyed by origin + pathname prevents a second submit on the same page.
/// Returns a short non-sensitive status token, never a credential.
@visibleForTesting
String ssoAutoFillScriptForCredentials({
  required String email,
  required String password,
}) {
  final emailLiteral = jsonEncode(email);
  final passwordLiteral = jsonEncode(password);
  return '''
(function() {
  var submittedKey = '__conduitSsoAutofillSubmitted';
  var pageKey = location.origin + location.pathname;
  if (window[submittedKey] === pageKey) return 'already';
  var accountValue = $emailLiteral;
  var passwordValue = $passwordLiteral;
  if (!accountValue || !passwordValue) return 'empty';
  function visible(el) {
    if (!el) return false;
    var style = window.getComputedStyle(el);
    return style.visibility !== 'hidden' &&
        style.display !== 'none' &&
        el.getClientRects().length > 0;
  }
  function setValue(el, value) {
    var proto = el instanceof HTMLTextAreaElement
        ? HTMLTextAreaElement.prototype
        : HTMLInputElement.prototype;
    var setter = Object.getOwnPropertyDescriptor(proto, 'value');
    if (!setter || !setter.set) return false;
    setter.set.call(el, value);
    el.dispatchEvent(new Event('input', {bubbles: true}));
    el.dispatchEvent(new Event('change', {bubbles: true}));
    return true;
  }
  var account = document.querySelector('input.r22[type="text"][placeholder="请输入账号"]');
  if (!visible(account)) {
    var textInputs = document.querySelectorAll('input[type="text"]');
    for (var i = 0; i < textInputs.length; i++) {
      if (visible(textInputs[i]) &&
          (textInputs[i].placeholder || '').indexOf('账号') >= 0) {
        account = textInputs[i];
        break;
      }
    }
  }
  var pass = document.querySelector('input.r22[type="password"][placeholder="请输入密码"]');
  if (!visible(pass)) {
    var passInputs = document.querySelectorAll('input[type="password"]');
    for (var i = 0; i < passInputs.length; i++) {
      if (visible(passInputs[i])) {
        pass = passInputs[i];
        break;
      }
    }
  }
  if (!visible(account) || !visible(pass)) return 'missing-form';
  var checkbox = document.querySelector('label.r7 input[type="checkbox"]');
  if (checkbox && !checkbox.checked) checkbox.click();
  setValue(account, accountValue);
  setValue(pass, passwordValue);
  var buttons = document.querySelectorAll('div.r5');
  var loginButton = null;
  for (var i = 0; i < buttons.length; i++) {
    var text = (buttons[i].innerText || buttons[i].textContent || '')
        .replace(/\\s+/g, '');
    if (text.indexOf('登录') >= 0) {
      loginButton = buttons[i];
      break;
    }
  }
  if (!loginButton) return 'missing-button';
  window[submittedKey] = pageKey;
  loginButton.click();
  return 'submitted';
})()
''';
}

/// Outcome of [pollSsoSessionCookie].
///
/// [cookies] is the last cookie map read (empty when the fence failed before
/// any read), kept even on failure so diagnostics can report what the native
/// store actually returned. [found] is true only when a session cookie was
/// present; [superseded] is true when a new page load or reset aborted the
/// poll, distinguishing that from a genuine empty store.
@visibleForTesting
typedef SsoCookiePollResult = ({
  Map<String, String> cookies,
  bool found,
  bool superseded,
});

/// Whether a failed SSO session validation should trigger one bounded cookie
/// refresh and re-validation round.
///
/// Only an HTTP 401 from `/api/v1/auths/` is eligible: it means the captured
/// `token` was stale or the OIDC session had not switched yet. Other failures
/// (network, 500, local validation errors) or an already-used retry fail
/// immediately.
@visibleForTesting
bool shouldRetrySsoSessionValidation(
  Object? error, {
  required bool retryUsed,
}) =>
    !retryUsed &&
    error is DioException &&
    error.response?.statusCode == 401;

/// Polls [readCookies] until an acceptable `token` cookie appears or the
/// budget is spent.
///
/// [ownsCapture] is re-checked before every read and after every delay, so a
/// new page load (`_captureAttemptId`) or a session reset aborts the poll at
/// the next boundary instead of capturing into a stale flow. [delay] and
/// [now] are injected so the timing policy is unit-testable without waiting.
/// [isExpectedToken] optionally narrows acceptance (e.g. a different `token`
/// value after a 401); only `token` is ever considered, never `owui-session`.
@visibleForTesting
Future<SsoCookiePollResult> pollSsoSessionCookie({
  required Future<Map<String, String>> Function() readCookies,
  required Future<bool> Function() ownsCapture,
  required Future<void> Function(Duration) delay,
  required DateTime Function() now,
  required int maxAttempts,
  bool Function(String value)? isExpectedToken,
  Duration interval = ssoSessionCookiePollInterval,
  Duration timeout = ssoSessionCookiePollTimeout,
}) async {
  final started = now();
  Map<String, String> lastSeen = const {};
  for (var attempt = 0; attempt < maxAttempts; attempt++) {
    if (now().difference(started) >= timeout) {
      return (cookies: lastSeen, found: false, superseded: false);
    }
    if (!await ownsCapture()) {
      return (cookies: lastSeen, found: false, superseded: true);
    }

    lastSeen = await readCookies();
    if (!await ownsCapture()) {
      return (cookies: lastSeen, found: false, superseded: true);
    }
    final sessionValue = ssoSessionCookieValue(lastSeen);
    if (sessionValue != null &&
        (isExpectedToken == null || isExpectedToken(sessionValue))) {
      return (cookies: lastSeen, found: true, superseded: false);
    }

    if (attempt == maxAttempts - 1) break;
    final remaining = timeout - now().difference(started);
    if (remaining <= Duration.zero) break;
    final wait = interval < remaining ? interval : remaining;
    await delay(wait);
  }
  return (cookies: lastSeen, found: false, superseded: false);
}

/// Whether the server version calls for session-cookie SSO capture.
///
/// Servers at or above [ServerVersionCompat.authSessionsVersion] use the
/// httpOnly `token` cookie and no longer expose a JWT to the WebView, so token
/// capture must be followed by a native cookie read. Unknown versions fail open.
@visibleForTesting
bool shouldCaptureSsoSessionCookie(String? serverVersion) =>
    ServerVersionCompat.usesSessionAuth(serverVersion);

/// Whether the plaintext-JWT capture strategies may run for [serverVersion].
///
/// Those strategies feed `_handleToken` -> `loginWithApiKey`, which
/// authenticates with an `Authorization: Bearer` header and no session cookie.
/// Browser probing on 0.14.2 showed `/api/v1/auths/` answers 401 only when no
/// valid cookie is present; a Bearer header alongside a valid cookie is still
/// 200. On a session-auth server the WebView cannot read the httpOnly `token`
/// cookie, so the plaintext JWT found in `document.cookie`/`localStorage` can
/// only be a stale 0.13-era value that would be sent without any cookie and
/// get a 401. Gating it off keeps such a value from winning the race.
///
/// Uses [ServerVersionCompat.knownAtLeast] so only a server *known* to predate
/// session auth keeps the plaintext path. Unknown versions fail closed here
/// (the complement of [shouldCaptureSsoSessionCookie], which fails open):
/// a plaintext JWT captured on a session-auth server yields no usable cookie,
/// while a native cookie read is harmless.
@visibleForTesting
bool shouldCapturePlaintextSsoToken(String? serverVersion) =>
    ServerVersionCompat.knownAtLeast(
      serverVersion,
      ServerVersionCompat.authSessionsVersion,
    ) == false;

/// Reads the cached backend version for [config] only when its server id
/// matches, so a version from another server cannot misroute this SSO flow.
@visibleForTesting
String? ssoServerVersion(
  ServerConfig config,
  BackendConfig? backendConfig,
) => backendConfig != null && backendConfig.serverId == config.id
    ? backendConfig.version
    : null;

/// SSO Authentication page that uses a WebView to handle OAuth/OIDC flows.
///
/// This page loads the Open-WebUI `/auth` page in a WebView, allowing users
/// to authenticate via configured OAuth providers (Google, Microsoft, GitHub,
/// OIDC, etc.). After successful authentication, the JWT token is captured
/// from cookies or localStorage and used to authenticate in Conduit.
class SsoAuthPage extends ConsumerStatefulWidget {
  final ServerConfig? serverConfig;

  /// Covers the on-screen WebView with an opaque in-app overlay while
  /// auto-login proceeds, falling back to a visible page on error or timeout.
  final bool hidden;

  const SsoAuthPage({super.key, this.serverConfig, this.hidden = false});

  @override
  ConsumerState<SsoAuthPage> createState() => _SsoAuthPageState();
}

class _SsoAuthPageState extends ConsumerState<SsoAuthPage> {
  InAppWebViewController? _controller;
  bool _isLoading = true;
  bool _tokenCaptured = false;
  String? _error;
  // Redacted, copyable diagnostics shown on the error page so real-device
  // SSO failures can be diagnosed without log export. Never stores a token.
  Map<String, Object?>? _ssoDiagnostics;
  String? _serverUrl;
  ServerConfig? _ssoServerConfig;
  int _captureAttemptId = 0; // Used to cancel stale retry sequences
  bool _sessionResetInProgress = false;
  String? _expectedReplacementLoadUrl;
  VoidCallback? _releasePendingSessionReset;
  bool _shouldRenderWebView = false;
  SsoCredentials? _ssoCredentials;
  int _autoFillGeneration = 0;
  String? _autoFillSubmittedPage;
  bool _providerClickSubmitted = false;
  Timer? _hiddenTimeout;
  bool _hiddenTimedOut = false;
  bool _hiddenCompleted = false;

  /// Route name set by the hidden-login host so completion only pops its own
  /// transparent dialog, never a route from a concurrent auth redirect.
  static const String hiddenSsoRouteName = 'conduitHiddenSso';

  @override
  void initState() {
    super.initState();
    if (widget.hidden) {
      _hiddenTimeout = Timer(const Duration(seconds: 60), () {
        if (mounted &&
            _error == null &&
            !_tokenCaptured &&
            !_hiddenCompleted) {
          setState(() => _hiddenTimedOut = true);
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(content: Text('自动登录超时，可手动完成或返回重试')),
          );
        }
      });
    }
    // Defer initialization to after first frame to ensure context is ready
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _initializeWebView();
    });
  }

  @override
  void dispose() {
    // Increment attempt ID to cancel any in-flight token capture operations
    _captureAttemptId++;
    _autoFillGeneration++;
    _hiddenTimeout?.cancel();
    _cancelPendingSessionReset();
    // Clear controller reference (WebViewController doesn't have a dispose method,
    // but setting to null ensures callbacks check mounted state)
    _controller = null;
    super.dispose();
  }

  Future<void> _initializeWebView() async {
    // Check platform support first - auth WebViews are mobile-only here.
    if (!isWebViewSupported) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context)!;
      setState(() {
        _error = l10n.ssoPlatformNotSupported;
        _isLoading = false;
      });
      return;
    }

    // Get server URL from config or active server
    final config = widget.serverConfig;
    if (config != null) {
      _ssoServerConfig = config;
      _serverUrl = config.url;
    } else {
      final activeServer = await ref.read(activeServerProvider.future);
      if (!mounted) return;
      _ssoServerConfig = activeServer;
      _serverUrl = activeServer?.url;
    }

    if (_serverUrl == null) {
      if (!mounted) return;
      setState(() {
        _error = AppLocalizations.of(context)!.serverAddressUnavailable;
        _isLoading = false;
      });
      return;
    }

    // Saved IdP credentials are optional: without them the WebView behaves as
    // before and the user signs in manually.
    final store = SsoCredentialsStore(ref.read(secureStorageProvider));
    _ssoCredentials = await store.load(
      ssoCredentialsKeyFor(_ssoServerConfig?.id ?? '', _serverUrl),
    );
    if (!mounted) return;

    DebugLogger.auth(
      'Initializing SSO WebView for ${webViewOriginForLog(_serverUrl)}',
      scope: 'auth/sso',
    );

    // Only an explicit sign-out or account switch clears WebView data, and the
    // incomplete-logout fence drains that here. Keeping the identity
    // provider's cookies and the path-scoped refresh cookie lets a returning
    // user pass the OIDC redirect (and silently renew the Open WebUI session)
    // instead of signing in again.
    final webViewDataReady = await prepareSsoWebViewSession();
    if (!mounted) return;
    if (!webViewDataReady) {
      _updateSsoDiagnostics(
        ssoSessionValidationDiagnostics(
          cookies: const {},
          sessionToken: '',
          captureStage: 'webview-session-reset-failed',
        ),
      );
      setState(() {
        _error = AppLocalizations.of(context)!.ssoAuthFailed;
        _isLoading = false;
        _shouldRenderWebView = false;
      });
      return;
    }

    _resetSsoAutoFillLock();
    setState(() {
      _controller = null;
      _shouldRenderWebView = true;
      _isLoading = true;
      _error = null;
      _tokenCaptured = false;
    });
  }

  Future<void> _loadInitialAuthPage(InAppWebViewController controller) async {
    final serverUrl = _serverUrl;
    if (serverUrl == null) {
      return;
    }

    try {
      await controller.loadUrl(
        urlRequest: URLRequest(url: WebUri('$serverUrl/auth')),
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'sso-webview-initial-load-failed',
        scope: 'auth/sso',
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted) return;
      setState(() {
        _error = AppLocalizations.of(context)!.ssoAuthFailed;
        _isLoading = false;
      });
    }
  }

  String _buildUserAgent() {
    // Use a standard mobile browser user agent to ensure OAuth providers work correctly
    // Note: auth WebViews are only enabled on iOS and Android here.
    if (!kIsWeb && Platform.isIOS) {
      return 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
          'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1';
    } else {
      // Android (or fallback) - use mobile Chrome
      return 'Mozilla/5.0 (Linux; Android 14) '
          'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';
    }
  }

  /// Clears the Dart single-submit lock for a new document load.
  ///
  /// The injected script keeps its own per-document guard against double
  /// clicks; resetting here lets a reload or a login retry inject again while
  /// still preventing duplicate submits within one loaded page.
  void _resetSsoAutoFillLock() {
    _autoFillGeneration++;
    _autoFillSubmittedPage = null;
    _providerClickSubmitted = false;
  }

  /// Schedules bounded IdP form probes after `onLoadStop`.
  ///
  /// Each attempt is independent and keyed by a navigation generation, so a
  /// later page or a disposed widget cancels stale injections.
  void _scheduleSsoAutoFill(String url) {
    final credentials = _ssoCredentials;
    final serverUrl = _serverUrl;
    if (credentials == null || credentials.isEmpty || serverUrl == null) {
      return;
    }
    if (!ssoAutoFillPageMatches(url: url, serverUrl: serverUrl)) return;
    // Supersede any probes scheduled for the previous page.
    final generation = ++_autoFillGeneration;
    for (var index = 0; index < ssoAutoFillRetryDelaysMs.length; index++) {
      unawaited(
        _runSsoAutoFillAttempt(
          url: url,
          credentials: credentials,
          generation: generation,
          attempt: index + 1,
          delay: Duration(milliseconds: ssoAutoFillRetryDelaysMs[index]),
        ),
      );
    }
  }

  /// Clicks the SSO provider button on the trusted server's `/auth` page so
  /// hidden auto-login reaches the IdP without the user seeing or tapping it.
  void _scheduleSsoProviderClick(String url) {
    final serverUrl = _serverUrl;
    if (!widget.hidden || serverUrl == null || _providerClickSubmitted) return;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !uri.path.endsWith('/auth') ||
        !webViewUrlHasTrustedServerOrigin(url, serverUrl)) {
      return;
    }
    final generation = ++_autoFillGeneration;
    for (var index = 0; index < ssoAutoFillRetryDelaysMs.length; index++) {
      unawaited(
        _runSsoProviderClickAttempt(
          url: url,
          generation: generation,
          attempt: index + 1,
          delay: Duration(milliseconds: ssoAutoFillRetryDelaysMs[index]),
        ),
      );
    }
  }

  Future<void> _runSsoProviderClickAttempt({
    required String url,
    required int generation,
    required int attempt,
    required Duration delay,
  }) async {
    await Future<void>.delayed(delay);
    if (!mounted || generation != _autoFillGeneration) return;
    if (_tokenCaptured || _sessionResetInProgress || _error != null) return;
    final controller = _controller;
    if (_providerClickSubmitted || controller == null) return;
    try {
      final result = await controller.evaluateJavascript(
        source: ssoContinueWithProviderScript(),
      );
      final status = result?.toString() ?? 'unknown';
      DebugLogger.log(
        'sso-provider-click-result',
        scope: 'auth/sso',
        data: {'status': status, 'attempt': attempt},
      );
      if (status == 'submitted') _providerClickSubmitted = true;
    } catch (error) {
      DebugLogger.warning(
        'sso-provider-click-failed: $error',
        scope: 'auth/sso',
        data: {'attempt': attempt},
      );
    }
  }

  Future<void> _runSsoAutoFillAttempt({
    required String url,
    required SsoCredentials credentials,
    required int generation,
    required int attempt,
    required Duration delay,
  }) async {
    await Future<void>.delayed(delay);
    if (!mounted || generation != _autoFillGeneration) return;
    if (_tokenCaptured || _sessionResetInProgress || _error != null) return;
    final controller = _controller;
    if (controller == null) return;
    final pageKey = ssoAutoFillPageKey(url);
    if (_autoFillSubmittedPage == pageKey) return;
    try {
      final result = await controller.evaluateJavascript(
        source: ssoAutoFillScriptForCredentials(
          email: credentials.email,
          password: credentials.password,
        ),
      );
      final status = result?.toString() ?? 'unknown';
      DebugLogger.log(
        'sso-auto-fill-result',
        scope: 'auth/sso',
        data: {'status': status, 'attempt': attempt},
      );
      if (status == 'submitted') _autoFillSubmittedPage = pageKey;
    } catch (error) {
      DebugLogger.warning(
        'sso-auto-fill-failed: $error',
        scope: 'auth/sso',
        data: {'attempt': attempt},
      );
    }
  }

  void _onPageStarted(String url) {
    DebugLogger.auth(
      'SSO page started: ${webViewOriginForLog(url)}',
      scope: 'auth/sso',
    );
    final expectedUrl = _expectedReplacementLoadUrl;
    if (expectedUrl != null &&
        isExpectedSsoRefreshLoadStart(
          startedUrl: url,
          expectedUrl: expectedUrl,
        )) {
      _cancelPendingSessionReset();
    }
    // Increment attempt ID to cancel any in-progress retry sequences
    _captureAttemptId++;
    // A new document load gets a fresh auto-submit budget: the JS window flag
    // resets on reload, so the Dart-side lock must not survive it.
    _resetSsoAutoFillLock();
    setState(() {
      _isLoading = true;
      _error = null;
    });
  }

  /// Called when URL changes (may catch changes that onPageFinished misses)
  Future<void> _onUrlChange(WebUri? url) async {
    final urlText = url?.toString();
    if (urlText == null || urlText.isEmpty) return;
    DebugLogger.auth(
      'SSO URL changed: ${webViewOriginForLog(urlText)}',
      scope: 'auth/sso',
    );

    // Try to capture token on URL change as well
    if (_tokenCaptured || _sessionResetInProgress) return;

    final serverUrl = _serverUrl;
    if (serverUrl == null) return;
    if (!isTrustedSsoTokenCaptureUrl(pageUrl: urlText, serverUrl: serverUrl)) {
      return;
    }

    final uri = Uri.parse(urlText);

    // Attempt single token capture (no retry) - onPageFinished will handle retries
    // This provides fast capture when URL changes, while onPageFinished
    // provides the retry mechanism as a fallback
    await _attemptTokenCapture(uri, attemptId: _captureAttemptId);
  }

  Future<void> _onPageFinished(String url) async {
    DebugLogger.auth(
      'SSO page finished: ${webViewOriginForLog(url)}',
      scope: 'auth/sso',
    );

    if (_sessionResetInProgress) return;

    setState(() {
      _isLoading = false;
    });

    if (_tokenCaptured) return;

    // With saved credentials, try to fill and submit the IdP login form while
    // keeping the WebView usable if the form is absent or slow to render.
    _scheduleSsoAutoFill(url);
    _scheduleSsoProviderClick(url);

    final uri = Uri.parse(url);

    // Check for error parameter (OAuth failures redirect with ?error=...)
    final error = uri.queryParameters['error'];
    if (error != null && error.isNotEmpty) {
      DebugLogger.auth(
        'SSO callback reported an OAuth error',
        scope: 'auth/sso',
      );
      setState(() {
        _error = error;
      });
      return;
    }

    // Check if this is a page on our server where a token might be present
    // After OAuth, Open-WebUI may redirect to:
    // - /auth (login page with token in cookie)
    // - / (root/chat page after successful auth)
    // - /api/v1/auths/callback/* (OAuth callback that sets the token)
    // We should check for tokens on any page on our server after OAuth completes
    final serverUrl = _serverUrl;
    if (serverUrl == null) return;

    if (!isTrustedSsoTokenCaptureUrl(pageUrl: url, serverUrl: serverUrl)) {
      return;
    }

    // Skip external OAuth provider pages (they won't have our token)
    // Only check pages that could have the token set
    final isAuthRelatedPath =
        uri.path == '/' ||
        uri.path.endsWith('/auth') ||
        uri.path.contains('/callback') ||
        uri.path.contains('/oauth');

    if (!isAuthRelatedPath) {
      // For other pages on our server (like /chat), still try to capture
      // the token since the user might have been redirected there after auth
      DebugLogger.auth(
        'Checking for token on configured server page',
        scope: 'auth/sso',
      );
    }

    // Wait a moment for the frontend to persist the token
    // The OAuth callback sets the cookie, then redirects to /auth or /,
    // where the frontend reads the cookie and stores it in localStorage
    final attemptId = _captureAttemptId;
    await _attemptTokenCaptureWithRetry(uri, attemptId: attemptId);
  }

  /// Attempt token capture with retries to handle timing issues.
  ///
  /// The Open-WebUI frontend needs a moment to read the token cookie
  /// and store it in localStorage after the OAuth redirect.
  ///
  /// [attemptId] is used to cancel this retry sequence if a new page load starts.
  Future<void> _attemptTokenCaptureWithRetry(
    Uri uri, {
    required int attemptId,
    int maxAttempts = 3,
  }) async {
    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      // Cancel if token captured, widget disposed, or a new page load started
      if (_tokenCaptured ||
          _sessionResetInProgress ||
          !mounted ||
          attemptId != _captureAttemptId) {
        return;
      }

      // Small delay to let frontend persist token (except on first attempt)
      if (attempt > 0) {
        await Future.delayed(const Duration(milliseconds: 500));
        // Re-check after delay in case state changed
        if (_tokenCaptured ||
            _sessionResetInProgress ||
            !mounted ||
            attemptId != _captureAttemptId) {
          return;
        }
      }

      final found = await _attemptTokenCapture(uri, attemptId: attemptId);
      if (found) return;
    }

    // After all attempts, token not found - user may still be in auth flow
    // Only log if this is still the current attempt sequence
    if (!_sessionResetInProgress && attemptId == _captureAttemptId) {
      DebugLogger.auth(
        'No token found after $maxAttempts attempts, user may still be authenticating',
        scope: 'auth/sso',
      );
    }
  }

  /// Attempts to capture the authentication token from cookies or localStorage.
  ///
  /// Returns true if a token was found and handled, false otherwise.
  /// [attemptId] is checked to abort if a new page load started.
  Future<bool> _attemptTokenCapture(Uri uri, {required int attemptId}) async {
    final controller = _controller;
    final serverUrl = _serverUrl;
    if (controller == null ||
        serverUrl == null ||
        !mounted ||
        _sessionResetInProgress) {
      return false;
    }

    // Abort if a new page load started
    if (attemptId != _captureAttemptId) return false;
    if (!isTrustedSsoTokenCaptureUrl(
          pageUrl: uri.toString(),
          serverUrl: serverUrl,
        ) ||
        !await _captureAttemptOwnsTrustedOrigin(attemptId)) {
      return false;
    }

    // Browser probing on 0.14.2 showed /api/v1/auths/ answers 401 only when
    // no valid cookie is present; a Bearer header alongside a valid cookie is
    // still 200. The plaintext strategies below sign in through loginWithApiKey
    // (Bearer, no cookie), so they may run only on a server *known* to predate
    // session auth. Without this gate a stale document.cookie / localStorage
    // JWT on a 0.14.2 server races ahead of the cookie path, is sent without
    // any cookie, and produces the reported 401.
    if (shouldCapturePlaintextSsoToken(_ssoServerVersionForCapture())) {
      final captured = await _attemptPlaintextSsoTokenCapture(
        controller,
        attemptId: attemptId,
      );
      if (captured) return true;
    }

    // Strategy 3: Open WebUI 0.14.2+ keeps the SSO session in an httpOnly
    // `token` cookie and no longer writes a JWT the WebView can read.
    // Read it from the native cookie store and sign in by cookie instead.
    return _attemptSessionCookieCapture(uri, attemptId: attemptId);
  }

  /// Captures a plaintext JWT from `document.cookie` or `localStorage` and
  /// signs in through [loginWithApiKey], which sends a Bearer header. Called
  /// only on servers known to predate session-cookie auth.
  Future<bool> _attemptPlaintextSsoTokenCapture(
    InAppWebViewController controller, {
    required int attemptId,
  }) async {
    // Strategy 1: Check token cookie via JavaScript
    // Pre-0.14.1 Open WebUI sets the token cookie with httponly=False, so the
    // WebView can read it.
    try {
      final cookieResult = await controller.evaluateJavascript(
        source:
            '(function() {'
            '  var cookies = document.cookie.split(";");'
            '  for (var i = 0; i < cookies.length; i++) {'
            '    var cookie = cookies[i].trim();'
            '    if (cookie.startsWith("token=")) {'
            '      return cookie.substring(6);'
            '    }'
            '  }'
            '  return "";'
            '})()',
      );

      // Abort if widget disposed or new page load started
      if (!await _captureAttemptOwnsTrustedOrigin(attemptId)) {
        return false;
      }

      String tokenValue = _cleanJsString(cookieResult.toString());
      if (_isValidJwtFormat(tokenValue)) {
        DebugLogger.auth('Found valid token in cookie', scope: 'auth/sso');
        await _handleToken(tokenValue);
        return true;
      }
    } catch (e) {
      // Expected during page load - token may not be accessible yet
      DebugLogger.log(
        'Cookie read failed during auth flow',
        scope: 'auth/sso',
        data: {'errorType': e.runtimeType.toString()},
      );
    }

    // Abort if widget disposed or new page load started
    if (!await _captureAttemptOwnsTrustedOrigin(attemptId)) {
      return false;
    }

    // Strategy 2: Check localStorage (fallback - frontend sets this)
    try {
      final result = await controller.evaluateJavascript(
        source: 'localStorage.getItem("token")',
      );

      // Abort if widget disposed or new page load started
      if (!await _captureAttemptOwnsTrustedOrigin(attemptId)) {
        return false;
      }

      String tokenValue = _cleanJsString(result.toString());
      if (_isValidJwtFormat(tokenValue)) {
        DebugLogger.auth(
          'Found valid token in localStorage',
          scope: 'auth/sso',
        );
        await _handleToken(tokenValue);
        return true;
      }
    } catch (e) {
      // Expected during page load - token may not be accessible yet
      DebugLogger.log(
        'localStorage read failed during auth flow',
        scope: 'auth/sso',
        data: {'errorType': e.runtimeType.toString()},
      );
    }

    return false;
  }

  /// The cached backend version for this SSO flow, or null when it belongs to
  /// another server or has not been read yet. Shared by the plaintext and the
  /// session-cookie capture gates so both always judge the same server.
  String? _ssoServerVersionForCapture() {
    final backendConfig = ref.read(backendConfigProvider).value;
    final config = _ssoServerConfig;
    return config == null
        ? backendConfig?.version
        : ssoServerVersion(config, backendConfig);
  }

  /// Attempts to capture the Open WebUI httpOnly session cookie (0.14.2+).
  ///
  /// Reached directly on session-auth servers, where the plaintext strategies
  /// are gated off, and as a fallback on legacy servers where they found
  /// nothing. The native cookie store can read httpOnly cookies that WebView
  /// JavaScript cannot. All origin/lifecycle fences are shared with the token
  /// path.
  Future<bool> _attemptSessionCookieCapture(
    Uri uri, {
    required int attemptId,
  }) async {
    final serverUrl = _serverUrl;
    if (serverUrl == null || !mounted || _sessionResetInProgress) return false;
    if (attemptId != _captureAttemptId) return false;
    if (!isTrustedSsoTokenCaptureUrl(
          pageUrl: uri.toString(),
          serverUrl: serverUrl,
        ) ||
        !await _captureAttemptOwnsTrustedOrigin(attemptId)) {
      return false;
    }

    if (!shouldCaptureSsoSessionCookie(_ssoServerVersionForCapture())) {
      DebugLogger.auth(
        'Server version predates session-cookie SSO; skipping cookie capture',
        scope: 'auth/sso',
      );
      return false;
    }

    try {
      // The Set-Cookie from the OIDC redirect may not be committed to the
      // WKHTTPCookieStore yet when the trusted-origin navigation is observed.
      // Re-read within a bounded budget, re-checking the attempt/origin fence
      // every round so a new page load or a reset aborts a stale poll.
      final result = await pollSsoSessionCookie(
        readCookies: () => NativeCookieManager.getCookiesForUrl('$serverUrl/'),
        ownsCapture: () => _captureAttemptOwnsTrustedOrigin(attemptId),
        delay: Future<void>.delayed,
        now: DateTime.now,
        maxAttempts: ssoSessionCookiePollAttempts(),
      );
      if (!result.found) {
        // A superseded poll is not an auth failure: a new page load or reset
        // owns the flow now, so stay silent and let that flow handle capture.
        if (result.superseded) return false;
        final missingDiagnostics = ssoSessionValidationDiagnostics(
          cookies: result.cookies,
          sessionToken: '',
          captureStage: 'cookie-missing',
        );
        DebugLogger.warning(
          'sso-session-cookie-missing',
          scope: 'auth/sso',
          data: missingDiagnostics,
        );
        _updateSsoDiagnostics(missingDiagnostics);
        return false;
      }

      // Keep only cookies relevant to the 0.14.2+ session so a leftover
      // `owui-session` cannot ride along beside the fresh `token`.
      var cookies = ssoSessionCookiesWithoutLegacy(result.cookies);
      // 0.14.3 scopes its `refresh_token` cookie to the refresh endpoint, so
      // a root-path read cannot see it. Read it through that path and keep it
      // with the captured session for silent renewal.
      final refreshPathCookies = await readSsoRefreshPathCookies(
        serverUrl: serverUrl,
        readCookies: NativeCookieManager.getCookiesForUrl,
      );
      if (!mounted || _sessionResetInProgress || attemptId != _captureAttemptId) {
        return false;
      }
      cookies = ssoCookiesWithRefreshPath(cookies, refreshPathCookies);
      final sessionValue = ssoSessionCookieValue(cookies)!;
      final capturedDiagnostics = ssoSessionValidationDiagnostics(
        cookies: cookies,
        sessionToken: sessionValue,
        captureStage: 'cookie-captured',
      );
      DebugLogger.auth(
        'Found Open WebUI httpOnly session cookie',
        scope: 'auth/sso',
        data: capturedDiagnostics,
      );
      _updateSsoDiagnostics(capturedDiagnostics);
      await _handleSessionCookie(sessionValue, cookies, attemptId: attemptId);
      return true;
    } catch (e) {
      final errorDiagnostics = ssoSessionValidationDiagnostics(
        cookies: const {},
        sessionToken: '',
        captureStage: 'cookie-read-failed',
        errorType: e.runtimeType.toString(),
      );
      DebugLogger.log(
        'Session cookie read failed during auth flow',
        scope: 'auth/sso',
        data: errorDiagnostics,
      );
      _updateSsoDiagnostics(errorDiagnostics);
      return false;
    }
  }

  Future<bool> _captureAttemptOwnsTrustedOrigin(int attemptId) async {
    if (!mounted || _sessionResetInProgress || attemptId != _captureAttemptId) {
      return false;
    }
    final isTrusted = await _isControllerOnTrustedOrigin();
    return isTrusted &&
        mounted &&
        !_sessionResetInProgress &&
        attemptId == _captureAttemptId;
  }

  Future<bool> _isControllerOnTrustedOrigin() async {
    final controller = _controller;
    final serverUrl = _serverUrl;
    if (controller == null || serverUrl == null || !mounted) return false;

    try {
      final currentUrl = await controller.getUrl();
      return currentUrl != null &&
          isTrustedSsoTokenCaptureUrl(
            pageUrl: currentUrl.toString(),
            serverUrl: serverUrl,
          );
    } catch (error) {
      DebugLogger.log(
        'Unable to verify SSO WebView origin before token capture',
        scope: 'auth/sso',
        data: {'errorType': error.runtimeType.toString()},
      );
      return false;
    }
  }

  /// Clean JavaScript string result by removing surrounding quotes
  String _cleanJsString(String value) {
    if (value.startsWith('"') && value.endsWith('"')) {
      return value.substring(1, value.length - 1);
    }
    return value;
  }

  /// Check if a string looks like a valid JWT token.
  ///
  /// JWT tokens have 3 dot-separated segments and are typically 100+ chars.
  /// This filters out invalid values like 'null', 'undefined', empty strings,
  /// or placeholder values that might be in localStorage before OAuth completes.
  bool _isValidJwtFormat(String value) {
    if (value.isEmpty) return false;
    final trimmed = value.trim();
    // Filter out common invalid values
    if (trimmed == 'null' ||
        trimmed == 'undefined' ||
        trimmed == 'false' ||
        trimmed == 'true') {
      return false;
    }
    // JWT must have 3 segments and be reasonably long
    final segments = trimmed.split('.');
    return segments.length == 3 && trimmed.length >= 50;
  }

  Future<void> _handleToken(String token) async {
    if (_tokenCaptured || !mounted || _sessionResetInProgress) return;

    final trimmedToken = token.trim();
    DebugLogger.auth('Handling captured SSO token', scope: 'auth/sso');
    _tokenCaptured = true;

    setState(() {
      _isLoading = true;
    });

    // Capture localized error message before async gap
    final ssoFailedMessage = AppLocalizations.of(context)!.ssoAuthFailed;

    try {
      final authActions = ref.read(authActionsProvider);
      final success = await authActions.loginWithApiKey(
        trimmedToken,
        rememberCredentials: true,
        authType: 'sso', // Mark as SSO-obtained token for traceability
        expectedServerConfig: _ssoServerConfig,
      );

      if (!mounted) return;

      if (success) {
        DebugLogger.auth('SSO login successful', scope: 'auth/sso');
        _completeHiddenSso();
        // Navigation is handled automatically by the router when auth state
        // changes to authenticated. The router redirect will navigate to chat.
        // We don't need to call context.go() here - it can cause race conditions.
      } else {
        setState(() {
          _error = ssoFailedMessage;
          _isLoading = false;
          _tokenCaptured = false;
        });
      }
    } catch (e) {
      DebugLogger.error(
        'sso-token-handling-failed',
        scope: 'auth/sso',
        data: {'errorType': e.runtimeType.toString()},
      );
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _isLoading = false;
        _tokenCaptured = false;
      });
    }
  }

  /// Completes SSO from a captured httpOnly `token` cookie.
  ///
  /// The cookie set is merged into the server's headers and the auth manager
  /// validates the session with `/api/v1/auths/` using both Cookie and Bearer
  /// before publishing an authenticated state. A 401 can mean the captured
  /// `token` was stale while the OIDC session was still switching, so one
  /// bounded poll for a different `token` plus one re-validation is allowed
  /// before the error page is shown.
  Future<void> _handleSessionCookie(
    String sessionValue,
    Map<String, String> cookies, {
    required int attemptId,
  }) async {
    if (_tokenCaptured || !mounted || _sessionResetInProgress) return;

    DebugLogger.auth('Handling captured SSO session cookie', scope: 'auth/sso');
    _tokenCaptured = true;

    setState(() {
      _isLoading = true;
    });

    // Capture localized error message before async gap
    final ssoFailedMessage = AppLocalizations.of(context)!.ssoAuthFailed;
    final authActions = ref.read(authActionsProvider);

    var currentCookies = cookies;
    var currentToken = sessionValue;
    var retryUsed = false;
    var validationDiagnosticsReported = false;
    var success = false;
    Object? lastError;

    for (var round = 0; round < 2; round++) {
      if (!mounted ||
          _sessionResetInProgress ||
          attemptId != _captureAttemptId) {
        return;
      }
      validationDiagnosticsReported = false;
      try {
        success = await authActions.loginWithSessionCookie(
          cookies: currentCookies,
          sessionToken: currentToken,
          expectedServerConfig: _ssoServerConfig,
          onValidationDiagnostics: (diagnostics) {
            if (diagnostics['captureStage'] == 'validation-failed') {
              validationDiagnosticsReported = true;
            }
            _updateSsoDiagnostics(diagnostics);
          },
        );
        lastError = null;
        break;
      } catch (e) {
        lastError = e;
        final serverUrl = _serverUrl;
        if (!shouldRetrySsoSessionValidation(e, retryUsed: retryUsed) ||
            serverUrl == null ||
            !mounted ||
            _sessionResetInProgress ||
            attemptId != _captureAttemptId) {
          break;
        }
        retryUsed = true;
        try {
          final refreshed = await pollSsoSessionCookie(
            readCookies: () =>
                NativeCookieManager.getCookiesForUrl('$serverUrl/'),
            ownsCapture: () => _captureAttemptOwnsTrustedOrigin(attemptId),
            delay: Future<void>.delayed,
            now: DateTime.now,
            maxAttempts: ssoSessionCookiePollAttempts(),
            isExpectedToken: (value) => value != currentToken,
          );
          if (refreshed.superseded) return;
          if (!refreshed.found) break;
          // Carry the already-captured path-scoped refresh cookie forward:
          // the retry poll reads the root path only.
          final nextCookies = ssoCookiesWithRefreshPath(
            ssoSessionCookiesWithoutLegacy(refreshed.cookies),
            currentCookies,
          );
          final nextToken = ssoSessionCookieValue(nextCookies);
          if (nextToken == null || nextToken == currentToken) break;
          currentCookies = nextCookies;
          currentToken = nextToken;
          DebugLogger.auth(
            'sso-session-validation-retry',
            scope: 'auth/sso',
            data: {'attempt': 2, 'sessionTokenLength': currentToken.length},
          );
        } catch (pollError) {
          DebugLogger.log(
            'sso-session-validation-retry-poll-failed',
            scope: 'auth/sso',
            data: {'errorType': pollError.runtimeType.toString()},
          );
          break;
        }
      }
    }

    if (!mounted || attemptId != _captureAttemptId || _sessionResetInProgress) {
      return;
    }

    if (success) {
      _completeHiddenSso();
      // On success the router redirects to the authenticated area, exactly as
      // in _handleToken; no explicit context.go() here avoids race conditions.
      return;
    }

    if (lastError != null) {
      DebugLogger.error(
        'sso-session-cookie-handling-failed',
        scope: 'auth/sso',
        data: {'errorType': lastError.runtimeType.toString()},
      );
      // The validation hop already emits accurate diagnostics (including the
      // real `cookieHeaderPresent` from the configured headers). Only supply a
      // fallback when that hop did not report a failure, so the card cannot
      // overwrite a true value with a default false.
      if (!validationDiagnosticsReported) {
        _updateSsoDiagnostics(
          ssoSessionValidationDiagnostics(
            cookies: currentCookies,
            sessionToken: currentToken,
            cookieHeaderPresent: currentCookies.isNotEmpty,
            captureStage: 'validation-failed',
            statusCode: lastError is DioException
                ? lastError.response?.statusCode
                : null,
            errorType: lastError.runtimeType.toString(),
          ),
        );
      }
      setState(() {
        _error = lastError.toString();
        _isLoading = false;
        _tokenCaptured = false;
      });
      return;
    }

    _updateSsoDiagnostics(
      ssoSessionValidationDiagnostics(
        cookies: currentCookies,
        sessionToken: currentToken,
        cookieHeaderPresent: currentCookies.isNotEmpty,
        captureStage: 'commit-failed',
      ),
    );
    setState(() {
      _error = ssoFailedMessage;
      _isLoading = false;
      _tokenCaptured = false;
    });
  }

  void _onWebResourceError(WebResourceRequest request, WebResourceError error) {
    DebugLogger.error(
      'sso-webview-error',
      scope: 'auth/sso',
      data: {
        'origin': webViewOriginForLog(request.url.toString()),
        'errorType': error.type.toString(),
      },
    );

    // Only show error for main frame failures
    if (request.isForMainFrame ?? false) {
      _cancelPendingSessionReset();
      setState(() {
        _error = error.description;
        _isLoading = false;
      });
    }
  }

  Future<NavigationActionPolicy?> _onNavigationRequest(
    InAppWebViewController controller,
    NavigationAction request,
  ) async {
    final url = request.request.url;
    DebugLogger.auth(
      'SSO navigation request: ${webViewOriginForLog(url?.toString())}',
      scope: 'auth/sso',
    );

    // Allow all navigation - OAuth flows require redirects to external
    // identity providers and back. Credential reads are separately bound to
    // the configured Open WebUI scheme, host, and effective port.
    //
    // We log only the origin for debugging but don't restrict navigation since:
    // 1. OAuth providers may use various redirect URLs
    // 2. The user initiated this flow intentionally
    // 3. Token capture only happens on the configured server origin
    return NavigationActionPolicy.ALLOW;
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    final refreshGeneration = nextSsoAuthRefreshGeneration(
      tokenCaptureStarted: _tokenCaptured,
      sessionResetInProgress: _sessionResetInProgress,
      currentGeneration: _captureAttemptId,
    );
    if (refreshGeneration == null) return;

    // Fence cookie/localStorage reads synchronously, before cookie clearing or
    // WebView initialization yields. Stale captures cannot resume into the new
    // sign-in session after either await below.
    _captureAttemptId = refreshGeneration;

    try {
      await refreshSsoAuthWebView<InAppWebViewController>(
        controller: _controller,
        initialize: _initializeWebView,
        setSessionResetInProgress: (inProgress) {
          _sessionResetInProgress = inProgress;
        },
        reload: (controller, releaseSessionReset) async {
          final serverUrl = _serverUrl;
          if (serverUrl == null || !mounted) {
            releaseSessionReset();
            return;
          }

          _resetSsoAutoFillLock();
          setState(() {
            _isLoading = true;
            _error = null;
            _tokenCaptured = false;
          });

          // Reloading the sign-in page keeps the identity provider's cookies
          // and the path-scoped refresh cookie: a returning user passes the
          // OIDC redirect without retyping a password.
          final replacementUrl = '$serverUrl/auth';
          _expectedReplacementLoadUrl = replacementUrl;
          _releasePendingSessionReset = releaseSessionReset;
          try {
            await controller.loadUrl(
              urlRequest: URLRequest(url: WebUri(replacementUrl)),
            );
          } catch (_) {
            _cancelPendingSessionReset();
            rethrow;
          }
        },
      );
    } catch (error, stackTrace) {
      // The helper releases its reset lease on every failure path. Clear the
      // page-owned callback as well so a failed load can neither strand the
      // refresh fence nor leave the loading overlay permanently visible.
      _cancelPendingSessionReset();
      DebugLogger.error(
        'sso-webview-refresh-load-failed',
        scope: 'auth/sso',
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted) return;
      setState(() {
        _error = AppLocalizations.of(context)!.ssoAuthFailed;
        _isLoading = false;
      });
    }
  }

  /// Completes a hidden auto-login exactly once and dismisses only its own
  /// dialog route, leaving any authenticated route pushed by the router intact.
  void _completeHiddenSso() {
    _hiddenTimeout?.cancel();
    if (!widget.hidden || _hiddenCompleted || !mounted) return;
    final route = ModalRoute.of(context);
    if (route == null || route.settings.name != hiddenSsoRouteName) return;
    _hiddenCompleted = true;
    final navigator = Navigator.of(context);
    if (navigator.canPop()) navigator.maybePop(true);
  }

  void _cancelPendingSessionReset() {
    final release = _releasePendingSessionReset;
    _releasePendingSessionReset = null;
    _expectedReplacementLoadUrl = null;
    release?.call();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final body = _buildBody(l10n);

    // Keep the WKWebView on-screen at full size and opacity 1 so WebKit does
    // not suspend its rendering or JS, and cover it with an opaque in-app
    // overlay. Errors and the 60s timeout remove the overlay and reveal the
    // visible scaffold so the user can finish or retry manually.
    if (widget.hidden &&
        _error == null &&
        !_hiddenTimedOut &&
        !_hiddenCompleted) {
      final theme = Theme.of(context);
      return SizedBox.expand(
        child: Stack(
          children: [
            body,
            Positioned.fill(
              child: Container(
                color: theme.scaffoldBackgroundColor,
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator.adaptive(
                          strokeWidth: 2,
                        ),
                      ),
                      const SizedBox(height: Spacing.md),
                      Text(
                        '正在登录…',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurface,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }

    return ConnectionWebAuthScaffold(
      title: l10n.sso,
      backLabel: l10n.back,
      onBack: widget.hidden
          ? () => Navigator.of(context).maybePop(false)
          : () => context.pop(),
      onRefresh: _controller == null ? null : _refresh,
      body: body,
    );
  }

  Widget _buildBody(AppLocalizations l10n) {
    if (_error != null) {
      return _buildErrorState(l10n);
    }

    // Guard against rendering WebView on unsupported platforms.
    if (!_shouldRenderWebView || !isWebViewSupported) {
      return _buildLoadingState(l10n);
    }

    final webView = Stack(
      children: [
        InAppWebView(
          key: ValueKey<String?>(_serverUrl),
          initialSettings: InAppWebViewSettings(
            javaScriptEnabled: true,
            useShouldOverrideUrlLoading: true,
            userAgent: _buildUserAgent(),
          ),
          onWebViewCreated: (controller) {
            if (mounted) {
              setState(() {
                _controller = controller;
              });
            } else {
              _controller = controller;
            }
            unawaited(_loadInitialAuthPage(controller));
          },
          onLoadStart: (controller, url) {
            _onPageStarted(url?.toString() ?? '');
          },
          onLoadStop: (controller, url) async {
            final urlText = url?.toString();
            if (urlText == null || urlText.isEmpty) {
              return;
            }
            await _onPageFinished(urlText);
          },
          onReceivedError: (controller, request, error) {
            _onWebResourceError(request, error);
          },
          onUpdateVisitedHistory: (controller, url, _) async {
            await _onUrlChange(url);
          },
          shouldOverrideUrlLoading: _onNavigationRequest,
        ),
        if (_isLoading) _buildLoadingOverlay(l10n),
      ],
    );
    return webView;
  }

  Widget _buildLoadingState(AppLocalizations l10n) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const CircularProgressIndicator.adaptive(),
          const SizedBox(height: Spacing.lg),
          Text(
            l10n.ssoLoadingLogin,
            style: context.conduitTheme.bodyMedium?.copyWith(
              color: context.conduitTheme.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLoadingOverlay(AppLocalizations l10n) {
    return Positioned.fill(
      child: Container(
        color: context.conduitTheme.surfaceBackground.withValues(alpha: 0.8),
        child: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const CircularProgressIndicator.adaptive(),
              const SizedBox(height: Spacing.lg),
              Text(
                _tokenCaptured ? l10n.ssoAuthenticating : l10n.ssoLoadingLogin,
                style: context.conduitTheme.bodyMedium?.copyWith(
                  color: context.conduitTheme.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _updateSsoDiagnostics(Map<String, Object?> diagnostics) {
    if (!mounted) return;
    setState(() {
      _ssoDiagnostics = diagnostics;
    });
  }

  Future<void> _copySsoDiagnostics(String diagnosticsText) async {
    await Clipboard.setData(ClipboardData(text: diagnosticsText));
  }

  /// Compact, redacted diagnostic block shown below the SSO error message.
  ///
  /// The app has no log export, so the facts needed to tell "cookie missing",
  /// "Cookie header lost" and "server refused the token" apart must be visible
  /// on the device. Content comes exclusively from
  /// [ssoSessionValidationDiagnostics] and never contains a token value.
  Widget _buildSsoDiagnosticsCard(AppLocalizations l10n) {
    final diagnostics = _ssoDiagnostics;
    if (diagnostics == null || diagnostics.isEmpty) {
      return const SizedBox.shrink();
    }
    final text = formatSsoSessionDiagnostics(diagnostics);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(Spacing.md),
      decoration: BoxDecoration(
        color: context.conduitTheme.surfaceContainer,
        borderRadius: BorderRadius.circular(Spacing.sm),
        border: Border.all(color: context.conduitTheme.cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'SSO ${l10n.pushDiagnosticsTitle}',
            style: context.conduitTheme.bodySmall?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: Spacing.xs),
          SelectableText(
            text,
            style: context.conduitTheme.caption?.copyWith(
              fontFamily: AppTypography.monospaceFontFamily,
            ),
          ),
          const SizedBox(height: Spacing.sm),
          ConduitButton(
            text: '${l10n.copy} ${l10n.pushDiagnosticsTitle}',
            icon: Platform.isIOS
                ? CupertinoIcons.doc_on_doc
                : Icons.copy,
            onPressed: () => _copySsoDiagnostics(text),
            isSecondary: true,
            isCompact: true,
          ),
        ],
      ),
    );
  }

  Widget _buildErrorState(AppLocalizations l10n) {
    return Padding(
      padding: const EdgeInsets.all(Spacing.pagePadding),
      child: Center(
        child: SingleChildScrollView(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Platform.isIOS
                    ? CupertinoIcons.exclamationmark_circle
                    : Icons.error_outline,
                size: IconSize.xxl,
                color: context.conduitTheme.error,
              ),
              const SizedBox(height: Spacing.lg),
              Text(
                l10n.ssoAuthFailed,
                style: context.conduitTheme.headingMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: Spacing.sm),
              Text(
                _error ?? '',
                style: context.conduitTheme.bodyMedium?.copyWith(
                  color: context.conduitTheme.textSecondary,
                ),
                textAlign: TextAlign.center,
              ),
              if (_ssoDiagnostics != null && _ssoDiagnostics!.isNotEmpty) ...[
                const SizedBox(height: Spacing.lg),
                _buildSsoDiagnosticsCard(l10n),
              ],
              const SizedBox(height: Spacing.xl),
              ConduitButton(
                text: l10n.retry,
                icon: Platform.isIOS ? CupertinoIcons.refresh : Icons.refresh,
                onPressed: _refresh,
              ),
              const SizedBox(height: Spacing.md),
              ConduitButton(
                text: l10n.back,
                icon: Platform.isIOS ? CupertinoIcons.back : Icons.arrow_back,
                onPressed: widget.hidden
                    ? () => Navigator.of(context).maybePop(false)
                    : () => context.pop(),
                isSecondary: true,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
