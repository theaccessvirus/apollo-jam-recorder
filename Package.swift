// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "JamRecorder", platforms: [.macOS("14.2")], targets: [
    .executableTarget(name: "JamRecorder", cSettings: [.unsafeFlags(["-fobjc-arc"])],
        linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("CoreAudio"),
                         .linkedFramework("AudioToolbox"), .linkedFramework("AVFoundation")])
])
