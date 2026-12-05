import Foundation

/// Gece modu: dinamik aralık sıkıştırma + hafif konuşma vurgusu.
///
/// Problem: filmlerde diyalog çok kısık, aksiyon çok yüksek. İzleyici sesi sürekli
/// açıp kapatarak elle sıkıştırma yapıyor. Burada aynı işi otomatik yapıyoruz:
/// yüksek kısımları bastırıp (kompresör) tamamını yükseltiyoruz (makyaj kazancı),
/// böylece diyalog duyulur hâle gelirken patlamalar komşuyu uyandırmıyor.
///
/// Ek olarak 2.5 kHz civarına hafif bir yükseltme (presence) konuşmayı netleştiriyor;
/// insan sesinin anlaşılırlık bölgesi orası.
public struct NightModeSettings: Equatable {
    public enum Intensity: Int, CaseIterable {
        case light = 0, medium = 1, strong = 2

        /// Eşik (dBFS): bunun üstündeki sesler bastırılır.
        var thresholdDb: Float {
            switch self {
            case .light: return -20
            case .medium: return -24
            case .strong: return -30
            }
        }

        /// Oran: 4:1 demek, eşiğin 4 dB üstü çıkışta 1 dB olur.
        var ratio: Float {
            switch self {
            case .light: return 2.5
            case .medium: return 4
            case .strong: return 8
            }
        }

        /// Makyaj kazancı: sıkıştırmadan sonra tamamını yükseltir.
        var makeupDb: Float {
            switch self {
            case .light: return 3
            case .medium: return 5
            case .strong: return 8
            }
        }

        /// Konuşma vurgusu (2.5 kHz raf filtresi).
        var presenceDb: Float {
            switch self {
            case .light: return 1.5
            case .medium: return 3
            case .strong: return 4
            }
        }
    }

    public var intensity: Intensity

    public init(intensity: Intensity = .medium) {
        self.intensity = intensity
    }
}

/// Tek bir ses yolunun gece modu işlemcisi. Gerçek zamanlı iş parçacığında çalışır:
/// bellek ayırmaz, kilit kullanmaz.
public final class NightModeProcessor {

    // Kompresör durumu — kanallar bağlı (stereo görüntü kaymasın diye tek zarf)
    private var envelope: Float = 0
    private var attackCoef: Float = 0
    private var releaseCoef: Float = 0

    // Presence raf filtresi (kanal başına biquad durumu)
    private var shelf = BiquadCoefficients()
    private var stateLeft = BiquadState()
    private var stateRight = BiquadState()

    private var sampleRate: Float = 48_000
    private var settings = NightModeSettings()

    public init() {
        updateCoefficients()
    }

    public func configure(sampleRate: Float, settings: NightModeSettings) {
        guard sampleRate > 0 else { return }
        self.sampleRate = sampleRate
        self.settings = settings
        updateCoefficients()
    }

    private func updateCoefficients() {
        // 5 ms saldırı: patlama anında hızlı bastır. 220 ms bırakma: nefes alma
        // etkisi (pompalama) duyulmasın diye yavaş geri dön.
        attackCoef = 1 - exp(-1 / (0.005 * sampleRate))
        releaseCoef = 1 - exp(-1 / (0.220 * sampleRate))
        shelf = BiquadCoefficients(highShelfAt: 2_500, sampleRate: sampleRate,
                                   gainDb: settings.intensity.presenceDb)
        stateLeft = BiquadState()
        stateRight = BiquadState()
    }

    /// Karşılıklı (interleaved) stereo tamponu yerinde işler.
    @inline(__always)
    public func process(_ samples: UnsafeMutablePointer<Float>, frameCount: Int, channels: Int) {
        let threshold = settings.intensity.thresholdDb
        let ratio = settings.intensity.ratio
        let makeup = powf(10, settings.intensity.makeupDb / 20)

        for frame in 0..<frameCount {
            let base = frame * channels

            // Kanalların en yükseği zarfı sürer — stereo denge bozulmasın.
            var peak: Float = 0
            for channel in 0..<channels {
                let magnitude = abs(samples[base + channel])
                if magnitude > peak { peak = magnitude }
            }

            let coefficient = peak > envelope ? attackCoef : releaseCoef
            envelope += (peak - envelope) * coefficient

            // Kazanç hesabı dB alanında
            let envelopeDb = 20 * log10f(max(envelope, 1e-7))
            var gainDb: Float = 0
            if envelopeDb > threshold {
                gainDb = (threshold - envelopeDb) * (1 - 1 / ratio)
            }
            let gain = powf(10, gainDb / 20) * makeup

            for channel in 0..<channels {
                var value = samples[base + channel] * gain

                // Konuşma vurgusu (kanal başına ayrı filtre durumu)
                if channels == 2 && channel == 1 {
                    value = shelf.apply(value, state: &stateRight)
                } else {
                    value = shelf.apply(value, state: &stateLeft)
                }

                // Yumuşak sınırlayıcı: makyaj kazancı tepe noktalarını kırpmasın
                if value > 0.98 { value = 0.98 + (value - 0.98) * 0.05 }
                else if value < -0.98 { value = -0.98 + (value + 0.98) * 0.05 }

                samples[base + channel] = value
            }
        }
    }
}

// MARK: - Biquad

struct BiquadState {
    var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
}

struct BiquadCoefficients {
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0

    init() {}

    /// Audio EQ Cookbook'tan yüksek raf filtresi.
    init(highShelfAt frequency: Float, sampleRate: Float, gainDb: Float, slope: Float = 0.7) {
        let a = powf(10, gainDb / 40)
        let omega = 2 * Float.pi * frequency / sampleRate
        let sinOmega = sin(omega), cosOmega = cos(omega)
        let alpha = sinOmega / 2 * sqrt((a + 1 / a) * (1 / slope - 1) + 2)
        let twoSqrtAAlpha = 2 * sqrt(a) * alpha

        let b0 = a * ((a + 1) + (a - 1) * cosOmega + twoSqrtAAlpha)
        let b1 = -2 * a * ((a - 1) + (a + 1) * cosOmega)
        let b2 = a * ((a + 1) + (a - 1) * cosOmega - twoSqrtAAlpha)
        let a0 = (a + 1) - (a - 1) * cosOmega + twoSqrtAAlpha
        let a1 = 2 * ((a - 1) - (a + 1) * cosOmega)
        let a2 = (a + 1) - (a - 1) * cosOmega - twoSqrtAAlpha

        self.b0 = b0 / a0; self.b1 = b1 / a0; self.b2 = b2 / a0
        self.a1 = a1 / a0; self.a2 = a2 / a0
    }

    @inline(__always)
    func apply(_ input: Float, state: inout BiquadState) -> Float {
        let output = b0 * input + b1 * state.x1 + b2 * state.x2 - a1 * state.y1 - a2 * state.y2
        state.x2 = state.x1; state.x1 = input
        state.y2 = state.y1; state.y1 = output
        return output
    }
}
