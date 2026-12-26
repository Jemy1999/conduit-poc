import 'dart:async';

import 'package:dio/dio.dart';

import '../network/conduit_user_agent.dart';
import '../network/same_origin_redirect_interceptor.dart';

import 'package:conduit_core/services/connectivity_service.dart'
    show answeredWithWebPage;
import 'package:conduit_core/utils/debug_logger.dart';

/// Immutable authorization value captured for work that must remain bound to
/// the account session that created it, even if the shared [ApiService]
/// interceptor is updated before the queued request reaches [onRequest].
final class ApiAuthSnapshot {
  const ApiAuthSnapshot._(this._token, this._revision);

  final String? _token;
  final int _revision;
}

/// Why the session endpoint turned a request away, as reported to
/// [ApiAuthInterceptor.onAuthTokenInvalid].
enum AuthFailureKind {
  /// Open WebUI refused the session: a 401 or 403 that is not a web page.
  sessionRejected,

  /// A web page refused it with a 401 or 403: a reverse proxy in front of
  /// the server, wanting a sign-in of its own.
  proxyPage,

  /// A redirect on a server reached with a proxy cookie: the proxy sending
  /// the request to its sign-in, its session having expired.
  proxySessionExpired,
}

/// Consistent authentication interceptor for all API requests
/// Implements security requirements from OpenAPI specification
class ApiAuthInterceptor extends Interceptor {
  static const String authSnapshotExtraKey = 'conduit.api.auth_snapshot';
  static const String candidateAuthTokenExtraKey =
      'conduit.api.candidate_auth_token';
  static const String _requestAuthRevisionExtraKey =
      'conduit.api.request_auth_revision';
  static const String _requestAuthTokenExtraKey =
      'conduit.api.request_auth_token';
  static const String _requestCookieSuppressedExtraKey =
      'conduit.api.request_cookie_suppressed';

  String? _authToken;
  int _authRevision = 0;
  final Uri _serverUri;
  final Map<String, String> customHeaders;
  bool _suppressCookieCustomHeader;
  final bool Function()? _shouldSuppressCookieCustomHeader;
  final bool? _cookieSessionModeOverride;

  // Callbacks for auth events
  void Function(AuthFailureKind kind)? onAuthTokenInvalid;
  Future<void> Function()? onTokenInvalidated;

  /// Renews an expired session so the refused request can be replayed once.
  ///
  /// Returns true when a fresh session committed; the request is then resent
  /// with the new credentials. Null keeps the previous behavior: a refusal is
  /// reported to [onAuthTokenInvalid] and no request is retried.
  Future<bool> Function()? onSessionRenewal;

  /// Re-issues a refused request through the client that now owns the renewed
  /// session. The host supplies it so a provider rebuild retiring the old
  /// client does not lose the replay.
  Future<Response<dynamic>> Function(RequestOptions options)? replayRequest;

  /// The client used to replay a refused request after a renewal.
  Dio? dio;

  // Public endpoints that don't require authentication. The two-step sign-in
  // routes (Open WebUI 0.12) authenticate with the challenge token in their
  // body, before any session exists.
  static const Set<String> _publicEndpoints = {
    '/api/v1/auths/signin',
    '/api/v1/auths/signup',
    '/api/v1/auths/ldap',
    '/api/v1/auths/mfa/verify',
    '/api/v1/auths/mfa/enroll/start',
    '/api/v1/auths/mfa/enroll/confirm',
    '/api/v1/auths/mfa/recover',
    // Open WebUI 0.14.3 renews a browser session with its path-scoped
    // `refresh_token` cookie, never the expired bearer this client carries.
    '/api/v1/auths/sessions/refresh/browser',
  };

  // Public endpoints named by an OAuth provider. A browser sign-in asks the
  // login route where the provider signs in, and trades the provider's
  // access token at the exchange route, both before any session exists.
  static final List<RegExp> _publicEndpointPatterns = [
    RegExp(r'^/oauth/[a-z0-9_-]+/login$'),
    RegExp(r'^/api/v1/auths/oauth/[a-z0-9_-]+/token/exchange$'),
  ];

