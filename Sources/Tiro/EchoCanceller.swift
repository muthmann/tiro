import Accelerate
import Foundation

/// Entfernt das Lautsprecher-Echo aus dem Mic (16 kHz mono). Referenz ist das Systemaudio,
/// das Tiro ohnehin getrennt aufnimmt; beide müssen zeitlich ausgerichtet sein (AudioMixer).
///
/// Partitionierter Kalman-Filter im Frequenzbereich (Enzner/Vary): lernt den Weg
/// Lautsprecher → Mic laufend mit und bleibt stabil, wenn beide gleichzeitig sprechen.
/// Danach dämpft ein Nachfilter den Rest. Ohne Echo (Kopfhörer) bleibt das Mic unverändert.
///
/// Nur seriell benutzen (Mix-Queue).
final class EchoCanceller {
    static let block = 256                  // 16 ms
    private static let fftSize = 512
    private static let bins = 257
    private static let partitions = 20      // 320 ms Echo-Länge
    private static let transition: Float = 0.998
    private static let noiseSmoothing: Float = 0.8
    /// Nachfilter: angenommener Rest des geschätzten Echos (−14 dB), stärkste Dämpfung −20 dB.
    private static let residual: Float = 0.04
    private static let overSubtraction: Float = 2
    private static let minGain: Float = 0.1

    private struct Spectrum {
        var re: [Float], im: [Float]
        init() {
            re = [Float](repeating: 0, count: EchoCanceller.bins)
            im = re
        }
    }

