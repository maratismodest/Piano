import Foundation
import AVFoundation
import os

/// Polyphonic voice state shared between the UI and the real-time audio thread.
/// Uses fixed-size arrays (one slot per MIDI note) so the render callback never allocates.
nonisolated final class VoiceBank: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var phase = [Double](repeating: 0, count: 128)
    private var level = [Double](repeating: 0, count: 128)
    private var gate = [Bool](repeating: false, count: 128)
    private var active = [Bool](repeating: false, count: 128)

    /// `velocity` is 1...127, as in MIDI; it sets the note's starting loudness.
    func noteOn(_ note: Int, velocity: Int) {
        guard (0..<128).contains(note) else { return }
        os_unfair_lock_lock(&lock)
        phase[note] = 0
        level[note] = Double(velocity) / 127
        gate[note] = true
        active[note] = true
        os_unfair_lock_unlock(&lock)
    }

    func noteOff(_ note: Int) {
        guard (0..<128).contains(note) else { return }
        os_unfair_lock_lock(&lock)
        gate[note] = false
        os_unfair_lock_unlock(&lock)
    }

    /// Creates the source node. Built in a nonisolated context so the render
    /// block does not inherit main-actor isolation.
    func makeSourceNode(sampleRate: Double) -> AVAudioSourceNode {
        let twoPi = 2 * Double.pi
        // Per-sample multipliers: slow decay while held (like a struck string), faster on release.
        let sustainDecay = pow(0.001, 1 / (sampleRate * 3.0))
        let releaseDecay = pow(0.001, 1 / (sampleRate * 0.25))
        // Phase advance per sample for every MIDI note, computed once so the render loop
        // doesn't call `pow` for each note on each sample.
        let phaseSteps = (0..<128).map { note in
            twoPi * 440.0 * pow(2.0, Double(note - 69) / 12.0) / sampleRate
        }

        return AVAudioSourceNode { [self] _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            os_unfair_lock_lock(&lock)
            for frame in 0..<Int(frameCount) {
                var sample = 0.0
                for note in 0..<128 where active[note] {
                    let p = phase[note]
                    // Fundamental plus a few harmonics for a warmer, piano-like timbre.
                    let tone = sin(p) + 0.5 * sin(2 * p) + 0.25 * sin(3 * p) + 0.1 * sin(4 * p)
                    sample += tone * level[note]

                    phase[note] = (p + phaseSteps[note]).truncatingRemainder(dividingBy: twoPi)
                    level[note] *= gate[note] ? sustainDecay : releaseDecay
                    if level[note] < 0.0001 { active[note] = false }
                }
                let value = Float(tanh(sample * 0.15))
                for buffer in buffers {
                    buffer.mData?.assumingMemoryBound(to: Float.self)[frame] = value
                }
            }
            os_unfair_lock_unlock(&lock)
            return noErr
        }
    }
}

/// A sampled instrument, each backed by its own bundled SoundFont.
enum Instrument: String, CaseIterable, Identifiable {
    case piano
    case electricPiano
    case organ

    var id: Self { self }

    var name: String {
        switch self {
        case .piano: "Piano"
        case .electricPiano: "Electric Piano"
        case .organ: "Organ"
        }
    }

    /// Name of the bundled `.sf2` file. All samples are from FreePats (CC0).
    fileprivate var soundFontName: String {
        switch self {
        case .piano: "UprightPianoKW"
        case .electricPiano: "FMPiano2"
        case .organ: "DrawbarOrgan"
        }
    }
}

/// Owns the audio engine and exposes simple note on/off controls.
/// Plays real instrument samples from the bundled SoundFonts, falling back to the built-in
/// synthesizer if the samples are disabled or fail to load.
final class PianoSynth {
    private let engine = AVAudioEngine()
    private let sampler = AVAudioUnitSampler()
    private let voices = VoiceBank()
    private var usesSampler = false
    /// The instrument the sampler currently has loaded.
    private(set) var instrument: Instrument
    /// Shares the piano's engine so clicks and notes stay in sync.
    let metronome = Metronome()

    init(instrument: Instrument = .piano) {
        self.instrument = instrument
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif

        engine.mainMixerNode.outputVolume = 0.8
        attachMetronome()

        do {
            if FeatureFlags.useSampledPiano {
                engine.attach(sampler)
                try connect(sampler, format: nil)
                try engine.start()
                try loadSoundFont(for: instrument)
                usesSampler = true
            } else {
                try startSynth()
            }
        } catch {
            print("Piano samples unavailable, using synthesizer: \(error)")
            engine.stop()
            try? startSynth()
        }
    }

    /// Starts `note` with a MIDI `velocity` (1...127); higher is louder.
    func noteOn(_ note: Int, velocity: Int = 100) {
        guard (0..<128).contains(note) else { return }
        let velocity = min(max(velocity, 1), 127)
        if usesSampler {
            sampler.startNote(UInt8(note), withVelocity: UInt8(velocity), onChannel: 0)
        } else {
            voices.noteOn(note, velocity: velocity)
        }
    }

    func noteOff(_ note: Int) {
        guard (0..<128).contains(note) else { return }
        if usesSampler {
            sampler.stopNote(UInt8(note), onChannel: 0)
        } else {
            voices.noteOff(note)
        }
    }

    /// Switches the sampler to `instrument`. Notes still sounding are cut off.
    /// Does nothing when the built-in synthesizer is playing instead of samples.
    func setInstrument(_ instrument: Instrument) {
        guard usesSampler, instrument != self.instrument else { return }
        do {
            try loadSoundFont(for: instrument)
            self.instrument = instrument
        } catch {
            print("Could not load \(instrument.name), keeping \(self.instrument.name): \(error)")
        }
    }

    private func loadSoundFont(for instrument: Instrument) throws {
        guard let url = Bundle.main.url(forResource: instrument.soundFontName, withExtension: "sf2") else {
            throw CocoaError(.fileNoSuchFile)
        }
        // Each bundled SoundFont holds a single preset at program 0.
        try sampler.loadSoundBankInstrument(
            at: url,
            program: 0,
            bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB),
            bankLSB: UInt8(kAUSampler_DefaultBankLSB)
        )
    }

    /// Sets up and starts the built-in synthesizer.
    private func startSynth() throws {
        guard let format = monoOutputFormat() else { return }
        let source = voices.makeSourceNode(sampleRate: format.sampleRate)
        engine.attach(source)
        try connect(source, format: format)
        try engine.start()
    }

    /// Adds the metronome before the engine starts; it stays silent until started.
    private func attachMetronome() {
        guard let format = monoOutputFormat() else { return }
        let source = metronome.makeSourceNode(sampleRate: format.sampleRate)
        engine.attach(source)
        try? connect(source, format: format)
    }

    /// Mono format at the hardware sample rate, for nodes that generate their own audio.
    private func monoOutputFormat() -> AVAudioFormat? {
        let hwFormat = engine.outputNode.inputFormat(forBus: 0)
        let sampleRate = hwFormat.sampleRate > 0 ? hwFormat.sampleRate : 44_100
        return AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)
    }

    private func connect(_ node: AVAudioNode, format: AVAudioFormat?) throws {
        // `connectNode` replaces the deprecated `connect`, but needs macOS 27.
        if #available(macOS 27.0, *) {
            try engine.connectNode(node, to: engine.mainMixerNode, format: format)
        } else {
            engine.connect(node, to: engine.mainMixerNode, format: format)
        }
    }
}