  // Endpoints that have optional authentication (work without but better with)
  static const Set<String> _optionalAuthEndpoints = {
    '/health',
    '/api/config',
    '/api/models',
  };

  // Only a small set of session-validation endpoints should raise a
  // connection/auth issue. Most other 401/403 responses are endpoint-level
  // permissions or disabled features and should be handled locally.
  static const Set<String> _authFailureEndpoints = {
    '/api/v1/auths',
    '/api/v1/auths/',
  };

  ApiAuthInterceptor({
    required String serverUrl,
    String? authToken,
    this.onAuthTokenInvalid,
    this.onTokenInvalidated,
    this.customHeaders = const {},
    bool suppressCookieCustomHeader = false,
    bool Function()? shouldSuppressCookieCustomHeader,
    bool? cookieSessionMode,
  }) : _serverUri = Uri.parse(serverUrl),
       _authToken = authToken,
       _suppressCookieCustomHeader = suppressCookieCustomHeader,
       _shouldSuppressCookieCustomHeader = shouldSuppressCookieCustomHeader,
       _cookieSessionModeOverride = cookieSessionMode;

  void updateAuthToken(String? token) {
    if (token == _authToken) return;
    _authToken = token;
    _authRevision++;
  }

  String? get authToken => _authToken;

  /// Monotonic identity for account-scoped caches owned by this interceptor.
  int get authenticationEpoch => _authRevision;

  void setCookieCustomHeaderSuppressed(bool suppressed) {
    if (_suppressCookieCustomHeader == suppressed) return;
    _suppressCookieCustomHeader = suppressed;
    // Cookie credentials are part of the authenticated transport identity.
    // Rotating their availability invalidates callbacks from dispatched work
    // just like rotating the bearer token does.
    _authRevision++;
  }

  /// Whether a configured reverse-proxy Cookie must be omitted right now.
  ///
  /// The optional resolver lets short-lived clients observe a logout fence
  /// that can change after construction. Resolver failures are fail-closed so
  /// provider teardown can never reattach a persisted proxy session.
  bool get cookieCustomHeaderSuppressed {
    if (_suppressCookieCustomHeader) return true;
    final resolver = _shouldSuppressCookieCustomHeader;
    if (resolver == null) return false;
    try {
      return resolver();
    } catch (_) {
      return true;
    }
  }

  /// Cookie names recognized as Open WebUI session cookies for detection.
  ///
  /// 0.14.2/0.14.3 use the httpOnly `token` cookie (a JWT); `owui-session` is a
  /// legacy 0.14.1 name retained only for proxy-cookie detection. SSO session
  /// capture accepts `token` exclusively, because real-device diagnostics
  /// proved a leftover `owui-session` is rejected with 401 on 0.14.3. Detection
  /// here never suppresses Bearer, so keeping the legacy name is harmless.
  static const Set<String> _sessionCookieNames = {'token', 'owui-session'};

