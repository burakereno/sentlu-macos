import AppKit
import SwiftUI
import WebKit
@testable import Sentlu

@main
@MainActor
struct ReaderAppearanceTests {
	static func main() async throws {
		let plain = "<div>Message<br><br>—<br>Signature</div>"
		let workspace = #"<div>Hello</div><div data-mailflare-signature="1"><br>Regards</div><img width="1" height="1" alt="" style="display:block;width:1px;height:1px;border:0;opacity:0">"#
		let branded = #"<p style="background:#234567;color:#fefefe">Brand</p>"#
		let responsive = "<style>p{color:#123}@media(prefers-color-scheme:dark){p{color:#abc}}</style><p>Brand</p>"

		for html in [plain, workspace, #"<div style="white-space:pre-wrap">Plain</div>"#,
					 "<style>p{margin:0}</style><p>Basic</p>", #"<a href="https://example.com/?color=red">color: red</a>"#] {
			precondition(MessageWebView.Mode.reading(MessageAppearance.needsColorChoice(html), in: .dark, adapt: false) == .asIs)
			precondition(MessageWebView.Mode.reading(MessageAppearance.needsColorChoice(html), in: .dark, adapt: true) == .asIs)
		}
		for html in [branded, ##"<table bgcolor="#ffffff"><tr><td>Bank</td></tr></table>"##,
					 "<style>.signature { /* brand */ color:maroon}</style><p class=signature>Name</p>",
					 "<p style='color:navy'>The term prefers-color-scheme</p>",
					 #"<font color="red">Important</font>"#] {
			precondition(MessageWebView.Mode.reading(MessageAppearance.needsColorChoice(html), in: .dark, adapt: false) == .original)
			precondition(MessageWebView.Mode.reading(MessageAppearance.needsColorChoice(html), in: .dark, adapt: true) == .adapted)
		}
		precondition(MessageWebView.Mode.reading(MessageAppearance.needsColorChoice(responsive), in: .dark, adapt: true) == .asIs)

		_ = NSApplication.shared
		NSApp.setActivationPolicy(.prohibited)
		let light = try await colors(plain, scheme: .light)
		let dark = try await colors(plain, scheme: .dark)
		precondition(light[0] == "rgba(0, 0, 0, 0)" && dark[0] == light[0])
		precondition(light[1] == "rgb(0, 0, 0)" && dark[1] == "rgb(255, 255, 255)", "Neutral text: \(light), \(dark)")
		let brand = try await colors(branded, scheme: .dark)
		precondition(brand[0] == "rgb(255, 255, 255)" && brand[1] == "rgb(254, 254, 254)" && brand[2] == "rgb(35, 69, 103)")
		let responsiveDark = try await colors(responsive, scheme: .dark)
		let responsiveLight = try await colors(responsive, scheme: .light)
		precondition(responsiveDark[1] == "rgb(170, 187, 204)" && responsiveLight[1] == "rgb(17, 34, 51)")
		print("Reader appearance passed for neutral, authored and responsive messages in WebKit.")
	}

	private static func colors(_ html: String, scheme: ColorScheme) async throws -> [String] {
		let mode = MessageWebView.Mode.reading(MessageAppearance.needsColorChoice(html), in: scheme, adapt: false)
		let host = NSHostingView(rootView: MessageWebView(html: html, mode: mode, contentHeight: .constant(100)).environment(\.colorScheme, scheme))
		let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 150), styleMask: [.borderless], backing: .buffered, defer: false)
		window.contentView = host
		defer { window.contentView = nil }
		func webView(in view: NSView) -> WKWebView? {
			if let web = view as? WKWebView { return web }
			return view.subviews.lazy.compactMap { webView(in: $0) }.first
		}
		let deadline = ContinuousClock.now + .seconds(10)
		repeat {
			if let web = webView(in: host), !web.isLoading {
				let script = """
				(() => {
				  const element = document.querySelector("#c > p, #c > div");
				  if (!element) return [];
				  const style = getComputedStyle(element);
				  return [getComputedStyle(document.documentElement).backgroundColor, style.color, style.backgroundColor];
				})()
				"""
				if let result = try await web.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient) as? [String], result.count == 3 { return result }
			}
			try await Task.sleep(for: .milliseconds(40))
		} while ContinuousClock.now < deadline
		throw NSError(domain: "ReaderAppearance", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out loading the message in WebKit"])
	}
}
