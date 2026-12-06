/// 致学超脑AI · 语音识别文本纠错。
///
/// 云端 STT 与本机 STT 的结果都必须经过本类再做发送，保证品牌词与
/// 常见同音词正确。纯 Dart 实现，离线可用，无额外费用。
class VoiceTranscriptCorrector {
  const VoiceTranscriptCorrector();

  /// 品牌词与学科术语的正则纠错规则。顺序敏感：长词优先。
  static final List<_Rule> _rules = [
    _Rule(RegExp(r'[智至自致][学学历]?超[闹脑闹]?[aiAI艾]*'), '致学超脑AI'),
    _Rule(RegExp(r'[智至自][学]科技'), '致学科技'),
    _Rule(RegExp(r'致学超脑[aiAI艾]'), '致学超脑AI'),
    _Rule(RegExp(r'[质智]量分[悉析]'), '质量分析'),
    _Rule(RegExp(r'[文闻]档[处理]理'), '文档处理'),
    _Rule(RegExp(r'[灯幻]片|PPT'), '幻灯片'),
    _Rule(RegExp(r'工[做作]台'), '工作台'),
  ];

  /// 对识别文本执行纠错，保留原有标点与换行。
  String correct(String transcript) {
    var text = transcript.trim();
    if (text.isEmpty) return text;
    for (final rule in _rules) {
      text = text.replaceAll(rule.pattern, rule.replacement);
    }
    return text;
  }
}

class _Rule {
  const _Rule(this.pattern, this.replacement);
  final RegExp pattern;
  final String replacement;
}
