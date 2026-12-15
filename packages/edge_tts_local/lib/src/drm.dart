import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'constants.dart';

/// Sec-MS-GEC v2 token 实现，逐函数移植自 edge-tts 7.4.2 的 `drm.py`。
///
/// 背景：微软把 Sec-MS-GEC 从 v1（单个标准 SHA-256，`1-` 前缀）升级到 v2
/// （魔改 SHA-256 + CS64 组合，`2-` 前缀，格式 `<16 hex>-<64 hex>`）。
/// 这里的 `_sha256Digest` 是**魔改版** SHA-256（含 `_sha256Adjustment` /
/// `_sha256Sigma0Adjustment` 等常数），与 `package:crypto` 的标准 SHA-256
/// **不同**，务必逐字节照搬，不能用标准实现替代，否则 token 算错导致 403。
///
/// 所有 32 位字用 Dart `int`（64 位）承载并始终 `& _u32Mask` 归一；
/// 需要逻辑右移处一律使用 `>>>`（Dart 的无符号右移），对应 Python 对正
/// 大整数的 `>>`。`rotE = e * 0x100000001` 利用 64 位乘法在取低 32 位时
/// 等价于 32 位循环右移，位模式在 Dart 的有符号 64 位 int 中完整保留。

// ---------------------------------------------------------------------------
// FIPS 180-4 常量表（照搬 edge-tts 7.4.2 drm.py，逐值一致）
// ---------------------------------------------------------------------------
const List<int> _sha256Initial = <int>[
  0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A,
  0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19,
];

const List<int> _sha256State = <int>[
  0xFD9FBEA2, 0x91243CE7, 0xBE499094, 0xCD2E1E0A,
  0x6C006F49, 0x04BD35AB, 0xFEB0A7E4, 0x03EFFBD2,
];

const List<int> _sha256Schedule = <int>[
  0xEB24BF9E, 0x1558691F, 0xA0C09EE2, 0x0CFA32BA,
  0xA622EE8C, 0xD1DD9491, 0xC0DD25A0, 0xF9E70AB6,
  0xF0C31573, 0x7058CE4E, 0x7188E606, 0x00E5AB33,
  0xD258B060, 0x72766564,
];

const List<int> _sha256RoundConstants = <int>[
  0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5,
  0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
  0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3,
  0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
  0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC,
  0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
  0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7,
  0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
  0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13,
  0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
  0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3,
  0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
  0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5,
  0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
  0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208,
  0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2,
];

/// `_SHA256_ROUND_CONSTANTS[:14] + [_SHA256_ADJUSTMENT] + _SHA256_ROUND_CONSTANTS[15:]`
/// 注意第 14 项是魔改值 0xC9DC06A7（原为 0x9BDC06A7）。
const List<int> _sha256BlockConstants = <int>[
  0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5,
  0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
  0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3,
  0x72BE5D74, 0x80DEB1FE, 0xC9DC06A7, 0xC19BF174,
  0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC,
  0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
  0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7,
  0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
  0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13,
  0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
  0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3,
  0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
  0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5,
  0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
  0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208,
  0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2,
];

const int _sha256Adjustment = 0xC9DC06A7;
const int _sha256Sigma0Adjustment = 0x059C0B80;
const int _sha256Sigma1Adjustment = 0x000B92C0;

// CS64 常量表（照搬 edge-tts 7.4.2 drm.py）
const List<List<int>> _cs64Coefficients = <List<int>>[
  <int>[0xE82E91B1, 0xB32700D0],
  <int>[0x44DE24C6, 0x88DFF51D],
  <int>[0x3BEB65BC, 0x29514038],
  <int>[0xC89C5933, 0xB328CBDF],
  <int>[0x8D1EC211, 0xD405B4D5],
  <int>[0x314EF5D5, 0x26E55F3C],
  <int>[0xE92491B1, 0x607801C6],
  <int>[0xF0A5B9D5, 0x82B2C1FB],
  <int>[0x06064CF3, 0xFA51A3DA],
  <int>[0xDA79FA60, 0x207CC464],
  <int>[0xBED20560, 0x3C3C74F3],
  <int>[0x89F9C9F8, 0xD2D14B61],
  <int>[0x35FA38C6, 0xBB04A2C1],
  <int>[0xCB49E3C6, 0xC5626167],
];
const int _cs64Factor = 0x82893933;
const int _cs64Adjustment0 = 0xF2F90B1A;
const int _cs64Adjustment1 = 0x0B1A0000;
const int _u32Mask = 0xFFFFFFFF;

