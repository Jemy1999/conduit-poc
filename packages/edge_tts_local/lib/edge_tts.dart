/// 致学超脑AI 自维护版 Edge TTS（vendored from edge_tts 0.1.5）。
///
/// 与上游的唯一差异集中在 [Communicate]：
/// - 新增可选 `language` 参数，按音色 locale 生成正确的 `xml:lang`；
/// - 时钟校准改为每次合成前执行且失败可抛出，不再用一次性静态标志吞错。
///
/// GEC 鉴权算法（constants.dart / drm.dart）保持上游原样。
library;

export 'src/communicate.dart';
export 'src/constants.dart';
export 'src/drm.dart';
export 'src/submaker.dart';
export 'src/voices.dart';
