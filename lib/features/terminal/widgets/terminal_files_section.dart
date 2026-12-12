import 'dart:async' show unawaited;
import 'dart:convert' show utf8;
import 'dart:io' show Directory, File, Platform;

import 'package:pdfrx/pdfrx.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../../chat/services/native_image_viewer_bridge.dart'
    show NativeImageFile, NativeImageViewerBridge;
import '../../../shared/services/raster_media_policy.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/adaptive_glass.dart';
import '../../../shared/utils/file_type_utils.dart';
import '../../../shared/utils/locale_display_formatters.dart';
import '../../../shared/utils/platform_scroll_physics.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/utils/utf16_sanitizer.dart';
import '../../../shared/widgets/adaptive_toolbar_components.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/utility_components.dart';
import '../controllers/terminal_browser_controller.dart'
    show TerminalBrowserOperationContext;
import '../controllers/terminal_coordinator.dart';
import '../models/terminal_models.dart';
import '../services/terminal_service.dart';
import 'terminal_section_components.dart';

class TerminalFilesSection extends StatelessWidget {
  const TerminalFilesSection({
    required this.coordinator,
    required this.scrollController,
    required this.selectedServer,
    required this.currentPath,
    required this.entries,
    required this.noServersConfigured,
    required this.loading,
    super.key,
  });

  final TerminalCoordinator coordinator;
  final ScrollController scrollController;
  final TerminalServerInfo? selectedServer;
  final String currentPath;
  final List<TerminalFileEntry> entries;
  final bool noServersConfigured;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    // 致学超脑AI：资料库只展示常用文件/目录，隐藏所有 . 开头的隐藏项
    // （含 . 与 ..）。过滤仅限展示层，不影响下载/预览等其他逻辑。
    final visibleEntries =
        entries.where((e) => !e.name.startsWith('.')).toList();
    // 致学超脑AI：资料库按修改/生成时间倒序（最新在前），文件夹和文件
    // 一并参与排序；没有时间的条目排在最后，同时间的保持服务端原顺序。
    visibleEntries.sort((a, b) {
      final aTime = a.modifiedAt?.millisecondsSinceEpoch ?? 0;
      final bTime = b.modifiedAt?.millisecondsSinceEpoch ?? 0;
      return bTime.compareTo(aTime);
    });
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final filesLabelStyle = AppTypography.labelStyle.copyWith(
      color: theme.textSecondary,
      fontWeight: FontWeight.w700,
    );