int _clockSkew = 0;

// ---------------------------------------------------------------------------
// 位运算辅助（对应 drm.py 中 _rol16 到 _token_hash 之前的全部函数）
// ---------------------------------------------------------------------------

/// 32 位值循环左移 16 位。
int _rol16(int value) {
  value &= _u32Mask;
  return ((value << 16) | (value >>> 16)) & _u32Mask;
}

/// 把字节流切成小端 32 位字；不足 4 字节补零，并保证字数为偶数。
List<int> _wordsLe4Even(List<int> data) {
  final padded = <int>[...data];
  padded.addAll(List<int>.filled((-data.length) % 4, 0));
  if (padded.isEmpty) return <int>[];
  final words = <int>[];
  for (int i = 0; i < padded.length; i += 4) {
    words.add(padded[i] |
        (padded[i + 1] << 8) |
        (padded[i + 2] << 16) |
        (padded[i + 3] << 24));
  }
  if (words.length.isOdd) words.add(0);
  return words;
}

/// SHA-256 小 sigma 0（组合旋转后一次性截断，与 Python `_sigma0` 一致）。
int _sigma0(int value) {
  return ((value >>> 7) ^
          (value << 25) ^
          (value >>> 18) ^
          (value << 14) ^
          (value >>> 3)) &
      _u32Mask;
}

/// SHA-256 小 sigma 1（组合旋转后一次性截断，与 Python `_sigma1` 一致）。
int _sigma1(int value) {
  return ((value >>> 17) ^
          (value << 15) ^
          (value >>> 19) ^
          (value << 13) ^
          (value >>> 10)) &
      _u32Mask;
}

/// 大端字节序列转无符号整数（用于 `int.from_bytes(..., "big")`）。
int _bigEndianUint(List<int> bytes) {
  int value = 0;
  for (final byte in bytes) {
    value = (value << 8) | byte;
  }
  return value;
}

/// 无符号 32 位整数转小端 4 字节（对应 `struct.pack("<I", w)`）。
List<int> _leUint32Bytes(int word) {
  return <int>[
    word & 0xFF,
    (word >>> 8) & 0xFF,
    (word >>> 16) & 0xFF,
    (word >>> 24) & 0xFF,
  ];
}

/// 无符号 32 位整数转大端 4 字节（对应 `struct.pack(">I", w)`）。
List<int> _beUint32Bytes(int word) {
  return <int>[
    (word >>> 24) & 0xFF,
    (word >>> 16) & 0xFF,
    (word >>> 8) & 0xFF,
    word & 0xFF,
  ];
}

/// 字节序列转大写十六进制（对应 `bytes.hex().upper()`）。
String _bytesToHexUpper(List<int> bytes) {
  const hexDigits = '0123456789ABCDEF';
  final buffer = StringBuffer();
  for (final byte in bytes) {
    buffer.write(hexDigits[(byte >>> 4) & 0xF]);
    buffer.write(hexDigits[byte & 0xF]);
  }
  return buffer.toString();
}

/// 扩展 SHA-256 消息表（对应 `_expand_sha256_schedule`）。
///
/// sigma 的中间值保留高位，直到最终求和时才 `& mask`（与 Python 逐字一致）。
void _expandSha256Schedule(List<int> words, [int firstWord = 16]) {
  final int mask = _u32Mask;
  for (int index = firstWord; index < 64; index++) {
    final int x = words[index - 2];
    final int y = words[index - 15];
    final int sigma1 = (x >>> 17) ^
        (x << 15) ^
        (x >>> 19) ^
        (x << 13) ^
        (x >>> 10);
    final int sigma0 = (y >>> 7) ^
        (y << 25) ^
        (y >>> 18) ^
        (y << 14) ^
        (y >>> 3);
    words.add((sigma1 + words[index - 7] + sigma0 + words[index - 16]) & mask);
  }
}

