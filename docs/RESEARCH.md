# MediaEngine research (2026-10-24)

Tags: **[SDK]** measured on this Mac · **[web]** from web sources (links in §8) · **[know]** my own knowledge, not verified. Nothing here is legal advice.

## 1. What can be done

| Goal | Verdict | Evidence / next step |
|---|---|---|
| Own LGPL FFmpeg as XCFrameworks for iOS, macOS, visionOS | Feasible, standard cross-compilation | FFmpeg 9.0.2 is current (2026-09-18), 8.1.3 is the newest patch of the previous branch. [web] Spike E-S1 |
| Swift-friendly API, five-line quick start | Feasible | Design in the acceptance criteria; AVPlayerItem as the hand-off type |
| MKV through AVPlayer by remuxing | Plausible; community reports it working with HDR and Atmos | Anecdotal. [web] Spike E-S3. AirPlay of the result is unproven (E-S4) |
| Optional features without bloating apps (traits) | Likely; SwiftPM is 6.4 here, traits arrived in Swift 6.1 | [SDK] [know]. Spike E-S2 checks traits plus binary targets |
| visionOS | Builds: visionOS 27 SDK and simulator SDK are installed. The visionOS 27.0 simulator runtime was installed on 2026-10-24. No device available | [SDK]. Decision D-E9 |
| Dolby Vision profile 7 conversion on visionOS | Risky: the Rust visionOS targets are Tier 3 (unofficial) | [web]. Spike E-S7; may be dropped on visionOS |
| Selling it | Possible, with LGPL obligations (§2) and patent care (§3) | Needs a lawyer before the first sale |
| Private distribution through SwiftPM binary targets | Fragile: community reports problems with authenticated downloads, redirects and headers | [web]. Rehearse in E-S5 (§4) |

## 2. LGPL and selling a package built on FFmpeg

FFmpeg's own compliance checklist [web: ffmpeg.org/legal.html]:

- Link FFmpeg **dynamically**.
- Distribute the FFmpeg source that matches your binaries, a `git diff` of any changes, and a text file with the build/configure line, hosted next to the binaries.
- Build without `--enable-gpl` and `--enable-nonfree`; avoid GPL libraries such as libx264; re-check any LGPL library you add.
- EULA: remove any ban on reverse engineering; say you do not own FFmpeg and where its owners can be found; state that the program uses FFmpeg under the LGPLv2.1.
- Credit FFmpeg with a source link on every page that offers a download and in the About box; spell it "FFmpeg"; prefixes or suffixes on library names are fine, obfuscated renames are not.

What this means for a product:

- **You can sell** the Swift layer (under a license you choose), the prebuilt and tested XCFrameworks, updates, documentation, support and the profile/licensing work.
- **You cannot** prevent customers from replacing the FFmpeg part, studying it, or redistributing FFmpeg itself, and you cannot make the library refuse to run with a different build. So: no runtime license checks inside the library; control access at delivery.
- Combined, the customer's own app stays closed-source, provided FFmpeg is dynamically linked and replaceable.

Components we expect to ship, with the license each is believed to carry:

| Component | License | Source |
|---|---|---|
| FFmpeg 9.0.x | LGPL 2.1 or later when built without GPL/nonfree flags | [web] |
| dav1d 1.5.4 (AV1 software decode) | BSD-2-Clause | [web: Homebrew metadata] |
| libass 0.17.5 (ASS rendering) | ISC | [web: Homebrew metadata] |
| FreeType | FreeType License or GPLv2: choose the FreeType License | [know] |
| HarfBuzz | MIT-style | [know] |
| FriBidi | LGPL 2.1 | [know] |
| libdovi (Dolby Vision 7 to 8.1) | MIT or Apache-2.0 | [web: AetherEngine README] |

Homebrew's own `ffmpeg` formula is GPL-3.0-or-later [web], so it is only a developer tool for generating test files.

## 3. Patents (what D-3 was about)

Source code licenses (LGPL) and patents are separate things. The FFmpeg team says it does not know whether its code uses patented algorithms, that patent safety depends on your country, and that commercial products may face fees from patent holders, naming MPEG LA as actively collecting. [web: ffmpeg.org/legal.html]

Practical consequences for the engine:

- Video decoding on Apple platforms goes through VideoToolbox and audio encoding through AudioToolbox, so Apple's own licensing covers the common codecs.
- AC-3 and E-AC-3 are decoded by AVPlayer itself, not by FFmpeg.
- Software decoders for pooled codecs (H.264 for Hi10P, MPEG-4 ASP, VC-1, MPEG-2) and the DTS/TrueHD decoders are the patent-sensitive part. They are isolated in the `extended` and `licensedAudio` profiles and are separate traits, so an integrator opts in knowingly and a lawyer can review each list.
- Older forum posts say Infuse gated AC-3 and DTS audio to Pro because of licence fees. [web, dated] I could not find authoritative information on DTS or Dolby fees for FFmpeg-based decoders.

### 3.1 Why VLC does not pay, and why that does not transfer to us

- VideoLAN's position: "Neither French law nor European conventions recognize software as patentable", so it holds no software-patent licences. Its president added that VideoLAN sells nothing and earns nothing. A VideoLAN developer wrote that they never went to court on this and that end users are responsible for compliance. [web]
- That position rests on being a non-profit, EU-based, free and software-only. A paid Pro unlock and a paid SDK distributed through the App Store (including the US) have none of those protections, and patents are per country.
- Writing our own decoder does not remove patent exposure. It only removes the code-license question, because a patent covers the method, not the source code.

### 3.2 Strategy (owner question, 2026-10-24)

