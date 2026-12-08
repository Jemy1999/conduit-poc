import Flutter
import UIKit

// FLUTTER HOST ONLY. Hosts the shared Flutter engine in the app's window
// scene. Other hosts have their own scene delegate and do not copy
// this file.

@objc class ConduitSceneDelegate: FlutterSceneDelegate {
  private weak var registeredFlutterEngine: FlutterEngine?

  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    guard
      let windowScene = scene as? UIWindowScene,
      let appDelegate = UIApplication.shared.delegate as? AppDelegate,
      let flutterEngine = appDelegate.ensureSharedFlutterEngine()
    else {
      super.scene(scene, willConnectTo: session, options: connectionOptions)
      handleInitialShareUrlContexts(connectionOptions.urlContexts)
      return
    }

    guard appDelegate.claimSharedFlutterWindowScene(windowScene) else {
      handleInitialShareUrlContexts(connectionOptions.urlContexts)
      UIApplication.shared.requestSceneSessionDestruction(
        session,
        options: nil
      ) { error in
        print("ConduitSceneDelegate: failed to discard extra app scene: \(error)")
      }
      return
    }

    let flutterViewController = FlutterViewController(
      engine: flutterEngine,
      nibName: nil,
      bundle: nil
    )
    _ = flutterViewController.loadDefaultSplashScreenView()
    _ = registerSceneLifeCycle(with: flutterEngine)
    registeredFlutterEngine = flutterEngine

    let window = UIWindow(windowScene: windowScene)
    window.rootViewController = flutterViewController
    self.window = window
    window.makeKeyAndVisible()

    // The connection options can't be filtered, so a stray sign-in redirect
    // that launched the app reaches the router, which drops it.
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    handleInitialShareUrlContexts(connectionOptions.urlContexts)
  }

  override func sceneDidDisconnect(_ scene: UIScene) {
    super.sceneDidDisconnect(scene)

    if let flutterEngine = registeredFlutterEngine {
      _ = unregisterSceneLifeCycle(with: flutterEngine)
      registeredFlutterEngine = nil
    }

    if let windowScene = scene as? UIWindowScene {
      (UIApplication.shared.delegate as? AppDelegate)?
        .releaseSharedFlutterWindowScene(windowScene)
    }
  }

  override func scene(
    _ scene: UIScene,
    openURLContexts URLContexts: Set<UIOpenURLContext>
  ) {
    let candidateContexts = URLContexts.filter { context in
      // A sign-in redirect only counts inside its browser session; one that
      // arrives here is stale or forged, and must not reach Flutter's router.
      !BrowserAuthBridge.isStrayCallback(context.url)
    }
    // 问题7·通道②：Open-in 可能一次传入多个文件，批量交给同一个 import，
    // 让它们在一条消息里作为多个附件出现。
    let openInURLs = candidateContexts.compactMap {
      $0.url.isFileURL ? $0.url : nil
    }
    if !openInURLs.isEmpty {
      ShareImportBridge.shared.ingestOpenInFiles(openInURLs)
    }
    let unhandledContexts = Set(candidateContexts.filter { context in
      !context.url.isFileURL && !handleShareUrl(context.url)
    })

    if !unhandledContexts.isEmpty {
      super.scene(scene, openURLContexts: unhandledContexts)
    }
  }

  private func handleInitialShareUrlContexts(
    _ urlContexts: Set<UIOpenURLContext>
  ) {
    // 问题7·通道②：冷启动时同样要处理 Open-in 多选的全部文件。
    let openInURLs = urlContexts.compactMap {
      $0.url.isFileURL ? $0.url : nil
    }
    if !openInURLs.isEmpty {
      ShareImportBridge.shared.ingestOpenInFiles(openInURLs)
    }
    for context in urlContexts where !context.url.isFileURL {
      _ = handleShareUrl(context.url)
    }
  }

  private func handleShareUrl(_ url: URL) -> Bool {
    // 问题7·通道②：Open-in 传入的 file:// URL，交给 bridge 复制到本地 staging。
    if url.isFileURL {
      ShareImportBridge.shared.ingestOpenInFiles([url])
      return true
    }
    guard let bundleIdentifier = Bundle.main.bundleIdentifier,
          url.absoluteString.hasPrefix("SharingMedia-\(bundleIdentifier)")
    else { return false }
    // 问题7·通道①：App Group 降级时主 App 主动从剪贴板摄取 payload。
    ShareImportBridge.shared.ingestClipboardShare()
    ShareImportBridge.shared.notifyPayloadReady()
    return true
  }
}
