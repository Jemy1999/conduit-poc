import 'dart:typed_data';

import 'package:edge_tts/edge_tts.dart';

import 'package:conduit_core/features/chat/server_speech/server_speech.dart';

/// 致学超脑AI · 情感语音（小智）实现。
///
/// 默认使用 Edge TTS 的免费 neural 语音（无需 API key，支持 Android/iOS）：
/// - 小智（男声）：zh-CN-YunxiNeural
/// - 小智·女声：zh-CN-XiaoxiaoNeural
/// - 备选男声：zh-CN-YunjianNeural；备选女声：zh-CN-XiaoyiNeural
///
/// 本 provider 是一个装饰器，包装原有的 [ServerSpeechProvider]：朗读优先用
/// Edge TTS 的 streaming MP3；当 Edge TTS 失败（无网、服务不可达、解析异常）
/// 时，降级到被包装 provider（最终还会由 TtsManager 回落到本机 TTS），
/// 保证"始终有声音"。转写（STT）始终委托给被包装 provider，走用户自己的
/// 服务器，不额外收费。
class EmotionalServerSpeech implements ServerSpeechProvider {
  EmotionalServerSpeech(this._delegate);

  /// 小智（云希·男声）
  static const String xiaozhiVoice = 'zh-CN-YunxiNeural';
  /// 小智·女声（晓晓）
  static const String xiaoxiaoVoice = 'zh-CN-XiaoxiaoNeural';
  /// 备选男声（云健）
  static const String yunjianVoice = 'zh-CN-YunjianNeural';
  /// 备选女声（晓伊）
  static const String xiaoyiVoice = 'zh-CN-XiaoyiNeural';

  /// 所有可选音色（供 Audio 设置展示）。
  static const List<String> voices = [
    xiaozhiVoice,
    xiaoxiaoVoice,
    yunjianVoice,
    xiaoyiVoice,
  ];

  final ServerSpeechProvider? _delegate;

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
      throw StateError('Server transcription is not available');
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
    final voice = _resolveVoice(preferredVoice);
    final rate = _rateFromSpeed(speed);
    try {
      final tts = Communicate(
        text: text,
        voice: voice,
        rate: rate,
        pitch: '+0Hz',
        volume: '+0%',
      );
      final bytes = await tts.toBytes();
      if (bytes.isNotEmpty) {
        return (bytes: bytes, mimeType: 'audio/mpeg');
      }
    } catch (_) {
      // Edge TTS 失败：降级到被包装 provider，再由 TtsManager 回落本机 TTS。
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

  /// 把 UI 里的音色名映射到 Edge 的 shortName；未知值回退到小智。
  String _resolveVoice(String? preferred) {
    if (preferred == null || preferred.isEmpty) return xiaozhiVoice;
    if (voices.contains(preferred)) return preferred;
    switch (preferred) {
      case '小智':
      case 'xiaozhi':
        return xiaozhiVoice;
      case '小智·女声':
      case '晓晓':
      case 'xiaoxiao':
        return xiaoxiaoVoice;
      default:
        return xiaozhiVoice;
    }
  }

  /// 把 0.5~2.0 的倍速映射成 Edge TTS 的 rate 字符串。
  String _rateFromSpeed(double? speed) {
    final value = speed ?? 1.0;
    final percent = ((value - 1.0) * 100).round();
    return '${percent >= 0 ? '+' : ''}$percent%';
  }
}
