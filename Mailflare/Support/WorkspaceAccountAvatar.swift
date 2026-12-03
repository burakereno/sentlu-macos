import AppKit
import ImageIO
import MailflareCore

enum WorkspaceAccountAvatar {
	static func supports(_ account: Account) -> Bool {
		MailProviders.provider(for: account).kind == .sentlu
	}

	static func request(account: Account, mailboxID: String? = nil) -> URLRequest? {
		guard let server = MailOrigin.server(account.serverUrl),
			  var components = URLComponents(url: server, resolvingAgainstBaseURL: false),
			  let secret = KeychainCredentialStore().load(accountId: account.id) else { return nil }
		components.path = "/api/mobile/avatar"
		components.fragment = nil
		components.queryItems = mailboxID.map { [URLQueryItem(name: "mailbox", value: $0)] }
		guard let url = components.url else { return nil }
		var request = URLRequest(url: url)
		request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
		request.timeoutInterval = 15
		return request
	}

	static func thumbnail(_ url: URL) -> CGImage? {
		let options = [kCGImageSourceShouldCache: false] as CFDictionary
		guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
			  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
			  let width = props[kCGImagePropertyPixelWidth] as? Double,
			  let height = props[kCGImagePropertyPixelHeight] as? Double,
			  width > 0, height > 0, width * height <= 150_000_000 else { return nil }
		return CGImageSourceCreateThumbnailAtIndex(source, 0, [
			kCGImageSourceCreateThumbnailFromImageAlways: true,
			kCGImageSourceCreateThumbnailWithTransform: true,
			kCGImageSourceThumbnailMaxPixelSize: 1024
		] as CFDictionary)
	}

	static func upload(_ source: URL, into request: inout URLRequest) -> Data? {
		guard let image = thumbnail(source),
			  let full = squarePNG(image, side: 256), let preview = squarePNG(image, side: 64) else { return nil }
		let boundary = UUID().uuidString
		var body = Data()
		for (name, data) in [("file", full), ("preview", preview)] {
			body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(name).png\"\r\nContent-Type: image/png\r\n\r\n".utf8))
			body.append(data)
			body.append(Data("\r\n".utf8))
		}
		body.append(Data("--\(boundary)--\r\n".utf8))
		request.httpMethod = "POST"
		request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
		request.httpBody = body
		return full
	}

	static func squarePNG(_ image: CGImage, side: Int) -> Data? {
		guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
									  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
		let side = CGFloat(side)
		let scale = side / CGFloat(min(image.width, image.height))
		let width = CGFloat(image.width) * scale, height = CGFloat(image.height) * scale
		context.interpolationQuality = .high
		context.draw(image, in: CGRect(x: (side - width) / 2, y: (side - height) / 2, width: width, height: height))
		guard let crop = context.makeImage() else { return nil }
		return NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:])
	}
}