  /// Whether this client carries an Open WebUI httpOnly session cookie.
  ///
  /// The full browser probing matrix on 0.14.2/0.14.3 showed `/api/v1/auths/`
  /// answers 200 for Cookie alone, Bearer alone with a valid token, and
  /// Cookie + Bearer together; 401 comes only from a missing or invalid token.
  /// Sending both credentials is therefore the widest-coverage double
  /// insurance: if the Cookie header is dropped for any reason, a valid Bearer
  /// still authenticates, and vice versa. This getter reports detection only
  /// and no longer suppresses the Bearer header.
  ///
  /// An explicit `cookieSessionMode` wins; otherwise the configured `Cookie`
  /// header is inspected for either session cookie whose value is also the
  /// account's bearer value. Requiring that equality keeps proxy sign-ins
  /// distinguishable: a proxy capture can carry Open WebUI's own cookies too,
  /// but its bearer comes from the proxy's trusted headers. The `token` cookie
  /// must additionally look like a JWT; `owui-session` is an opaque id and is
  /// trusted by value equality alone. Detection keeps cookie session clients
  /// identifiable across rebuilds and app restarts without adding a persisted
  /// field to the freezed server config.
  bool get cookieSessionMode {
    final override = _cookieSessionModeOverride;
    if (override != null) return override;
    for (final entry in customHeaders.entries) {
      if (entry.key.toLowerCase() != 'cookie') continue;
      for (final segment in entry.value.split(';')) {
        final trimmed = segment.trim();
        final separator = trimmed.indexOf('=');
        if (separator <= 0) continue;
        final name = trimmed.substring(0, separator).trim().toLowerCase();
        if (!_sessionCookieNames.contains(name)) continue;
        final value = trimmed.substring(separator + 1).trim();
        if (value.isEmpty || value != _authToken) continue;
        if (name == 'owui-session' || _looksLikeOpenWebUiJwt(value)) {
          return true;
        }
      }
    }
    return false;
  }

  /// Whether [value] is an Open WebUI session JWT rather than an unrelated
  /// proxy cookie that happens to share the `token` name.
  static bool _looksLikeOpenWebUiJwt(String value) {
    if (value.length < 50) return false;
    final segments = value.split('.');
    return segments.length == 3 &&
        segments.first.startsWith('eyJ') &&
        segments.every((segment) => segment.isNotEmpty);
  }

  ApiAuthSnapshot captureSnapshot() =>
      ApiAuthSnapshot._(_authToken, _authRevision);

  /// Whether [snapshot] is still the session requests go as: false once
  /// another has replaced it, when a request bound to it is refused.
  bool snapshotIsCurrent(ApiAuthSnapshot snapshot) =>
      snapshot._revision == _authRevision && snapshot._token == _authToken;

  String _endpointPath(String rawPath) {
    final parsed = Uri.tryParse(rawPath);
    final path = parsed?.path ?? rawPath.split(RegExp(r'[?#]')).first;
    if (path.isEmpty) return '/';
    return path.startsWith('/') ? path : '/$path';
  }

  _EndpointAuthMode _authModeFor(String path) {
    if (_publicEndpoints.contains(path) ||
        _publicEndpointPatterns.any((pattern) => pattern.hasMatch(path))) {
      return _EndpointAuthMode.public;
    }
    if (_optionalAuthEndpoints.contains(path)) {
      return _EndpointAuthMode.optional;
    }
    return _EndpointAuthMode.required;
  }

  bool _shouldNotifyAuthFailure(String path) {
    return _authFailureEndpoints.contains(path);
  }

  bool _targetsServerOrigin(RequestOptions options) {
    final Uri requestUri;
    try {
      requestUri = options.uri;
    } on FormatException {
      return false;
    }
    if (!requestUri.hasScheme && !requestUri.hasAuthority) return true;

    return isCredentialSafeRedirectTarget(_serverUri, requestUri);
  }

  /// Browser-style origin (`scheme://host[:port]`) for a request already
  /// accepted by [_targetsServerOrigin], or null when it cannot be derived.
  ///
  /// Relative requests inherit the configured server's origin; absolute
  /// requests (including credential-safe HTTP->HTTPS upgrades) use their own
  /// origin so `Origin` always matches the address the server sees.
  String? _serverOriginForRequest(RequestOptions options) {
    final Uri requestUri;
    try {
      requestUri = options.uri;
    } on FormatException {
      return null;
    }
    final target = requestUri.hasScheme && requestUri.hasAuthority
        ? requestUri
        : _serverUri;
    final scheme = target.scheme.toLowerCase();
    if ((scheme != 'http' && scheme != 'https') || target.host.isEmpty) {
      return null;
    }
    return target.origin;
  }

