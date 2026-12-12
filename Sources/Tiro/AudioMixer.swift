import Foundation
import AVFoundation

/// Mischt zwei Quellen (Systemaudio-Tap + Mic) zu 16 kHz mono → s16.
///
/// - Jede Quelle hat einen eigenen (stateful) `AVAudioConverter`, gespeist über die
///   pull-basierte Block-API `convert(to:error:withInputFrom:)` – die einzige API, die
///   Sample-Rate-Wandlung unterstützt (20.11 per Probe verifiziert; `convert(to:from:)`
///   macht nur Simple-Conversion und wirft beim Resamplen).
/// - Pauschale native-Format-Buffer liegen pro Quelle in einem Ring und werden vom
///   Input-Block slice-weise ausgegeben. Leerer Ring midstream → `.noDataNow`
///   (nicht terminal); `.endOfStream` wird erst im finalen `flush()` gesendet, um den
///   Resampler-Rest abzugeben. Der Converter-Zustand (Resampler-Latenz) bleibt so über
///   alle Calls erhalten.
/// - Mic wird mit `micGain` skaliert; Mix = tap + mic*gain (clamp nach s16).
/// - Ausrichtung: Jeder Buffer trägt die Host-Zeit seiner Aufnahme. Fehlt einer Quelle etwas
///   (späterer Start, Gerätewechsel), wird mit Stille aufgefüllt; zu spät Geliefertes verworfen.
///   So liegen Mic und Systemaudio im Mix zeitgleich.
/// - Lead-Lag-Guard: Liefert eine Quelle > `maxDriftFrames` (~0,5 s) nichts, läuft die andere
///   allein weiter (statt auf sie zu warten).
/// - Optional `EchoCanceller`: Lautsprecher-Echo aus dem Mic entfernen, dann erst mischen.
/// - Alle Arbeit läuft auf der serialen `mixQueue`; `enqueueTap`/`enqueueMic`/`removeMic`
///   sind von jedem Thread aufrufbar (dispatchen intern). Quell-Buffer dürfen interleaved
///   oder non-interleaved sein (Core-Audio-Taps liefern i. d. R. interleaved Stereo).
final class AudioMixer {
    private let mixQueue = DispatchQueue(label: "tiro.mixer", qos: .userInitiated)
    private let targetFormat: AVAudioFormat
    private let micGain: Float
    private let maxDriftFrames: Int

    /// Safety-Limit der Drain-Schleife (verhindert Endlosschleifen/Allocation-Runs).
    private let drainIterationLimit = 500
    /// Ring-Safety-Limit (~30 s @48 kHz): darüber wird der älteste Puffer verworfen.
    private static let ringMaxFrames = 1_440_000

    private struct Source {
        let inFormat: AVAudioFormat
        let converter: AVAudioConverter?
        var ring: [AVAudioPCMBuffer] = []
    }

    private var tapSource: Source?
    private var micSource: Source?
    private var tapBuffer: [Float] = []
    private var micBuffer: [Float] = []
    private var ringOverflowLogged = false
    /// Host-Zeit (s) von Position 0 des Mixes; Positionen in 16-kHz-Frames.
    private var startTime: Double?
    private var mixedPosition = 0
    /// Kleinere Abweichungen (Jitter, Resampler) bleiben unkorrigiert.
    private static let alignTolerance = 320      // 20 ms
    private var paddedTap = 0, paddedMic = 0
    private let echo: EchoCanceller?
    private var echoTap: [Float] = [], echoMic: [Float] = []
    private var echoDelayedTap: [Float]?
    /// Nach dem finalen Flush: spät eintreffende Buffer verwerfen.
    private var finished = false

    /// s16-Frames (16 kHz mono) – wird auf der mixQueue aufgerufen.
    var onFrames: (([Int16]) -> Void)?
    /// Pegel (RMS) pro 100 ms: (Systemaudio, Mic inkl. Gain) – auf der mixQueue, im Gleichtakt
    /// mit den ausgegebenen Frames (Fenster i = Sekunde i·0,1 der meeting.wav).
    var onLevels: ((Float, Float) -> Void)?