/// 运行 SHA-256 轮函数（对应 `_sha256_rounds`）。
///
/// 两段循环与 Python 逐字对应：
/// - 第一段处理 `firstRound..aligned`，逐轮用 tuple 赋值轮换寄存器；
/// - 第二段每 8 轮为一组，通过轮换表达式角色避免搬动 8 个寄存器。
List<int> _sha256Rounds(List<int> state, List<int> words,
    [int firstRound = 0]) {
  int a = state[0], b = state[1], c = state[2], d = state[3];
  int e = state[4], f = state[5], g = state[6], h = state[7];
  final int mask = _u32Mask;
  final List<int> constants = firstRound == 14
      ? _sha256BlockConstants
      : _sha256RoundConstants;
  int aligned = ((firstRound + 7) ~/ 8) * 8;
  if (aligned > 64) aligned = 64;

  // 第一段（first_round..aligned）：每轮 tuple 赋值，先保存旧值。
  for (int index = firstRound; index < aligned; index++) {
    final int rotE = e * 0x100000001;
    final int rotA = a * 0x100000001;
    final int t1 = h +
        ((rotE >>> 6) ^ (rotE >>> 11) ^ (rotE >>> 25)) +
        (g ^ (e & (f ^ g))) +
        constants[index] +
        words[index];
    final int t2 = ((rotA >>> 2) ^ (rotA >>> 13) ^ (rotA >>> 22)) +
        ((a & b) | (c & (a | b)));
    final int oldA = a, oldB = b, oldC = c, oldD = d, oldE = e, oldF = f, oldG = g;
    a = (t1 + t2) & mask;
    b = oldA;
    c = oldB;
    d = oldC;
    e = (oldD + t1) & mask;
    f = oldE;
    g = oldF;
    h = oldG;
  }

  // 第二段（aligned..63）：每 8 轮一组，寄存器角色轮换。
  for (int index = aligned; index < 64; index += 8) {
    int rotE = e * 0x100000001;
    int rotA = a * 0x100000001;
    int t1 = h +
        ((rotE >>> 6) ^ (rotE >>> 11) ^ (rotE >>> 25)) +
        (g ^ (e & (f ^ g))) +
        constants[index] +
        words[index];
    d = (d + t1) & mask;
    h = (t1 +
            ((rotA >>> 2) ^ (rotA >>> 13) ^ (rotA >>> 22)) +
            ((a & b) | (c & (a | b)))) &
        mask;

    rotE = d * 0x100000001;
    rotA = h * 0x100000001;
    t1 = g +
        ((rotE >>> 6) ^ (rotE >>> 11) ^ (rotE >>> 25)) +
        (f ^ (d & (e ^ f))) +
        constants[index + 1] +
        words[index + 1];
    c = (c + t1) & mask;
    g = (t1 +
            ((rotA >>> 2) ^ (rotA >>> 13) ^ (rotA >>> 22)) +
            ((h & a) | (b & (h | a)))) &
        mask;

    rotE = c * 0x100000001;
    rotA = g * 0x100000001;
    t1 = f +
        ((rotE >>> 6) ^ (rotE >>> 11) ^ (rotE >>> 25)) +
        (e ^ (c & (d ^ e))) +
        constants[index + 2] +
        words[index + 2];
    b = (b + t1) & mask;
    f = (t1 +
            ((rotA >>> 2) ^ (rotA >>> 13) ^ (rotA >>> 22)) +
            ((g & h) | (a & (g | h)))) &
        mask;

    rotE = b * 0x100000001;
    rotA = f * 0x100000001;
    t1 = e +
        ((rotE >>> 6) ^ (rotE >>> 11) ^ (rotE >>> 25)) +
        (d ^ (b & (c ^ d))) +
        constants[index + 3] +
        words[index + 3];
    a = (a + t1) & mask;
    e = (t1 +
            ((rotA >>> 2) ^ (rotA >>> 13) ^ (rotA >>> 22)) +
            ((f & g) | (h & (f | g)))) &
        mask;

    rotE = a * 0x100000001;
    rotA = e * 0x100000001;
    t1 = d +
        ((rotE >>> 6) ^ (rotE >>> 11) ^ (rotE >>> 25)) +
        (c ^ (a & (b ^ c))) +
        constants[index + 4] +
        words[index + 4];
    h = (h + t1) & mask;
    d = (t1 +
            ((rotA >>> 2) ^ (rotA >>> 13) ^ (rotA >>> 22)) +
            ((e & f) | (g & (e | f)))) &
        mask;

    rotE = h * 0x100000001;
    rotA = d * 0x100000001;
    t1 = c +
        ((rotE >>> 6) ^ (rotE >>> 11) ^ (rotE >>> 25)) +
        (b ^ (h & (a ^ b))) +
        constants[index + 5] +
        words[index + 5];
    g = (g + t1) & mask;
    c = (t1 +
            ((rotA >>> 2) ^ (rotA >>> 13) ^ (rotA >>> 22)) +
            ((d & e) | (f & (d | e)))) &
        mask;

    rotE = g * 0x100000001;
    rotA = c * 0x100000001;
    t1 = b +
        ((rotE >>> 6) ^ (rotE >>> 11) ^ (rotE >>> 25)) +
        (a ^ (g & (h ^ a))) +
        constants[index + 6] +
        words[index + 6];
    f = (f + t1) & mask;
    b = (t1 +
            ((rotA >>> 2) ^ (rotA >>> 13) ^ (rotA >>> 22)) +
            ((c & d) | (e & (c | d)))) &
        mask;

    rotE = f * 0x100000001;
    rotA = b * 0x100000001;
    t1 = a +
        ((rotE >>> 6) ^ (rotE >>> 11) ^ (rotE >>> 25)) +
        (h ^ (f & (g ^ h))) +
        constants[index + 7] +
        words[index + 7];
    e = (e + t1) & mask;
    a = (t1 +
            ((rotA >>> 2) ^ (rotA >>> 13) ^ (rotA >>> 22)) +
            ((b & c) | (d & (b | c)))) &
        mask;
  }
  return <int>[a, b, c, d, e, f, g, h];
}

