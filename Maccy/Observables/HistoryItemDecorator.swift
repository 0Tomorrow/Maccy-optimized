import AppKit
import Defaults
import Foundation
import Observation
import Sauce

@Observable
class HistoryItemDecorator: Identifiable, Hashable, HasVisibility {
  private static let previewMaxParagraphSize = 10_000

  static func == (lhs: HistoryItemDecorator, rhs: HistoryItemDecorator) -> Bool {
    return lhs.id == rhs.id
  }

  static var previewImageSize: NSSize { NSScreen.forPopup?.visibleFrame.size ?? NSSize(width: 2048, height: 1536) }
  static var thumbnailImageSize: NSSize { NSSize(width: 340, height: Defaults[.imageMaxHeight]) }

  let id = UUID()

  var title: String = ""
  var attributedTitle: AttributedString?

  var isVisible: Bool = true
  var selectionIndex: Int = -1
  var isSelected: Bool {
    return selectionIndex != -1
  }
  var shortcuts: [KeyShortcut] = []

  var application: String? {
    if isUniversalClipboard {
      return "iCloud"
    }

    guard let bundle = item.application,
      let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
    else {
      return nil
    }

    return url.deletingPathExtension().lastPathComponent
  }

  let hasImage: Bool
  let isUniversalClipboard: Bool

  var hasFileURLs: Bool {
    Storage.shared.withDetachedItem(item) { !$0.fileURLs.isEmpty }
  }
  var hasPlainText: Bool {
    Storage.shared.withDetachedItem(item) { $0.text != nil }
  }
  var hasRichText: Bool {
    Storage.shared.withDetachedItem(item) { $0.rtf != nil || $0.html != nil }
  }

  var previewImageGenerationTask: Task<(), Error>?
  var thumbnailImageGenerationTask: Task<(), Error>?
  var previewImage: NSImage?
  var thumbnailImage: NSImage?
  var applicationImage: ApplicationImage

  private var contentRevision: Int = 0

  @ObservationIgnored
  private var cachedPreviewText: SizedString?

  var previewText: SizedString {
    _ = contentRevision
    if let cachedPreviewText {
      return cachedPreviewText
    }

    let loaded = Storage.shared.withDetachedItem(item) { detachedItem in
      SizedString(detachedItem.previewableText, maxParagraphBytes: Self.previewMaxParagraphSize)
    }
    cachedPreviewText = loaded
    return loaded
  }

  @ObservationIgnored
  private var cachedImagePixelSize: NSSize?

  @ObservationIgnored
  private var cachedImageByteCount: Int?

  var imagePixelSize: NSSize? {
    guard hasImage else { return nil }
    if let cachedImagePixelSize {
      return cachedImagePixelSize
    }

    loadImageMetadata()
    return cachedImagePixelSize
  }

  var imageSize: String? {
    guard hasImage else { return nil }
    if cachedImageByteCount == nil {
      loadImageMetadata()
    }
    return cachedImageByteCount.map {
      ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
    }
  }

  // 10k characters seems to be more than enough on large displays
  var text: String { previewText.string.shortened(to: 10_000) }

  var isPinned: Bool { item.pin != nil }
  var isUnpinned: Bool { item.pin == nil }

  func hash(into hasher: inout Hasher) {
    // We need to hash title and attributedTitle, so SwiftUI knows it needs to update the view if they chage
    hasher.combine(id)
    hasher.combine(title)
    hasher.combine(attributedTitle)
  }

  private(set) var item: HistoryItem

  var multiSelectionIndex: Int? {
    guard selectionIndex >= 0, AppState.shared.navigator.isMultiSelectInProgress else {
      return nil
    }
    return selectionIndex
  }

  // Describe the complete item independently of its potentially truncated visual content.
  var accessibilityLabel: String {
    var parts: [String] = []
    if hasImage, let size = cachedImagePixelSize {
      parts.append(
        String(
          format: NSLocalizedString("history_item_image_accessibility_label_no_app", comment: ""),
          Int(size.width),
          Int(size.height)
        )
      )
    } else {
      parts.append(title)
    }
    if let application = application {
      parts.append(application)
    }
    if isPinned {
      parts.append(NSLocalizedString("history_item_pinned_accessibility_value", comment: ""))
    }
    if let index = multiSelectionIndex {
      parts.append(
        String(
          format: NSLocalizedString("history_item_selected_accessibility_value", comment: ""),
          index + 1,
          AppState.shared.navigator.selection.count
        )
      )
    }
    return parts.joined(separator: ", ")
  }

  init(
    _ item: HistoryItem,
    shortcuts: [KeyShortcut] = [],
    hasImage: Bool? = nil,
    isUniversalClipboard: Bool? = nil
  ) {
    self.item = item
    self.shortcuts = shortcuts
    self.title = item.title

    if let hasImage, let isUniversalClipboard {
      self.hasImage = hasImage
      self.isUniversalClipboard = isUniversalClipboard
    } else {
      let flags = Storage.shared.withDetachedItem(item) { detachedItem in
        (hasImage: detachedItem.hasImageContent, isUniversal: detachedItem.universalClipboard)
      }
      self.hasImage = hasImage ?? flags.hasImage
      self.isUniversalClipboard = isUniversalClipboard ?? flags.isUniversal
    }

    self.applicationImage = ApplicationImageCache.shared.getImage(
      item: item,
      isUniversalClipboard: self.isUniversalClipboard
    )

    synchronizeItemPin()
    synchronizeItemTitle()
  }

