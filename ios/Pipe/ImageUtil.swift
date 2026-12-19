import UIKit
import ImageIO

/// Image decode / downscale / upload-compression helpers.
enum ImageUtil {
	/// Decode base64 and return a downsampled thumbnail (ImageIO avoids decoding
	/// the full-size bitmap into memory).
	static func downsample(base64: String, maxPixel: CGFloat) -> UIImage? {
		guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else { return nil }
		return downsample(data: data, maxPixel: maxPixel)
	}

	static func downsample(data: Data, maxPixel: CGFloat) -> UIImage? {
		let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
		guard let src = CGImageSourceCreateWithData(data as CFData, srcOpts) else {
			return UIImage(data: data)
		}
		let opts: [CFString: Any] = [
			kCGImageSourceCreateThumbnailFromImageAlways: true,
			kCGImageSourceCreateThumbnailWithTransform: true,
			kCGImageSourceShouldCacheImmediately: true,
			kCGImageSourceThumbnailMaxPixelSize: maxPixel,
		]
		if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
			return UIImage(cgImage: cg)
		}
		return UIImage(data: data)
	}

	/// Downscale any picked photo data to a bounded pixel size.
	static func scale(_ image: UIImage, maxPixel: CGFloat) -> UIImage {
		let w = image.size.width, h = image.size.height
		let longest = max(w, h)
		guard longest > maxPixel, longest > 0 else { return image }
		let ratio = maxPixel / longest
		let size = CGSize(width: floor(w * ratio), height: floor(h * ratio))
		let fmt = UIGraphicsImageRendererFormat.default()
		fmt.scale = 1
		return UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
			image.draw(in: CGRect(origin: .zero, size: size))
		}
	}

	/// Compress a picked photo for upload: <=1600px, JPEG tuned to fit maxBytes.
	static func prepareUpload(data: Data, maxPixel: CGFloat = 1600, maxBytes: Int = 1_200_000) -> (image: UIImage, jpeg: Data)? {
		guard let img = UIImage(data: data) else { return nil }
		let scaled = scale(img, maxPixel: maxPixel)
		for q in [0.8, 0.65, 0.5, 0.35, 0.2] {
			if let j = scaled.jpegData(compressionQuality: q), j.count <= maxBytes {
				return (scaled, j)
			}
		}
		if let j = scaled.jpegData(compressionQuality: 0.15) {
			return (scaled, j)
		}
		return nil
	}
}

/// Bounded in-memory thumbnail cache keyed by "<entryId>-<imageIndex>".
final class ImageStore {
	static let shared = ImageStore()
	private let cache = NSCache<NSString, UIImage>()

	private init() {
		cache.totalCostLimit = 64 * 1024 * 1024
	}

	func thumbnail(forKey key: String) -> UIImage? {
		cache.object(forKey: key as NSString)
	}

	func store(_ image: UIImage, forKey key: String) {
		let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
		cache.setObject(image, forKey: key as NSString, cost: cost)
	}

	func removeAll() {
		cache.removeAllObjects()
	}
}
