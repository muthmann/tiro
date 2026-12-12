import Foundation
import AVFoundation
import CoreAudio
import TiroObjC

/// Nimmt das eigene Mikrofon auf (AVAudioEngine, Default-Input).
/// TCC: Mikrofon (NSMicrophoneUsageDescription in der Info.plist).
///
/// Ablauf: `prepare()` (liefert das Format für den Mixer) → `start(onAudio:)` → `stop()`.
///
/// Wechselt das Eingabegerät (z. B. AirPods raus → MacBook-Mic, wieder rein → AirPods),
/// bleibt eine AVAudioEngine am alten Gerät hängen und liefert nichts mehr. Daher: bei
/// Default-Input-Wechsel oder Engine-Konfigurationsänderung eine frische Engine am
/// aktuellen Default-Input starten. Die Buffer tragen ihr (ggf. neues) Format – der
/// Mixer passt seinen Converter an. Alle Methoden auf dem Main-Thread aufrufen.
///
/// Start, Stopp und Freigabe der Engine laufen auf `engineQueue`: Sie können bei
/// Gerätewechseln hängen und dürfen den Main-Thread nicht mitreißen.
final class MicCapture {
    enum MicError: LocalizedError {
        case permissionDenied
        case noInputDevice
        case startFailed(String)
        case deviceNotReady(String)
        var errorDescription: String? {
            switch self {
            case .permissionDenied: return String(localized: "Microphone access not allowed (System Settings → Privacy & Security → Microphone).")
            case .noInputDevice: return String(localized: "No audio input device (mic) available.")
            case let .startFailed(msg): return String(localized: "Starting the microphone failed: \(msg)")
            case let .deviceNotReady(msg): return String(localized: "Microphone not ready yet (\(msg)).")
            }
        }
    }

    /// Aktuelle Engine – nur auf `engineQueue` anfassen.
    private final class EngineBox { var engine = AVAudioEngine() }
    private let box = EngineBox()
    private let engineQueue = DispatchQueue(label: "tiro.mic.engine", qos: .userInitiated)
    private var running = false
    /// Natives Format des Inputs beim Start (z. B. 48 kHz mono Float32).
    private(set) var inputFormat: AVAudioFormat?

    private var onAudio: ((AVAudioPCMBuffer, UInt64?) -> Void)?
    private var configObserver: NSObjectProtocol?
    private var inputListener: AudioObjectPropertyListenerBlock?
    private let listenerQueue = DispatchQueue(label: "tiro.mic.listener")
    private var restartWork: DispatchWorkItem?
    /// Fehlversuche seit dem letzten Geräte-Event (Gerät im Umbau → kurz später erneut).
    private var restartAttempts = 0
    private static let maxRestartAttempts = 12
    private static let restartRetryDelay: TimeInterval = 0.5

    static func describe(_ s: AVAuthorizationStatus) -> String {
        switch s {
        case .authorized: return "erteilt"
        case .denied: return "verweigert"
        case .restricted: return "eingeschränkt"
        case .notDetermined: return "noch nicht gefragt"
        @unknown default: return "unbekannt (\(s.rawValue))"
        }
    }

    static var isPermissionDenied: Bool {
        let s = AVCaptureDevice.authorizationStatus(for: .audio)
        return s == .denied || s == .restricted
    }

    deinit { stop() }

    @discardableResult
    func prepare() throws -> AVAudioFormat {
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        Log.info(.mic, "Vorbereiten: Berechtigung \(Self.describe(auth)), Default-Input \(AudioDeviceInfo.short(AudioDeviceInfo.defaultInput))")
        if Self.isPermissionDenied {
            Log.error(.mic, "Mikrofon-Berechtigung verweigert – Aufnahme nur mit Systemaudio")
            throw MicError.permissionDenied
        }
        let format = engineQueue.sync { box.engine.inputNode.outputFormat(forBus: 0) }
        guard format.sampleRate > 0, format.channelCount > 0 else {
            Log.error(.mic, "Kein nutzbares Input-Gerät (Format \(format))")
            throw MicError.noInputDevice
        }
        inputFormat = format
        Log.info(.mic, "Format \(format)")
        return format
    }

    /// `onAudio` läuft auf dem Audio-Callback-Thread (kopierte Buffer) – nicht blockieren.
    func start(onAudio: @escaping (AVAudioPCMBuffer, UInt64?) -> Void) throws {
        guard !running else { return }
        guard inputFormat != nil else { throw MicError.noInputDevice }
        self.onAudio = onAudio
        do { try engineQueue.sync { try Self.startEngine(box.engine, onAudio: onAudio) } } catch {
            Log.error(.mic, "Start fehlgeschlagen", error: error)
            throw error
        }
        running = true
        observeConfigChanges()
        installInputListener()
        Log.info(.mic, "Gestartet an \(AudioDeviceInfo.short(AudioDeviceInfo.defaultInput))")
    }

    func stop() {
        guard running else { return }
        running = false
        Log.info(.mic, "Stopp")
        restartWork?.cancel()
        restartWork = nil
        removeInputListener()
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
        configObserver = nil
        // Nur `box` fangen: stop() läuft auch im deinit.
        engineQueue.async { [box] in Self.stopEngine(box.engine) }
        onAudio = nil
    }

    // MARK: - Engine