1. Let Apple's decoders decode (VideoToolbox, AudioToolbox, AVPlayer): H.264, HEVC, AAC, AC-3, E-AC-3, Dolby Vision. The remux path only repackages bytes. [know] A lawyer must confirm that apps using system decoders are covered.
2. Use our own decoders only for royalty-free or expired codecs: AV1, VP9, Opus, Vorbis, FLAC (pool claims exist for VP9 and AV1 [know]); MP3 and MPEG-2 (last US MPEG-2 patent expired 2018 [web]); MPEG-4 ASP (last patent reportedly expired July 2026, single source [web]); E-AC-3 (last patent reportedly expired 2026-01-30, unconfirmed [web]).
3. Isolate the rest and ship it off by default: H.264 Hi10P software decode, VC-1, DTS, DTS-HD, TrueHD (no authoritative expiry data found), Dolby Vision profile 7 conversion (highest sensitivity: forum posts say Dolby expects a licence for anything in the Dolby Vision chain; no Dolby statement found [web]).
4. Turn a module on only after a lawyer's opinion and once there is revenue to pay a licensor who asks. A lawyer may also advise on per-storefront availability, since patents are territorial.
5. Do not use Dolby, DTS or Atmos marks or logos as branding; plain descriptive mentions need review.
6. **Owner's decision of 2026-11-12** (risk accepted by the owner, not a legal clearance): the DTS core and H.264 Hi10P software decode move out of point 3 into opt-in profiles that the app links. DTS: plain DTS only; DTS-HD lossless (XLL), DTS Express (LBR) and DTS:X are not decoded and their code is removed from the binary by a patch of ours; DTS-HD tracks play the core inside them. Read in the FFmpeg 9.0.2 source: the `dca` decoder's `core_only` option skips the extension substream (`libavcodec/dcadec.c:211`) and the core's own extensions XCh, XXCH and X96 (`dca_core.c:1701`), so it gives plain DTS up to 5.1; without a patch the build still compiles `dca_xll.o`, `dca_lbr.o` and `dca_exss.o` (`libavcodec/Makefile:328`). H.264: only the profiles Apple does not decode (High 10, 4:2:2, 4:4:4). [know] for the source facts. Not known: the expiry of the DTS core patents and of the H.264 pool's patents per country ([believe]: DTS core from the 1990s; H.264 pool patents into the late 2020s in some countries). Still for a lawyer: whether this is safe per storefront, and the word "DTS" in track lists.
7. **Where the patents are in force (web check of 2026-11-12, the app's owner asked; patent records via Google Patents, whose legal status is itself "an assumption, not a legal conclusion"; not a legal opinion).** DTS: DTS's per-product list (copied in a Doom9 forum post of 2017-12-11) names for "DTS Digital Surround" EP 0864146 and US 5,956,674, 5,974,380, 5,978,762, 6,487,535 (priority 1995-12-01; US 5,974,380 "Multi-channel audio decoder" and US 6,487,535 "Multi-channel audio encoder" expired 2016-05-02), and for "2.0 + Digital Out" also EP 1741093 (DTS-HD lossless, expired 2025-03-21), US 7,333,929 (scalable stream format, expired 2021-09-13) and US 7,548,853 ("Scalable compressed audio bit stream and codec using a hierarchical filterbank", priority 2005-06-17, **active, adjusted expiry 2027-02-06**). Its European member EP 1891740 (family includes PL) expired 2026-06-16, so the last one lives in the US only (US patent-term adjustment). Its subject (tonal and residual components on a hierarchical filterbank) matches what FFmpeg's `dca_lbr.c` (DTS Express) decodes, which our patch removes [believe]. Xperi's "DTS Patents" page (about 200 US numbers and families in many countries, PL among them) is a marking list for all DTS technologies; its oldest US entries checked (7,190,795; 7,272,567; 7,277,767; 7,283,634) are expired and cover other technologies. Result: no patent on the DTS core found in force anywhere; the app blocks DTS in the US App Store until 2027-02-07 anyway (owner's rule; `MediaEngine.disabledProfiles`, app `RegionalCodecs`). H.264: Via LA's list of active AVC pool patents of 2026-11-01 (22 pages) counts entries in about 100 countries: US 354, JP 143, CN 142, KR 87, DE 63, GB 61, FR 61, PL 57, UA 4, nearly all of Europe, many of them EP 3.9 to 4.5 million, filed recently and running into the 2030s; the pool's terms for new licensees changed in 2026 (reported for streaming; device and app terms not found). Sources: xperi.com/dts-patents, patents.google.com (the numbers above), forum.doom9.org/showthread.php?t=175103, via-la.com AVC page and "Final-Nov.-1-2026-AVC-Active-Attachment-1.pdf".
8. **Apple first, our decoders as the fallback (the app's owner, 2026-11-12: "H.264, HEVC, AAC, AC-3, E-AC-3, Dolby Vision should be included 100%; Apple first, then a fallback to ours"; plan: the app's `docs/APPLE_FIRST_PLAN.md`).** Point 1 stands (Apple decodes what it covers, the engine repackages); what changed: (a) for streams outside the profiles every Apple device decodes, the probe asks this device's decoder (`Codec.appleDecodes`: a `VTDecompressionSession` for the stream's own `avcC`/`hvcC`; AudioToolbox's decoder list and the AAC object types Apple plays), and the plan uses an engine decoder only when Apple refuses; (b) the engine's own fallbacks are opt-in profiles `h264Software`, `hevcSoftware`, `audioFallback` (aac, ac3, eac3) in the `extended-plus` variant; (c) Dolby Vision 5 and 8 are passed to Apple as Dolby Vision (`dvcC`/`dvvC` at FFmpeg's "unofficial" strictness, `dvh1` sample entry for profile 5, `SUPPLEMENTAL-CODECS` `dvh1.08.LL/db1p` or `db4h` for profile 8, `VIDEO-RANGE` from the base layer) when `VTIsHardwareDecodeSupported(kCMVideoCodecType_DolbyVisionHEVC)`; before this the configuration was dropped and the playlist declared Dolby Vision video as SDR. Web review of the restrictions (2026-11-12, not a legal opinion): AC-3's last patent expired 2017-03-20 (several sources); E-AC-3's last US patent US 7,516,064 expired 2026-01-30 (Phoronix, forum; reported); MPEG-4 Part 2's last patent expired 2026-07-19 (Lexology and jxself.org); VC-1: about 94.7 % of the pool's patents had expired by July 2025, some remain, the pool's terms run to 2027 (stays off, owner decides, Jira EGA-53); TrueHD/MLP: no expiry found (stays off); HEVC (Access Advance with about 29,000 patents; Via LA's HEVC/VVC pool now VCL Advance) and AAC (Via LA, evergreen, xHE-AAC and MPEG-D DRC added) pools are active (the fallbacks are the owner's accepted risk); Dolby Vision playback through AVPlayer: Apple's HLS specification describes profiles 5 and 8; whether a third-party app passing the metadata to Apple needs anything from Dolby was not found [don't know]. Found while doing this: DTS was planned for conversion since 2026-11-12 but `AudioTranscoder.canTranscode` did not list "dts", so `TrackChoices` would have left DTS tracks out of the stream; DTS, AAC, AC-3 and E-AC-3 now have pre-roll (0.1 s, AAC 0.2 s; chosen, not measured).
9. **VC-1 switched on (the app's owner, 2026-11-17, risk accepted, not a legal clearance).** A Blu-ray film (VC-1 video, DTS audio, PGS subtitles) could not play. Apple decodes no VC-1: the installed SDK's `CMFormatDescription.h` defines no VC-1 codec type (checked 2026-11-17), so "Apple first" cannot apply and VC-1 is always the engine's own decoder. New opt-in profile `vc1Software` (`profiles/vc1Software.json`: FFmpeg's `vc1` and `wmv3` decoders, the `vc1` parser) in the `extended-plus` variant; `CodecProfile.vc1Software`, detected from the binary; the planner sends `vc1` and `wmv3` video to the software path. Patent position as far as known (point 8, web, reported, not a legal opinion): about 94.7 % of the VC-1 pool's patents had expired by July 2025, some remain, the pool's terms run to 2027; which patents remain and in which countries [don't know]; Apple's licence does not cover our decoder. WMV 9 files are in ASF, an old container that still needs `extended` (Pro outside Matroska in the app). Not tried: interlaced VC-1, WMV 9 files, speed on a phone.

### 3.3 H.264 Hi10P (owner question, 2026-10-24)

**Decision (2026-10-24): the owner dropped Hi10P from scope. The engine ships no software H.264 decoder, so none of the AVC-pool questions below apply to v1; the notes stay for reference if the decision is revisited.**

- Hi10P is the High 10 profile of H.264/AVC, so it belongs to the same Via LA AVC patent pool as all H.264 decoding. It is not a separate patent family.
- Expiry: one secondary source puts the last major US patent (US 7826532) at about 2027-11-29, with other patents running into the 2030s depending on the country. [web] The owner mentioned 2040; I found nothing supporting that (it may be a mix-up with H.266/VVC). Source needed. Either way the patents are in force today.
- Apple does not decode it for us: hardware decode of Hi10P on Apple Silicon is unconfirmed, Infuse users report software fallback on M-series Macs, and VLC dropped 10-bit H.264 on macOS in 2018. [web] So Hi10P means our own software decoder, which is where our exposure starts. Plain 8-bit H.264 decoded by AVPlayer stays under Apple's licence.
- **Measured 2026-11-12, contradicting the line above, on this Mac (M1 Max, macOS 27.2):** a real H.264 High 10 (`yuv420p10le`, 1280x720) episode, 3 s copied unchanged into MP4, is decoded by Apple: `AVAssetReader` decoded 74 of 74 frames with no error; a `VTDecompressionSession` that **requires the hardware decoder** opens (status 0) and the default session reports `UsingHardwareAcceleratedVideoDecoder` = true; `AVPlayer` (muted) is ready and shows 40 new frames in 2 s. [know, for this Mac] Not known: iPhone, iPad and Vision Pro chips (the simulators use the Mac's decoder, so they prove nothing), H.264 High 4:2:2 and 4:4:4, and whether AVPlayer accepts High 10 inside the engine's HLS stream (only a plain MP4 file was tried). The developer FFmpeg in `build/tools` cannot test this: it is built without `h264_videotoolbox` hwaccel (`CONFIG_H264_VIDEOTOOLBOX_HWACCEL 0`), so it falls back to software silently.
- Via LA's published AVC terms list the first 100,000 units per year at $0.00; older material shows $0.20 per unit above that, $0.10 above 5 million units, and an enterprise cap of $9.75M through 2025. [web] Not confirmed: whether this applies to a free App Store app or an SDK, how units are counted, or the cap after 2025.
- Action: ask Via LA for written terms for a software player app and for an SDK, then decide D-E8 / PlayerApp D-12. Until then Hi10P stays in the `extended` profile, off by default.

### 3.4 Anime and fansub files

| Layer | What anime releases use | Where it lands in our plan |
|---|---|---|
| Containers | MKV (dominant), MP4 (simulcast rips), older AVI/Xvid, OGM, RMVB, FLV, TS/M2TS captures | MKV/MP4/TS free; AVI, OGM, RMVB, FLV in `extended` (natural Pro formats) |
| Video | H.264 8-bit (most), H.264 Hi10P (fansub standard for years), HEVC 8/10-bit, AV1, Xvid, MPEG-2 (DVD/TV), VC-1 | HEVC/H.264 8-bit by remux; AV1 on newer chips by hardware; Xvid, MPEG-2 by the software path; VC-1 off until cleared; Hi10P out of scope |
| Audio | AAC, FLAC (Blu-ray rips), Opus, AC-3/E-AC-3, DTS/TrueHD, Vorbis (old) | See §3.2; FLAC kept lossless via ALAC (ANM-5) |
| Subtitles | ASS/SSA with typesetting, karaoke and embedded fonts; SRT; PGS and VobSub from discs; "signs and songs" tracks | libass path (SUB-2, ANM-3) |
| Structure | OP/ED chapters, dual audio, variable frame rate, interlaced or telecined DVD sources, non-square pixels, **ordered chapters and linked segments** | ANM-2, ANM-4, ANM-7 |

Ordered chapters are the trap: FFmpeg's Matroska reader does not implement them (its feature request is still open) while mpv does, and the Matroska spec says players must play an ordered edition in its stored order. [web] We have to implement it ourselves. FFmpeg's deinterlacing filters such as `yadif` are GPL [know], so deinterlacing must use Apple frameworks or our own code.

## 4. Distribution options (all to be rehearsed in E-S5)

| Channel | Pros | Cons |
|---|---|---|
| Private Git repository containing `Package.swift` with local XCFramework zips | Xcode handles Git credentials well; simple versioning | Large binaries in Git (use releases or LFS); each customer needs repo access |
| `binaryTarget` with a URL on authenticated hosting | Small repo; clean releases | Community reports: `.netrc` auth, redirects and `Accept` headers are fragile; a 2024 report of a 401 on a signed XCFramework behind Artifactory. [web] |
| Swift package registry (own or hosted) | Native auth model and versioning | More infrastructure; less common. Not researched in depth |
| Zip download plus manual integration | Always works | Poor developer experience; against the "easy setup" goal |

Selling and access: a merchant of record (Paddle, Lemon Squeezy and similar) handles VAT and invoices; Stripe leaves tax to you. Access is granted by repo/registry credentials after purchase. [know] Not researched in depth.

## 5. Design notes

- **Layers:** private C bridge to the FFmpeg frameworks → `MediaCore` (probe, `ByteSource`, packets) → `MediaEngine` (sessions, remux server, software player, `PlaybackController`) → `MediaSubtitles` → optional SwiftUI/UIKit/AppKit views. Only the top layers are public.
- **Profiles as data:** `profiles/*.json` drive both the FFmpeg configure line and the license report, so what we ship and what we say we ship cannot drift.
- **Remux details to prove:** fragmented MP4 over HLS, codec tags (`hvc1`, `dvh1`), Dolby Vision config boxes, on-demand segments built from the index, alternate audio and subtitle renditions so the system menus show every track.
- **Software path:** FFmpeg demux/decode, VideoToolbox where possible, `AVSampleBufferDisplayLayer` for video, `AVSampleBufferAudioRenderer` with a render synchronizer for audio; PiP through the sample-buffer content source (reported to be fragile on macOS). [web]
- **Build host gaps:** Xcode 27.1 and clang are present; `meson`, `ninja`, `cmake`, Rust and `gpg` are not. `nasm` is not needed on arm64. macOS 27 is Apple-silicon only, so no x86_64 slices. [SDK] [know] Verify FFmpeg archives by SHA-256 since `gpg` is absent.
- **Security:** limit FFmpeg's enabled protocols so a crafted container cannot make it read other files or open URLs.

## 6. visionOS

SDK `xros27.0` and `xrsimulator27.0` are installed; the visionOS 27.0 simulator runtime (7.5 GB, with an Apple Vision Pro simulator) was installed on 2026-10-24, leaving about 37 GB of disk free. [SDK] Because nobody has a headset, visionOS stays simulator-verified; the README must say so until a tester runs the device script.

## 7. Risks

1. AirPlay of a remuxed MKV may need a LAN-reachable server or may only work as mirroring (E-S4).
2. AVPlayer is strict about HLS/fMP4; HDR and Dolby Vision signaling may take iteration (E-S3).
3. Patent exposure in the software codecs and DTS/TrueHD (profiles, lawyer).
4. Private SwiftPM delivery may force a different channel than first intended (E-S5).
5. Rust Tier 3 targets for visionOS (E-S7).
6. Ongoing cost: FFmpeg security releases need a rebuild-and-ship process (PRF-6).

## 8. Sources

- [FFmpeg legal page](https://ffmpeg.org/legal.html) · [FFmpeg downloads](https://ffmpeg.org/download.html)
- [SwiftPM binary target authentication discussions](https://forums.swift.org/t/spm-support-basic-auth-for-non-git-binary-dependency-hosts/37878?page=3) · [private GitHub release assets](https://forums.swift.org/t/swiftpm-binary-dependency-in-private-github-release/52514)
- [Rust visionOS target support](https://doc.rust-lang.org/rustc/platform-support/apple-visionos.html)
- [AetherEngine](https://github.com/superuser404notfound/AetherEngine) · [MPVKit](https://github.com/mpvkit/MPVKit) · [Emby thread on remuxing MKV to fMP4 HLS](https://emby.media/community/topic/142147-atmos-playback-now-works-with-mkv-files)
- [Fluendo on commercial FFmpeg codec licensing](https://fluendo.com/fluendo-ffmpeg-enabler) (vendor view)
- [VideoLAN legal page](https://www.videolan.org/legal.html) · [VLC and codec patents (Streaming Media)](https://www.streamingmedia.com/Articles/News/Online-Video-News/New-VLC-Player-Release-Incorporates-HEVC-and-VC9-Playback-93354.aspx) · [VideoLAN forum on commercial use](https://forum.videolan.org/viewtopic.php?p=540748)
- [MPEG-2 patent expiry (TechRepublic)](https://www.techrepublic.com/article/mpeg-2-patent-expiration-opens-door-for-royalty-free-use/) · [E-AC-3 patents (Phoronix)](https://www.phoronix.com/news/Dolby-Digital-Plus-E-AC3-2026) · [Dolby Vision licensing discussion (Emby forum)](https://emby.media/community/topic/133256-whether-emby-is-forever-dolby-licensed)
- Hi10P and anime: [Via LA AVC/H.264 program](https://www.via-la.com/licensing-programs/avc-h-264/) · [Via LA AVC briefing (2022)](https://via-la.com/wp-content/uploads/2025/09/avcweb.pdf) · [video codec patent expiry](https://braindetox.kr/en/posts/video_codec_patent_expiry.html) · [Infuse Hi10P on Apple Silicon](https://community.firecore.com/t/add-h-264-hi10p-hardware-decoding-support-on-macos/58028) · [VLC dropping 10-bit H.264 on macOS](https://mailman.videolan.org/pipermail/vlc-commits/2018-May/049780.html) · [FFmpeg ordered-chapters ticket](https://fftrac-bg.ffmpeg.org/ticket/3123) · [Matroska chapters spec](https://www.matroska.org/technical/specs/chapters/index.html)
- Local probes: `swift package --version`, `xcodebuild -showsdks`, `simctl list runtimes`, Homebrew formula metadata.

## 9. E0 findings (2026-10-24)

- **Build:** FFmpeg 9.0.2 (SHA-256 and signature verified against the release key `FCF9 86EA 15E6 E293 A564 4F10 B432 2F04 D676 58D8`) builds for all five arm64 slices in about 30 s each; a clean `build-all.sh` takes 2 min 21 s. Core framework is 2.7-2.8 MB per slice and links only system libraries (AudioToolbox, CoreFoundation, libz, libbz2).
- **Single framework works:** the static libraries are force-loaded into one dynamic `FFmpegLGPL.framework`, exporting only `av*`/`swr*` (983 symbols). Public headers are copied with their `#include "libavutil/..."` lines rewritten to `<FFmpegLGPL/libavutil/...>`, which makes the Clang module import cleanly (checked with `-Werror=incomplete-umbrella`).
- **Probing needs no decoders:** with no H.264, HEVC, AC-3 or AAC decoder compiled in, `avformat_find_stream_info` still returns codecs, languages, titles, chapters and duration (parsers do the work). Pixel format and bit depth stay unspecified, so PRB-2 (bit depth, HDR) must come from our own parsing of SPS/VPS/sequence headers or from Matroska colour elements (E1).
- **Traits are additive only.** They switch Swift code at compile time (verified for four combinations) but cannot replace the core binary with a bigger one. Optional codec profiles therefore need the plug-in packaging in D-E11.
- **Pitfalls hit:** (1) FFmpeg's configure needs `--host-cc` with the macOS SDK when the toolchain clang is invoked by path; (2) `lavfi` is an input device (`--enable-indev`), and fixture generation needs the `wrapped_avframe` decoder and `ffmetadata` demuxer; (3) `grep -q` in a `pipefail` pipeline reports false failures (SIGPIPE), so scripts avoid it; (4) SwiftPM's default trait is called `default`; (5) simulator test runs read fixtures from the host filesystem through `#filePath`, which works for iOS, iPad, Duo and visionOS simulators.
- **Developer tools without Homebrew:** `scripts/build-host-tools.sh` builds `ffmpeg`/`ffprobe` from the same pinned source, using Apple's VideoToolbox and AudioToolbox encoders to make H.264/HEVC/AAC fixtures. No GPL encoder and no Homebrew ffmpeg are needed.

## 10. E1 findings (2026-10-24)

- **Probing without decoders works well.** Codec, resolution, frame rate, languages, titles, dispositions, chapters, attachments and colour tags come from FFmpeg's demuxers and parsers. Profile, level and bit depth for H.264, HEVC and AV1 come from our own reader of the `avcC`, `hvcC` and `av1C` configuration records (`Internal/Extradata.swift`), because no decoder is compiled in. Results match the committed `ffprobe` output for all five fixtures.
- **Channel layouts need a fallback.** Without a decoder, mono and stereo AAC arrive with an unspecified channel order; the probe substitutes the standard layout for the channel count so it reads "mono"/"stereo" like ffprobe.
- **Language tags need a table.** Foundation understands ISO 639-2/T codes (`deu`, `fra`, `zho`) but not the bibliographic ones many files still carry (`ger`, `fre`, `chi`), and it treats `und` oddly. `Internal/Languages.swift` maps the 20 bibliographic codes and drops `und/mul/zxx/qaa-qtz`.
- **HDR10 is detected from the Matroska colour element** (PQ transfer). Hardware encoders can drop these tags (VideoToolbox did), which the fixture script works around with a stream-copy pass. Dolby Vision is read from the configuration record when present, but no fixture exists yet; HDR10+ lives in the bitstream and is not detected.
- **Attachments appear in two shapes.** Fonts are attachment streams; images such as `cover.jpg` surface as attached-picture video streams. Both are reported as attachments, never as tracks.
- **Blocking I/O stays off Swift's thread pool.** FFmpeg's reads are synchronous, so probing runs on a GCD thread, with a cancellation flag the read callback polls and `ByteSource.cancelPendingReads()` for in-flight network requests. Cancelling a probe finishes in well under 500 ms in tests.
- **HTTP testing without a network.** A `URLProtocol` stub serves ranges, injects 503s and delays, so retries, caching, missing range support and cancellation are tested deterministically on macOS and all simulators.
- **Open for E2:** security-scoped URLs and iCloud placeholders need a device run; whether AVPlayer accepts FLAC and Opus in fragmented MP4 directly (the plan currently transcodes them); VP9 stays "software, extended profile" until VideoToolbox support is tested; AV1 hardware detection uses `VTIsHardwareDecodeSupported` (simulators may report differently from devices).

## 11. E2 findings (2026-10-24)

- **Design that works:** video-only HLS playlist plus one audio-only playlist per track (alternate renditions), fragmented MP4 segments cut at video keyframes from the Matroska index, served from a loopback server. The init segment comes from FFmpeg's MP4 muxer; media fragments (`moof`/`mdat`) are written by our own Swift code so any segment can be built alone and in any order with exact `tfdt` values.
- **Verified by AVFoundation itself:** the assembled fragmented MP4 decodes frame-exact (video) and full-length (audio) through `AVAssetReader`; AVPlayer plays, seeks and finishes through HLS for H.264, HEVC and HLG.
- **HEVC must be tagged `hvc1`** (FFmpeg defaults to `hev1`); we set the tag in the init segment.
- **No edit list.** FFmpeg wrote an `elst` with a 2 ms empty edit; AVFoundation applied it, shifted the timeline by about 42 ms and produced one extra frame. `use_editlist=0` fixes it; our fragments already carry exact timestamps.
- **Priming packets.** AAC/AC-3 streams start with packets at negative timestamps (about -44 ms). They must be kept (decoder warm-up, A/V alignment), so the whole presentation is shifted by the largest negative start (one global shift for all tracks) and the first window rewinds by reopening the file.
- **Durations from dts deltas.** Matroska timestamps are rounded to milliseconds individually; summing rounded per-frame durations would drift by tens of milliseconds per segment, dts deltas do not.
- **HDR10 over HLS is unresolved.** See PROGRESS.md. Facts: PQ is rejected by AVPlayer's HLS path, including FFmpeg's own HLS output; HLG and 10-bit SDR play; the same PQ stream plays as a local fMP4. Hypotheses to test with real HDR10 rips: SEI mastering/CLL metadata in the bitstream, 4K/level, display state.
- **Swift/SDK facts:** `AVPlayerItem` is main-actor isolated (so `makePlayerItem()` is `@MainActor`); several AVAssetReader and AVPlayerItemVideoOutput calls are deprecated in the 27 SDK.

## 12. E2.4 findings: audio transcoding (2026-10-24)

- **Lossless ALAC is the only transcode target.** AAC's encoder delay would put priming samples at the start of every independently encoded segment. ALAC has none, so each segment is decoded and encoded from scratch and the pieces join sample-exactly (tested).
- **Use FFmpeg's native ALAC encoder, not AudioToolbox's `alac_at`.** `alac_at` pads a short final frame with silence (3,456 extra samples in a 3-second test), which would stretch every segment, and rejected the 24-bit setup. The native encoder writes the short frame as is. ALAC is open (Apple released it under Apache-2.0 with a patent grant); the core profile now includes the `alac` encoder (framework size unchanged at 2.7-2.8 MB).
- **Stateless codecs only, for now.** FLAC and PCM decode from any packet; Opus and Vorbis keep state and need pre-roll (read the end of the previous segment) before their segments can be transcoded cleanly.
- **Lazy by design.** Window building keeps the source audio packets and transcodes a track only when the player requests it, so unselected tracks cost nothing.
- **AVFoundation's audio menu shows the language name** (from `LANGUAGE`), not our `NAME`; same-language tracks will look identical in the system menu.

## 13. E2.4b findings: Opus and Vorbis, and the lazy Matroska index (2026-10-24)

- **Opus and Vorbis decoders keep state, so a segment cannot be decoded cold.** The first frames after a cold start differ from the same frames in a continuous decode (overlap-add and prediction history are missing). The fix is decoder pre-roll: the window builder starts reading at the last video keyframe at or before `segment start - pre-roll`, hands the audio packets that precede the segment to the decoder, and discards the frames they produce. The output then starts at the first decoded frame that belongs to the segment.
- **Pre-roll lengths found by measurement** (`AudioTranscodeTests.prerollSegments`, comparing a segment against the same stretch of a whole-file transcode): Vorbis is sample-exact with 0.2 s (0 of 528,384 samples differ). Opus needs more: with 0.2 s some samples still differed, 0.5 s leaves 274 of 576,000 samples different, worst 256 in the 32-bit domain (about -138 dBFS, residual decoder-state noise, inaudible). The cold case (no pre-roll) differs clearly, which the test also asserts, so the test would notice if pre-roll silently stopped working. Constants: `AudioTranscoder.prerollSeconds` (opus 0.5, vorbis 0.2, everything else 0).
- **Opus carries codec delay in the container.** Matroska stores a `CodecDelay` and per-block discard padding; FFmpeg exposes them as `AV_PKT_DATA_SKIP_SAMPLES` side data on the packet. `MediaPacket.skipStart/skipEnd` carry it to the decoder, which trims the 80 ms pre-skip at the start of the file and the end padding. The pre-roll start also needs `pkt_timebase` set on the decoder so timestamps survive.
- **Where a transcoded segment starts.** Taken from the first decoded frame's pts, not from the packet pts: for Opus the packet pts is before the trimmed audio. Segment audio and video then stay aligned to within one audio frame (tested by `startsAreAligned` with a 0.12 s bound that covers video reorder delay plus the longest audio frame).
- **Matroska Cues are loaded lazily.** After `avformat_open_input` and `find_stream_info` the index at the end of the file is usually not read yet, so `av_index_search`-style keyframe lists contained only the first cluster: a 14-second file produced one segment and seeks went to the start. Fix: `PacketReader.keyframeTimestamps(stream:loadingIndexUpTo:)` first performs a seek to the end of the duration, which forces FFmpeg to read the Cues, then lists the index. `RemuxSession.looksComplete(keyframes:duration:)` sanity-checks the result (the first keyframe is within 10 s of the start and no gap, including the one to the end of the file, is longer than 60 s), and files that fail it (missing or broken Cues) fall back to a packet scan. Tests: `KeyframeIndexTests`.
- **Not yet covered:** multichannel (5.1/7.1) Opus and Vorbis (channel mapping families other than 0/1 are untested), Opus at 44.1 kHz source rates (FFmpeg decodes at 48 kHz), Vorbis with changing block sizes across the file start.

## 14. E2.5 findings: hardening, B-frames and memory (2026-10-24)

- **B-frame video did not open at all, and no fixture noticed.** Matroska stores presentation times only. FFmpeg derives decode times from them once it has seen `delay` packets (and again after every seek), so the first reordered frames arrive without one; our fallback `dts = pts` then produced a sequence that goes backwards, and the MP4 muxer refused it ("mp4 write failed: Invalid argument"). All fixtures were encoded without B-frames; the benchmark file (a generated 3-hour H.264 High file with `-bf 2`) found it. Fix: `ReorderModel` (`Remux/DecodeTimestamps.swift`) restores decode times from the presentation times of one run of packets: `dts[i] = sorted pts[i - delay]`, the first `delay` packets one frame earlier each. `delay` is the larger of what the run shows and the decoder's declared `video_delay`, measured once on the first GOP at open; every segment window is repaired with the same model. Windows built apart join to within 1 ms. The global timestamp shift now includes the negative lead of those first decode times. Tests: `DecodeTimestampTests` (single B, pyramid, invariants, joins, ties), fixture `fixture-bframes.mkv` (decodes frame-exact in AVFoundation, every presentation time preserved to 2 ms, plays/seeks/finishes in AVPlayer).
- **Memory: appending to a growing `Data` keeps the abandoned blocks.** Building a fragment by appending 300 packets to a `Data` reallocated the buffer again and again; macOS did not give the old large blocks back, so the process footprint (what jetsam counts on iOS) grew by about one segment per segment built: 464 MB after playing through a 281 MB file, with the cache holding only 36 MB. `malloc_zone_pressure_relief` did not help. Fix: size the output once (`ByteWriter(capacity:)`). Same file: 129 MB growth including the cache; the 3-hour file: 65 MB. A regression test builds 20 MB fragments 30 times and fails on the old code (574 MB added). The segment cache budget also dropped from 128 MB to 48 MB.
- **Measurements** (Apple M1 Max, 32 GB, macOS 27.0.1, local SSD; Swift code built in debug configuration by `swift test`, FFmpeg at -O2; `BenchmarkTests`):

  | | 3 h, 526 MB, 320x180, B-frames, AAC + FLAC (1365 segments) | 3 min, 281 MB, 1080p 13 Mbps, B-frames, AC-3 5.1 (24 segments) |
  |---|---|---|
  | probe / open session (index + plan) | 16 ms / 4 ms | 17 ms / 3 ms |
  | first requests (playlists, init, first segments) | 26 ms | 6 ms |
  | AVPlayer: time until playing | 464 ms | 541 ms |
  | AVPlayer: seek until playing again (median of 8, tolerance zero) | 242 ms | 393 ms |
  | build one video segment (median of 12 random seeks) | 2.7 ms | 4.6 ms |
  | build one transcoded FLAC segment | 17 ms | n/a |
  | sequential pass, all streams, per segment (mean / max) | 19.5 / 31 ms | 4.1 / 8.5 ms |
  | worst gap or overlap between neighbouring segments | 1.0 ms | 0.0 ms |
  | audio start minus video start, first 100 vs last 100 segments | -0.2 ms drift | 0.8 ms drift |
  | memory growth over a full pass (peak footprint) | 65 MB (73 MB) | 129 MB (137 MB) |

  Caveats: synthetic test pattern content, a fast Mac, not a phone. Segment memory scales with bitrate (a segment is 6 s of video): at 13 Mbps the peak is 137 MB, at UHD remux bitrates (60-100 Mbps) one segment alone is 45-75 MB and the peak would exceed the 150 MB target. Planned fix: cut segments by size as well as by time (the Matroska Cues carry byte positions), and release packets while the fragment is written. Real numbers on an iPhone need the owner's device.
- **Damaged files.** `DamagedFileTests` mutate four fixtures deterministically (756 files per run: 49 truncations, 60 header-area corruptions, 40 random flips, 40 zeroed/0xFF ranges each) and fetch every playlist and segment; nothing crashes or hangs, and at least half of the randomly damaged files still produce segments. Found and fixed on the way: a byte source that fails after the file was opened looked like a short file, because demuxers turn a failed read into end of file; `PacketReader.next()` now checks the I/O failure first and reports it. A truncated download (60% of the bytes) plays in AVPlayer up to the last complete data and stops without an error; its duration is the header's, because finding the true end would mean reading the whole file (idea: compare the Segment size declared in the header with the file length).
- **Sanitizers.** The full suite is clean under AddressSanitizer, ThreadSanitizer and UBSan. Those instrument Swift only, and the damaged-file corpus is only useful if FFmpeg's demuxers are checked too, so `scripts/check-sanitized.sh` builds an AddressSanitizer-instrumented macOS FFmpeg (`FFMPEG_SANITIZE=address`, separate `build/FFmpegLGPL-address.xcframework`, selected by `MEDIAENGINE_SANITIZED_FFMPEG=1` in `Package.swift`) and runs everything against it: clean (the framework has 42 `__asan_*` imports and is 11 MB instead of 2.9 MB). This is a mutation corpus on tiny files, not coverage-guided fuzzing; a libFuzzer harness on the demux wrapper is the next step if more assurance is wanted.
- **Timing and process-wide measurements need the process to themselves.** Tests that measure probe speed, cancellation latency, memory, descriptors or idle CPU failed intermittently once the suite grew, because other tests ran at the same time. They now live in `ExclusiveTests`, which runs only with `MEDIAENGINE_EXCLUSIVE=1` (a separate pass in `scripts/verify.sh`); the functional parts stay in the normal run. Reproducing a flake: run the suite in a loop with logs (`swift test > log`) and search for the failure marker; grepping for "recorded an issue" missed some failures.
- **Idle and leaks.** 100 open/close cycles add under 30 MB and no descriptors; an open idle session used under 50 ms of CPU in 2 s; sessions are freed after `close()` (weak-reference tests, no retain cycle between session, item and server).

## 15. Byte-bounded segments and mmap-backed fragments (2026-10-25)

- **Problem.** Segments were cut by time only (about 6 s), so their size followed the bitrate: with 44 Mbps 4K video one segment is 40 MB and a full pass peaked at 312 MB of footprint (target 150 MB); the first segment alone took 2.4 s to build before AVPlayer started playing.
- **Size-aware cutting** (`SegmentPlan.make(keyframes:positions:duration:target:maxSegmentBytes:averageBytesPerSecond:)`, cap 24 MB). Two rules, both cutting only at keyframes: (1) the target duration shrinks to `cap / average bytes per second` (file size over duration, never below 1 s), which works for every file whatever its index looks like; (2) when the index gives byte positions (Matroska Cues carry cluster positions, the scan fallback reads packet positions), a keyframe is also a cut if keeping the next GOP would push the segment past the cap, which catches bursts above the average. A single GOP above the cap is never split, so the cap is a soft limit. Low-bitrate files keep their 6-second segments (test `ordinaryBitrate`); the cap also shortens the first segment, and with it the time to first playback.
- **The allocator, again.** With the cap the 44 Mbps file still peaked at 168 MB, flat from the first segment on, so not a leak but retained heap: `malloc` keeps freed blocks of several megabytes and the footprint keeps them. Finished fragments are now written into `mmap`ed pages (`Remux/BigBuffer.swift`, used for outputs of 512 KB and up), which go back to the system the moment the last `Data` slice is released. Same file: 101 MB peak growth and 70 MB after `close()`. Tests: `fragmentsAreReturned` (fails with malloc-backed output: 0 of 52 MB came back), `BigBufferTests`.
- **Numbers** (M1 Max, synthetic test pattern, H.264 High with B-frames, AC-3 5.1; growth over a full sequential pass plus random seeks; AVPlayer playing means `currentTime` past 0.1 s):

  | file | before (time-only segments, malloc output) | time-only + mmap | cap + mmap (now) | AVPlayer playing, now |
  |---|---|---|---|---|
  | 1080p 13 Mbps, 281 MB, 3 min | 129 MB | n/a | 82 MB | 629 ms |
  | 4K 44 Mbps, 638 MB, 2 min | 304 MB | 142 MB | 101 MB | 558 ms (2437 ms before) |
  | 4K 66 Mbps, 718 MB, 90 s | n/a | 236 MB | 116 MB | 565 ms |

  Segments at 66 Mbps are one GOP (3 s, about 24 MB) long. A file with GOPs of several seconds at 100 Mbps would still exceed the target because a GOP is not split; real UHD remuxes usually have 1-2 s GOPs.
- **Making test files this fast.** `h264_videotoolbox -b:v 120M` stops at 44 Mbps on a 4K test pattern; `-q:v 90` gives 66 Mbps, `-q:v 100` switches to "High 4:4:4 Predictive" at level 6.0 (94 Mbps), which the planner correctly refuses (profile out of scope), a handy accidental check of that path.
- **Still open for RMX-7:** a phone; coverage-guided checks on bursty real files; releasing packets while a fragment is written would save another window's worth, but is not needed for the target.

## 16. Spike: HLS through `AVAssetResourceLoader` (RMX-9, 2026-10-25)

- **Question.** Can the remuxed HLS stream reach AVPlayer without a socket (a custom URL scheme served by an `AVAssetResourceLoaderDelegate`)? That would remove the loopback listener and might behave differently for AirPlay and Picture in Picture.
- **Experiment.** A delegate bridge answering content-information and byte-range requests from the same resources the loopback server serves (random scheme and 128-bit host; 7 requests for a two-track file), tried with UTI content types, MIME types and no content type, as a master playlist and as a single media playlist, with `isEntireLengthAvailableOnDemand` on and off.
- **Result: it does not work.** AVPlayer asks the delegate for everything, reads the playlists (duration 3.052 s is parsed) and takes the initialization segments, and then fails on the first media segment: `CoreMediaErrorDomain -12881`, and the item's error log says `custom url not redirect` for `video-0.m4s`. HLS media segments have to come from a real network URL; a custom-scheme loader may only answer them with a redirect. The content type made no difference.
- **Decision.** No `.resourceLoader` transport. The loopback server stays the only transport (hardening tested in `LoopbackServerTests`); a `.lanServer` variant is added only if the AirPlay spike (E-S4) shows that a device on the network needs to fetch segments itself. Serving a single progressive fragmented MP4 through the loader would avoid the restriction, but it needs the size of every fragment up front (the byte offsets live in the `sidx`/`mfra`), which means building the whole file first.
- **Kept as a tripwire.** The bridge now lives in the test target (`ResourceLoaderProbe`) and `AVPlayerEndToEndTests.resourceLoaderLimitation` expects the failure as a known issue. If a later SDK accepts media segments from a loader, that test starts failing, and the socket-free transport can be built.

## 17. E3 design note and the first two spikes (2026-10-25)

**Scope of E3** (gate for PlayerApp M0): SUB-1..5, RMX-4, RMX-8, AUD-1, ANM-2, ANM-4 and the track names in the system menu. Proposed order, each step shippable and tested on its own:

| Step | What | Notes |
|---|---|---|
| E3.1 | Text subtitles (SubRip, ASS/SSA, WebVTT) as WebVTT renditions | **Started: spike S1 passed and is in the tree** (below). Still to do: read cues per window instead of the whole file, long-cue look-back, `\an`/`\pos` as cue settings, SSA v4 events. |
| E3.2 | Chapters and Now Playing metadata (RMX-8, ANM-4) | Chapters via `AVPlayerItem.navigationMarkerGroups` (`AVNavigationMarkersGroup` of timed metadata groups); title and cover attachment via `externalMetadata`; chapter titles and types exposed in the API. Needs a spike on the 27 SDK. |
| E3.3 | Track choices API and selection (RMX-3) | `PlaybackSession` lists audio and subtitle choices (title, language, flags) and selects one on an item; see S2. |
| E3.4 | External files (SUB-3, SUB-4, SUB-5, AUD-1) | External SRT/ASS/VTT go through the same cue pipeline; encoding detection (UTF-8/16, Windows-125x, ISO-8859-x, KOI8, GBK/Big5, Shift-JIS/EUC) with a fixture set; external audio as one more rendition from a second reader with a sync offset. |
| E3.5 | Full ASS and bitmap subtitles on the overlay path (SUB-2, ANM-3, E-S8) | libass with CoreText fonts, FreeType, HarfBuzz, FriBidi, embedded fonts; PGS/DVB/VobSub bitmaps. **New third-party components: the owner is asked before anything is fetched** (licenses to confirm: libass ISC, FreeType FTL, HarfBuzz MIT, FriBidi LGPL-2.1). |
| E3.6 | Ordered chapters and linked segments (ANM-2) | A virtual timeline over ranges of several files; touches `RemuxSession` (multiple sources). Largest item; may move behind PlayerApp M0 if the owner agrees. |

**Spike S1: text subtitles as WebVTT in HLS. Passed.**
- Matroska delivers SubRip blocks as plain text with the block's time and duration, and ASS blocks as `ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text`. No FFmpeg subtitle decoder is needed for either: `SubtitleText` takes the text, keeps `<i>`, `<b>`, `<u>` (SubRip tags, and `\i1`/`\b1`/`\u1` switches in ASS), drops everything else (`\pos`, `\fad`, karaoke `\k`, vector drawings `\p1`), maps `\N` to a line break and `\h` to a no-break space, and escapes `&`, `<`, `>`.
- The master playlist gets one `EXT-X-MEDIA:TYPE=SUBTITLES` entry per track (`DEFAULT` from the source flag, `FORCED` from the forced flag, `CHARACTERISTICS` for hearing-impaired tracks) and `SUBTITLES="subs"` on the variant; each track has a playlist with the video's segment boundaries and one `.vtt` per segment (`X-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000`, times shifted like the audio and video, cues that cross a boundary repeated in both segments).
- AVPlayer lists the track as "English" and delivers the cues (`AVPlayerItemLegibleOutput`) for the item time that equals their time in the file (0.2 s and 1.6 s, within 0.15 s): subtitles are in step with the video.
- The ASS fixture shows a forced "Signs and Songs" track as "English Forced" next to "English": the forced flag is enough to tell those two apart in the system menu.
- OS 27 adds machine-translated options to the subtitle menu for the viewer's other languages ("Russian (Russia) Translated"). They have no title metadata, which is how to tell them from ours.
- Today the cues are read from the whole file at the first request (one pass over the subtitle packets only; the reader skips other streams before copying them). Fine for the spike, too slow for a 5 GB file on a phone; E3.1 reads subtitle blocks window by window (Matroska stores them in the cluster of their start time) with a look-back for long cues.

**Spike S2: telling same-language tracks apart. Result: the system menu cannot.**

| Playlist attribute for a second English track | System menu (`displayName`) | `commonMetadata` title |
|---|---|---|
| only `NAME="English commentary"` | "English" (same as the first) | "English commentary" |
| `LANGUAGE="en-US"` and `"en-GB"` | "English (US)" / "English (UK)" | the names |
| `CHARACTERISTICS="public.accessibility.describes-video"` | "English AD" (misleading for a commentary) | the name |
| no `LANGUAGE` / `und` | "Unknown" / "Unknown language" | the name |
| `LANGUAGE="en-x-commentary"` | "English" | the name |

The menu of `AVPlayerViewController` is built from `displayName`, which comes from the language and a few characteristics, never from `NAME`; the name is available to code in `AVMediaSelectionOption.commonMetadata` (title). So the engine cannot fix the system menu without lying about languages or accessibility roles. Decision: keep honest tags; add a track choices API (E3.3) that lists title, language and flags and selects the matching `AVMediaSelectionOption` by its title; the app shows its own picker when two tracks share a language. AVPlayer also applies media selection criteria on its own (in the anime fixture it picks the English dub over the file's default Japanese track and the forced English subtitles); the choices API needs to turn that off (`appliesMediaSelectionCriteriaAutomatically`) or set criteria for per-series preferences.

## 18. E3.1 findings: subtitle cues per window and placement (2026-10-25)

- **Cues come from the windows that are built anyway.** A window reads every stream in its time range, so the subtitle packets that start there are recorded as a side effect (`RemuxSession.record(subtitle:)`, a set per track, so cues seen twice by overlapping windows are kept once). A request for subtitle segment N makes sure the windows that can hold its cues have been read: those from 15 s before the segment up to the next window (a block can sit just behind its keyframe); a request for segment 0 reads windows 0 and 1 and nothing else (`readsOnlyNearbyWindows`). The video and audio of those windows are cached for the player's next requests, so subtitles cost almost no extra I/O. This replaced the whole-file pass of the spike.
- **Long cues.** A cue shown in a segment is repeated in every segment it overlaps, and it is found as long as it started within the look-back of 15 s. The new fixture `fixture-subs-long.mkv` (14 s, three segments, an 11-second cue, cues across both boundaries and one that starts 50 ms before a boundary) checks every segment on a fresh session in any order (`spanning`, `orderDoesNotMatter`); the tests fail with a look-back of 0. A cue longer than the look-back that started before it would be missing from a late segment; real files rarely have those, and the constant is one line.
- **Placement.** ASS alignment (`\an1`..`\an9`, or the event's style in the track header) and `\pos(x,y)` (as a percentage of the script's `PlayResX/Y`, from the codec header) become WebVTT cue settings: `line:17%,start position:50%,center align:center` and so on; the usual bottom centre needs none. AVPlayer honours them: the "SIGN: Station" cue of the anime fixture arrives with `CMWritingDirectionOrthogonalLinePositionPercentage = 17` and text position 50, an unpositioned line with 100 (`subtitlePlacement`). Rotation, fades, colours, karaoke timing and drawings are still dropped.
- **Not done in E3.1:** WebVTT settings carried in Matroska block additions, tx3g/mov_text from MP4 sources (those files play natively), forced and hearing-impaired flags on real files, SSA v4 (non-plus) header layouts beyond the usual `Format:` line.

## 19. E3.2 findings: chapters, cover art and Now Playing (2026-10-25)

- **The system player cannot be given chapters on iOS, macOS or visionOS.** `AVPlayerItem.navigationMarkerGroups` and `AVNavigationMarkersGroup` exist for tvOS only (the compiler does not find them for macOS or the iOS 27 and visionOS simulators); AVKit shows chapters it reads itself from QuickTime/MP4 chapter tracks. Matroska chapters are therefore handed to the app: `MediaInfo.chapters` with a new `Chapter.kind` (`opening`, `ending`, `intro`, `recap`, `preview`, `credits`, `content`) and `isSkippable`, so a host can draw its own markers and offer "Skip Opening" (on iOS 16 and later `AVPlayerViewController` has contextual actions for that). The kind is a guess from the title with whole-title patterns only ("OP", "Opening 2", "NCED", "Ending Theme", "Recap", "Next Episode Preview", Japanese and Russian equivalents), so a film's "Opening Scene" or "Edge of Tomorrow" stays content (`ChapterTests`).
- **Title and cover for Now Playing work on iOS and visionOS, with a trap.** `AVPlayerItem.externalMetadata` is added by AVKit, and it does not exist on macOS. In a process that has not loaded AVKit the property compiles and then crashes at run time ("unrecognized selector"; the unit-test process is such a process, an app with `AVPlayerViewController` is not). The engine now loads the framework through `Bundle(for: AVPlayerViewController.self).load()` and checks `responds(to:)` before setting the title (the tag, else the file name) and the cover picture (the attachment named `cover*`, else the first picture). Verified on the iPhone simulator (`PlayerItemMetadataTests.item`); what the lock screen shows is a `[device]` check.
- **Attachments are readable.** `MediaSource.data(of:)` returns the bytes of a font or cover picture (fonts from the codec extradata, cover pictures from the attached packet; 32 MB limit); it is needed for artwork now and for the libass fonts in E3.5 (`AttachmentTests`: byte-identical to the sources).
- **Open:** a system-UI chapter list for MKV is not possible with public API on these platforms (a possible route is an HLS or MP4 chapter track, untested); chapter thumbnails; ordered chapters (ANM-2, E3.6).

## 20. E3.3 findings: track choices and selection (2026-10-25)

- **Names must be unique, so they are.** HLS wants unique `NAME`s within a group, and matching a choice to the player's option goes by name, so `ServedTracks.titles` makes them unique among the tracks of a kind: the track's own title, else its language name, else "Audio 3"; repeats become "Main", "Main (2)". The playlists and the API use the same function, and the same `ServedTracks` list decides what is offered at all (so a DTS track behind the licensed module is neither a rendition nor a choice).
- **API.** `PlaybackSession.audioChoices`, `subtitleChoices` (`TrackChoice`: id, kind, unique title, language, codec, default/forced/hearing-impaired/commentary flags), `select(_:on:)`, `deselectSubtitles(on:)`, `selectedChoice(of:on:)` and `apply(_:to:)` with `TrackPreferences` ("Japanese audio, English subtitles", "signs and songs only", no subtitles, prefer hearing-impaired). The player option is found by the title in its `commonMetadata`; the machine-translated options the system adds have no title and are never matched.
- **Verified against AVPlayer.** In `fixture-multi.mkv` (two English tracks, a commentary, a duplicate title, SDH and forced subtitles) every audio and subtitle choice can be selected and read back, the two tracks both called "Main" are different tracks, playback goes on after switching, subtitles can be turned off, and preferences select audio and subtitles together. The system menu still shows only "English" twice; a host that wants names builds its own picker from the choices.
- **Preference rules** (`TrackPreferences.pick`, pure and tested): audio takes the first preferred language that exists (region ignored, commentary skipped), else the default track; subtitles `.full` take a dialogue track in a preferred language (plain over hearing-impaired unless asked), `.forcedOnly` takes a forced track in the chosen audio's or a preferred language, `.off` none; with no preferred language the file's default subtitle is used.
- **Not covered:** files AVFoundation plays itself (MP4): `select` falls back to the option at the choice's position when the names do not match and the counts agree, untested for lack of a multi-track MP4 fixture; automatic selection by the player is overridden only when the host calls `apply` or `select`.

## 21. E3.4 findings: external subtitle and audio files (2026-10-25)

- **Foundation's encoding detection is not good enough, so the engine has its own.** `NSString.stringEncoding(for:)` got 19 of 21 cases of the corpus right (it read KOI8-R and KOI8-U as ISO 8859-5) and varies by OS version. `TextEncodingDetector` is deterministic: byte order mark, UTF-16 without one (a zero next to ASCII), strict UTF-8, then every legacy candidate decoded strictly (no replacement characters) and scored by how much the text looks like writing: letters of one script, nothing from the box-drawing or symbol blocks, Cyrillic and Greek case patterns (a wrong KOI8/1251 guess flips lower and upper case; ISO 8859-5 shows Serbian letters), everyday Chinese characters or kanji (GBK and Big5 and Shift JIS and EUC-JP decode each other's bytes into rare characters), common Hangul syllables, and for Latin text the share of accented letters (a Cyrillic text read as Latin-1 is nearly all accents) and a unigram fit of those letters to western, Central European or Turkish languages (Spanish read as Windows-1250 looks fine letter by letter; its `ñ` and `¿` are what decide). On 23 language and encoding pairs (Russian, Ukrainian, simplified and traditional Chinese, Japanese, Korean, French, German, Spanish, Polish, Czech in the encodings they really come in) all 23 are read right, and so are the first six lines of each alone (`EncodingTests`). The corpus is in `Tests/MediaEngineTests/Corpus/`.
- **Files.** `SubtitleTrack` reads SubRip, WebVTT and ASS/SSA (content first, extension second), hints for language and `forced`/`SDH` come from the end of the file name (`Movie.2020.ru.forced.srt`; only a trailing code, a common three-letter code, an English language name or a tag like `pt-BR`, so "The.Movie.srt" has none), a delay shifts the cues, and the cues join the same pipeline as embedded tracks (WebVTT with `\an`/`\pos` placement). Added with `PlaybackSession.add(_:)` before the first item; they appear in `subtitleChoices` after the embedded ones (`isExternal`, unique names) and need no reading of the video. The ASS scripts of the anime fixture, read as files, give the same text and placement as the embedded tracks.
- **External audio.** `AudioTrack` opens an audio file with its own reader and serves it as one more HLS audio rendition (ids from 20,000), passed through (AAC, AC-3) or converted to lossless ALAC (FLAC, Opus, Vorbis) exactly like the video's own tracks, placed on the video's timeline by a delay. Verified by decoding the repackaged files in AVFoundation (a 700 Hz tone stays 700 Hz and 3 s long for every format) and by switching to them in AVPlayer.
- **A rendition that does not cover the video must say so.** Audio that is shorter than the video, or starts late, leaves segments without samples; AVPlayer then never starts (or stops where the audio starts), with no error. Empty fragments do not help; marking the segments the file does not reach with `#EXT-X-GAP` (HLS version 8) does: playback runs through, in the middle of a segment, over a late start, and over a file that sits in the second of three segments. Audio never moves the video: a negative delay cuts the part of the file that would come before the start.
- **A cache bug the first external track exposed.** The window builder of the main file stored an empty fragment for every output it had no packets for, including the external ones, and those empty fragments were then served from the cache. Windows now skip outputs that have their own reader.
- **Raw AAC (`.aac`, ADTS) has no timestamps without a decoder.** With no AAC decoder in the core profile FFmpeg numbers neither the packets nor their durations, and after a seek it invents timestamps. `PacketReader` now numbers such frames itself from the ADTS header (1024 samples per raw data block), strips the headers, writes the AudioSpecificConfig, sample rate and channels into the stream's codec parameters (the MP4 muxer needs them), and seeks by a byte index built by one pass over the file (`rawAACAcrossSegments`: no frame lost or doubled across a segment boundary).
- **Not covered:** `.eac3`, `.mp3`, `.dts` (DTS needs the licensed module) as external files, an external track shorter or longer than the video by more than a few seconds on a real film, the software path (AUD-1 asks for both), and what the system menu shows for an external track beyond its name.


## 22. E3.6 findings: ordered chapters and linked segments (2026-10-25)

- **FFmpeg exposes none of it, so the engine reads the EBML itself.** `Matroska/EBML.swift` (a small, bounds-checked reader: identifiers, sizes, unknown sizes, strict limits) and `Matroska/MatroskaChapters.swift` find the Info element (`SegmentUID`, 0x73A4) and the Chapters element through the first 64 children of the Segment and the SeekHead, never read past the first Cluster, and return every edition with its atoms (`ChapterTimeStart/End`, `ChapterSegmentUID`, `ChapterSegmentEditionUID`, flags, display strings). A damaged file gives `nil` or fewer editions, never a crash (`EBMLTests`, a 756-style mutation fuzz of the reader).
- **What counts as a play list** (`OrderedChapters.make`): the default edition (else the first) when it has `EditionFlagOrdered`; atoms that are disabled or have no end are skipped; an atom that names this file's own `SegmentUID` plays this file; an edition that only plays the whole file from 0 is not a play list. The result is a list of `Piece`s (segment or this file, range in the source, offset on the play list's timeline) with the total duration. `OrderedChapters.available(_:)` drops the pieces whose file is not there and closes the timeline up, so "the rest plays" is a computed fact, not a special case.
- **The timeline is one more packet source.** `PacketSource` (`PacketReader` and `TimelineReader`) is all `RemuxSession` needs, so segmenting, B-frame repair, audio transcoding, subtitles and playlists did not change. `TimelineReader` reads the parts in order, seeks the source of the part that holds the requested time, moves every timestamp by `offset - start`, starts a video part at its first keyframe at or after its start, ends it at the end time, and maps each wanted stream of another file to the matching stream of the main file (same codec; video: same size and codec configuration; audio: same sample rate and channels; language breaks ties). A frame belongs to the part it starts in: a frame that began before the part's start is dropped (the first part keeps one that straddles zero), a frame that began before its end is kept whole. Packets are byte-identical to those of the source files with only the timestamps changed (`TimelineReaderTests.packetsMatchSources`, which also pins the 150 frames of 6 s and every keyframe), seeking to any time reads exactly the tail of a straight read, and `rewind` repeats it.
- **Quirk found by the test:** Matroska audio of a cluster that starts at a keyframe begins at the keyframe, but the frame before it, which straddles the cut, sits in the previous cluster. Seeking therefore never delivers it, and an earlier version of the reader depended on that by accident; the ownership rule above makes it explicit and the test model the same.
- **A crash the trait runs found, in my own parser.** The first full `scripts/verify.sh` passed on macOS and then died in the package-traits step with "failed to allocate 304881095562188 bytes", about one run in two and only sometimes in the default run (the damaged-file fuzz flips bytes in the Info element, so a `SegmentUID` could claim a size of terabytes, and `EBMLReader.bytes(at:count:)` allocated whatever it was told). Every probe of a Matroska file reads these elements, so a damaged file could have crashed an app. Fix: reads are capped at 1 MiB and refused up front when they reach past the end of the source; `EBMLTests.hugeSizes` builds a file with an element claiming 2^52 bytes in both the Info and a chapter atom and fails with the same fatal error on the old code. A second crash of the same class turned up on 2026-10-26 in the all-traits run: a damaged `SeekPosition` was converted with `Int64(value)` (traps above 2^63) and added to the segment start, and `children` added element sizes without overflow checks. It showed up in one run in four because the fuzz test used the system random generator; fuzz tests now use a seeded generator (`SplitMix64`), the parser converts with `Int64(exactly:)` and adds with `addingReportingOverflow`, and `EBMLTests.hugeNumbers` reproduces the trap on the old code. Lesson: any length that comes from a file is checked against the source before it is used to allocate, and the trait runs, which repeat the whole suite, are worth reading when they fail even once.
- **Files are found by identifier, never by name.** `PlaybackSession.locateSegments(in:)` opens each `.mkv/.mka/.webm/.mks` in a folder, reads only its Info element, and keeps those whose `SegmentUID` a chapter names (`PlayListSessionTests.folder`: a renamed copy is found, a different file and a non-media `.mkv` are not). The folder's security scope stays open until `close()`, so the app only needs to ask the viewer for the folder once. `link(_:to:)` takes any `MediaSource` (a network share, a downloaded part). Both must run before the first item exists.
- **Reporting.** `missingSegments` lists the identifiers the play list needs and has not been given; their parts are left out and `playList`, `chapters` and `duration` describe what really plays (4 s instead of 6 s in the fixtures). `incompatibleSegments` lists files that were given but cannot be joined because their video is configured differently; known after the first `makePlayerItem()`, which builds the timeline without them. Nothing is skipped silently: the host decides whether to ask for the file or to play on.
- **AVPlayer.** The 6 s timeline of three parts from two files plays, seeks across the joins (to 1.5, 4.5, 0.3 and 2.6 s) and finishes; with the opening missing, the other two parts play as a 4 s film (`PlayListPlaybackTests`). Audio that a linked file lacks becomes an `EXT-X-GAP` run in that rendition, like late external audio (E3.4).
- **Not covered, and what to do about it:**
  - A linked file whose video has different codec configuration (new SPS/PPS, other size) is left out. Real releases sometimes encode the opening separately; to play those the playlist needs `EXT-X-DISCONTINUITY` and a new `EXT-X-MAP` per part (a different init segment); untested because it needs AVPlayer's reaction on real files. The fixtures only have identical configurations.
  - A part that starts in the middle of a GOP starts at the next keyframe, so its video is up to one GOP late while its audio is on time. Releases made with `mkvmerge` cut at keyframes, which is what the fixtures do.
  - Hard linking through `PrevUID/NextUID` without ordered chapters, `ChapterSegmentEditionUID` (the other file's default edition is used), `ChapterSkipType`-style codec-level chapter commands, and nested chapter atoms (only the top level plays) are not implemented.
  - The folder scope on iOS (a picked folder, security-scoped URLs) is covered by code and a macOS temporary-folder test, not by an iOS document-picker run (`[device]`).
  - The software path (E4) has to use `TimelineReader` as well; it is written against `PacketSource` for that reason.

## 23. E3.5 findings: full ASS and picture subtitles on the overlay path (2026-10-25)

The owner approved the four new components on 2026-10-25 (libass ISC, FreeType under the FreeType License, HarfBuzz MIT, FriBidi LGPL-2.1).

**Build.**
- Pins in `third_party/sources.lock`: libass 0.17.5 and FreeType 2.14.3 (both with the publisher's signature, checked against the primary key fingerprint: `5EE63F2A…` for libass (made by a subkey; the script reports the primary key), `E3067470…` for FreeType; the keys come from keys.openpgp.org and keyserver.ubuntu.com), HarfBuzz 14.6.0 and FriBidi 1.0.16 (they publish no signatures: SHA-256 only, checked against the release pages). The newest releases (FreeType 2.15.0 of 12 October, HarfBuzz 15.0.0 of 22 October, FriBidi 1.0.17) were left for later: nothing needs them and they are weeks old at best.
- `scripts/build-subtitle-libs.sh <slice>` builds static libraries out of tree for all five slices (FreeType and FriBidi and libass with their `configure`, HarfBuzz with CMake; no zlib, bzip2, PNG, Brotli, Fontconfig, libunibreak, assembly or CoreText shaping; libass with the CoreText font provider). `scripts/package-subtitle-xcframework.sh` links them into one dynamic `LibASS.framework` (2.0 MB per slice, `build/LibASS.xcframework` 10 MB), which exports only the 219 `ass_*` symbols and links only system frameworks (CoreText, CoreFoundation, CoreGraphics, libc++, libiconv). `scripts/check-licenses.sh` now checks that (exports, linked libraries, no GPL strings, the four licence texts inside) next to the FFmpeg checks; `scripts/check-public-api.sh` keeps libass types out of the public API.
- Trap found: building with `-fvisibility=hidden` made the export list match nothing (an empty framework that still linked). The framework's own export list is the only thing that hides symbols.
- Trap found: libass's message callback takes a C `va_list`; Swift can name that type only where the closure is passed straight to the imported function, not in a `@convention(c)` variable, and the argument arrives optional.
- Not done: libunibreak (better line breaking for CJK in very long lines; GPL-free zlib licence, can be added later), assembly (needs nasm; libass falls back to C, fast enough for subtitles), `ass_set_pixel_aspect` for non-square pixels (the host passes the displayed size as the frame size and libass derives the aspect from the storage size, which is the video's coded size), colour matrix conversion (`YCbCr Matrix` of the script is not applied; colours are used as written, which is what players do for BT.709 video with `None`).

**API** (`SubtitleRenderer.swift`, `PlaybackSession+Overlay.swift`, all documented):
- `PlaybackSession.overlayChoices`: ASS/SSA tracks (embedded, and external `.ass` files) and picture tracks (`TrackChoice.isBitmap`), with the same titles as `subtitleChoices`. `makeSubtitleRenderer(for:)` returns a `SubtitleRenderer`; `frame(at: playerTime, size: videoRectInPixels)` returns `SubtitleFrame`: `images` (one `CGImage` per picture with its frame rect, origin top left), `changed` (false when nothing needs redrawing), `size`. `prepare(at:)` waits for the blocks around a time; `close()` frees libass.
- ASS draws as **one picture over the union** of everything libass drew in the frame (premultiplied RGBA, sRGB), made in Swift from libass's alpha masks. A sign at the top and a line at the bottom make a tall, mostly transparent picture: simple to draw, wasteful at 4K. If that ever shows in profiles, split by rows into a few pictures.
- **Windowed loading.** `OverlayEventLoader` seeks the file (by the video's index) and reads only the subtitle stream and one cheap marker stream (audio, else video: `PacketSource.limit(to:)` sets the demuxer to skip the others), 15 s back to 45 s ahead of the requested time; the next window starts when 12 s remain. Reading is on a background queue; `frame(at:)` never waits. A play list reads through `TimelineReader` with just that track, so each part's subtitles land at the part's place (`PlayListOverlayTests`: three parts from two files; one part missing).
- **Duplicates.** libass drops a block whose ReadOrder it has seen. ReadOrder restarts at 0 in every file of a play list, so the third part's block was thrown away. The engine now turns that check off and drops blocks it has already given libass by content (start, duration, bytes).
- Picture subtitles: `BitmapBackend` decodes with FFmpeg's decoders (each window is a fresh run; PGS display sets are epoch starts in real files, so jumping straight to one works) into `CGImage`s with their rectangles in the decoder's frame size, scaled to the frame the host gives; a display ends at its own end time, at an empty display (PGS "clear") or at the next one.
- Fonts: attachments of the video file are given to libass first (also for external `.ass` files); everything else comes from the system through CoreText, which also supplies the fallback for CJK, Indic and other scripts.

**Fixtures made for this** (all generated, nothing third-party): `Fixtures/src/BlockFont.ttf` (`scripts/make-block-font.py`: a 3.6 KB TrueType font in which every letter is a plain rectangle of known size, so a test can tell the attached font from a system one and measure what libass drew), `fixture-ass-fx.mkv` (karaoke line, system-font line, the font attached), `fixture-bitmap.mkv` (the same red box twice as PGS, VobSub and DVB; `scripts/make-bitmap-subs.py` writes the PGS and VobSub files by hand, the host `ffmpeg` gained the `sup`, `vobsub` and `mpegps` demuxers, the three decoders and the `dvdsub` and `dvbsub` encoders for it), and subtitle tracks in the ordered-chapter fixtures. Gotcha: `ffmpeg -i x.sup` moves the first display to time 0 unless `-copyts` is given.

**Verified** (`ASSRenderTests` 17, `SubtitleRendererTests`, `BitmapSubtitleTests`, `GoldenFrameTests` 8, a leak test in `ExclusiveTests`): attached fonts win over system fonts, libass names its CoreText provider and the pinned library versions in its log, every effect in ANM-3 is measured on pixels and eight frames match recorded pictures (the pictures were looked at before recording; they are in `Tests/MediaEngineTests/Golden`), 60 create/draw/close cycles of ASS and of picture renderers leak nothing.

**Not covered / open:** real files (an anime release with heavy typesetting, a 4K PGS rip) for timing and memory (the loader and the union picture are the places to look); PGS display sets that depend on an earlier epoch start more than 15 s back (rare); bitmap-only tracks in DVD-style `.idx/.sub` files outside a container; drawing over HDR video (colour management is the host's); `[device]` fonts on iOS 27 and the speed of heavy scripts on a phone.

## 24. E4.1: the extended profile, variant binaries (D-E11) and legacy containers (2026-10-26)

**Decision D-E11 (made by the assistant from the evidence below; the owner can overrule):** optional codec profiles are **variant binaries with the same module name**, not plug-ins and not traits.
- Why not traits: SwiftPM traits are additive and switch Swift code; they cannot replace a binary (E-S2). Why not plug-in frameworks: FFmpeg registers decoders and demuxers from tables compiled into one `libavcodec`/`libavformat`; a second framework cannot add entries to another's tables without patching FFmpeg.
- What was built: `scripts/build-ffmpeg.sh <slice> core extended` makes a second set of static libraries (`build/install/<slice>-core+extended`), `scripts/package-xcframework.sh core+extended` links them into a framework that is again called `FFmpegLGPL` and imports as `FFmpegLGPL`, so no Swift code differs, in `build/FFmpegLGPL-extended.xcframework`. `Package.swift` picks the binary with `MEDIAENGINE_PROFILE=extended` (default: core). A release does the same with two products or two manifests; DST-2 (E-S5) decides how they are delivered.
- `MediaEngine.availableProfiles` is no longer a constant: it asks the linked FFmpeg (the `mpeg4` and `vp9` decoders and the RealMedia demuxer mean `.extended`, `dca` and `truehd` mean `.licensedAudio`), so whatever binary an app links reports itself truthfully. The app decides by `requiredProfile` what to allow (Pro), the package never knows about purchases.
- Sizes (macOS slice): core 2.9 MB, extended 5.2 MB, `LibASS` 2.1 MB: within BLD-6 (extended plus subtitles under 20 MB). `scripts/check-licenses.sh` checks both variants (LGPL string, no GPL or nonfree flags, only `av*`/`swr*` exported, system libraries only); `scripts/build-all.sh` builds both; `scripts/verify.sh` builds and tests the extended variant on macOS (`.build-extended`).

**What the extended profile holds** (`profiles/extended.json`, statuses in its `codecStatus` for the LIC-6 document): the RealMedia demuxer; decoders for MPEG-1/2/4 video, MS MPEG-4 v1-3, WMV1/2, H.263 family and Sorenson Spark (FLV1), VP6, RealVideo 1-4, VP8, VP9, Theora, and audio WMA, MP2, MS and IMA ADPCM, RealAudio Cook/1.0/2.0. VC-1 stays off. Statuses: royalty-free (VP8, VP9, Theora), expired (MPEG-1/2, H.263; MPEG-4 Part 2 reported expired from 2026-07 by a single source), needs review (MS MPEG-4, WMV, WMA, VP6, RealVideo, RealAudio).

**Container policy.** The core binary already demuxes AVI, FLV, ASF and Ogg (container work needs no codec licence, strategy point 3), and probes them. The **plan** nevertheless says these containers need the extended module (`requiredProfile == .extended`; in a core build the path is `.unsupported` with `needsCodecProfile`), and so does Ogg with a video track (OGM, Ogg Theora): ANM-8 calls them the Pro formats, and the host gates by `requiredProfile`. An AVI with H.264 and AAC is planned as `.remux` once the module is present. RealMedia is only demuxed by the extended binary; a core build says "RealMedia files need the extended module" (`LegacyContainer`).

**Findings.**
- **Raw demuxers misread containers they cannot open.** A RealMedia file in a build without the RealMedia demuxer was reported as a raw AC-3 audio file (FFmpeg's AC-3 demuxer found the audio inside). The magic bytes (AVI, FLV, RealMedia, ASF) are therefore checked before FFmpeg is asked, and only for formats the build has no demuxer for.
- **FLV audio parameters in the tag header are fiction.** FLV tags always say 44.1 kHz stereo for AAC; the real values are in the AudioSpecificConfig. With no AAC decoder compiled in, the engine reported the fiction until the Prober learned to read the configuration (FLV only).
- **MPEG program streams need the `mpegvideo` demuxer to be probed.** Without it FFmpeg's probe of the video elementary stream picks the MP3 demuxer and reports the video as audio. It is in core now (ES demuxers carry no licence either).
- Flash video picture size lives in the video bitstream, so a build without the `flv` decoder cannot report it; `GroundTruthTests` compares FLV only in the extended build.
- Our host `ffmpeg` could not make any of these files until it gained their encoders and muxers (`mpeg4`, `flv`, `rv20`, `wmv2`, `mpeg2video`, AVI/FLV/RM/ASF/MPEG muxers); no tool writes OGM, so `scripts/make-ogm.py` writes one from the frames of the Xvid AVI (layout from `oggparseogm.c`); RMVB's RV40 has no encoder anywhere in FFmpeg, so the RealMedia fixture holds RealVideo 2.0 (same demuxer, RV30/RV40 decoding is untested).

**Annex B video, ADTS audio and files that do not start at zero (found by playing an AVI with H.264).** The first AVPlayer test of an AVI with H.264 and AAC failed at once (CoreMedia -19602), and so would every MPEG-TS file: the plan said `.remux`, but nothing ever converted these streams. Three things were missing, all in `PacketReader` (so Matroska-only code paths are untouched):
- **H.264/HEVC in Annex B form** (start codes, parameter sets inside the stream; MPEG-TS, AVI, raw streams) is converted to length-prefixed NAL units, access-unit delimiters and in-band parameter sets are dropped, and the parameter sets found in the first packets become the stream's decoder configuration, which FFmpeg's MP4 muxer turns into `avcC`/`hvcC` for the init segment (`AnnexB.swift`). A stream counts as Annex B when it has no configuration record (those start with version byte 1).
- **AAC in MPEG-TS** carries ADTS headers and no configuration: the header is cut off and the AudioSpecificConfig, sample rate and channels are made from it. FFmpeg's parser overwrites the sample rate and channels with "unknown" as packets are read, so `parameters(_:)` puts them back whenever asked. The Prober reads the first ADTS frame the same way (the core build has no AAC decoder to do it).
- **Timelines that do not start at zero** (an MPEG-TS recording starts at 1.4 s; any Matroska cut from a longer file may too): the plan assumed zero, so segments and data disagreed and the second seek stalled. The reader now takes `format.start_time` off every timestamp, adds it back in seeks and takes it off the keyframe list (negative leads, such as B-frame delay or AAC priming, are still the session's `mediaShift`).
Result: `fixture-ts` (H.264 + AAC in MPEG-TS, a core container) and `fixture-avi-h264` play, seek and finish in AVPlayer (`AVPlayerEndToEndTests`, `LegacyContainerPlaybackTests`) and decode in AVFoundation (`RemuxTests`).

**Verified:** `ExtendedProfileTests` (container kind, codecs, plan and required profile of seven legacy fixtures in both builds; RealMedia refused in core; in the extended build the Xvid, FLV, RealVideo 2, WMV2, MPEG-2 and OGM fixtures decode 70-76 frames of 640 x 360 with a non-blank picture; the core build contains none of these decoders), `PlaybackPlannerTests` (every legacy codec and container, Ogg audio stays in core), ground truth for 23 fixtures.

**Not covered:** decoding RealVideo 3/4, VP6, VP8, VP9 and AV1 (no encoder here; E4.3), audio decoding of WMA, RealAudio and ADPCM, the software player itself (E4.2: frames to the screen, A/V sync), and what AVPlayer does with an AVI that has B-frames and no timestamps (the AVI fixture has none), HEVC in Annex B (converted by the same code, no fixture), a stream whose parameter sets change mid-file (the first ones are kept).

## 25. E4.2: the software player, the controller protocol and the video view (2026-10-26)

**Design.** For video Apple cannot decode (the extended profile) the engine draws the pictures itself and lets AVPlayer play the sound:
- **Pictures:** `SoftwareVideoPipeline` reads the video stream with its own `PacketReader` (only that stream: `limit(to:)`), decodes with FFmpeg (`SoftwareVideoDecoder`, frame and slice threads), converts each frame to a bi-planar `CVPixelBuffer` with colour primaries, transfer function, matrix and pixel aspect attached (`PixelBufferConverter`: 8-bit 4:2:0/4:2:2/4:4:4, JPEG full range, 10-bit as P010, grey), and hands it to an `AVSampleBufferDisplayLayer`. Frames that arrive more than 120 ms late are dropped and counted. In the macOS 27 SDK the callback API of the renderer is deprecated: the pipeline attaches the layer's renderer to an `AVSampleBufferRenderSynchronizer` with `sampleBufferReceiver(adding:)` and feeds it from one detached task with `enqueue(_:) async` (it suspends when the layer is full); the synchronizer is the clock.
- **Sound:** the engine's own HLS stream without video, played by an `AVPlayer` (`PlaybackSession.makeAudioItem()`): passthrough for AAC, AC-3, E-AC-3 and ALAC, lossless conversion for FLAC, PCM, MP3 (since 2026-12-30), Opus, Vorbis, and now MPEG audio layer II and MS/IMA ADPCM (new in the extended build; `LegacyAudioTests`: segment by segment sample-exact). A file without playable sound plays on the host clock alone.
- **Sync:** both start at the same host time (`AVPlayer.setRate(_:time:atHostTime:)` and the synchronizer's `setRate(_:time:atHostTime:)`); every 100 ms the picture is moved to the sound if they differ by more than 60 ms, held while the sound buffers, and left alone once the sound has ended. Measured in the tests: the sound is within 120 ms of the picture for every format (the test bound; the correction threshold is 60 ms).
- **`PlaybackController`** (`@MainActor`, `Observable`): `state`, `error`, `currentTime`, `duration`, `rate`, `play/pause/setRate/seek`, `timeUpdates` (an `AsyncStream`), audio and subtitle choices with `select`, `subtitleFrame(size:)` for what the engine draws, `close()`. `AVPlayerController` (native and remuxed files; exposes the `AVPlayer` and a `videoLayer`) and `SoftwareController` (exposes `displayLayer` and `statistics`: decoded, displayed, dropped pictures) both conform; `PlaybackSession.makeController()` picks by the plan. `MediaVideoView` (SwiftUI) and `MediaVideoLayerHost` (UIKit and AppKit) show either one's picture, without controls.
- **Text subtitles in the overlay.** The software path has no system subtitles, so SubRip, WebVTT and Timed Text (embedded or from a file) now go through the same libass overlay as ASS: the cues become ASS events in a plain default style (`CueScript`); `overlayChoices` lists every text track, `SoftwareController.subtitleChoices` is that list.

**Findings.**
- MPEG audio layer II (the audio of MPEG-2 and many AVI/DVD files) was planned as passthrough, but AVPlayer rejects it in the engine's fragmented MP4 stream; it is converted now, which needs the extended build's decoder.
- Windows Media Audio and RealAudio frames reach across packets: a segment decoded from a warm-up of earlier packets comes out shifted against the whole conversion, so the segment-by-segment conversion cannot be used for them as it is. They are reported as unavailable in version 1 and their decoders are left out (Deferred after v1). WMV video does not have the problem and plays.
- The headless test setup works: an `AVSampleBufferDisplayLayer` that is in no window still consumes pictures at the synchronizer's pace, so the whole player is tested without a screen.

**Verified (macOS, extended build):** the six legacy video formats play from start to end through `SoftwareController` with their sound where they have one (Xvid with AC-3, Flash with AAC, MPEG-2 with MP2, RealVideo 2 with AC-3, OGM without sound), in step, reporting the end with at least 68 of 75 pictures shown; pause holds the time; a paused seek shows the picture at the target; a seek while playing goes on playing; double speed takes about half the time; SRT from a file is drawn at the right time; `AVPlayerController` follows the same protocol for MKV and MPEG-TS files.

**Not covered:** VideoToolbox hardware decoding in the software path (MPEG-2/4 are cheap to decode on the CPU), Picture in Picture and AirPlay of the software path (`[device]`: `AVPictureInPictureController` with a sample-buffer content source), frame pacing numbers on a phone, interlaced pictures (E4.4), HDR pictures (the buffers carry the colour attachments; nothing was looked at on an HDR display), and a play list (ordered chapters) in the software path.

## 26. E4.3: AV1 with dav1d, VP8 and VP9, and the conformance vectors (2026-10-26)

**What was built.**
- **dav1d 1.5.4** (VideoLAN, BSD-2-Clause), pinned in `third_party/sources.lock` with SHA-256 and the VideoLAN release signature (fingerprint `65F7C6B4206BD057A7EB73787180713BE58D1ADC`), built by `scripts/build-dav1d.sh` for the five slices (meson cross files written by the script, static, no tools, tests or examples). FFmpeg's `libdav1d` wrapper is enabled in the **extended** profile only (`--enable-libdav1d`, found through `PKG_CONFIG_LIBDIR` pointing at the slice's own dav1d, nothing else); `package-xcframework.sh` force-loads `libdav1d.a` into the extended `FFmpegLGPL` binary and puts the BSD licence text into `Resources/licenses/`. Everything stays behind the existing export list (`av*`/`swr*`), `check-licenses.sh` checks the licence text and that dav1d is linked. FFmpeg's own `av1` decoder is not enabled (it only drives hardware), so `avcodec_find_decoder(AV_CODEC_ID_AV1)` returns dav1d.
- The plan already sent AV1 to the software path when `VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)` is false (iPhone 15 and older, M1/M2 Macs); `MEDIAENGINE_DISABLE_HARDWARE_AV1=1` forces it on machines that have the decoder (the tests use it; handy to compare the two paths when a picture looks wrong). VP8 and VP9 were already planned as software decoding in the extended profile.
- `PixelBufferConverter` now accepts every planar little-endian YUV format of 8 to 16 bits (before: 8-bit 4:2:0/4:2:2/4:4:4 and 10-bit 4:2:0): 4:2:0, 4:2:2 and 4:4:4 are kept (10-bit variants `x420`, `x422`, `x444`), 4:4:0, 4:1:1 and 4:1:0 are widened, 12/14/16-bit samples are cut to 10 bits (the buffer formats stop there), grey gets neutral chroma, the colour range comes from the frame (`color_range`) and not only from `yuvj` formats. RGB (`gbrp`, VP9/AV1 profile 1 "RGB"), palettes and big-endian samples are refused instead of shown wrongly. The pixel buffer pool is dropped after four sizes (AV1 and VP9 streams can change size).

**Conformance vectors.** `scripts/fetch-conformance.sh` downloads 64 official streams with their per-frame MD5 files (VP8 comprehensive 001-018 and four more classes, 24 VP9 streams: quantizer extremes, sizes down to 8x8, bilinear, tiles, show-existing-frame, intra-only, large scaling, 4:2:2/4:4:0/4:4:4, 10 and 12 bit; 16 AV1 streams: quantizer, sizes, intra only, 10 bit, film grain 8 and 10 bit, spatial and temporal layers, frame size changes) from the libvpx and libaom test-data buckets into `build/conformance/` (18 MB, git-ignored, pinned by SHA-256 in `third_party/conformance.lock`) and remuxes the IVF ones to Matroska with the host tool (stream copy; the host tools got the `ivf` demuxer and `vp8` parser for it). `ConformanceTests.bitExact` decodes each stream with the engine's decoders (frame and slice threads, as the player runs them) and compares the MD5 of every picture, plane by plane without padding, 16-bit little endian above 8 bits, and its size with the reference file: **all 64 streams are bit-exact (about 0.5 s in total)**. The film-grain streams match, so dav1d's grain synthesis equals libaom's; for the layered stream (`svc-L2T1`) the output is the highest spatial layer, which is what `aomdec` writes too.

**Verified.** `ConformanceTests` (64 streams), `PixelBufferConverterTests` (12 YUV layouts incl. odd sizes, 3 grey depths, range handling, refused formats, size changes; runs in every build), `SoftwareControllerPlaybackTests.playsVectors` (VP8, VP9 4:2:0 and 4:4:4 8/10 bit, AV1 8 bit, 10 bit with film grain and the size-changing stream all play to the end with the expected number of pictures; the AV1 size change is seen on screen), `check-licenses.sh` for the extended variant (dav1d licence text inside the framework, still only `av*`/`swr*` exported, no non-system dependencies).

**Not covered.** Speed on a phone (SWD-3's 1080p24 VP9 target, `[device]`; dav1d is the fastest AV1 decoder there is, VP9 is FFmpeg's own, both threaded), colour on an HDR display, RGB-coded VP9/AV1, 4:4:4 and 4:2:2 pictures on screen (the buffers are made and tested; whether the display layer shows the `x422`/`x444` formats on every OS version was not looked at).

## 27. E4.4: interlaced pictures, pulldown and pixel aspect ratio (2026-10-26)

**Design.**
- **Deinterlacing is our own code** (`Deinterlacer`), because FFmpeg's good deinterlacers (`yadif`, `bwdif`, `kerndeint`) are GPL and Apple has no deinterlacer in the frameworks we may use (VideoToolbox's frame processors cover noise, motion blur and frame-rate conversion, not combing). It runs on the converted `CVPixelBuffer` (8-bit, or the 10-bit P010-style words), luma and the interleaved chroma plane alike: the field that was captured first (from the decoder's top-field-first flag) is kept line for line; each line of the other field is compared with the kept lines above and below it, and where it lies outside their range by more than 10 steps (of 255) it is a comb tooth of something that moved, so it is replaced by the average of the kept lines along the diagonal that fits best (edge-directed, three directions); where it agrees nothing moved and the line stays, so still pictures and progressive detail keep their full vertical resolution. A tooth also turns on its two horizontal neighbours (no flicker from pixel-wise decisions). Single rate: one clean picture per interlaced picture, frame pacing untouched. Worst case 1080 (every line combed) takes 5 ms per picture on this Mac in a release build (`swiftc -O` micro-benchmark, not kept as a test); not measured on a phone.
- **When:** `SoftwareController.deinterlacing`, default `.automatic` (pictures the decoder flags as interlaced, `AV_FRAME_FLAG_INTERLACED`), `.off` for a host that wants the raw pictures. Progressive pictures are never touched, flagged or not.
- **Pulldown.** Soft telecine (3:2 flags in MPEG-2) does not change what is decoded; FFmpeg folds `repeat_pict` into packet durations and timestamps, and where a file gives no duration the player now shows a picture for one frame period plus half a period for every repeated field (`SoftwareVideoDecoder.displayDuration`), so a film keeps its 24 fps rhythm. Hard telecine (the 3:2 pattern burnt into 29.97 interlaced frames) is cleaned like any interlaced picture; **inverse telecine** (recovering the 24 original frames) needs field matching across pictures and is deferred after v1 (the pictures stay watchable, with the usual 3:2 judder).
- **Pixel aspect ratio.** The aspect the container declares (Matroska display size, the AVI or MP4 header) is used first, then what the bitstream says; it is set on the pixel buffer (`kCVImageBufferPixelAspectRatioKey`), from which the format description of every sample carries it, so the display layer scales the picture to its display shape. The decoder takes it from the stream (`AVStream.sample_aspect_ratio`), not from the first frame, so a file whose bitstream says nothing still comes out right.

**Fixtures** (`scripts/make-fixtures.sh`; made with the `weave` filter, because the GPL-only `interlace` filter is not in our host tools): `fixture-interlaced-tff.mpg` and `fixture-interlaced-bff.mpg` (MPEG-2, 320x240, 1.5 s, two fields from 50 Hz source frames woven into each 25 Hz picture, flagged interlaced with their field order), `fixture-anamorphic.mkv` (MPEG-4 in Matroska, 360x288 with a 16:11 pixel aspect ratio).

**Verified.** `InterlaceTests`: on made-up pictures the kept lines are bit-identical and the combing of a moving block is gone for both field orders (comb measure at least three times lower), a still picture is left untouched, a diagonal edge is interpolated along the edge (90% of pixels), 10-bit and chroma work; on the two real files all 37 pictures are flagged with the right field order, the cleaned ones keep the first field's lines bit-identical to the raw decode and have measurably less combing; progressive Xvid is never touched; the anamorphic file's 16:11 reaches the pixel buffer and the format description; `displayDuration` for 0, 1, 2 repeated fields and with a duration from the file; `InterlacedPlaybackTests` plays the interlaced file to the end through `SoftwareController` (37 of 37 pictures shown).

**Not covered.** How the display looks on a real interlaced broadcast file (the fixtures are synthetic: a test pattern moving at 50 Hz), inverse telecine, motion-compensated deinterlacing at double rate (bob), the PAR on screen (the attachments and the format description are checked, the layer's own scaling is the system's), the cost on a phone, VC-1 interlaced (VC-1 stays off).

## 28. Files without a usable index: an index from the cluster headers, kept per file (2026-11-07)

**Finding (the app's owner, a 19.1 GB MKV on an SMB share of a home router).** Eiga showed its opening screen for over ten minutes. A stack
sample of the running app put it in `RemuxSession.scan`, and `nettop` showed 2.28 GB received at about 8 MB/s: the engine was reading the
whole file to find its keyframes, because the file's own index was judged unusable (which of the four reasons was not known: no duration in
the header, no Cues, a first keyframe after 10 s, a gap of more than a minute). Two code paths read a whole file before the first picture:
`RemuxSession.scan` (when the keyframe list looks incomplete or the duration is missing), and FFmpeg itself: `PacketReader.keyframeIndex`
seeks to the end to make FFmpeg load the Cues, and when a Matroska file has no Cues for the video track, FFmpeg 9.0.2's `matroska_read_seek`
(`matroskadec.c` 4518 to 4527) parses every cluster from its last index entry to the end of the file. Nothing was remembered, so every
opening repeated it. A smaller cost found on the way: `MatroskaChapters.read` (every probe of a Matroska file) listed up to 64 top-level
elements, which hops across the first clusters, each hop a whole chunk fetched over the network.

**Change.** (1) `MatroskaLayout` reads what the start of the file says (timestamp scale, duration, video track numbers, first cluster) and
whether its Cues list a video track; without that, the seek to the end is skipped. (2) `MatroskaClusterIndex` hops from cluster to cluster
by their sizes and reads only the start of each (its time and its first video block: SimpleBlock flags, or a BlockGroup without
ReferenceBlock), a window of 8 KB through the new `ByteSource.readSparse(at:into:)`, which `HTTPByteSource` and the app's SMB source answer
with a request for just those bytes, without caching a chunk or reading ahead. Keyframes that are not a cluster's first video block are not
found; segments are cut at the ones that are, where muxers start clusters. The duration, when the header has none, is the last cluster's
latest block plus one frame. The keyframes (cluster positions) go into FFmpeg's index (`av_add_index_entry`), so its seeks jump to a cluster.
(3) Clusters of unknown size (live recordings) cannot be hopped: the old read-through remains for them and for other containers, now with
progress. (4) `KeyframeIndexStore` keeps every list worked out this way in Caches (`MediaEngine/KeyframeIndexes`, a file per movie named by
its length and a hash of its first 64 KB, times and offsets only, 200 at most); every `PacketReader` of such a file adopts it, and the next
opening skips the work. (5) `PlaybackSession.observePreparation(_:)` reports the fraction done; `close()` stops it. (6) The chapter reader
stops at the first cluster. The log (subsystem `dev.mediaengine`, category `index`) says why an index was not used and how the new one was
made.

**Not verified.** Compiled only: no test written or run (the owner's rule), no file without Cues tried, the owner's file not seen. How long
the hop takes depends on the number of clusters and the round trip per request (about two small requests per cluster); a two-hour film has
roughly 1,000 to 3,000 clusters. Untested shapes: clusters that do not start with a video keyframe (the list then has gaps, and a gap over a
minute falls back to the read-through), several video tracks, BlockGroups with lacing, files whose Cues sit before the clusters.

**Second round (same day, the owner tried it on the 19.1 GB file from Xcode).** The log showed that the file has Cues that list the video, but
the engine rejected them for "a gap of more than 60 s" somewhere, and the hop did not help (the read-through began two milliseconds after
that log line; the hop was not logged then, so why it gave up is not known), so the whole file was read again. The rule itself was the
mistake: one gap threw away an index that covers nearly everything. **Change:** the file's own index (or a remembered one) is always
the base; `RemuxSession.gaps(in:duration:)` lists what it leaves out (a first keyframe after 10 s, keyframes more than a minute apart, the
part after the last keyframe when it is more than a minute before the end or the end is unknown), and `readGaps` reads only those stretches
(video packets only, each from its last known keyframe to the next one, through the demuxer's own seek), so the work is the size of the
gaps, at most the whole file as before. The hop now runs only when there are no Cues for the video, as a first list that the gap reading
completes (clusters that do not start with a keyframe no longer make it useless). What was read is kept even when the video really has such
gaps, so the next opening reads nothing. The log now gives the index's size, its longest gap and where, the number of gaps over a minute,
how many stretches and megabytes are read, and, for the hop, why it stopped (no first cluster, an element of unknown size, an unexpected
element) and how many clusters started with a video keyframe. Compiled only; not run on any file.

**Third round: play at once on a time grid (same day, the owner chose this after the second round still read the whole file).** The
log of the second round explained it: "19 keyframes from the file; not read as Matroska; longest gap 7072 s". FFmpeg finds no usable Cues
in the owner's file (the 19 are what the opening saw at the start and, through FFmpeg's `estimate_timings_from_pts`, at the end), and the
engine's own reader of the file's top level (`MatroskaLayout`) failed on it for a reason the log did not give, so the cluster headers were
never tried; with no index, the only stretch to read was the whole movie. The deeper limit: the HLS playlist must list every piece before
AVPlayer plays, and the pieces were cut at keyframes, so unknown keyframes had to be found first.
**Change.** Without a complete index the pieces lie on a fixed time grid made from the duration alone (`RemuxSession.gridStep`: six
seconds, shorter at high bitrates, never less than two of the first GOPs, at most 20 s), and nothing is read at opening. This fits what
`buildWindow` already did: a piece's video starts at the first keyframe at or after its start time and ends at the first keyframe at or
after its end, so neighbouring pieces meet at the same keyframe; audio is cut at the grid times exactly. A piece whose span holds no
keyframe of its own now has no video instead of a copy of the next piece's. The playlist states the grid durations, so a video piece can
be up to a GOP longer or shorter than its EXTINF (the fragments carry their true timestamps). Seeks: `PacketReader.seek` (Matroska) first
loads the Cues with a cheap seek to the start, then, when the index knows nothing within 20 s before the target, asks `MatroskaSeeker`
(which replaces the cluster-header index and `MatroskaLayout`) for a cluster: it guesses the byte position from the time, reads 1 MB pieces
there (`readSparse`) for the next cluster (its identifier, a known size, a Timestamp as first child, and a top-level element where its size
ends), narrows the guess, and steps forward by cluster sizes to the last cluster at or before the target; that cluster goes into the
demuxer's index as a seek point, FFmpeg reads from there and skips to the next keyframe. Clusters found are shared by every reader of the
file (the subtitle overlay's too). A file without a duration still reads from its last known keyframe to the end; play lists and files
without video and duration are read through as before (the second round had made audio-only files with a duration read through: fixed).
**Not verified:** compiled only, no test (the owner's word), nothing played. Unknowns: how AVPlayer treats video pieces whose length differs
from EXTINF by up to a GOP (believed tolerated, since the fragments' own timestamps place them); how many 1 MB reads a jump costs on the
owner's file (it depends on its cluster size: a guess lands on average half a cluster before the next one).

## 29. Loading over a network: pieces by link speed, fewer openings, remembered descriptions (2026-11-08)

**Measured first** (the app's owner, the 19.1 GB movie over SMB from a home router, system log of 2026-11-07 23:06): click to picture about
4.5 s: probe 1.2 s, files next to the movie and sync with a second opening 0.65 s, then 2.5 s for the first 6-second piece (about 17 MB at
the movie's 22 Mbps, read at about 8 MB/s; AVPlayer started after one whole piece). The log also showed that **the movie is an MPEG
transport stream (a Blu-ray `.m2ts`), not Matroska**: FFmpeg's `estimate_timings_from_pts` runs only for `mpeg` and `mpegts`, and its warning
was in the log; this is why the Matroska reader of the earlier rounds never applied. A transport stream has no index; FFmpeg seeks in it by
searching the file (`ff_seek_frame_binary` with `mpegts_get_dts`), which reads at many places unless its index brackets the target. A movie
with fonts showed ten openings of the file within 60 ms: one per attachment.

**Changes.** (1) `ByteSource.throughput` (default `nil`; `HTTPByteSource` and the app's SMB source measure it with `ThroughputMeter` over
fetches of 128 KB and more) and `RemuxSession.pieceTarget`: a piece lasts what loads in about a second at that speed, from 2 to 6 s; a
local file keeps 6 s. It is chosen once per opening (the playlist cannot change afterwards). (2) `FormatContext.open(quick:)`: every opening
after the probe sets `skip_estimate_duration_from_pts`, so it does not jump to the end of a transport stream again (the speech extractor
opens fully, it needs FFmpeg's duration). (3) `PacketReader` adds every video keyframe it reads from a transport or program stream to the
demuxer's index, so that the next piece's seek is bracketed and lands almost at once. (4) `AttachmentReader.read(_:[Attachment])`: all
fonts with one opening. (5) `ProbeStore`: the probe's result for a source that measures throughput (a network one) is kept in memory and
in Caches (`MediaEngine/Probes`, a few KB per file, 200 at most), used only by the same build (version and executable date) on a device
with the same capabilities; test runs neither read nor write it. (6) `HTTPByteSource` fetches four chunks at a time while reading straight
on (one after a jump). (7) The log (category `index`) gives the chosen piece length with the link and movie rates, and how long pieces took
to build: the first three, the first after a jump, and any over a second (`noteBuilt`).
**Not verified:** compiled only (engine and app for macOS, iOS, visionOS; the Mac app started); no test; nothing measured yet on the owner's
movie. Not done: starting AVPlayer without its stall check (`automaticallyWaitsToMinimizeStalling = false`): whether it resumes by itself
after running dry is not known here, and short pieces should make the wait small anyway.


## 30. Four movies over SMB: no picture, and stuck after jumps (2026-11-08)

The app's owner played four movies from an SMB server (Debug build of 13:46, process 6282): movie 1 played sound without a picture;
movie 2 stuck after a jump to a chapter, and no other chapter played; movie 3 took one jump, then stuck on the second; movie 4 jumped
freely. Read from the system log only (`/usr/bin/log show`, subsystems `dev.mediaengine`, `com.apple.coremedia`, the `AppleAVD` kernel
driver and `VTDecoderXPCService`). The files themselves were not available here.

**Movie 1 (MPEG-TS, H.264 1080p, AC-3, DTS, four PGS; no complete index, so time-grid pieces of 2 s).** VideoToolbox's summary when the
session closed: "decoded 20 dropped 513"; after the jump "decoded 0 dropped 453". The hardware decoder's kernel log names the reason:
frame 21 (the first after the first group of pictures, which lasts 0.834 s) fails with "SDATAEND", and the frames after it with
SLICEALIGN, CABACZWORD, RBSPSTOP, RBSPALIGN and PCMALIGN errors: the slice data does not parse. The first group decodes, every later
one does not, and after the jump nothing does. Cause: `AnnexB.convert` dropped every SPS and PPS inside the stream and kept only
those found at the start (in the init segment). **Confirmed in the file** (the owner mounted the share; movie 1 is
`Labyrinth.1986.BDRemux/BDMV/STREAM/00000.m2ts`, 26.7 GB; its PES packets of PID 0x1011 read with a small script): the stream reuses
PPS id 0 with different content again and again: at 0.834 s, the very frame where decoding failed, `pic_init_qp` goes from 26 to 3;
at 1.96 s weighted prediction is switched on; then QP 14, 13 and so on, and it switches back (the PPS of 0.834 s returns at 2.5 s).
Near 12:02 the PPS has QP 19 and 18, none of the start's. So every frame after the first group was parsed with the wrong PPS. **Fix:** parameter sets the decoder configuration holds are still dropped; a stream that brings
different ones keeps them in its samples from then on (`PacketReader.inBandSets`, logged once: "changes its parameter sets after the
start"). Behaviour of every other file is unchanged. Keeping all sets from the first change on (not only the differing ones) is
needed here, since the stream switches back to earlier PPS contents. **Verified on the file:** the engine's pieces 0 to 2 (0 to 6 s)
and 361 and 362 (12:02) decode in VideoToolbox through `AVAssetReader` without an error: 149 and 103 pictures, every one of them
(a temporary diagnostic test, removed afterwards). Not yet seen in AVPlayer itself; for HEVC in `hvc1` the same is untried.
The link was also about as fast as the movie (3.3 MB/s measured at opening against 4.4 MB/s average; pieces of 2 s took 1.5 to 1.9 s):
with that margin some waiting is to be expected whatever the engine does.

**Movies 2 and 3 (Matroska, Cues every 10.4 s, so pieces of 10.4 s of about 27 MB; link about twice the movie's rate).** Three things
together, each visible in the log:
1. *The player gives up on a piece after about its own length.* Every "-15628 CoreMediaErrorDomain ... retrying" falls in the same
   millisecond as AVPlayer cancelling its request for a piece (CFNetwork "-999 cancelled"), 10.4 s after it asked for that piece
   (movie 1: about 2 s). The meaning of -15628 is not documented that I know of; the timing is the evidence. So every piece must be
   ready within its own duration of being asked for, waits included.
2. *Requests waited behind builds.* All requests went through one serial queue, so a request for an audio fragment that was already
   built waited behind a video build of 5 to 28 s, and the jump's own piece waited for the read-ahead of a piece nobody wanted any more
   (movie 2: 5.8 s; movie 3: 2.5 s, then a 13.4 s build); the player gave up, asked again, and waited again.
3. *The cache threw away what the player still needed.* The budget is 48 MB; with 27 MB pieces, storing the next piece pushed out the
   previous piece's audio before the audio track had fetched it, so the whole 27 MB piece was read again from the server (pieces 313,
   314 and 316 of movie 2 were built two or three times each).
Movie 3 also has a text subtitle rendition; a subtitle request after a jump read every window from 15 s before to one after (up to
four windows over the network), without a line in the log, on the same queue. Whether the player asked for subtitles there is not in
the log. Movie 4 had pieces of 2.1 s from a dense index and none of this.

**Fixes (engine, `RemuxSession`):** built fragments live in their own locked cache (`FragmentCache`), so a request for one is answered
at once, even while the queue builds another piece; the eviction never drops the piece just built or the piece the player asked for
last, gives up pieces behind the player or far ahead first, then big video fragments, and keeps small audio fragments longest; a
read-ahead build stops as soon as a request waits for another piece that is not built (`GaveWay`, logged "read ahead stopped");
over a network a subtitle request reads only its own window (`scanSubtitles`), logged "for subtitles"; the opening logs how long each
step took ("Ready to play in ... ms"), since movie 2's player took 5.7 s to be ready and the log did not say where the time went.

**Not changed, and why:** the Cues-aligned pieces of 10.4 s stay (cutting them on a time grid would make every jump read from the cue
point before it, which costs more than the shorter piece saves, and the player's give-up time grows with the piece). A build the player
asked for is not stopped when the player jumps away, since the engine cannot tell whether the request is still open; the loopback
server could tell it (connection closed), which is the next step if jumps still wait. Pieces of a transport stream after a jump take a
binary search over the file (movie 1: 6.2 s for a 2 s piece), each probe reading whole 1 MB chunks from the SMB source; an own
interpolation seek for transport streams with small reads, like `MatroskaSeeker`, would shorten it. The SMB source fetches one 1 MB
chunk at a time on one connection; on a link with a long round trip, two to four requests in flight would raise the speed.
**Verified:** compiled (engine; the app for macOS, started for 7 s). No test run or written (the owner's rule), and none of the four
movies played again here.

## 31. VC-1 in the software player: a slow debug build, jumps that landed minutes early (2026-11-17)

Lost in Translation (`BDMV/STREAM/00010.m2ts` on the owner's share: VC-1 Advanced 1080p at 23.976, three DTS tracks, four PGS;
32 GB over 102 min, about 5.2 MB/s on average), played muted through the engine with a temporary program, macOS, debug build.
- **Decoding speed.** At normal priority the software player decoded about 16 pictures a second and showed 14 in 12 s (every later one
  late and dropped). A 5 s stack sample of the feeding thread: 90 % in `PixelBufferConverter.copyChroma` (2508 of 2795 samples), most of it
  in the generic range iterator of `for x in 0..<width` (a debug build does not specialise it), FFmpeg's VC-1 decoder a small part.
  FFmpeg 9.0.2's `vc1` decoder has no threading (`vc1dec.c` 1403: `AV_CODEC_CAP_DR1 | AV_CODEC_CAP_DELAY`), so it runs on one core. After
  the change (8-bit chroma through `vImageConvert_PlanarToChunky8`, the other per-sample loops as `while` loops with masking shifts,
  late pictures passed over before they are converted): 24 pictures a second, none dropped, the same build.
- **Jumps.** The byte-position jump of transport streams (`PacketReader.interpolatedSeek`, built the same morning) accepted any landing
  before the target: at 55 % of this file the average byte rate put it about two minutes early, and the picture reader read 2,830 video
  packets and the remuxer about as much for the sound (53 s over the share). It now closes in from both sides and lands 2 to 5 s before
  the target (at most 8 tries): 17 to 42 video packets, jumps of 2.1 to 3.1 s (Lost in Translation, The Neverending Story in Matroska),
  and 2.3 to 2.9 s in Labyrinth through AVPlayer. What is left of a jump is mostly the sound piece (1.7 to 2.2 s): the software path reads
  the file twice, once for the picture and once in the remuxer for the sound; at 5.2 MB/s that is more than the owner's router gives
  (3 to 8 MB/s). One reading for both would be the direct player (a plan of the app that was set aside; in the app's git, `docs/OWN_PLAYER.md`).
- **Clock during a jump.** `SoftwareController.tick` went on during a jump that waited for its sound; the sound rejoin of the same day
  took the paused sound player for one that stopped by itself and started both clocks from the old place, so after a 53 s wait the
  picture clock stood 54 s past the target and every picture was dropped. The tick now leaves the clocks alone while a jump is under way;
  a jump made during another one starts the clocks, and play, pause and speed changes during a jump are kept for its end.
- Measured at background priority before the change: about 2 pictures a second (the one decoding core is an efficiency core there).
  Not measured: a release build, an iPhone (one core decodes 1080p VC-1 there too), interlaced VC-1, Eiga's own SMB client (it has no
  page cache of the system's; the second reading may cost more than over the Finder mount).

## 32. The engine's own player: sound that sticks, sound switches, tracks in memory (2026-11-17)

The app's owner, Lost in Translation (software path: VC-1 decoded by the engine, three DTS tracks converted to ALAC and played by
AVPlayer from the remuxer's sound-only HLS stream): "sound sometimes jumps, stuck then immediately plays, especially after a jump";
"subtitles stuck with the first title"; "change audio but still play video"; "load every audio and subtitles into memory".
- **Subtitles.** A new subtitle renderer (another track chosen) reported its first empty frames as unchanged, and the app redraws on
  `changed` only, so the old track's line stayed. `SubtitleRenderer.frame(at:size:)` now reports its first frame as changed.
- **Sound starved.** The owner's log: the remuxer read one piece ahead (`readAhead`, `number + 1`) and converted DTS only when AVPlayer
  asked; pieces took 1.1 to 2.6 s for 4.8 s and 5 s right after a jump, so the sound ran dry. Now a session of sound only reads and
  converts about 30 s ahead (`soundLookahead`), a session with video still one piece; a read-ahead gives way to any request whose
  fragment is not built, also one that only needs converting (a switch).
- **Sound tracks in memory.** The source packets of every transcoded sound track were kept for two windows; now under a 48 MB budget
  (`soundPacketBudget`, farthest from the playhead first), and they stay after conversion. Measured: a switch to another DTS track
  gets its pieces in 24 to 26 ms (converted from memory, no read). Unwatched picture subtitles are kept for 128 windows within the feed's
  24 MB (was 16).
- **The picture never waits for the sound** (`SoftwareController.tick`): an empty sound buffer held the picture before. Now the picture
  goes on; the picture follows the sound over drifts up to 0.25 s; a sound that stopped or is farther away joins the picture.
- **Joining needs a seek.** `AVPlayer.setRate(_:time:atHostTime:)` started a stopped HLS item but did not move it: after a switch the
  sound played on 1.45 s behind and asking again every second changed nothing (and each request is a possible audible hiccup). Now the
  sound pauses, seeks exactly to where the picture will be (0.6 to 4 s ahead, from the last seek's time) and starts on the host time the
  picture gets there. Measured: one join per switch, in step afterwards.
- **What is left.** Right after a jump into a part never read (and at the start), the sound still dropped out three or four times in
  the first 15 to 20 s while the picture went on: both readers (the picture's and the remuxer's) fetch the same bytes, about 10 MB/s
  for this 5.2 MB/s stream, which is what the owner's router gives at best; once the remuxer is ahead, macOS's cache serves the picture
  reader and the sound stays in step. One reading for both is the direct player (a plan of the app that was set aside; in the app's git, `docs/OWN_PLAYER.md`). On the AVPlayer path
  (Labyrinth), a sound switch still stops the whole film about 0.8 to 0.9 s: AVPlayer's own wait, also with `playImmediately` right
  after the switch (tried, no change, removed).

## 33. Pieces read twice for a tenth of a second of DTS; sound kept around the wrong place (2026-11-17)

The app's owner, over Eiga's SMB connection (Lawrence of Arabia: H.264 with a keyframe every 10.4 s, six DTS tracks): "it always
plays a few seconds and then is stuck until the piece loads"; "it loads the sound as if it never loaded before"; "on 10 November it
was better". The owner's log: pieces of 10.4 s (29 MB) built in 2.5 to 5.2 s, nearly all only when the player asked, one given up by
the player after 2.75 s (-12889).
- **Why 10 November was better.** DTS was not played then (it is since 2026-11-12, RESEARCH 3.2 point 6). A converted track's decoder
  wants pre-roll (DTS 0.1 s, `AudioTranscoder.prerollSeconds`), and `buildWindow` got it by starting from the video keyframe before
  (start - pre-roll): in this film the whole piece before, so every piece read 58 MB instead of 29. Now the pre-roll comes from the
  previous window's packets in memory when it was read (playing on), and after a jump from a keyframe at most 1 s before it, else the
  decoder starts cold on that one piece (`prerollReach`).
- **Sound kept around the wrong place.** The stored sound packets (RESEARCH 32) were trimmed around the piece the player asked for
  last; the player asks far ahead of what it plays, so the sound at the playhead, what a switch needs, went first. The controllers now
  tell the remuxer where they play (`PlaybackSession.notePlayhead`) and the trimming keeps around that.
- **Measured** (temporary program, muted, the share's file read through a byte source that looks like a server's, debug build):
  Lawrence: 10.4 s pieces in about 2.0 s (6 s pieces in 1.0 to 1.7 s), playing on after a sound switch and a jump of 1.7 s, 4 s
  without movement in 40 s, all at the start and the jump; no conversion over 0.3 s. Lost in Translation: 0 s without movement in 40 s,
  one join of the sound after a switch, a jump of 4.0 s. Not measured: Eiga's own SMB client (no system cache), an iPhone.

## 34. Chinese letters as empty boxes: the system's font in Apple's own format (2026-12-23)

Found by a new test (the app's Jira EGA-236, fixed under EGA-250), not by a report: every font was asked to draw every language the app speaks.
- **What happened.** libass finds a missing letter's font through CoreText (`CTFontCreateForString`), which names PingFang for Chinese, and for
  most kanji too when the device's languages do not put Japanese first (kana come from Hiragino Sans). The file is
  `/System/Library/PrivateFrameworks/FontServices.framework/…/PingFangUI.ttc` (macOS 27; the iOS 18.5 and 26.5 simulator runtimes have it at the
  same kind of place). Its outlines are in `hvgl` alone, no `glyf` and no `CFF`, and FreeType 2.14.3 refuses it: libass logs "Error opening
  font" and "failed to find any fallback" and draws the empty box of the first font. Every other script tried (Korean, Hindi, Bengali, Tamil,
  Thai, Arabic, Hebrew, Greek) has a font with ordinary outlines.
- **The answer without a new library.** CoreText draws the glyphs (`CTFontCreatePathForGlyph`, only quadratic curves, about 0.2 ms each on this
  Mac). `SystemLetters` collects a track's letters as its lines come, and `OutlineFont` packs the ones that need it into a TrueType font in
  memory under PingFang's names; libass prefers an added font to the system's of the same name.
- **Why one font that grows.** libass uses at most ten font files for one style (`ASS_FONT_MAX_FACES`), and gives a font back only with its
  renderer. So new letters make a new renderer with one larger font, not one more small font.
- **Measures.** libass takes a letter's size from the OS/2 "win" pair. The font has Hiragino Sans's (1015 and 242 of 1000): with PingFang's own
  (1060 and 340 of 1028) the kanji would stand smaller than the kana beside them.
- **Which shapes.** Kana and nothing Hiragino Sans lacks: its Japanese shapes. Otherwise PingFang's, as the system chose.
- **Seen on the way, libass's own.** After wrapping, libass evens the lines out (`wrap_lines_rebalance`) without looking at the width again, so a
  line can end up to half a letter in the side margin. Without margins its closing mark is cut; films have margins.
- **Left.** The regional shapes of Traditional Chinese follow the device's languages, not the track's; bold is FreeType's thickening, not
  PingFang's own bold.
