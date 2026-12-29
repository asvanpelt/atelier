import Foundation

enum AppResources {
    /// Bundle de recursos de SwiftPM. En el .app vive en Contents/Resources,
    /// donde `Bundle.module` no siempre lo busca (y aborta si no lo encuentra).
    static let bundle: Bundle = {
        if let url = Bundle.main.resourceURL?.appendingPathComponent("Atelier_Atelier.bundle"),
           let bundle = Bundle(url: url) {
            return bundle
        }
        return Bundle.module
    }()
}
