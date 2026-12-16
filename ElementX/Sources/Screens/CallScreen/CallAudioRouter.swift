//
// Copyright 2026 Element Creations Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import AVFoundation
import UIKit

/// Clariva: the audio route of a call, like a phone call: a voice call plays through the earpiece
/// with the proximity sensor on, a video call through the loudspeaker, and a connected headset or
/// Bluetooth device always wins.
///
/// Element Call (`controlledAudioDevices`) shows the devices this router lists and reports the
/// user's choice; the router applies it to the app's audio session. WebKit reconfigures that session
/// while a call starts up, so the router reapplies the chosen route whenever the route changes away
/// from it.
@MainActor
final class CallAudioRouter {
    /// Element Call's virtual earpiece device. It adds it itself when a device is `forEarpiece`.
    static let earpieceID = "earpiece-id"
    static let speakerID = "speaker"
    
    /// A device Element Call can show. Encoded as Element Call's `OutputDevice`.
    struct Device: Encodable, Equatable {
        let id: String
        let name: String
        var isSpeaker = false
        var forEarpiece = false
    }
    
    private static let externalOutputs: Set<AVAudioSession.Port> = [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .headphones,
                                                                     .usbAudio, .carAudio, .airPlay, .lineOut, .HDMI]
    private static let externalInputs: Set<AVAudioSession.Port> = [.bluetoothHFP, .headsetMic, .usbAudio, .carAudio]
    
    private let isVideoCall: Bool
    private let session: AVAudioSession
    private let setProximityMonitoring: (Bool) -> Void
    
    /// What the user (or the default) picked. Reapplied until the call ends.
    private(set) var selectedID: String?
    private var isApplying = false
    private var isStopped = false
    
    /// WebKit reconfigures the session several times in a row as the call's audio starts. Reapplying
    /// once it has settled, and only so often, keeps the two from undoing each other in a loop.
    private static let reapplyDelay: Duration = .milliseconds(500)
    private static let maximumReapplies = 10
    @CancellableTask private var reapplyTask: Task<Void, Never>?
    private var reapplyCount = 0
    /// Set when the router set the session up for the call, to hand it back afterwards.
    private var categoryBeforeCall: AVAudioSession.Category?
    
    init(isVideoCall: Bool,
         session: AVAudioSession = .sharedInstance(),
         setProximityMonitoring: @escaping (Bool) -> Void = { UIDevice.current.isProximityMonitoringEnabled = $0 }) {
        self.isVideoCall = isVideoCall
        self.session = session
        self.setProximityMonitoring = setProximityMonitoring
    }
    
    /// A connected headset or Bluetooth device, then the loudspeaker. Element Call adds the earpiece.
    var availableDevices: [Device] {
        var devices: [Device] = []
        if let external = connectedExternalDevice {
            devices.append(external)
        }
        devices.append(Device(id: Self.speakerID, name: "Speaker", isSpeaker: true, forEarpiece: true))
        return devices
    }
    
    /// Headset first, else the earpiece for a voice call and the loudspeaker for a video call.
    var defaultDeviceID: String {
        connectedExternalDevice?.id ?? (isVideoCall ? Self.speakerID : Self.earpieceID)
    }
    
    func select(_ deviceID: String) {
        guard !isStopped else { return }
        if selectedID != deviceID {
            MXLog.info("Call audio device selected: \(deviceID)")
            reapplyCount = 0
        }
        selectedID = deviceID
        reapplyTask = nil
        apply()
    }
    
    /// Call on every route change. Returns true when the device list changed, so Element Call needs
    /// to be updated (a headset was plugged in or removed).
    func handleRouteChange(reason: AVAudioSession.RouteChangeReason) -> Bool {
        guard !isStopped, !isApplying, let selectedID else { return false }
        
        switch reason {
        case .newDeviceAvailable:
            // Like a phone call, a headset that's just been connected takes over.
            if let external = connectedExternalDevice {
                select(external.id)
            }
            return true
        case .oldDeviceUnavailable:
            if selectedID != Self.speakerID, selectedID != Self.earpieceID {
                select(isVideoCall ? Self.speakerID : Self.earpieceID)
            }
            return true
        default:
            // WebKit (re)configured the session: put the chosen route back.
            if needsReapplying(selectedID) {
                scheduleReapply()
            }
            return false
        }
    }
    
