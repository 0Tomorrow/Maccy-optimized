import AppKit.NSBitmapImageRep
import AppKit.NSGraphicsContext
import AppKit.NSImage
import ImageIO
import UniformTypeIdentifiers

// Based on https://stackoverflow.com/questions/73062803/resizing-nsimage-keeping-aspect-ratio-reducing-the-image-size-while-trying-to-sc.
extension NSImage {
  /// Returns the pixel dimensions of the image.
  /// On Retina displays, this differs from `size` which returns logical points.
  var pixelSize: NSSize {
    if let bitmapRep = representations.first(where: { $0 is NSBitmapImageRep }) as? NSBitmapImageRep {
      return NSSize(width: CGFloat(bitmapRep.pixelsWide), height: CGFloat(bitmapRep.pixelsHigh))
    }
    // Fallback to logical size if no bitmap representation is available
    return size
  }

  /// Reads image pixel dimensions from headers without decoding the full bitmap.
  nonisolated static func pixelSize(from data: Data) -> NSSize? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
          let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
          width > 0, height > 0 else {
      return nil
    }

    if let orientation = properties[kCGImagePropertyOrientation] as? UInt32,
       (5...8).contains(orientation) {
      return NSSize(width: height, height: width)
    }

    return NSSize(width: width, height: height)
  }

  /// Losslessly converts an uncompressed/large TIFF payload to PNG if PNG is smaller.
  nonisolated static func compressTIFFToPNG(_ data: Data, minSizeBytes: Int = 65_536) -> Data? {
    guard data.count >= minSizeBytes else {
      return nil
    }

    return autoreleasepool {
      guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        return nil
      }

      let destinationData = NSMutableData()
      guard let destination = CGImageDestinationCreateWithData(
        destinationData,
        UTType.png.identifier as CFString,
        1,
        nil
      ) else {
        return nil
      }

      var properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
      properties.removeValue(forKey: kCGImagePropertyTIFFDictionary)
      CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
      guard CGImageDestinationFinalize(destination) else {
        return nil
      }

      let pngData = destinationData as Data
      return pngData.count < data.count ? pngData : nil
    }
  }

  /// Transcodes a compressed image payload (PNG/JPEG/HEIC) to uncompressed TIFF on demand
  /// when writing back to the system pasteboard, preserving compatibility with apps that
  /// require `public.tiff` directly on `NSPasteboardItem` (e.g. Qt/WeChat/AppKit).
  nonisolated static func decompressToTIFF(_ data: Data) -> Data? {
    autoreleasepool {
      guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        return nil
      }

      let destinationData = NSMutableData()
      guard let destination = CGImageDestinationCreateWithData(
        destinationData,
        UTType.tiff.identifier as CFString,
        1,
        nil
      ) else {
        return nil
      }

      var properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
      properties[kCGImagePropertyTIFFDictionary] = [
        kCGImagePropertyTIFFCompression: 1
      ]
      CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
      guard CGImageDestinationFinalize(destination) else {
        return nil
      }

      return destinationData as Data
    }
  }

  /// Renders into an independent raster bitmap so the resized image never retains `self`.
  func resized(to newSize: NSSize) -> NSImage {
    guard size.width > 0, size.height > 0 else {
      return self
    }

    let ratioX = newSize.width / size.width
    let ratioY = newSize.height / size.height
    let ratio = ratioX < ratioY ? ratioX : ratioY
    let newHeight = size.height * ratio
    let newWidth = size.width * ratio
    let targetSize = NSSize(width: newWidth, height: newHeight)

    // Don't attempt to size up.
    if targetSize.height >= size.height {
      return self
    }

    let scale: CGFloat = 2.0
    let pixelWidth = max(1, Int(ceil(targetSize.width * scale)))
    let pixelHeight = max(1, Int(ceil(targetSize.height * scale)))

    guard let bitmapRep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: pixelWidth,
      pixelsHigh: pixelHeight,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    ) else {
      return self
    }

    bitmapRep.size = targetSize

    NSGraphicsContext.saveGraphicsState()
    if let context = NSGraphicsContext(bitmapImageRep: bitmapRep) {
      NSGraphicsContext.current = context
      context.imageInterpolation = .high
      self.draw(
        in: NSRect(origin: .zero, size: targetSize),
        from: NSRect.zero,
        operation: .copy,
        fraction: 1
      )
      context.flushGraphics()
    }
    NSGraphicsContext.restoreGraphicsState()

    let resizedImage = NSImage(size: targetSize)
    resizedImage.addRepresentation(bitmapRep)
    return resizedImage
  }
}
