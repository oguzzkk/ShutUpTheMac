import AVFoundation
import AppKit
import CoreAudio
import Combine
import ServiceManagement
import ShutUpCore

/// Panelin arkasındaki tek durum kaynağı.
@MainActor
final class ShutUpModel: ObservableObject {
    @Published private(set) var groups: [AppGroup] = []
    @Published var searchText: String = ""
    @Published var showsSystemProcesses = false

    /// Tek tek susturulmuş yardımcı süreçler. Süreç kimlikleri her açılışta
    /// değiştiği için bu bilgi kalıcı değildir — oturum boyunca geçerlidir.
    @Published private(set) var mutedProcesses: Set<pid_t> = []

    /// Ses *kısma* sistem sesini okumayı gerektirir ve bu izne tabidir.
    /// Susturma izin istemez; bu uyarı yalnızca seviye ayarını etkiler.
    @Published private(set) var needsAudioPermission = false

    private let monitor = AudioProcessMonitor()
    private let volumeEngine = VolumeEngine()
    private let settings = Settings.shared
    private var pendingApply: DispatchWorkItem?

    var mutedCount: Int { settings.mutedApps.count }

    /// "Öndeki hariç" için: bizden başka en son öne gelen uygulama (bundle ID'si yoksa nil).
    ///
    /// Yalnızca panel açılırken bakmak yetmiyordu: uygulama Spotlight/Finder ile öne gelince
    /// eski bir değer kalıyor, bundle ID'si olmayan bir uygulama öndeyken de eskisi seçilip
    /// asıl kullanılan uygulama susturuluyordu. Etkinleşme bildirimleriyle sürekli güncel.
    private var lastOtherFrontmost: String?

