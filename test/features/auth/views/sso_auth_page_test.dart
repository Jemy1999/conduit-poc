import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/auth/views/sso_auth_page.dart';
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
    test('prefers the primary token cookie over the legacy fallback', () {
      check(
        ssoSessionCookieValue({
          'token': 'jwt-abc-123',
          'owui-session': 'legacy-session',
        }),
      ).equals('jwt-abc-123');
    });

    test('falls back to the legacy owui-session cookie', () {
      check(
        ssoSessionCookieValue({
          'owui-session': 'session-abc-123',
          'other': 'value',
        }),
      ).equals('session-abc-123');
    });

    test('falls back when the primary token cookie is empty', () {
      check(
        ssoSessionCookieValue({
          'token': '   ',
          'owui-session': 'legacy-session',
        }),
      ).equals('legacy-session');
    });

    test('matches cookie names case-insensitively and trims values', () {
      check(ssoSessionCookieValue({'TOKEN': '  jwt-x  '})).equals('jwt-x');
      check(
        ssoSessionCookieValue({'OWUI-SESSION': '  session-x  '}),
      ).equals('session-x');
    });

    test('returns null when the cookies are absent or empty', () {
      check(ssoSessionCookieValue({'token': '   '})).isNull();
      check(ssoSessionCookieValue({'owui-session': '   '})).isNull();
      check(ssoSessionCookieValue(const {})).isNull();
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
    test('disabled on session-cookie servers where Bearer gets a 401', () {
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

    test('fails closed on unknown versions so no Bearer is sent', () {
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
