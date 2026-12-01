import Foundation
import MailflareCore

/// Keeps the FFI watch tied to the Swift task that owns the connection.
final class GmailInboxListener: GmailIdleListener {
	private let continuation: AsyncStream<GmailIdleEvent>.Continuation

	private init(_ continuation: AsyncStream<GmailIdleEvent>.Continuation) {
		self.continuation = continuation
	}

	func onEvent(event: GmailIdleEvent) {
		continuation.yield(event)
		if case .finished = event { continuation.finish() }
	}

	@MainActor
	static func listen(_ core: MailCore, accountID: String, event: (MailRealtime.Event) -> Void) async throws -> TimeInterval? {
		try Task.checkCancellation()
		let (updates, continuation) = AsyncStream<GmailIdleEvent>.makeStream(bufferingPolicy: .bufferingNewest(2))
		let watch = try core.startGmailIdle(accountId: accountID, listener: GmailInboxListener(continuation))
		return await withTaskCancellationHandler {
			var opened = false
			for await update in updates {
				guard !Task.isCancelled else { break }
				switch update {
				case .opened, .changed:
					// A burst may coalesce the initial hint with a later change.
					event(opened ? .changed : .opened)
					opened = true
				case .finished(let seconds):
					return TimeInterval(seconds)
				}
			}
			return nil
		} onCancel: {
			watch.cancel()
			continuation.finish()
		}
	}
}