/// 计算 token 数据的魔改 SHA-256 初始状态（对应 `_sha256_init`）。
List<int> _sha256Init(List<int> data) {
  final int mask = _u32Mask;
  final words = <int>[
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    _bigEndianUint(data.sublist(0, 3)),
    _bigEndianUint(data.sublist(3, 7)),
  ];
  for (int index = 16; index < 30; index++) {
    int value = _sha256Schedule[index - 16];
    if (index - 2 >= 14) {
      value += index == 16
          ? (_sigma1(words[index - 2]) ^ _sha256Sigma1Adjustment)
          : _sigma1(words[index - 2]);
    }
    if (index - 7 >= 14) {
      value += words[index - 7];
    }
    if (index - 15 >= 14) {
      value += index == 29
          ? (_sigma0(words[index - 15]) ^ _sha256Sigma0Adjustment)
          : _sigma0(words[index - 15]);
    }
    words.add(value & mask);
  }
  words.add((_sigma1(words[28]) +
      words[23] +
      _sigma0(words[15]) +
      words[14] +
      _sha256Adjustment -
      _sha256RoundConstants[14]) & mask);
  _expandSha256Schedule(words, 31);
  final working = _sha256Rounds(_sha256State, words, 14);
  return List<int>.generate(
      8, (i) => (_sha256Initial[i] + working[i]) & mask);
}

/// 计算 token 数据的魔改 SHA-256 摘要（对应 `_sha256_digest`）。
///
/// 返回 32 字节（8 个大端 32 位字），不能用 `package:crypto` 的标准 SHA-256。
List<int> _sha256Digest(List<int> data) {
  if (data.length < 7) {
    throw ArgumentError('Token salt must contain at least seven bytes');
  }
  final int mask = _u32Mask;
  final int length = 57 + data.length;
  final padded = <int>[...data.sublist(7), 0x80];
  padded.addAll(List<int>.filled((55 - length) % 64, 0));
  final int bitLength = length * 8;
  for (int shift = 56; shift >= 0; shift -= 8) {
    padded.add((bitLength >>> shift) & 0xFF);
  }
  List<int> state = _sha256Init(data.sublist(0, 7));
  for (int offset = 0; offset < padded.length; offset += 64) {
    final words = <int>[];
    for (int i = 0; i < 16; i++) {
      final int base = offset + i * 4;
      words.add(_bigEndianUint(padded.sublist(base, base + 4)));
    }
    _expandSha256Schedule(words);
    final working = _sha256Rounds(state, words);
    state = List<int>.generate(8, (i) => (state[i] + working[i]) & mask);
  }
  final result = <int>[];
  for (final word in state) {
    result.addAll(_beUint32Bytes(word));
  }
  return result;
}