  /// Strips an `Origin` header that would leak this server's address onto a
  /// third-party target.
  void _removeServerOriginLeak(RequestOptions options) {
    final serverOrigin = _serverUri.origin;
    options.headers.removeWhere(
      (header, value) =>
          header.toLowerCase() == 'origin' &&
          value?.toString() == serverOrigin,
    );
  }

  void _removeServerCredentials(RequestOptions options) {
    options.headers.removeWhere(
      (header, _) => _isServerCredentialHeader(header),
    );
  }

  bool _isServerCredentialHeader(String header) {
    final normalized = header.toLowerCase();
    return normalized == 'authorization' ||
        customHeaders.keys.any((name) => name.toLowerCase() == normalized);
  }

  /// Refreshes adapter-mutated headers before a redirect re-enters Dio.
  /// Server credentials, `Origin` and product identity are reapplied by
  /// [onRequest] for the replay's actual target; dropping `Origin` here keeps
  /// a previous target's origin from being carried across a redirect.
  void prepareRedirectReplay(RequestOptions options) {
    final headers = Map<String, dynamic>.of(options.headers)
      ..removeWhere(
        (name, _) =>
            _isServerCredentialHeader(name) ||
            name.toLowerCase() == 'origin' ||
            ConduitUserAgent.isHeaderName(name),
      );
    options.headers = headers;
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    if (!_targetsServerOrigin(options)) {
      // The shared Dio instance is also used for externally hosted images.
      // Never forward credentials belonging to the selected Open WebUI server
      // to an absolute URL on another origin.
      _removeServerCredentials(options);
      _removeServerOriginLeak(options);
      if (!options.headers.keys.any(ConduitUserAgent.isHeaderName)) {
        final runtimeDefault = ConduitUserAgent.runtimeDefaultValue;
        if (runtimeDefault != null) {
          options.headers[ConduitUserAgent.headerName] = runtimeDefault;
        }
      }
      options.headers['Content-Type'] ??= 'application/json';
      options.headers['Accept'] ??= 'application/json';
      handler.next(options);
      return;
    }

    final path = _endpointPath(options.path);
    final authMode = _authModeFor(path);
    _removeServerCredentials(options);
    final snapshot = options.extra[authSnapshotExtraKey];
    if (snapshot is ApiAuthSnapshot && !snapshotIsCurrent(snapshot)) {
      handler.reject(
        DioException(
          requestOptions: options,
          type: DioExceptionType.cancel,
          error: 'Authorization session changed before request dispatch.',
        ),
      );
      return;
    }
    final candidateToken = options.extra[candidateAuthTokenExtraKey];
    final token = candidateToken is String
        ? candidateToken
        : snapshot is ApiAuthSnapshot
        ? snapshot._token
        : _authToken;
    final requestCookieSuppressed = cookieCustomHeaderSuppressed;
    // Bind any eventual 401/403 callback to the session that dispatched this
    // request. A response from account A must not flip account B to an error
    // after the shared interceptor has rotated tokens.
    // Callers commonly pass const Options.extra maps. Dio exposes the same map
    // on RequestOptions, so take a mutable request-local copy before stamping
    // response ownership metadata.
    options.extra = Map<String, dynamic>.of(options.extra);
    options.extra[_requestAuthRevisionExtraKey] = _authRevision;
    options.extra[_requestAuthTokenExtraKey] = token;
    options.extra[_requestCookieSuppressedExtraKey] = requestCookieSuppressed;

    if (authMode == _EndpointAuthMode.required) {
      if (token == null || token.isEmpty) {
        final error = DioException(
          requestOptions: options,
          response: Response(
            requestOptions: options,
            statusCode: 401,
            data: {'detail': 'Authentication required for this endpoint'},
          ),
          type: DioExceptionType.badResponse,
        );
        handler.reject(error);
        return;
      }
    }

    // Send both credentials whenever a token is available. Probing on 0.14.2/
    // 0.14.3 showed Cookie + Bearer is 200, as is either credential alone when
    // valid; 401 comes only from a missing or invalid token. Keeping Bearer
    // alongside the session Cookie covers both transport paths as double
    // insurance (including proxy-auth and ordinary token sign-ins).
    if (authMode != _EndpointAuthMode.public &&
        token != null &&
        token.isNotEmpty) {
      options.headers['Authorization'] = 'Bearer $token';
    }

    // Add custom headers from server config (with safety checks)
    if (customHeaders.isNotEmpty) {
      customHeaders.forEach((key, value) {
        final lowerKey = key.toLowerCase();
        if (lowerKey == 'authorization' ||
            ConduitUserAgent.isHeaderName(lowerKey)) {
          DebugLogger.warning(
            'Skipping reserved header override attempt: $key',
          );
          return;
        }
        if (requestCookieSuppressed && lowerKey == 'cookie') return;
        options.headers[key] = value;
      });
    }

    // Open WebUI 0.14.3+ enforces a same-origin `Origin` on write requests
    // (403 "Invalid request origin." without it). Inject the server's own
    // origin for all methods targeting this origin — GET/SSE included, where
    // it is harmless — while respecting an explicit `Origin` already supplied
    // by the caller or `customHeaders`. Cross-origin requests never reach this
    // block and never receive the server's origin.
    if (!options.headers.keys.any((name) => name.toLowerCase() == 'origin')) {
      final origin = _serverOriginForRequest(options);
      if (origin != null) options.headers['Origin'] = origin;
    }

    // Add other common headers for API consistency
    options.headers['Content-Type'] ??= 'application/json';
    options.headers['Accept'] ??= 'application/json';
    ConduitUserAgent.applyTo(options.headers);

    handler.next(options);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    if (!_targetsServerOrigin(err.requestOptions)) {
      handler.next(err);
      return;
    }

    final statusCode = err.response?.statusCode;
    // Classify the endpoint-relative path rather than the fully resolved URI.
    // The latter includes a configured Open WebUI base-path prefix and would
    // otherwise hide auth failures for subpath-hosted installations.
    final path = _endpointPath(err.requestOptions.path);

    final suppressAuthFailureNotification =
        err.requestOptions.extra['suppressAuthFailureNotification'] == true;
    final requestRevision =
        err.requestOptions.extra[_requestAuthRevisionExtraKey];
    final requestToken = err.requestOptions.extra[_requestAuthTokenExtraKey];
    final requestCookieSuppressed =
        err.requestOptions.extra[_requestCookieSuppressedExtraKey];
    final responseOwnsCurrentSession =
        requestRevision == _authRevision &&
        requestToken == _authToken &&
        requestCookieSuppressed is bool &&
        requestCookieSuppressed == cookieCustomHeaderSuppressed;

    // Silent renewal: a 401/403 on a required endpoint from Open WebUI itself
    // (not a proxy page) is retried once after the session is renewed. The
    // refresh endpoint's cookie renews a 0.14.3 browser session without a
    // password prompt, so the request continues transparently.
    final renewal = onSessionRenewal;
    if (renewal != null &&
        !suppressAuthFailureNotification &&
        responseOwnsCurrentSession &&
        (statusCode == 401 || statusCode == 403) &&
        err.requestOptions.extra[_sessionRenewalRetryExtraKey] != true &&
        _authModeFor(path) == _EndpointAuthMode.required &&
        !_answeredWithWebPage(err)) {
      unawaited(_renewAndReplay(err, renewal, handler));
      return;
    }

    if (statusCode case final code?
        when !suppressAuthFailureNotification &&
            responseOwnsCurrentSession &&
            (code == 401 || code == 403)) {
      _reportAuthorizationError(err, path, code);
    } else if (statusCode case final code?
        when !suppressAuthFailureNotification &&
            responseOwnsCurrentSession &&
            code >= 300 &&
            code < 400 &&
            hasProxyCookieHeader &&
            _shouldNotifyAuthFailure(path)) {
      // The service client never follows redirects. A redirect on the session
      // endpoint of a cookie-fronted server is the auth proxy bouncing us to
      // its login page: the proxy session expired (issues #690, #698).
      _notifyAuthFailure(
        '$code redirect on session endpoint - proxy session likely expired',
        AuthFailureKind.proxySessionExpired,
      );
    }

    handler.next(err);
  }

