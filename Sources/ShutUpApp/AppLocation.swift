import AppKit
import ShutUpCore

/// Uygulama geçici bir yerden mi çalışıyor?
///
/// İndirilen DMG'nin içinden ya da Gatekeeper'ın rastgele, salt okunur kopyasından (App
/// Translocation) açılınca Sparkle güncelleme kuramıyor ve giriş öğesi o geçici yola kaydoluyor.
/// Ölçütler Sparkle'ın kendisininkiyle aynı (SUHost): yoldaki "/AppTranslocation/" ve salt okunur
/// birim. Başka yazılabilir klasörler (ör. ~/Apps) sorun değil.
@MainActor
enum AppLocation {
    static var isTemporary: Bool {
        let bundle = Bundle.main.bundleURL
        if bundle.path.contains("/AppTranslocation/") { return true }
        return (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    }

    /// "Uygulamalar klasörüne taşıyın" uyarısı. Kullanıcı "Çık" derse uygulama kapanır.
    static func askToMove() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = L.t("moveToApplicationsTitle")
        alert.informativeText = L.t("moveToApplicationsBody")
        alert.addButton(withTitle: L.t("quit"))
        alert.addButton(withTitle: L.t("continueAnyway"))
        if alert.runModal() == .alertFirstButtonReturn {
            NSApp.terminate(nil)
        }
    }
}
