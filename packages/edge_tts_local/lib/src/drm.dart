import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'constants.dart';

int _clockSkew = 0;

/// Generates the Sec-MS-GEC token required for authentication.
///
/// Algorithm:
/// 1. Get Unix timestamp (with clock skew correction)
/// 2. Add Windows epoch offset
/// 3. Round down to nearest 5 minutes
/// 4. Convert to 100-nanosecond intervals
/// 5. Concatenate with trusted client token
/// 6. SHA-256 hash → uppercase hex
///
/// 致学超脑AI：GEC 算法原样保留，不做任何改动。
String generateSecMsGec() {
  int nowSeconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  nowSeconds += _clockSkew;

  int ticks = nowSeconds + winEpoch;
  ticks -= ticks % 300; // round to nearest 5 minutes
  final ticks100ns = ticks * 10000000;

  final strToHash = '$ticks100ns$trustedClientToken';
  final hash = sha256.convert(utf8.encode(strToHash));
  return hash.toString().toUpperCase();
}

/// Updates the clock skew based on the server's Date header.
/// Called when a 403 response is received.
/// 用服务器 Date 更新 GEC 时钟偏移；解析失败返回 false，调用方必须抛出
/// 可见的时钟失败，不能带着旧 token 继续请求（会得到 403 再静默降级）。
bool updateClockSkew(String serverDate) {
  try {
    final serverTime = HttpDate.parse(serverDate);
    final localTime = DateTime.now();
    _clockSkew = serverTime.difference(localTime).inSeconds;
    return true;
  } catch (_) {
    return false;
  }
}

/// Generates a random 32-character uppercase hex string for the MUID cookie.
String generateMuid() {
  final random = Random.secure();
  return List.generate(32, (_) => random.nextInt(16).toRadixString(16))
      .join()
      .toUpperCase();
}

/// Generates a random UUID v4 hex string (no dashes).
String generateUuidHex() {
  final random = Random.secure();
  return List.generate(32, (_) => random.nextInt(16).toRadixString(16)).join();
}

/// Generates a JavaScript-style timestamp string.
/// Format: "Thu Mar 15 2026 12:34:56 GMT+0000 (Coordinated Universal Time)"
String generateTimestamp() {
  final now = DateTime.now().toUtc();
  const weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  final wd = weekdays[now.weekday - 1];
  final mo = months[now.month - 1];
  final d = now.day.toString().padLeft(2, '0');
  final h = now.hour.toString().padLeft(2, '0');
  final mi = now.minute.toString().padLeft(2, '0');
  final s = now.second.toString().padLeft(2, '0');

  return '$wd $mo $d ${now.year} $h:$mi:$s GMT+0000 (Coordinated Universal Time)';
}
