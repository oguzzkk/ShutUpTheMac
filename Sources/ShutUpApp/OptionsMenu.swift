import AppKit
import ShutUpCore

/// "⋯" menüsü AppKit menüsü olarak kurulur.
///
/// Neden SwiftUI `Menu` değil: panel arka planda canlı (ses çalma durumu değiştikçe
/// liste tazeleniyor). SwiftUI menüsü, içinde bulunduğu görünüm yeniden çizildiğinde
/// kapanıyordu — dil listesi açılıp hemen kayboluyordu. AppKit menüsü açıkken
/// kendi döngüsünü çalıştırır, arkadaki tazelemelerden etkilenmez.
@MainActor
final class OptionsMenu: NSObject, NSMenuItemValidation {
    private let model: ShutUpModel

    init(model: ShutUpModel) {
        self.model = model
    }

    /// "Güncellemeleri denetle…" Sparkle bir oturumun ortasındayken pasif.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(checkForUpdates) { return model.canCheckForUpdates }
        return true
    }

    func show() {
        let menu = NSMenu()
        menu.addItem(languageItem())
        menu.addItem(.separator())
        menu.addItem(launchAtLoginItem())
        menu.addItem(systemProcessesItem())
        menu.addItem(.separator())
        menu.addItem(versionItem())
        menu.addItem(checkForUpdatesItem())
        menu.addItem(.separator())
        menu.addItem(quitItem())

        // Görünüm referansı vermeden fare konumunda açılır (ekran koordinatı).
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    // MARK: Öğeler

    private func languageItem() -> NSMenuItem {
        let item = NSMenuItem(title: L.t("language"), action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for entry in L.languages {
            let option = NSMenuItem(title: entry.name, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            option.target = self
            option.representedObject = entry.code
            option.state = entry.code == model.languageCode ? .on : .off
            submenu.addItem(option)
        }
        item.submenu = submenu
        return item
    }

    /// Gece modu menüsü — panelde kendi ay düğmesinden açılır.
    ///
    /// "Kapalı" seçeneği şart: şiddet listesinde kapatma yolu olmaması,
    /// özelliği açıp kapatmanın tek yolunu satırlardaki ay düğmesi yapıyordu.
    func showNightMenu() {
        let submenu = NSMenu()

        let off = NSMenuItem(title: L.t("off"), action: #selector(turnNightOff), keyEquivalent: "")
        off.target = self
        off.state = model.nightModeAppCount == 0 ? .on : .off
        submenu.addItem(off)
        submenu.addItem(.separator())
        let titles: [(NightModeSettings.Intensity, String)] = [
            (.light, L.t("intensityLight")),
            (.medium, L.t("intensityMedium")),
            (.strong, L.t("intensityStrong")),
        ]
        for (intensity, title) in titles {
            let option = NSMenuItem(title: title, action: #selector(selectIntensity(_:)), keyEquivalent: "")
            option.target = self
            option.tag = intensity.rawValue
            // Şiddet yalnızca gece modu bir yerde açıkken işaretli görünsün.
            option.state = (model.nightModeAppCount > 0 && model.nightIntensity == intensity) ? .on : .off
            submenu.addItem(option)
        }

        submenu.addItem(.separator())
        let hint = NSMenuItem(title: L.t("nightModeHint"), action: nil, keyEquivalent: "")
        hint.isEnabled = false
        submenu.addItem(hint)

        submenu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func turnNightOff() {
        model.turnNightModeOff()
    }

    @objc private func selectIntensity(_ sender: NSMenuItem) {
        guard let intensity = NightModeSettings.Intensity(rawValue: sender.tag) else { return }
        model.nightIntensity = intensity
    }

    private func launchAtLoginItem() -> NSMenuItem {
        let item = NSMenuItem(title: L.t("launchAtLogin"), action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        item.target = self
        item.state = model.launchesAtLogin ? .on : .off
        return item
    }

    private func systemProcessesItem() -> NSMenuItem {
        let item = NSMenuItem(title: L.t("showSystemProcesses", model.hiddenSystemCount),
                              action: #selector(toggleSystemProcesses), keyEquivalent: "")
        item.target = self
        item.state = model.showsSystemProcesses ? .on : .off
        return item
    }

    /// Hangi sürümün kurulu olduğu görünsün (tıklanmaz).
    private func versionItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Shut Up The Mac \(model.appVersion)", action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func checkForUpdatesItem() -> NSMenuItem {
        let item = NSMenuItem(title: L.t("checkForUpdates"), action: #selector(checkForUpdates), keyEquivalent: "")
        item.target = self
        return item
    }

    private func quitItem() -> NSMenuItem {
        let item = NSMenuItem(title: L.t("quit"), action: #selector(quit), keyEquivalent: "")
        item.target = self
        return item
    }

    // MARK: Eylemler

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { return }
        model.setLanguage(code)
    }

    @objc private func toggleLaunchAtLogin() {
        model.launchesAtLogin.toggle()
    }

    @objc private func toggleSystemProcesses() {
        model.showsSystemProcesses.toggle()
    }

    @objc private func checkForUpdates() {
        model.checkForUpdates()
    }

    @objc private func quit() {
        model.quit()
    }
}
