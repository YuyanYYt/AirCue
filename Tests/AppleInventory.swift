import Foundation
import Speech
@main struct Inventory {
    static func main() async {
        let s=SFSpeechRecognizer(locale:Locale(identifier:"zh-CN"))
        print("legacy status",SFSpeechRecognizer.authorizationStatus().rawValue,"supported on device",s?.supportsOnDeviceRecognition ?? false,"available",s?.isAvailable ?? false)
        if #available(macOS 26.0,*) {
            print("Transcriber",SpeechTranscriber.isAvailable,await SpeechTranscriber.installedLocales.filter{$0.identifier.hasPrefix("zh")}.map(\.identifier))
            print("Dictation",await DictationTranscriber.installedLocales.filter{$0.identifier.hasPrefix("zh")}.map(\.identifier))
        }
    }
}