/// 计算 CS64 摘要的两个 32 位字（对应 `_cs64_digest`）。
List<int> _cs64Digest(List<int> data, List<int> digest) {
  final int mask = _u32Mask;
  int keyA = digest[0] |
      (digest[1] << 8) |
      (digest[2] << 16) |
      (digest[3] << 24);
  int keyB = digest[4] |
      (digest[5] << 8) |
      (digest[6] << 16) |
      (digest[7] << 24);
  keyA |= 1;
  keyB |= 1;
  final int factorA = (keyA * _cs64Factor) & mask;
  final int factorB = (keyB * _cs64Factor) & mask;

  final terms = <int>[];
  final offsets = <int>[];
  for (int index = 0; index < _cs64Coefficients.length; index++) {
    final coefficient = _cs64Coefficients[index];
    terms.add((coefficient[0] * (index.isEven ? factorA : factorB)) & mask);
    offsets.add(coefficient[1]);
  }
  final words = _wordsLe4Even(<int>[0, ...data]);
  for (int index = 0; index < words.length; index++) {
    final int word = words[index];
    int term = word * (index.isEven ? keyA : keyB);
    int offset = _rol16(word) * (index.isEven ? 0xEF0569FB : 0xC31713DB);
    if (index == 0) {
      term += _cs64Adjustment0 * factorA;
      offset += _cs64Adjustment1;
    }
    terms.add(term & mask);
    offsets.add(offset & mask);
  }

  int swapAcc = 0;
  int swapLast = 0;
  int state = 0;
  int acc = 0;
  for (int index = 0; index < terms.length; index += 2) {
    final int x = terms[index];
    final int y = terms[index + 1];
    int t = _rol16((offsets[index] + x) & mask);
    int q = (t * 0x76F50F34) & mask;
    swapAcc += (_rol16(q) * 0xC3EFEA97 + q) & mask;
    t = _rol16((offsets[index + 1] + y) & mask);
    q = (t * 0x1881CE3C) & mask;
    swapLast = (_rol16(q) * 0x35BD1EC9 + q) & mask;
    swapAcc = (swapAcc + swapLast) & mask;

    state = (state * keyA + x) & mask;
    state = (_rol16(state) * 0xCF98B111) & mask;
    state = (_rol16(state) * 0x87085B9F) & mask;
    state = (_rol16(state) * 0x12CEB96D) & mask;
    state = (_rol16(state) * 0x257E1D83) & mask;
    acc += state;
    t = (state * keyB + y) & mask;
    t = (_rol16(t) * 0xA27416F5) & mask;
    t = (_rol16(t) * 0xD38396FF) & mask;
    state = (_rol16((_rol16(t) * 0x7C932B89) & mask) * 0xBFA49F69) & mask;
    acc = (acc + state) & mask;
  }
  return <int>[swapLast ^ state, swapAcc ^ acc];
}

/// 计算 token 的两个组成部分（对应 `_token_hash`）。
///
/// 返回 `[cs64Hex, sha256Hex]`，均为大写十六进制。
List<String> _tokenHash(List<int> data) {
  final digest = _sha256Digest(data);
  final csWords = _cs64Digest(data, digest);
  final csBytes = <int>[
    ..._leUint32Bytes(csWords[0]),
    ..._leUint32Bytes(csWords[1]),
  ];
  return <String>[_bytesToHexUpper(csBytes), _bytesToHexUpper(digest)];
}

/// 生成 v2 Sec-MS-GEC token，格式为 `<16 hex>-<64 hex>`。
///
/// [unixTimestamp] 仅供确定性单测注入：传入时绕过时钟偏移，等价于 Python
/// `generate_sec_ms_gec_v2(unix_timestamp)`；不传时使用当前时间 + 时钟偏移，
/// 等价于 `DRM.generate_sec_ms_gec()`。现有无参调用行为保持不变。
///
/// ticks 计算与 Python 一致：`ticks += WIN_EPOCH; ticks -= ticks % 300;
/// ticks *= S_TO_NS / 100`（即 `* 1e7`），再拼 `TRUSTED_CLIENT_TOKEN`。
String generateSecMsGec([int? unixTimestamp]) {
  final int seconds = unixTimestamp ??
      (DateTime.now().millisecondsSinceEpoch ~/ 1000 + _clockSkew);
  int ticks = seconds + winEpoch;
  ticks -= ticks % 300;
  final int ticks100ns = ticks * 10000000;
  final strToHash = '$ticks100ns$trustedClientToken';
  final components = _tokenHash(utf8.encode(strToHash));
  return '${components[0]}-${components[1]}';
}

/// 用服务器 Date 更新 GEC 时钟偏移。
/// 返回 false 表示解析失败，调用方必须抛出可见的时钟失败。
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

/// 生成 32 位大写十六进制的 MUID（用于 `Cookie: muid=...`）。
String generateMuid() {
  final random = Random.secure();
  return List.generate(32, (_) => random.nextInt(16).toRadixString(16))
      .join()
      .toUpperCase();
}

/// 生成无连字符的随机 UUID v4 十六进制串。
String generateUuidHex() {
  final random = Random.secure();
  return List.generate(32, (_) => random.nextInt(16).toRadixString(16)).join();
}

/// 生成 JavaScript 风格时间戳字符串。
/// 格式: "Thu Mar 15 2026 12:34:56 GMT+0000 (Coordinated Universal Time)"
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