    private static func startEngine(_ engine: AVAudioEngine,
                                    onAudio: @escaping (AVAudioPCMBuffer, UInt64?) -> Void) throws {
        let input = engine.inputNode
        // Direkt nach einem Gerätewechsel melden Hardware (inputFormat) und Node
        // (outputFormat) kurz unterschiedliche Formate – installTap würde dann eine
        // NSException werfen. Erst starten, wenn beide übereinstimmen.
        let hw = input.inputFormat(forBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard hw.sampleRate > 0, hw.channelCount > 0 else { throw MicError.noInputDevice }
        guard format.sampleRate == hw.sampleRate, format.channelCount == hw.channelCount else {
            throw MicError.deviceNotReady("Hardware \(hw.sampleRate) Hz/\(hw.channelCount) ch, Node \(format.sampleRate) Hz/\(format.channelCount) ch")
        }
        var objcError: NSError?
        let installed = TiroCatchException({
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, when in
                // Kopie: der Buffer gilt nur während des Callbacks.
                if let copy = buffer.copyFrames(from: 0, count: Int(buffer.frameLength)) {
                    onAudio(copy, when.isHostTimeValid ? when.hostTime : nil)
                }
            }
        }, &objcError)
        guard installed else {
            throw MicError.deviceNotReady(objcError?.localizedDescription ?? "installTap")
        }
        var startError: Error?
        let started = TiroCatchException({
            engine.prepare()
            do { try engine.start() } catch { startError = error }
        }, &objcError)
        if !started || startError != nil {
            _ = TiroCatchException({ input.removeTap(onBus: 0) }, nil)
            throw MicError.startFailed(startError?.localizedDescription
                                       ?? objcError?.localizedDescription ?? "engine.start")
        }
    }

    private static func stopEngine(_ e: AVAudioEngine) {
        _ = TiroCatchException({
            e.inputNode.removeTap(onBus: 0)
            e.stop()
        }, nil)
    }

    // MARK: - Gerätewechsel

    private func observeConfigChanges() {
        // queue: nil – mit `.main` wartet die Engine beim Melden auf den Main-Thread und
        // blockiert sich gegenseitig mit einem laufenden Start/Stopp (App fror ein).
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil
        ) { [weak self, box, engineQueue] note in
            let sender = note.object as AnyObject?
            engineQueue.async {
                guard sender === box.engine else { return }   // alte Engine
                DispatchQueue.main.async {
                    Log.info(.mic, "AVAudioEngineConfigurationChange (Default-Input jetzt \(AudioDeviceInfo.short(AudioDeviceInfo.defaultInput)))")
                    self?.scheduleRestart(reason: "Engine-Konfiguration geändert")
                }
            }
        }
    }

    private func installInputListener() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Log.info(.devices, "Default-Input gewechselt → \(AudioDeviceInfo.short(AudioDeviceInfo.defaultInput))")
            DispatchQueue.main.async { self?.scheduleRestart(reason: "Eingabegerät gewechselt") }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                               listenerQueue, block) == noErr {
            inputListener = block
        }
    }

    private func removeInputListener() {
        guard let block = inputListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                               listenerQueue, block)
        inputListener = nil
    }

    /// Events kommen gebündelt (Default-Input + Engine-Config) – kurz entprellen.
    private func scheduleRestart(reason: String, isRetry: Bool = false) {
        guard running else { return }
        if !isRetry { restartAttempts = 0 }
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restart(reason: reason) }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (isRetry ? Self.restartRetryDelay : 0.4),
                                      execute: work)
    }

    private func restart(reason: String) {
        guard running, let onAudio else { return }
        engineQueue.async { [weak self, box] in
            Self.stopEngine(box.engine)
            box.engine = AVAudioEngine()      // frische Engine → aktueller Default-Input
            let result = Result { try Self.startEngine(box.engine, onAudio: onAudio) }
            let format = "\(box.engine.inputNode.outputFormat(forBus: 0))"
            DispatchQueue.main.async { self?.restarted(reason: reason, result: result, format: format) }
        }
    }

    private func restarted(reason: String, result: Result<Void, Error>, format: String) {
        guard running else { return }
        switch result {
        case .success:
            Log.notice(.mic, "\(reason) – neu gestartet an \(AudioDeviceInfo.short(AudioDeviceInfo.defaultInput)), Format \(format)")
            restartAttempts = 0
        case let .failure(error):
            restartAttempts += 1
            let final = restartAttempts >= Self.maxRestartAttempts
            Log.write(final ? .error : .warning, .mic,
                      "\(reason) – Neustart \(restartAttempts)/\(Self.maxRestartAttempts) fehlgeschlagen: \(Log.describe(error))"
                      + (final ? " – gebe auf, Mic fehlt bis zum nächsten Geräte-Event" : ""))
            // Gerät im Umbau: kurz später erneut (danach erst wieder beim nächsten Geräte-Event).
            if !final { scheduleRestart(reason: reason, isRetry: true) }
        }
    }
}

extension AVAudioPCMBuffer {
    /// Kopiert `count` Frames ab `offset` in einen neuen Buffer desselben Formats.
    /// Arbeitet byteweise pro AudioBuffer → korrekt für interleaved und
    /// non-interleaved, Float32/Int16/Int32.
    func copyFrames(from offset: Int, count frames: Int) -> AVAudioPCMBuffer? {
        guard frames > 0, offset >= 0, offset + frames <= Int(frameLength),
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            return nil
        }
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        let dst = UnsafeMutableAudioBufferListPointer(out.mutableAudioBufferList)
        guard bytesPerFrame > 0, src.count == dst.count else { return nil }
        for i in 0..<src.count {
            guard let s = src[i].mData, let d = dst[i].mData else { return nil }
            memcpy(d, s + offset * bytesPerFrame, frames * bytesPerFrame)
        }
        out.frameLength = AVAudioFrameCount(frames)
        return out
    }
}
