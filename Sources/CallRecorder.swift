import AVFoundation
import CoreAudio
import Foundation

/// Capture tout le son sortant du Mac (la voix du correspondant) grâce à un « process tap » Core Audio.
final class SystemAudioTap {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var file: AVAudioFile?
    private let queue = DispatchQueue(label: "enregistreur.tap", qos: .userInitiated)
    /// Pour le diagnostic : quantité et niveau max du son reçu.
    private(set) var framesCaptured = 0
    private(set) var peak: Float = 0
    /// La sortie audio sur laquelle le tap est branché (pour voir si elle change en plein appel).
    private(set) var outputDevice = AudioObjectID(kAudioObjectUnknown)
    var isRunning: Bool { aggregateID != kAudioObjectUnknown }

    func start(writingTo url: URL) throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        try check(AudioHardwareCreateProcessTap(description, &tapID), L("Création du tap audio système", "Creating the system audio tap"))

        var streamDescription = try readValue(tapID, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
        guard let format = AVAudioFormat(streamDescription: &streamDescription) else {
            throw CoreAudioError(status: -1, what: L("Format du tap audio illisible", "Unreadable system audio format"))
        }

        let outputDevice = try readValue(AudioObjectID(kAudioObjectSystemObject),
                                         kAudioHardwarePropertyDefaultSystemOutputDevice,
                                         initial: AudioObjectID(kAudioObjectUnknown))
        guard let outputUID = readString(outputDevice, kAudioDevicePropertyDeviceUID) else {
            throw CoreAudioError(status: -1, what: L("Sortie audio introuvable", "No audio output found"))
        }
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Enregistreur d'appels",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), L("Création du périphérique agrégé", "Creating the aggregate device"))

        // PCM 16 bits dans un .caf : écrit au fil de l'eau et récupérable même si l'app ou le Mac plante
        // (un .m4a n'est lisible qu'une fois refermé proprement).
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: format.isInterleaved)
        self.outputDevice = outputDevice
        self.file = file

        framesCaptured = 0
        peak = 0
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, _, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) else { return }
            self?.framesCaptured += Int(buffer.frameLength)
            if let data = buffer.floatChannelData, buffer.frameLength > 0 {
                for c in 0..<Int(buffer.format.channelCount) {
                    for i in 0..<Int(buffer.frameLength) { self?.peak = max(self?.peak ?? 0, abs(data[c][i])) }
                }
            }
            try? file.write(from: buffer)
        }, L("Branchement sur le tap", "Connecting to the tap"))
        try check(AudioDeviceStart(aggregateID, procID), L("Démarrage de la capture système", "Starting system audio capture"))
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            if let procID { AudioDeviceDestroyIOProcID(aggregateID, procID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        queue.sync {} // laisse finir la dernière écriture avant de fermer le fichier
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        outputDevice = AudioObjectID(kAudioObjectUnknown)
        file = nil
    }
}

/// La sortie (ou l'entrée) audio par défaut du Mac en ce moment.
func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioObjectID {
    (try? readValue(AudioObjectID(kAudioObjectSystemObject), selector, initial: AudioObjectID(kAudioObjectUnknown)))
        ?? AudioObjectID(kAudioObjectUnknown)
}

struct Recording {
    let audio: URL
    let date: Date
    let workDir: URL
    /// Chaque voix, remise d'un seul tenant en .m4a pour la transcription.
    var myVoice: URL { workDir.appendingPathComponent("micro.m4a") }
    var theirVoice: URL { workDir.appendingPathComponent("systeme.m4a") }

    func discardTracks() { try? FileManager.default.removeItem(at: workDir) }
}

/// Enregistre le micro (ta voix) et le son système (ton correspondant), puis mixe les deux dans un .m4a.
///
/// Pour ne jamais perdre un appel :
/// - pendant l'appel, les deux voix s'écrivent directement dans le dossier des appels (sous-dossier caché
///   `.en-cours`), en .caf lisibles même si l'app plante, si le Mac s'éteint ou si le mixage échoue ;
/// - si le micro ou le son du Mac décroche (AirPods branchés, changement de sortie…), un nouveau morceau
///   repart tout seul, sans couper l'enregistrement ;
/// - si une seule des deux voix démarre, on enregistre quand même celle-là ;
/// - au lancement suivant, un enregistrement resté en plan est récupéré (voir `recoverUnfinished`).
final class CallRecorder {
    private static let folderNames = ["Appels enregistrés", "Call Recordings"]

