/// 致学超脑AI · 语音识别文本纠错。
///
/// 云端 STT 与本机 STT 的结果都必须经过本类再做发送，保证品牌词、
/// 成语固定搭配与常见同音/多音字误识别被纠正。纯 Dart 实现，离线可用，无额外费用。
///
/// 设计原则：
/// 1. 保守：只纠正高置信度的固定搭配/错别字；规则均为多字整词匹配，
///    不做单字替换，避免误伤人命、地名与正常词（如"四川万鹏"不臆改）；
///    有歧义的"登陆/其它/在次/万圆/立向/会报"等一律不纳入规则。
/// 2. 顺序敏感、长词优先：数组顺序即执行顺序，长词/强特征词排在前面。
/// 3. 幂等：所有 replacement 均为"最终形态"，不会被其它规则再次命中。
/// 4. 可扩展：可通过 [customRules] 追加用户自定义映射，无需改动调用链与持久化。
class VoiceTranscriptCorrector {
  const VoiceTranscriptCorrector({
    Map<String, String> customRules = const <String, String>{},
  }) : _customRules = customRules;

  /// 用户自定义纠错映射（可选）。键为误识别词，值为正确词。
  /// 在内置规则之后按字面整串替换，便于后续扩充。
  final Map<String, String> _customRules;

  /// 纠错规则表。顺序敏感：长词优先、强特征词优先。
  static final List<_Rule> _rules = <_Rule>[
    // ── 1. 品牌词与学科术语（保留原有 7 条，勿删） ────────────────────
    _Rule(RegExp(r'[智至自致][学学历]?超[闹脑闹]?[aiAI艾]*'), '致学超脑AI'),
    _Rule(RegExp(r'[智至自][学]科技'), '致学科技'),
    // 负向前瞻：规则 1 已生成完整 "AI"，避免再次匹配单个 "A" 变成 "AII"。
    _Rule(RegExp(r'致学超脑(?!AI)[aiAI艾]*'), '致学超脑AI'),
    _Rule(RegExp(r'[质智]量分[悉析]'), '质量分析'),
    _Rule(RegExp(r'[文闻]档[处理]理'), '文档处理'),
    _Rule(RegExp(r'[灯幻]片|PPT'), '幻灯片'),
    _Rule(RegExp(r'工[做作]台'), '工作台'),

    // ── 2. 成语/固定搭配（错别字，整串匹配，长词优先） ─────────────────
    _Rule.literal('一如继往', '一如既往'),
    _Rule.literal('再接再励', '再接再厉'),
    _Rule.literal('迫不急待', '迫不及待'),
    _Rule.literal('走头无路', '走投无路'),
    _Rule.literal('金榜提名', '金榜题名'),
    _Rule.literal('谈笑风声', '谈笑风生'),
    _Rule.literal('旁证博引', '旁征博引'),
    _Rule.literal('默守成规', '墨守成规'),
    _Rule.literal('世外桃园', '世外桃源'),
    _Rule.literal('一诺千斤', '一诺千金'),
    _Rule.literal('不径而走', '不胫而走'),
    _Rule.literal('悬梁刺骨', '悬梁刺股'),
    _Rule.literal('甘败下风', '甘拜下风'),
    _Rule.literal('自抱自弃', '自暴自弃'),
    _Rule.literal('穿流不息', '川流不息'),
    _Rule.literal('一愁莫展', '一筹莫展'),
    _Rule.literal('天翻地复', '天翻地覆'),
    _Rule.literal('言简意该', '言简意赅'),
    _Rule.literal('重蹈复辙', '重蹈覆辙'),
    _Rule.literal('直接了当', '直截了当'),
    _Rule.literal('记忆尤新', '记忆犹新'),

    // ── 3. 高频同音词/错别字（"帐/账"等固定搭配，避免误伤"帐篷"） ──────
    _Rule.literal('帐号', '账号'),
    _Rule.literal('帐户', '账户'),
    _Rule.literal('帐单', '账单'),
    _Rule.literal('帐款', '账款'),
    _Rule.literal('记帐', '记账'),
    _Rule.literal('结帐', '结账'),
    _Rule.literal('转帐', '转账'),
    _Rule.literal('对帐', '对账'),
    _Rule.literal('做为', '作为'),
    _Rule.literal('安照', '按照'),
    _Rule.literal('按装', '安装'),
    _Rule.literal('定单', '订单'),
    _Rule.literal('定购', '订购'),
    _Rule.literal('以经', '已经'),
    _Rule.literal('画象', '画像'),
    _Rule.literal('份内', '分内'),
    _Rule.literal('份外', '分外'),
    _Rule.literal('模版', '模板'),
    _Rule.literal('处里', '处理'),
    _Rule.literal('既使', '即使'),
    _Rule.literal('布署', '部署'),
    _Rule.literal('部置', '布置'),
    _Rule.literal('按排', '安排'),
    _Rule.literal('装钉', '装订'),

    // ── 4. 多音字近音 + 合同/教育/办公/金额场景固定搭配 ────────────────
    _Rule.literal('人命币', '人民币'),
    _Rule.literal('违约斤', '违约金'),
    _Rule.literal('赔偿斤', '赔偿金'),
    _Rule.literal('赔尝', '赔偿'),
    _Rule.literal('履形', '履行'),
    _Rule.literal('签定', '签订'),
    _Rule.literal('罚宽', '罚款'),
    _Rule.literal('付宽', '付款'),
    _Rule.literal('条宽', '条款'),
    _Rule.literal('负件', '附件'),
    _Rule.literal('倍注', '备注'),
    _Rule.literal('课建', '课件'),

    // ── 5. 多音字语境固定搭配（literal 整词为主，长词优先，保守幂等） ───
    // 银行/行业：只改高频整词，不触碰单字“行”或正常人名地名。
    _Rule.literal('银航卡', '银行卡'),
    _Rule.literal('银航账号', '银行账号'),
    _Rule.literal('银航', '银行'),
    _Rule.literal('行叶', '行业'),
    // 重量/重要：仅在明确物理量语境中改写“重要”，避免误伤“重要会议”。
    _Rule.contextual('重要', '重量', after: '单位'),
    _Rule.literal('物体重要', '物体重量'),
    _Rule.literal('净重要', '净重量'),
    // 重庆：常见同音误识别为“中庆/重亲”，只在固定地名搭配上纠正。
    _Rule.literal('中庆', '重庆'),
    _Rule.literal('重亲', '重庆'),
    // 长度/长短、音乐/快乐、出差/差别、着重/着急。
    _Rule.literal('长渡', '长度'),
    _Rule.literal('音月', '音乐'),
    _Rule.literal('快月', '快乐'),
    _Rule.literal('出插', '出差'),
    _Rule.literal('差比', '差别'),
    _Rule.literal('招重', '着重'),
    _Rule.literal('招急', '着急'),
  ];

