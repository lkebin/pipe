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

/// Two-tier image cache: decoded thumbnails in an NSCache (32MB budget) and
/// the original image bytes on disk (Caches/pipe-images) so revisiting a
/// conversation never re-fetches images over the bridge.
final class ImageStore {
	static let shared = ImageStore()
	private let cache = NSCache<NSString, UIImage>()
	private let diskDir: URL

	private init() {
		cache.totalCostLimit = 32 * 1024 * 1024
		let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
		diskDir = caches.appendingPathComponent("pipe-images", isDirectory: true)
		try? FileManager.default.createDirectory(at: diskDir, withIntermediateDirectories: true)
		NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
											   object: nil, queue: .main) { [weak self] _ in
			self?.clearMemory()
		}
	}

	func thumbnail(forKey key: String) -> UIImage? {
		cache.object(forKey: key as NSString)
	}

	func store(_ image: UIImage, forKey key: String) {
		let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
		cache.setObject(image, forKey: key as NSString, cost: cost)
	}

	func clearMemory() {
		cache.removeAllObjects()
	}

	// MARK: - Disk cache (original image bytes)

	private func diskURL(forKey key: String) -> URL {
		let safe = key.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
		return diskDir.appendingPathComponent(safe)
	}

	func hasDiskData(forKey key: String) -> Bool {
		FileManager.default.fileExists(atPath: diskURL(forKey: key).path)
	}

	func diskData(forKey key: String) -> Data? {
		try? Data(contentsOf: diskURL(forKey: key))
	}

	func storeDisk(_ data: Data, forKey key: String) {
		try? data.write(to: diskURL(forKey: key), options: .atomic)
		pruneDiskIfNeeded()
	}

	/// Keep the on-disk original cache bounded (newest 100 files).
	private func pruneDiskIfNeeded() {
		guard let files = try? FileManager.default.contentsOfDirectory(at: diskDir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
		guard files.count > 100 else { return }
		let sorted = files.sorted {
			let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
			let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
			return a > b
		}
		for url in sorted.dropFirst(100) {
			try? FileManager.default.removeItem(at: url)
		}
	}

	/// Test helper: wipe both tiers.
	func clearAll() {
		clearMemory()
		if let files = try? FileManager.default.contentsOfDirectory(at: diskDir, includingPropertiesForKeys: nil) {
			for f in files { try? FileManager.default.removeItem(at: f) }
		}
	}
}
