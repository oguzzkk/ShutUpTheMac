import AppKit
import ShutUpCore
import Sparkle
import UserNotifications

/// Güncellemeler (Sparkle).
///
/// Sparkle, Info.plist'teki `SUFeedURL` adresindeki appcast.xml'e saatte bir bakar
/// (`SUScheduledCheckInterval`; Sparkle bir saatten sık izin vermiyor). Hem appcast'in hem
/// indirilen DMG'nin EdDSA imzasını, uygulamadaki `SUPublicEDKey` ile doğrular
/// (`SURequireSignedFeed`, `SUVerifyUpdateBeforeExtraction`); imzası tutmayan hiçbir şeyi açmaz.
/// İndirdiği dosyayı karantinaya almadığı için güncellemeden sonra Gatekeeper uyarısı çıkmaz.
///
/// Zamanlanmış kontrolde bulunan güncellemeyi Sparkle kendisi göstermiyor: menü çubuğu uygulaması
/// olduğumuz için penceresi (özellikle oturum açılışında) odağı çalıp sonra başka pencerelerin
/// altında kalıyordu. Bunun yerine panelde bir şerit çıkıyor ve sürüm başına bir kez bildirim
/// gönderiliyor; kullanıcı bildirime, şeride ya da "⋯" menüsüne tıklayınca pencere açılıyor.
@MainActor
final class Updater: NSObject, @preconcurrency SPUStandardUserDriverDelegate, UNUserNotificationCenterDelegate {
    private var controller: SPUStandardUpdaterController?

    private static let notificationID = "update-available"
    private static let lastNotifiedKey = "lastNotifiedUpdateVersion"

    /// Bulunan ama henüz kurulmamış sürüm değiştiğinde çağrılır (yoksa nil).
    var onPendingVersionChange: ((String?) -> Void)?

    /// Durum dosyası için: bildirim izni ("izinli", "reddedildi", "sorulmadı").
    private(set) var notificationPermission = "?"

    var lastNotifiedVersion: String { UserDefaults.standard.string(forKey: Self.lastNotifiedKey) ?? "" }

    func start() {
        guard controller == nil else { return }
        UNUserNotificationCenter.current().delegate = self
        askForNotificationPermissionIfNeeded()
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

    // MARK: Bildirim

    /// İzin bir kez, uygulama açılırken soruluyor: genellikle bir güncellemeyi kurup uygulamayı
    /// yeniden başlatan kullanıcı o an ekranın başında. İlk güncelleme bulunduğunda sorulsaydı
    /// soru büyük ihtimalle kimse yokken çıkardı.
    private func askForNotificationPermissionIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            let status = settings.authorizationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard status == .notDetermined else {
                        self.notificationPermission = Self.describe(status)
                        return
                    }
                    center.requestAuthorization(options: [.alert]) { _, _ in
                        self.refreshNotificationPermission()
                    }
                }
            }
        }
    }

    private nonisolated func refreshNotificationPermission() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let text = Self.describe(settings.authorizationStatus)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.notificationPermission = text }
            }
        }
    }

    private nonisolated static func describe(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .authorized, .provisional: return "izinli"
        case .denied: return "reddedildi"
        case .notDetermined: return "sorulmadı"
        @unknown default: return "?"
        }
    }

    /// Her sürüm için bir kez: saatlik kontroller aynı sürümü tekrar bulduğunda yeniden bildirmez,
    /// panel şeridi zaten duruyor.
    private func notifyOnce(about version: String) {
        guard lastNotifiedVersion != version else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    UserDefaults.standard.set(version, forKey: Self.lastNotifiedKey)
                    let content = UNMutableNotificationContent()
                    content.title = "Shut Up The Mac"
                    content.body = L.t("updateReady", version)
                    center.add(UNNotificationRequest(identifier: Self.notificationID, content: content, trigger: nil)) { error in
                        if let error { NSLog("Shut Up The Mac: güncelleme bildirimi gönderilemedi: %@", "\(error)") }
                    }
                }
            }
        }
    }

    /// Bildirime tıklanınca güncelleme penceresi açılsın.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.checkForUpdates() }
            completionHandler()
        }
    }

    /// Panel açıkken (uygulama öndeyken) de bildirim görünsün.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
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
            notifyOnce(about: update.displayVersionString)
        }
    }

    /// Şerit ve bildirim yalnızca güncelleme oturumu bitince kalkar: kuruldu, ertelendi ya da
    /// atlandı. (Sparkle'ın penceresi öne gelince değil — pencere kapanıp oturum sürebiliyor.)
    func standardUserDriverWillFinishUpdateSession() {
        onPendingVersionChange?(nil)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.notificationID])
    }
}
