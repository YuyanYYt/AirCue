import Foundation

@MainActor
enum LiveModeConfigTests {
    static func run() throws {
        var shared = Preferences()
        shared.profileName = "Shared"
        shared.activeProvider = ProviderPreset(name: "A", baseURL: "https://one.example/v1",
                                                apiProtocol: .webrtc, model: "arbitrary-a")
        var split = Preferences()
        split.profileName = "Separate"
        split.activeProvider = ProviderPreset(name: "B", baseURL: "https://two.example/v1",
                                               apiProtocol: .responses, model: "arbitrary-b")
        split.recognition = .custom
        split.customSpeechProtocol = .webrtcRealtime
        split.customSpeechEndpoint = "https://three.example/v1"
        split.customSpeechModel = "arbitrary-c"

        // Both the active and archived profiles omit the new key in legacy JSON.
        shared.otherProfiles = [ModelProfile(split)]
        let legacy = try JSONEncoder().encode(shared)
        try check(!String(decoding: legacy, as: UTF8.self).contains("allowWebRTCScreen"), "Legacy fixture")
        let restored = try JSONDecoder().decode(Preferences.self, from: legacy)
        let separate = try restored.switchingProfile(to: split.profileTitle)
        try check(restored.allowsWebRTCScreen && !separate.allowsWebRTCScreen,
                  "An existing voice-only service never inherits the shared profile's access")

        split.allowWebRTCScreen = true
        shared.allowWebRTCScreen = false
        shared.otherProfiles = [ModelProfile(split)]
        let saved = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(shared))
        let switched = try saved.switchingProfile(to: split.profileTitle)
        let back = try switched.switchingProfile(to: shared.profileTitle)
        try check(switched.allowsWebRTCScreen && !back.allowsWebRTCScreen && !back.sendsScreenOverWebRTC,
                  "Explicit allow and deny survive reload and profile switches")
        try check(!switched.newProfile(copy: false).allowsWebRTCScreen, "Blank ASR setup has no screen grant")
        for original in [restored, switched] {
            let copy = original.newProfile(copy: true)
            try check(copy.allowWebRTCScreen == false && !copy.allowsWebRTCScreen &&
                      copy.otherProfiles.last == ModelProfile(original),
                      "Copying a shared or separate profile preserves the original and excludes its screen grant")
        }

        let folder = URL(fileURLWithPath: ".build/live-config-\(UUID().uuidString)", isDirectory: true)
        let files = try LocalFiles(directory: folder)
        Vault.setDirectoryForTesting(folder)
        defer { Vault.setDirectoryForTesting(nil) }
        try files.save(restored)
        let state = Session(directory: folder, ephemeral: true)
        let editor = ModelConfigViewModel()
        editor.loadIfNeeded(from: state)
        try check(!editor.hasChanges && state.prefs.allowWebRTCScreen == nil,
                  "Loading legacy forms must not grant permissions or save settings")
        editor.beginProfile(from: state, copy: true)
        try check(!editor.form.allowsWebRTCScreen, "A copied draft starts with sharing off")
        editor.setWebRTCScreenAllowed(true, in: state)
        editor.form.activeProvider.model = "new-model"
        try check(!editor.form.allowsWebRTCScreen, "A draft grant does not follow a model change")
        editor.setWebRTCScreenAllowed(true, in: state)
        editor.form.activeProvider.realtimeURLOverride = "https://signaling.example/sdp"
        try check(!editor.form.allowsWebRTCScreen, "A signaling override changes the recipient")
        editor.setWebRTCScreenAllowed(true, in: state)
        editor.editAddress("https://copy.example/v1", for: .primary)
        try check(!editor.form.allowsWebRTCScreen && state.prefs.allowsWebRTCScreen,
                  "Editing the copy never changes the original profile's permission")
        editor.setWebRTCScreenAllowed(true, in: state)
        editor.setLinked(false)
        editor.editAddress("https://vision.example/v1", for: .primary)
        try check(editor.form.allowsWebRTCScreen, "A separate visual service leaves the RTC recipient unchanged")
        editor.form.customSpeechEndpoint = ""
        try check(!editor.form.allowsWebRTCScreen, "Inheriting a different service address requires a new grant")
        editor.setWebRTCScreenAllowed(true, in: state)
        editor.chooseMode(realtime: false)
        editor.editAddress("https://different.example/v1", for: .primary)
        editor.chooseMode(realtime: true)
        try check(!editor.form.allowsWebRTCScreen, "A cached WebRTC draft cannot authorize a changed ASR endpoint")
        editor.beginProfile(from: state, copy: false)
        editor.chooseMode(realtime: true)
        try check(editor.form.allowWebRTCScreen == true, "New WebRTC draft displays sharing before saving")
        editor.editAddress("https://blank.example/v1", for: .primary)
        editor.form.activeProvider.model = "m"
        editor.form.activeProvider.model = "media"
        editor.form.activeProvider.realtimeURLOverride = "https://blank.example/sdp"
        try check(editor.form.allowsWebRTCScreen, "Typing a first setup preserves the visible draft choice")
        editor.setWebRTCScreenAllowed(false, in: state)
        try check(state.prefs.allowsWebRTCScreen && !editor.form.allowsWebRTCScreen,
                  "Disabling a draft never stops the active profile")

        editor.syncSavedForm(from: state)
        editor.form.profileName = "Uncommitted"
        editor.apiKeyInput = "draft-secret"
        state.listening = true // Simulate listening without opening a microphone or a connection.
        editor.setWebRTCScreenAllowed(false, in: state)
        let revoked = try files.read()
        try check(!state.listening && revoked.allowWebRTCScreen == false && !editor.form.allowsWebRTCScreen,
                  "Turning off a running profile stops listening and persists immediately")
        try check(revoked.profileName == shared.profileName && editor.form.profileName == "Uncommitted" &&
                  editor.apiKeyInput == "draft-secret" && editor.hasChanges,
                  "Revocation neither saves nor discards unrelated drafts")
        editor.syncSavedForm(from: state)
        editor.setWebRTCScreenAllowed(true, in: state)
        try check(!state.prefs.allowsWebRTCScreen && editor.form.allowsWebRTCScreen && editor.hasChanges,
                  "Sharing grants wait for explicit Save")
        editor.apply(to: state)
        try check(state.prefs.allowsWebRTCScreen && !editor.hasChanges, "Saving applies the permission")
        editor.editAddress("https://other.example/v1", for: .primary)
        try check(!editor.form.allowsWebRTCScreen && !editor.editsCurrentWebRTC(state),
                  "A new recipient inherits neither permission nor the active connection status")
        editor.syncSavedForm(from: state)
        try check(editor.form.allowsWebRTCScreen && editor.editsCurrentWebRTC(state),
                  "Reloading the original restores only that recipient's permission")

        state.prefs = separate
        editor.syncSavedForm(from: state)
        editor.setLinked(true)
        try check(!editor.form.allowsWebRTCScreen, "Linking an old voice-only profile does not grant screen access")
        editor.chooseMode(realtime: false)
        try check(!editor.form.allowsWebRTCScreen && editor.form.allowWebRTCScreen == nil,
                  "ASR has no WebRTC sharing permission")
        editor.chooseMode(realtime: true)
        try check(!editor.form.allowsWebRTCScreen, "ASR round trip preserves an explicit denial")
        print("PASS WebRTC screen sharing preferences and editor")
    }
}
