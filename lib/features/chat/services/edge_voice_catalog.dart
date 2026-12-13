/// 致学超脑AI · Edge TTS 音色目录（唯一事实源）。
///
/// 所有音色 ID、展示名、说明文案、默认音色与本机哨兵 ID 都只在本文件定义。
/// `emotional_server_speech.dart` 与原生设置面板均从这里读取，避免两处硬编码
/// 产生漂移。展示名严格按照产品确认的六项与顺序书写。
class EdgeVoice {
  const EdgeVoice({
    required this.shortName,
    required this.displayName,
    required this.subtitle,
    this.isLocal = false,
  });

  /// Edge TTS 的 shortName；本机音色使用 [EdgeVoiceCatalog.localVoiceId]。
  final String shortName;

  /// 设置面板中面向用户展示的名称。
  final String displayName;

  /// 设置面板中的简短说明。
  final String subtitle;

  /// 是否为设备系统语音（不走 Edge TTS）。
  final bool isLocal;

  @override
  String toString() => 'EdgeVoice($shortName, $displayName)';
}

/// 音色目录与别名解析工具。
class EdgeVoiceCatalog {
  const EdgeVoiceCatalog._();

  /// 本机语音哨兵 ID。选中后由 TtsManager 走系统 TTS。
  static const String localVoiceId = '__local_device__';

  static const String _xiaoxiaoId = 'zh-CN-XiaoxiaoNeural';
  static const String _yunxiId = 'zh-CN-YunxiNeural';
  static const String _xiaoyiId = 'zh-CN-XiaoyiNeural';
  static const String _yunyangId = 'zh-CN-YunyangNeural';

  /// 新用户默认音色。
  static const EdgeVoice defaultVoice = EdgeVoice(
    shortName: _xiaoxiaoId,
    displayName: '晓晓温柔女声',
    subtitle: '温柔自然 · 新闻/小说，推荐',
  );

  /// 有序音色列表。前五项走 Edge TTS，最后一项走系统 TTS。
  ///
  /// “主播女声”与“晓晓温柔女声”共用 [ _xiaoxiaoId ]，这是产品确认的允许
  /// 行为：两者是目录中不同的展示条目，仅为播报语境说明不同。
  static const List<EdgeVoice> neuralVoices = <EdgeVoice>[
    defaultVoice,
    EdgeVoice(
      shortName: _yunxiId,
      displayName: '云希自然男声',
      subtitle: '阳光自然 · 小说叙事',
    ),
    EdgeVoice(
      shortName: _xiaoyiId,
      displayName: '萌萌甜梦女声',
      subtitle: '活泼甜美 · 童话/日常',
    ),
    EdgeVoice(
      shortName: _xiaoxiaoId,
      displayName: '主播女声',
      subtitle: '端庄播报 · 新闻/小说',
    ),
    EdgeVoice(
      shortName: _yunyangId,
      displayName: '主播男声',
      subtitle: '专业新闻播音',
    ),
    EdgeVoice(
      shortName: localVoiceId,
      displayName: '本机',
      subtitle: '使用设备内置语音',
      isLocal: true,
    ),
  ];

  /// 按 shortName 精确查找目录条目；未找到返回 null。
  static EdgeVoice? findByShortName(String shortName) {
    final normalized = shortName.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    for (final voice in neuralVoices) {
      if (voice.shortName.toLowerCase() == normalized) return voice;
    }
    return null;
  }

  /// 判断 ID 是否属于本目录（含本机哨兵 ID）。
  static bool isKnownVoiceId(String voiceId) =>
      findByShortName(voiceId) != null;

  /// 将展示名、别名或 shortName 解析为可交给合成器的 ID。
  ///
  /// 未知值一律回退到默认晓晓，保证不会出现未验证的 Edge 音色 ID。
  static String resolveAlias(String? name) {
    if (name == null) return defaultVoice.shortName;
    final normalized = name.trim().toLowerCase();
    if (normalized.isEmpty) return defaultVoice.shortName;

    // 产品确认的中文展示名与常用别名。别名只映射到已实测可用的 shortName。
    switch (normalized) {
      case '晓晓温柔女声':
      case '晓晓':
      case 'xiaoxiao':
        return _xiaoxiaoId;
      case '云希自然男声':
      case '云希':
      case 'yunxi':
        return _yunxiId;
      case '萌萌甜梦女声':
      case '萌萌':
      case '晓伊':
      case 'xiaoyi':
        return _xiaoyiId;
      case '主播女声':
        // 与晓晓共用底层音色，仅通过 subtitle 说明播报语境。
        return _xiaoxiaoId;
      case '主播男声':
      case '云扬':
      case 'yunyang':
        return _yunyangId;
      case '本机':
      case '本机语音':
      case 'local':
      case 'device':
        return localVoiceId;
    }

    for (final voice in neuralVoices) {
      if (normalized == voice.shortName.toLowerCase() ||
          normalized == voice.displayName.toLowerCase()) {
        return voice.shortName;
      }
    }
    return defaultVoice.shortName;
  }

  /// 将已解析的 ID 转回目录展示名；未知 ID 回退默认音色展示名。
  static String displayNameFor(String? voiceId) {
    final resolved = resolveAlias(voiceId);
    return findByShortName(resolved)?.displayName ?? defaultVoice.displayName;
  }
}
