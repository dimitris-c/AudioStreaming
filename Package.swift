// swift-tools-version:5.10

import PackageDescription

let package = Package(
    name: "AudioStreaming",
    platforms: [
        .iOS(.v15),
        .macOS(.v13),
        .tvOS(.v16)
    ],
    products: [
        .library(
            name: "AudioStreaming",
            targets: ["AudioCodecs", "AudioStreaming"]
        ),
    ],
    targets: [
        // Built by https://github.com/dimitris-c/AudioXCFrameworks, a fork of sbooth/AudioXCFrameworks
        .binaryTarget(
            name: "ogg",
            url: "https://github.com/dimitris-c/AudioXCFrameworks/releases/download/1.0.0/ogg.xcframework.zip",
            checksum: "73417f0fe69cbf3034ddb0ce0da5afc56a28c92e5da14be8f3b901eb0b62aaad"
        ),
        .binaryTarget(
            name: "vorbis",
            url: "https://github.com/dimitris-c/AudioXCFrameworks/releases/download/1.0.0/vorbis.xcframework.zip",
            checksum: "4efebfe71f8fbe5c4eee9fc3e032e15178814b76cb58eac17f67f0535dc2173b"
        ),

        // C target for audio codec bridges
        .target(
            name: "AudioCodecs",
            dependencies: [
                "ogg",
                "vorbis"
            ],
            path: "AudioCodecs",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("."),
                .headerSearchPath("include")
            ],
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Foundation")
            ]
        ),
        
        // Main Swift target
        .target(
            name: "AudioStreaming",
            dependencies: [
                "AudioCodecs",
                "ogg",
                "vorbis"
            ],
            path: "AudioStreaming",
            exclude: ["AudioStreaming.h", "Info.plist"],
            swiftSettings: []
        ),
        .testTarget(
            name: "AudioStreamingTests",
            dependencies: [
                "AudioStreaming"
            ],
            path: "AudioStreamingTests",
            exclude: ["Info.plist", "Streaming/output"],
            resources: [
                // MP4 fixture for the FileAudioSource playback test
                .copy("Streaming/Audio Source/faststart-free-before-moov.m4a"),
                // Test resources for metadata stream processor tests
                .copy("Streaming/Metadata Stream Processor/raw-audio-streams"),
                // Gapless fixtures, see make-fixtures.sh there
                .copy("Streaming/Gapless/fixtures"),
                .copy("Streaming/Mp4 Trailing Data/trailing-zero-padding.m4a")
            ]
        )
    ]
)
