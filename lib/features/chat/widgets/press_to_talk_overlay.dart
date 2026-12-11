import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

/// 致学超脑AI · 全局长按语音面板（问题2）。
///
/// 贴住屏幕底部的一整块渐变区域（不是浮动小框），含「松手发送，上移取消」
/// 提示与白色声波动画。上缘叠加弧形高光渐变，取消态整块切换为红/橙渐变。
/// 渐变与底部安全区对齐，深色主题下依然醒目。
class PressToTalkOverlay extends StatefulWidget {
  const PressToTalkOverlay({
    super.key,
    required this.canceling,
    required this.amplitude,
    required this.stateLabel,
    this.transcribing = false,
  });

  final bool canceling;
  final double amplitude;
  final String stateLabel;

  /// 松手后云端正在识别整段录音：波形换成花瓣 spinner + 跳动三点。
  final bool transcribing;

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
    // 致学超脑AI：语音面板非取消态改为蓝色系渐变，上半部分叠蓝色半透明发光；
    // 取消态保持醒目红橙渐变，用户一眼可分辨「松手取消」。
    final List<Color> gradientColors = widget.canceling
        ? const <Color>[Color(0xFFFF7A6B), Color(0xFFE53935), Color(0xFFB71C1C)]
        : const <Color>[Color(0xFF5B9DFF), Color(0xFF2E7CF6), Color(0xFF1E5FD8)];

    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;
    // 深蓝底上用白字保证对比度（原青绿底用的深绿字在蓝色上不可读）。
    const Color textColor = Color(0xFFFFFFFF);
    // 致学超脑AI：松手后云端识别期间不显示静态「聆听」波形，切换为
    // 花瓣 spinner + 相位错开的跳动三点，明确告诉用户录音已发出、在识别。
    final recognizing = widget.transcribing && !widget.canceling;

    // 只挡住底部渐变区域，上半屏保持可点击（上滑取消手势仍由 composer 处理）。
    return Align(
      alignment: Alignment.bottomCenter,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) {
          final phase = _controller.value * math.pi * 2;
          final level = widget.amplitude.clamp(0.0, 1.0);
          // 致学超脑AI：弧形高光跟随取消态切换颜色，不改动声波与手势逻辑。
          final Color highlight = gradientColors.first;
          final double arcWidth = MediaQuery.sizeOf(context).width;
          return Container(
            width: double.infinity,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: gradientColors,
                stops: const <double>[0.0, 0.55, 1.0],
              ),
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(28),
                topRight: Radius.circular(28),
              ),
              boxShadow: <BoxShadow>[
                BoxShadow(
                  color: gradientColors.last.withValues(alpha: 0.35),
                  blurRadius: 24,
                  offset: const Offset(0, -6),
                ),
                // 致学超脑AI：额外叠一层柔和蓝色 glow，让顶部半透明发光更明显。
                BoxShadow(
                  color: highlight.withValues(alpha: 0.32),
                  blurRadius: 44,
                  spreadRadius: 2,
                  offset: const Offset(0, -12),
                ),
              ],
            ),
            child: Stack(
              alignment: Alignment.topCenter,
              children: <Widget>[
                // 顶部径向光晕：让弧带向下自然过渡到面板主色。
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: 132,
                  child: IgnorePointer(
                    child: Container(
                      decoration: BoxDecoration(
                        borderRadius: const BorderRadius.only(
                          topLeft: Radius.circular(28),
                          topRight: Radius.circular(28),
                        ),
                        gradient: RadialGradient(
                          center: Alignment.topCenter,
                          radius: 1.05,
                          colors: <Color>[
                            highlight.withValues(alpha: 0.78),
                            highlight.withValues(alpha: 0.0),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                // 椭圆底缘的高光弧带，形成致学式弧形渐变上缘。
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: 68,
                  child: IgnorePointer(
                    child: Container(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: <Color>[
                            highlight.withValues(alpha: 0.95),
                            highlight.withValues(alpha: 0.0),
                          ],
                        ),
                        borderRadius: BorderRadius.only(
                          topLeft: const Radius.circular(28),
                          topRight: const Radius.circular(28),
                          bottomLeft: Radius.elliptical(arcWidth / 2, 38),
                          bottomRight: Radius.elliptical(arcWidth / 2, 38),
                        ),
                        // 致学超脑AI：弧带下缘再补一层蓝色柔光，做「上半发光」。
                        boxShadow: <BoxShadow>[
                          BoxShadow(
                            color: highlight.withValues(alpha: 0.38),
                            blurRadius: 32,
                            offset: const Offset(0, 8),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.fromLTRB(24, 26, 24, 20 + bottomInset),
                  child: SizedBox(
                    width: double.infinity,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          widget.canceling ? '松手取消，上滑继续' : '松手发送，上移取消',
                          style: TextStyle(
                            color: textColor,
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 20),
                        if (recognizing)
                          SizedBox(
                            height: 52,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: <Widget>[
                                const AdaptiveProgressIndicator.activity(
                                  radius: 11,
                                  color: textColor,
                                ),
                                const SizedBox(width: 14),
                                ...List<Widget>.generate(3, (i) {
                                  final dotWave =
                                      math.sin(
                                        phase + i * (math.pi * 2 / 3),
                                      ) *
                                          0.5 +
                                      0.5;
                                  return Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                    ),
                                    child: Container(
                                      width: 8,
                                      height: 8,
                                      decoration: BoxDecoration(
                                        color: textColor.withValues(
                                          alpha: 0.25 + 0.75 * dotWave,
                                        ),
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                  );
                                }),
                              ],
                            ),
                          )
                        else
                          SizedBox(
                            height: 52,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: List<Widget>.generate(15, (i) {
                                // 中间高、两侧低的包络，叠加正弦波形成声波。
                                final envelope =
                                    0.35 +
                                    0.65 *
                                        math.sin((i + 1) / 16 * math.pi).abs();
                                final wave =
                                    8 +
                                    (math.sin(phase + i * 0.55) * 0.5 + 0.5) *
                                        34 *
                                        level *
                                        envelope;
                                return Container(
                                  width: 4,
                                  height: wave.clamp(8.0, 52.0),
                                  margin: const EdgeInsets.symmetric(
                                    horizontal: 3,
                                  ),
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
                          recognizing ? '正在识别...' : widget.stateLabel,
                          style: TextStyle(
                            color: textColor,
                            fontSize: 15,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
