import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../navigation/controllers/sidebar_tab_behavior.dart';
import '../models/terminal_models.dart';
import '../providers/terminal_providers.dart';

void _selectTerminalTab(WidgetRef ref) {
  // 致学超脑AI：资料库 tab 只留文件视图。下拉切换入口移除后必须无条件
  // 回到 files，避免多服务器或上次停留 console 时进到终端控制台无法切回。
  ref
      .read(terminalSidebarPanelProvider.notifier)
      .setPanel(TerminalSidebarPanel.files);
}

void _deselectTerminalTab(WidgetRef ref) {
  ref
      .read(terminalSidebarPanelProvider.notifier)
      .setPanel(TerminalSidebarPanel.console);
}

/// 致学超脑AI：资料库 tab 不再提供「终端 / 文件」下拉切换入口，
/// 避免普通用户误入终端控制台；仅保留选中/取消选中时的面板行为。
const terminalSidebarTabBehavior = SidebarTabBehavior(
  onSelected: _selectTerminalTab,
  onDeselected: _deselectTerminalTab,
);
