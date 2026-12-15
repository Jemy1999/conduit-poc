import 'package:edge_tts_local/src/drm.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // 下列期望值由 edge-tts 7.4.2 的权威实现
  // generate_sec_ms_gec_v2(unix_timestamp) 在 DRM.clock_skew_seconds = 0 下
  // 直接计算得到（TRUSTED_CLIENT_TOKEN = 6A5AA1D4EAFF4E9FB37E23D68491D6F4）。
  // 这是验证魔改 SHA-256 + CS64 移植是否逐字节正确的唯一可靠手段：
  // 标准 package:crypto 的 sha256 无法得到这些值。
  const vectors = <MapEntry<int, String>>[
    MapEntry<int, String>(
      1797319200,
      '3FCE28CDA4FFE057-73A8DE1FA95863492B6B981107DF3C33CE152E4D5EBE9C722C3CC2A11887DF48',
    ),
    MapEntry<int, String>(
      1700000000,
      '2CD23A2CA0B2595A-F3C846C370E05F9CC83ACC5F995C5F5D87A4D0F14CE8936A0F902E64099E38A2',
    ),
    MapEntry<int, String>(
      1600000000,
      '1F5E89103EC98A08-E69D008C1241797258F0EE06F56044C11FAEC4B60F95C6AB0DB3C5E79BE2F010',
    ),
    MapEntry<int, String>(
      0,
      '52BC7A17B50DFEC9-28C4394775C8751CD2F6859C030C06DB1489ACAB3B3A7651831FC26895177ED6',
    ),
  ];

  group('generateSecMsGec v2 确定性向量（对齐 edge-tts 7.4.2 drm.py）', () {
    for (final vector in vectors) {
      test('unixTimestamp=${vector.key} 输出与权威实现一致', () {
        expect(generateSecMsGec(vector.key), vector.value);
      });
    }

    test('同一 300 秒窗口内不同时间戳得到相同 token', () {
      const expected =
          '3FCE28CDA4FFE057-73A8DE1FA95863492B6B981107DF3C33CE152E4D5EBE9C722C3CC2A11887DF48';
      // 1797319200 恰好落在 300 秒窗口起点；+1 与 +60 秒仍在同一窗口。
      expect(generateSecMsGec(1797319201), expected);
      expect(generateSecMsGec(1797319260), expected);
    });

    test('token 格式为 <16 hex>-<64 hex> 且全大写', () {
      expect(
        generateSecMsGec(1797319200),
        matches(RegExp(r'^[0-9A-F]{16}-[0-9A-F]{64}$')),
      );
    });
  });

  group('辅助函数保持原有行为', () {
    test('generateMuid 生成 32 位大写十六进制', () {
      expect(generateMuid(), matches(RegExp(r'^[0-9A-F]{32}$')));
    });

    test('generateUuidHex 生成 32 位小写十六进制', () {
      expect(generateUuidHex(), matches(RegExp(r'^[0-9a-f]{32}$')));
    });
  });
}