    return CustomScrollView(
      key: const PageStorageKey<String>('terminal_tab_files_scroll'),
      controller: scrollController,
      primary: false,
      physics: platformAlwaysScrollablePhysics(context),
      slivers: [
        SliverToBoxAdapter(
          child: SizedBox(height: sidebarTabContentTopPadding(context)),
        ),
        SliverToBoxAdapter(child: _buildPathCard(context, l10n)),
        const SliverToBoxAdapter(child: SizedBox(height: Spacing.md)),
        SliverToBoxAdapter(child: Text(l10n.files, style: filesLabelStyle)),
        const SliverToBoxAdapter(child: SizedBox(height: Spacing.xs)),
        if (loading)
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: Spacing.sm),
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: AdaptiveProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
          )
        else if (selectedServer == null)
          SliverToBoxAdapter(
            child: TerminalInfoCard(
              noServersConfigured
                  ? l10n.terminalNoServersConfigured
                  : l10n.terminalSelectServer,
            ),
          )
        else if (visibleEntries.isEmpty)
          SliverToBoxAdapter(child: TerminalInfoCard(l10n.terminalNoFiles))
        else
          DecoratedSliver(
            decoration: BoxDecoration(
              color: theme.surfaceContainer.withValues(alpha: 0.68),
              borderRadius: BorderRadius.circular(AppBorderRadius.card),
              border: Border.all(color: theme.cardBorder),
            ),
            sliver: SliverList(
              delegate: SliverChildBuilderDelegate(
                (context, index) => _buildEntryTile(
                  context,
                  l10n,
                  visibleEntries[index],
                  showDivider: index != visibleEntries.length - 1,
                ),
                childCount: visibleEntries.length,
              ),
            ),
          ),
        SliverToBoxAdapter(
          child: SizedBox(height: sidebarTabContentBottomPadding(context)),
        ),
      ],
    );
  }

  Widget _buildPathCard(BuildContext context, AppLocalizations l10n) {
    final theme = context.conduitTheme;
    final canInteract = selectedServer != null;
    final parentPath = parentTerminalPath(currentPath);
    final canGoUp = canInteract && parentPath != currentPath;

    return InsetGroupedSection(
      padding: const EdgeInsets.all(Spacing.md),
      color: theme.groupedSurfaceOnPage,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          TerminalIconActionButton(
            tooltip: l10n.back,
            iosIcon: CupertinoIcons.arrow_up,
            materialIcon: Icons.arrow_upward_rounded,
            onPressed: canGoUp
                ? () => coordinator.navigateTo(parentPath)
                : null,
          ),
          const SizedBox(width: Spacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.terminalCurrentPathLabel,
                  style: AppTypography.labelStyle.copyWith(
                    color: theme.textSecondary,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: Spacing.xs),
                SelectableText(
                  sanitizeUtf16(currentPath),
                  magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                  style: AppTypography.codeStyle.copyWith(
                    color: theme.codeText,
                  ),
                  contextMenuBuilder: AdaptiveTextSelectionMenu.editableText,
                ),
              ],
            ),
          ),
          const SizedBox(width: Spacing.xs),
          if (canInteract)
            AdaptiveTooltip(
              message: l10n.more,
              child: AdaptivePopupMenuButton.icon<String>(
                icon: conduitAdaptivePopupMenuIcon(
                  iosSymbol: 'ellipsis',
                  materialIcon: Icons.more_horiz_rounded,
                ),
                items: _buildPathDirectoryMenuItems(l10n),
                onSelected: (_, selected) =>
                    _handlePathAction(context, l10n, selected.value),
                buttonStyle: conduitSupportsNativeGlass()
                    ? PopupButtonStyle.glass
                    : PopupButtonStyle.plain,
                tint: theme.iconSecondary,
                size: TouchTarget.medium,
              ),
            )
          else
            SizedBox(width: TouchTarget.medium, height: TouchTarget.medium),
        ],
      ),
    );
  }

  Future<void> _handlePathAction(
    BuildContext context,
    AppLocalizations l10n,
    String? action,
  ) async {
    final operationContext = coordinator.captureOperationContext();
    if (operationContext == null) return;
    switch (action) {
      case 'upload':
        await coordinator.pickAndUploadFile(operationContext);
      case 'new-folder':
        final folderName = await ThemedDialogs.promptTextInput(
          context,
          title: l10n.newFolder,
          hintText: l10n.terminalFolderNameHint,
        );
        if (folderName != null && context.mounted) {
          await coordinator.createFolder(operationContext, folderName);
        }
      case 'home':
        // 致学超脑AI：主目录落到当前用户 ID 的 home（/home/{用户ID}），
        // 不再跳到无权限的根目录；解析失败才降级到根。
        final homePath = _userHomePathFromCurrent(currentPath);
        await coordinator.navigateTo(homePath ?? '/');
      case 'refresh':
        await coordinator.reloadBrowser();
      case null:
        return;
    }
  }

  Widget _buildEntryTile(
    BuildContext context,
    AppLocalizations l10n,
    TerminalFileEntry entry, {
    required bool showDivider,
  }) {
    final theme = context.conduitTheme;
    // 致学超脑AI：文件名下方显示小浅灰的「大小 · 本地化日期」，日期带年份，
    // 让用户能区分同名文件；目录仍显示其路径。
    final subtitle = entry.isDirectory
        ? entry.path
        : [
            if (entry.size != null)
              LocaleDisplayFormatters.bytes(context, entry.size!),
            if (entry.modifiedAt != null)
              LocaleDisplayFormatters.fileDate(context, entry.modifiedAt!),
          ].join(' · ');

    final extension = FileTypeUtils.extensionFromName(entry.name);

    return DecoratedBox(
      decoration: BoxDecoration(
        border: showDivider
            ? Border(
                bottom: BorderSide(
                  color: context.conduitTheme.dividerColor,
                  width: BorderWidth.thin,
                ),
              )
            : null,
      ),
      child: UtilityRow(
        preserveTrailingSemantics: true,
        padding: const EdgeInsets.all(Spacing.md),
        onTap: () => _openEntry(context, entry),
        // 致学超脑AI：文件左侧显示「彩色圆角方块 + 白色粗体后缀」徽章
        // （PNG 绿 / DOC 蓝 / PDF 红 / XLS 绿 / PPT 橙红 …），目录沿用文件夹图标。
        leading: entry.isDirectory
            ? Icon(UiUtils.folderIcon, color: theme.textSecondary)
            : _FileTypeBadge(extension: extension),
        title: sanitizeUtf16(entry.displayName),
        subtitle: subtitle.isEmpty ? null : sanitizeUtf16(subtitle),
        trailing: AdaptiveTooltip(
          message: l10n.more,
          child: AdaptivePopupMenuButton.icon<String>(
            icon: conduitAdaptivePopupMenuIcon(
              iosSymbol: 'ellipsis',
              materialIcon: Icons.more_horiz_rounded,
            ),
            items: _buildEntryMenuItems(l10n, entry),
            onSelected: (_, selected) =>
                _handleEntryAction(context, l10n, entry, selected.value),
            buttonStyle: conduitSupportsNativeGlass()
                ? PopupButtonStyle.glass
                : PopupButtonStyle.plain,
            size: TouchTarget.medium,
          ),
        ),
      ),
    );
  }

  Future<void> _openEntry(BuildContext context, TerminalFileEntry entry) async {
    if (entry.isDirectory) {
      await coordinator.navigateTo(entry.path);
      return;
    }
    await showTerminalFilePreview(context, coordinator, entry);
  }

  Future<void> _handleEntryAction(
    BuildContext context,
    AppLocalizations l10n,
    TerminalFileEntry entry,
    String? action,
  ) async {
    final operationContext = coordinator.captureOperationContext();
    if (operationContext == null) return;
    switch (action) {
      case 'download':
        await coordinator.downloadEntry(operationContext, entry);
      case 'rename':
        final newName = await ThemedDialogs.promptTextInput(
          context,
          title: l10n.rename,
          hintText: l10n.rename,
          initialValue: sanitizeUtf16(entry.name),
        );
        if (newName != null && context.mounted) {
          await coordinator.renameEntry(operationContext, entry, newName);
        }
      case 'delete':
        final confirmed = await ThemedDialogs.confirm(
          context,
          title: l10n.delete,
          message: sanitizeUtf16(entry.displayName),
          isDestructive: true,
        );
        if (confirmed && context.mounted) {
          await coordinator.deleteEntry(operationContext, entry);
        }
      // 致学超脑AI：移动到其他目录（可在目标目录新建文件夹）。
      case 'move':
        await _showMoveEntryDialog(context, l10n, operationContext, entry);
      case null:
        return;
    }
  }

  /// 致学超脑AI：显示「移动到…」对话框。服务端 /files/move 已支持，
  /// 目标目录默认从用户 home 开始，可在其中新建文件夹作为目标。
  Future<void> _showMoveEntryDialog(
    BuildContext context,
    AppLocalizations l10n,
    TerminalBrowserOperationContext operationContext,
    TerminalFileEntry entry,
  ) async {
    final initialDirectory =
        _userHomePathFromCurrent(operationContext.currentPath) ??
        operationContext.currentPath;
    final target = await ThemedDialogs.showCustom<String>(
      context: context,
      builder: (_) => _MoveEntryDialog(
        operationContext: operationContext,
        entry: entry,
        initialDirectory: initialDirectory,
      ),
    );
    if (target == null || !context.mounted) return;
    await coordinator.moveEntryTo(operationContext, entry, target);
  }

  List<AdaptivePopupMenuEntry> _buildPathDirectoryMenuItems(
    AppLocalizations l10n,
  ) {
    return [
      AdaptivePopupMenuItem<String>(
        value: 'upload',
        label: l10n.terminalUploadAction,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'arrow.up.doc',
          materialIcon: Icons.upload_file_rounded,
        ),
      ),
      AdaptivePopupMenuItem<String>(
        value: 'new-folder',
        label: l10n.newFolder,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'folder.badge.plus',
          materialIcon: Icons.create_new_folder_outlined,
        ),
      ),
      AdaptivePopupMenuItem<String>(
        value: 'home',
        label: l10n.terminalHomeAction,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'house',
          materialIcon: Icons.home_outlined,
        ),
      ),
      AdaptivePopupMenuItem<String>(
        value: 'refresh',
        label: l10n.retry,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'arrow.clockwise',
          materialIcon: Icons.refresh_rounded,
        ),
      ),
    ];
  }

  List<AdaptivePopupMenuEntry> _buildEntryMenuItems(
    AppLocalizations l10n,
    TerminalFileEntry entry,
  ) {
    return [
      if (!entry.isDirectory)
        AdaptivePopupMenuItem<String>(
          value: 'download',
          label: l10n.download,
          icon: conduitAdaptivePopupMenuIcon(
            iosSymbol: 'square.and.arrow.down',
            materialIcon: Icons.download_outlined,
          ),
        ),
      AdaptivePopupMenuItem<String>(
        value: 'rename',
        label: l10n.rename,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'pencil',
          materialIcon: Icons.edit_outlined,
        ),
      ),
      // 致学超脑AI：更多菜单增加「移动」入口。
      AdaptivePopupMenuItem<String>(
        value: 'move',
        label: l10n.move,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'folder',
          materialIcon: Icons.drive_file_move_outlined,
        ),
      ),
      AdaptivePopupMenuItem<String>(
        value: 'delete',
        label: l10n.delete,
        isDestructive: true,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'trash',
          materialIcon: Icons.delete_outline,
        ),
      ),
    ];
  }
}

