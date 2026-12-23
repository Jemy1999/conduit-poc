import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/sso_auth_page.dart';
import 'package:dio/dio.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('refreshSsoAuthWebView', () {
    test('claims a new generation before refresh awaits', () {
      check(
        nextSsoAuthRefreshGeneration(
          tokenCaptureStarted: false,
          sessionResetInProgress: false,
          currentGeneration: 7,
        ),
      ).equals(8);
    });

    test('declines refresh once token handling has started', () {
      check(
        nextSsoAuthRefreshGeneration(
          tokenCaptureStarted: true,
          sessionResetInProgress: false,
          currentGeneration: 7,
        ),
      ).isNull();
    });

    test('declines overlapping refresh while session reset is active', () {
      check(
        nextSsoAuthRefreshGeneration(
          tokenCaptureStarted: false,
          sessionResetInProgress: true,
          currentGeneration: 7,
        ),
      ).isNull();
    });

    test(
      'retries full initialization when cleanup left no controller',
      () async {
        var initializeCalls = 0;
        var reloadCalls = 0;

        await refreshSsoAuthWebView<Object>(
          controller: null,
          initialize: () async => initializeCalls++,
          reload: (_, releaseSessionReset) async {
            reloadCalls++;
            releaseSessionReset();
          },
          setSessionResetInProgress: (_) {},
        );

        check(initializeCalls).equals(1);
        check(reloadCalls).equals(0);
      },
    );

    test('reloads an existing controller without rebuilding it', () async {
      final controller = Object();
      Object? reloadedController;
      var initializeCalls = 0;

      await refreshSsoAuthWebView<Object>(
        controller: controller,
        initialize: () async => initializeCalls++,
        reload: (value, releaseSessionReset) async {
          reloadedController = value;
          releaseSessionReset();
        },
        setSessionResetInProgress: (_) {},
      );

      check(initializeCalls).equals(0);
      check(reloadedController).identicalTo(controller);
    });

    test(
      'keeps token capture fenced through replacement load startup',
      () async {
        final controller = Object();
        final cookiesCleared = Completer<void>();
        final replacementLoadStarted = Completer<void>();
        var resetInProgress = false;
        final observedResetStates = <bool>[];

        final refresh = refreshSsoAuthWebView<Object>(
          controller: controller,
          initialize: () async {},
          setSessionResetInProgress: (value) {
            resetInProgress = value;
            observedResetStates.add(value);
          },
          reload: (_, releaseSessionReset) async {
            check(resetInProgress).isTrue();
            await cookiesCleared.future;
            check(resetInProgress).isTrue();
            replacementLoadStarted.complete();
            releaseSessionReset();
            check(resetInProgress).isFalse();
          },
        );

        check(resetInProgress).isTrue();
        cookiesCleared.complete();
        await replacementLoadStarted.future;
        check(resetInProgress).isFalse();
        await refresh;

        check(resetInProgress).isFalse();
        check(observedResetStates).deepEquals([true, false]);
      },
    );

    test('reload failure releases the token-capture fence', () async {
      var resetInProgress = false;

      await expectLater(
        refreshSsoAuthWebView<Object>(
          controller: Object(),
          initialize: () async {},
          reload: (_, _) async => throw StateError('load failed'),
          setSessionResetInProgress: (value) => resetInProgress = value,
        ),
        throwsStateError,
      );

      check(resetInProgress).isFalse();
    });

    test('reports a failed boundary when cookie clearing fails', () async {
      final ready = await prepareFreshSsoWebViewSession(
        clearCookies: () async => false,
        clearWebsiteData: () async => true,
      );

      check(ready).isFalse();
    });

    test('reports a ready boundary after verified cookie clearing', () async {
      final ready = await prepareFreshSsoWebViewSession(
        clearCookies: () async => true,
        clearWebsiteData: () async => true,
      );

      check(ready).isTrue();
    });

    test(
      'reports a failed boundary when website-data clearing fails',
      () async {
        var websiteDataClearCalls = 0;
        final ready = await prepareFreshSsoWebViewSession(
          clearCookies: () async => true,
          clearWebsiteData: () async {
            websiteDataClearCalls++;
            return false;
          },
        );

        check(ready).isFalse();
        check(websiteDataClearCalls).equals(1);
      },
    );
  });

  group('isTrustedSsoTokenCaptureUrl', () {
    test('allows callback paths on the exact configured origin', () {
      expect(
        isTrustedSsoTokenCaptureUrl(
          pageUrl: 'https://chat.example/api/v1/auths/callback/oidc',
          serverUrl: 'https://CHAT.example:443',
        ),
        isTrue,
      );
    });

    test('rejects same-host HTTPS to HTTP downgrade', () {
      expect(
        isTrustedSsoTokenCaptureUrl(
          pageUrl: 'http://chat.example/auth',
          serverUrl: 'https://chat.example',
        ),
        isFalse,
      );
    });

    test('rejects same-host alternate port', () {
      expect(
        isTrustedSsoTokenCaptureUrl(
          pageUrl: 'https://chat.example:444/auth',
          serverUrl: 'https://chat.example',
        ),
        isFalse,
      );
    });
  });

  group('ssoSessionCookieValue', () {
    test('accepts only the token cookie even when owui-session is present', () {
      check(
        ssoSessionCookieValue({
          'token': 'jwt-abc-123',
          'owui-session': 'legacy-session',
        }),
      ).equals('jwt-abc-123');
      check(
        ssoAcceptedCookieName({
          'token': 'jwt-abc-123',
          'owui-session': 'legacy-session',
        }),
      ).equals('token');
    });

    test('rejects a leftover owui-session cookie (real-device 401 root cause)',
        () {
      // 0.14.2/0.14.3 replaced owui-session with token and reject the legacy
      // cookie as both Cookie and Bearer. Treating it as a fallback stopped
      // the bounded poll on round one before token appeared ~200ms later.
      check(
        ssoSessionCookieValue({
          'owui-session': 'session-abc-123',
          'other': 'value',
        }),
      ).isNull();
      check(ssoAcceptedCookieName({'owui-session': 'session-abc-123'}))
          .isNull();
    });

    test('does not fall back to owui-session when token is empty', () {
      check(
        ssoSessionCookieValue({
          'token': '   ',
          'owui-session': 'legacy-session',
        }),
      ).isNull();
    });

    test('matches token case-insensitively and trims values', () {
      check(ssoSessionCookieValue({'TOKEN': '  jwt-x  '})).equals('jwt-x');
      check(ssoAcceptedCookieName({'TOKEN': '  jwt-x  '})).equals('TOKEN');
      check(
        ssoSessionCookieValue({'OWUI-SESSION': '  session-x  '}),
      ).isNull();
    });

    test('returns null when the cookies are absent or empty', () {
      check(ssoSessionCookieValue({'token': '   '})).isNull();
      check(ssoSessionCookieValue({'owui-session': '   '})).isNull();
      check(ssoSessionCookieValue(const {})).isNull();
    });

    test('filters legacy owui-session out of captured cookies', () {
      final filtered = ssoSessionCookiesWithoutLegacy({
        'token': 'jwt-abc-123',
        'owui-session': 'legacy-session',
        'oauth_session_id': 'oauth-1',
      });
      check(filtered.keys.toList()..sort()).deepEquals([
        'oauth_session_id',
        'token',
      ]);
      check(filtered['token']).equals('jwt-abc-123');
    });
  });

  group('shouldCaptureSsoSessionCookie', () {
    test('captures for 0.14.1 and newer', () {
      check(shouldCaptureSsoSessionCookie('0.14.1')).isTrue();
      check(shouldCaptureSsoSessionCookie('0.14.2')).isTrue();
      check(shouldCaptureSsoSessionCookie('v0.14.2')).isTrue();
    });

    test('does not capture on older servers', () {
      check(shouldCaptureSsoSessionCookie('0.14.0')).isFalse();
      check(shouldCaptureSsoSessionCookie('0.13.6')).isFalse();
    });

    test('fails open on an unknown version', () {
      check(shouldCaptureSsoSessionCookie(null)).isTrue();
      check(shouldCaptureSsoSessionCookie('main')).isTrue();
    });
  });

  group('shouldCapturePlaintextSsoToken', () {
    test('disabled on session-cookie servers where the JWT is httpOnly', () {
      // A stale 0.13-era JWT in document.cookie / localStorage must not race
      // ahead of the httpOnly cookie path on these servers.
      check(shouldCapturePlaintextSsoToken('0.14.1')).isFalse();
      check(shouldCapturePlaintextSsoToken('0.14.2')).isFalse();
      check(shouldCapturePlaintextSsoToken('v0.14.2')).isFalse();
      check(shouldCapturePlaintextSsoToken('1.0.0')).isFalse();
    });

    test('kept on servers known to predate session auth', () {
      check(shouldCapturePlaintextSsoToken('0.14.0')).isTrue();
      check(shouldCapturePlaintextSsoToken('0.13.6')).isTrue();
      check(shouldCapturePlaintextSsoToken('0.14.0-rc1')).isTrue();
    });

    test('fails closed on unknown versions so native cookie capture runs', () {
      for (final version in [null, '', 'main', 'nightly']) {
        check(
          because: '$version',
          shouldCapturePlaintextSsoToken(version),
        ).isFalse();
      }
    });

    test('is the exact complement of session-cookie capture', () {
      for (final version in [
        null,
        '',
        'main',
        '0.13.6',
        '0.14.0',
        '0.14.1',
        '0.14.2',
        'v0.14.2',
        '1.0.0',
      ]) {
        check(
          because: '$version',
          shouldCapturePlaintextSsoToken(version),
        ).equals(!shouldCaptureSsoSessionCookie(version));
      }
    });
  });

  group('ssoCookieDiagnostics', () {
    test('lists cookie names sorted and reports the session shape only', () {
      const jwt =
          'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyLTEyMzQ1Njc4OTAifQ.signature';
      final diagnostics = ssoCookieDiagnostics({
        'token': jwt,
        'oauth_session_id': 'abc',
        'oauth_id_token': 'def',
      });

      check(diagnostics['cookieCount']).equals(3);
      check(diagnostics['cookieNames'] as List<String>).deepEquals([
        'oauth_id_token',
        'oauth_session_id',
        'token',
      ]);
      check(diagnostics['acceptedCookieName']).equals('token');
      check(diagnostics['hasSessionCookie']).isTrue();
      check(diagnostics['sessionValueLength']).equals(jwt.length);
      check(diagnostics['sessionValuePrefix']).equals('eyJ');
    });

    test('never puts the token value itself into the diagnostics', () {
      const secret = 'eyJhbGciOiJIUzI1NiJ9.PAYLOAD.SIGNATURE_VALUE';
      final diagnostics = ssoCookieDiagnostics({'token': secret});
      final serialized = diagnostics.toString();

      check(serialized.contains(secret)).isFalse();
      check(serialized.contains('PAYLOAD')).isFalse();
      check(serialized.contains('SIGNATURE_VALUE')).isFalse();
    });

    test('reports no session when only unrelated cookies were captured', () {
      final diagnostics = ssoCookieDiagnostics({
        'oauth_session_id': 'abc',
        'NIRVANA': 'xyz',
      });

      check(diagnostics['hasSessionCookie']).isFalse();
      check(diagnostics['acceptedCookieName']).isNull();
      check(diagnostics['sessionValueLength']).equals(0);
      check(diagnostics['sessionValuePrefix']).equals('');
    });

    test('reports no accepted cookie for a leftover owui-session', () {
      final diagnostics = ssoCookieDiagnostics({
        'owui-session': 'eyJhbGciOiJIUzI1NiJ9.legacy.SIGNATURE',
      });

      check(diagnostics['cookieNames'] as List<String>).deepEquals([
        'owui-session',
      ]);
      check(diagnostics['acceptedCookieName']).isNull();
      check(diagnostics['hasSessionCookie']).isFalse();
      check(diagnostics['sessionValueLength']).equals(0);
      check(diagnostics.toString().contains('SIGNATURE')).isFalse();
    });

    test('empty capture reports zero cookies', () {
      final diagnostics = ssoCookieDiagnostics(const {});

      check(diagnostics['cookieCount']).equals(0);
      check(diagnostics['acceptedCookieName']).isNull();
      check(diagnostics['hasSessionCookie']).isFalse();
    });
  });

  group('ssoSessionValidationDiagnostics', () {
    const secret =
        'eyJhbGciOiJIUzI1NiJ9.SECRET_PAYLOAD.SIGNATURE_VALUE_FOR_TEST';
    const cookies = {
      'token': secret,
      'oauth_session_id': 'session-value',
    };

    test('reports validation transport facts without leaking the token', () {
      final diagnostics = ssoSessionValidationDiagnostics(
        cookies: cookies,
        sessionToken: secret,
        cookieHeaderPresent: true,
        captureStage: 'validation-failed',
        statusCode: 401,
        errorType: 'DioException',
      );
      final serialized = diagnostics.toString();

      check(diagnostics['cookieCount']).equals(2);
      check(diagnostics['cookieNames'] as List<String>).deepEquals([
        'oauth_session_id',
        'token',
      ]);
      check(diagnostics['acceptedCookieName']).equals('token');
      check(diagnostics['hasSessionCookie']).isTrue();
      check(diagnostics['sessionValueLength']).equals(secret.length);
      check(diagnostics['sessionValuePrefix']).equals('eyJ');
      check(diagnostics['cookieHeaderPresent']).isTrue();
      check(diagnostics['sessionTokenLength']).equals(secret.length);
      check(diagnostics['captureStage']).equals('validation-failed');
      check(diagnostics['statusCode']).equals(401);
      check(diagnostics['errorType']).equals('DioException');
      check(serialized.contains(secret)).isFalse();
      check(serialized.contains('SECRET_PAYLOAD')).isFalse();
      check(serialized.contains('SIGNATURE_VALUE_FOR_TEST')).isFalse();
      check(serialized.contains('session-value')).isFalse();
    });

    test('formats stable copyable lines that stay redacted', () {
      final diagnostics = ssoSessionValidationDiagnostics(
        cookies: cookies,
        sessionToken: secret,
        cookieHeaderPresent: false,
        captureStage: 'cookie-missing',
      );
      final text = formatSsoSessionDiagnostics(diagnostics);

      check(text).contains('captureStage: cookie-missing');
      check(text).contains('cookieHeaderPresent: false');
      check(text).contains('cookieNames: oauth_session_id, token');
      check(text).contains('acceptedCookieName: token');
      check(text).contains('statusCode: null');
      check(text.contains(secret)).isFalse();
      check(text.contains('SECRET_PAYLOAD')).isFalse();
      check(text.contains('session-value')).isFalse();
    });
  });

  group('ssoSessionCookiePollAttempts', () {
    test('allows at least one read and scales with the budget', () {
      check(
        ssoSessionCookiePollAttempts(
          timeout: const Duration(milliseconds: 1000),
          interval: const Duration(milliseconds: 250),
        ),
      ).equals(4);
      check(
        ssoSessionCookiePollAttempts(
          timeout: const Duration(milliseconds: 100),
          interval: const Duration(milliseconds: 250),
        ),
      ).equals(1);
    });
  });

  group('pollSsoSessionCookie', () {
    const jwt = 'eyJhbGciOiJIUzI1NiJ9.payload.signature';

    Future<void> noDelay(Duration _) async {}

    test('returns as soon as the session cookie appears', () async {
      var reads = 0;
      final result = await pollSsoSessionCookie(
        readCookies: () async {
          reads++;
          // The cookie store has no token on the first read (the OIDC
          // Set-Cookie has not committed yet) and has it on the second.
          return reads < 2
              ? const {'oauth_session_id': 'abc'}
              : {'token': jwt, 'oauth_session_id': 'abc'};
        },
        ownsCapture: () async => true,
        delay: noDelay,
        now: DateTime.now,
        maxAttempts: 4,
      );

      check(result.found).isTrue();
      check(result.superseded).isFalse();
      check(result.cookies['token']).equals(jwt);
      check(reads).equals(2);
    });

    test('keeps polling past a leftover owui-session until token appears',
        () async {
      var reads = 0;
      final result = await pollSsoSessionCookie(
        readCookies: () async {
          reads++;
          // A stale 835-char owui-session is present on the first two reads;
          // the fresh token cookie is committed by the OIDC exchange later.
          return reads < 3
              ? {'owui-session': 'eyJhbGciOiJIUzI1NiJ9.legacy.SIGNATURE'}
              : {
                  'owui-session': 'eyJhbGciOiJIUzI1NiJ9.legacy.SIGNATURE',
                  'token': jwt,
                };
        },
        ownsCapture: () async => true,
        delay: noDelay,
        now: DateTime.now,
        maxAttempts: 4,
      );

      check(result.found).isTrue();
      check(result.cookies['token']).equals(jwt);
      check(reads).equals(3);
    });

    test('waits for a different token when isExpectedToken is set', () async {
      var reads = 0;
      final result = await pollSsoSessionCookie(
        readCookies: () async {
          reads++;
          return {'token': reads < 3 ? 'stale-token' : 'fresh-token'};
        },
        ownsCapture: () async => true,
        delay: noDelay,
        now: DateTime.now,
        maxAttempts: 4,
        isExpectedToken: (value) => value != 'stale-token',
      );

      check(result.found).isTrue();
      check(result.cookies['token']).equals('fresh-token');
      check(reads).equals(3);
    });

    test('stops at the attempt budget when the cookie never appears', () async {
      var reads = 0;
      final delays = <Duration>[];
      final result = await pollSsoSessionCookie(
        readCookies: () async {
          reads++;
          return const {'oauth_session_id': 'abc'};
        },
        ownsCapture: () async => true,
        delay: (duration) async => delays.add(duration),
        now: DateTime.now,
        maxAttempts: 3,
        interval: const Duration(milliseconds: 250),
      );

      check(result.found).isFalse();
      check(result.superseded).isFalse();
      check(result.cookies['oauth_session_id']).equals('abc');
      check(reads).equals(3);
      // No delay after the final read.
      check(delays.length).equals(2);
      check(delays.every((d) => d == const Duration(milliseconds: 250)))
          .isTrue();
    });

    test('aborts when the capture is superseded mid-poll', () async {
      var owns = true;
      var reads = 0;
      final result = await pollSsoSessionCookie(
        readCookies: () async {
          reads++;
          // A new page load invalidates the capture after the first read.
          owns = false;
          return const {'oauth_session_id': 'abc'};
        },
        ownsCapture: () async => owns,
        delay: noDelay,
        now: DateTime.now,
        maxAttempts: 4,
      );

      check(result.found).isFalse();
      check(result.superseded).isTrue();
      check(reads).equals(1);
      check(result.cookies['oauth_session_id']).equals('abc');
    });

    test('honours the timeout even with a generous attempt budget', () async {
      // A clock that jumps past the timeout mid-iteration makes the loop stop
      // before burning all attempts, even though the budget allows 20 reads.
      var ticks = 0;
      final now = () {
        ticks++;
        return DateTime(2026, 1, 1).add(
          Duration(milliseconds: ticks > 2 ? 5000 : 0),
        );
      };
      var reads = 0;
      final result = await pollSsoSessionCookie(
        readCookies: () async {
          reads++;
          return const {'oauth_session_id': 'abc'};
        },
        ownsCapture: () async => true,
        delay: noDelay,
        now: now,
        maxAttempts: 20,
        timeout: const Duration(milliseconds: 4000),
      );

      check(result.found).isFalse();
      check(result.superseded).isFalse();
      // Far fewer than 20 reads: the timeout cut the poll short.
      check(reads < 20).isTrue();
    });
  });

  group('shouldRetrySsoSessionValidation', () {
    DioException status(int code) => DioException(
          requestOptions: RequestOptions(path: '/api/v1/auths/'),
          response: Response(
            requestOptions: RequestOptions(path: '/api/v1/auths/'),
            statusCode: code,
          ),
          type: DioExceptionType.badResponse,
        );

    test('allows one bounded retry on a 401 validation response', () {
      check(shouldRetrySsoSessionValidation(status(401), retryUsed: false))
          .isTrue();
      check(shouldRetrySsoSessionValidation(status(401), retryUsed: true))
          .isFalse();
    });

    test('does not retry non-401 or non-Dio failures', () {
      check(shouldRetrySsoSessionValidation(status(500), retryUsed: false))
          .isFalse();
      check(shouldRetrySsoSessionValidation(null, retryUsed: false)).isFalse();
      check(
        shouldRetrySsoSessionValidation(
          const FormatException('bad token'),
          retryUsed: false,
        ),
      ).isFalse();
    });
  });

  group('ssoServerVersion', () {
    const config = ServerConfig(id: 'srv-1', name: 'n', url: 'https://x');

    test('accepts a backend config tagged with the same server', () {
      check(
        ssoServerVersion(
          config,
          const BackendConfig(serverId: 'srv-1', version: '0.14.2'),
        ),
      ).equals('0.14.2');
    });

    test('rejects a backend config tagged with another server', () {
      check(
        ssoServerVersion(
          config,
          const BackendConfig(serverId: 'srv-2', version: '0.9.0'),
        ),
      ).isNull();
    });

    test('rejects an untagged backend config', () {
      check(
        ssoServerVersion(config, const BackendConfig(version: '0.14.2')),
      ).isNull();
    });
  });

  group('isExpectedSsoRefreshLoadStart', () {
    test('accepts the expected replacement path on the exact origin', () {
      check(
        isExpectedSsoRefreshLoadStart(
          startedUrl: 'https://chat.example/auth?fresh=1',
          expectedUrl: 'https://CHAT.example:443/auth',
        ),
      ).isTrue();
    });

    test('rejects an outgoing page callback during session clearing', () {
      check(
        isExpectedSsoRefreshLoadStart(
          startedUrl: 'https://chat.example/chat/old',
          expectedUrl: 'https://chat.example/auth',
        ),
      ).isFalse();
    });
  });
}