    private let setup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))!
    private var x: [Spectrum]               // Referenz-Spektren, neueste zuerst
    private var h: [Spectrum]
    private var p: [[Float]]
    private var noise = [Float](repeating: 0, count: bins)
    private var lastReference = [Float](repeating: 0, count: block)
    /// Geglättete Leistung von Mic und Filter-Ausgang (Sicherung, s. `process`).
    private var micLevel: Float = 0, outLevel: Float = 0
    /// Blöcke in Folge mit Referenz, in denen der Filter nichts brachte.
    private var uselessBlocks = 0
    // Nachfilter (STFT 512/256, Wurzel-Hann) – verzögert um einen Block.
    private let window: [Float]
    private var lastError = [Float](repeating: 0, count: block)
    private var lastEcho = [Float](repeating: 0, count: block)
    private var overlap = [Float](repeating: 0, count: block)
    private var errorPower = [Float](repeating: 0, count: bins)
    private var echoPower = [Float](repeating: 0, count: bins)
    private var gains = [Float](repeating: 1, count: bins)

    init() {
        x = (0..<Self.partitions).map { _ in Spectrum() }
        h = x
        // Spätere Teile des Raums sind leiser.
        p = (0..<Self.partitions).map { [Float](repeating: Self.initialUncertainty($0), count: Self.bins) }
        window = (0..<Self.fftSize).map { sinf(.pi * (Float($0) + 0.5) / Float(Self.fftSize)) }
    }

    private static func initialUncertainty(_ partition: Int) -> Float { 0.5 * powf(0.8, Float(partition)) }

    deinit { vDSP_destroy_fftsetup(setup) }

    /// Ein Block (256 Frames). Das Ergebnis gehört zum vorherigen Block (16 ms Verzögerung).
    func process(reference: [Float], mic: [Float]) -> [Float] {
        let n = Self.block, bins = Self.bins
        x.insert(spectrum(lastReference + reference), at: 0)
        x.removeLast()
        lastReference = reference

        // Digitale Stille (Mic fehlt, aufgefüllte Lücke): nichts zu filtern, nichts zu lernen.
        guard vDSP.sumOfSquares(mic) > 0 else {
            return postfilter(error: mic, echo: mic)
        }

        // Echo schätzen
        var y = Spectrum()
        var power = [Float](repeating: 0, count: bins)   // Σ |X|²·P
        for q in 0..<Self.partitions {
            for k in 0..<bins {
                let xr = x[q].re[k], xi = x[q].im[k], hr = h[q].re[k], hi = h[q].im[k]
                y.re[k] += xr * hr - xi * hi
                y.im[k] += xr * hi + xi * hr
                power[k] += (xr * xr + xi * xi) * p[q][k]
            }
        }
        let echo = Array(inverse(y)[n...])
        let error = zip(mic, echo).map { $0 - $1 }
        let e = spectrum([Float](repeating: 0, count: n) + error)

        // Kalman-Update
        for k in 0..<bins {
            let pw = e.re[k] * e.re[k] + e.im[k] * e.im[k]
            noise[k] = Self.noiseSmoothing * noise[k] + (1 - Self.noiseSmoothing) * pw
        }
        let a2 = Self.transition * Self.transition
        for q in 0..<Self.partitions {
            var g = Spectrum()
            for k in 0..<bins {
                let xr = x[q].re[k], xi = x[q].im[k]
                let mu = p[q][k] / (0.5 * power[k] + noise[k] + 1e-6)
                g.re[k] = mu * (xr * e.re[k] + xi * e.im[k])
                g.im[k] = mu * (xr * e.im[k] - xi * e.re[k])
                p[q][k] *= max(0, 1 - 0.5 * mu * (xr * xr + xi * xi))
            }
            // Nur die erste Hälfte der Impulsantwort ist gültig.
            var t = inverse(g)
            for i in n..<Self.fftSize { t[i] = 0 }
            g = spectrum(t)
            for k in 0..<bins {
                h[q].re[k] += g.re[k]
                h[q].im[k] += g.im[k]
                let hh = h[q].re[k] * h[q].re[k] + h[q].im[k] * h[q].im[k]
                p[q][k] = a2 * p[q][k] + (1 - a2) * hh
            }
        }
        // Nie lauter als das Mic selbst (Einschwingen, Kopfhörer): dann unverändert durchlassen.
        micLevel = 0.95 * micLevel + 0.05 * vDSP.sumOfSquares(mic)
        outLevel = 0.95 * outLevel + 0.05 * vDSP.sumOfSquares(error)
        let useful = outLevel < micLevel
        // Echoweg geändert (anderes Gerät, andere Lautstärke): neu ansetzen.
        uselessBlocks = outLevel > 0.9 * micLevel && vDSP.sumOfSquares(reference) > 1e-3
            ? uselessBlocks + 1 : (useful ? 0 : uselessBlocks)
        if uselessBlocks > 40 {
            uselessBlocks = 0
            for q in 0..<Self.partitions {
                for k in 0..<bins { p[q][k] = max(p[q][k], Self.initialUncertainty(q)) }
            }
        }
        return postfilter(error: useful ? error : mic,
                          echo: useful ? echo : [Float](repeating: 0, count: n))
    }

    private func postfilter(error: [Float], echo: [Float]) -> [Float] {
        let n = Self.block
        var e = spectrum(zip(lastError + error, window).map(*))
        let y = spectrum(zip(lastEcho + echo, window).map(*))
        lastError = error
        lastEcho = echo
        for k in 0..<Self.bins {
            let pe = e.re[k] * e.re[k] + e.im[k] * e.im[k]
            let py = y.re[k] * y.re[k] + y.im[k] * y.im[k]
            errorPower[k] = 0.6 * errorPower[k] + 0.4 * pe
            echoPower[k] = max(0.8 * echoPower[k], py)    // Nachhall nachlaufen lassen
            let rest = Self.overSubtraction * Self.residual * echoPower[k]
            let target = max(Self.minGain, 1 - rest / (errorPower[k] + 1e-9))
            gains[k] = target < gains[k] ? target : 0.5 * gains[k] + 0.5 * target
            e.re[k] *= gains[k]
            e.im[k] *= gains[k]
        }
        let t = zip(inverse(e), window).map(*)
        let out = (0..<n).map { overlap[$0] + t[$0] }
        overlap = Array(t[n...])
        return out
    }

    // MARK: - FFT (512, reell)

    private func spectrum(_ t: [Float]) -> Spectrum {
        var re = [Float](repeating: 0, count: 256), im = re
        var s = Spectrum()
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                t.withUnsafeBytes {
                    vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, 256)
                }
                vDSP_fft_zrip(setup, &split, 1, 9, FFTDirection(FFT_FORWARD))
            }
        }
        // vDSP liefert 2·DFT; Gleichanteil und Nyquist liegen gepackt in Bin 0.
        for k in 1..<256 { s.re[k] = re[k] * 0.5; s.im[k] = im[k] * 0.5 }
        s.re[0] = re[0] * 0.5
        s.re[256] = im[0] * 0.5
        return s
    }

    private func inverse(_ s: Spectrum) -> [Float] {
        var re = Array(s.re[0..<256]), im = Array(s.im[0..<256])
        im[0] = s.re[256]
        var t = [Float](repeating: 0, count: Self.fftSize)
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zrip(setup, &split, 1, 9, FFTDirection(FFT_INVERSE))
                t.withUnsafeMutableBytes {
                    vDSP_ztoc(&split, 1, $0.bindMemory(to: DSPComplex.self).baseAddress!, 2, 256)
                }
            }
        }
        return t.map { $0 / Float(Self.fftSize) }
    }
}
