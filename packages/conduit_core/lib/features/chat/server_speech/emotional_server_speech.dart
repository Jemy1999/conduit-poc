import 'dart:typed_data';

/// 致学超脑AI · 情感语音接入点（历史兼容接口）。
///
/// 具体音色 ID、展示名与默认音色统一定义在 App 层的
/// `lib/features/chat/services/edge_voice_catalog.dart`，本文件不再保存任何
/// 硬编码音色 ID，避免与设置面板漂移。
typedef SynthesizedSpeech = ({Uint8List bytes, String mimeType});

abstract class EmotionalSpeechProvider {
  /// 返回 null 表示本 provider 不处理，交给兜底链路。
  ///
  /// 调用方必须显式传入已解析的 shortName。
  Future<SynthesizedSpeech?> synthesize(
    String text, {
    required String voice,
    double speed = 1.0,
  });
}