    private func trackFrontmostApps() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ownPID {
            lastOtherFrontmost = front.bundleIdentifier
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ownPID else { return }
            let bundleID = app.bundleIdentifier
            MainActor.assumeIsolated { self?.lastOtherFrontmost = bundleID }
        }
    }

    /// Şu an duyulmayan bir şey var mı? Menü simgesinin bantlı hâli buna bakar.
    ///
    /// Yalnızca `mutedCount`'a bakmak yetmiyor: "Hepsini sustur", "Öndeki hariç" ve
    /// tek uygulamayı solo'lamak artık dışlayıcı mod açıyor ve uygulamalara tek tek
    /// "ses 0" yazmıyor. O modda `mutedCount` 0 kaldığı için simge sakin görünüyordu.
    var isSilencing: Bool {
        settings.exclusiveMute || mutedCount > 0 || !mutedProcesses.isEmpty
    }

    /// Geri açılacak herhangi bir ayar var mı (susturma, kısma, dışlayıcı mod, tek süreç)?
    /// "Tümünü aç" düğmesi buna bakar; aksi hâlde tam en çok gerektiği anda —
    /// hepsi susturulmuşken — gizleniyordu.
    var hasAnythingToRestore: Bool {
        settings.exclusiveMute || !settings.volumes.isEmpty || !mutedProcesses.isEmpty
    }

    init() {
        monitor.onChange = { [weak self] processes in
            guard let self else { return }
            let fresh = Self.excludingSelf(AppGroup.group(processes, settings: settings))
            // Yalnızca gerçekten değiştiyse yayınla: her tazelemede yayınlamak
            // paneli sürekli yeniden çizdiriyor ve açık alt menüyü kapatıyordu.
            if fresh != groups { groups = fresh }
            scheduleApply()
        }
        monitor.start()

        // kayıt artık startListening() içinde, uygulama çalışmaya başladıktan sonra
    }

    /// Darwin bildirim kaydı NSApplication'ın çalışma döngüsü kurulduktan sonra yapılır;
    /// daha erken yapıldığında geri çağırım hiç tetiklenmiyordu.
    private var pollTimer: DispatchSourceTimer?
    private var lastSeenVolumes: [String: Float] = [:]

    func startListening() {
        Self.trace("startListening çağrıldı")
        trackFrontmostApps()
        lastSeenVolumes = settings.volumes

        // Yedek yol: ayarları düzenli olarak oku.
        //
        // RunLoop zamanlayıcısı kullanılamıyor: menü çubuğu uygulaması `open` ile
        // başlatıldığında App Nap ana döngüyü uyutuyor ve zamanlayıcı hiç tetiklenmiyor
        // (Terminal'den doğrudan başlatınca çalıştığı için uzun süre fark edilmedi).
        // DispatchSource zamanlayıcı kendi kuyruğunda çalışır, bu uykuya takılmaz.
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1.5, repeating: 1.5)
        timer.setEventHandler { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.settings.reload()
                    let current = self.settings.volumes
                    self.needsAudioPermission = self.volumeEngine.needsPermission
                    self.writeStatus()   // ses yolu arka planda kurulduğu için durumu burada tazeliyoruz
                    guard current != self.lastSeenVolumes else { return }
                    self.lastSeenVolumes = current
                    self.reapply()
                }
            }
        }
        timer.resume()
        pollTimer = timer

        Settings.observeChanges { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.settings.reload()
                self.lastSeenVolumes = self.settings.volumes
                self.reapply()
            }
        }
    }

    // MARK: Görünen liste

    /// Kullanıcıya dönük gruplar: arama filtresi uygulanmış, ses çalanlar üstte.
    var visibleGroups: [AppGroup] {
        let base = groups.filter { showsSystemProcesses || $0.isUserFacing }
        guard !searchText.isEmpty else { return base }
        return base.filter { group in
            group.name.localizedCaseInsensitiveContains(searchText)
                || group.members.contains { $0.name.localizedCaseInsensitiveContains(searchText) }
        }
    }

    var playingGroups: [AppGroup] { sortedByUsage(visibleGroups.filter(\.isPlaying)) }
    var quietGroups: [AppGroup] { sortedByUsage(visibleGroups.filter { !$0.isPlaying }) }

    /// Sık dokunulan uygulamalar üstte. Eşitlikte alfabetik — sıralama
    /// her açılışta zıplamasın, tahmin edilebilir kalsın.
    private func sortedByUsage(_ groups: [AppGroup]) -> [AppGroup] {
        groups.sorted { lhs, rhs in
            let lhsCount = settings.usageCount(lhs.bundleID)
            let rhsCount = settings.usageCount(rhs.bundleID)
            if lhsCount != rhsCount { return lhsCount > rhsCount }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// Kullanıcı bu uygulamaya dokundu — sıralamada yukarı çıkmasını sağlar.
    func recordUsage(_ bundleID: String) { settings.recordUsage(bundleID) }

    // MARK: Gece modu

    func isNightMode(_ bundleID: String) -> Bool { settings.isNightMode(bundleID) }

    var nightModeAppCount: Int { settings.nightModeApps.count }

    func showNightMenu() { optionsMenu.showNightMenu() }

    /// Gece modunu her yerde kapatır — menüdeki "Kapalı" seçeneği.
    func turnNightModeOff() {
        settings.nightModeApps = []
        reapply()
    }

    func toggleNightMode(_ group: AppGroup) {
        settings.recordUsage(group.bundleID)
        settings.setNightMode(!settings.isNightMode(group.bundleID), for: group.bundleID)
        reapply()
    }

    var nightIntensity: NightModeSettings.Intensity {
        get { settings.nightIntensity }
        set { settings.nightIntensity = newValue; reapply() }
    }

    // MARK: Arayüz dili

    var languageCode: String { settings.languageCode }

    private lazy var optionsMenu = OptionsMenu(model: self)

    func showOptionsMenu() { optionsMenu.show() }

    // MARK: Güncellemeler

    private let updater = Updater()

    /// Arka planda bulunmuş, kullanıcının henüz görmediği yeni sürüm (paneldeki şerit için).
    @Published private(set) var pendingUpdateVersion: String?

    func startUpdater() {
        updater.onPendingVersionChange = { [weak self] version in self?.pendingUpdateVersion = version }
        updater.start()
    }

    func checkForUpdates() { updater.checkForUpdates() }

    /// Sparkle bir güncelleme oturumunun ortasındaysa (ör. arka planda indiriyorsa) yeni kontrol
    /// başlatılamaz; menü öğesi o sırada pasif görünsün.
    var canCheckForUpdates: Bool { updater.canCheckForUpdates }

    var notificationPermission: String { updater.notificationPermission }
    var lastNotifiedUpdateVersion: String { updater.lastNotifiedVersion }

    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    func setLanguage(_ code: String) {
        settings.languageCode = code
        objectWillChange.send()
    }
    var hiddenSystemCount: Int { groups.filter { !$0.isUserFacing }.count }

    /// Kapalı olduğu hâlde susturulmuş kalanlar — "sesim neden yok" tuzağına karşı.
    var offlineMuted: [String] {
        let live = Set(groups.map(\.bundleID))
        return settings.mutedApps.subtracting(live).sorted()
    }

    // MARK: Eylemler

    func refresh() { monitor.refresh() }

    /// Süreç listesi saniyede birkaç kez değişebiliyor. Ses yolunu her seferinde
    /// yıkıp kurmak Core Audio'yu kilitliyordu; değişiklikler kısa bir pencerede toplanır.
    private func scheduleApply() {
        pendingApply?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Self.trace("uygula — grup: \(groups.count) · kısık: \(settings.attenuatedVolumes)")
            let targets = audioTargets()
            requestPermissionIfNeeded(hasTargets: !targets.isEmpty)
            volumeEngine.permissionGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            volumeEngine.apply(targets: targets)
            writeStatus()
        }
        pendingApply = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func toggle(_ group: AppGroup) {
        settings.recordUsage(group.bundleID)
        _ = settings.toggleMuted(for: group.bundleID)
        reapply()
    }

    func setMuted(_ muted: Bool, bundleID: String) {
        settings.setMuted(muted, for: bundleID)
        reapply()
    }

    /// Toplu işlem etkin mi? Etkinse düğme "geri al" görevi görür.
    var bulkActive: Bool { settings.exclusiveMute || settings.hasSnapshot }

    /// "Hepsini sustur" ↔ "geri al". İkinci basışta, ilk basıştan önceki
    /// seviyelerin tamamı (kısılmışlar dahil) aynen geri gelir.
    func toggleMuteAll() {
        if settings.exclusiveMute {
            settings.exclusiveMute = false
            settings.allowList = []
            if let snapshot = settings.snapshot {
                settings.volumes = snapshot
                settings.snapshot = nil
            }
        } else {
            settings.snapshot = settings.volumes
            settings.exclusiveMute = true
            settings.allowList = []
        }
        reapply()
    }

    /// Bu uygulama hariç her şeyi sustur (DAW'lardaki solo mantığı).
    /// İkinci kez basıldığında solo'dan önceki duruma dönülür.
    func solo(_ group: AppGroup) {
        settings.recordUsage(group.bundleID)

        if isSoloed(group) {
            settings.exclusiveMute = false
            settings.allowList = []
            if let snapshot = settings.snapshot {
                settings.volumes = snapshot
                settings.snapshot = nil
            }
            reapply()
            return
        }

        if !settings.exclusiveMute { settings.snapshot = settings.volumes }
        settings.exclusiveMute = true
        settings.allowList = [group.bundleID]
        reapply()
    }

    /// Yalnızca bu uygulama duyuluyor mu? (Düğmenin açık/kapalı görünmesi için.)
    func isSoloed(_ group: AppGroup) -> Bool {
        settings.exclusiveMute && settings.allowList == [group.bundleID]
    }

    /// Öndeki uygulama hariç her şeyi sustur. Bu da geri alınabilir:
    /// ilk basışta önceki durum saklanır.
    func soloFrontmost() {
        // Panel tıklanınca öne Shut Up The Mac geçebiliyor; o an bakılırsa uygulama kendini
        // seçip asıl kullanılan uygulamayı da susturuyordu. Önde biz varsak (süreç kimliğiyle
        // bakılıyor; imzasız derlemede bundle ID yok), bizden önce öndeki uygulama kullanılır.
        // Öndeki uygulama tanınamıyorsa (bundle ID yok) ya da kapanmışsa hiçbir şey yapılmaz.
        let front = NSWorkspace.shared.frontmostApplication
        let candidate = (front != nil && front?.processIdentifier != ProcessInfo.processInfo.processIdentifier)
            ? front?.bundleIdentifier
            : lastOtherFrontmost
        guard let frontmost = candidate,
              !NSRunningApplication.runningApplications(withBundleIdentifier: frontmost).isEmpty else { return }
        // Anlık görüntü yalnızca mod gerçekten açılacaksa alınır: önce alınıp sonra
        // vazgeçilince düğme "Geri al"a dönüyor, basınca da her şeyi susturuyordu.
        if !settings.exclusiveMute { settings.snapshot = settings.volumes }
        settings.exclusiveMute = true
        settings.allowList = [frontmost]
        reapply()
    }

    func unmuteAll() {
        settings.exclusiveMute = false
        settings.allowList = []
        settings.volumes = [:]
        settings.snapshot = nil      // artık geri dönülecek bir durum kalmadı
        mutedProcesses = []          // tek tek susturulmuş yardımcı süreçler de açılsın
        reapply()
    }

    func isMuted(_ bundleID: String) -> Bool { settings.isMuted(bundleID) }

    /// Yardımcı süreç, ya kendi başına ya da bağlı olduğu uygulama üzerinden susturulmuş olabilir.
    func isMuted(process: AudioProcess) -> Bool {
        settings.isMuted(process.owner.bundleID) || mutedProcesses.contains(process.pid)
    }

    func toggleProcess(_ process: AudioProcess) {
        settings.recordUsage(process.owner.bundleID)
        if mutedProcesses.contains(process.pid) {
            mutedProcesses.remove(process.pid)
        } else {
            mutedProcesses.insert(process.pid)
        }
        reapply()
    }

    /// Grup ve süreç seviyesindeki susturmaları tek bir istek hâline getirir.
    /// Uygulamanın o anki durumunu diske yazar; `shutup status` bunu okur.
    /// Private tap'ler yalnızca onları yaratan sürece göründüğü için dışarıdan
    /// doğrulamanın başka yolu yok.
    private var lastStatusPayload: Data?

    private func writeStatus() {
        let status: [String: Any] = [
            "guncelleme": ISO8601DateFormatter().string(from: Date()),
            "susturulmus": settings.mutedApps.sorted(),
            "kisilmis": settings.attenuatedVolumes.mapValues { Int($0 * 100) },
            "sureclerSusturulmus": mutedProcesses.sorted().map(Int.init),
            "sesYoluCalisiyor": volumeEngine.isRunning,
            "izlenenUygulama": groups.count,
            "izinGerekiyor": volumeEngine.needsPermission,
            "kuruluTap": volumeEngine.activeTapCount,
            "yolunCikisAygiti": volumeEngine.boundOutputDevices,
            "sesKesilmesi": VolumeEngine.overloads,
            // Ölçerler her yazımdan sonra sıfırlanıyor: kümülatif tepe yerine
            // "son birkaç saniyede ne geçti" bilgisi çok daha kullanışlı.
            "olcer": ["giris": VolumeEngine.meters.inputPeak,
                      "cikis": VolumeEngine.meters.outputPeak,
                      "cagri": VolumeEngine.meters.callbacks],
            "tumunuAcGorunur": hasAnythingToRestore,
            "simgeBantli": isSilencing,
            "mikrofonIzni": AVCaptureDevice.authorizationStatus(for: .audio).rawValue,
            "surum": appVersion,
            "guncellemeBekliyor": pendingUpdateVersion ?? "",
            "bildirimIzni": notificationPermission,
            "sonBildirilenSurum": lastNotifiedUpdateVersion,
        ]
        // Zaman damgası dışındaki içerik aynıysa diske yazma (yoklama her 1,5 sn çalışıyor).
        var comparable = status
        comparable.removeValue(forKey: "guncelleme")
        guard let fingerprint = try? JSONSerialization.data(withJSONObject: comparable, options: [.sortedKeys]) else { return }
        guard fingerprint != lastStatusPayload else { return }
        lastStatusPayload = fingerprint

        guard let data = try? JSONSerialization.data(withJSONObject: status, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: Settings.statusFileURL)
        VolumeEngine.meters.reset()
    }

    /// Ses yolunun kuracağı hedefler: hangi uygulamanın hangi süreçleri, hangi kazançla.
    /// Susturma ayrı bir mekanizma değil, kazancı 0 olan seviyedir.
    /// Ayarı olan her uygulama için ses yolu kurulur — o an sessiz olsa bile.
    ///
    /// Önce yalnızca ses çalanlara kuruyordum; yanlıştı: susturmanın anlamı
    /// uygulama *çalmaya başladığında* sessiz olması. Geç kurulan yol, her sesin
    /// ilk yarım saniyesini kaçırıyordu (bildirim sesleri gibi kısa seslerde hepsini).
    private func audioTargets() -> [VolumeEngine.Target] {
        let livePIDs = Set(groups.flatMap { $0.members.map(\.pid) })
        mutedProcesses.formIntersection(livePIDs)   // kapanan süreçlerin kaydını bırak

        // Gördüğümüz süreçleri öğren: uygulama kapanınca da susturmayı sürdürebilmek için.
        for group in groups {
            settings.learnMembers(group.members.compactMap(\.bundleID) + [group.bundleID],
                                  for: group.bundleID)
        }

        if settings.exclusiveMute { return exclusiveTargets() }

        var targets = groups.compactMap { group -> VolumeEngine.Target? in
            let groupVolume = settings.volume(for: group.bundleID)

            let night = settings.isNightMode(group.bundleID) ? settings.nightSettings : nil

            // Gece modu açıksa ses tam seviyede olsa da yol kurulur: sesi işlememiz gerekiyor.
            if groupVolume < 1 || night != nil {
                return VolumeEngine.Target(bundleID: group.bundleID, name: group.name,
                                           members: Set(group.members.map(\.id)),
                                           processBundleIDs: Set(group.members.compactMap(\.bundleID)),
                                           gain: groupVolume, nightMode: night)
            }

            let individual = group.members.filter { mutedProcesses.contains($0.pid) }
            guard !individual.isEmpty else { return nil }
            return VolumeEngine.Target(bundleID: group.bundleID, name: group.name,
                                       members: Set(individual.map(\.id)),
                                       processBundleIDs: Set(individual.compactMap(\.bundleID)),
                                       gain: 0)
        }

        // Ayarı olup da şu an listede görünmeyen uygulamalar: süreçleri uykuda ya da
        // uygulama kapalı. Öğrenilmiş bundle ID'lerle yolu ayakta tutuyoruz ki
        // ses çaldıkları ilk anda sessiz olsunlar.
        var covered = Set(targets.map(\.bundleID))

        // Kapalı uygulamalar için gece modu da sürsün
        for bundleID in settings.nightModeApps where !covered.contains(bundleID) {
            let known = settings.knownMembers(of: bundleID)
            guard !known.isEmpty else { continue }
            covered.insert(bundleID)
            targets.append(VolumeEngine.Target(bundleID: bundleID,
                                               name: bundleID.split(separator: ".").last.map(String.init) ?? bundleID,
                                               members: [], processBundleIDs: Set(known),
                                               gain: settings.volume(for: bundleID),
                                               nightMode: settings.nightSettings))
        }

        for (bundleID, gain) in settings.attenuatedVolumes where !covered.contains(bundleID) {
            let known = settings.knownMembers(of: bundleID)
            guard !known.isEmpty else { continue }
            targets.append(VolumeEngine.Target(bundleID: bundleID,
                                               name: bundleID.split(separator: ".").last.map(String.init) ?? bundleID,
                                               members: [],
                                               processBundleIDs: Set(known),
                                               gain: gain))
        }

        return targets
    }

    /// "Şunlar hariç her şey sussun" modunun hedefleri.
    ///
    /// Tek bir dışlayıcı tap kuruluyor: izin listesindekiler dışarıda, kalan her şey
    /// kapsamda. Sonradan doğan süreçler (yeni sekme, test için açılan pencere) kuralın
    /// içinde doğduğu için sessiz başlıyor — liste tabanlı yöntemde yarım saniyelik
    /// bir sızıntı penceresi vardı, böylece tamamen kapandı.
    private func exclusiveTargets() -> [VolumeEngine.Target] {
        var excludedMembers: Set<AudioObjectID> = []
        var excludedBundles: Set<String> = []

        for bundleID in settings.allowList {
            excludedBundles.insert(bundleID)
            excludedBundles.formUnion(settings.knownMembers(of: bundleID))
            if let group = groups.first(where: { $0.bundleID == bundleID }) {
                excludedMembers.formUnion(group.members.map(\.id))
                excludedBundles.formUnion(group.members.compactMap(\.bundleID))
            }
        }
        if let own = Bundle.main.bundleIdentifier { excludedBundles.insert(own) }

        var targets = [VolumeEngine.Target(
            bundleID: "\u{0000}exclusive",
            name: "izinliler hariç her şey",
            members: excludedMembers,
            processBundleIDs: excludedBundles,
            gain: 0,
            exclusive: true)]

        // İzin listesindekilerden sesi işlenmesi gerekenler (kısık ya da gece modu)
        // kendi yollarını korur.
        for group in groups where settings.allowList.contains(group.bundleID) {
            let level = settings.volume(for: group.bundleID)
            let night = settings.isNightMode(group.bundleID) ? settings.nightSettings : nil
            if level < 1 || night != nil {
                targets.append(VolumeEngine.Target(bundleID: group.bundleID, name: group.name,
                                                   members: Set(group.members.map(\.id)),
                                                   processBundleIDs: Set(group.members.compactMap(\.bundleID)),
                                                   gain: level, nightMode: night))
                continue
            }

            // Uygulama duyuluyor ama içinden tek tek susturulmuş yardımcı süreçler var:
            // dışlayıcı tap onları kapsamadığı için kendi sessiz yolları olmalı (mod dışındaki gibi).
            let individual = group.members.filter { mutedProcesses.contains($0.pid) }
            guard !individual.isEmpty else { continue }
            targets.append(VolumeEngine.Target(bundleID: group.bundleID, name: group.name,
                                               members: Set(individual.map(\.id)),
                                               processBundleIDs: Set(individual.compactMap(\.bundleID)),
                                               gain: 0))
        }

        // İzinli ama şu an kapalı uygulamalar: kısık seviyeleri ya da gece modları, mod
        // dışındaki gibi öğrenilmiş bundle ID'lerle ayakta tutulur; yoksa açıldıkları ilk
        // anda tam seviyede ve işlenmeden çalıyorlardı.
        let live = Set(groups.map(\.bundleID))
        for bundleID in settings.allowList where !live.contains(bundleID) {
            let level = settings.volume(for: bundleID)
            let night = settings.isNightMode(bundleID) ? settings.nightSettings : nil
            guard level < 1 || night != nil else { continue }
            let known = settings.knownMembers(of: bundleID)
            guard !known.isEmpty else { continue }
            targets.append(VolumeEngine.Target(bundleID: bundleID,
                                               name: bundleID.split(separator: ".").last.map(String.init) ?? bundleID,
                                               members: [], processBundleIDs: Set(known),
                                               gain: level, nightMode: night))
        }
        return targets
    }

    /// Girişte otomatik başlatma. SMAppService, kullanıcının Sistem Ayarları →
    /// Giriş Öğeleri listesinde görünür ve oradan da kapatılabilir.
    var launchesAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            // Geçici bir yerden çalışırken kayıt o yola yapılır ve uygulama taşınınca bozulur.
            if newValue && AppLocation.isTemporary {
                AppLocation.askToMove()
                return
            }
            do {
                if newValue {
                    if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                Self.trace("girişte başlatma değiştirilemedi: \(error)")
            }
            UserDefaults.standard.set(!newValue, forKey: Self.optedOutKey)
            objectWillChange.send()
        }
    }

    private static let optedOutKey = "userDisabledLaunchAtLogin"

    /// Girişte başlatmayı garanti eder. Uygulama başka bir klasöre taşınınca
    /// eski kayıt geçersiz kalıyor; bu yüzden her açılışta durum denetlenir.
    /// Kullanıcı seçeneği kapattıysa bir daha kendiliğinden açılmaz.
    func ensureLaunchAtLogin() {
        guard !UserDefaults.standard.bool(forKey: Self.optedOutKey) else { return }
        guard SMAppService.mainApp.status != .enabled else { return }
        do { try SMAppService.mainApp.register() } catch { Self.trace("girişte başlatma kurulamadı: \(error)") }
    }

    /// Sistem sesi okuma iznini ister ve ardından ses yolunu yeniden dener.
    func requestAudioPermission() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Self.trace("izin sonucu: \(granted)")
                    self.volumeEngine.clearPermissionBlock()
                    self.needsAudioPermission = false
                    self.reapply()
                }
            }
        }
    }

    func openPrivacySettings() {
        // macOS, tap ile sistem sesi okuyan uygulamaları bu panelde listeliyor.
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        NSWorkspace.shared.open(url)
    }

    func quit() {
        volumeEngine.tearDown()   // çıkarken kimsenin sesi kısılı kalmasın
        NSApp.terminate(nil)
    }

    /// Uygulama kendi kendini listelemesin.
    private static func excludingSelf(_ groups: [AppGroup]) -> [AppGroup] {
        let own = Bundle.main.bundleIdentifier
        return groups.filter { $0.bundleID != own }
    }

    func releaseAll() {
        volumeEngine.tearDown()
    }

    func volume(_ bundleID: String) -> Float { settings.volume(for: bundleID) }

    /// Kaydırıcı sürüklenirken `live` kullanılır: yalnızca kazanç güncellenir,
    /// süreç listesi yeniden taranmaz — aksi hâlde her piksel için tam tarama olurdu.
    func setVolume(_ volume: Float, bundleID: String, live: Bool = false) {
        if !live { settings.recordUsage(bundleID) }   // sürükleme bitince bir kez say
        settings.setVolume(volume, for: bundleID)
        if live {
            volumeEngine.apply(targets: audioTargets())
            objectWillChange.send()
        } else {
            reapply()
        }
    }

    static func trace(_ message: String) {
        let line = "[\(Date().formatted(date: .omitted, time: .standard))] \(message)\n"
        if let data = line.data(using: .utf8) {
            if let handle = FileHandle(forWritingAtPath: "/tmp/shutup-app.log") {
                handle.seekToEndOfFile(); handle.write(data); try? handle.close()
            } else {
                try? data.write(to: URL(fileURLWithPath: "/tmp/shutup-app.log"))
            }
        }
    }

    private var didAskForPermission = false

    /// İlk kez bir şey susturulduğunda/kısıldığında izni iste.
    /// İzin olmadan ses yolu kurulamıyor, dolayısıyla susturma da çalışmıyor.
    private func requestPermissionIfNeeded(hasTargets: Bool) {
        guard hasTargets, !didAskForPermission else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
        didAskForPermission = true
        Self.trace("izin isteniyor")
        requestAudioPermission()
    }

    private func reapply() {
        monitor.refresh()
        let fresh = Self.excludingSelf(AppGroup.group(monitor.processes, settings: settings))
        if fresh != groups { groups = fresh }
        let targets = audioTargets()
        requestPermissionIfNeeded(hasTargets: !targets.isEmpty)
        volumeEngine.permissionGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        volumeEngine.apply(targets: targets)
        writeStatus()
        objectWillChange.send()
    }
}
