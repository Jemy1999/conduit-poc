import AVFoundation
import MobileCoreServices
import UniformTypeIdentifiers
import UIKit

private let shareSchemePrefix = "SharingMedia"
private let shareAppGroupIdKey = "AppGroupId"
private let maxSharedFileCount = nativeShareMaximumFileCount
private let maxSharedItemCount = nativeShareMaximumItemCount
private let maxSharedImageBytes: Int64 = 20 * 1024 * 1024
private let maxSharedVideoBytes: Int64 = 250 * 1024 * 1024
private let maxSharedGenericFileBytes: Int64 = 100 * 1024 * 1024
private let maxSharedAggregateBytes: Int64 = 300 * 1024 * 1024
private let maxSharedTextBytes = nativeShareMaximumTextBytes
private let maxSharedUrlBytes = nativeShareMaximumURLBytes
private let preferredFileNameTimeout: TimeInterval = 2
private let linkedImageAddressTimeout: TimeInterval = 2
final class ShareLoadDeadline {
  private let lock = NSLock()
  private var active = true

  var isActive: Bool {
    lock.lock()
    let value = active
    lock.unlock()
    return value
  }

  @discardableResult
  func performIfActive(_ action: () -> Void) -> Bool {
    lock.lock()
    guard active else {
      lock.unlock()
      return false
    }
    action()
    lock.unlock()
    return true
  }

  @discardableResult
  func finish() -> Bool {
    lock.lock()
    guard active else {
      lock.unlock()
      return false
    }
    active = false
    lock.unlock()
    return true
  }
}

private struct SharedMediaFile: Codable {
  let value: String
  let mimeType: String?
  let thumbnail: String?
  let duration: Double?
  let message: String?
  let type: SharedMediaType

  init(
    value: String,
    mimeType: String? = nil,
    thumbnail: String? = nil,
    duration: Double? = nil,
    message: String? = nil,
    type: SharedMediaType
  ) {
    self.value = value
    self.mimeType = mimeType
    self.thumbnail = thumbnail
    self.duration = duration
    self.message = message
    self.type = type
  }
}

private enum SharedMediaType: Int, Codable, CaseIterable {
  case image = 2
  case video = 3
  case text = 0
  case file = 4
  case url = 1

  var toUTTypeIdentifier: String {
    switch self {
    case .image:
      return UTType.image.identifier
    case .video:
      return UTType.movie.identifier
    case .text:
      return UTType.text.identifier
    case .file:
      return UTType.fileURL.identifier
    case .url:
      return UTType.url.identifier
    }
  }

  var isFileBacked: Bool {
    switch self {
    case .image, .video, .file:
      return true
    case .text, .url:
      return false
    }
  }
}

private struct SupportedShareType {
  let mediaType: SharedMediaType
  let itemTypeIdentifier: String
}

/// A share that is only the address of an image, which is downloaded in
/// place of the link.
private struct SharedLinkedImage {
  let provider: NSItemProvider
  let url: URL
  /// The address as the provider loaded it, sent as the link on failure.
  let item: NSSecureCoding
}

private struct ShareLoadTask {
  let provider: NSItemProvider
  let supportedType: SupportedShareType
  let ordinal: Int
  let linkedImage: SharedLinkedImage?
}

final class ShareViewController: UIViewController {
  private var hostAppBundleIdentifier = ""
  private var appGroupId = ""
  private var didBeginLoading = false
  private var didOpenHostApp = false
  private var didFinishShare = false
  private let shareImportId = UUID().uuidString.lowercased()
  private var expectedImportFileCount = 0
  private var importErrors: [String] = []
  private var sharedMedia: [(ordinal: Int, media: SharedMediaFile)] = []
  private let sharedMediaLock = NSLock()
  private var stagedByteCount: Int64 = 0
  private let loadDeadline = ShareLoadDeadline()
  private var loadWatchdog: DispatchWorkItem?
  private var envelopeStore: NativeShareEnvelopeStore?
  private var ownsImportSlot = false
  private let envelopeQueue = DispatchQueue(
    label: "app.cogwheel.conduit.share-extension-envelope",
    qos: .utility
  )

  override func viewDidLoad() {
    super.viewDidLoad()
    view.isHidden = true
    loadIds()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)