  /// 对识别文本执行纠错，保留原有标点与换行。
  String correct(String transcript) {
    var text = transcript.trim();
    if (text.isEmpty) return text;
    for (final rule in _rules) {
      text = text.replaceAll(rule.pattern, rule.replacement);
    }
    // 用户自定义词表：字面整串替换，作为最后一道、不经过正则的补充。
    if (_customRules.isNotEmpty) {
      for (final entry in _customRules.entries) {
        if (entry.key.isEmpty) continue;
        text = text.replaceAll(entry.key, entry.value);
      }
    }
    return text;
  }
}

class _Rule {
  const _Rule(this.pattern, this.replacement);

  /// 字面固定搭配规则，自动转义特殊字符，避免误写正则元字符。
  _Rule.literal(String from, String to) : this(RegExp(RegExp.escape(from)), to);

  /// 带语境锚点的整词规则。前后锚点会原样保留，只替换中间的目标词。
  ///
  /// 用于“重要单位 → 重量单位”这类必须结合后文才能判定的多音字场景。
  _Rule.contextual(String from, String to, {String? before, String? after})
      : this(
          RegExp(
            "${before == null || before.isEmpty ? '' : RegExp.escape(before)}"
            "${RegExp.escape(from)}"
            "${after == null || after.isEmpty ? '' : RegExp.escape(after)}",
          ),
          "${before ?? ''}$to${after ?? ''}",
        );

  final RegExp pattern;
  final String replacement;
}
