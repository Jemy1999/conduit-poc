import 'dart:typed_data';

import 'package:conduit/features/chat/services/edge_voice_catalog.dart';
import 'package:conduit/features/chat/services/emotional_server_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:flutter_test/flutter_test.dart';

/// 情感语音装饰器测试：覆盖无 delegate 独立合成、失败降级与音色映射。
/// 所有网络调用均通过注入的假合成器替代，测试完全离线。
void main() {
  const String defaultVoiceId = 'zh-CN-XiaoxiaoNeural';

  Future<Uint8List> successSynthesizer({
    required String text,
    required String voice,
    required String rate,
  }) async => Uint8List.fromList(<int>[1, 2, 3]);

  group('EmotionalServerSpeech', () {
    test('delegate 为 null 时仍可独立合成，且 STT 不可用', () async {
      final speech = EmotionalServerSpeech(
        null,
        synthesizer: successSynthesizer,
      );

      expect(speech.canSynthesize, isTrue);
      expect(speech.canTranscribe, isFalse);
      expect(speech.offersVoiceChoice, isTrue);

      final result = await speech.synthesize('你好');
      expect(result.mimeType, 'audio/mpeg');
      expect(result.bytes, <int>[1, 2, 3]);
    });

    test('Edge 合成失败时优先降级到可合成 delegate', () async {
      final delegate = _FakeServerSpeech(canSynthesize: true);
      final speech = EmotionalServerSpeech(
        delegate,
        synthesizer: ({
          required String text,
          required String voice,
          required String rate,
        }) async {
          throw StateError('edge failed');
        },
      );

      final result = await speech.synthesize('测试降级');
      expect(result.mimeType, 'audio/fallback');
      expect(delegate.synthesizeCalls, 1);
    });

    test('Edge 合成失败且无可用 delegate 时抛出 StateError', () async {
      final speech = EmotionalServerSpeech(
        null,
        synthesizer: ({
          required String text,
          required String voice,
          required String rate,
        }) async {
          throw StateError('edge failed');
        },
      );

      await expectLater(
        speech.synthesize('无网络'),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('No speech provider'),
          ),
        ),
      );
    });

    test('六个展示名与别名均映射到已实测音色', () {
      final speech = EmotionalServerSpeech(null);

      expect(speech.resolveVoice('晓晓温柔女声'), defaultVoiceId);
      expect(speech.resolveVoice('云希自然男声'), 'zh-CN-YunxiNeural');
      expect(speech.resolveVoice('萌萌甜梦女声'), 'zh-CN-XiaoyiNeural');
      expect(speech.resolveVoice('主播女声'), defaultVoiceId);
      expect(speech.resolveVoice('主播男声'), 'zh-CN-YunyangNeural');
      expect(
        speech.resolveVoice('本机'),
        EdgeVoiceCatalog.localVoiceId,
      );

      expect(speech.resolveVoice('晓晓'), defaultVoiceId);
      expect(speech.resolveVoice('xiaoxiao'), defaultVoiceId);
      expect(speech.resolveVoice('云希'), 'zh-CN-YunxiNeural');
      expect(speech.resolveVoice('萌萌'), 'zh-CN-XiaoyiNeural');
      expect(speech.resolveVoice('晓伊'), 'zh-CN-XiaoyiNeural');
    });

    test('空值、未知值与默认音色均回退晓晓', () {
      final speech = EmotionalServerSpeech(null);

      expect(speech.resolveVoice(null), defaultVoiceId);
      expect(speech.resolveVoice(''), defaultVoiceId);
      expect(speech.resolveVoice('不存在的音色'), defaultVoiceId);
      expect(EmotionalServerSpeech.defaultVoice, defaultVoiceId);
      expect(EmotionalServerSpeech.voices, contains(defaultVoiceId));
    });
  });
}

/// 仅用于验证降级链路的假服务端语音实现。
class _FakeServerSpeech implements ServerSpeechProvider {
  _FakeServerSpeech({this.canSynthesize = false, this.canTranscribe = false});

  @override
  bool canSynthesize;

  @override
  bool canTranscribe;

  int synthesizeCalls = 0;

  @override
  ServerSpeechSource get source => ServerSpeechSource.openWebUi;

  @override
  bool get offersVoiceChoice => false;

  @override
  Future<String> transcribe(
    Uint8List audio, {
    required String fileName,
    required String mimeType,
    String? language,
  }) async {
    throw UnimplementedError('测试中未使用转写');
  }

  @override
  Future<SynthesizedSpeech> synthesize(
    String text, {
    String? preferredVoice,
    double? speed,
  }) async {
    synthesizeCalls++;
    return (
      bytes: Uint8List.fromList(<int>[9]),
      mimeType: 'audio/fallback',
    );
  }
}