  static const String _sessionRenewalRetryExtraKey =
      'conduit.api.session_renewal_retry';

  bool _answeredWithWebPage(DioException err) =>
      switch (err.response) {
        final response? when answeredWithWebPage(response.headers) => true,
        _ => false,
      };

  void _reportAuthorizationError(DioException err, String path, int code) {
    _handleAuthorizationError(
      path: path,
      statusCode: code,
      // Open WebUI answers its API with JSON, its refusals included: a web
      // page is something in front of it.
      kind: _answeredWithWebPage(err)
          ? AuthFailureKind.proxyPage
          : AuthFailureKind.sessionRejected,
    );
  }

  /// Renews the session and replays [err]'s request once with the fresh
  /// credentials. Reports the refusal and forwards [err] when renewal fails.
  Future<void> _renewAndReplay(
    DioException err,
    Future<bool> Function() renewal,
    ErrorInterceptorHandler handler,
  ) async {
    final request = err.requestOptions;
    bool renewed = false;
    try {
      renewed = await renewal();
    } catch (error) {
      DebugLogger.warning(
        'session-renewal-failed: $error',
        scope: 'auth/interceptor',
      );
    }
    final client = dio;
    final replay = replayRequest;
    if (!renewed || (client == null && replay == null)) {
      final code = err.response?.statusCode;
      if (code == 401 || code == 403) {
        _reportAuthorizationError(err, _endpointPath(request.path), code ?? 0);
      }
      handler.next(err);
      return;
    }
    if (request.data is FormData) {
      // A multipart body streams once: it can be sent again only by its
      // caller, which holds the fresh session this renewal committed.
      handler.next(err);
      return;
    }
    final retryOptions = request.copyWith(
      extra: <String, dynamic>{
        ...request.extra,
        _sessionRenewalRetryExtraKey: true,
      },
    );
    try {
      final response = replay != null
          ? await replay(retryOptions)
          : await client!.fetch<dynamic>(retryOptions);
      handler.resolve(response);
    } catch (error) {
      handler.next(error is DioException ? error : err);
    }
  }

