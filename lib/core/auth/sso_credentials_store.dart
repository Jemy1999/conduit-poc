import 'dart:convert';

import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:meta/meta.dart';

/// Saved SSO identity-provider credentials for one server.
///
/// Used only to fill the IdP's login form in the in-app WebView so a returning
/// user is not asked to retype the account and password. Never placed in logs
/// or diagnostics.
@visibleForTesting
final class SsoCredentials {
  const SsoCredentials({required this.email, required this.password});

  final String email;
  final String password;

  bool get isEmpty => email.trim().isEmpty || password.isEmpty;

  factory SsoCredentials.fromJson(Map<String, dynamic> json) => SsoCredentials(
    email: json['email'] is String ? json['email'] as String : '',
    password: json['password'] is String ? json['password'] as String : '',
  );

  Map<String, String> toJson() => {'email': email, 'password': password};

  @override
  String toString() =>
      'SsoCredentials(email: <redacted>, password: <redacted>)';
}

/// Stable storage key for one server's saved SSO credentials.
@visibleForTesting
String ssoCredentialsKeyFor(String serverId, String? serverUrl) {
  final id = serverId.trim();
  if (id.isNotEmpty) return 'sso_credentials_v1:$id';
  final url = (serverUrl ?? '').trim();
  if (url.isNotEmpty) return 'sso_credentials_v1:url:$url';
  return 'sso_credentials_v1:unsaved';
}

/// Persists [SsoCredentials] in the host's credential-grade key-value store.
class SsoCredentialsStore {
  SsoCredentialsStore(this._storage);

  final SecureKeyValueStore _storage;

  Future<SsoCredentials?> load(String key) async {
    try {
      final raw = await _storage.read(key: key);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final credentials = SsoCredentials.fromJson(decoded);
      return credentials.isEmpty ? null : credentials;
    } catch (error) {
      DebugLogger.warning(
        'sso-credentials-load-failed: $error',
        scope: 'auth/sso',
      );
      return null;
    }
  }

  Future<void> save(String key, SsoCredentials credentials) async {
    if (credentials.isEmpty) return;
    try {
      await _storage.write(key: key, value: jsonEncode(credentials.toJson()));
    } catch (error) {
      DebugLogger.warning(
        'sso-credentials-save-failed: $error',
        scope: 'auth/sso',
      );
    }
  }

  Future<void> clear(String key) async {
    try {
      await _storage.delete(key: key);
    } catch (error) {
      DebugLogger.warning(
        'sso-credentials-clear-failed: $error',
        scope: 'auth/sso',
      );
    }
  }
}