/// 致学超脑AI：文件类型徽章——彩色圆角方块 + 白色粗体后缀标签。
///
/// 34×34 的尺寸适配 [UtilityRow] 在 iOS 下的 40pt leading 槽位；
/// 目录不使用本徽章，仍沿用中性色文件夹图标。
class _FileTypeBadge extends StatelessWidget {
  const _FileTypeBadge({required this.extension});

  /// 带前导点的小写后缀，如 `.png`。
  final String extension;

  @override
  Widget build(BuildContext context) {
    final label = FileTypeUtils.badgeLabelForExtension(extension);
    final color = FileTypeUtils.badgeColorForExtension(
      extension,
      fallback: const Color(0xFF78909C),
    );
    // 四字母后缀（WEBP/JSON…）缩小字号，保证在方块内完整显示。
    final fontSize = label.length > 3 ? 10.0 : 12.0;
    return Container(
      width: 34,
      height: 34,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(AppBorderRadius.sm),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.clip,
        style: TextStyle(
          color: Colors.white,
          fontSize: fontSize,
          fontWeight: FontWeight.w800,
          letterSpacing: -0.3,
          height: 1.0,
        ),
      ),
    );
  }
}

/// 致学超脑AI：资料库「移动到…」对话框。
///
/// 列出目标目录下的子目录，可进入子目录、新建文件夹作为目标，并把当前
/// 目录作为移动目标返回。列表用的是服务端已有的 `/files/list`，新建目录
/// 用的是 `/files/mkdir`，移动由 [TerminalCoordinator.moveEntryTo] 走
/// `/files/move`，因此不依赖任何新增后端接口。
class _MoveEntryDialog extends StatefulWidget {
  const _MoveEntryDialog({
    required this.operationContext,
    required this.entry,
    required this.initialDirectory,
  });