    private let levelWindow = Int(AppConstants.outputSampleRate * LevelLog.windowSeconds)
    private var levelSystemSum: Float = 0
    private var levelMicSum: Float = 0
    private var levelCount = 0

    // MARK: Diagnose (nur mixQueue)

    /// Eingangsstatistik einer Quelle im Heartbeat-Fenster.
    private struct SourceStats {
        var buffers = 0
        var frames = 0
        var rate: Double = 0
        var since = Date()
        var lastBuffer: Date?
        mutating func add(_ pcm: AVAudioPCMBuffer) {
            buffers += 1
            frames += Int(pcm.frameLength)
            rate = pcm.format.sampleRate
            lastBuffer = Date()
        }
    }
    private var tapStats = SourceStats()
    private var micStats = SourceStats()
    private var trimmedTap = 0, trimmedMic = 0
    private var passthroughTap = 0, passthroughMic = 0
    private var emittedFrames = 0
    private var emittedTotal = 0
    private var converterErrors = 0
    private var peakSystem: Float = 0, peakMic: Float = 0
    private var windowStart = Date()
    private let sessionStart = Date()
    private var heartbeat: DispatchSourceTimer?
    private static let heartbeatInterval: TimeInterval = 10

    /// - Parameters:
    ///   - tapFormat: natives Format des Systemaudio-Taps (z. B. 48 kHz stereo float32)
    ///   - micFormat: natives Mic-Format (optional; nil = Mic deaktiviert)
    ///   - micGain: Skalierung der eigenen Stimme im Mix
    ///   - cancelEcho: Lautsprecher-Echo aus dem Mic entfernen
    init(tapFormat: AVAudioFormat, micFormat: AVAudioFormat?, micGain: Double, cancelEcho: Bool) {
        self.targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                          sampleRate: AppConstants.outputSampleRate,
                                          channels: AVAudioChannelCount(AppConstants.outputChannels),
                                          interleaved: false)!
        self.micGain = Float(micGain)
        self.echo = cancelEcho && micFormat != nil ? EchoCanceller() : nil
        self.maxDriftFrames = Int(0.5 * AppConstants.outputSampleRate)

