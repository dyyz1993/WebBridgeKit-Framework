import UIKit

/// Hands the host's bottom safe-area inset to the page as
/// `--drel-safe-area-bottom`, once per document.
///
/// Every committed navigation starts a fresh JavaScript context, so a value
/// published for the previous document is gone even though the inset itself
/// has not changed. `invalidateDocument()` forces the next publish.
struct DrelSafeAreaInsetPublisher {
    private var lastPublished: CGFloat?

    /// The script to evaluate, or nil when the current document already
    /// carries this inset.
    mutating func script(forBottomInset inset: CGFloat) -> String? {
        guard inset != lastPublished else { return nil }
        lastPublished = inset
        return Self.javaScript(bottomInset: inset)
    }

    mutating func invalidateDocument() {
        lastPublished = nil
    }

    static func javaScript(bottomInset inset: CGFloat) -> String {
        "window.__drelSafeAreaBottom = \(inset);"
        + "document.documentElement && document.documentElement.style.setProperty('--drel-safe-area-bottom', '\(inset)px');"
    }
}

extension WebViewController {
    /// Normal (navigated) mode: the web view stops above the Home Indicator so a
    /// page's own `bottom: 0` bar lands where it is visible. Immersive mode runs
    /// edge to edge (full-bleed content) and handles the inset in CSS instead.
    func layoutWebViewForDisplayMode(immersive: Bool) {
        webView?.snp.remakeConstraints { make in
            if immersive {
                make.edges.equalToSuperview()
            } else {
                make.top.leading.trailing.equalToSuperview()
                make.bottom.equalTo(view.safeAreaLayoutGuide.snp.bottom)
            }
        }
    }

    /// The immersive web view runs edge to edge with no scroll-view inset, so
    /// pages cannot read the Home Indicator height from the layout. Hand it
    /// over as a number once it is known; the document-start script exposes it
    /// as `--drel-safe-area-bottom` for pages that want to pad their own bars.
    ///
    /// The same inset is applied to the scroll view, so a page that scrolls
    /// can scroll its last rows clear of the indicator instead of parking
    /// them underneath it.
    func publishSafeAreaToPage() {
        let bottom = view.safeAreaInsets.bottom
        guard browserConfig?.displayMode == .immersive, let webView else {
            safeAreaInsetPublisher.invalidateDocument()
            return
        }
        webView.scrollView.contentInset.bottom = bottom
        guard let script = safeAreaInsetPublisher.script(forBottomInset: bottom) else { return }
        webView.evaluateJavaScript(script)
    }

    /// A committed navigation is a new document whose JavaScript context has
    /// not seen the inset yet; publish it again for that document.
    func republishSafeAreaAfterNavigationCommit() {
        safeAreaInsetPublisher.invalidateDocument()
        publishSafeAreaToPage()
    }
}
