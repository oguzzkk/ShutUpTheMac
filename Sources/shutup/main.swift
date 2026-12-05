import Foundation
import CoreAudio
import ShutUpCore

/// Otomasyon yüzü: Shortcuts, Alfred, Terminal ya da başka betiklerden sürülebilir.
/// Ayarları yazar ve çalışan uygulamaya "uygula" sinyali gönderir.

let settings = Settings.shared

/// IOProc ile ana iş parçacığı arasında tepe değeri taşımak için basit kutu.
final class PeakBox: @unchecked Sendable { var value: Float = 0 }

/// Core Audio durum kodunu hataya çevirir (çekirdekteki eşdeğeri modül içine kapalı).
func check(_ status: OSStatus, _ what: String) throws {
    guard status == noErr else {
        throw NSError(domain: "shutup", code: Int(status),
                      userInfo: [NSLocalizedDescriptionKey: "\(what) başarısız (OSStatus \(status))"])
    }
}
let arguments = Array(CommandLine.arguments.dropFirst())

func printList(verbose: Bool) throws {
    // Panelle aynı sıralama: sık dokunulanlar üstte, sonra alfabetik.
    let groups = try AppGroup.current(settings: settings).sorted { lhs, rhs in
        if lhs.isPlaying != rhs.isPlaying { return lhs.isPlaying }
        let lhsCount = settings.usageCount(lhs.bundleID)
        let rhsCount = settings.usageCount(rhs.bundleID)
        if lhsCount != rhsCount { return lhsCount > rhsCount }
        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }
    for group in groups where verbose || group.isUserFacing {
        let level = settings.volume(for: group.bundleID)
        let state: String
        switch level {
        case 0: state = "sustur"
        case 1: state = "tam"
        default: state = "%\(Int(level * 100))"
        }
        let marker = group.isPlaying ? "▶︎" : " ·"
        print("\(marker) \(group.name.padding(toLength: 26, withPad: " ", startingAt: 0)) \(state.padding(toLength: 8, withPad: " ", startingAt: 0)) \(group.bundleID)")
        if verbose {
            for member in group.members {
                print("       \(member.isPlaying ? "▶︎" : "·") \(member.name) · pid \(member.pid)")
            }
        }
    }
}

/// Kullanıcı tam bundle ID yazmak zorunda kalmasın: isimle de eşleşsin.
func resolve(_ query: String) throws -> String {
    let groups = try AppGroup.current(settings: settings)
    if query.hasPrefix("pid:"), let pid = pid_t(query.dropFirst(4)) {
        if let match = groups.first(where: { $0.members.contains { $0.pid == pid } }) {
            return match.bundleID
        }
    }
    if let exact = groups.first(where: { $0.bundleID.caseInsensitiveCompare(query) == .orderedSame }) {
        return exact.bundleID
    }
    if let byName = groups.first(where: { $0.name.localizedCaseInsensitiveContains(query) }) {
        return byName.bundleID
    }
    throw NSError(domain: "shutup", code: 1,
                  userInfo: [NSLocalizedDescriptionKey: "'\(query)' eşleşmedi. 'shutup list' ile bak."])
}

