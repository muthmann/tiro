import Foundation
import CoreAudio
import AVFoundation

/// Erfasst das Systemaudio der beobachteten Meeting-Apps über einen Core-Audio-Prozess-Tap.
///
/// Pipeline (s. docs/research.md §1):
/// 1. `CATapDescription` (private, Stereo-Mixdown, nicht exklusiv). Ab macOS 26 über
///    bundleIDs + processRestoreEnabled; davor (Sequoia) über die Prozessobjekt-IDs der Apps.
///    Ändert sich die Prozessliste (Chromium startet seinen Audio-Service neu, Teams/WebRTC
///    starten Helper erst im Call), wird die Beschreibung per `kAudioTapPropertyDescription`
///    nachgeführt – ohne Neustart der Aufnahme: Sequoia-Weg mit den aktuellen Prozessobjekten,
///    macOS-26-Weg (nur bei Browser-Zielen) mit neu aufgetauchten Helper-Bundle-IDs (Präfix
///    einer getappten ID); für Webex/Teams/Zoom bleibt der macOS-26-Tap unverändert statisch.
///    Geteilte Prozesse (WebKit-GPU für Safari) gehen immer über Prozessobjekte, gefiltert auf
///    die vom `MeetingDetector` zugeordneten PIDs – per Bundle-ID käme Ton aus Mail, Podcasts usw. mit.

