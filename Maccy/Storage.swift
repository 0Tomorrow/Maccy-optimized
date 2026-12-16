import AppKit.NSImage
import AppKit.NSPasteboard
import Foundation
import SwiftData

@MainActor
class Storage {
  static let shared = Storage()

  let isInMemory: Bool
  var container: ModelContainer
  var context: ModelContext { container.mainContext }
  var size: String {
    guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).allValues.first?.value as? Int64, size > 1 else {
      return ""
    }

    return ByteCountFormatter().string(fromByteCount: size)
  }

  private let url = URL.applicationSupportDirectory.appending(path: "Maccy/Storage.sqlite")

  static var lightweightHistoryItemProperties: [PartialKeyPath<HistoryItem>] {
    [
      \.application,
      \.firstCopiedAt,
      \.lastCopiedAt,
      \.numberOfCopies,
      \.pin,
      \.title
    ]
  }

  init() {
    var config = ModelConfiguration(url: url)
    var inMemory = false

    #if DEBUG
    if AppDelegate.isTesting {
      config = ModelConfiguration(isStoredInMemoryOnly: true)
      inMemory = true
    }
    #endif

    isInMemory = inMemory

    do {
      container = try ModelContainer(for: HistoryItem.self, configurations: config)
    } catch let error {
      fatalError("Cannot load database: \(error.localizedDescription).")
    }
  }

  /// Fetches all HistoryItems with metadata columns only, never prefetching `contents`.
  func fetchLightweightItems() throws -> [HistoryItem] {
    var descriptor = FetchDescriptor<HistoryItem>()
    descriptor.propertiesToFetch = Self.lightweightHistoryItemProperties
    descriptor.relationshipKeyPathsForPrefetching = []
    return try context.fetch(descriptor)
  }

  /// Fetches a single HistoryItem by PersistentIdentifier with metadata columns only.
  func fetchLightweightItem(id: PersistentIdentifier) -> HistoryItem? {
    var descriptor = FetchDescriptor<HistoryItem>(
      predicate: #Predicate { $0.persistentModelID == id }
    )
    descriptor.fetchLimit = 1
    descriptor.propertiesToFetch = Self.lightweightHistoryItemProperties
    descriptor.relationshipKeyPathsForPrefetching = []
    return try? context.fetch(descriptor).first
  }

  /// Executes `body` against a short-lived `ModelContext` copy of `item` when persisted on disk,
  /// so faulting `item.contents` (which may hold multi-MB blobs) never pollutes `mainContext`.
  /// Falls back directly to `item` for in-memory test stores or unsaved items.
  func withDetachedItem<T>(_ item: HistoryItem, _ body: (HistoryItem) -> T) -> T {
    guard !isInMemory,
          item.persistentModelID.storeIdentifier != nil,
          !item.hasChanges else {
      return body(item)
    }

    return autoreleasepool {
      let detachedContext = ModelContext(container)
      guard let detachedItem = detachedContext.model(for: item.persistentModelID) as? HistoryItem else {
        return body(item)
      }
      return body(detachedItem)
    }
  }

  /// Persists a brand-new unsaved `HistoryItem` in a short-lived `ModelContext`, then returns
  /// a lightweight metadata-only handle from `mainContext` so new blobs never linger in RAM.
  func insertDetachedAndRefetch(_ item: HistoryItem) throws -> HistoryItem {
    guard !isInMemory, item.modelContext == nil else {
      context.insert(item)
      context.processPendingChanges()
      try context.save()
      return item
    }

    let savedID: PersistentIdentifier = try autoreleasepool {
      let detachedContext = ModelContext(container)
      detachedContext.insert(item)
      detachedContext.processPendingChanges()
      try detachedContext.save()
      return item.persistentModelID
    }

    return fetchLightweightItem(id: savedID) ?? item
  }

  /// Inspects `HistoryItemContent.type` in a short-lived context without fetching `value` blobs
  /// to determine which items have images or came from Universal Clipboard.
  func fetchItemMetadataFlags() -> (
    imageItemIDs: Set<PersistentIdentifier>,
    universalClipboardItemIDs: Set<PersistentIdentifier>
  ) {
    let imageTypes = Set(StorageType.images.types.map(\.rawValue))
    let universalType = NSPasteboard.PasteboardType.universalClipboard.rawValue

    return autoreleasepool {
      let queryContext = isInMemory ? context : ModelContext(container)
      var descriptor = FetchDescriptor<HistoryItemContent>()
      descriptor.propertiesToFetch = [\.type]
      guard let rows = try? queryContext.fetch(descriptor) else {
        return ([], [])
      }

      var imageItemIDs = Set<PersistentIdentifier>()
      var universalItemIDs = Set<PersistentIdentifier>()

      for row in rows {
        guard let itemID = row.item?.persistentModelID else { continue }
        if imageTypes.contains(row.type) {
          imageItemIDs.insert(itemID)
        } else if row.type == universalType {
          universalItemIDs.insert(itemID)
        }
      }

      return (imageItemIDs, universalItemIDs)
    }
  }

  /// Converts existing large uncompressed `public.tiff` payloads to lossless `public.png`
  /// and strips redundant `com.apple.icns` Finder icons, running inside a detached context.
  func compressLargeTIFFContents() throws -> Int {
    let tiffType = NSPasteboard.PasteboardType.tiff.rawValue
    let pngType = NSPasteboard.PasteboardType.png.rawValue
    let icnsType = NSPasteboard.PasteboardType.icns.rawValue
    let compressedImageTypes: Set<String> = [
      NSPasteboard.PasteboardType.png.rawValue,
      NSPasteboard.PasteboardType.jpeg.rawValue,
      NSPasteboard.PasteboardType.heic.rawValue
    ]

    let workContext = isInMemory ? context : ModelContext(container)
    var updatedCount = 0

    // Fetch only IDs of TIFF / ICNS rows first to avoid loading all blobs simultaneously.
    var descriptor = FetchDescriptor<HistoryItemContent>(
      predicate: #Predicate { $0.type == tiffType || $0.type == icnsType }
    )
    descriptor.propertiesToFetch = [\.type]
    let targetIDs = try workContext.fetch(descriptor).map(\.persistentModelID)

    for contentID in targetIDs {
      autoreleasepool {
        let batchContext = isInMemory ? context : ModelContext(container)
        guard let content = batchContext.model(for: contentID) as? HistoryItemContent else {
          return
        }

        if content.type == icnsType {
          if let siblings = content.item?.contents, siblings.count > 1 {
            batchContext.delete(content)
            try? batchContext.save()
            updatedCount += 1
          }
          return
        }

        guard content.type == tiffType else { return }

        if let siblings = content.item?.contents,
           siblings.contains(where: { compressedImageTypes.contains($0.type) }) {
          batchContext.delete(content)
          try? batchContext.save()
          updatedCount += 1
          return
        }

        if let data = content.value,
           let pngData = NSImage.compressTIFFToPNG(data) {
          content.type = pngType
          content.value = pngData
          try? batchContext.save()
          updatedCount += 1
        }
      }
    }

    return updatedCount
  }

  func cleanupOrphanedContents() throws -> Int {
    let workContext = isInMemory ? context : ModelContext(container)
    let descriptor = FetchDescriptor<HistoryItemContent>(
      predicate: #Predicate { $0.item == nil }
    )
    let count = try workContext.fetchCount(descriptor)
    guard count > 0 else {
      return 0
    }

    try workContext.delete(
      model: HistoryItemContent.self,
      where: #Predicate { $0.item == nil }
    )
    workContext.processPendingChanges()
    try workContext.save()

    return count
  }

  func removeUnpersistableContents() throws -> Int {
    let workContext = isInMemory ? context : ModelContext(container)
    var descriptor = FetchDescriptor<HistoryItemContent>()
    descriptor.propertiesToFetch = [\.type]
    let contents = try workContext.fetch(descriptor)
    let unwanted = contents.filter {
      !Clipboard.shared.isPersistable(NSPasteboard.PasteboardType($0.type))
    }

    guard !unwanted.isEmpty else {
      return 0
    }

    unwanted.forEach(workContext.delete)
    workContext.processPendingChanges()
    try workContext.save()

    return unwanted.count
  }

  // Titles stored before the sanitization in `HistoryItem.generateTitle()` may
  // contain scalars that hang CoreText on macOS 26. Such an item makes Maccy
  // spin at 100% CPU on every launch without ever drawing its window, so the
  // store has to be healed before the history is first rendered.
  // See https://github.com/p0deje/Maccy/issues/1520.
  func sanitizeTitles() throws -> Int {
    let workContext = isInMemory ? context : ModelContext(container)
    var descriptor = FetchDescriptor<HistoryItem>()
    descriptor.propertiesToFetch = [\.title]
    descriptor.relationshipKeyPathsForPrefetching = []
    let items = try workContext.fetch(descriptor)
    var count = 0

    for item in items where item.title.containsScalarsUnsafeForTitleLayout {
      item.title = item.title.removingScalarsUnsafeForTitleLayout()
      count += 1
    }

    guard count > 0 else {
      return 0
    }

    workContext.processPendingChanges()
    try workContext.save()

    return count
  }
}
