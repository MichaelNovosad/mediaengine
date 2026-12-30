# Changelog

All notable changes. The project follows `docs/VERSIONING.md`. Dates are the day the work was finished; nothing has been released yet.

## Unreleased (version 1.0 candidate)

### Playing
- MKV and WebM (H.264, HEVC, hardware AV1, ProRes) play through AVPlayer by repackaging to fragmented MP4 over a local HLS stream: system
  controls, AirPlay, Picture in Picture, HDR10 signalling, seeking through the index, B-frames, damaged files.
- Audio AVPlayer cannot decode, or not in this form (FLAC, PCM, MP3, Opus, Vorbis, MPEG audio layer II, MS and IMA ADPCM), is converted
  losslessly to ALAC.
- Chapters with kinds, ordered chapters and linked segments across files, cover art and Now Playing metadata, track choices and
  preferences, external subtitle and audio files, text subtitles as WebVTT.
- Full ASS (libass) and picture subtitles (PGS, VobSub, DVB) drawn by the engine through `SubtitleRenderer`; Japanese, Chinese and Korean
  subtitles wrap by Unicode line-breaking rules (libunibreak).
- Subtitle files of pictures: `SubtitleTrack.tracks(url:)` and `tracks(source:name:pictures:)` open a Blu-ray's `.sup` and a DVD's `.idx`
  with its `.sub` (one track for each language), from a file or any `ByteSource`. They are read a window at a time while the film plays, never
  whole; `opensLater` leaves a file on a server alone until its track is shown. Picture subtitles made for the disc's full frame are placed on a
  film without its black bars, and the pictures around the current place are kept packed instead of as images.
- For a small picture on the screen: `SubtitleAppearance.leastLineHeight` enlarges dialogue that is too small to read and leaves an ASS file's
  signs alone, and `SubtitleRenderer.frame(at:size:roomBelow:)` puts dialogue into the black below the picture when two lines fit there.
- `SubtitleAppearance.fontFile` draws plain subtitles in the font of a file, in place of one of the four; `isFont(_:)` tells whether a file can be used.
- `SubtitleTrack.reading(expecting:)` reads a file with the encoding a person's files usually have, only where the file's own text leaves doubt.
- `PlaybackController`, `AVPlayerController`, `SoftwareController`, `MediaVideoView`: one object for every path.
- Software player (extended variant): MPEG-1/2/4, WMV, Flash video, RealVideo, VP8, VP9 and AV1 (dav1d) decoded by the engine, own
  deinterlacer, soft telecine durations, pixel aspect ratio, 8 to 16-bit planar YUV shown as 8 or 10-bit buffers with colour attachments.
- Legacy containers: AVI, FLV, RealMedia, OGM, ASF, MPEG-PS and MPEG-TS probe, plan and play.
- An AVI with Motion JPEG and no sound or PCM sound plays through AVPlayer as it is, from a file on the device only.
- `PlaybackController.audioOutputDeviceID` (macOS) plays the sound through a chosen Core Audio device instead of the Mac's own.
- `PlaybackController.setRate` takes speeds up to 4 for a film the system's player can scan by itself (`AVPlayerItem.canPlayFastForward`); others stay at 2.
- A name and picture an app gives the player item (`externalMetadata`) stay when AirPlay starts or ends and the controller makes a new item.
- `AVPlayerController.prepareToPlay()` loads the first pictures while the film is paused, for a player that takes another one's place on the screen.
- `MediaInfo.isIncomplete` flags a cut-off Matroska download.
- `PlaybackSession.close()` lets a local film's file go at once, and those of linked segments, whoever still holds the session (`FileByteSource.close()`); a closed `AVPlayerController` has an empty `item`.

### Licences and release
- `MediaEngine.acknowledgements` (generated from the pins), source pack and `BUILD-INFO.txt`, the procedure and a test for replacing
  `FFmpegLGPL.framework`, patent profile document (draft), licence decision memo (open).
- DocC with a tutorial and articles; `Samples/QuickStart` for iOS and macOS.
- The XCFrameworks carry their dSYMs, so an app's archive has them and crash reports name the functions.

### Quality
- 64 official VP8, VP9 and AV1 conformance streams decode bit-exact; unit, playback, resource and sanitizer passes in `scripts/verify.sh`;
  benchmark baseline with a 10% regression gate.

### Known limits
- visionOS is not in this release (owner, 2026-11-17; the `visionos` branch keeps it). AirPlay, Picture in Picture and phone performance not yet measured on devices.
- H.264 Hi10P is out of scope; VC-1, DTS and TrueHD, WMA and RealAudio, Dolby Vision profile 7 conversion and inverse telecine are not in
  version 1 (`docs/PROGRESS.md`, "Deferred after v1").
