import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:conduit/features/chat/services/chat_artifact_preview.dart';
import 'package:conduit/features/chat/widgets/downloadable_link_tile.dart';

/// 产物卡片修复回归测试（v4.4.13 问题3）。
///
/// 锁定：① 下载/类型推断已下沉到统一入口；② 右上 open_in_new 箭头已绑定
/// onTap（此前是死区）；③ 点击后确实进入下载/预览流程并显示结果。
void main() {
  group('chat_artifact_preview 统一入口', () {
    test('inferContentType 覆盖 md/html/pdf/图片/mermaid', () {
      expect(inferContentType('报告.md'), 'text/markdown');
      expect(inferContentType('页面.HTML'), 'text/html');
      expect(inferContentType('合同.pdf'), 'application/pdf');
      expect(inferContentType('截图.png'), 'image/png');
      expect(inferContentType('流程图.mermaid'), 'text/plain');
      expect(inferContentType('未知.xyz'), 'text/plain');
    });

    test('safeArtifactFileName 清洗路径与非法字符', () {
      expect(safeArtifactFileName('a/b:c.md'), 'a_b_c.md');
      expect(safeArtifactFileName('  '), 'download');
    });
  });

  group('DownloadableLinkTile', () {
    testWidgets('右上 open_in_new 箭头绑定了 onTap（不再是死区）', (tester) async {
      await tester.pumpWidget(
        const ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: DownloadableLinkTile(
                name: '报告.md',
                url: 'https://example.com/报告.md',
              ),
            ),
          ),
        ),
      );

      final arrow = find.byIcon(Icons.open_in_new);
      expect(arrow, findsOneWidget);
      final gesture = find.ancestor(
        of: arrow,
        matching: find.byType(GestureDetector),
      ).first;
      expect(tester.widget<GestureDetector>(gesture).onTap, isNotNull);
    });

    testWidgets('点击右上箭头即进入下载/预览流程并展示结果', (tester) async {
      await tester.pumpWidget(
        const ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: DownloadableLinkTile(
                name: '流程图.mermaid',
                // 不可达地址：走统一入口的回退链后必然失败，验证点击已触发 _run。
                url: 'unsupported://artifact',
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.byIcon(Icons.open_in_new));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.textContaining('下载失败'), findsOneWidget);
    });
  });
}
