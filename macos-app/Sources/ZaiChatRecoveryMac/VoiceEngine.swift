// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors
//
// Native macOS Voice Conversation engine (AVAudioEngine + on-device Speech +
// AVSpeechSynthesizer with automatic barge-in) and QR-paired Phone Companion /
// Paid PSTN Phone Call pairing helpers.

import AppKit
import AVFoundation
import CoreImage
import CryptoKit
import Foundation
import Observation
import Speech

@MainActor
@Observable
final class MacVoiceSessionController: NSObject, AVSpeechSynthesizerDelegate {
    enum State: Equatable {
        case idle
        case listening
        case thinking
        case speaking
        case error(String)
    }

    var state: State = .idle
    var liveTranscript: String = ""
    var lastAssistantSpoken: String = ""
    var isMuted: Bool = false
    var inputLevel: Float = 0.0

    private let audioEngine = AVAudioEngine()
    private let synthesizer = AVSpeechSynthesizer()
    private var speechRecognizer: SFSpeechRecognizer? = SFSpeechRecognizer(locale: .current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var activeChatId: String?
    private var onTurnCompleted: ((String) async -> String?)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isActive: Bool {
        switch state {
        case .idle: return false
        default: return true
        }
    }

    func startVoiceConversation(
        chatId: String,
        onSpokenQuestion: @escaping (String) async -> String?
    ) async {
        stopVoiceConversation()
        self.activeChatId = chatId
        self.onTurnCompleted = onSpokenQuestion

        let micAllowed = await AVCaptureDevice.requestAccess(for: .audio)
        guard micAllowed else {
            state = .error("Microphone access was declined. Enable Microphone for ZaiChatRecovery in System Settings → Privacy & Security.")
            return
        }

        let speechAuth = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard speechAuth == .authorized else {
            state = .error("Speech recognition permission was declined. Enable Speech Recognition in System Settings → Privacy & Security.")
            return
        }

        beginListeningCycle()
    }

    func toggleMute() {
        isMuted.toggle()
        if isMuted {
            silenceTimer?.invalidate()
        }
    }

    func sendCurrentTranscriptNow() {
        let text = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        silenceTimer?.invalidate()
        commitSpokenTurn(text)
    }

    func stopVoiceConversation() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        inputLevel = 0
        liveTranscript = ""
        state = .idle
    }

    // MARK: - Audio Capture, Echo Cancellation, Barge-In & Streaming STT

    private func beginListeningCycle() {
        guard activeChatId != nil else { return }
        recognitionTask?.cancel()
        recognitionRequest?.endAudio()
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if speechRecognizer?.supportsOnDeviceRecognition == true {
            req.requiresOnDeviceRecognition = true
        }
        self.recognitionRequest = req
        self.liveTranscript = ""

        let inputNode = audioEngine.inputNode
        // Enable Apple hardware voice-processing echo cancellation where available
        try? inputNode.setVoiceProcessingEnabled(true)

        let recordingFormat = inputNode.outputFormat(forBus: 0)
        guard recordingFormat.sampleRate > 0 else {
            state = .error("No active microphone input detected on this Mac.")
            return
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
            let rms = Self.computeRMS(buffer: buffer)
            Task { @MainActor [weak self] in
                guard let self, !self.isMuted else { return }
                self.inputLevel = min(1.0, rms * 8.0)
                // Barge-in: if AI is speaking and user speaks clearly into the mic, pause TTS immediately!
                if self.state == .speaking && rms > 0.065 {
                    self.synthesizer.stopSpeaking(at: .immediate)
                    self.state = .listening
                }
                if self.state == .listening {
                    self.recognitionRequest?.append(buffer)
                }
            }
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
            state = .listening
        } catch {
            state = .error("Could not start audio engine: \(error.localizedDescription)")
            return
        }

        recognitionTask = speechRecognizer?.recognitionTask(with: req) { [weak self] result, error in
            guard let text = result?.bestTranscription.formattedString else {
                if error != nil {
                    Task { @MainActor [weak self] in
                        guard let self, self.state == .listening else { return }
                        if !self.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.commitSpokenTurn(self.liveTranscript)
                        }
                    }
                }
                return
            }
            let isFinal = result?.isFinal ?? false
            Task { @MainActor [weak self] in
                guard let self, self.state == .listening else { return }
                self.liveTranscript = text
                self.resetSilenceEndpointTimer()
                if isFinal {
                    self.silenceTimer?.invalidate()
                    self.commitSpokenTurn(text)
                }
            }
        }
    }

    private func resetSilenceEndpointTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state == .listening else { return }
                let spoken = self.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                if spoken.count >= 2 {
                    self.commitSpokenTurn(spoken)
                }
            }
        }
    }

    private func commitSpokenTurn(_ spokenText: String) {
        let cleaned = spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let callback = onTurnCompleted else { return }

        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        state = .thinking

        Task { @MainActor in
            guard let reply = await callback(cleaned), self.activeChatId != nil else {
                if self.activeChatId != nil { self.beginListeningCycle() }
                return
            }
            self.lastAssistantSpoken = reply
            self.speakReply(reply)
        }
    }

    private func speakReply(_ text: String) {
        // Strip markdown fences/symbols so speech sounds natural
        let speakable = text
            .replacingOccurrences(of: #"```[\s\S]*?```"#, with: " I've included the code block in the chat. ", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "#", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !speakable.isEmpty else {
            beginListeningCycle()
            return
        }

        state = .speaking
        let utterance = AVSpeechUtterance(string: String(speakable.prefix(2_400)))
        if let preferred = AVSpeechSynthesisVoice.speechVoices()
            .filter({ $0.language.hasPrefix(Locale.current.language.languageCode?.identifier ?? "en") })
            .sorted(by: { $0.quality.rawValue > $1.quality.rawValue })
            .first {
            utterance.voice = preferred
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        synthesizer.speak(utterance)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.activeChatId != nil else { return }
            self.beginListeningCycle()
        }
    }

    private nonisolated static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<frameLength {
            let s = channelData[i]
            sum += s * s
        }
        return sqrt(sum / Float(frameLength))
    }
}

// MARK: - Phone Companion QR Pairing & Paid PSTN Bridge Configuration

struct PhonePairingConfig: Codable, Equatable, Sendable {
    var roomID: String
    var publicKeyFingerprint: String
    var callerPIN: String
    var verifiedPhoneNumber: String
    var carrierProvider: String          // "Turnkey" | "Telnyx" | "Twilio"
    var bridgeEndpointURL: String
    var keepMacAwakeOnPower: Bool

    static func generateDefault() -> PhonePairingConfig {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let pubB64 = key.publicKey.rawRepresentation.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let pin = String(format: "%06d", Int.random(in: 100000...999999))
        return PhonePairingConfig(
            roomID: UUID().uuidString.lowercased().prefix(12).description,
            publicKeyFingerprint: pubB64,
            callerPIN: pin,
            verifiedPhoneNumber: "",
            carrierProvider: "Turnkey",
            bridgeEndpointURL: "wss://talk.zaichatvault.local/mac-tunnel",
            keepMacAwakeOnPower: false
        )
    }

    var pairingURLString: String {
        "https://talk.zaichatvault.app/pair?room=\(roomID)#pk=\(publicKeyFingerprint)"
    }
}

enum QRCodeGenerator {
    static func makeQRImage(from string: String, size: CGFloat = 190) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaleX = size / output.extent.size.width
        let scaleY = size / output.extent.size.height
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}
