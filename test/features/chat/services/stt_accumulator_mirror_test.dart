import 'package:flutter_test/flutter_test.dart';

/// Swift `NativeSttTranscriptAccumulator` / `NativeSttText` 的 Dart 镜像契约测试。
///
/// 本机 Flutter 版本过低、iOS Swift 无法在此执行单测，因此用等价 Dart 实现
/// 锁定算法不变量（baseline 只增、joinSegment 绝不覆盖、复述句去重）。
/// **修改 Swift 算法时必须同步本文件**，否则契约测试将失去意义。
void main() {
  group('NativeSttTranscriptAccumulator 镜像契约', () {
    test('同一 task 内 partial 用累积全文刷新 segment，不重复', () {
      final acc = _Accumulator();
      expect(acc.updateSegment('你好'), '你好');
      expect(acc.updateSegment('你好世界'), '你好世界');
      expect(acc.updateSegment('你好世界，欢迎使用'), '你好世界，欢迎使用');
      expect(acc.baseline, '');
      expect(acc.segment, '你好世界，欢迎使用');
    });

    test('停顿 finalize + task 重启后 emit 含停顿前全文（只增不减）', () {
      final acc = _Accumulator();
      expect(acc.updateSegment('第一句话'), '第一句话');

      // SFSpeech final / 静默超时：提升 baseline。
      acc.promoteSegmentToBaseline();
      expect(acc.baseline, '第一句话');
      expect(acc.segment, '');

      // restartRecognitionAfterFinal：清空 segment 但保留 baseline。
      acc.beginNewSegment();
      expect(acc.baseline, '第一句话');
      expect(acc.segment, '');

      // 新 task 的 formattedString 从第 0 字重来。
      expect(acc.updateSegment('第二句话'), '第一句话第二句话');
      expect(acc.baseline, '第一句话');
    });

    test('系统复述刚 final 的那一句时只出现一次', () {
      final acc = _Accumulator();
      acc.updateSegment('今天天气很好');
      acc.promoteSegmentToBaseline();
      acc.beginNewSegment();

      // 新 task 复述上一句：相似度 1.0，joinSegment 不追加。
      expect(acc.updateSegment('今天天气很好'), '今天天气很好');
      expect(acc.baseline, '今天天气很好');
    });

    test('连续多次停顿时 baseline 单调递增', () {
      final acc = _Accumulator();
      acc.updateSegment('甲');
      acc.promoteSegmentToBaseline();
      final firstLen = acc.baseline.length;

      acc.beginNewSegment();
      acc.updateSegment('乙');
      acc.promoteSegmentToBaseline();
      expect(acc.baseline.length, greaterThan(firstLen));
      expect(acc.baseline, '甲乙');

      acc.beginNewSegment();
      acc.updateSegment('丙');
      acc.promoteSegmentToBaseline();
      expect(acc.baseline, '甲乙丙');
    });

    test('中英混排 partial 不吞字', () {
      final acc = _Accumulator();
      expect(acc.updateSegment('hello 你好'), 'hello 你好');
      expect(acc.updateSegment('hello 你好 world'), 'hello 你好 world');
      acc.promoteSegmentToBaseline();
      acc.beginNewSegment();
      expect(acc.updateSegment('继续说'), 'hello 你好 world继续说');
    });

    test('reset 只在整段重开时清空 baseline 与 segment', () {
      final acc = _Accumulator();
      acc.updateSegment('前文');
      acc.promoteSegmentToBaseline();
      expect(acc.baseline, '前文');

      acc.reset();
      expect(acc.baseline, '');
      expect(acc.segment, '');
      expect(acc.emittedText, '');
    });

    test('joinSegment 永不因无重叠而覆盖 baseline', () {
      const baseline = '完全不同的前文';
      const segment = '全新的一句话';
      expect(
        _joinSegment(baseline, segment),
        isNot(equals(segment)),
      );
      expect(
        _joinSegment(baseline, segment),
        startsWith(baseline),
      );
    });
  });
}

// ---------------------------------------------------------------------------
// 以下为 Swift 算法的等价 Dart 镜像（仅用于测试，勿引入生产代码）。
// ---------------------------------------------------------------------------

const String _punctuation = '，,。.！!？?、：:；;（）()【】[]《〈》〉—-…~～';

String _normalize(String s) {
  final buffer = StringBuffer();
  for (final rune in s.runes) {
    final ch = String.fromCharCode(rune);
    if (ch.trim().isEmpty) continue;
    if (_punctuation.contains(ch)) continue;
    buffer.write(ch);
  }
  return buffer.toString();
}

