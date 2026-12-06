import 'package:flutter/widgets.dart';

import '../../../shared/widgets/platform_ui/platform_ui.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/adaptive_route_shell.dart';

/// 致学超脑AI 启动等待页。
class SplashLauncherPage extends StatefulWidget {
  const SplashLauncherPage({super.key});

  @override
  State<SplashLauncherPage> createState() => _SplashLauncherPageState();
}

class _SplashLauncherPageState extends State<SplashLauncherPage> {
  bool _didPrecacheMarks = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_didPrecacheMarks) return;
    _didPrecacheMarks = true;
    precacheImage(const AssetImage('assets/icons/chaonao_ai.png'), context);
  }

  @override
  Widget build(BuildContext context) {
    return AdaptiveRouteShell(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Image(
              image: const AssetImage('assets/icons/chaonao_ai.png'),
              width: 96,
              height: 96,
              fit: BoxFit.contain,
            ),
            const SizedBox(height: 24),
            const Text(
              '致学超脑AI',
              style: TextStyle(
                fontSize: 32,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.5,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 10),
            const Text(
              '致学科技',
              style: TextStyle(fontSize: 18, letterSpacing: 0.8),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 28),
            SizedBox(
              width: 28,
              height: 28,
              child: AdaptiveProgressIndicator(
                strokeWidth: 2.5,
                color: context.conduitTheme.loadingIndicator,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
