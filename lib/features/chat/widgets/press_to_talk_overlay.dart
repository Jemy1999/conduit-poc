import 'dart:math' as math;
import 'package:flutter/widgets.dart';

/// 致学超脑AI · 全局长按语音面板。
///
/// 蓝色大圆角面板，顶部文案「松手发送，上移取消」，中间白色声波动画；
/// 上滑超过阈值后面板进入红色取消态。
class PressToTalkOverlay extends StatefulWidget {
  const PressToTalkOverlay({
    super.key,
    required this.canceling,
    required this.amplitude,
    required this.stateLabel,
  });

  final bool canceling;
  final double amplitude;
  final String stateLabel;

  @override
  State<PressToTalkOverlay> createState() => _PressToTalkOverlayState();
}

class _PressToTalkOverlayState extends State<PressToTalkOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.canceling
        ? const Color(0xFFD32F2F)
        : const Color(0xFF1E56C8);
    return Center(
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) {
          final phase = _controller.value * math.pi * 2;
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 28),
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(20),
              boxShadow: [
                BoxShadow(
                  color: color.withValues(alpha: 0.35),
                  blurRadius: 24,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  widget.canceling ? '松手取消，下滑继续' : '松手发送，上移取消',
                  style: const TextStyle(
                    color: Color(0xFFFFFFFF),
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 20),
                SizedBox(
                  height: 48,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: List.generate(9, (i) {
                      final wave = 6 +
                          (math.sin(phase + i * 0.6) * 0.5 + 0.5) *
                              30 *
                              (widget.amplitude.clamp(0.0, 1.0));
                      return Container(
                        width: 4,
                        height: wave,
                        margin: const EdgeInsets.symmetric(horizontal: 3),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFFFFFF),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      );
                    }),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  widget.stateLabel,
                  style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 16),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
