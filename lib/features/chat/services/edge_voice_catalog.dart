/// 致学超脑AI · Edge TTS 音色目录（唯一事实源）。
///
/// 所有音色 ID、展示名、说明文案、默认音色与本机哨兵 ID 都只在本文件定义。
/// `emotional_server_speech.dart` 与原生设置面板均从这里读取，避免两处硬编码
/// 产生漂移。展示名严格按照产品确认的六项与顺序书写。
///
/// v4.4.12：新增 [EdgeVoice.stableId] 作为「展示/选中」的唯一 id。
/// [EdgeVoice.shortName] 只用于「合成」，允许多个条目共用同一个 shortName
/// （晓晓温柔女声与主播女声共用 zh-CN-XiaoxiaoNeural）。两者经
/// [EdgeVoiceCatalog.shortNameFor] 桥接，合成目标保持不变。
class EdgeVoice {
  const EdgeVoice({
    required this.stableId,
    required this.shortName,
    required this.displayName,
    required this.subtitle,
    this.isLocal = false,
  });

  /// 目录内唯一稳定 id，用作设置面板选项 id 与选中态持久化值。
  final String stableId;

  /// Edge TTS 的 shortName；本机音色使用 [EdgeVoiceCatalog.localVoiceId]。
  final String shortName;

  /// 设置面板中面向用户展示的名称。
  final String displayName;

  /// 设置面板中的简短说明。
  final String subtitle;

  /// 是否为设备系统语音（不走 Edge TTS）。
  final bool isLocal;

  @override
  String toString() =>
      'EdgeVoice($stableId, $shortName, $displayName)';
}

/// 音色目录与别名解析工具。
class EdgeVoiceCatalog {
  const EdgeVoiceCatalog._();

  /// 本机语音哨兵 ID（持久化用，保持旧值不破坏历史设置）。
  static const String localVoiceId = '__local_device__';

  /// 本机音色在目录中的唯一稳定 id。
  static const String localStableId = 'local';

  /// 晓晓温柔女声的唯一稳定 id。
  static const String xiaoxiaoGentleStableId = 'xiaoxiao_gentle';

  /// 主播女声的唯一稳定 id（与晓晓共用 shortName，但 stableId 不同）。
  static const String anchorFemaleStableId = 'anchor_female';

  static const String _yunxiStableId = 'yunxi';
  static const String _xiaoyiStableId = 'xiaoyi';
  static const String _anchorMaleStableId = 'anchor_male';

  static const String _xiaoxiaoId = 'zh-CN-XiaoxiaoNeural';
  static const String _yunxiId = 'zh-CN-YunxiNeural';
  static const String _xiaoyiId = 'zh-CN-XiaoyiNeural';
  static const String _yunyangId = 'zh-CN-YunyangNeural';

  /// 新用户默认音色。
  static const EdgeVoice defaultVoice = EdgeVoice(
    stableId: xiaoxiaoGentleStableId,
    shortName: _xiaoxiaoId,
    displayName: '晓晓温柔女声',
    subtitle: '温柔自然 · 新闻/小说，推荐',
  );

  /// 有序音色列表。前五项走 Edge TTS，最后一项走系统 TTS。
  ///
  /// “主播女声”与“晓晓温柔女声”共用 [_xiaoxiaoId] 这一 shortName，
  /// 但两者有各自唯一的 stableId（[anchorFemaleStableId] /
  /// [xiaoxiaoGentleStableId]），因此 picker 可分别选中且只有一个打勾。
  static const List<EdgeVoice> neuralVoices = <EdgeVoice>[
    defaultVoice,
    EdgeVoice(
      stableId: _yunxiStableId,
      shortName: _yunxiId,
      displayName: '云希自然男声',
      subtitle: '阳光自然 · 小说叙事',
    ),
    EdgeVoice(
      stableId: _xiaoyiStableId,
      shortName: _xiaoyiId,
      displayName: '萌萌甜梦女声',
      subtitle: '活泼甜美 · 童话/日常',
    ),
    EdgeVoice(
      stableId: anchorFemaleStableId,
      shortName: _xiaoxiaoId,
      displayName: '主播女声',
      subtitle: '端庄播报 · 新闻/小说',
    ),
    EdgeVoice(
      stableId: _anchorMaleStableId,
      shortName: _yunyangId,
      displayName: '主播男声',
      subtitle: '专业新闻播音',
    ),
    EdgeVoice(
      stableId: localStableId,
      shortName: localVoiceId,
      displayName: '本机',
      subtitle: '使用设备内置语音',
      isLocal: true,
    ),
  ];

  /// 按 shortName 精确查找目录条目；未找到返回 null。
  ///
  /// 保留旧行为：共用 shortName 时返回第一条（晓晓温柔女声），
  /// 供历史持久化的 shortName 值回退使用。
  static EdgeVoice? findByShortName(String shortName) {
    final normalized = shortName.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    for (final voice in neuralVoices) {
      if (voice.shortName.toLowerCase() == normalized) return voice;
    }
    return null;
  }

  /// 按唯一 stableId 查找目录条目；未找到返回 null。
  static EdgeVoice? findByStableId(String stableId) {
    final normalized = stableId.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    for (final voice in neuralVoices) {
      if (voice.stableId.toLowerCase() == normalized) return voice;
    }
    return null;
  }

  /// 判断 ID 是否属于本目录（兼容 stableId、shortName 与本机哨兵 ID）。
  static bool isKnownVoiceId(String voiceId) =>
      findByStableId(voiceId) != null || findByShortName(voiceId) != null;

  /// 将展示名、别名、stableId 或 shortName 解析为可交给合成器的 ID。
  ///
  /// stableId 只改变「选中哪一个条目」，不改变合成目标：主播女声的
  /// stableId `anchor_female` 仍解析到 `zh-CN-XiaoxiaoNeural`。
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
      if (normalized == voice.stableId.toLowerCase() ||
          normalized == voice.shortName.toLowerCase() ||
          normalized == voice.displayName.toLowerCase()) {
        return voice.shortName;
      }
    }
    return defaultVoice.shortName;
  }

  /// 将已解析的 ID 转回目录展示名；未知 ID 回退默认音色展示名。
  ///
  /// 保留旧行为（按 shortName 解析），供需兼容历史值调用方使用。
  static String displayNameFor(String? voiceId) {
    final resolved = resolveAlias(voiceId);
    return findByShortName(resolved)?.displayName ?? defaultVoice.displayName;
  }

  /// 按唯一 stableId 转展示名；兼容传入旧 shortName 值。
  ///
  /// 与 [displayNameFor] 的区别：主播女声的 stableId 会正确展示“主播女声”，
  /// 而不是回退到共用 shortName 的晓晓温柔女声。
  static String displayNameForStableId(String? stableId) {
    if (stableId == null) return defaultVoice.displayName;
    final voice = findByStableId(stableId) ?? findByShortName(resolveAlias(stableId));
    return voice?.displayName ?? defaultVoice.displayName;
  }

  /// 把 stableId / 展示名 / 别名 / 旧 shortName 统一解析为合成用 shortName。
  ///
  /// stableId 优先，确保「选中项」与「合成目标」一一对应；未知值回退晓晓。
  static String shortNameFor(String? idOrName) {
    if (idOrName == null) return defaultVoice.shortName;
    final byStableId = findByStableId(idOrName);
    if (byStableId != null) return byStableId.shortName;
    return resolveAlias(idOrName);
  }
}
