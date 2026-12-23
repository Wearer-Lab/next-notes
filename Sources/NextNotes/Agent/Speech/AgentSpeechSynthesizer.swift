import AVFoundation
import Foundation
import NextNotesCore
import Synchronization

/// Diagnostic-only actual Apple player observations; never playback/UI authority.
struct ApplePlaybackBufferObservation: Sendable, Equatable {
    let token: UInt64
    let ordinal: Int
    let lowerFrame: Int64
    let upperFrame: Int64
    let sampleRate: Double
}
struct ApplePlaybackNativeObservation: Sendable, Equatable {
    let buffer: ApplePlaybackBufferObservation
    let originPhase: UInt64
    let callbackKind: Int
    let originHostTime: UInt64
    let originWasMainThread: Bool
}
struct ApplePlaybackCursorObservation: Sendable, Equatable {
    let frame: Int64
    let sampleRate: Double
    let nodeHostTime: UInt64
    let observedHostTime: UInt64
}
enum ApplePlaybackTimelineObservation: Sendable, Equatable {
    case scheduled(ApplePlaybackBufferObservation)
    case paused(token: UInt64, phase: UInt64)
    case resumed(token: UInt64, phase: UInt64, requestedHostTime: UInt64,
                 cursor: ApplePlaybackCursorObservation?, checkpoint: Int64?)
    case handled(ApplePlaybackNativeObservation, currentPhase: UInt64,
                 cursor: ApplePlaybackCursorObservation?, checkpointBefore: Int64?,
                 checkpointAfter: Int64?, currentOwner: Bool, candidate: Bool)
    case stopped(token: UInt64?, phaseBefore: UInt64)
}

struct AppleResumePlaybackReceipt: Sendable, Equatable {
    let packet: ApplePlaybackNativeObservation
    let earlier: ApplePlaybackCursorObservation
    let later: ApplePlaybackCursorObservation
    let checkpoint: Int64
    let checkpointBuffer: ApplePlaybackBufferObservation
}

struct RawApplePlayedNotice: Sendable, Equatable {
    let buffer: ApplePlaybackBufferObservation
    let callbackKind: Int
    let nativeEntryHostTime: UInt64
}

/// Playback backend. Production talks to `AVSpeechSynthesizer`; the self-test
/// swaps in a recorder so interrupt can be asserted without a speaker.
@MainActor
protocol AgentSpeechBacking: AnyObject {
    var isSpeaking: Bool { get }
    func speak(_ text: String, volume: Float, token: UInt64)
    func pauseForListening()
    func resumeAfterListening()
    func stop()
    var outputGain: Float { get }
    func setOutputGain(_ gain: Float)
}

extension AgentSpeechBacking {
    var outputGain: Float { 1 }
    func setOutputGain(_ gain: Float) { }
}

/// Reply-scoped native synthesis: clauses may be prepared before earlier playback ends.
/// The existing synthesizer still owns tokens, order and delivery acknowledgements.
@MainActor
protocol AgentReplySpeechBacking: AgentSpeechBacking {
    var onUtteranceStarted: ((UInt64) -> Void)? { get set }
    var onUtteranceFinished: ((UInt64) -> Void)? { get set }
    var onFailure: ((String, Float, UInt64) -> Void)? { get set }
    func beginReply(volume: Float)
    func enqueue(_ text: String, token: UInt64)
    func finishReply()
}