  /// Whether this client carries a reverse-proxy session cookie.
  bool get hasProxyCookieHeader =>
      customHeaders.keys.any((key) => key.toLowerCase() == 'cookie');

  void _handleAuthorizationError({
    required String path,
    required int statusCode,
    required AuthFailureKind kind,
  }) {
    final statusLabel = statusCode == 401 ? 'Unauthorized' : 'Forbidden';
    final authMode = _authModeFor(path);

    if (authMode == _EndpointAuthMode.required &&
        _shouldNotifyAuthFailure(path)) {
      _notifyAuthFailure(
        '$statusCode $statusLabel on required endpoint - '
        'notifying app without clearing token',
        kind,
      );
      return;
    }

    DebugLogger.auth(
      '$statusCode on non-essential endpoint - keeping auth token',
    );
  }

  /// Clear auth token and notify callbacks
  /// Note: This should only be called for explicit logout, not for connection errors
  void _clearAuthToken() {
    updateAuthToken(null);
    final future = onTokenInvalidated?.call();
    if (future != null) {
      unawaited(future);
    }
  }

  void _notifyAuthFailure(String message, AuthFailureKind kind) {
    DebugLogger.auth(message);
    onAuthTokenInvalid?.call(kind);
  }

  /// Explicitly clear auth token for logout scenarios
  void clearAuthTokenForLogout() {
    _clearAuthToken();
  }
}

enum _EndpointAuthMode { public, optional, required }