  @MainActor
  func ensureThumbnailImage() {
    guard hasImage else {
      return
    }
    guard thumbnailImage == nil else {
      return
    }
    guard thumbnailImageGenerationTask == nil else {
      return
    }
    thumbnailImageGenerationTask = Task { [weak self] in
      self?.generateThumbnailImage()
    }
  }

  @MainActor
  func ensurePreviewImage() {
    guard hasImage else {
      return
    }
    guard previewImage == nil else {
      return
    }
    guard previewImageGenerationTask == nil else {
      return
    }
    previewImageGenerationTask = Task { [weak self] in
      self?.generatePreviewImage()
    }
  }

  @MainActor
  func asyncGetPreviewImage() async -> NSImage? {
    if let image = previewImage {
      return image
    }
    ensurePreviewImage()
    _ = await previewImageGenerationTask?.result
    return previewImage
  }

  @MainActor
  func cleanupImages() {
    thumbnailImageGenerationTask?.cancel()
    previewImageGenerationTask?.cancel()
    thumbnailImageGenerationTask = nil
    previewImageGenerationTask = nil
    thumbnailImage?.recache()
    previewImage?.recache()
    thumbnailImage = nil
    previewImage = nil
    item.clearDecodedImageCache()
  }

  @MainActor
  func releaseTransientCaches() {
    cleanupImages()
    cachedPreviewText = nil
  }

  @MainActor
  func invalidateContentCache() {
    cachedPreviewText = nil
    cachedImagePixelSize = nil
    cachedImageByteCount = nil
    contentRevision += 1
  }

  private func loadImageMetadata() {
    let metadata: (pixelSize: NSSize?, byteCount: Int?) =
      Storage.shared.withDetachedItem(item) { detachedItem in
        guard let data = detachedItem.imageData else {
          return (nil, nil)
        }
        let pixelSize = NSImage.pixelSize(from: data) ?? NSImage(data: data)?.pixelSize
        return (pixelSize, data.count)
      }

    if let pixelSize = metadata.pixelSize {
      cachedImagePixelSize = pixelSize
    }
    if let byteCount = metadata.byteCount {
      cachedImageByteCount = byteCount
    }
  }

  @MainActor
  private func generateThumbnailImage() {
    guard hasImage else { return }
    let result: (image: NSImage?, pixelSize: NSSize?, byteCount: Int?) =
      Storage.shared.withDetachedItem(item) { detachedItem in
        guard let data = detachedItem.imageData,
              let decoded = NSImage(data: data) else {
          return (nil, nil, nil)
        }
        let pixelSize = NSImage.pixelSize(from: data) ?? decoded.pixelSize
        let resized = decoded.resized(to: HistoryItemDecorator.thumbnailImageSize)
        return (resized, pixelSize, data.count)
      }

    if let pixelSize = result.pixelSize {
      cachedImagePixelSize = pixelSize
    }
    if let byteCount = result.byteCount {
      cachedImageByteCount = byteCount
    }
    thumbnailImage = result.image
    thumbnailImageGenerationTask = nil
  }

  @MainActor
  private func generatePreviewImage() {
    guard hasImage else { return }
    let result: (image: NSImage?, pixelSize: NSSize?, byteCount: Int?) =
      Storage.shared.withDetachedItem(item) { detachedItem in
        guard let data = detachedItem.imageData,
              let decoded = NSImage(data: data) else {
          return (nil, nil, nil)
        }
        let pixelSize = NSImage.pixelSize(from: data) ?? decoded.pixelSize
        let resized = decoded.resized(to: HistoryItemDecorator.previewImageSize)
        return (resized, pixelSize, data.count)
      }

    if let pixelSize = result.pixelSize {
      cachedImagePixelSize = pixelSize
    }
    if let byteCount = result.byteCount {
      cachedImageByteCount = byteCount
    }
    previewImage = result.image
    previewImageGenerationTask = nil
  }

  @MainActor
  func sizeImages() {
    generatePreviewImage()
    generateThumbnailImage()
  }

  func highlight(_ query: String, _ ranges: [Range<String.Index>]) {
    guard !query.isEmpty, !title.isEmpty else {
      attributedTitle = nil
      return
    }

    var attributedString = AttributedString(title.shortened(to: 500))
    for range in ranges {
      if let lowerBound = AttributedString.Index(range.lowerBound, within: attributedString),
         let upperBound = AttributedString.Index(range.upperBound, within: attributedString) {
        switch Defaults[.highlightMatch] {
        case .bold:
          attributedString[lowerBound..<upperBound].font = .bold(.body)()
        case .italic:
          attributedString[lowerBound..<upperBound].font = .italic(.body)()
        case .underline:
          attributedString[lowerBound..<upperBound].underlineStyle = .single
        default:
          attributedString[lowerBound..<upperBound].backgroundColor = .findHighlightColor
          attributedString[lowerBound..<upperBound].foregroundColor = .black
        }
      }
    }

    attributedTitle = attributedString
  }

  private func synchronizeItemPin() {
    _ = withObservationTracking {
      item.pin
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        guard let self else { return }
        if let pin = self.item.pin {
          self.shortcuts = KeyShortcut.create(character: pin)
        }
        // History assigns numeric shortcuts when unpinning. Preserve them when
        // this observation callback runs after the history has been updated.
        self.synchronizeItemPin()
      }
    }
  }

  private func synchronizeItemTitle() {
    _ = withObservationTracking {
      item.title
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        guard let self else { return }
        self.title = self.item.title
        self.synchronizeItemTitle()
      }
    }
  }
}