    /// ~/Appels enregistrés (ou Call Recordings), directement dans le dossier perso : on garde le dossier existant
    /// si la langue change. Pas dans Documents : c'est un dossier protégé par macOS, et quand son service
    /// d'autorisations se fige, tout ce qui y touche (l'app, le Terminal, Claude) reste bloqué.
    static var folder: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let existing = folderNames.first { FileManager.default.fileExists(atPath: home.appendingPathComponent($0).path) }
        return home.appendingPathComponent(existing ?? L(folderNames[0], folderNames[1]), isDirectory: true)
    }

    /// Les enregistrements en cours (ou interrompus) : un sous-dossier par appel.
    static var inProgressFolder: URL { folder.appendingPathComponent(".en-cours", isDirectory: true) }

    /// Une seule fois : déménage l'ancien dossier ~/Documents/Appels enregistrés vers le dossier perso
    /// (appels, transcriptions, CLAUDE.md et réglages de Claude compris).
    static func moveOldFolderIfNeeded() {
        let doneKey = "dossierSortiDeDocuments"
        guard !UserDefaults.standard.bool(forKey: doneKey) else { return }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        for name in folderNames {
            let old = documents.appendingPathComponent(name, isDirectory: true)
            let new = home.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) else { continue }
            do { try fm.moveItem(at: old, to: new) } catch { return } // on réessaiera au prochain lancement
        }
        UserDefaults.standard.set(true, forKey: doneKey)
    }

    /// Le dernier appel transcrit trouvé dans le dossier (marche aussi après avoir quitté l'app).
    static func latestTranscribedCall() -> (transcript: URL, audio: URL)? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let date = { (url: URL) in
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        let transcripts = files.filter { $0.pathExtension == "txt" }.sorted { date($0) > date($1) }
        for transcript in transcripts {
            let audio = transcript.deletingPathExtension().appendingPathExtension("m4a")
            if FileManager.default.fileExists(atPath: audio.path) { return (transcript, audio) }
        }
        return nil
    }

    /// Nom du sous-dossier d'un appel = sa date de début (sert à le dater s'il faut le récupérer).
    private static let dirFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private let tap = SystemAudioTap()
    private var mic: AVAudioRecorder?
    private var micDevice = AudioObjectID(kAudioObjectUnknown)
    private var lastMicTime: TimeInterval = -1
    private var lastTapFrames = -1
    private var micStalls = 0
    private var tapStalls = 0
    private(set) var workDir: URL?
    private(set) var startDate = Date()

    /// Démarre l'enregistrement. Ne lève une erreur que si AUCUNE des deux voix n'a pu démarrer.
    func start() throws {
        startDate = Date()
        let dir = Self.inProgressFolder.appendingPathComponent(Self.dirFormatter.string(from: startDate), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        workDir = dir
        let micError = startMicSegment()
        let tapError = startTapSegment()
        if let micError, let tapError {
            try? FileManager.default.removeItem(at: dir)
            workDir = nil
            throw CoreAudioError(status: -1, what: micError + " / " + tapError)
        }
    }

    /// Position (en ms depuis le début de l'appel) : sert à recaler chaque morceau au mixage.
    private var offset: Int { Int(Date().timeIntervalSince(startDate) * 1000) }

    /// Ouvre un nouveau morceau pour ta voix. Renvoie un message d'erreur, ou nil si tout va bien.
    private func startMicSegment() -> String? {
        guard let dir = workDir else { return "?" }
        mic?.stop()
        mic = nil
        do {
            let recorder = try AVAudioRecorder(url: dir.appendingPathComponent("micro-\(offset).caf"), settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ])
            guard recorder.record() else { return L("Le micro n'a pas pu démarrer", "The microphone couldn't start") }
            mic = recorder
            micDevice = defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
            lastMicTime = -1
            micStalls = 0
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Ouvre un nouveau morceau pour la voix du correspondant. Renvoie un message d'erreur, ou nil.
    private func startTapSegment() -> String? {
        guard let dir = workDir else { return "?" }
        tap.stop()
        do {
            try tap.start(writingTo: dir.appendingPathComponent("systeme-\(offset).caf"))
            lastTapFrames = -1
            tapStalls = 0
            return nil
        } catch {
            tap.stop()
            return error.localizedDescription
        }
    }

    /// Appelé chaque seconde pendant l'enregistrement : relance la voix qui a décroché
    /// (périphérique changé ou débranché, capture bloquée). Ne coupe jamais l'autre voix.
    func keepAlive() {
        guard workDir != nil else { return }
        // Ta voix : le micro doit tourner, sur l'entrée par défaut, et son compteur doit avancer.
        if let mic, mic.isRecording, micDevice == defaultDevice(kAudioHardwarePropertyDefaultInputDevice) {
            micStalls = mic.currentTime > lastMicTime ? 0 : micStalls + 1
            lastMicTime = mic.currentTime
            if micStalls >= 3 { _ = startMicSegment() }
        } else {
            _ = startMicSegment()
        }
        // La voix du correspondant : le tap doit être branché sur la sortie actuelle et recevoir du son
        // (même un silence arrive sous forme d'échantillons, donc un compteur figé = capture cassée).
        if tap.isRunning, tap.outputDevice == defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice) {
            // Seulement si du son arrivait déjà : un tap qui n'a jamais rien reçu ne se répare pas en le relançant
            // (sinon on créerait un morceau vide toutes les 3 s).
            tapStalls = tap.framesCaptured > lastTapFrames || lastTapFrames <= 0 ? 0 : tapStalls + 1
            lastTapFrames = tap.framesCaptured
            if tapStalls >= 3 { _ = startTapSegment() }
        } else {
            _ = startTapSegment()
        }
    }

    var diagnostic: String {
        "système : \(tap.framesCaptured) échantillons, pic \(String(format: "%.3f", tap.peak))"
    }

    /// Arrête l'enregistrement et renvoie le fichier mixé, avec les deux voix encore séparées pour la transcription.
    func stop() async throws -> Recording {
        mic?.stop()
        mic = nil
        tap.stop()
        guard let dir = workDir else { throw CoreAudioError(status: -1, what: L("Aucun enregistrement en cours", "No recording in progress")) }
        workDir = nil
        return try await Self.finish(dir, date: startDate, recovered: false)
    }

    /// Met un appel au propre : chaque voix d'un seul tenant, puis le mixage dans le dossier des appels.
    /// Si quoi que ce soit échoue, les morceaux bruts (.caf, lisibles avec QuickTime) sont rangés
    /// dans un dossier « … .pistes » à côté : on ne perd rien.
    static func finish(_ dir: URL, date: Date, recovered: Bool) async throws -> Recording {
        let formatter = DateFormatter()
        formatter.dateFormat = L("'Appel' yyyy-MM-dd 'à' HH'h'mm", "'Call' yyyy-MM-dd 'at' HH.mm")
        let suffix = recovered ? L(" (récupéré)", " (recovered)") : ""
        let output = uniqueURL(folder.appendingPathComponent(formatter.string(from: date) + suffix))
        // Les voix au propre vont dans un dossier temporaire : le dossier `.en-cours` ne garde que ce qui reste à sauver.
        let clean = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let recording = Recording(audio: output, date: date, workDir: clean)
        do {
            try FileManager.default.createDirectory(at: clean, withIntermediateDirectories: true)
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            let expected = segments(files, prefix: "micro") + segments(files, prefix: "systeme")
            let longest = try await joinSegments(segments(files, prefix: "systeme"), into: recording.theirVoice)
            let longestMine = try await joinSegments(segments(files, prefix: "micro"), into: recording.myVoice)
            guard !expected.isEmpty else { throw CoreAudioError(status: -1, what: L("Aucun son n'a été capté", "No sound was captured")) }
            try await mix([recording.theirVoice, recording.myVoice], into: output)
            // Vérification : le fichier final doit être lisible et aussi long que l'appel.
            let duration = try await AVURLAsset(url: output).load(.duration).seconds
            guard duration >= max(longest, longestMine) * 0.95 - 1 else {
                throw CoreAudioError(status: -1, what: L("Fichier final incomplet", "Final file incomplete"))
            }
        } catch {
            // On ne perd rien : les pistes brutes sont rangées à côté.
            try? FileManager.default.removeItem(at: output)
            try? FileManager.default.removeItem(at: clean)
            let rescue = output.deletingPathExtension().appendingPathExtension("pistes")
            try? FileManager.default.moveItem(at: dir, to: rescue)
            throw error
        }
        // Le .m4a final est vérifié : les morceaux bruts ne servent plus.
        try? FileManager.default.removeItem(at: dir)
        return recording
    }

    /// Les morceaux d'une voix, dans l'ordre, avec leur position en secondes.
    private static func segments(_ files: [URL], prefix: String) -> [(url: URL, at: Double)] {
        files.compactMap { url -> (URL, Double)? in
            let name = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "caf", name.hasPrefix(prefix + "-"),
                  let ms = Double(name.dropFirst(prefix.count + 1)) else { return nil }
            return (url, ms / 1000)
        }.sorted { $0.1 < $1.1 }
    }

    /// Recolle les morceaux d'une voix à leur place dans un seul .m4a. Renvoie la durée totale (0 si rien).
    private static func joinSegments(_ segments: [(url: URL, at: Double)], into output: URL) async throws -> Double {
        let composition = AVMutableComposition()
        let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var end = 0.0
        for segment in segments {
            repairCAF(segment.url)
            let asset = AVURLAsset(url: segment.url)
            guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
                  let duration = try? await asset.load(.duration), duration > .zero else { continue }
            var at = CMTime(seconds: segment.at, preferredTimescale: 48_000)
            // Un morceau ne doit pas chevaucher le précédent.
            let previousEnd = CMTime(seconds: end, preferredTimescale: 48_000)
            if at < previousEnd { at = previousEnd }
            try target?.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: track, at: at)
            end = (at + duration).seconds
        }
        guard end > 0, let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            return 0
        }
        try? FileManager.default.removeItem(at: output)
        try await export.export(to: output, as: .m4a)
        return end
    }

    /// Un .caf interrompu en pleine écriture (plantage) peut annoncer une taille de son fausse :
    /// on la remplace par « jusqu'à la fin du fichier » (-1), ce que le format autorise pour le dernier bloc.
    static func repairCAF(_ url: URL) {
        guard let handle = try? FileHandle(forUpdating: url) else { return }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 8), header.prefix(4) == Data("caff".utf8) else { return }
        var position: UInt64 = 8
        let fileSize = (try? handle.seekToEnd()) ?? 0
        while position + 12 <= fileSize {
            try? handle.seek(toOffset: position)
            guard let chunk = try? handle.read(upToCount: 12), chunk.count == 12 else { return }
            let type = String(decoding: chunk.prefix(4), as: UTF8.self)
            let size = chunk.suffix(8).reduce(Int64(0)) { $0 << 8 | Int64($1) }
            if type == "data" {
                let realSize = Int64(fileSize - position - 12)
                if size != realSize && size != -1 {
                    try? handle.seek(toOffset: position + 4)
                    try? handle.write(contentsOf: Data(repeating: 0xFF, count: 8))
                }
                return
            }
            guard size >= 0 else { return }
            position += 12 + UInt64(size)
        }
    }

    /// Les enregistrements restés en plan (app quittée ou plantée, Mac éteint en plein appel),
    /// sauf celui en cours.
    static func unfinished(except current: URL?) -> [(dir: URL, date: Date)] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: inProgressFolder, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { dir in
            guard dir.standardizedFileURL != current?.standardizedFileURL,
                  let date = dirFormatter.date(from: dir.lastPathComponent) else { return nil }
            return (dir, date)
        }.sorted { $0.date < $1.date }
    }

    private static func mix(_ sources: [URL], into output: URL) async throws {
        let composition = AVMutableComposition()
        for url in sources where FileManager.default.fileExists(atPath: url.path) {
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
                  let duration = try? await asset.load(.duration), duration > .zero else { continue }
            let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            try target?.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)
        }
        guard !composition.tracks.isEmpty,
              let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw CoreAudioError(status: -1, what: L("Aucun son n'a été capté", "No sound was captured"))
        }
        try await export.export(to: output, as: .m4a)
    }

    private static func uniqueURL(_ base: URL) -> URL {
        var url = base.appendingPathExtension("m4a")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = URL(fileURLWithPath: base.path + " (\(n)).m4a")
            n += 1
        }
        return url
    }
}
