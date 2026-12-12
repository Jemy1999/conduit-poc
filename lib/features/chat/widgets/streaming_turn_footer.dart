import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import 'package:conduit_core/models/chat_message.dart';

import '../../../core/services/haptic_service.dart';

import 'package:conduit_core/services/settings_service.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show streamingContentProvider;
import 'package:conduit_core/features/chat/providers/streaming_haptic_memory.dart';
import 'package:conduit_core/features/chat/views/chat_turn_render_state.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/markdown/renderer/markdown_style.dart';
import 'conduit_streaming_orbit.dart';
import 'thinking_status_label.dart';

/// The running footer's row: the height of a reply's action row, so the
/// settle swap between them is extent-neutral.
const double kStreamingTurnFooterRowHeight = 44;

class StreamingTurnFooter extends ConsumerStatefulWidget {
  const StreamingTurnFooter({
    super.key,
    required this.message,
    this.suppressStreamingHaptics = false,
    this.isStreaming,
  });

  final ChatMessage message;
  final bool suppressStreamingHaptics;

  /// 会话级流式状态，由时间线调用方传入，优先于消息自身残留的 isStreaming；
  /// 为空时保持旧行为（独立使用与测试）。
  final bool? isStreaming;

  @override
  ConsumerState<StreamingTurnFooter> createState() =>
      _StreamingTurnFooterState();
}

class _StreamingTurnFooterState extends ConsumerState<StreamingTurnFooter> {
  static const Duration _switchDuration = Duration(milliseconds: 200);
  static const Duration _labelSwitchDuration = Duration(milliseconds: 160);

  bool _disableAnimations = false;
  bool _didTriggerRunningHaptic = false;

  @override
  void didUpdateWidget(covariant StreamingTurnFooter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message.id != widget.message.id) {
      _didTriggerRunningHaptic = false;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _disableAnimations = context.reduceMotion;
  }

  void _syncRunningHaptic(bool shouldShow) {
    if (!shouldShow) {
      if (_didTriggerRunningHaptic) {
        ref
            .read(streamingHapticMemoryProvider)
            .rearmRunningIndicator(widget.message.id);
      }
      _didTriggerRunningHaptic = false;
      return;
    }
    if (_didTriggerRunningHaptic) {
      return;
    }
    _didTriggerRunningHaptic = true;
    final shouldTrigger = ref
        .read(streamingHapticMemoryProvider)
        .markFired(widget.message.id, StreamingHapticEvent.runningIndicator);
    if (!shouldTrigger) {
      return;
    }
    _streamingHaptic();
  }

  void _streamingHaptic() {
    final enabled =
        ref.read(streamingHapticsEnabledProvider) &&
        !widget.suppressStreamingHaptics;
    if (enabled) ConduitHaptics.lightImpact();
  }

