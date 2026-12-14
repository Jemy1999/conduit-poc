/// 致学超脑AI v4.4.13：Edge TTS 合成失败的归一化错误类型。
///
/// 任何云端合成失败都必须先映射为本异常并上报 `onSynthesisFailure`，
/// 再决定是否降级本机，杜绝「选了云端却静默本机音」。
library;

import 'package:conduit_core/features/chat/server_speech/server_speech.dart'
    show ServerSpeechSynthesisFailure;

/// Edge TTS 合成失败码，供日志、自测入口与 QA 判定。
enum EdgeTtsFailureCode {
  /// 服务端鉴权失败（403 / Forbidden，通常是 GEC 令牌失效）。
  auth403,

  /// 时钟校准失败（拿不到服务器 Date，GEC 无法对齐）。
  clockSkew,

  /// 网络 / WebSocket 连接失败。
  network,

  /// 合成成功但音频字节为空。
  emptyAudio,

  /// rate/pitch/volume 等参数非法。
  invalidParameter,

  /// 响应报文解析失败。
  parse,

  /// 未能归类的其它失败。
  unknown,
}

/// Edge TTS 合成失败异常。
class EdgeTtsException implements ServerSpeechSynthesisFailure {
  const EdgeTtsException({
    required this.code,
    required this.message,
    this.cause,
  });

  /// 失败码。
  final EdgeTtsFailureCode code;

  /// 面向日志与用户提示的中文描述。
  final String message;

  /// 原始异常（如有），便于排障。
  final Object? cause;

  @override
  String toString() => 'EdgeTtsException(${code.name}): $message';
}
