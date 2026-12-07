import AppKit
import Sparkle

/// Güncellemeler (Sparkle).
///
/// Sparkle, Info.plist'teki `SUFeedURL` adresindeki appcast.xml'e günde bir bakar. Hem appcast'in
/// hem indirilen DMG'nin EdDSA imzasını, uygulamadaki `SUPublicEDKey` ile doğrular
/// (`SURequireSignedFeed`, `SUVerifyUpdateBeforeExtraction`); imzası tutmayan hiçbir şeyi açmaz.
/// İndirdiği dosyayı karantinaya almadığı için güncellemeden sonra Gatekeeper uyarısı çıkmaz.
///
/// Zamanlanmış kontrolde bulunan güncellemeyi Sparkle kendisi göstermiyor: menü çubuğu uygulaması
/// olduğumuz için penceresi (özellikle oturum açılışında) odağı çalıp sonra başka pencerelerin
/// altında kalıyordu. Bunun yerine panelde bir şerit çıkıyor; kullanıcı oradan ya da "⋯"
/// menüsünden açıyor.
@MainActor
final class Updater: NSObject, @preconcurrency SPUStandardUserDriverDelegate {
    private var controller: SPUStandardUpdaterController?

    /// Bulunan ama henüz kurulmamış sürüm değiştiğinde çağrılır (yoksa nil).
    var onPendingVersionChange: ((String?) -> Void)?

    func start() {
        guard controller == nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true,
                                                  updaterDelegate: nil,
                                                  userDriverDelegate: self)
    }

    var canCheckForUpdates: Bool { controller?.updater.canCheckForUpdates ?? false }

    func checkForUpdates() {
        guard let controller, controller.updater.canCheckForUpdates else { return }
        // Pencereli bir uygulama değiliz: Sparkle'ın penceresi öne gelsin.
        NSApp.activate()
        controller.checkForUpdates(nil)
    }

    // MARK: SPUStandardUserDriverDelegate

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                              andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool,
                                                   forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        if !state.userInitiated {
            onPendingVersionChange?(update.displayVersionString)
        }
    }

    /// Şerit yalnızca güncelleme oturumu bitince kalkar: kuruldu, ertelendi ya da atlandı.
    /// (Sparkle'ın penceresi öne gelince değil — pencere kapanıp oturum sürebiliyor.)
    func standardUserDriverWillFinishUpdateSession() {
        onPendingVersionChange?(nil)
    }
}