  final TerminalBrowserOperationContext operationContext;
  final TerminalFileEntry entry;
  final String initialDirectory;

  @override
  State<_MoveEntryDialog> createState() => _MoveEntryDialogState();
}

class _MoveEntryDialogState extends State<_MoveEntryDialog> {
  late String _directory;
  List<TerminalFileEntry> _directories = const <TerminalFileEntry>[];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _directory = ensureTerminalDirectoryPath(widget.initialDirectory);
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final operationContext = widget.operationContext;
    try {
      final entries = await operationContext.service.listFiles(
        operationContext.server,
        _directory,
        sessionScopeId: operationContext.sessionScopeId,
      );
      if (!mounted) return;
      final directories = entries
          .where((entry) => entry.isDirectory && !entry.name.startsWith('.'))
          .toList()
        ..sort((a, b) => a.displayName.compareTo(b.displayName));
      setState(() {
        _directories = directories;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _directories = const <TerminalFileEntry>[];
        _loading = false;
        _error = AppLocalizations.of(context)!.terminalFailedToLoadFiles;
      });
    }
  }

  Future<void> _createFolder() async {
    final l10n = AppLocalizations.of(context)!;
    final name = await ThemedDialogs.promptTextInput(
      context,
      title: l10n.newFolder,
      hintText: l10n.terminalFolderNameHint,
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    final operationContext = widget.operationContext;
    try {
      await operationContext.service.createDirectory(
        operationContext.server,
        joinTerminalPath(_directory, name.trim()),
        sessionScopeId: operationContext.sessionScopeId,
      );
    } catch (_) {
      if (!mounted) return;
      AdaptiveSnackBar.show(
        context,
        message: l10n.terminalFolderCreateFailed,
      );
      return;
    }
    await _load();
  }

  void _goUp() {
    final parent = parentTerminalPath(_directory);
    if (parent == _directory) return;
    setState(() => _directory = parent);
    unawaited(_load());
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final canGoUp = parentTerminalPath(_directory) != _directory;
    final Widget content = SizedBox(
      width: double.maxFinite,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              TerminalIconActionButton(
                tooltip: l10n.back,
                iosIcon: CupertinoIcons.arrow_up,
                materialIcon: Icons.arrow_upward_rounded,
                onPressed: canGoUp ? _goUp : null,
              ),
              const SizedBox(width: Spacing.sm),
              Expanded(
                child: Text(
                  sanitizeUtf16(_directory),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.codeStyle.copyWith(color: theme.codeText),
                ),
              ),
            ],
          ),
          const SizedBox(height: Spacing.sm),
          ConduitTextButton(text: l10n.newFolder, onPressed: _createFolder),
          const SizedBox(height: Spacing.xs),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: Spacing.md),
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: AdaptiveProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: Spacing.md),
              child: Text(
                _error!,
                style: AppTypography.bodyMediumStyle.copyWith(color: theme.error),
              ),
            )
          else if (_directories.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: Spacing.md),
              child: Text(
                l10n.terminalNoFiles,
                style: AppTypography.bodyMediumStyle.copyWith(
                  color: theme.textSecondary,
                ),
              ),
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 260),
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: _directories.length,
                itemBuilder: (context, index) {
                  final directory = _directories[index];
                  return ListTile(
                    leading: Icon(UiUtils.folderIcon, color: theme.textSecondary),
                    title: Text(sanitizeUtf16(directory.displayName)),
                    onTap: () {
                      setState(() => _directory = ensureTerminalDirectoryPath(
                        directory.path,
                      ));
                      unawaited(_load());
                    },
                  );
                },
              ),
            ),
        ],
      ),
    );
    return ThemedDialogs.buildBase(
      context: context,
      title: '${l10n.moveToFolder} · ${sanitizeUtf16(widget.entry.displayName)}',
      content: content,
      scrollable: true,
      actions: [
        ConduitTextButton(
          text: l10n.cancel,
          onPressed: () => Navigator.of(context).pop(),
        ),
        ConduitTextButton(
          text: l10n.move,
          isPrimary: true,
          onPressed: () => Navigator.of(context).pop(_directory),
        ),
      ],
    );
  }
}