        // AVAudioConverter-Initialisierung ist failable (nicht throwing).
        self.tapSource = Source(inFormat: tapFormat,
                                converter: AVAudioConverter(from: tapFormat, to: targetFormat))
        if let micFormat {
            self.micSource = Source(inFormat: micFormat,
                                    converter: AVAudioConverter(from: micFormat, to: targetFormat))
        }
        if tapSource?.converter == nil {
            Log.error(.mixer, "Tap-Converter nicht verfügbar (\(tapFormat) → \(targetFormat)) – Systemaudio-Quelle entfällt")
        }
        Log.info(.mixer, "Mixer: Tap \(tapFormat), Mic \(micFormat.map { "\($0)" } ?? "aus"), Gain \(micGain), Echo-Filter \(cancelEcho), Ziel \(targetFormat)")
        let timer = DispatchSource.makeTimerSource(queue: mixQueue)
        timer.schedule(deadline: .now() + Self.heartbeatInterval, repeating: Self.heartbeatInterval)
        timer.setEventHandler { [weak self] in self?.heartbeatTick(final: false) }
        timer.resume()
        heartbeat = timer
        if micFormat != nil, micSource?.converter == nil {
            Log.error(.mixer, "Mic-Converter nicht verfügbar (\(micFormat!) → \(targetFormat)) – Mic-Quelle entfällt")
        }
    }

    // MARK: - Einträge (von Tap-IO-Queue / Mic-Audio-Thread)

    func enqueueTap(_ pcm: AVAudioPCMBuffer, hostTime: UInt64? = nil) {
        mixQueue.async { [self] in
            guard !finished, pcm.frameLength > 0, var source = tapSource else { return }
            tapBuffer.append(contentsOf: adapt(&source, to: pcm.format, name: "Tap"))
            tapStats.add(pcm)
            source.ring.append(pcm)
            guardRing(&source.ring)
            var fresh = drain(&source, flush: false)
            trimmedTap += align(&fresh, behind: &tapBuffer, hostTime: hostTime, padded: &paddedTap)
            tapBuffer.append(contentsOf: fresh)
            mixStep(flush: false)
            tapSource = source
        }
    }

    func enqueueMic(_ pcm: AVAudioPCMBuffer, hostTime: UInt64? = nil) {
        mixQueue.async { [self] in
            guard !finished, pcm.frameLength > 0, var source = micSource else { return }
            micBuffer.append(contentsOf: adapt(&source, to: pcm.format, name: "Mic"))
            micStats.add(pcm)
            source.ring.append(pcm)
            guardRing(&source.ring)
            var fresh = drain(&source, flush: false)
            trimmedMic += align(&fresh, behind: &micBuffer, hostTime: hostTime, padded: &paddedMic)
            micBuffer.append(contentsOf: fresh)
            mixStep(flush: false)
            micSource = source
        }
    }

    /// Richtet frisch konvertierte Frames an der Host-Zeit aus: Lücke → Stille in `buffer`,
    /// Überlappung mit bereits Gemischtem/Gepuffertem → vorne abschneiden (Rückgabe: Anzahl).
    private func align(_ fresh: inout [Float], behind buffer: inout [Float],
                       hostTime: UInt64?, padded: inout Int) -> Int {
        guard let hostTime, !fresh.isEmpty else { return 0 }
        let t = AVAudioTime.seconds(forHostTime: hostTime)
        guard let start = startTime else { startTime = t; return 0 }
        let offset = Int(((t - start) * AppConstants.outputSampleRate).rounded())
            - (mixedPosition + buffer.count)
        if offset > Self.alignTolerance {
            // Unplausibel große Sprünge (Uhr, Ruhezustand) nicht auffüllen.
            guard offset < 60 * Int(AppConstants.outputSampleRate) else {
                startTime = start + Double(offset) / AppConstants.outputSampleRate
                return 0
            }
            buffer.append(contentsOf: [Float](repeating: 0, count: offset))
            padded += offset
        } else if offset < -Self.alignTolerance {
            let drop = min(-offset, fresh.count)
            fresh.removeFirst(drop)
            return drop
        }
        return 0
    }

    /// Formatwechsel einer Quelle (anderes Gerät/andere Rate): alten Converter ausspülen
    /// (liefert dessen Rest), neuen für das neue Format anlegen.
    private func adapt(_ source: inout Source, to format: AVAudioFormat, name: String) -> [Float] {
        guard format != source.inFormat else { return [] }
        let rest = drain(&source, flush: true)
        Log.notice(.mixer, "\(name)-Format \(source.inFormat.sampleRate) Hz/\(source.inFormat.channelCount) ch → \(format.sampleRate) Hz/\(format.channelCount) ch – Converter neu (Rest \(rest.count) Frames)")
        source = Source(inFormat: format, converter: AVAudioConverter(from: format, to: targetFormat))
        if source.converter == nil {
            Log.error(.mixer, "\(name)-Converter für \(format) nicht anlegbar – Quelle liefert ab jetzt nichts")
        }
        // Messfenster neu, sonst vergleicht der Heartbeat Frames zweier Raten.
        if name == "Tap" { tapStats = SourceStats() } else { micStats = SourceStats() }
        return rest
    }

    // MARK: - Session-Ende

    /// Führt `action` seriell auf der Mix-Queue aus (z. B. WAV schließen
    /// am Meeting-Ende – muss im selben serialen Kontext laufen wie `onFrames`).
    func onMixQueue(_ action: @escaping () -> Void) {
        mixQueue.async(execute: action)
    }

    /// Synchron auf der Mix-Queue (nur beim App-Beenden; nie von der Mix-Queue selbst).
    func syncOnMixQueue(_ action: () -> Void) {
        mixQueue.sync(execute: action)
    }

    /// Mic-Quelle entfernen (z. B. Mic-Start fehlgeschlagen) – Tap läuft allein weiter.
    func removeMic() {
        mixQueue.async { [self] in
            micSource = nil
            micBuffer.removeAll()
        }
    }

    /// Meeting-Ende – NUR AUF DER mixQueue aufrufen (im `onMixQueue`-Block, damit die
    /// geflushten Frames noch vor `WAVWriter.close` ankommen).
    /// Danach werden weitere Buffer verworfen.
    func flushOnQueue() {
        guard !finished else { return }
        defer {
            heartbeatTick(final: true)
            finished = true
            heartbeat?.cancel()
            heartbeat = nil
        }
        if var source = tapSource {
            tapBuffer.append(contentsOf: drain(&source, flush: true))
            tapSource = source
        }
        if var source = micSource {
            micBuffer.append(contentsOf: drain(&source, flush: true))
            micSource = source
        }
        mixStep(flush: true)
    }

    // MARK: - Kern (nur mixQueue)

    /// Leert den Ring einer Quelle über den (stateful) Converter auf 16k mono.
    /// `flush`: nach leerem Ring `.endOfStream` → der Converter gibt seinen
    /// Resampler-Rest aus (einmalig, nur am Meeting-Ende; danach ist der Converter
    /// intern "reset" und wird ohnehin nicht mehr genutzt).
    private func drain(_ source: inout Source, flush: Bool) -> [Float] {
        guard let conv = source.converter else { return [] }
        let inFmt = source.inFormat
        var ring = source.ring
        var out: [Float] = []
        let cap: AVAudioFrameCount = 4096
        var iterations = 0

        while true {
            iterations += 1
            if iterations > drainIterationLimit {
                Log.warning(.mixer, "drain-Safetylimit (\(drainIterationLimit)) erreicht – Rest bleibt im Ring (\(ring.count) Buffer)")
                break
            }
            if ring.isEmpty && !flush { break }
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: cap) else { break }

            var ringIdx = 0
            var ringOff = 0
            var err: NSError?
            let status = conv.convert(to: outBuf, error: &err, withInputFrom: { needed, outStatus in
                while ringIdx < ring.count {
                    let buf = ring[ringIdx]
                    let avail = Int(buf.frameLength) - ringOff
                    if avail > 0 {
                        // `needed` ist nur Vorschlag (weniger → Block wird erneut
                        // aufgerufen). `needed == 0` ist eine Status-Abfrage: ein Frame
                        // liefern, um die Kausalität zu wahren.
                        let n = needed == 0 ? 1 : min(avail, Int(needed))
                        if let slice = Self.slice(of: buf, frames: n, from: ringOff, format: inFmt) {
                            outStatus.pointee = .haveData
                            ringOff += n
                            if ringOff == Int(buf.frameLength) {
                                ringIdx += 1
                                ringOff = 0
                            }
                            return slice
                        }
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    ringIdx += 1
                    ringOff = 0
                }
                outStatus.pointee = flush ? .endOfStream : .noDataNow
                return nil
            })

            if outBuf.frameLength > 0, let ch = outBuf.floatChannelData {
                out.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: Int(outBuf.frameLength)))
            }

            // Ring komprimieren: voll konsumierte Puffer raus, Teil-Rest als Tail-Buffer.
            if ringIdx > 0 || ringOff > 0 {
                var newRing: [AVAudioPCMBuffer] = []
                if ringIdx < ring.count && ringOff > 0 {
                    if let t = Self.tail(of: ring[ringIdx], from: ringOff) {
                        newRing.append(t)
                    }
                    newRing.append(contentsOf: ring.dropFirst(ringIdx + 1))
                } else {
                    newRing.append(contentsOf: ring.dropFirst(ringIdx))
                }
                ring = newRing
            }

            if let e = err {
                converterErrors += 1
                if converterErrors == 1 || converterErrors % 100 == 0 {
                    Log.error(.mixer, "Converter-Fehler (\(inFmt) → 16 kHz, bisher \(converterErrors)×): \(Log.describe(e))")
                }
                break
            }
            if ring.isEmpty && status != .haveData { break }
            if outBuf.frameLength == 0 && !flush { break }
        }

        source.ring = ring
        return out
    }

    /// Mischt die konvertierten Frames beider Quellen. Fehlt eine, läuft die andere nach
    /// `maxDriftFrames` (bzw. am Ende: sofort) allein weiter.
    private func mixStep(flush: Bool) {
        mix(min(tapBuffer.count, micBuffer.count))
        let limit = flush ? 0 : maxDriftFrames
        if tapBuffer.count > limit, micBuffer.isEmpty {
            passthroughTap += tapBuffer.count
            micBuffer = [Float](repeating: 0, count: tapBuffer.count)
            mix(tapBuffer.count)
        } else if micBuffer.count > limit, tapBuffer.isEmpty {
            passthroughMic += micBuffer.count
            tapBuffer = [Float](repeating: 0, count: micBuffer.count)
            mix(micBuffer.count)
        }
        if flush, echo != nil {
            // Rest des angefangenen Blocks und den verzögerten letzten Block ausgeben.
            let open = echoTap.count
            let pad = [Float](repeating: 0, count: 2 * EchoCanceller.block - open)
            cancelEcho(tap: pad, mic: pad)
        }
    }

    private func mix(_ n: Int) {
        guard n > 0 else { return }
        let tap = Array(tapBuffer.prefix(n)), mic = Array(micBuffer.prefix(n))
        tapBuffer.removeFirst(n)
        micBuffer.removeFirst(n)
        mixedPosition += n
        if echo != nil { cancelEcho(tap: tap, mic: mic) } else { output(tap: tap, mic: mic) }
    }

    /// Blockweise durch den Echo-Filter; der Systemton wird um dessen Block mitverzögert.
    private func cancelEcho(tap: [Float], mic: [Float]) {
        guard let echo else { return }
        echoTap += tap
        echoMic += mic
        let n = EchoCanceller.block
        var i = 0
        while i + n <= echoTap.count {
            let t = Array(echoTap[i..<i + n])
            let clean = echo.process(reference: t, mic: Array(echoMic[i..<i + n]))
            if let delayed = echoDelayedTap { output(tap: delayed, mic: clean) }
            echoDelayedTap = t
            i += n
        }
        echoTap.removeFirst(i)
        echoMic.removeFirst(i)
    }

    private func output(tap: [Float], mic: [Float]) {
        var mixed = [Float](); mixed.reserveCapacity(tap.count)
        for i in 0..<tap.count {
            let m = mic[i] * micGain
            meter(tap[i], m)
            mixed.append(tap[i] + m)
        }
        emit(mixed)
    }

    /// Pegel-Fenster füttern (ein Aufruf pro ausgegebenem Frame).
    @inline(__always)
    private func meter(_ system: Float, _ mic: Float) {
        levelSystemSum += system * system
        levelMicSum += mic * mic
        levelCount += 1
        if levelCount == levelWindow {
            let n = Float(levelWindow)
            let sys = (levelSystemSum / n).squareRoot(), mic = (levelMicSum / n).squareRoot()
            peakSystem = max(peakSystem, sys)
            peakMic = max(peakMic, mic)
            onLevels?(sys, mic)
            levelSystemSum = 0
            levelMicSum = 0
            levelCount = 0
        }
    }

    /// Float → s16 (clamp auf ±1.0) → `onFrames`.
    private func emit(_ frames: [Float]) {
        var s16 = [Int16](); s16.reserveCapacity(frames.count)
        for f in frames {
            s16.append(Int16(max(-1.0, min(1.0, Double(f))) * 32767.0))
        }
        emittedFrames += s16.count
        onFrames?(s16)
    }

    deinit { heartbeat?.cancel() }

    /// Alle 10 s (und am Ende): Was kam pro Quelle an, mit welcher echten Rate, was ging
    /// raus, was wurde verworfen. Abweichungen (falsche Rate → Tempo/Tonhöhe, Quelle
    /// liefert nichts) werden als Warnung markiert.
    private func heartbeatTick(final: Bool) {
        guard !finished else { return }
        let now = Date()
        let window = now.timeIntervalSince(windowStart)
        guard window > 0.5 else { return }
        func db(_ x: Float) -> String { x > 0 ? String(format: "%.0f dB", 20 * log10(x)) : "−∞" }
        func src(_ name: String, _ st: SourceStats, present: Bool) -> String {
            guard present else { return "\(name): aus" }
            let span = now.timeIntervalSince(st.since)
            let measured = span > 0 ? Double(st.frames) / span : 0
            var t = "\(name): \(st.buffers) Buffer, \(String(format: "%.0f", measured)) Frames/s (Format \(Int(st.rate)) Hz)"
            if let last = st.lastBuffer {
                let idle = now.timeIntervalSince(last)
                if idle > 2 { t += ", letzter Buffer vor \(String(format: "%.1f", idle)) s" }
            } else {
                t += ", KEINE Daten"
            }
            return t
        }
        emittedTotal += emittedFrames
        let line = "Heartbeat \(String(format: "%.0f", now.timeIntervalSince(sessionStart))) s · "
            + src("Tap", tapStats, present: tapSource != nil) + ", Pegel max \(db(peakSystem)) · "
            + src("Mic", micStats, present: micSource != nil) + ", Pegel max \(db(peakMic)) · "
            + "Mix \(String(format: "%.0f", Double(emittedFrames) / window)) Frames/s (Soll 16000), gesamt \(String(format: "%.1f", Double(emittedTotal) / AppConstants.outputSampleRate)) s"
            + ", offen Tap \(tapBuffer.count)/Mic \(micBuffer.count)"
            + ", verworfen Tap \(trimmedTap)/Mic \(trimmedMic), aufgefüllt Tap \(paddedTap)/Mic \(paddedMic), solo Tap \(passthroughTap)/Mic \(passthroughMic)"
            + (final ? " (Ende)" : "")
        Log.info(.mixer, line)

        // Auffälligkeiten
        for (name, st, present) in [("Tap", tapStats, tapSource != nil), ("Mic", micStats, micSource != nil)] where present {
            let span = now.timeIntervalSince(st.since)
            guard span >= 5 else { continue }
            if st.buffers == 0 {
                Log.warning(.mixer, "\(name) liefert seit \(String(format: "%.0f", span)) s keine Daten")
            } else if st.rate > 0 {
                let measured = Double(st.frames) / span
                if abs(measured - st.rate) / st.rate > 0.05, st.lastBuffer.map({ now.timeIntervalSince($0) < 2 }) == true {
                    Log.warning(.mixer, "\(name): \(String(format: "%.0f", measured)) Frames/s, Format sagt \(Int(st.rate)) Hz – Tempo/Tonhöhe stimmt nicht oder Aussetzer")
                }
            }
        }
        if trimmedTap + trimmedMic > 1600 {
            Log.warning(.mixer, "Ausrichtung hat verworfen: Tap \(trimmedTap) / Mic \(trimmedMic) Frames (16 kHz) – zu spät geliefert")
        }

        tapStats = SourceStats(rate: tapStats.rate)
        micStats = SourceStats(rate: micStats.rate)
        trimmedTap = 0; trimmedMic = 0; paddedTap = 0; paddedMic = 0; passthroughTap = 0; passthroughMic = 0
        emittedFrames = 0
        peakSystem = 0; peakMic = 0
        windowStart = now
    }

    // MARK: - Puffer-Helfer

    /// Verhindert unbegrenztes Ring-Wachstum (z. B. wenn die mixQueue blockiert war):
    /// älteste Puffer verwerfen.
    private func guardRing(_ ring: inout [AVAudioPCMBuffer]) {
        var total = 0
        for b in ring { total += Int(b.frameLength) }
        while total > Self.ringMaxFrames, ring.count > 1 {
            total -= Int(ring.removeFirst().frameLength)
            if !ringOverflowLogged {
                ringOverflowLogged = true
                Log.error(.mixer, "Ring-Überlauf (> \(Self.ringMaxFrames) Frames) – älteste Audiodaten verworfen; Mix-Queue blockiert?")
            }
        }
    }

    /// Tail eines (teilweise konsumierten) Buffers: neuer Buffer ab `offset`.
    private static func tail(of buf: AVAudioPCMBuffer, from offset: Int) -> AVAudioPCMBuffer? {
        buf.copyFrames(from: offset, count: Int(buf.frameLength) - offset)
    }

    /// Kopiert `frames` Frames ab `offset` aus `buf` (beliebiges PCM-Layout,
    /// interleaved oder nicht – s. `AVAudioPCMBuffer.copyFrames`).
    private static func slice(of buf: AVAudioPCMBuffer, frames: Int, from offset: Int,
                              format: AVAudioFormat) -> AVAudioPCMBuffer? {
        buf.copyFrames(from: offset, count: frames)
    }
}