do {
    switch arguments.first {
    case "list", nil:
        try printList(verbose: arguments.contains("--all"))

    case "mute", "sustur":
        guard arguments.count >= 2 else { throw NSError(domain: "shutup", code: 2, userInfo: [NSLocalizedDescriptionKey: "kullanım: shutup mute <uygulama>"]) }
        let bundleID = try resolve(arguments[1])
        settings.recordUsage(bundleID)
        settings.setMuted(true, for: bundleID)
        settings.broadcastChange()
        print("🔇 \(bundleID)")

    case "unmute", "ac":
        guard arguments.count >= 2 else { throw NSError(domain: "shutup", code: 2, userInfo: [NSLocalizedDescriptionKey: "kullanım: shutup unmute <uygulama>"]) }
        let bundleID = try resolve(arguments[1])
        settings.recordUsage(bundleID)
        settings.setMuted(false, for: bundleID)
        settings.broadcastChange()
        print("🔊 \(bundleID)")

    case "volume", "seviye":
        guard arguments.count >= 3, let percent = Float(arguments[2]) else {
            throw NSError(domain: "shutup", code: 2, userInfo: [NSLocalizedDescriptionKey: "kullanım: shutup volume <uygulama> <0-100>"])
        }
        let bundleID = try resolve(arguments[1])
        settings.recordUsage(bundleID)
        settings.setVolume(percent / 100, for: bundleID)
        settings.broadcastChange()
        print("🎚  \(bundleID) → %\(Int(percent))")

    case "selftest":
        // Motoru bu süreçte kurar: hata varsa IPC'ye değil motora bakmak için.
        guard arguments.count >= 3, let percent = Float(arguments[2]) else {
            throw NSError(domain: "shutup", code: 2, userInfo: [NSLocalizedDescriptionKey: "kullanım: shutup selftest <uygulama> <0-100>"])
        }
        let bundleID = try resolve(arguments[1])
        let groups = try AppGroup.current(settings: settings)
        VolumeEngine.trace = true
        let engine = VolumeEngine()
        guard let group = groups.first(where: { $0.bundleID == bundleID }) else { break }
        engine.apply(targets: [VolumeEngine.Target(bundleID: bundleID, name: group.name,
                                                   members: Set(group.members.map(\.id)),
                                                   gain: percent / 100)])
        print("motor çalışıyor mu: \(engine.isRunning)")
        for line in Diagnostics.audioObjects() { print("  " + line) }
        print("8 saniye bu seviyede kalıyor, dinle...")
        for second in 1...8 {
            VolumeEngine.meters.reset()
            Thread.sleep(forTimeInterval: 1)
            let m = VolumeEngine.meters
            let ratio = m.inputPeak > 0 ? m.outputPeak / m.inputPeak : 0
            print(String(format: "  %d. sn — çağrı:%d  giriş tepe:%.5f  çıkış tepe:%.5f  oran:%.3f",
                         second, m.callbacks, m.inputPeak, m.outputPeak, ratio))
            fflush(stdout)
        }
        engine.tearDown()
        print("motor kapatıldı, ses normale döndü")

    case "status", "durum":
        if let data = try? Data(contentsOf: Settings.statusFileURL),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        } else {
            print("Durum dosyası yok — uygulama çalışmıyor olabilir.")
        }

    case "exclusive":
        // "Şunlar hariç her şey" tap'i gerçekten dışlıyor mu? Ses yolunu kurup ölçer.
        // kullanım: shutup exclusive <haric-tutulacak>  |  shutup exclusive pid:1234
        let keepAudible = arguments.count > 1 ? arguments[1] : ""
        let groups = try AppGroup.current(settings: settings)

        var excludedProcesses: [AudioObjectID] = []
        var excludedBundles: [String] = []
        if keepAudible.hasPrefix("pid:"), let pid = pid_t(keepAudible.dropFirst(4)) {
            for group in groups {
                for member in group.members where member.pid == pid {
                    excludedProcesses.append(member.id)
                    if let bundle = member.bundleID { excludedBundles.append(bundle) }
                }
            }
        } else if !keepAudible.isEmpty {
            let bundleID = try resolve(keepAudible)
            for group in groups where group.bundleID == bundleID {
                excludedProcesses.append(contentsOf: group.members.map(\.id))
                excludedBundles.append(contentsOf: group.members.compactMap(\.bundleID))
            }
        }

        let description = CATapDescription()
        description.isExclusive = true
        description.processes = excludedProcesses
        if #available(macOS 26.0, *), !excludedBundles.isEmpty {
            description.bundleIDs = excludedBundles
        }
        description.isMixdown = true
        description.isMono = false
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        description.name = "exclusive deneme"

        var tapID = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tapID), "tap")
        defer { AudioHardwareDestroyProcessTap(tapID) }
        guard let tapUID = stringProperty(tapID, kAudioTapPropertyUID) else { break }
        print("dışlanan: \(keepAudible.isEmpty ? "(hiçbiri — küresel tap)" : keepAudible) · süreç \(excludedProcesses.count) · bundle \(excludedBundles.count)")

        var outputID = AudioObjectID(0); var outSize = UInt32(4)
        var outAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &outAddr, 0, nil, &outSize, &outputID)
        guard let outputUID = stringProperty(outputID, kAudioDevicePropertyDeviceUID) else { break }

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "exclusive deneme",
            kAudioAggregateDeviceUIDKey: "com.oguzkaan.shutupthemac.test.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: 1]],
        ]
        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), "aggregate")
        defer { AudioHardwareDestroyAggregateDevice(aggregateID) }

        // Tanı amaçlı tepe taşıyıcı (çekirdekteki DSP kutusuna bağımlı olmasın)
        final class PeakBox: @unchecked Sendable { var value: Float = 0 }
        let peakBox = PeakBox()
        var procID: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { _, inputData, _, outputData, _ in
            let outputs = UnsafeMutableAudioBufferListPointer(outputData)
            for buffer in outputs { memset(buffer.mData, 0, Int(buffer.mDataByteSize)) }
            let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
            for buffer in inputs {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float32.self) else { continue }
                let count = Int(buffer.mDataByteSize) / MemoryLayout<Float32>.size
                for index in 0..<count where abs(data[index]) > peakBox.value { peakBox.value = abs(data[index]) }
            }
        }, "IOProc")
        guard let procID else { break }
        defer { AudioDeviceStop(aggregateID, procID); AudioDeviceDestroyIOProcID(aggregateID, procID) }
        try check(AudioDeviceStart(aggregateID, procID), "başlatma")

        let seconds = arguments.count > 2 ? (Int(arguments[2]) ?? 6) : 6
        for second in 1...seconds {
            peakBox.value = 0
            Thread.sleep(forTimeInterval: 1)
            print(String(format: "  %d. sn — tap'e düşen tepe: %.5f", second, peakBox.value))
            fflush(stdout)
        }

    case "debug":
        print("Çalışan tap'ler ve aggregate aygıtlar:")
        for line in Diagnostics.audioObjects() { print("  " + line) }

    case "solo", "yalniz":
        // Paneldeki satır düğmesiyle aynı davranış: bu hariç hepsini sustur,
        // ikinci çağrıda önceki duruma dön.
        guard arguments.count >= 2 else { throw NSError(domain: "shutup", code: 2, userInfo: [NSLocalizedDescriptionKey: "kullanım: shutup solo <uygulama>"]) }
        let bundleID = try resolve(arguments[1])
        let groups = try AppGroup.current(settings: settings).filter(\.isUserFacing)
        let others = groups.filter { $0.bundleID != bundleID }
        _ = others
        let alreadySolo = settings.exclusiveMute && settings.allowList == [bundleID]

        if alreadySolo {
            settings.exclusiveMute = false
            settings.allowList = []
            if let snapshot = settings.snapshot {
                settings.volumes = snapshot
                settings.snapshot = nil
            }
            print("↩︎ solo kapatıldı, önceki duruma dönüldü")
        } else {
            if !settings.exclusiveMute { settings.snapshot = settings.volumes }
            settings.exclusiveMute = true
            settings.allowList = [bundleID]
            print("🎧 yalnız \(bundleID) duyuluyor (sonradan açılanlar da susar)")
        }
        settings.recordUsage(bundleID)
        settings.broadcastChange()

    case "muteall", "hepsi":
        // Panel düğmesiyle aynı davranış: ikinci çağrıda önceki duruma döner.
        if settings.exclusiveMute {
            settings.exclusiveMute = false
            settings.allowList = []
            if let snapshot = settings.snapshot {
                settings.volumes = snapshot
                settings.snapshot = nil
            }
            settings.broadcastChange()
            print("↩︎ önceki duruma dönüldü")
        } else {
            settings.snapshot = settings.volumes
            settings.exclusiveMute = true      // liste değil kural: "izinliler hariç her şey"
            settings.allowList = []
            settings.broadcastChange()
            print("🔇 hepsi susturuldu (sonradan açılanlar dahil; geri almak için tekrar çalıştır)")
        }

    case "lang", "dil":
        if arguments.count >= 2 {
            let code = arguments[1]
            guard L.languages.contains(where: { $0.code == code }) else {
                print("bilinmeyen dil: \(code)")
                print("seçenekler: " + L.languages.map(\.code).joined(separator: " "))
                exit(1)
            }
            settings.languageCode = code
            settings.broadcastChange()
            print("dil: \(L.languages.first { $0.code == code }?.name ?? code)")
        } else {
            for entry in L.languages {
                print((entry.code == settings.languageCode ? "✓ " : "  ") + entry.code.padding(toLength: 4, withPad: " ", startingAt: 0) + entry.name)
            }
        }

    case "night", "gece":
        guard arguments.count >= 2 else {
            print("kullanım: shutup night <uygulama> [on|off]   ·   shutup night level <hafif|orta|guclu>")
            print("şiddet: \(settings.nightIntensity)")
            print("açık olanlar: " + (settings.nightModeApps.sorted().joined(separator: ", ")))
            break
        }
        if arguments[1] == "level" || arguments[1] == "seviye" {
            let map: [String: NightModeSettings.Intensity] = ["hafif": .light, "light": .light,
                                                              "orta": .medium, "medium": .medium,
                                                              "guclu": .strong, "güçlü": .strong, "strong": .strong]
            guard arguments.count >= 3, let level = map[arguments[2].lowercased()] else {
                print("seçenekler: hafif | orta | guclu"); exit(1)
            }
            settings.nightIntensity = level
            settings.broadcastChange()
            print("gece modu şiddeti: \(level)")
            break
        }
        let bundleID = try resolve(arguments[1])
        let enable = arguments.count < 3 ? !settings.isNightMode(bundleID) : (arguments[2] != "off")
        settings.recordUsage(bundleID)
        settings.setNightMode(enable, for: bundleID)
        settings.broadcastChange()
        print("\(enable ? "🌙 açık" : "☀️ kapalı"): \(bundleID)")

    case "nighttest":
        // Gece modunu sentetik "film" sinyaliyle ölçer: kısık diyalog ↔ yüksek aksiyon.
        let sampleRate: Float = 48_000
        let channels = 2
        let sectionFrames = Int(sampleRate * 2)

        func makeSignal() -> [Float] {
            var samples: [Float] = []
            let sections: [(Float, Float)] = [(0.03, 300), (0.60, 80), (0.03, 300), (0.60, 80)]
            for (amplitude, frequency) in sections {
                for frame in 0..<sectionFrames {
                    let value = amplitude * sin(2 * .pi * frequency * Float(frame) / sampleRate)
                    for _ in 0..<channels { samples.append(value) }
                }
            }
            return samples
        }

        func rmsDb(_ samples: [Float], section: Int) -> Float {
            let start = section * sectionFrames * channels
            let end = start + sectionFrames * channels
            let measureStart = start + (end - start) / 2   // zarf otursun
            var sum: Float = 0
            for index in measureStart..<end { sum += samples[index] * samples[index] }
            return 20 * log10(max(sqrt(sum / Float(end - measureStart)), 1e-7))
        }

        for intensity in NightModeSettings.Intensity.allCases {
            var samples = makeSignal()
            let beforeQuiet = rmsDb(samples, section: 0)
            let beforeLoud = rmsDb(samples, section: 1)

            let processor = NightModeProcessor()
            processor.configure(sampleRate: sampleRate, settings: NightModeSettings(intensity: intensity))
            samples.withUnsafeMutableBufferPointer { buffer in
                processor.process(buffer.baseAddress!, frameCount: sectionFrames * 4, channels: channels)
            }

            let afterQuiet = rmsDb(samples, section: 2)
            let afterLoud = rmsDb(samples, section: 3)
            print("\(intensity):")
            print(String(format: "   diyalog: %.1f → %.1f dB  (%+.1f)", beforeQuiet, afterQuiet, afterQuiet - beforeQuiet))
            print(String(format: "   patlama: %.1f → %.1f dB  (%+.1f)", beforeLoud, afterLoud, afterLoud - beforeLoud))
            print(String(format: "   aradaki fark: %.1f dB → %.1f dB", beforeLoud - beforeQuiet, afterLoud - afterQuiet))
        }

    case "forget", "sirala-sifirla":
        settings.resetUsage()
        print("kullanım sıklığı sıfırlandı, sıralama alfabetiğe döndü")

    case "reset":
        settings.exclusiveMute = false
        settings.allowList = []
        settings.snapshot = nil
        settings.volumes = [:]
        settings.broadcastChange()
        print("tüm ayarlar sıfırlandı")

    default:
        print("""
        Shut Up The Mac — komut satırı

          shutup list [--all]            uygulamaları ve seviyelerini listele
          shutup mute <uygulama>         sustur
          shutup unmute <uygulama>       sesi geri aç
          shutup volume <uygulama> <0-100>  seviye ayarla
          shutup solo <uygulama>         bu hariç hepsini sustur / tekrar çalıştırınca geri al
          shutup muteall                 hepsini sustur / tekrar çalıştırınca geri al
          shutup night <uygulama> [on|off]  gece modu (diyalogları yükseltir)
          shutup night level <hafif|orta|guclu>
          shutup lang [kod]              arayüz dilini göster / değiştir
          shutup status                  uygulamanın o anki durumu
          shutup reset                   hepsini tam sese döndür

        <uygulama> yerine isim parçası da yazabilirsin: shutup volume chrome 30
        """)
    }
} catch {
    print("Hata: \(error.localizedDescription)")
    exit(1)
}
