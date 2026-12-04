import WebKit

enum ReaderQuotes {
	/// Fold a trailing reply citation in the reader's DOM. The stored message and outgoing quotes stay intact.
	static let script = WKUserScript(source: #"""
	(() => {
		const content = document.getElementById('c');
		if (!content || document.documentElement.dataset.foldQuotes !== '1') return;
		const attribution = /(?:\bwrote\s*:|yazdı\s*:|şöyle yazdı\s*:|a écrit\s*:|schrieb\s*:)$/iu;
		const meaningful = node => node && (node.textContent.trim() || (node.nodeType === 1 &&
			(node.matches('img,table,video,hr') || node.querySelector('img,table,video,hr'))));
		function atEnd(node) {
			for (let el = node; el && el !== content; el = el.parentNode) {
				for (let next = el.nextSibling; next; next = next.nextSibling) if (meaningful(next)) return false;
			}
			return true;
		}
		function fold(range) {
			const details = document.createElement('details');
			details.className = 'sentlu-reader-quote';
			const summary = document.createElement('summary');
			summary.textContent = 'Show quoted text';
			details.append(summary, range.extractContents());
			range.insertNode(details);
			details.addEventListener('toggle', () => {
				summary.textContent = details.open ? 'Hide quoted text' : 'Show quoted text';
				window.webkit.messageHandlers.bodyReady.postMessage(null);
			});
		}
		for (const quote of content.querySelectorAll('blockquote')) {
			if (quote.parentElement.closest('blockquote') || !meaningful(quote) || !atEnd(quote)) continue;
			let previous = quote.previousSibling;
			while (previous && !meaningful(previous)) previous = previous.previousSibling;
			const header = previous && previous.textContent.trim();
			const wrapper = quote.closest('.gmail_quote,.mailflare-quote');
			if (!(header && attribution.test(header)) && !wrapper && !quote.classList.contains('gmail_quote') && quote.getAttribute('type') !== 'cite') continue;
			const range = document.createRange();
			// A text node can hold both the new reply and the attribution. Leave it visible when ambiguous.
			const headerOnly = header && /^(?:On |Le |Am )/iu.test(header) && attribution.test(header) && !header.includes('\n') &&
				(previous.nodeType === 3 || !previous.querySelector('br,p,div,blockquote'));
			range.setStartBefore(headerOnly ? previous : quote);
			range.setEndAfter(quote);
			fold(range);
			return;
		}
		// Plain-text mail keeps its line breaks in one pre-wrapped text node.
		const walker = document.createTreeWalker(content, NodeFilter.SHOW_TEXT);
		while (walker.nextNode()) {
			const node = walker.currentNode;
			if (!node.textContent.includes('>') || !atEnd(node) || !node.parentElement.closest('pre,[style*="pre-wrap"]')) continue;
			const text = node.textContent;
			const match = /(?:^|\n)([^\n]*(?:wrote|yazdı|a écrit|schrieb)\s*:\s*\n(?:[ \t]*>[^\n]*(?:\n|$)|[ \t]*\n)+)\s*$/iu.exec(text);
			if (!match || !text.slice(0, match.index).trim()) continue;
			const range = document.createRange();
			range.setStart(node, match.index + (match[0].startsWith('\n') ? 1 : 0));
			range.setEnd(node, text.length);
			fold(range);
			return;
		}
	})();
	"""#, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient)
}
