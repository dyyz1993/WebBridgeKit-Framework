import UIKit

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
    func publishSafeAreaToPage() {
        let bottom = view.safeAreaInsets.bottom
        guard bottom != lastPublishedSafeAreaBottom, let webView else { return }
        lastPublishedSafeAreaBottom = bottom
        webView.evaluateJavaScript(
            "window.__drelSafeAreaBottom = \(bottom);"
            + "document.documentElement && document.documentElement.style.setProperty('--drel-safe-area-bottom', '\(bottom)px');"
        )
    }
}
