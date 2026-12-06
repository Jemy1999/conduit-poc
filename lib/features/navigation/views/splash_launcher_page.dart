import 'package:flutter/widgets.dart';

import '../../../shared/widgets/platform_ui/platform_ui.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/adaptive_route_shell.dart';

/// PoC splash/waiting page with 超脑AI branding.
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
    precacheImage(const AssetImage('assets/icons/open_webui.png'), context);
    precacheImage(const AssetImage('assets/icons/hermes_agent.png'), context);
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
              '智竹超脑AI',
              style: TextStyle(
                fontSize: 26,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.5,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 10),
            const Text(
              'Bamboo Agent ‧ v0.13.3',
              style: TextStyle(fontSize: 14, letterSpacing: 0.6),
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
