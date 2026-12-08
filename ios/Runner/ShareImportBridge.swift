import Darwin
import Flutter
import Foundation
import UIKit

private let conduitShareChannelName = "conduit/share_receiver_text"

func nativeSharedPayloadTypeIsText(_ type: Any?) -> Bool {
  if let type = type as? String {
    return type == "text" || type == "url"
  }
  if let type = type as? NSNumber {
    // JSON booleans bridge through NSNumber, where false.intValue is 0 and
    // true.intValue is 1. They are not valid share-media type codes.
    guard CFGetTypeID(type) != CFBooleanGetTypeID() else { return false }
    let value = type.intValue
    return value == 0 || value == 1 || value == 5
  }
  if let type = type as? Int {
    return type == 0 || type == 1 || type == 5
  }
  return false
}

/// Builds the acknowledgement-bearing payload only from a complete native
/// record. Returning content without its durable status identifier would make
/// the record impossible for Dart to acknowledge and permanently wedge the
/// pending-share signal.
func nativeValidatedShareImportPayload(
  rawItems: [[String: Any]],
  message: String?,
  status: [String: Any]?,
  shareStagingDirectoryPath: String?
) -> [String: Any]? {
  guard let id = (status?["id"] as? String)?
    .trimmingCharacters(in: .whitespacesAndNewlines),
    !id.isEmpty else {
    return nil
  }

  var textParts: [String] = []
  var seenText = Set<String>()
  var filePaths: [String] = []
  var seenFilePaths = Set<String>()

  func addText(_ value: String?) {
    let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let trimmed, !trimmed.isEmpty,
          seenText.insert(trimmed).inserted else { return }
    textParts.append(trimmed)
  }

  func addFilePath(_ value: String?) -> Bool {
    guard let value = value?.trimmingCharacters(
      in: .whitespacesAndNewlines
    ), !value.isEmpty else { return false }

    let path: String
    if value.lowercased().hasPrefix("file:") {
      guard let url = URL(string: value), url.isFileURL,
            url.host == nil || url.host?.isEmpty == true ||
              url.host?.lowercased() == "localhost" else {
        return false
      }
      path = url.standardizedFileURL.path
    } else {
      guard value.hasPrefix("/") else { return false }
      path = URL(fileURLWithPath: value).standardizedFileURL.path
    }
    guard !path.isEmpty, path.hasPrefix("/"),
          let rawRoot = shareStagingDirectoryPath,
          rawRoot.hasPrefix("/") else { return false }
    let root = URL(fileURLWithPath: rawRoot, isDirectory: true)
      .resolvingSymlinksInPath()
      .standardizedFileURL
    let candidate = URL(fileURLWithPath: path).standardizedFileURL
    let canonicalCandidate = candidate.resolvingSymlinksInPath()
      .standardizedFileURL
    guard canonicalCandidate.deletingLastPathComponent().path == root.path else {
      return false
    }
    var rootMetadata = stat()
    var candidateMetadata = stat()
    guard root.path.withCString({ lstat($0, &rootMetadata) }) == 0,
          rootMetadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
          candidate.path.withCString({ lstat($0, &candidateMetadata) }) == 0,
          candidateMetadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
      return false
    }
    if seenFilePaths.insert(canonicalCandidate.path).inserted {
      filePaths.append(canonicalCandidate.path)
    }
    return true
  }

  addText(message)
  for item in rawItems {
    // Every encoded media entry must carry both its type and content. Treat a
    // partially decoded map as corruption instead of silently returning an
    // unacknowledgeable or truncated handoff.
    guard item["type"] != nil,
          let value = item["path"] as? String ?? item["value"] as? String,
          !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return nil
    }
    if nativeSharedPayloadTypeIsText(item["type"]) {
      addText(value)
    } else {
      guard addFilePath(value) else { return nil }
    }
  }

  guard !textParts.isEmpty || !filePaths.isEmpty else { return nil }
  var payload: [String: Any] = [
    "id": id,
    "filePaths": filePaths,
  ]
  if !textParts.isEmpty {
    payload["text"] = textParts.joined(separator: "\n")
  }
  return payload
}

/// Hands payloads staged by the share extension in the app group to Dart.
final class ShareImportBridge: ConduitBridge {
  static let shared = ShareImportBridge()

  private var host: ConduitBridgeHost?
  private var shareImportChannel: FlutterMethodChannel?