    guard !didBeginLoading else { return }
    didBeginLoading = true
    resolveLinkedImage { [weak self] linkedImage in
      self?.loadSharedItems(linkedImage: linkedImage) { [weak self] in
        self?.completeShareLoading()
      }
    }
  }

  deinit {
    loadWatchdog?.cancel()
  }

  private func startLoadWatchdog(interval: TimeInterval) {
    guard loadWatchdog == nil else { return }
    let watchdog = DispatchWorkItem { [weak self] in
      guard let self, loadDeadline.isActive else { return }
      recordImportError("Share import timed out before every attachment finished loading.")
      completeShareLoading()
    }
    loadWatchdog = watchdog
    DispatchQueue.main.asyncAfter(
      deadline: .now() + interval,
      execute: watchdog
    )
  }

  private func completeShareLoading() {
    guard loadDeadline.finish() else { return }
    loadWatchdog?.cancel()
    loadWatchdog = nil
    let finish: () -> Void = { [weak self] in
      self?.saveAndRedirect()
    }
    if Thread.isMainThread {
      finish()
    } else {
      DispatchQueue.main.async(execute: finish)
    }
  }

  /// Loads the address of a share that is a single web address, and keeps
  /// it when it names an image to download instead of sending the link.
  ///
  /// This runs before the import is planned, so the download can be
  /// counted as a pending file and the app can open straight away.
  private func resolveLinkedImage(
    completion: @escaping (SharedLinkedImage?) -> Void
  ) {
    let inputItems = extensionContext?.inputItems.compactMap {
      $0 as? NSExtensionItem
    } ?? []
    guard let provider = nativeShareLoneLinkProvider(in: inputItems) else {
      completion(nil)
      return
    }
    // The sender already holds the address, so this is quick. A stalled
    // provider falls through to the usual link path.
    let lookup = ShareLoadDeadline()
    provider.loadItem(
      forTypeIdentifier: UTType.url.identifier
    ) { item, _ in
      guard lookup.finish() else { return }
      var linkedImage: SharedLinkedImage?
      if let item,
         let url = (item as? URL)
           ?? (item as? String).flatMap({ URL(string: $0) }),
         nativeShareLinkedImageQualifies(url) {
        linkedImage = SharedLinkedImage(
          provider: provider,
          url: url,
          item: item
        )
      }
      DispatchQueue.main.async {
        completion(linkedImage)
      }
    }
    DispatchQueue.main.asyncAfter(
      deadline: .now() + linkedImageAddressTimeout
    ) {
      guard lookup.finish() else { return }
      completion(nil)
    }
  }

  private func loadSharedItems(
    linkedImage: SharedLinkedImage?,
    completion: @escaping () -> Void
  ) {
    let inputItems = extensionContext?.inputItems.compactMap {
      $0 as? NSExtensionItem
    } ?? []
    var ordinal = 0
    var fileBackedCount = 0
    var discoveredFileBackedCount = 0
    var skippedForItemLimit = false
    var loadTasks: [ShareLoadTask] = []

    for item in inputItems {
      for attachment in item.attachments ?? [] {
        let attachmentImage = linkedImage?.provider === attachment
          ? linkedImage
          : nil
        guard let supportedType = supportedType(
          for: attachment,
          linkedImage: attachmentImage
        ) else { continue }
        guard loadTasks.count < maxSharedItemCount else {
          skippedForItemLimit = true
          continue
        }
        let type = supportedType.mediaType
        if type.isFileBacked {
          discoveredFileBackedCount += 1
          guard fileBackedCount < maxSharedFileCount else { continue }
        }
        if type.isFileBacked { fileBackedCount += 1 }

        let currentOrdinal = ordinal
        ordinal += 1
        loadTasks.append(ShareLoadTask(
          provider: attachment,
          supportedType: supportedType,
          ordinal: currentOrdinal,
          linkedImage: attachmentImage
        ))
      }
    }
    expectedImportFileCount = fileBackedCount
    if discoveredFileBackedCount > fileBackedCount {
      recordImportError("Only the first \(maxSharedFileCount) shared attachments were imported.")
    }
    if skippedForItemLimit {
      recordImportError("Only the first \(maxSharedItemCount) shared items were processed.")
    }
    startLoadWatchdog(
      interval: nativeShareLoadWatchdogInterval(
        totalItemCount: loadTasks.count,
        fileBackedItemCount: fileBackedCount
      )
    )
    guard let statusJSON = shareImportStatusJSON(isInProgress: true) else {
      recordImportError("Unable to reserve durable storage for this share.")
      DispatchQueue.main.async(execute: completion)
      return
    }

    // Claim the cross-process status slot before any provider starts. POSIX
    // lock admission and legacy migration can block behind the host process,
    // so keep them off the extension's main queue.
    envelopeQueue.async { [self] in
      // 问题7：App Group 不可用时 reserveShareImport 必然失败，但这是剪贴板
      // 降级模式，无需跨进程 status slot，视为已占位继续加载文件。
      let usesClipboardFallback = envelopeStore == nil
      let reserved = usesClipboardFallback || reserveShareImport(statusJSON: statusJSON)
      guard loadDeadline.isActive else {
        if reserved && !usesClipboardFallback {
          _ = try? envelopeStore?.clearStatus(id: shareImportId)
        }
        return
      }
      DispatchQueue.main.async { [self] in
        guard loadDeadline.isActive else {
          if reserved && !usesClipboardFallback {
            envelopeQueue.async { [self] in
              _ = try? envelopeStore?.clearStatus(id: shareImportId)
            }
          }
          return
        }
        guard reserved else {
          recordImportError("Unable to reserve durable storage for this share.")
          completion()
          return
        }
        ownsImportSlot = true
        // 问题7：剪贴板模式必须等载荷写进剪贴板后再唤醒主 App，否则主 App
        // 读到的是空剪贴板。只在 App Group 模式提前唤醒显示占位。
        if expectedImportFileCount > 0 && !usesClipboardFallback {
          openHostApp()
        }

        // Process providers serially. Share extensions have a tight memory
        // budget; concurrent providers can materialize multiple full files.
        loadTask(loadTasks, at: 0, completion: completion)
      }
    }
  }

  private func loadTask(
    _ tasks: [ShareLoadTask],
    at index: Int,
    completion: @escaping () -> Void
  ) {
    guard loadDeadline.isActive else { return }
    guard index < tasks.count else {
      DispatchQueue.main.async(execute: completion)
      return
    }
    let task = tasks[index]
    let done: () -> Void = { [weak self] in
      guard let self else { return }
      self.loadTask(tasks, at: index + 1, completion: completion)
    }

    if let linkedImage = task.linkedImage {
      loadLinkedImage(linkedImage, task: task, completion: done)
      return
    }

    if task.supportedType.mediaType.isFileBacked {
      loadFileBackedTask(task, completion: done)
      return
    }

    loadItemFallback(task, completion: done)
  }

  private func loadFileBackedTask(
    _ task: ShareLoadTask,
    completion: @escaping () -> Void
  ) {
    let identifier = task.supportedType.itemTypeIdentifier
    if UTType(identifier)?.conforms(to: .url) == true {
      // The sender registered no content type, only the file's URL. Loading
      // that type as a file stages the URL itself, so copy its target.
      loadReferencedFile(task, completion: completion)
      return
    }
    loadPreferredFileName(for: task.provider) { [weak self] preferredName in
      guard let self else { return }
      guard loadDeadline.isActive else { return }
      task.provider.loadFileRepresentation(
        forTypeIdentifier: identifier
      ) { [weak self] url, error in
        guard let self else { return }
        guard loadDeadline.isActive else { return }
        if let url {
          stageLoadedFile(
            at: url,
            task: task,
            preferredName: preferredName,
            completion: completion
          )
          return
        }
        loadInPlaceFileFallback(
          task,
          preferredName: preferredName,
          precedingError: error,
          completion: completion
        )
      }
    }
  }

  private func loadInPlaceFileFallback(
    _ task: ShareLoadTask,
    preferredName: String?,
    precedingError: Error?,
    completion: @escaping () -> Void
  ) {
    task.provider.loadInPlaceFileRepresentation(
      forTypeIdentifier: task.supportedType.itemTypeIdentifier
    ) { [weak self] url, _, error in
      guard let self else {
        completion()
        return
      }
      guard loadDeadline.isActive else { return }
      if let url {
        stageLoadedFile(
          at: url,
          task: task,
          preferredName: preferredName,
          completion: completion
        )
        return
      }
      recordFileBackedLoadError(error ?? precedingError)
      completion()
    }
  }

  /// Resolves the sender's file name when the item also references its file.
  /// File representations are named after their type instead.
  private func loadPreferredFileName(
    for provider: NSItemProvider,
    completion: @escaping (String?) -> Void
  ) {
    guard provider.hasItemConformingToTypeIdentifier(
      UTType.fileURL.identifier
    ) else {
      completion(provider.suggestedName)
      return
    }
    // The name is optional, so a slow lookup must not hold up the content
    // of this attachment or the ones queued behind it.
    let lookup = ShareLoadDeadline()
    let progress = provider.loadObject(ofClass: URL.self) { url, _ in
      guard lookup.finish() else { return }
      if let url, url.isFileURL {
        completion(url.lastPathComponent)
      } else {
        completion(provider.suggestedName)
      }
    }
    DispatchQueue.global(qos: .userInitiated).asyncAfter(
      deadline: .now() + preferredFileNameTimeout
    ) {
      guard lookup.finish() else { return }
      progress.cancel()
      completion(provider.suggestedName)
    }
  }

  private func loadReferencedFile(
    _ task: ShareLoadTask,
    completion: @escaping () -> Void
  ) {
    _ = task.provider.loadObject(ofClass: URL.self) { [weak self] url, error in
      guard let self else {
        completion()
        return
      }
      guard loadDeadline.isActive else { return }
      guard let url, url.isFileURL else {
        // 问题7：微信/WPS 有时只提供 data 表示而不给可读的文件 URL。
        // 直接读字节并落盘，避免附件被静默丢弃。
        task.provider.loadDataRepresentation(
          forTypeIdentifier: UTType.data.identifier
        ) { [weak self] data, dataError in
          guard let self else {
            completion()
            return
          }
          guard loadDeadline.isActive else { return }
          if let data {
            let suggested = task.provider.suggestedName ?? "shared-file"
            let ext = (suggested as NSString).pathExtension.isEmpty
              ? "bin"
              : (suggested as NSString).pathExtension
            stageData(
              data,
              originalName: suggested,
              fileExtension: ext,
              type: task.supportedType.mediaType,
              ordinal: task.ordinal
            )
            completion()
            return
          }
          recordFileBackedLoadError(error ?? dataError)
          completion()
        }
        return
      }
      stageFile(
        at: url,
        type: task.supportedType.mediaType,
        ordinal: task.ordinal
      )
      completion()
    }
  }

  private func loadLinkedImage(
    _ linkedImage: SharedLinkedImage,
    task: ShareLoadTask,
    completion: @escaping () -> Void
  ) {
    let download = NativeShareLinkedImageDownload(
      url: linkedImage.url,
      allowedBytes: min(maxSharedImageBytes, remainingAggregateBytes())
    )
    download.start { [weak self] result in
      defer {
        download.removeFile()
        completion()
      }
      guard let self else { return }
      guard loadDeadline.isActive else { return }
      guard let result else {
        // Anything that isn't a readable image arrives as the link, as it
        // did before images were downloaded.
        handleLoadedItem(
          linkedImage.item,
          type: .url,
          ordinal: task.ordinal
        )
        return
      }
      let fileExtension = result.type.preferredFilenameExtension ?? "png"
      stageFile(
        at: result.fileURL,
        originalName: nativeShareSourceFileName(
          loadedName: "Image.\(fileExtension)",
          preferredName: linkedImage.url.lastPathComponent
        ),
        type: .image,
        ordinal: task.ordinal
      )
    }
  }

  private func stageLoadedFile(
    at url: URL,
    task: ShareLoadTask,
    preferredName: String?,
    completion: @escaping () -> Void
  ) {
    if task.supportedType.mediaType == .image, isArchivedObject(at: url) {
      // An in-memory UIImage, as the screenshot editor shares, comes back as
      // a keyed archive under an image name. Its pixels need the item itself.
      if let size = fileSize(url),
         size > min(maxSharedImageBytes, remainingAggregateBytes()) {
        recordImportError("The shared image exceeds the share import size limit.")
        completion()
        return
      }
      loadInMemoryImage(
        task,
        preferredName: preferredName,
        completion: completion
      )
      return
    }
    stageFile(
      at: url,
      originalName: nativeShareSourceFileName(
        loadedName: url.lastPathComponent,
        preferredName: preferredName
      ),
      type: task.supportedType.mediaType,
      ordinal: task.ordinal
    )
    completion()
  }

  private func loadInMemoryImage(
    _ task: ShareLoadTask,
    preferredName: String?,
    completion: @escaping () -> Void
  ) {
    let identifier = task.supportedType.itemTypeIdentifier
    task.provider.loadItem(
      forTypeIdentifier: identifier
    ) { [weak self] item, error in
      defer { completion() }
      guard let self else { return }
      guard loadDeadline.isActive else { return }
      if let url = item as? URL, url.isFileURL, !isArchivedObject(at: url) {
        stageFile(at: url, type: .image, ordinal: task.ordinal)
        return
      }
      let encoded: (data: Data, fileExtension: String)?
      if let image = item as? UIImage {
        guard let result = nativeShareEncodedImage(
          image,
          typeIdentifier: identifier
        ) else {
          recordImportError("The shared image is too large to import.")
          return
        }
        encoded = result
      } else if let data = item as? Data,
                let type = nativeShareImageType(of: data) {
        encoded = (data, type.preferredFilenameExtension ?? "png")
      } else {
        encoded = nil
      }
      guard let encoded else {
        recordFileBackedLoadError(error)
        return
      }
      stageData(
        encoded.data,
        originalName: nativeShareSourceFileName(
          loadedName: "Image.\(encoded.fileExtension)",
          preferredName: preferredName
        ),
        fileExtension: encoded.fileExtension,
        type: .image,
        ordinal: task.ordinal
      )
    }
  }

  private func isArchivedObject(at url: URL) -> Bool {
    let didAccess = url.startAccessingSecurityScopedResource()
    defer {
      if didAccess {
        url.stopAccessingSecurityScopedResource()
      }
    }
    return nativeShareFileIsArchivedObject(at: url)
  }

  private func recordFileBackedLoadError(_ error: Error?) {
    if let error {
      recordImportError(
        "Could not import shared attachment: \(error.localizedDescription)"
      )
    } else {
      recordImportError("Could not import shared file attachment.")
    }
  }

  private func loadItemFallback(
    _ task: ShareLoadTask,
    completion: @escaping () -> Void
  ) {
    task.provider.loadItem(
      forTypeIdentifier: task.supportedType.itemTypeIdentifier
    ) { [weak self] data, error in
      defer { completion() }
      guard let self else { return }
      guard loadDeadline.isActive else { return }
      if let error {
        recordImportError("Could not import shared attachment: \(error.localizedDescription)")
        return
      }
      handleLoadedItem(
        data,
        type: task.supportedType.mediaType,
        ordinal: task.ordinal
      )
    }
  }

  private func supportedType(
    for attachment: NSItemProvider,
    linkedImage: SharedLinkedImage?
  ) -> SupportedShareType? {
    guard linkedImage == nil else {
      // Counted as a pending image, so the app opens with a placeholder
      // while it downloads.
      return SupportedShareType(
        mediaType: .image,
        itemTypeIdentifier: UTType.url.identifier
      )
    }
    return supportedType(for: attachment)
  }

  private func supportedType(for attachment: NSItemProvider) -> SupportedShareType? {
    for type in SharedMediaType.allCases {
      let identifier = type.toUTTypeIdentifier
      if attachment.hasItemConformingToTypeIdentifier(identifier) {
        return SupportedShareType(
          mediaType: type,
          itemTypeIdentifier: loadTypeIdentifier(
            for: type,
            matching: identifier,
            in: attachment
          )
        )
      }
    }

    let dataIdentifier = UTType.data.identifier
    if attachment.hasItemConformingToTypeIdentifier(dataIdentifier) {
      return SupportedShareType(
        mediaType: .file,
        itemTypeIdentifier: nativeShareContentTypeIdentifier(
          registeredTypeIdentifiers: attachment.registeredTypeIdentifiers,
          conformingTo: .data
        ) ?? dataIdentifier
      )
    }

    // 问题7：微信/WPS 有时只声明 public.item（或只给文件 URL），
    // 若不在最后兜底，附件会被静默跳过，用户看到「点了没反应」。
    let itemIdentifier = UTType.item.identifier
    if attachment.hasItemConformingToTypeIdentifier(itemIdentifier) {
      return SupportedShareType(
        mediaType: .file,
        itemTypeIdentifier: nativeShareContentTypeIdentifier(
          registeredTypeIdentifiers: attachment.registeredTypeIdentifiers,
          conformingTo: .data
        ) ?? UTType.fileURL.identifier
      )
    }

    return nil
  }

  /// File-backed items load the most specific content type the sender
  /// registered. A file matched only through `public.file-url` keeps that
  /// identifier and is copied from the file it points to.
  private func loadTypeIdentifier(
    for type: SharedMediaType,
    matching identifier: String,
    in attachment: NSItemProvider
  ) -> String {
    let category: UTType
    switch type {
    case .image:
      category = .image
    case .video:
      category = .movie
    case .file:
      category = .data
    case .text, .url:
      return identifier
    }
    return nativeShareContentTypeIdentifier(
      registeredTypeIdentifiers: attachment.registeredTypeIdentifiers,
      conformingTo: category
    ) ?? identifier
  }

  private func handleLoadedItem(
    _ data: NSSecureCoding?,
    type: SharedMediaType,
    ordinal: Int
  ) {
    guard loadDeadline.isActive else { return }
    switch type {
    case .text:
      if let text = data as? String {
        guard text.utf8.count <= maxSharedTextBytes else {
          recordImportError("Shared text is too large to import.")
          return
        }
        appendMedia(
          SharedMediaFile(value: text, mimeType: "text/plain", type: type),
          ordinal: ordinal
        )
      } else if let textData = data as? Data {
        guard textData.count <= maxSharedTextBytes else {
          recordImportError("Shared text is too large to import.")
          return
        }
        guard let text = String(data: textData, encoding: .utf8) else {
          recordImportError("Shared text could not be decoded.")
          return
        }
        appendMedia(
          SharedMediaFile(value: text, mimeType: "text/plain", type: type),
          ordinal: ordinal
        )
      }
    case .url:
      if let url = data as? URL {
        guard url.absoluteString.utf8.count <= maxSharedUrlBytes else {
          recordImportError("Shared URL is too large to import.")
          return
        }
        appendMedia(SharedMediaFile(value: url.absoluteString, type: type), ordinal: ordinal)
      } else if let text = data as? String {
        guard text.utf8.count <= maxSharedUrlBytes else {
          recordImportError("Shared URL is too large to import.")
          return
        }
        appendMedia(SharedMediaFile(value: text, type: type), ordinal: ordinal)
      }
    case .image, .video, .file:
      // File-backed providers are handled before this generic item path. Do
      // not materialize their payloads as Data or decoded images here.
      recordFileBackedLoadError(nil)
    }
  }

  private func stageFile(
    at sourceURL: URL,
    originalName: String? = nil,
    type: SharedMediaType,
    ordinal: Int
  ) {
    guard loadDeadline.isActive else { return }
    let didAccess = sourceURL.startAccessingSecurityScopedResource()
    defer {
      if didAccess {
        sourceURL.stopAccessingSecurityScopedResource()
      }
    }

    let name = originalName ?? sourceURL.lastPathComponent
    let maxBytes = maxSharedBytes(for: type, url: sourceURL)
    let remaining = remainingAggregateBytes()
    let allowedBytes = min(maxBytes, remaining)
    guard allowedBytes > 0 else {
      recordImportError("The shared attachments exceed the total import size limit.")
      return
    }
    if let size = fileSize(sourceURL), size > allowedBytes {
      recordImportError("\(name) exceeds the share import size limit.")
      return
    }
    guard let destinationURL = destinationURL(
      originalName: name,
      fallbackExtension: fallbackExtension(for: type),
      ordinal: ordinal
    ) else { return }
    guard let copiedBytes = copyFile(
      at: sourceURL,
      to: destinationURL,
      maxBytes: allowedBytes,
      isCancelled: { [weak self] in
        self?.loadDeadline.isActive != true
      }
    ) else {
      guard loadDeadline.isActive else { return }
      recordImportError("Could not import \(name).")
      return
    }

    // Preserve URL encoding. Decoding `%23`, `%3F`, or `%25` here can turn a
    // valid filename into a fragment/query delimiter or a different path.
    let stagedURL = destinationURL.absoluteString
    let media: SharedMediaFile
    if type == .video {
      media = SharedMediaFile(
        value: stagedURL,
        mimeType: destinationURL.mimeType(),
        duration: videoDuration(from: sourceURL),
        type: type
      )
    } else {
      media = SharedMediaFile(
        value: stagedURL,
        mimeType: destinationURL.mimeType(),
        type: type
      )
    }

    guard appendStagedMedia(media, ordinal: ordinal, byteCount: copiedBytes) else {
      try? FileManager.default.removeItem(at: destinationURL)
      return
    }
  }

  /// Stages in-memory bytes through the same limits and naming as a file.
  private func stageData(
    _ data: Data,
    originalName: String,
    fileExtension: String,
    type: SharedMediaType,
    ordinal: Int
  ) {
    guard loadDeadline.isActive else { return }
    let allowedBytes = min(maxSharedBytes(for: type), remainingAggregateBytes())
    guard Int64(data.count) <= allowedBytes else {
      recordImportError("\(originalName) exceeds the share import size limit.")
      return
    }
    let directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directoryURL) }
    let sourceURL = directoryURL.appendingPathComponent("item.\(fileExtension)")
    do {
      try FileManager.default.createDirectory(
        at: directoryURL,
        withIntermediateDirectories: true
      )
      try data.write(to: sourceURL)
    } catch {
      recordImportError("Could not import \(originalName).")
      return
    }
    stageFile(
      at: sourceURL,
      originalName: originalName,
      type: type,
      ordinal: ordinal
    )
  }

  @discardableResult
  private func appendMedia(_ media: SharedMediaFile, ordinal: Int) -> Bool {
    loadDeadline.performIfActive {
      sharedMediaLock.lock()
      sharedMedia.append((ordinal: ordinal, media: media))
      sharedMediaLock.unlock()
    }
  }

  private func appendStagedMedia(
    _ media: SharedMediaFile,
    ordinal: Int,
    byteCount: Int64
  ) -> Bool {
    loadDeadline.performIfActive {
      sharedMediaLock.lock()
      stagedByteCount += max(0, byteCount)
      sharedMedia.append((ordinal: ordinal, media: media))
      sharedMediaLock.unlock()
    }
  }

  private func loadIds() {
    guard
      let shareExtensionAppBundleIdentifier = Bundle.main.bundleIdentifier,
      let lastIndexOfPoint = shareExtensionAppBundleIdentifier.lastIndex(of: ".")
    else {
      return
    }

    hostAppBundleIdentifier = String(
      shareExtensionAppBundleIdentifier[..<lastIndexOfPoint]
    )
    let defaultAppGroupId = "group.\(hostAppBundleIdentifier)"
    appGroupId = (Bundle.main.object(forInfoDictionaryKey: shareAppGroupIdKey) as? String)
      ?? defaultAppGroupId
    if envelopeStore == nil,
       let container = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: appGroupId
       ) {
      envelopeStore = NativeShareEnvelopeStore(
        containerURL: container,
        legacyDefaults: UserDefaults(suiteName: appGroupId)
      )
    }
  }

  private func saveAndRedirect(message: String? = nil) {
    guard !didFinishShare else { return }
    didFinishShare = true

    // 问题7：App Group 不可用（envelopeStore == nil）时走剪贴板中转，
    // 不再静默 completeExtensionRequest（那正是「点了没反应」的根因）。
    guard let envelopeStore else {
      fallbackToClipboard(message: message)
      return
    }
    guard ownsImportSlot else {
      // The watchdog can expire while beginImport is still waiting on the
      // cross-process lock. Serialize completion behind that reservation and
      // remove only this import's status before the extension may terminate.
      let pendingStore = self.envelopeStore
      envelopeQueue.async { [self] in
        _ = try? pendingStore?.clearStatus(id: shareImportId)
        completeExtensionRequest()
      }
      return
    }

    let trimmedMessage = message?.trimmingCharacters(in: .whitespacesAndNewlines)
    var media = sortedMedia()
    var messageToStore = trimmedMessage
    if media.isEmpty, let trimmedMessage, !trimmedMessage.isEmpty {
      media = [
        SharedMediaFile(
          value: trimmedMessage,
          mimeType: "text/plain",
          type: .text
        ),
      ]
      messageToStore = nil
    }

    guard !media.isEmpty else {
      let statusJSON = shareImportStatusJSON(isInProgress: false)
      envelopeQueue.async { [self] in
        if let statusJSON {
          do {
            _ = try envelopeStore.finishWithoutPayload(
              id: shareImportId,
              statusJSON: statusJSON
            )
          } catch {
            _ = try? envelopeStore.clearStatus(id: shareImportId)
          }
        } else {
          _ = try? envelopeStore.clearStatus(id: shareImportId)
        }
        completeExtensionRequest()
      }
      return
    }

    let itemsJSON = toData(data: media)
    guard !itemsJSON.isEmpty,
          let statusJSON = shareImportStatusJSON(isInProgress: false) else {
      envelopeQueue.async { [self] in
        try? envelopeStore.cleanUnpublishedOwnedFiles(
          id: shareImportId,
          itemsJSON: itemsJSON
        )
        _ = try? envelopeStore.clearStatus(id: shareImportId)
        completeExtensionRequest()
      }
      return
    }
    envelopeQueue.async { [self] in
      do {
        let published = try envelopeStore.publish(
          id: shareImportId,
          itemsJSON: itemsJSON,
          message: messageToStore?.isEmpty == false ? messageToStore : nil,
          statusJSON: statusJSON
        )
        if published {
          DispatchQueue.main.async { [self] in
            redirectToHostApp()
          }
        } else {
          // A newer import owns the mutable status pointer. Never clear it
          // using this superseded extension's identifier.
          completeExtensionRequest()
        }
      } catch {
        try? envelopeStore.cleanUnpublishedOwnedFiles(
          id: shareImportId,
          itemsJSON: itemsJSON
        )
        // Publication failed before ownership crossed to Dart. Clear only
        // this exact status ID so the host cannot remain wedged on an
        // in-progress record. `clearStatus` is intentionally best effort.
        _ = try? envelopeStore.clearStatus(id: shareImportId)
        completeExtensionRequest()
      }
    }
  }

  /// 问题7：App Group 不可用时的兜底：把已 staged 的文件读成 base64，
  /// 连同文本一起写进系统剪贴板，再用 URL scheme 唤醒主 App。主 App 从
  /// 剪贴板摄取后 publish 到本地容器，Dart 侧无感知。
  private func fallbackToClipboard(message: String? = nil) {
    var media = sortedMedia()
    if media.isEmpty,
       let message,
       !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      media = [
        SharedMediaFile(
          value: message.trimmingCharacters(in: .whitespacesAndNewlines),
          mimeType: "text/plain",
          type: .text
        ),
      ]
    }

    var textParts: [String] = []
    var files: [NativeShareClipboardFile] = []
    var totalBytes = 0
    var skippedForSize = false

    for item in media {
      switch item.type {
      case .text, .url:
        textParts.append(item.value)
      case .image, .video, .file:
        guard let fileURL = URL(string: item.value), fileURL.isFileURL else {
          continue
        }
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
          continue
        }
        guard data.count <= nativeShareClipboardSingleFileBytes,
              totalBytes + data.count <= nativeShareClipboardTotalBytes else {
          skippedForSize = true
          continue
        }
        totalBytes += data.count
        let encoded = data.base64EncodedString()
        guard !encoded.isEmpty else { continue }
        files.append(NativeShareClipboardFile(
          name: displayNameFromStaged(fileURL.lastPathComponent),
          mimeType: item.mimeType,
          base64: encoded
        ))
      }
    }

    if skippedForSize {
      let notice = "【提示】部分文件超过 15MB（单个）/ 30MB（总计）的分享上限，已跳过。请改用「打开方式」导入完整文件。"
      textParts.insert(notice, at: 0)
    }

    guard !files.isEmpty || !textParts.isEmpty else {
      completeExtensionRequest()
      return
    }

    let payload = NativeShareClipboardPayload(
      id: shareImportId,
      appBundleId: hostAppBundleIdentifier,
      text: textParts.isEmpty ? nil : textParts.joined(separator: "\n"),
      files: files
    )
    guard let jsonData = try? JSONEncoder().encode(payload),
          let json = String(data: jsonData, encoding: .utf8) else {
      completeExtensionRequest()
      return
    }

    let raw = nativeShareClipboardPayloadMarker + json
    let pasteboard = UIPasteboard.general
    pasteboard.setValue(raw, forPasteboardType: nativeShareClipboardPasteboardType)
    pasteboard.string = raw

    // 问题7：载荷写入剪贴板后再唤醒主 App，确保对方读得到。
    redirectToHostApp()
  }

  /// 问题7：去掉 staging 文件名前缀 <importId>-<itemId>-<ordinal>-，
  /// 还原用户可见的原始文件名。
  private func displayNameFromStaged(_ name: String) -> String {
    let pattern = "^[0-9a-fA-F-]{36}-[0-9a-fA-F-]{36}-[0-9]+-"
    guard let range = name.range(of: pattern, options: .regularExpression) else {
      return name
    }
    let result = String(name[range.upperBound...])
    return result.isEmpty ? name : result
  }

  private func completeExtensionRequest() {
    let complete: () -> Void = { [self] in
      extensionContext?.completeRequest(
        returningItems: [],
        completionHandler: nil
      )
    }
    if Thread.isMainThread {
      complete()
    } else {
      DispatchQueue.main.async(execute: complete)
    }
  }

  private func sortedMedia() -> [SharedMediaFile] {
    sharedMediaLock.lock()
    let media = sharedMedia.sorted { $0.ordinal < $1.ordinal }.map(\.media)
    sharedMediaLock.unlock()
    return media
  }

  /// 真·根因修复：`extensionContext.open(_:completionHandler:)` 是异步的。
  /// 旧实现发出 open 后立即 `completeRequest`，系统随即终止扩展进程，
  /// open 的 completion 与 responder 兜底都来不及执行——用户看到的就是
  /// 「一闪而过、主 App 根本没被唤起」。因此把「结束扩展」交给打开动作的
  /// 完成回调驱动，并加超时兜底，保证任何情况下扩展都会收尾。
  ///
  /// - parameter completion: 打开动作结束（成功、失败或超时）后在主线程回调。
  private func openHostApp(completion: @escaping () -> Void = {}) {
    let finishOnMain = {
      if Thread.isMainThread {
        completion()
      } else {
        DispatchQueue.main.async(execute: completion)
      }
    }
    guard !didOpenHostApp else {
      finishOnMain()
      return
    }
    didOpenHostApp = true

    loadIds()
    guard let url = URL(string: "\(shareSchemePrefix)-\(hostAppBundleIdentifier):share") else {
      finishOnMain()
      return
    }
    // 微信/WPS 的文档分享宿主里 extensionContext.open 可能静默失败。
    // 传回调感知结果，失败后再走 responder 链的 openURL: 兜底；两条路都失败时
    // 载荷仍留在 App Group envelope 或剪贴板，主 App 下次启动会摄取。
    // 关键：无论成功失败，都要等回调返回后才通知外层结束扩展。
    if let context = extensionContext,
       context.responds(to: sel_registerName("open:completionHandler:")) {
      context.open(url) { success in
        if !success {
          DispatchQueue.main.async { [weak self] in
            self?.tryOpenURLViaResponder(url)
          }
        }
        finishOnMain()
      }
      return
    }
    tryOpenURLViaResponder(url)
    finishOnMain()
  }

  /// responder 链兜底回跳主 App（扩展进程里没有 UIApplication.shared）。
  private func tryOpenURLViaResponder(_ url: URL) {
    let selectorOpenURL = sel_registerName("openURL:")
    var responder: UIResponder? = self
    while let current = responder {
      if current.responds(to: selectorOpenURL) {
        _ = current.perform(selectorOpenURL, with: url)
        return
      }
      responder = current.next
    }
  }

  /// 载荷落盘完成后唤起主 App，并在打开动作真正收尾后再结束扩展请求。
  /// 超时兜底避免个别宿主既不回调 open、又不响应 responder 时扩展被挂起。
  private func redirectToHostApp() {
    var didComplete = false
    let completeOnce: () -> Void = { [weak self] in
      guard !didComplete else { return }
      didComplete = true
      self?.completeExtensionRequest()
    }
    openHostApp(completion: completeOnce)
    DispatchQueue.main.asyncAfter(
      deadline: .now() + 3,
      execute: completeOnce
    )
  }

  private func recordImportError(_ message: String) {
    loadDeadline.performIfActive {
      sharedMediaLock.lock()
      if !importErrors.contains(message) {
        importErrors.append(message)
      }
      sharedMediaLock.unlock()
    }
  }

  private func shareImportStatusJSON(isInProgress: Bool) -> Data? {
    sharedMediaLock.lock()
    let errors = importErrors
    sharedMediaLock.unlock()
    let payload: [String: Any] = [
      "id": shareImportId,
      "expectedFileCount": expectedImportFileCount,
      "isInProgress": isInProgress,
      "errors": errors,
    ]
    guard JSONSerialization.isValidJSONObject(payload),
          let data = try? JSONSerialization.data(withJSONObject: payload)
    else {
      return nil
    }
    return data
  }

  private func reserveShareImport(statusJSON: Data) -> Bool {
    guard let envelopeStore else {
      return false
    }
    do {
      try envelopeStore.beginImport(
        id: shareImportId,
        statusJSON: statusJSON
      )
      return true
    } catch {
      return false
    }
  }

  private func destinationURL(
    originalName: String?,
    fallbackExtension: String,
    ordinal: Int
  ) -> URL? {
    // 问题7：App Group 不可用时降级到扩展自己的临时目录。这里的 staged
    // 文件只用于本轮 saveAndRedirect 读取并 base64 编码进剪贴板，扩展结束后
    // 由系统清理即可，不要求跨进程持久。
    let containerURL: URL
    if let appGroupURL = FileManager.default
      .containerURL(forSecurityApplicationGroupIdentifier: appGroupId) {
      containerURL = appGroupURL
    } else {
      containerURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("chaonao-share-inbox", isDirectory: true)
        .appendingPathComponent(shareImportId, isDirectory: true)
    }
    let directoryURL = containerURL.appendingPathComponent(
      nativeShareStagingDirectoryName,
      isDirectory: true
    )
    do {
      try FileManager.default.createDirectory(
        at: directoryURL,
        withIntermediateDirectories: true
      )
    } catch {
      return nil
    }

    let itemId = UUID().uuidString.lowercased()
    guard let filename = nativeShareStagedFileName(
      importId: shareImportId,
      itemId: itemId,
      ordinal: ordinal,
      originalName: originalName,
      fallbackExtension: fallbackExtension
    ) else { return nil }
    return directoryURL.appendingPathComponent(filename)
  }

  private func fileSize(_ url: URL) -> Int64? {
    if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
       let fileSize = values.fileSize {
      return Int64(fileSize)
    }

    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
          let size = attributes[.size] as? NSNumber else {
      return nil
    }
    return size.int64Value
  }

  private func copyFile(
    at srcURL: URL,
    to dstURL: URL,
    maxBytes: Int64,
    isCancelled: () -> Bool
  ) -> Int64? {
    do {
      if FileManager.default.fileExists(atPath: dstURL.path) {
        try FileManager.default.removeItem(at: dstURL)
      }
      FileManager.default.createFile(atPath: dstURL.path, contents: nil)
      let input = try FileHandle(forReadingFrom: srcURL)
      let output = try FileHandle(forWritingTo: dstURL)
      defer {
        try? input.close()
        try? output.close()
      }

      var copiedBytes: Int64 = 0
      while true {
        guard !isCancelled() else {
          try? FileManager.default.removeItem(at: dstURL)
          return nil
        }
        let chunk = try input.read(upToCount: 64 * 1024) ?? Data()
        if chunk.isEmpty { break }
        copiedBytes += Int64(chunk.count)
        if copiedBytes > maxBytes {
          try? FileManager.default.removeItem(at: dstURL)
          return nil
        }
        try output.write(contentsOf: chunk)
      }
      guard !isCancelled() else {
        try? FileManager.default.removeItem(at: dstURL)
        return nil
      }
      return copiedBytes
    } catch {
      try? FileManager.default.removeItem(at: dstURL)
      return nil
    }
  }

  private func videoDuration(from url: URL) -> Double? {
    let asset = AVAsset(url: url)
    let duration = (CMTimeGetSeconds(asset.duration) * 1000).rounded()
    return duration.isFinite ? duration : nil
  }

  private func maxSharedBytes(for type: SharedMediaType, url: URL? = nil) -> Int64 {
    if type == .image {
      return maxSharedImageBytes
    }
    if type == .file,
       let url,
       UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true {
      return maxSharedImageBytes
    }
    switch type {
    case .video:
      return maxSharedVideoBytes
    case .file:
      return maxSharedGenericFileBytes
    case .image:
      return maxSharedImageBytes
    case .text, .url:
      return 0
    }
  }

  private func remainingAggregateBytes() -> Int64 {
    sharedMediaLock.lock()
    let remaining = max(0, maxSharedAggregateBytes - stagedByteCount)
    sharedMediaLock.unlock()
    return remaining
  }

  private func fallbackExtension(for type: SharedMediaType) -> String {
    switch type {
    case .image:
      return "png"
    case .video:
      return "mp4"
    case .text:
      return "txt"
    case .file:
      return "dat"
    case .url:
      return "url"
    }
  }

  private func toData(data: [SharedMediaFile]) -> Data {
    (try? JSONEncoder().encode(data)) ?? Data()
  }
}

private extension URL {
  func mimeType() -> String {
    UTType(filenameExtension: pathExtension)?.preferredMIMEType
      ?? "application/octet-stream"
  }
}

private extension UIImage {
  func preparingThumbnailSide(_ maxSide: CGFloat) -> UIImage? {
    // UIImage.size follows its display orientation; multiplying by scale
    // recovers oriented pixel dimensions without distorting rotated photos.
    let pixelWidth = size.width * scale
    let pixelHeight = size.height * scale
    guard pixelWidth > 0, pixelHeight > 0 else { return nil }
    let resizeScale = min(maxSide / pixelWidth, maxSide / pixelHeight, 1)
    if resizeScale >= 1 { return self }
    let target = CGSize(
      width: max(1, floor(pixelWidth * resizeScale)),
      height: max(1, floor(pixelHeight * resizeScale))
    )
    let format = UIGraphicsImageRendererFormat()
    // `target` is expressed in output pixels. A screen-derived default scale
    // of 2x/3x would silently produce an 8192/12288-pixel PNG from a 4096
    // target and defeat the extension's decode/memory bound.
    format.scale = 1
    return UIGraphicsImageRenderer(size: target, format: format).image { _ in
      draw(in: CGRect(origin: .zero, size: target))
    }
  }
}
