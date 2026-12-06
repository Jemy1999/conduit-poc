import 'dart:typed_data';

/// 致学超脑AI · 情感语音（小智）接入点。
///
/// 目标：默认使用 Edge TTS 的 zh-CN-YunxiNeural（小智·男声）与
/// zh-CN-XiaoxiaoNeural（晓晓·女声），免费免密钥、接近真人；失败或无网
/// 时由现有本机 TTS / Server TTS 兜底，保证始终有声音。
///
/// 当前为接入点预留：返回 `null` 表示尚未配置，调用方继续走既有链路，
/// 不影响编译与现有播放队列。
typedef SynthesizedSpeech = ({Uint8List bytes, String mimeType});

abstract class EmotionalSpeechProvider {
  /// 小智（云希·男声）
  static const String xiaozhiVoice = 'zh-CN-YunxiNeural';
  /// 晓晓（女声）
  static const String xiaoxiaoVoice = 'zh-CN-XiaoxiaoNeural';

  /// 返回 null 表示本 provider 不处理，交给兜底链路。
  Future<SynthesizedSpeech?> synthesize(
    String text, {
    String voice = xiaozhiVoice,
    double speed = 1.0,
  });
}
