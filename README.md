[![AudioStreaming CI](https://github.com/dimitris-c/AudioStreaming/actions/workflows/swift.yml/badge.svg)](https://github.com/dimitris-c/AudioStreaming/actions/workflows/swift.yml)

# AudioStreaming
An AudioPlayer/Streaming library for iOS written in Swift, allows playback of online audio streaming, local file as well as gapless queueing.

Under the hood `AudioStreaming` uses `AVAudioEngine` and `CoreAudio` for playback and provides an easy way of applying real-time [audio enhancements](https://developer.apple.com/documentation/avfaudio/audio_engine/audio_units).

#### Supported audio
- Online streaming (Shoutcast/ICY streams) with metadata parsing
- AIFF, AIFC, FLAC, WAVE, CAF, NeXT, ADTS, MPEG Audio Layer 3, AAC audio formats
- M4A (optimized and non-optimized) from v1.2.0
- **Ogg Vorbis** (both local and remote files) ✨
- **Gapless playback** of queued MP3 (LAME encoded), AAC and ALAC files, see [Gapless playback](#gapless-playback) from v1.4.6
- **AirPlay 2 and CarPlay** enhanced buffering, opt-in, see [AirPlay 2 and CarPlay](#airplay-2-and-carplay-renderer-output) from v1.5.0

#### Known limitations

**Ogg Vorbis Seeking:**
- Seeking is **not supported** for Ogg Vorbis files in the current release
- This is due to technical challenges with the Ogg container format over HTTP streaming:
  - Seeking requires finding precise Ogg page boundaries in the stream
  - The Vorbis decoder needs the full headers (identification, comment, and setup packets) to initialize, which are only available at the beginning of the file
  - HTTP range requests need to be carefully orchestrated to fetch headers and seek to the correct position
- Your UI can check `player.isSeekable` to determine if seeking is available for the currently playing file
- Future releases may add experimental support for seeking using progressive download or intelligent header caching


# Requirements
 - iOS 15.0+
 - macOS 13.0+
 - tvOS 16.0+
 - Swift 5.x

# Using AudioStreaming

### Playing an audio source over HTTP
Note: You need to keep a reference to the `AudioPlayer` object
```swift
let player = AudioPlayer()
player.play(url: URL(string: "https://your-remote-url/to/audio-file.mp3")!)
```

### Playing a local file 
```swift
let player = AudioPlayer()
player.play(url: URL(fileURLWithPath: "your-local-path/to/audio-file.mp3")!)
```
### Queueing audio files
```swift
let player = AudioPlayer()
// when you want to queue a single url
player.queue(url: URL(string: "https://your-remote-url/to/audio-file.mp3")!)

// or if you want to queue a list of urls use
player.queue(urls: [
    URL(fileURLWithPath: "your-local-path/to/audio-file.mp3")!,
    URL(fileURLWithPath: "your-local-path/to/audio-file-2.mp3")!
])
```

### Gapless playback
Queued files play back to back without a gap: the player drops the silence encoders add at the start (encoder delay) and end (padding) of each file.

This works out of the box for files that say how much to drop:
- MP3 encoded with LAME, or with ffmpeg's `libmp3lame`, which write the LAME/Xing header
- AAC and HE-AAC in M4A/MP4, from Apple's encoder or ffmpeg
- ALAC

MP3 files without a LAME header and AAC in ADTS (`.aac`) don't say how much to drop. Servers that transcode on the fly, such as Navidrome or Subsonic, often stream these. You can opt in to trimming them with the usual encoder delay (LAME's for MP3, ffmpeg's for AAC):
```swift
let configuration = AudioPlayerConfiguration(assumeEncoderDelay: true)
let player = AudioPlayer(configuration: configuration)
```
Files from other encoders can then lose a few milliseconds at their start, which is why it's off by default.

Seeking in an M4A or ALAC file resumes on the requested frame. MP3 and ADTS files only have estimated seek positions, so after a seek the end of the file is still trimmed but the position is approximate.

### Loop mode
```swift
let player = AudioPlayer()
player.play(url: URL(fileURLWithPath: "your-local-path/to/audio-file.mp3")!)

// no looping (default)
player.loopMode = .off

// loop the current track infinitely
player.loopMode = .single(times: nil)

// loop the current track 3 times
player.loopMode = .single(times: 3)

// loop the entire queue infinitely
player.loopMode = .all(times: nil)

// loop the entire queue 2 times
player.loopMode = .all(times: 2)
```

### Adjusting playback properties
```swift
let player = AudioPlayer()
player.play(url: URL(fileURLWithPath: "your-local-path/to/audio-file.mp3")!)
// adjust the playback rate
player.rate = 2.0

// adjusting the volume
player.volume = 0.5

// mute/unmute the audio
player.mute = true

// pause the playback
player.pause()

// resume the playback
player.resume()

// stop the playback
player.stop()

// seeking to to a time (in seconds)
player.seek(to: 10)
```

### Audio playback properties
```swift
let player = AudioPlayer()
player.play(url: URL(fileURLWithPath: "your-local-path/to/audio-file.mp3")!)

// To get the audio file duration
let duration = player.duration

// To get the progress of the player
let progress = player.progress

// To get the state of the player, for possible values view the `AudioPlayerState` enum
let state = player.state

// To get the stop reason of the player, for possible values view the `AudioPlayerStopReason` enum
let state = player.stopReason
```

### AudioPlayer Delegate
You can inspect various callbacks by using the `delegate` property of the `AudioPlayer` to get informed about the player state, errors etc.
View the [AudioPlayerDelegate](AudioStreaming/Streaming/AudioPlayer/AudioPlayerDelegate.swift) for more details

```swift
let player = AudioPlayer()
player.play(url: URL(fileURLWithPath: "your-local-path/to/audio-file.mp3")!)

player.delegate = self // an object conforming to AudioPlayerDelegate

// observing the audio player state, provides the new and previous state of the player.
func audioPlayerStateChanged(player: AudioPlayer, with newState: AudioPlayerState, previous: AudioPlayerState) {}
```

### Adding custom audio nodes to AudioPlayer
`AudioStreaming` provides an easy way to attach/remove `AVAudioNode`(s).
This provides a powerful way of adjusting the playback audio with various enhancements

```swift
let reverbNode = AVAudioUnitReverb()
reverbNode.wetDryMix = 50 

let player = AudioPlayer()
// attach a single node
player.attach(node: reverbNode)

// detach a single node
player.detach(node: reverbNode)

// detach all custom added nodes
player.detachCustomAttachedNodes()
```

The example project shows an example of adding a custom `AVAudioUnitEQ` node for adding equaliser to the `AudioPlayer`

### Adding custom frame filter for recording and observation of audio data

`AudioStreaming` allow for custom frame filters to be added so that recording or other observation for audio that's playing.

You add a frame filter by using the `AudioPlayer`'s property `frameFiltering`.

```swift
let player = AudioPlayer()
let format = player.mainMixerNode.outputFormat(forBus: 0)

let settings = [
    AVFormatIDKey: kAudioFormatMPEG4AAC,
    AVSampleRateKey: format.sampleRate,
    AVNumberOfChannelsKey: format.channelCount
] as [String : Any]

var audioFile = try? AVAudioFile(
        forWriting: outputUrl,
        settings: settings,
        commonFormat: format.commonFormat,
        interleaved: format.isInterleaved)

let record = FilterEntry(name: "record") { buffer, when in
    try? audioFile?.write(from: buffer)
}

player.frameFiltering.add(entry: record)
```
See the `FrameFiltering` protocol for more ways of adding and removing frame filters.
The callback in which you observe a filter will be run on a thread other than the main thread.

Under the hood the concrete class for frame filters, `FrameFilterProcessor` installs a tap on the `mainMixerNode` of  `AVAudioEngine` in which all the added filter will be called from.

**Note** since the `mainMixerNode` is publicly exposed extra care should be taken to not install a tap directly and also use frame filters, this result in an exception because only one tap can be installed on an output node, as per Apple's documentation.

### AirPlay 2 and CarPlay (renderer output)

By default `AudioPlayer` plays through an audio unit (`.remoteIO`). This starts quickly and suits live radio, but AirPlay 2 speakers and CarPlay only get basic AirPlay from it.

Set `outputMode` to `.renderer` to play through an `AVSampleBufferAudioRenderer` instead. This gives AirPlay 2 enhanced buffering, multi-room playback and CarPlay enhanced buffering.

```swift
let configuration = AudioPlayerConfiguration(outputMode: .renderer)
let player = AudioPlayer(configuration: configuration)
```

Set up the audio session for long-form audio, as AirPlay 2 requires:

```swift
try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
```

With the renderer output:
- Events follow what is heard, not what is rendered: item changes, progress, metadata and the end of the queue are reported when they play on the speaker.
- On AirPlay, audio is rendered far ahead. Changes to attached nodes (e.g. an equaliser) are heard after what was already rendered. Frame filters still receive the audio as it is heard.
- On AirPlay, the speaker owns the volume: `volume` and `muted` don't apply there, so use the system volume (e.g. `MPVolumeView`).
- Starting playback on AirPlay takes longer, as the speaker buffers first.
- If the audio services are reset (`AVAudioSession.mediaServicesWereResetNotification`), the player continues from where it was. Your app only needs to set up its audio session again and activate it. If you'd rather stop, call `stop()` from your reset handler. If the renderer fails and can't recover, the player stops in `.error` and reports `AudioSystemError.playerStartError`.

# Installation

### Swift Package Manager

On Xcode 11.0+ you can add a new dependency by going to **File / Swift Packages / Add Package Dependency...**
and enter package repository URL https://github.com/dimitris-c/AudioStreaming.git, then follow the instructions.

# Development

### Testing

This package uses Swift Package Manager for development and testing. To run tests:

```bash
# Run all tests
swift test

# Run tests in parallel for faster execution
swift test --parallel

# Build the package
swift build
```

### Opening in Xcode

You can open the package directly in Xcode:

```bash
open Package.swift
```

Or simply double-click the `Package.swift` file. Xcode will automatically resolve dependencies and make the package ready for development.

# Licence

AudioStreaming is available under the MIT license. See the LICENSE file for more info.

# Attributions
This library takes inspiration on the already battled-tested streaming library, [StreamingKit](https://github.com/tumtumtum/StreamingKit).
Big 🙏 to Thong Nguyen (@tumtumtum) and Matt Gallagher (@mattgallagher) for [AudioStreamer](https://github.com/mattgallagher/AudioStreamer)

This library uses https://github.com/sbooth/ogg-binary-xcframework, https://github.com/sbooth/vorbis-binary-xcframework for Ogg Vorbis decoder packaged by @sbooth