int _lcs(String a, String b) {
  final x = a.runes.toList();
  final y = b.runes.toList();
  if (x.isEmpty || y.isEmpty) return 0;
  final dp = List.generate(
    x.length + 1,
    (_) => List<int>.filled(y.length + 1, 0),
  );
  for (var i = 1; i <= x.length; i++) {
    for (var j = 1; j <= y.length; j++) {
      dp[i][j] = x[i - 1] == y[j - 1]
          ? dp[i - 1][j - 1] + 1
          : (dp[i - 1][j] > dp[i][j - 1] ? dp[i - 1][j] : dp[i][j - 1]);
    }
  }
  return dp[x.length][y.length];
}

double _similarity(String a, String b) {
  final maxLen = a.runes.length > b.runes.length
      ? a.runes.length
      : b.runes.length;
  if (maxLen == 0) return 1.0;
  return _lcs(a, b) / maxLen;
}

bool _startsWith(List<int> whole, List<int> prefix) {
  if (prefix.length > whole.length) return false;
  for (var i = 0; i < prefix.length; i++) {
    if (whole[i] != prefix[i]) return false;
  }
  return true;
}

int _longestOverlap(String a, String b) {
  final x = a.runes.toList();
  final y = b.runes.toList();
  final maxOverlap = x.length < y.length ? x.length : y.length;
  var best = 0;
  for (var k = 1; k <= maxOverlap; k++) {
    final suffix = x.sublist(x.length - k);
    final prefix = y.sublist(0, k);
    var same = true;
    for (var i = 0; i < k; i++) {
      if (suffix[i] != prefix[i]) {
        same = false;
        break;
      }
    }
    if (same) best = k;
  }
  return best;
}

String _mergeWithinSegment(String current, String next) {
  final trimmed = next.trim();
  if (trimmed.isEmpty) return current;
  if (current.isEmpty) return trimmed;
  final a = _normalize(current);
  final b = _normalize(trimmed);
  if (a.isEmpty || b.isEmpty) return trimmed;
  if (a == b) return trimmed;
  final aChars = a.runes.toList();
  final bChars = b.runes.toList();
  if (_startsWith(bChars, aChars)) return trimmed;
  if (_startsWith(aChars, bChars)) return current;
  if (_similarity(a, b) >= 0.8) return trimmed;
  return trimmed;
}

bool _isAsciiWord(int rune) {
  if (rune > 127) return false;
  final ch = String.fromCharCode(rune);
  final lower = ch.toLowerCase();
  return (lower.codeUnitAt(0) >= 97 && lower.codeUnitAt(0) <= 122) ||
      (ch.codeUnitAt(0) >= 48 && ch.codeUnitAt(0) <= 57);
}

String _joinSegment(String baseline, String segment) {
  final base = baseline.trim();
  final seg = segment.trim();
  if (seg.isEmpty) return base;
  if (base.isEmpty) return seg;
  final a = _normalize(base);
  final b = _normalize(seg);
  if (a.isEmpty || b.isEmpty) return base + seg;
  final aChars = a.runes.toList();
  final bChars = b.runes.toList();
  if (_startsWith(bChars, aChars)) return seg;
  if (_startsWith(aChars, bChars)) return base;
  if (_similarity(a, b) >= 0.8) return base;

  final overlap = _longestOverlap(a, b);
  final minLen = aChars.length < bChars.length ? aChars.length : bChars.length;
  if (overlap >= 2 && minLen > 0 && overlap / minLen >= 0.3) {
    final tail = seg.runes.toList().sublist(overlap);
    return base + String.fromCharCodes(tail);
  }

  // 镜像简化：Swift 用 index(afterComparisonChars:) 跳过空白/标点；
  // 测试输入均为归一化后等长的中文/ASCII，故直接用 rune 偏移裁切。
  final lastRune = base.runes.last;
  final firstRune = seg.runes.first;
  final needsSpace = _isAsciiWord(lastRune) && _isAsciiWord(firstRune);
  return base + (needsSpace ? ' ' : '') + seg;
}

class _Accumulator {
  String baseline = '';
  String segment = '';

  void reset() {
    baseline = '';
    segment = '';
  }

  String updateSegment(String formatted) {
    segment = _mergeWithinSegment(segment, formatted);
    return emittedText;
  }

  String get emittedText {
    if (segment.isEmpty) return baseline;
    if (baseline.isEmpty) return segment;
    return _joinSegment(baseline, segment);
  }

  void promoteSegmentToBaseline() {
    final emitted = emittedText;
    if (emitted.isNotEmpty) baseline = emitted;
    segment = '';
  }

  void beginNewSegment() {
    segment = '';
  }
}