  @override
  Widget build(BuildContext context) {
    // 致学超脑AI：queued/offline/stalled 虽然会在消息体显示 retry banner，
    // 但 running 态依然要保留「圆形图标 + 正在思考 + 读秒 + 三点波浪」常驻。
    // 旧逻辑用 !hasQueuedCompletion 把它整块抑制掉，网络一抖就变成空白，
    // 用户误以为后端停了；这里改为叠加显示，不再让 queued 抑制 footer。
    final shouldShow = shouldShowStreamingTurnFooter(
      message: widget.message,
      isStreaming: widget.isStreaming,
    );
    _syncRunningHaptic(shouldShow);
    final hasStreamedContent = ref.watch(
      streamingContentProvider.select(
        (content) => content != null && content.trim().isNotEmpty,
      ),
    );
    final showThinkingLabel =
        shouldShow &&
        shouldShowThinkingLabel(
          message: widget.message,
          hasStreamedContent: hasStreamedContent,
        );

    return AnimatedSwitcher(
      duration: _disableAnimations ? Duration.zero : _switchDuration,
      reverseDuration: _disableAnimations ? Duration.zero : _switchDuration,
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      layoutBuilder: (currentChild, previousChildren) {
        final children = <Widget>[...previousChildren, ?currentChild];
        if (children.isEmpty) {
          return const SizedBox.shrink();
        }
        return Stack(
          alignment: AlignmentDirectional.topStart,
          children: children,
        );
      },
      child: shouldShow
          ? KeyedSubtree(
              key: const ValueKey('typing'),
              child: SizedBox(
                width: double.infinity,
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Padding(
                    padding: EdgeInsets.only(
                      top: ConduitMarkdownStyle.fromTheme(context)
                          .paragraphSpacing,
                    ),
                    // As tall as the reply's action row (44 pt targets) that
                    // replaces it at settle, with the orbit centred where those
                    // glyphs will sit, so the swap moves nothing.
                    child: SizedBox(
                      height: kStreamingTurnFooterRowHeight,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          RepaintBoundary(
                            child: ConduitStreamingOrbit(
                              size: 28,
                              color: context.conduitTheme.textSecondary
                                  .withValues(alpha: 0.75),
                              animate: !_disableAnimations,
                            ),
                          ),
                          // 致学超脑AI：原有的 ConduitStreamingOrbit 本来就在转
                          // （5 节点 / 400ms 一拍），保留它；这里再于「正在思考」
                          // 文字前加一枚花瓣状 spinner（seam：iOS 为
                          // CupertinoActivityIndicator，Android 同为花瓣动画），
                          // 持续转动，让 running 状态一眼可见。Reduce Motion
                          // 时用 activity 构造仍会转，故直接省掉该枚图标。
                          if (!_disableAnimations)
                            Padding(
                              padding: const EdgeInsetsDirectional.only(start: 2),
                              child: AdaptiveProgressIndicator.activity(
                                radius: 9,
                                color: context.conduitTheme.loadingIndicator,
                              ),
                            ),
                          // 致学超脑AI：转圈与「正在思考」在 running 全程常驻，
                          // 中间正文、工具状态或文件出现都不收起，避免用户误以为
                          // 后端已停止响应。
                          Flexible(
                            child: AnimatedSwitcher(
                              duration: _disableAnimations
                                  ? Duration.zero
                                  : _labelSwitchDuration,
                              switchInCurve: Curves.easeOut,
                              switchOutCurve: Curves.easeIn,
                              layoutBuilder: (currentChild, previousChildren) =>
                                  Stack(
                                    alignment: AlignmentDirectional.centerStart,
                                    children: [
                                      ...previousChildren,
                                      ?currentChild,
                                    ],
                                  ),
                              child: showThinkingLabel
                                  ? Padding(
                                      key: const ValueKey(
                                        'streaming-turn-thinking-label',
                                      ),
                                      padding: const EdgeInsetsDirectional.only(
                                        start: Spacing.xs,
                                      ),
                                      child: ThinkingStatusLabel(
                                        startedAt: widget.message.timestamp,
                                        animate: !_disableAnimations,
                                      ),
                                    )
                                  : const SizedBox.shrink(
                                      key: ValueKey(
                                        'streaming-turn-thinking-label-empty',
                                      ),
                                    ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            )
          : const SizedBox.shrink(key: ValueKey('streaming-turn-footer-empty')),
    );
  }
}

@visibleForTesting
bool shouldShowStreamingTurnFooter({
  required ChatMessage message,
  bool? isStreaming,
}) {
  return chatTurnPhaseShowsRunningFooter(
    chatTurnPhaseForMessage(message, isStreaming: isStreaming),
  );
}

/// 致学超脑AI：用户要求「正在思考」在 running 全程常驻，不因中间正文、工具
/// 状态或文件出现而中断。调用方已用 [shouldShowStreamingTurnFooter] 限定为
/// running，这里直接常驻；转圈与读秒也同步保持活动。
@visibleForTesting
bool shouldShowThinkingLabel({
  required ChatMessage message,
  required bool hasStreamedContent,
}) {
  return true;
}
