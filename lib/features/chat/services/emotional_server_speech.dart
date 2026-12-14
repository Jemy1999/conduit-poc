import 'dart:typed_data';

// v4.4.13：改用自维护的 vendored 包。必须 `show Communicate`——vendored 包历史
// 上也在 voices.dart 导出了同名 EdgeTtsException，避免与本项目带失败码的类型重名。
import 'package:edge_tts_local/edge_tts.dart' show Communicate;

import 'package:conduit_core/features/chat/server_speech/server_speech.dart';

import 'edge_tts_exception.dart';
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
/// - Edge TTS 成功且字节非空时直接返回 MP3；
/// - Edge TTS 失败（403 / 时钟 / 网络 / 空音频 / 解析）时，先归一化为
///   [EdgeTtsException] 并触发 [onSynthesisFailure]（失败必须可见），
///   再按 [fallbackToDelegateOnFailure] 决定是否委托本机兜底；
/// - delegate 也不可合成时抛 [StateError]，由 TtsManager 回落本机 TTS。
///
/// 转写（STT）始终委托给 [delegate]；delegate 为空时 [canTranscribe] 为 false，
/// STT 仍走原有本机识别链路，不受本装饰器影响。
class EmotionalServerSpeech implements ServerSpeechProvider {
  EmotionalServerSpeech(
    this._delegate, {
    EdgeTtsSynthesizer? synthesizer,
    void Function(EdgeTtsException)? onSynthesisFailure,
    bool fallbackToDelegateOnFailure = true,
  })  : _synthesizer = synthesizer ?? _synthesizeWithEdgeTts,
        _onSynthesisFailure = onSynthesisFailure,
        _fallbackToDelegateOnFailure = fallbackToDelegateOnFailure;

  /// 可空委托：仅用于 STT 与合成失败时的兜底。
  final ServerSpeechProvider? _delegate;

  /// 实际发起 Edge TTS 请求的函数，便于测试注入。
  final EdgeTtsSynthesizer _synthesizer;

  /// 失败上报回调：日志 / 用户提示由此接入，**先上报再降级**。
  final void Function(EdgeTtsException)? _onSynthesisFailure;

  /// 失败后是否仍走 delegate 本机兜底（默认 true，但失败已经可见）。
  final bool _fallbackToDelegateOnFailure;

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
      Uint8List? bytes;
      EdgeTtsException? failure;
      try {
        final produced = await _synthesizer(
          text: text,
          voice: voice,
          rate: rate,
        );
        bytes = produced;
        if (produced.isEmpty) {
          failure = EdgeTtsException(
            code: EdgeTtsFailureCode.emptyAudio,
            message: 'Edge TTS 返回空音频（voice=$voice，textLength=${text.length}）',
          );
        }
      } catch (error) {
        // 归一化，绝不裸 catch 吞错。
        failure = _normalizeFailure(error);
      }

      if (failure == null && bytes != null && bytes.isNotEmpty) {
        return (bytes: bytes, mimeType: 'audio/mpeg');
      }

      if (failure != null) {
        // 失败必须先可见，再决定是否降级本机。
        _onSynthesisFailure?.call(failure);
        if (!_fallbackToDelegateOnFailure) throw failure;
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

  /// 使用 vendored edge_tts_local 实际合成音频。
  ///
  /// `language` 不传：vendored Communicate 会按音色 locale 自动推断
  /// （zh-CN-* → zh-CN），避免中文音色配 en-US 的 SSML 语言错配。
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

  /// 把任意底层错误映射为带失败码的 [EdgeTtsException]。
  EdgeTtsException _normalizeFailure(Object error) {
    final raw = error.toString();
    final lower = raw.toLowerCase();
    final EdgeTtsFailureCode code;
    if (error is ArgumentError) {
      code = EdgeTtsFailureCode.invalidParameter;
    } else if (lower.contains('403') || lower.contains('forbidden')) {
      code = EdgeTtsFailureCode.auth403;
    } else if (lower.contains('clock_calibration_failed') ||
        lower.contains('clock') ||
        lower.contains('skew') ||
        lower.contains('gec')) {
      code = EdgeTtsFailureCode.clockSkew;
    } else if (error is FormatException || lower.contains('format exception')) {
      code = EdgeTtsFailureCode.parse;
    } else if (lower.contains('socket') ||
        lower.contains('network') ||
        lower.contains('connect') ||
        lower.contains('timeout') ||
        lower.contains('websocket') ||
        lower.contains('handshake')) {
      code = EdgeTtsFailureCode.network;
    } else {
      code = EdgeTtsFailureCode.unknown;
    }
    return EdgeTtsException(code: code, message: raw, cause: error);
  }

  /// 把 0.5~2.0 的倍速映射成 Edge TTS 的 rate 字符串。
  String _rateFromSpeed(double? speed) {
    final value = speed ?? 1.0;
    final percent = ((value - 1.0) * 100).round();
    return '${percent >= 0 ? '+' : ''}$percent%';
  }
}