/// 2. `AudioHardwareCreateProcessTap` → Tap-Objekt-ID
/// 3. Tap-Format via `kAudioTapPropertyFormat` lesen (nicht garantiert 48k/Stereo) – Kanal-Layout
///    daraus, die Sample-Rate aber vom Aggregat (s. `effectiveFormat`)
/// 4. privates Aggregat-Gerät: Tap als Sub-Tap, Default-Output als Main-Sub-Device (Clock);
///    bei Output-Wechsel wird das Aggregat neu aufgebaut
/// 5. `AudioDeviceCreateIOProcIDWithBlock` (eigene Queue) + `AudioDeviceStart`
/// 6. Tap-Buffer werden aus `inInputData` kopiert und an `onAudio` weitergereicht
///
/// Ablauf: `prepare(bundleIDs:)` (liefert das Format für den Mixer) → `start(onAudio:)` → `stop()`.
///
/// TCC: „Bildschirm- & Systemaudioaufnahme → Nur Systemaudio“ (Prompt beim ersten IO-Start,
/// braucht `NSAudioCaptureUsageDescription` in der Info.plist). Ohne Berechtigung liefert
/// der Tap nur Stille.
final class SystemTapCapture {
    enum CaptureError: LocalizedError {
        case alreadyPrepared
        case notPrepared
        case createTapFailed(OSStatus)
        case tapFormatUnavailable
        case noDefaultOutputDevice
        case defaultOutputUIDUnavailable
        case createAggregateFailed(OSStatus)
        case createIOProcFailed(OSStatus)
        case startFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .alreadyPrepared: return String(localized: "Tap is already running.")
            case .notPrepared: return String(localized: "Tap not prepared.")
            case let .createTapFailed(s): return String(localized: "Creating the tap failed (OSStatus \(Log.status(s))) – permission granted?")
            case .tapFormatUnavailable: return String(localized: "Tap format not readable.")
            case .noDefaultOutputDevice: return String(localized: "No default output device found.")
            case .defaultOutputUIDUnavailable: return String(localized: "UID of the default output not readable.")
            case let .createAggregateFailed(s): return String(localized: "Aggregate device failed (OSStatus \(Log.status(s))).")
            case let .createIOProcFailed(s): return String(localized: "IO proc failed (OSStatus \(Log.status(s))).")
            case let .startFailed(s): return String(localized: "Start failed (OSStatus \(Log.status(s))).")
            }
        }
    }

    /// Format, in dem die Tap-Buffer tatsächlich ankommen (z. B. 48 kHz Stereo Float32,
    /// interleaved): Layout aus dem Tap, Sample-Rate vom Aggregat-Gerät.
    private(set) var tapFormat: AVAudioFormat?

    /// Aktuelles Buffer-Format, vom Sample-Rate-Listener aktualisiert, vom IO-Block gelesen.
    private final class FormatBox {
        private let lock = NSLock()
        private var value: AVAudioFormat
        init(_ v: AVAudioFormat) { value = v }
        var format: AVAudioFormat {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }
    private var formatBox: FormatBox?
    private var tapASBD = AudioStreamBasicDescription()

    private var tapID: AudioObjectID = 0
    private var aggregateDeviceID: AudioObjectID = 0
    private var mainDeviceUID: String?
    private var ioProcID: AudioDeviceIOProcID?
    private var onAudio: ((AVAudioPCMBuffer, UInt64?) -> Void)?
    private var running = false
    private let tapUUID = UUID()

    /// Queues: IO-Buffer | Zustand (prepare/start/stop/Rebuild) | HAL-Listener.
    /// Listener laufen auf eigenen Queues, damit ihr Entfernen aus `controlQueue`
    /// nicht auf sich selbst wartet.
    private let ioQueue = DispatchQueue(label: "tiro.tap.io", qos: .userInitiated)
    private let controlQueue = DispatchQueue(label: "tiro.tap.control", qos: .userInitiated)
    private let listenerQueue = DispatchQueue(label: "tiro.tap.listener")
    private var rateListener: AudioObjectPropertyListenerBlock?
    private var rateListenerDevice: AudioObjectID = 0
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var rebuildGeneration = 0

    /// Tap über Prozessobjekt-IDs (< macOS 26 oder geteilte Prozesse), die bei Änderungen
    /// nachgeführt werden; sonst über Bundle-IDs (macOS 26), die um neue Helper ergänzt werden.
    private var usesProcessList = false
    /// macOS 26, Browser im Ziel: neue Helper-Bundle-IDs nachtragen.
    private var followsNewBundleIDs = false
    private var bundleIDs: [String] = []
    private var tapDescription: CATapDescription?
    private var tappedProcesses: [AudioObjectID] = []
    private var processListener: AudioObjectPropertyListenerBlock?
    private var sharedPIDObserver: NSObjectProtocol?
    private var processGeneration = 0

    deinit { stop() }

    // MARK: - Lifecycle

    /// Legt Tap + Aggregat-Gerät an und liefert das Tap-Format (noch kein IO).
    @discardableResult
    func prepare(bundleIDs: [String]) throws -> AVAudioFormat {
        try controlQueue.sync { try prepareLocked(bundleIDs: bundleIDs) }
    }

    /// Startet den IO. `onAudio` läuft auf der Tap-IO-Queue (kopierte Buffer, jeder mit
    /// seinem tatsächlichen Format – nach einem Gerätewechsel ggf. mit anderer Rate).
    ///
    /// Wechselt das Default-Output-Gerät (z. B. AirPods raus/rein), wird das Aggregat
    /// mit dem neuen Gerät als Takt neu aufgebaut; der Tap selbst bleibt bestehen.
    func start(onAudio: @escaping (AVAudioPCMBuffer, UInt64?) -> Void) throws {
        try controlQueue.sync {
            guard formatBox != nil, aggregateDeviceID != 0 else { throw CaptureError.notPrepared }
            guard !running else { throw CaptureError.alreadyPrepared }
            self.onAudio = onAudio
            try startIOLocked()
            running = true
        }
        installOutputListener()
        if usesProcessList || followsNewBundleIDs { installProcessListener() }
    }

    /// Teardown (idempotent): Listener → Stop → IO-Proc → Aggregat → Tap.
    func stop() {
        removeOutputListener()
        removeProcessListener()
        controlQueue.sync {
            running = false
            rebuildGeneration += 1
            processGeneration += 1
            tapDescription = nil
            tappedProcesses = []
            onAudio = nil
            teardownAggregateLocked()
            if tapID != 0 {
                let s = AudioHardwareDestroyProcessTap(tapID)
                Log.info(.tap, "Tap #\(tapID) abgebaut\(s == noErr ? "" : " (\(Log.status(s)))")")
                tapID = 0
            }
            formatBox = nil
            tapFormat = nil
        }
    }

    // MARK: - Aufbau (nur controlQueue)

    private func prepareLocked(bundleIDs: [String]) throws -> AVAudioFormat {
        guard tapID == 0 else { throw CaptureError.alreadyPrepared }

        let desc = CATapDescription()
        desc.name = "tiro-meeting-tap"
        desc.uuid = tapUUID
        desc.isExclusive = false            // nur die genannten Apps, nicht „alles außer“
        desc.isPrivate = true
        desc.isMixdown = true
        desc.isMono = false
        self.bundleIDs = bundleIDs
        Log.info(.tap, "Tap anlegen für \(bundleIDs.count) Bundle-IDs: \(bundleIDs.joined(separator: ", "))")
        // TIRO_FORCE_PROCESS_TAP=1 erzwingt den Sequoia-Weg auch unter macOS 26 (zum Testen).
        let forceProcessTap = ProcessInfo.processInfo.environment["TIRO_FORCE_PROCESS_TAP"] == "1"
        // Geteilte Prozesse (WebKit-GPU) nur per Prozessobjekt – nie per Bundle-ID.
        let sharedTargets = bundleIDs.filter { AppConstants.sharedProcessBundleIDs.contains($0) }
        if !sharedTargets.isEmpty {
            Log.info(.tap, "Geteilte Prozesse im Ziel (\(sharedTargets.joined(separator: ", "))) – Tap über Prozessobjekte, PIDs \(CoreAudioProcesses.sharedPIDs.sorted().map(String.init).joined(separator: ", "))")
        }
        if #available(macOS 26.0, *), !forceProcessTap, sharedTargets.isEmpty {
            desc.bundleIDs = bundleIDs
            desc.isProcessRestoreEnabled = true // Apps, die später (neu) starten, automatisch aufnehmen
            usesProcessList = false
            let browserIDs = Set(AppConstants.browserApps.flatMap(\.mainBundleIDs))
            followsNewBundleIDs = bundleIDs.contains { browserIDs.contains($0) }
        } else {
            // Sequoia: keine bundleIDs – laufende Prozesse der Apps eintragen, später nachführen.
            let procs = CoreAudioProcesses.objectIDs(matchingBundleIDs: bundleIDs)
            desc.processes = procs.map(\.id)
            tappedProcesses = procs.map(\.id)
            usesProcessList = true
            followsNewBundleIDs = false
            if procs.isEmpty {
                Log.warning(.tap, "Noch kein Audio-Prozess der Meeting-Apps – Tap startet leer, Prozessliste wird beobachtet")
            } else {
                Log.info(.tap, "Tap über \(procs.count) Prozessobjekte: "
                         + procs.map { "#\($0.id) \($0.bundleID)" }.joined(separator: ", "))
            }
        }
        tapDescription = desc
        var newTapID: AudioObjectID = 0
        let s1 = AudioHardwareCreateProcessTap(desc, &newTapID)
        guard s1 == noErr else {
            Log.error(.tap, "AudioHardwareCreateProcessTap fehlgeschlagen: \(Log.status(s1)) – Berechtigung „Systemaudioaufnahme“ fehlt?")
            throw CaptureError.createTapFailed(s1)
        }
        tapID = newTapID

        do {
            guard let asd = Self.readTapFormat(tapID), asd.mBytesPerFrame > 0 else {
                Log.error(.tap, "Tap-Format (kAudioTapPropertyFormat) nicht lesbar oder leer")
                throw CaptureError.tapFormatUnavailable
            }
            tapASBD = asd
            Log.info(.tap, "Tap #\(tapID) angelegt, Format \(Self.describe(asd))")
            try buildAggregateLocked(outUID: try Self.defaultOutputUID())
            guard let fmt = effectiveFormat() else {
                Log.error(.tap, "Effektives Tap-Format nicht bildbar (\(Self.describe(tapASBD)))")
                throw CaptureError.tapFormatUnavailable
            }
            tapFormat = fmt
            formatBox = FormatBox(fmt)
            Log.info(.tap, "Bereit: Buffer-Format \(fmt)")
            return fmt
        } catch {
            Log.error(.tap, "Tap-Vorbereitung abgebrochen", error: error)
            teardownAggregateLocked()
            AudioHardwareDestroyProcessTap(tapID)
            tapID = 0
            throw error
        }
    }

    /// Privates Aggregat: Tap als Sub-Tap, `outUID` als Main-Sub-Device (Takt).
    private func buildAggregateLocked(outUID: String) throws {
        let aggregateDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "tiro-tap-aggregate",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]
        var newAggregateID: AudioObjectID = 0
        let s2 = AudioHardwareCreateAggregateDevice(aggregateDict as CFDictionary, &newAggregateID)
        guard s2 == noErr else {
            Log.error(.tap, "AudioHardwareCreateAggregateDevice (Takt \(outUID)) fehlgeschlagen: \(Log.status(s2))")
            throw CaptureError.createAggregateFailed(s2)
        }
        aggregateDeviceID = newAggregateID
        mainDeviceUID = outUID
        let rate = Self.nominalSampleRate(newAggregateID).map { "\(Int($0)) Hz" } ?? "? Hz"
        Log.info(.tap, "Aggregat #\(newAggregateID) angelegt: Takt \(AudioDeviceInfo.short(Self.deviceID(forUID: outUID))) [\(outUID)], Aggregat-Rate \(rate)")
        installRateListenerLocked()
    }

    private func startIOLocked() throws {
        guard let box = formatBox, let onAudio else { throw CaptureError.notPrepared }
        var procID: AudioDeviceIOProcID?
        let s3 = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateDeviceID, ioQueue,
                                                    Self.makeIOBlock(formatBox: box, onAudio: onAudio))
        guard s3 == noErr, let procID else {
            Log.error(.tap, "AudioDeviceCreateIOProcIDWithBlock fehlgeschlagen: \(Log.status(s3))")
            throw CaptureError.createIOProcFailed(s3)
        }
        ioProcID = procID
        let s4 = AudioDeviceStart(aggregateDeviceID, procID)
        guard s4 == noErr else {
            Log.error(.tap, "AudioDeviceStart(Aggregat #\(aggregateDeviceID)) fehlgeschlagen: \(Log.status(s4))")
            AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
            ioProcID = nil
            throw CaptureError.startFailed(s4)
        }
        Log.info(.tap, "IO gestartet (Aggregat #\(aggregateDeviceID))")
    }

    /// IO-Proc + Aggregat abbauen (Tap bleibt).
    private func teardownAggregateLocked() {
        removeRateListenerLocked()
        if let procID = ioProcID {
            let st = AudioDeviceStop(aggregateDeviceID, procID)
            let sd = AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
            if st != noErr || sd != noErr {
                Log.warning(.tap, "IO-Stop/Destroy: \(Log.status(st)) / \(Log.status(sd))")
            }
            ioProcID = nil
        }
        if aggregateDeviceID != 0 {
            let s = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            Log.info(.tap, "Aggregat #\(aggregateDeviceID) abgebaut\(s == noErr ? "" : " (\(Log.status(s)))")")
            aggregateDeviceID = 0
        }
        mainDeviceUID = nil
    }

    /// Format der Tap-Buffer im IO-Proc. Das Aggregat liefert alle Sub-Streams (auch den Tap)
    /// in SEINER Sample-Rate (Takt des Main-Sub-Device), nicht zwingend in der Rate aus
    /// `kAudioTapPropertyFormat`. Läuft z. B. das Headset der Meeting-App mit 16/24 kHz,
    /// der System-Output aber mit 48 kHz, würde das Tap-Format den Mix um Faktor 2–3
    /// beschleunigen („Mickymaus“). Daher: Layout vom Tap, Rate vom Aggregat.
    private func effectiveFormat() -> AVAudioFormat? {
        Self.effectiveFormat(tap: tapASBD, aggregate: aggregateDeviceID)
    }

    private static func effectiveFormat(tap: AudioStreamBasicDescription,
                                        aggregate: AudioObjectID) -> AVAudioFormat? {
        var asd = tap
        guard let rate = nominalSampleRate(aggregate), rate > 0 else {
            Log.warning(.tap, "Aggregat-Rate nicht lesbar – nutze Tap-Rate \(asd.mSampleRate) Hz")
            return AVAudioFormat(streamDescription: &asd)
        }
        if rate != asd.mSampleRate {
            Log.notice(.tap, "Tap-Format meldet \(asd.mSampleRate) Hz, Aggregat läuft mit \(rate) Hz – verwende \(rate) Hz")
        }
        asd.mSampleRate = rate
        return AVAudioFormat(streamDescription: &asd)
    }

    // MARK: - Gerätewechsel

    /// Wechselt das Aggregat die Rate (z. B. AirPods wechseln in den Headset-Modus),
    /// bekommen die folgenden Buffer das neue Format – der Mixer baut dann seinen Converter neu.
    private func installRateListenerLocked() {
        guard aggregateDeviceID != 0 else { return }
        let device = aggregateDeviceID
        let tap = tapASBD
        var address = Self.propertyAddress(kAudioDevicePropertyNominalSampleRate)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, let fmt = Self.effectiveFormat(tap: tap, aggregate: device) else { return }
            self.controlQueue.async {
                guard self.aggregateDeviceID == device, let box = self.formatBox else { return }
                let old = box.format.sampleRate
                if fmt.sampleRate != old {
                    Log.notice(.tap, "Aggregat-Rate geändert \(old) → \(fmt.sampleRate) Hz (Gerät \(AudioDeviceInfo.short(Self.deviceID(forUID: self.mainDeviceUID))))")
                    box.format = fmt
                }
            }
        }
        if AudioObjectAddPropertyListenerBlock(device, &address, listenerQueue, block) == noErr {
            rateListener = block
            rateListenerDevice = device
        }
    }

    private func removeRateListenerLocked() {
        if let block = rateListener, rateListenerDevice != 0 {
            var address = Self.propertyAddress(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(rateListenerDevice, &address, listenerQueue, block)
        }
        rateListener = nil
        rateListenerDevice = 0
    }

    private func installOutputListener() {
        var address = Self.propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Log.info(.devices, "Default-Output gewechselt → \(AudioDeviceInfo.short(AudioDeviceInfo.defaultOutput))")
            self?.scheduleRebuild()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                               listenerQueue, block) == noErr {
            controlQueue.sync { outputListener = block }
        }
    }

    private func removeOutputListener() {
        guard let block = controlQueue.sync(execute: { () -> AudioObjectPropertyListenerBlock? in
            defer { outputListener = nil }
            return outputListener
        }) else { return }
        var address = Self.propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                               listenerQueue, block)
    }

    // MARK: - Prozessliste

    private func installProcessListener() {
        var address = Self.propertyAddress(kAudioHardwarePropertyProcessObjectList)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleProcessUpdate()
        }
        let s = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                                    listenerQueue, block)
        // Neu zugeordnete geteilte Prozesse (Safari-GPU-Prozess öffnet das Mic) ändern die
        // Prozessliste nicht – dafür meldet sich der Detector.
        let observer = usesProcessList
            ? NotificationCenter.default.addObserver(forName: CoreAudioProcesses.sharedPIDsDidChange,
                                                     object: nil, queue: nil) { [weak self] _ in
                self?.scheduleProcessUpdate()
            }
            : nil
        controlQueue.sync {
            if s == noErr { processListener = block }
            sharedPIDObserver = observer
        }
        if s == noErr {
            Log.debug(.tap, "Prozesslisten-Listener aktiv (\(usesProcessList ? "Prozessobjekte" : "Bundle-IDs"))")
        } else {
            Log.error(.tap, "Prozesslisten-Listener nicht installierbar: \(Log.status(s)) – neu startende Helper fehlen im Tap")
        }
        // Prozesse, die zwischen prepare und start erschienen sind, gleich übernehmen.
        scheduleProcessUpdate()
    }

    private func removeProcessListener() {
        let (block, observer) = controlQueue.sync { () -> (AudioObjectPropertyListenerBlock?, NSObjectProtocol?) in
            defer { processListener = nil; sharedPIDObserver = nil }
            return (processListener, sharedPIDObserver)
        }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        guard let block else { return }
        var address = Self.propertyAddress(kAudioHardwarePropertyProcessObjectList)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address,
                                               listenerQueue, block)
    }

    private func scheduleProcessUpdate() {
        controlQueue.async { [weak self] in
            guard let self, self.running else { return }
            self.processGeneration += 1
            let gen = self.processGeneration
            self.controlQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.running, gen == self.processGeneration else { return }
                if self.usesProcessList {
                    self.updateTappedProcessesLocked()
                } else if self.followsNewBundleIDs, #available(macOS 26.0, *) {
                    self.updateTappedBundleIDsLocked()
                }
            }
        }
    }

    /// Gleicht die Prozessobjekte des Taps mit den aktuell laufenden der Meeting-Apps ab.
    private func updateTappedProcessesLocked() {
        guard tapID != 0, let desc = tapDescription else { return }
        let procs = CoreAudioProcesses.objectIDs(matchingBundleIDs: bundleIDs)
        let ids = procs.map(\.id)
        guard Set(ids) != Set(tappedProcesses) else { return }
        let added = procs.filter { !tappedProcesses.contains($0.id) }
        let removed = tappedProcesses.filter { !ids.contains($0) }
        desc.processes = ids
        let s = pushDescriptionLocked(desc)
        if s == noErr {
            tappedProcesses = ids
            Log.info(.tap, "Tap-Prozesse aktualisiert (\(ids.count)): +"
                     + (added.isEmpty ? "–" : added.map { "#\($0.id) \($0.bundleID)" }.joined(separator: ", "))
                     + " / −" + (removed.isEmpty ? "–" : removed.map { "#\($0)" }.joined(separator: ", ")))
        } else {
            Log.error(.tap, "Tap-Prozesse nicht aktualisierbar: \(Log.status(s))")
        }
    }

    /// macOS 26: Bundle-IDs neu aufgetauchter Helper (Präfix einer getappten ID, z. B. ein
    /// Browser-Helper mit eigener ID) in die Tap-Beschreibung aufnehmen. Neustarts derselben
    /// Bundle-ID deckt `processRestoreEnabled` ab; IDs werden nie entfernt.
    @available(macOS 26.0, *)
    private func updateTappedBundleIDsLocked() {
        guard tapID != 0, let desc = tapDescription else { return }
        let current = Set(desc.bundleIDs)
        let found = Set(CoreAudioProcesses.objectIDs(matchingBundleIDs: bundleIDs).map(\.bundleID))
        let new = found.subtracting(current).sorted()
        guard !new.isEmpty else { return }
        let old = desc.bundleIDs
        desc.bundleIDs = old + new
        let s = pushDescriptionLocked(desc)
        if s == noErr {
            Log.info(.tap, "Tap-Bundle-IDs ergänzt: \(new.joined(separator: ", "))")
        } else {
            desc.bundleIDs = old
            Log.error(.tap, "Tap-Bundle-IDs nicht ergänzbar (\(new.joined(separator: ", "))): \(Log.status(s))")
        }
    }

    private func pushDescriptionLocked(_ desc: CATapDescription) -> OSStatus {
        var address = Self.propertyAddress(kAudioTapPropertyDescription)
        var ref = desc
        return withUnsafeMutablePointer(to: &ref) {
            AudioObjectSetPropertyData(tapID, &address, 0, nil,
                                       UInt32(MemoryLayout<CATapDescription>.size), $0)
        }
    }

    /// Geräte-Events kommen gebündelt (Output, Rate, Streams) – kurz entprellen.
    private func scheduleRebuild() {
        controlQueue.async { [weak self] in
            guard let self, self.running else { return }
            self.rebuildGeneration += 1
            let gen = self.rebuildGeneration
            self.controlQueue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, self.running, gen == self.rebuildGeneration else { return }
                self.rebuildLocked()
            }
        }
    }

    private func rebuildLocked() {
        guard let uid = try? Self.defaultOutputUID() else {
            Log.warning(.tap, "Kein Default-Output – warte auf nächstes Gerät (Aggregat bleibt \(mainDeviceUID ?? "–"))")
            return
        }
        guard uid != mainDeviceUID || aggregateDeviceID == 0 else {
            Log.debug(.tap, "Output-Event, Gerät unverändert (\(uid)) – kein Neuaufbau")
            return
        }
        Log.notice(.tap, "Output-Gerät gewechselt (\(mainDeviceUID ?? "–") → \(uid)) – Aggregat wird neu aufgebaut")
        Log.info(.devices, "Geräte jetzt:\n\(AudioDeviceInfo.summary())")
        teardownAggregateLocked()
        do {
            try buildAggregateLocked(outUID: uid)
            if let fmt = effectiveFormat() {
                formatBox?.format = fmt
                tapFormat = fmt
            }
            try startIOLocked()
        } catch {
            Log.error(.tap, "Neuaufbau fehlgeschlagen – Systemaudio fehlt bis zum nächsten Gerätewechsel", error: error)
            teardownAggregateLocked()
        }
    }

    // MARK: - IO-Block

    /// Kopiert die Tap-Buffer aus `inInputData` in einen eigenen `AVAudioPCMBuffer`.
    ///
    /// Hat das Main-Sub-Device selbst Input-Streams (z. B. USB-Headset mit Mic), enthält
    /// `inInputData` zusätzlich dessen Buffer. Die Tap-Buffer werden dann anhand des
    /// Kanal-Layouts gewählt (Sub-Taps folgen den Sub-Device-Streams; bei Mehrdeutigkeit
    /// die letzten Buffer).
    private static func makeIOBlock(formatBox: FormatBox,
                                    onAudio: @escaping (AVAudioPCMBuffer, UInt64?) -> Void) -> AudioDeviceIOBlock {
        // Layout (Kanäle/Bytes pro Frame) ändert sich nicht, nur ggf. die Sample-Rate.
        let initial = formatBox.format
        let bytesPerFrame = Int(initial.streamDescription.pointee.mBytesPerFrame)
        let tapBufferCount = initial.isInterleaved ? 1 : Int(initial.channelCount)
        let channelsPerBuffer = initial.isInterleaved ? Int(initial.channelCount) : 1
        var loggedLayout = false
        var badCycles = 0

        return { _, inInputData, inInputTime, _, _ in
            let format = formatBox.format
            let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let n = input.count
            guard n >= tapBufferCount, bytesPerFrame > 0 else {
                badCycles += 1
                if badCycles == 1 || badCycles % 1000 == 0 {
                    Log.warning(.tap, "IO-Zyklus ohne Tap-Buffer (\(n) Buffer, erwartet ≥ \(tapBufferCount)) – bisher \(badCycles)×")
                }
                return
            }

            var first = 0
            if n > tapBufferCount {
                let fits: (Int) -> Bool = { start in
                    (start..<start + tapBufferCount).allSatisfy {
                        Int(input[$0].mNumberChannels) == channelsPerBuffer
                    }
                }
                let suffix = n - tapBufferCount
                first = (fits(0) && !fits(suffix)) ? 0 : suffix
                if !loggedLayout {
                    loggedLayout = true
                    let layout = (0..<n).map { "\(input[$0].mNumberChannels)ch" }.joined(separator: ",")
                    Log.info(.tap, "\(n) Input-Buffer [\(layout)] – verwende ab Index \(first)")
                }
            }

            let frames = Int(input[first].mDataByteSize) / bytesPerFrame
            guard frames > 0,
                  let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
                badCycles += 1
                if badCycles == 1 || badCycles % 1000 == 0 {
                    Log.warning(.tap, "IO-Zyklus ohne Frames/Buffer (\(frames) Frames, \(input[first].mDataByteSize) B) – bisher \(badCycles)×")
                }
                return
            }
            let dst = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
            guard dst.count == tapBufferCount else {
                badCycles += 1
                if badCycles == 1 || badCycles % 1000 == 0 {
                    Log.warning(.tap, "Buffer-Layout passt nicht (\(dst.count) ≠ \(tapBufferCount)) – bisher \(badCycles)×")
                }
                return
            }
            for i in 0..<tapBufferCount {
                let src = input[first + i]
                let bytes = min(Int(src.mDataByteSize), frames * bytesPerFrame)
                if let s = src.mData, let d = dst[i].mData, bytes > 0 {
                    memcpy(d, s, bytes)
                }
            }
            pcm.frameLength = AVAudioFrameCount(frames)
            let time = inInputTime.pointee
            onAudio(pcm, time.mFlags.contains(.hostTimeValid) ? time.mHostTime : nil)
        }
    }

    // MARK: - Property-Reader

    private static func propertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func readTapFormat(_ tapID: AudioObjectID) -> AudioStreamBasicDescription? {
        var asd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = propertyAddress(kAudioTapPropertyFormat)
        let s = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asd)
        return s == noErr ? asd : nil
    }

    private static func deviceID(forUID uid: String?) -> AudioDeviceID? {
        guard let uid else { return nil }
        return AudioDeviceInfo.allDevices().first { AudioDeviceInfo.uid($0) == uid }
    }

    static func describe(_ a: AudioStreamBasicDescription) -> String {
        let interleaved = a.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        return "\(a.mSampleRate) Hz, \(a.mChannelsPerFrame) ch, \(a.mBitsPerChannel) bit, \(a.mBytesPerFrame) B/Frame, flags 0x\(String(a.mFormatFlags, radix: 16))\(interleaved ? " interleaved" : " non-interleaved")"
    }

    private static func nominalSampleRate(_ deviceID: AudioObjectID) -> Float64? {
        guard deviceID != 0 else { return nil }
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = propertyAddress(kAudioDevicePropertyNominalSampleRate)
        let s = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
        return s == noErr ? rate : nil
    }

    private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        let s = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return (s == noErr && id != 0) ? id : nil
    }

    private static func deviceUID(_ deviceID: AudioDeviceID) -> String? {
        var address = propertyAddress(kAudioDevicePropertyDeviceUID)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var cfUID: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfUID) == noErr else {
            return nil
        }
        return cfUID?.takeRetainedValue() as String?
    }

    /// Default-Output → Device-UID (Takt fürs Aggregat; folgt dem Gerät, auf dem auch das Meeting läuft).
    private static func defaultOutputUID() throws -> String {
        guard let deviceID = defaultOutputDeviceID() else { throw CaptureError.noDefaultOutputDevice }
        guard let uid = deviceUID(deviceID) else { throw CaptureError.defaultOutputUIDUnavailable }
        return uid
    }
}