/// 致学超脑AI：从当前路径稳健解析用户 home 目录 `/home/{用户ID}`。
/// 只接受以 `/home/<用户ID>` 开头的绝对路径；解析不出时返回 null，
/// 由调用方降级到根目录，避免落到无权限的 `/home` 或 `/`。
String? _userHomePathFromCurrent(String currentPath) {
  final match = RegExp(r'^/home/([^/]+)').firstMatch(currentPath);
  if (match == null) return null;
  final userId = match.group(1);
  if (userId == null || userId.isEmpty) return null;
  return '/home/$userId';
}

/// 致学超脑AI：把资料库文件字节写到系统临时目录并交给 iOS QuickLook。
/// 文件名务必保留原始扩展名（.pdf/.docx/.xlsx/.png ...），QuickLook 靠
/// 扩展名/UTI 识别文档类型；返回 false 表示未展示，调用方降级到 Flutter 预览。
Future<bool> _presentEntryWithQuickLook({
  required TerminalFileEntry entry,
  required List<int> bytes,
  String? fileNameOverride,
}) async {
  if (!Platform.isIOS) return false;
  final name = fileNameOverride ?? _quickLookFileName(entry.displayName);
  final title = fileNameOverride ?? entry.displayName;
  final target = File(
    '${Directory.systemTemp.path}/${DateTime.now().microsecondsSinceEpoch}_$name',
  );
  try {
    await target.writeAsBytes(bytes, flush: true);
    return await NativeImageViewerBridge.instance.present(
      files: [NativeImageFile(path: target.path, title: title)],
      initialIndex: 0,
    );
  } catch (_) {
    return false;
  }
}