    func stop() {
        isStopped = true
        reapplyTask = nil
        setProximityMonitoring(false)
        
        // Hand the audio back, so that what the call interrupted (e.g. music) can resume.
        if let categoryBeforeCall {
            self.categoryBeforeCall = nil
            do {
                try session.setCategory(categoryBeforeCall)
                try session.setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                MXLog.warning("Failed handing back the audio session after the call: \(error)")
            }
        }
    }
    
    // MARK: - Private
    
    private var connectedExternalDevice: Device? {
        if let output = session.currentRoute.outputs.first(where: { Self.externalOutputs.contains($0.portType) }) {
            return Device(id: output.uid, name: output.portName)
        }
        if let input = session.availableInputs?.first(where: { Self.externalInputs.contains($0.portType) }) {
            return Device(id: input.uid, name: input.portName)
        }
        return nil
    }
    
    /// Whether the session is no longer set up for the chosen device. For the earpiece, judged by its
    /// configuration: the route it reports isn't reliable while WebKit plays the call (it said
    /// "Speaker" while the call was heard in the earpiece).
    private func needsReapplying(_ deviceID: String) -> Bool {
        guard session.category == .playAndRecord else { return true }
        let output = session.currentRoute.outputs.first?.portType
        switch deviceID {
        case Self.earpieceID: return session.mode != .voiceChat || session.categoryOptions.contains(.defaultToSpeaker)
        case Self.speakerID: return output == .builtInReceiver
        default: return !(output.map { Self.externalOutputs.contains($0) } ?? false)
        }
    }
    
    private func scheduleReapply() {
        guard reapplyCount < Self.maximumReapplies else { return }
        reapplyTask = Task { [weak self] in
            try? await Task.sleep(for: Self.reapplyDelay)
            guard !Task.isCancelled, let self, !isStopped, let selectedID, needsReapplying(selectedID) else { return }
            reapplyCount += 1
            apply()
        }
    }
    
    private func apply() {
        guard let selectedID else { return }

        isApplying = true
        defer {
            isApplying = false
            updateProximityMonitoring()
        }

        do {
            // WebKit plays and records the call in its own process, without setting up this app's
            // audio session, so it stayed in the default category, where no route can be chosen:
            // calls played on the loudspeaker. Set it up for a call.
            if session.category != .playAndRecord {
                MXLog.info("Setting up the call's audio session (was \(session.category.rawValue))")
                categoryBeforeCall = categoryBeforeCall ?? session.category
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .allowBluetoothA2DP])
                try session.setActive(true)
            }

            switch selectedID {
            case Self.speakerID:
                try session.overrideOutputAudioPort(.speaker)
            case Self.earpieceID:
                // A video-chat mode or the default-to-speaker option make the loudspeaker the default.
                if session.mode != .voiceChat || session.categoryOptions.contains(.defaultToSpeaker) {
                    var options = session.categoryOptions
                    options.remove(.defaultToSpeaker)
                    try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
                }
                try session.overrideOutputAudioPort(.none)
                // With a headset connected the built-in microphone keeps the call on the phone.
                if let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                    try session.setPreferredInput(builtInMic)
                }
            default:
                try session.overrideOutputAudioPort(.none)
                if let input = session.availableInputs?.first(where: { $0.uid == selectedID }) {
                    try session.setPreferredInput(input)
                }
            }
            MXLog.info("Call audio routed to \(session.currentRoute.outputs.map(\.portType.rawValue)) for \(selectedID)")
        } catch {
            MXLog.error("Failed routing call audio to \(selectedID): \(error)")
        }
    }
    
    /// The screen turns off against the ear only while the earpiece plays the call. By the chosen device,
    /// as the reported route isn't reliable (see `needsReapplying`).
    private func updateProximityMonitoring() {
        setProximityMonitoring(!isStopped && selectedID == Self.earpieceID)
    }
}