  /// 问题7：App Group 不可用时（自签名/侧载），退到主 App 自己沙盒里的
  /// Application Support/ConduitShareFallback 作为 envelope/staging 容器。
  /// 扩展写不到这个目录，因此该模式下 payload 只能经剪贴板或 Open-in 进入，
  /// 由下面的 ingest 方法写入同一个本地容器后 publish 给 Dart。
  private static let fallbackContainerDirectoryName = "ConduitShareFallback"

  private init() {}

  /// 问题7：统一解析容器：优先 App Group，不可用时降级到本地容器。
  /// envelopeStore 与 staging 路径必须共用同一个容器，否则
  /// nativeValidatedShareImportPayload 的路径校验会失败。
  private var resolvedContainerURL: URL? {
    if let appGroup = host?.appGroupContainerURL {
      return appGroup
    }
    guard let applicationSupport = FileManager.default.urls(
      for: .applicationSupportDirectory, in: .userDomainMask
    ).first else { return nil }
    let local = applicationSupport.appendingPathComponent(
      Self.fallbackContainerDirectoryName, isDirectory: true
    )
    do {
      try FileManager.default.createDirectory(
        at: local, withIntermediateDirectories: true
      )
      return local
    } catch {
      return nil
    }
  }

  /// 问题7：每次取用都按当前容器新建 store。NativeShareEnvelopeStore 无自身
  /// 可变状态（全部落在文件 + POSIX 锁），重建是安全的，且能避免 lazy 缓存
  /// 在 host attach 之前定格为 nil。
  private func currentEnvelopeStore() -> NativeShareEnvelopeStore? {
    guard let container = resolvedContainerURL else { return nil }
    // 降级到本地容器时不迁移 App Group 遗留 defaults：那是共享容器专用
    // 的兼容路径，本地容器里没有对应的旧记录。
    let usesAppGroup = host?.appGroupContainerURL != nil
    return NativeShareEnvelopeStore(
      containerURL: container,
      legacyDefaults: usesAppGroup ? host?.appGroupUserDefaults : nil
    )
  }

  func attach(to host: ConduitBridgeHost) {
    self.host = host
    let shareImportChannel = FlutterMethodChannel(
      name: conduitShareChannelName,
      binaryMessenger: host.messenger
    )
    self.shareImportChannel = shareImportChannel
    shareImportChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }

      switch call.method {
      case "pendingShareImportStatus":
        result(self.pendingShareImportStatus())
      case "takePendingShareImportPayload":
        result(self.takePendingShareImportPayload())
      case "ackPendingShareImportPayload":
        let arguments = call.arguments as? [String: Any]
        result(self.acknowledgePendingShareImportPayload(
          id: arguments?["id"] as? String
        ))
      case "shareStagingDirectoryPath":
        result(self.shareStagingDirectoryPath())
      case "clearShareImportStatus":
        let arguments = call.arguments as? [String: Any]
        self.clearShareImportStatus(id: arguments?["id"] as? String)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// Tells Dart that the share extension staged a new payload.
  func notifyPayloadReady() {
    shareImportChannel?.invokeMethod("stagedSharePayloadReady", arguments: nil)
  }

  // MARK: - 问题7：App Group 降级双通道

  /// 问题7·通道①：从系统剪贴板摄取扩展写入的 base64 payload，落盘到
  /// 本地容器 staging，构造与 App Group 链路一致的 envelope 并通知 Dart。
  /// 输出仍是 {id, text, filePaths}，Dart 侧零改动。
  func ingestClipboardShare() {
    guard let payload = readClipboardPayload() else { return }
    // 防止误读其它 App 写入的同类 payload。
    guard payload.appBundleId == Bundle.main.bundleIdentifier else { return }
    guard UUID(uuidString: payload.id) != nil else { return }
    guard let stagingURL = shareStagingDirectoryURL() else { return }

    var items: [[String: Any]] = []
    var errors: [String] = []
    if let text = payload.text?.trimmingCharacters(in: .whitespacesAndNewlines),
       !text.isEmpty {
      items.append([
        "type": 0,
        "value": text,
        "mimeType": "text/plain",
      ])
    }

    var totalBytes = 0
    var fileCount = 0
    for file in payload.files {
      guard let data = Data(base64Encoded: file.base64), !data.isEmpty else {
        continue
      }
      guard data.count <= nativeShareClipboardSingleFileBytes,
            totalBytes + data.count <= nativeShareClipboardTotalBytes else {
        errors.append("\(file.name) 超过分享导入大小上限，已跳过；请用「打开方式」导入。")
        continue
      }
      totalBytes += data.count
      let ext = (file.name as NSString).pathExtension.isEmpty
        ? "dat" : (file.name as NSString).pathExtension
      guard let filename = nativeShareStagedFileName(
        importId: payload.id,
        itemId: UUID().uuidString.lowercased(),
        ordinal: items.count,
        originalName: file.name,
        fallbackExtension: ext
      ) else { continue }
      let destination = stagingURL.appendingPathComponent(filename)
      guard (try? data.write(to: destination)) != nil else { continue }
      items.append([
        "type": 4,
        "value": destination.absoluteString,
        "mimeType": file.mimeType ?? nativeShareMimeType(for: ext),
      ])
      fileCount += 1
    }

    guard !items.isEmpty else { return }
    publishIngest(
      importId: payload.id,
      items: items,
      message: nil,
      expectedFileCount: fileCount,
      errors: errors
    )
  }

  /// 问题7·通道②：接收「打开方式 / Open-in」传入的 file:// URL，复制文件
  /// 到本地 staging 后 publish。系统已把文件放进本 App 的 Inbox，可直接读。
  func ingestOpenInFiles(_ urls: [URL]) {
    let fileURLs = urls.filter { $0.isFileURL }
    guard !fileURLs.isEmpty else { return }

    let importId = UUID().uuidString.lowercased()
    guard let stagingURL = shareStagingDirectoryURL() else { return }

    var items: [[String: Any]] = []
    var errors: [String] = []
    var totalBytes = 0

    for (index, sourceURL) in fileURLs.enumerated() {
      let didAccess = sourceURL.startAccessingSecurityScopedResource()
      defer {
        if didAccess {
          sourceURL.stopAccessingSecurityScopedResource()
        }
      }
      guard let data = try? Data(contentsOf: sourceURL), !data.isEmpty else {
        errors.append("无法读取 \(sourceURL.lastPathComponent)")
        continue
      }
      guard data.count <= nativeShareClipboardSingleFileBytes,
            totalBytes + data.count <= nativeShareClipboardTotalBytes else {
        errors.append("\(sourceURL.lastPathComponent) 超过导入大小上限，已跳过。")
        continue
      }
      totalBytes += data.count
      let ext = sourceURL.pathExtension.isEmpty ? "dat" : sourceURL.pathExtension
      guard let filename = nativeShareStagedFileName(
        importId: importId,
        itemId: UUID().uuidString.lowercased(),
        ordinal: index,
        originalName: sourceURL.lastPathComponent,
        fallbackExtension: ext
      ) else { continue }
      let destination = stagingURL.appendingPathComponent(filename)
      guard (try? data.write(to: destination)) != nil else { continue }
      items.append([
        "type": 4,
        "value": destination.absoluteString,
        "mimeType": nativeShareMimeType(for: ext),
      ])
    }

    guard !items.isEmpty else { return }
    publishIngest(
      importId: importId,
      items: items,
      message: nil,
      expectedFileCount: items.count,
      errors: errors
    )
  }

  /// 问题7：读取并消费剪贴板 payload。仅接受带专用类型或专用前缀的内容，
  /// 读完清空，避免同一分享被重复导入，也尽量少污染用户剪贴板。
  private func readClipboardPayload() -> NativeShareClipboardPayload? {
    let pasteboard = UIPasteboard.general
    let raw = (pasteboard.value(
      forPasteboardType: nativeShareClipboardPasteboardType
    ) as? String) ?? pasteboard.string
    guard let raw, raw.hasPrefix(nativeShareClipboardPayloadMarker) else {
      return nil
    }
    let json = String(raw.dropFirst(nativeShareClipboardPayloadMarker.count))
    guard let data = json.data(using: .utf8),
          let payload = try? JSONDecoder().decode(
            NativeShareClipboardPayload.self, from: data
          ) else {
      return nil
    }
    pasteboard.setValue("", forPasteboardType: nativeShareClipboardPasteboardType)
    if pasteboard.string == raw {
      pasteboard.string = ""
    }
    return payload
  }

  private func shareStagingDirectoryURL() -> URL? {
    guard let path = shareStagingDirectoryPath() else { return nil }
    return URL(fileURLWithPath: path, isDirectory: true)
  }

  /// 问题7：把 ingest 得到的文件写入 envelopeStore 并通知 Dart。
  /// 先 beginImport 占位（in-progress），再 publish 终态，满足
  /// NativeShareEnvelopeStore.publish 对 status slot 的校验。
  private func publishIngest(
    importId: String,
    items: [[String: Any]],
    message: String?,
    expectedFileCount: Int,
    errors: [String]
  ) {
    guard let store = currentEnvelopeStore(),
          JSONSerialization.isValidJSONObject(items),
          let itemsJSON = try? JSONSerialization.data(withJSONObject: items) else {
      return
    }
    let base: [String: Any] = [
      "id": importId,
      "expectedFileCount": expectedFileCount,
      "errors": errors,
    ]
    var inProgress = base
    inProgress["isInProgress"] = true
    var terminal = base
    terminal["isInProgress"] = false
    guard let inProgressJSON = try? JSONSerialization.data(withJSONObject: inProgress),
          let terminalJSON = try? JSONSerialization.data(withJSONObject: terminal) else {
      return
    }
    do {
      try store.beginImport(id: importId, statusJSON: inProgressJSON)
      let published = try store.publish(
        id: importId,
        itemsJSON: itemsJSON,
        message: message?.isEmpty == true ? nil : message,
        statusJSON: terminalJSON
      )
      if published {
        notifyPayloadReady()
      }
    } catch {
      _ = try? store.clearStatus(id: importId)
    }
  }

  /// 问题7：常见扩展名到 MIME 的映射，避免为 ingest 引入新的 framework。
  private func nativeShareMimeType(for fileExtension: String) -> String {
    switch fileExtension.lowercased() {
    case "pdf": return "application/pdf"
    case "txt", "text", "md": return "text/plain"
    case "doc": return "application/msword"
    case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
    case "xls": return "application/vnd.ms-excel"
    case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
    case "ppt": return "application/vnd.ms-powerpoint"
    case "pptx": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
    case "png": return "image/png"
    case "jpg", "jpeg": return "image/jpeg"
    case "gif": return "image/gif"
    case "webp": return "image/webp"
    case "mp4": return "video/mp4"
    case "mov": return "video/quicktime"
    case "json": return "application/json"
    case "zip": return "application/zip"
    default: return "application/octet-stream"
    }
  }

  /// 问题7：优先 App Group，不可用时用主 App 本地容器。
  private func shareStagingDirectoryPath() -> String? {
    guard let container = resolvedContainerURL else { return nil }
    let directory = container.appendingPathComponent(
      nativeShareStagingDirectoryName,
      isDirectory: true
    )
    do {
      try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
      )
      let values = try directory.resourceValues(
        forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
      )
      guard values.isDirectory == true, values.isSymbolicLink != true else {
        return nil
      }
      return directory.resolvingSymlinksInPath().standardizedFileURL.path
    } catch {
      return nil
    }
  }

  private func pendingShareImportStatus() -> [String: Any]? {
    guard let store = currentEnvelopeStore(),
          let data = try? store.currentStatusJSON() else {
      return nil
    }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  private func clearShareImportStatus(id: String?) {
    guard let store = currentEnvelopeStore() else { return }
    _ = try? store.clearStatus(id: id)
  }

  private func takePendingShareImportPayload() -> [String: Any]? {
    guard let store = currentEnvelopeStore(),
          let snapshot = try? store.takeCurrent(),
          let rawItems = (try? JSONSerialization.jsonObject(
            with: snapshot.envelope.itemsJSON
          ))
      as? [[String: Any]],
      let status = (try? JSONSerialization.jsonObject(
        with: snapshot.statusJSON
      )) as? [String: Any],
      let payload = nativeValidatedShareImportPayload(
        rawItems: rawItems,
        message: snapshot.envelope.message,
        status: status,
        shareStagingDirectoryPath: shareStagingDirectoryPath()
      ) else {
      return nil
    }
    return payload
  }

  private func acknowledgePendingShareImportPayload(id: String?) -> Bool {
    guard let id, let store = currentEnvelopeStore() else { return false }
    return (try? store.acknowledge(id: id)) == true
  }
}
