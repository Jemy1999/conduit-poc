import 'package:conduit/features/chat/services/voice_transcript_corrector.dart';
import 'package:flutter_test/flutter_test.dart';

/// 语音识别文本纠错器的回归测试。
/// 覆盖：原有品牌词、常用词/成语、场景词、歧义词不误改、幂等性与自定义词表。
void main() {
  const VoiceTranscriptCorrector corrector = VoiceTranscriptCorrector();

  group('VoiceTranscriptCorrector', () {
    test('原有品牌词与学科术语纠正仍然生效', () {
      expect(corrector.correct('智学超闹ai很好用'), '致学超脑AI很好用');
      expect(corrector.correct('致学超脑AI'), '致学超脑AI');
      expect(corrector.correct('质量分悉'), '质量分析');
      expect(corrector.correct('文档处理'), '文档处理');
      expect(corrector.correct('幻片'), '幻灯片');
      expect(corrector.correct('工做台'), '工作台');
    });

    test('成语与固定搭配纠正生效', () {
      expect(corrector.correct('一如继往'), '一如既往');
      expect(corrector.correct('再接再励，再接再励'), '再接再厉，再接再厉');
      expect(corrector.correct('迫不急待'), '迫不及待');
      expect(corrector.correct('布署工作'), '部署工作');
      expect(corrector.correct('既使这样'), '即使这样');
      expect(corrector.correct('重蹈复辙'), '重蹈覆辙');
      expect(corrector.correct('直接了当'), '直截了当');
    });

    test('高频同音词与错别字纠正生效', () {
      expect(corrector.correct('帐号做为安照'), '账号作为按照');
      expect(corrector.correct('定单以经'), '订单已经');
      expect(corrector.correct('份内的事，我按排模版'), '分内的事，我安排模板');
      expect(corrector.correct('转帐、结帐、对帐、记帐'), '转账、结账、对账、记账');
    });

    test('合同/教育/办公/金额场景固定搭配纠正生效', () {
      expect(
        corrector.correct('签定合同，违约斤按条宽赔付'),
        '签订合同，违约金按条款赔付',
      );
      expect(corrector.correct('人命币五万圆整'), '人民币五万圆整');
      expect(corrector.correct('附件和备注都已立项'), '附件和备注都已立项');
      expect(corrector.correct('用课建汇报工作'), '用课件汇报工作');
      expect(corrector.correct('罚宽和付宽'), '罚款和付款');
    });

    test('多音字语境固定搭配按整词纠正', () {
      expect(corrector.correct('请查收银航卡和行叶报告'), '请查收银行卡和行业报告');
      expect(corrector.correct('重要单位换算完成'), '重量单位换算完成');
      expect(corrector.correct('物体重要为三千克'), '物体重量为三千克');
      expect(corrector.correct('去中庆出差'), '去重庆出差');
      expect(corrector.correct('长渡和音月、快月'), '长度和音乐、快乐');
      expect(corrector.correct('出插与差比要分清'), '出差与差别要分清');
      expect(corrector.correct('招重说明，别招急'), '着重说明，别着急');
    });

    test('多音字规则不误伤正常语境', () {
      const List<String> normalTexts = <String>[
        '这是一场重要会议，请重点关注。',
        '银行柜员解释了行业政策。',
        '重庆的火锅很有名。',
        '他出差前检查了差别清单。',
        '音乐带来快乐，长度适中。',
      ];
      for (final String text in normalTexts) {
        expect(corrector.correct(text), text);
      }
    });

    test('歧义词不被误改（登陆/其它/在次日/金额大写圆等）', () {
      const List<String> ambiguousTexts = <String>[
        '登陆月球、登陆火星、登陆舰、登陆艇、两栖登陆作战',
        '其它同学也在现场，请另行安排。',
        '会议定在次日上午召开。',
        '人民币伍万圆整，另付定金一亿圆。',
        '这个项目已经立向，会报材料稍后发你。',
        '融汇贯通、山青水秀、委屈求全都是正常写法。',
      ];
      for (final String text in ambiguousTexts) {
        expect(corrector.correct(text), text);
      }
    });

    test('正常文本不被误改（不臆造人名地名、不误伤正常词）', () {
      const List<String> normalTexts = <String>[
        '你好，请帮我分析这份合同的付款条款，附件我已经看过了。',
        '四川万鹏 世界金牌 张三 李四 北京',
        '今天天气很好，我们一起去公园散步。',
        '已经提交的订单请查收，无需重复操作。',
        '帐篷和蚊帐都在仓库里。',
      ];
      for (final String text in normalTexts) {
        expect(corrector.correct(text), text);
      }
    });

    test('幂等：纠正一次后再纠正结果不变', () {
      const List<String> samples = <String>[
        '智学超闹ai 质量分悉 工做台',
        '一如继往 迫不急待 帐款 做为',
        '帐号做为安照，定单以经',
        '签定合同，违约斤按条宽赔付，人命币五万圆整',
        '请查收银航卡和行叶报告，重要单位换算完成',
        '去中庆出差，长渡和音月、快月都要记录',
        '出插与差比要分清，招重说明别招急',
        '你好，这份合同的付款条款我已经看过了。',
        '登陆月球、在次日上午、人民币伍万圆整',
      ];
      for (final String sample in samples) {
        final String once = corrector.correct(sample);
        expect(corrector.correct(once), once);
      }
    });

    test('自定义词表可追加且不改变默认实例', () {
      const VoiceTranscriptCorrector custom = VoiceTranscriptCorrector(
        customRules: <String, String>{'肖张': '肖章'},
      );
      expect(custom.correct('肖张老师'), '肖章老师');
      expect(corrector.correct('肖张老师'), '肖张老师');
    });
  });

  /// v4.4.12 契约：Dart 侧 _handleNativeSttResult 对累积全文做整段替换
  /// （_currentText = corrected），纠错器必须幂等，否则会在 Swift merge
  /// 去重之后再次破坏文本。以下场景与 NativeSttTextMergeTests 对齐。
  group('累积全文纠错幂等契约', () {
    test('重复 partial 纠错结果不变', () {
      const samples = <String>[
        '今天天气很好',
        '我想明天去北京',
        '打开致学超脑AI助手',
        '你好，世界。',
      ];
      for (final sample in samples) {
        final once = corrector.correct(sample);
        expect(corrector.correct(once), once);
      }
    });

    test('中文插词与中英混排纠错后仍是单段且无新增空白', () {
      const mixed = '打开致学超脑AI助手';
      expect(corrector.correct(mixed), mixed);
      expect(corrector.correct(mixed).contains(' '), isFalse);
    });

    test('标点增删不影响纠错幂等', () {
      expect(corrector.correct('你好，世界'), '你好，世界');
      expect(corrector.correct('你好，世界。'), '你好，世界。');
    });
  });
}