/// 致学超脑AI：只有这些已知纯文本扩展名允许降级成 .txt 预览。
/// PDF/Word/Excel/图片等二进制格式一律不在白名单内，禁止文本转换导致格式丢失。
bool _isTextPreviewFileName(String name) {
  const textExtensions = <String>[
    '.txt', '.text', '.md', '.markdown', '.json', '.log', '.csv',
    '.yaml', '.yml', '.xml', '.ini', '.cfg', '.conf', '.toml',
    '.py', '.dart', '.js', '.jsx', '.ts', '.tsx', '.html', '.htm',
    '.css', '.scss', '.sh', '.bash', '.sql', '.properties', '.env',
  ];
  final lower = name.toLowerCase();
  for (final ext in textExtensions) {
    if (lower.endsWith(ext)) return true;
  }
  return false;
}

/// 只保留文件名里的合法字符并保留扩展名，避免路径分隔符和双写扩展名。
String _quickLookFileName(String displayName) {
  final sanitized = displayName
      .replaceAll(RegExp(r'[/\\:*?"<>|\x00-\x1F]'), '_')
      .trim();
  if (sanitized.isEmpty || sanitized == '.' || sanitized == '..') {
    return 'preview';
  }
  return sanitized;
}

Future<void> showTerminalFilePreview(
  BuildContext context,
  TerminalCoordinator coordinator,
  TerminalFileEntry entry, {
  int? page,
  bool Function()? isCurrent,
  void Function(ModalRoute<dynamic> route)? onShown,
}) async {
  final operationContext = coordinator.captureOperationContext();
  if (operationContext == null) return;
  // 致学超脑AI：iOS 走 /files/view 取原始字节，QuickLook 按真实扩展名保真预览；
  // 非 iOS 沿用 /files/read 的旧路径，保留原有 Flutter 降级预览。
  final useNativeViewer = NativeImageViewerBridge.instance.supportsNativeViewer;
  final preview = useNativeViewer
      ? await coordinator.readEntryBytes(operationContext, entry)
      : await coordinator.readEntry(operationContext, entry);
  if (preview == null || !context.mounted || isCurrent?.call() == false) {
    return;
  }

  // 致学超脑AI：原始字节写成带正确扩展名的临时文件交给系统 QuickLook 全屏
  // 保真预览（PDF/Word/Excel/图片均可缩放、分页），绝不再转成 TXT。
  // present 返回 false 时降级到下面的 Flutter 预览，绝不留空白。
  if (useNativeViewer &&
      preview.bytes != null &&
      preview.bytes!.isNotEmpty) {
    final shown = await _presentEntryWithQuickLook(
      entry: entry,
      bytes: preview.bytes!,
    );
    if (shown) return;
    if (!context.mounted) return;
  }

  // 致学超脑AI：仅真正的文本文件（扩展名白名单）才允许降级写成 .txt；
  // PDF/Word/Excel/图片等二进制文件禁止走文本分支，宁可提示不可用。
  if (useNativeViewer &&
      (preview.bytes == null || preview.bytes!.isEmpty) &&
      _isTextPreviewFileName(entry.displayName)) {
    final text = preview.text;
    if (text != null && text.isNotEmpty) {
      var name = _quickLookFileName(entry.displayName);
      if (!name.toLowerCase().endsWith('.txt')) name = '$name.txt';
      final shown = await _presentEntryWithQuickLook(
        entry: entry,
        bytes: utf8.encode(text),
        fileNameOverride: name,
      );
      if (shown) return;
      if (!context.mounted) return;
    }
  }

  // 致学超脑AI：QuickLook 失败后的 Flutter 降级——原始字节的文本文件按
  // 白名单解码回文本，避免 iOS 上文本预览变成“不可用”。二进制文件不解码。
  var fallbackPreview = preview;
  if (useNativeViewer &&
      fallbackPreview.text == null &&
      fallbackPreview.bytes != null &&
      _isTextPreviewFileName(entry.displayName)) {
    fallbackPreview = TerminalFileReadResult(
      fileName: fallbackPreview.fileName,
      contentType: fallbackPreview.contentType,
      bytes: fallbackPreview.bytes,
      text: utf8.decode(fallbackPreview.bytes!, allowMalformed: true),
    );
  }

  final l10n = AppLocalizations.of(context)!;

  final navigator = Navigator.of(context, rootNavigator: true);
  if (!navigator.mounted) return;
  final route = DialogRoute<void>(
    context: context,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: (dialogContext) {
      return ThemedDialogs.buildBase(
        context: dialogContext,
        title: sanitizeUtf16(entry.displayName),
        content: _terminalPreviewContent(
          dialogContext,
          l10n,
          fallbackPreview,
          page: page,
        ),
        actions: [
          ConduitTextButton(
            text: l10n.close,
            onPressed: () => Navigator.of(dialogContext).pop(),
          ),
          ConduitTextButton(
            text: l10n.download,
            onPressed: () {
              Navigator.of(dialogContext).pop();
              coordinator.downloadEntry(operationContext, entry);
            },
            isPrimary: true,
          ),
        ],
      );
    },
  );
  onShown?.call(route);
  await navigator.push(route);
}

