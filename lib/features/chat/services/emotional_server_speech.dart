import 'dart:typed_data';

import 'package:edge_tts/edge_tts.dart';

import 'package:conduit_core/features/chat/server_speech/server_speech.dart';

import 'edge_voice_catalog.dart';

/// Edge TTS 合成器签名。测试可注入假实现，避免依赖真实网络。
typedef EdgeTtsSynthesizer = Future<Uint8List> Function({
  required String text,
  required String voice,
  required String rate,
});

/// 致学超脑AI · 情感语音实现。
///
/// 默认使用 Edge TTS 的免费 neural 语音（无需 API key，支持 Android/iOS），
/// 音色目录见 [EdgeVoiceCatalog]。本 provider 是一个装饰器，[delegate] 可为 null：
/// - Edge TTS 成功时直接返回 MP3；
/// - Edge TTS 失败（无网、服务不可达、解析异常）时，有 delegate 则委托其合成；
/// - delegate 也为 null 或不可合成时抛 [StateError]，由 TtsManager 回落本机 TTS。
///
/// 转写（STT）始终委托给 [delegate]；delegate 为空时 [canTranscribe] 为 false，
/// STT 仍走原有本机识别链路，不受本装饰器影响。
class EmotionalServerSpeech implements ServerSpeechProvider {
  EmotionalServerSpeech(this._delegate, {EdgeTtsSynthesizer? synthesizer})
    : _synthesizer = synthesizer ?? _synthesizeWithEdgeTts;

  /// 可空委托：仅用于 STT 与合成失败时的兜底。
  final ServerSpeechProvider? _delegate;

  /// 实际发起 Edge TTS 请求的函数，便于测试注入。
  final EdgeTtsSynthesizer _synthesizer;

  /// 所有可选音色 ID（来自唯一事实源，供设置页兼容读取）。
  static List<String> get voices => EdgeVoiceCatalog.neuralVoices
      .map((voice) => voice.shortName)
      .toList(growable: false);

  /// 默认音色 ID（晓晓温柔女声）。
  static String get defaultVoice => EdgeVoiceCatalog.defaultVoice.shortName;

  @override
  ServerSpeechSource get source => ServerSpeechSource.openWebUi;

  @override
  bool get canTranscribe => _delegate?.canTranscribe ?? false;

  @override
  bool get canSynthesize => true;

  @override
  bool get offersVoiceChoice => true;

  @override
  Future<String> transcribe(
    Uint8List audio, {
    required String fileName,
    required String mimeType,
    String? language,
  }) async {
    final delegate = _delegate;
    if (delegate == null || !delegate.canTranscribe) {
      throw StateError('Server speech transcription is not available.');
    }
    return delegate.transcribe(
      audio,
      fileName: fileName,
      mimeType: mimeType,
      language: language,
    );
  }

  @override
  Future<SynthesizedSpeech> synthesize(
    String text, {
    String? preferredVoice,
    double? speed,
  }) async {
    final voice = resolveVoice(preferredVoice);
    final rate = _rateFromSpeed(speed);

    // 本机是哨兵 ID：不交给 Edge TTS，直接走委托或让 TtsManager 回落本机。
    if (voice != EdgeVoiceCatalog.localVoiceId) {
      try {
        final bytes = await _synthesizer(
          text: text,
          voice: voice,
          rate: rate,
        );
        if (bytes.isNotEmpty) {
          return (bytes: bytes, mimeType: 'audio/mpeg');
        }
      } catch (_) {
        // Edge TTS 失败：降级到委托，最终由 TtsManager 回落本机 TTS。
      }
    }

    final delegate = _delegate;
    if (delegate != null && delegate.canSynthesize) {
      return delegate.synthesize(
        text,
        preferredVoice: preferredVoice,
        speed: speed,
      );
    }
    throw StateError('No speech provider available for synthesis');
  }

  /// 把 stableId / 展示名 / 别名 / 旧 shortName 解析为 Edge shortName。
  ///
  /// v4.4.12：stableId 优先（[EdgeVoiceCatalog.shortNameFor]），确保设置面板
  /// 选中的唯一条目与合成目标一一对应；旧值仍兼容。未知值回退晓晓。
  /// 公开给测试使用；运行时仍由 [synthesize] 内部调用。
  String resolveVoice(String? preferred) =>
      EdgeVoiceCatalog.shortNameFor(preferred);

  /// 使用 edge_tts 包实际合成音频。
  static Future<Uint8List> _synthesizeWithEdgeTts({
    required String text,
    required String voice,
    required String rate,
  }) async {
    final tts = Communicate(
      text: text,
      voice: voice,
      rate: rate,
      pitch: '+0Hz',
      volume: '+0%',
    );
    return tts.toBytes();
  }

  /// 把 0.5~2.0 的倍速映射成 Edge TTS 的 rate 字符串。
  String _rateFromSpeed(double? speed) {
    final value = speed ?? 1.0;
    final percent = ((value - 1.0) * 100).round();
    return '${percent >= 0 ? '+' : ''}$percent%';
  }
}
