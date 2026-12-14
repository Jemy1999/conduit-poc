import 'dart:typed_data';

import 'package:conduit/features/chat/services/edge_tts_exception.dart';
import 'package:conduit/features/chat/services/edge_voice_catalog.dart';
import 'package:conduit/features/chat/services/emotional_server_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart'
    show
        ServerSpeechProvider,
        ServerSpeechSource,
        ServerSpeechSynthesisFailure,
        SynthesizedSpeech;
import 'package:flutter_test/flutter_test.dart';

/// 情感语音装饰器测试：覆盖独立合成、失败归一化上报、空字节、降级开关与音色映射。
/// 所有网络调用均通过注入的假合成器替代，测试完全离线。
void main() {
  const String defaultVoiceId = 'zh-CN-XiaoxiaoNeural';

  Future<Uint8List> successSynthesizer({
    required String text,
    required String voice,
    required String rate,
  }) async => Uint8List.fromList(<int>[1, 2, 3]);

  group('EmotionalServerSpeech', () {
    test('Edge 失败是可识别的云端失败，调用方不会静默降级本机音', () {
      const failure = EdgeTtsException(
        code: EdgeTtsFailureCode.auth403,
        message: '403 Forbidden',
      );
      expect(failure, isA<ServerSpeechSynthesisFailure>());
      expect(failure.message, contains('403'));
    });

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

    test('Edge 合成失败时先上报，再降级到可合成 delegate', () async {
      final delegate = _FakeServerSpeech(canSynthesize: true);
      final failures = <EdgeTtsException>[];
      final speech = EmotionalServerSpeech(
        delegate,
        synthesizer: ({
          required String text,
          required String voice,
          required String rate,
        }) async {
          throw StateError('edge failed');
        },
        onSynthesisFailure: failures.add,
      );

      final result = await speech.synthesize('测试降级');
      expect(result.mimeType, 'audio/fallback');
      expect(delegate.synthesizeCalls, 1);
      expect(failures, hasLength(1));
      expect(failures.single.code, EdgeTtsFailureCode.unknown);
    });

    test('Edge 合成失败且无可用 delegate 时抛出 StateError', () async {
      final failures = <EdgeTtsException>[];
      final speech = EmotionalServerSpeech(
        null,
        synthesizer: ({
          required String text,
          required String voice,
          required String rate,
        }) async {
          throw StateError('edge failed');
        },
        onSynthesisFailure: failures.add,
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
      expect(failures, hasLength(1));
    });

    test('空字节音频归一化为 emptyAudio 并上报，不再静默降级', () async {
      final failures = <EdgeTtsException>[];
      final speech = EmotionalServerSpeech(
        null,
        synthesizer: ({
          required String text,
          required String voice,
          required String rate,
        }) async => Uint8List(0),
        onSynthesisFailure: failures.add,
      );

      await expectLater(
        speech.synthesize('空音频'),
        throwsA(isA<StateError>()),
      );
      expect(failures, hasLength(1));
      expect(failures.single.code, EdgeTtsFailureCode.emptyAudio);
      expect(failures.single.message, contains('空音频'));
    });

    test('fallback 关闭时抛出带失败码的 EdgeTtsException', () async {
      final speech = EmotionalServerSpeech(
        _FakeServerSpeech(canSynthesize: true),
        synthesizer: ({
          required String text,
          required String voice,
          required String rate,
        }) async {
          throw StateError('websocket connect timeout');
        },
        onSynthesisFailure: (_) {},
        fallbackToDelegateOnFailure: false,
      );

      await expectLater(
        speech.synthesize('严格模式'),
        throwsA(
          isA<EdgeTtsException>().having(
            (error) => error.code,
            'code',
            EdgeTtsFailureCode.network,
          ),
        ),
      );
    });

    test('403 与时钟校准失败分别映射为 auth403 / clockSkew', () async {
      final codes = <EdgeTtsFailureCode>[];
      final speech = EmotionalServerSpeech(
        null,
        synthesizer: ({
          required String text,
          required String voice,
          required String rate,
        }) async {
          if (codes.isEmpty) {
            throw StateError('HTTP 403 Forbidden');
          }
          throw StateError('[CLOCK_CALIBRATION_FAILED] no Date header');
        },
        onSynthesisFailure: (failure) => codes.add(failure.code),
      );

      await expectLater(speech.synthesize('第一次'), throwsA(isA<StateError>()));
      await expectLater(speech.synthesize('第二次'), throwsA(isA<StateError>()));
      expect(
        codes,
        <EdgeTtsFailureCode>[
          EdgeTtsFailureCode.auth403,
          EdgeTtsFailureCode.clockSkew,
        ],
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

    test('本机哨兵音色不调用 Edge TTS，直接走 delegate', () async {
      var edgeCalls = 0;
      final delegate = _FakeServerSpeech(canSynthesize: true);
      final speech = EmotionalServerSpeech(
        delegate,
        synthesizer: ({
          required String text,
          required String voice,
          required String rate,
        }) async {
          edgeCalls++;
          return Uint8List(0);
        },
      );

      final result = await speech.synthesize(
        '本机朗读',
        preferredVoice: EdgeVoiceCatalog.localVoiceId,
      );
      expect(edgeCalls, 0);
      expect(result.mimeType, 'audio/fallback');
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