Widget _terminalPreviewContent(
  BuildContext context,
  AppLocalizations l10n,
  TerminalFileReadResult preview, {
  int? page,
}) {
  final theme = context.conduitTheme;
  if (preview.contentType.split(';').first == 'application/pdf' &&
      preview.bytes != null) {
    return SizedBox(
      width: 520,
      height: 360,
      child: PdfViewer(
        PdfDocumentRefData(
          preview.bytes!,
          sourceName: preview.fileName,
          // A fresh read is a new file revision, even at the same server/path.
          key: PdfDocumentRefKey(preview.fileName, [preview.bytes!]),
        ),
        initialPageNumber: page != null && page > 0 ? page : 1,
        params: const PdfViewerParams(
          buildContextMenu: AdaptiveDocumentSelectionMenu.pdf,
        ),
      ),
    );
  }
  if (preview.isText) {
    return SizedBox(
      width: 520,
      height: 360,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.codeBackground,
          borderRadius: BorderRadius.circular(AppBorderRadius.standard),
          border: Border.all(color: theme.codeBorder),
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(Spacing.md),
          child: SelectableText(
            sanitizeUtf16(preview.text ?? ''),
            magnifierConfiguration: nativeIosTextMagnifierConfiguration,
            style: AppTypography.codeStyle.copyWith(color: theme.codeText),
            contextMenuBuilder: AdaptiveTextSelectionMenu.editableText,
          ),
        ),
      ),
    );
  }

  if (preview.isImage && preview.bytes != null) {
    final decodeTarget = RasterMediaPolicy.forBox(
      context,
      profile: RasterDecodeProfile.inline,
      logicalWidth: 520,
      logicalHeight: 360,
    );
    return SizedBox(
      width: 520,
      height: 360,
      child: InteractiveViewer(
        child: Image(
          image: RasterMediaPolicy.resizeProvider(
            MemoryImage(preview.bytes!),
            decodeTarget,
          ),
          fit: BoxFit.contain,
        ),
      ),
    );
  }

  return SizedBox(
    width: 420,
    child: Text(
      l10n.terminalPreviewUnavailable,
      style: AppTypography.bodyMediumStyle.copyWith(color: theme.textSecondary),
    ),
  );
}
