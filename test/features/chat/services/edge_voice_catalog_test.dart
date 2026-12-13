import 'package:conduit/features/chat/services/edge_voice_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

/// 致学超脑AI v4.4.12：音色 stableId 唯一性与向后兼容回归测试。
void main() {
  group('EdgeVoiceCatalog stableId', () {
    test('六个目录条目的 stableId 全局唯一', () {
      final voices = EdgeVoiceCatalog.neuralVoices;
      expect(voices, hasLength(6));
      final ids = voices.map((voice) => voice.stableId).toList();
      expect(ids, <String>[
        'xiaoxiao_gentle',
        'yunxi',
        'xiaoyi',
        'anchor_female',
        'anchor_male',
        'local',
      ]);
      expect(ids.toSet(), hasLength(6));
    });

    test('晓晓温柔女声与主播女声共用 shortName 但 stableId 不同', () {
      final gentle = EdgeVoiceCatalog.findByStableId('xiaoxiao_gentle')!;
      final anchor = EdgeVoiceCatalog.findByStableId('anchor_female')!;
      expect(gentle.shortName, 'zh-CN-XiaoxiaoNeural');
      expect(anchor.shortName, 'zh-CN-XiaoxiaoNeural');
      expect(gentle.shortName, anchor.shortName);
      expect(gentle.stableId, isNot(anchor.stableId));
      expect(gentle.displayName, isNot(anchor.displayName));
    });

    test('findByStableId 与 isKnownVoiceId 兼容 stableId', () {
      expect(
        EdgeVoiceCatalog.findByStableId('yunxi')?.displayName,
        '云希自然男声',
      );
      expect(
        EdgeVoiceCatalog.findByStableId('anchor_male')?.displayName,
        '主播男声',
      );
      expect(EdgeVoiceCatalog.isKnownVoiceId('anchor_female'), isTrue);
      expect(EdgeVoiceCatalog.isKnownVoiceId('local'), isTrue);
      expect(EdgeVoiceCatalog.isKnownVoiceId('not-a-voice'), isFalse);
    });

    test('resolveAlias(stableId) 与 shortNameFor 映射到正确合成目标', () {
      expect(
        EdgeVoiceCatalog.resolveAlias('anchor_female'),
        'zh-CN-XiaoxiaoNeural',
      );
      expect(
        EdgeVoiceCatalog.shortNameFor('anchor_female'),
        'zh-CN-XiaoxiaoNeural',
      );
      expect(
        EdgeVoiceCatalog.shortNameFor('anchor_male'),
        'zh-CN-YunyangNeural',
      );
      expect(EdgeVoiceCatalog.shortNameFor('local'),
          EdgeVoiceCatalog.localVoiceId);
    });

    test('旧持久化 shortName 值继续可用', () {
      expect(
        EdgeVoiceCatalog.findByShortName('zh-CN-XiaoxiaoNeural')?.stableId,
        'xiaoxiao_gentle',
      );
      expect(
        EdgeVoiceCatalog.shortNameFor('zh-CN-XiaoxiaoNeural'),
        'zh-CN-XiaoxiaoNeural',
      );
      expect(
        EdgeVoiceCatalog.displayNameForStableId('zh-CN-XiaoxiaoNeural'),
        '晓晓温柔女声',
      );
      expect(
        EdgeVoiceCatalog.displayNameForStableId('anchor_female'),
        '主播女声',
      );
    });
  });
}
