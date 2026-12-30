# Apex Hi-Res Player: an offline hi-res music player for iPhone, iPad and Mac

A native SwiftUI app with an Apple Music-style look. It plays FLAC, ALAC, WAV (including DTS CD rips: DTS / DTS-ES inside WAV), AIFF, MP3, AAC, APE, WavPack, Opus, Vorbis, DSF and DFF, entirely offline. Current version: **3.0 (build 32)**.

This is a hobby project, shared as source code. There is no ready-made app to download: you build it yourself in Xcode with a free Apple ID (steps below). You need a Mac with Xcode, an iPhone or iPad with iOS 18 or later, or a Mac with macOS 15 or later, and your own music files. No music is included.

## What it does

| Feature | How |
|---|---|
| Bit-perfect output to a USB DAC | Switches the DAC to each file's sample rate (44.1 to 384 kHz, whatever the DAC supports). If the DAC refuses a rate, the app tries half of it in the same family (192 to 96 kHz, 176.4 to 88.2 kHz). Integer to float conversion is exact for 16/24-bit, and EQ and gain are skipped when they're off. |
| When the output can't match the rate | Apple's best converter ("Mastering" algorithm, maximum quality). This happens with the iPhone speaker, AirPods and EarPods. |
| DSD (DSF / DFF), DSD64 to DSD512 | **DoP** (native DSD to a DoP-capable DAC), with automatic fallback, or **DSD to PCM** at 88.2, 176.4 or 352.8 kHz. The converter is the app's own: a 128-tap stage plus 127-tap half-band stages, with more than 100 dB alias rejection. |
| DTS in WAV (DTS CD rips) | A WAV that holds DTS or DTS-ES surround (5.1 / 6.1) is decoded by a small built-in FFmpeg 9.1 DTS decoder (LGPL, `Vendor/FFmpegDTS`, about 0.7 MB) instead of being skipped. Surround is folded to stereo with headroom on stereo outputs. The library shows these songs as **DTS** (e.g. "DTS-ES 6.1 · 44.1 kHz · WAV"), not Lossless, and keeps them out of Hi-Res. The signal path says "DTS-ES 6.1 → PCM"; it is never bit-perfect, because DTS is lossy. |
| Gapless | Tracks are decoded ahead and scheduled back to back. There's no gap between tracks with the same sample rate. When the rate changes, the DAC has to re-lock, which takes a fraction of a second. |
| Queue | Play Next, Play Last, reorder, remove, shuffle, repeat all or one. |
| Playlists | Add songs from any song menu (**Add to Playlist**) or save the whole queue. Reorder, rename and delete. Import and export **M3U8** files, so playlists move between the iPhone and your Mac. Songs that aren't on the iPhone stay in the playlist, greyed out, and play again once the files are back. |
| Favourites | Tap the heart on any song row or in Now Playing, swipe right on any song, or use **Add to Favourites** in a song menu. Favourites get a small red heart in song lists and their own list. |
| Smart lists | **Favourites**, **Recently Played**, **Recently Added**, **Most Played**, **Hi-Res** and **DSD** fill themselves. Each can be saved as a playlist or exported as M3U8. A song counts as played after half of it, or after 4 minutes, whichever comes first. |
| Sleep timer | The moon button in Now Playing: 15, 30 or 45 minutes, 1 hour, or when this song ends. The timed choices fade out over the last 10 seconds. During DoP, where a fade would turn DSD into noise, it pauses without fading. |
| A-B repeat | Tap **A-B** at the start of a passage, again at its end, and once more to stop. |
| Lyrics | Synced lyrics from a **.lrc** file with the same name next to the song (or plain lyrics from a **.txt** file), lyrics stored in the tags, **Paste Lyrics** for any song, or optionally LRCLIB online. The current line is highlighted, and tapping a line jumps there. Lyrics and CUE sheets saved in Japanese encodings (Shift-JIS, EUC-JP) are read too. Burmese lyrics and tags typed in **Zawgyi** are shown in Unicode. **Save as .lrc File** in the lyrics menu writes `Song.lrc` next to the song (asks before replacing one; not for CUE tracks), and **Save Found Lyrics as Files** does it automatically for LRCLIB lyrics. |
| Timing pasted lyrics | **Paste** tidies text copied from a website (web leftovers, [Chorus] labels, credit lines, extra blank lines go; Burmese, Japanese and Thai text and [mm:ss.xx] times stay) with **Undo**, and offers **Split Long Lines** at ၊ ။ 、 。 , ; /. **Save and Sync** goes straight to timing: **Start** plays from 0:00, a tap anywhere marks the line as it is heard (AirPods delay taken off), **Undo** goes back 3 s, and 0.75× / 0.5× slow the song without changing its pitch (on a separate player, so the bit-perfect path is untouched; not for DSD or remote output). On the Mac: Space or Return marks, Delete undoes, ← / → move 3 s, P plays or pauses. Every tap is kept, so **Continue Syncing (12 of 40)** picks up later, and part-timed lyrics can be saved. |
| ReplayGain | Track or album mode, pre-amp, gain for untagged files, clipping prevention using the peak tags. **Scan Loudness** measures songs without tags (EBU R128 / BS.1770, true peak, album values) and keeps the results in the app; files are never changed and tags always win. **Check the Meter** tests it with EBU Tech 3341 tones on the phone. |
| EQ | 10 bands with presets, or a parametric headphone profile imported from AutoEq / oratory1990 (up to 16 filters, with Q and shelves). A profile can be set for one output, so it turns on when those headphones connect. An automatic pre-amp means it never clips. It's skipped completely when off or flat, and never applied to DoP. "Check EQ Accuracy" measures Apple's EQ offline against the profile. |
| Bluetooth transmitters (LDAC) | A USB-C transmitter such as FiiO BT11 or Questyle QCC Dongle Pro is recognised by name (or by a switch in Settings). It gets the file's own rate, never DoP or upsampling, and the signal path says the Bluetooth codec after it is lossy. |
| Wireless headroom | On Bluetooth headphones and transmitters only, tracks that would peak above -1 dBFS are lowered to -1 dBFS before the lossy codec, following Apple's advice of at least 1 dB headroom for its AAC encoder. Works with ReplayGain, so the two don't stack. |
| Free Apple ID reminder | Settings shows **App Works Until** (free Apple ID installs stop opening after 7 days), and Library warns 2 days before. |
| Wi-Fi Transfer | **Library > + > Wi-Fi Transfer** (or Settings) shows an address and a 4-digit code. Open the address in a browser on a Mac or PC on the same Wi-Fi, type the code, and drop music files or whole folders; folders keep their structure and files already on the iPhone are skipped. Runs only while that screen is open, and keeps the screen awake. After 3 wrong codes in a row each answer takes at least 2 seconds, and after 10 a new code is shown. |
| Library | Favourites, Albums, Artists, Songs (Songs and Artists get an A–Z strip on the right when the list is long), Genres, a Hi-Res & DSD list, and real folder browsing (any folder can be saved as a playlist). **Track Details** in every song menu shows the file's format, tags, ReplayGain values and play count. Cover art comes from tags or from cover.jpg / folder.jpg. **Find Cover** in a song menu searches MusicBrainz and the Cover Art Archive (only the search words are sent). Good answers are kept on the device for 30 days, so the same words give the same covers; when MusicBrainz is busy the app tries again by itself and says which results are missing, with **Try Again**. The singer is looked up first: when the words (or the song's artist tag, or their first or last words, if the results agree) are exactly a singer's name, in any spelling MusicBrainz knows ("ဝိုင်းစုခိုင်သိန်း" or "Wyne Su Khine Thein"), **Albums by** that singer come first and the album and song search follows under **Other results**. Only a singer's name shows the singer's albums at once, with **Show Other Results** for the rest. With no singer of exactly that name the app says so. **Search the Web** opens an image search (DuckDuckGo) in your browser; copy a picture there and use **Paste Picture** (iPhone, iPad and Mac). **Your Covers** reuses a cover you already added, offline, and your last 5 searches are one tap away. |
| Import | Files app (On My iPhone, iCloud Drive, Google Drive, Dropbox, OneDrive, USB drives, network shares), whole folders, "Open in…", or drag and drop from Finder on your Mac. |
| Lock screen | Now Playing info, artwork, play/pause/next/previous, scrubbing. Keeps playing in the background. |
| Remembered queue (build 24) | After a restart the app opens with the same queue, song and position, **paused**. Saved on track change, pause and in the background, and at most every 15 s while playing. Songs that are gone are left out; a song streamed from the iPhone is never saved. |
| Bit-perfect test (build 24) | `BitPerfectNullTests` plays known samples through the app's own decoder and audio graph (16/44.1, 24/48, 24/96, 24/192 as WAV and FLAC, two songs in a row, DSD64 over DoP) and compares every sample. EQ, gain, volume 0.99 or one changed 24-bit step must be caught. It covers the app up to its output, not macOS or the DAC. |
| Back Up & Restore (build 24) | Settings. One `.hiresbackup` file with playlists, favourites, play counts, covers, pasted and picked lyrics, EQ profiles and settings (no music). Works between iPhone, iPad and Mac. Restoring adds, never deletes, keeps the newer cover or lyrics, and can be undone. |
| Hi-Res Connect drops (build 23) | When the Wi-Fi link between the iPhone and a Mac or iPad drops, the Mac or iPad plays the song on to its end while it reconnects, and the iPhone puts it back into the group at the live position (no new upload when it still has the file). The iPhone shows **"MacBook is reconnecting…"** (tap to leave it out); the Mac shows **Reconnecting to iPhone…**. A device that was removed, switched to its own music, or after Stop is never put back. A Mac playing as a receiver doesn't idle-sleep (closing the lid still sleeps it). When macOS or iPadOS blocks the local network for the app, it says so with a button to the Local Network setting, and rejoins by itself when access is back. |
| Hi-Res Connect pairing (build 31, 32) | The iPhone and each Mac or iPad pair once with a 6-digit code shown on both screens, then connect by themselves over an encrypted link. See **Hi-Res Connect and your privacy** below. |
| Pure Sound (build 30) | One switch, first in Settings and on the Signal Path screen. It pauses the Equalizer, loudness changes and upsampling. Your own settings come back when you turn it off. |
| Signal path screen | Tap the quality pill under the scrubber in Now Playing to see exactly what reaches the DAC and whether it is bit-perfect. |

## 1. Install Xcode (free)

1. On your Mac, open the **App Store**, search for **Xcode**, and click **Get**. It's free but large (over 10 GB), so give it time.
2. Open Xcode once. Accept the licence, and when it asks which platforms to install, tick **iOS**.
3. Go to **Xcode > Settings > Accounts**, click **+**, choose **Apple ID**, and sign in with your normal Apple ID. You don't need a paid developer account.

## 2. Open the project

1. On this GitHub page click **Code > Download ZIP** and unzip it (or clone the repository). Then double-click **HiResPlayer.xcodeproj**.
2. Xcode downloads the audio decoder library (SFBAudioEngine) by itself. Wait until the progress bar at the top says it's finished. The first time this takes a few minutes and needs internet. If it doesn't start, use **File > Packages > Resolve Package Versions**.
3. If Xcode offers **Update to recommended settings**, accepting is fine.

## 3. Sign it with your free Apple ID

1. In the left sidebar, click the blue **HiResPlayer** project icon, then the **HiResPlayer** target, then the **Signing & Capabilities** tab.
2. Make sure **Automatically manage signing** is ticked.
3. Under **Team**, choose **"Your Name (Personal Team)"**.
4. Change **Bundle Identifier** from `com.example.apexhiresplayer` to your own unique one, for example `com.yourname.apexhiresplayer`. **Keep the same one for later updates**: a new identifier installs a second, empty app.

## 4. Install it on your iPhone or iPad

1. Connect the iPhone to the Mac with a cable. Unlock it and tap **Trust**.
2. On the iPhone, go to **Settings > Privacy & Security > Developer Mode**, turn it **On**, and restart when asked. This option only appears after the iPhone has been connected to Xcode once.
3. In Xcode's top bar, choose your iPhone as the destination, next to the play button.
4. Press the **▶ Run** button (or ⌘R). The first build takes a few minutes.
5. The first time, the iPhone will say the developer isn't trusted. Go to **Settings > General > VPN & Device Management**, tap your Apple ID, and tap **Trust**. Then open the app.

### On the Mac

Choose **My Mac (Mac Catalyst)** as the destination and press **Run**. If macOS asks to allow the local network, allow it, or Hi-Res Connect can't find your iPhone.

### The 7-day rule (free Apple ID)

With a free Apple ID, the app stops opening after 7 days. To renew it, connect the iPhone and press **Run** in Xcode again. **Your music and settings stay**: re-installing on top doesn't delete anything. Don't delete the app from the iPhone, or the music stored inside it goes too.

Optional: in **Window > Devices and Simulators**, tick **Connect via network** for your iPhone. Then you can renew over Wi-Fi without the cable.

## 5. Add music

- **From the iPhone:** in the app, tap **+** in Library, then **Import Files…** or **Import Folder…**. You can pick from iCloud Drive, Google Drive, Dropbox and so on. The files are copied into the app, so they play offline. For big cloud folders, the copy waits for each file to download.
- **From your Mac (fastest for a big library):** connect the iPhone, open **Finder**, click the iPhone in the sidebar, open the **Files** tab, and drag your music folders onto **Apex Hi-Res Player**. Then open the app; it scans new files automatically.
- **From other apps:** use **Share / Open in… > Apex Hi-Res Player**.
- **Lyrics:** keep a `.lrc` file next to its song with the same name, for example `01 Intro.flac` and `01 Intro.lrc`. It comes in with the folder.
- **Playlists from the Mac:** export an M3U8 playlist from your Mac player, then use **Library > Playlists > Import Playlist File…**. Songs are matched by their folder and file names.

## 6. Getting the best sound

- **USB DAC:** keep **Settings > Advanced > Match Output Sample Rate** on. For bit-perfect playback turn on **Settings > Pure Sound** (or keep **EQ** and **Equal Loudness** off). Set the **iPhone volume to maximum** and control the level on the DAC or amp, because iOS lowers volume digitally on many DACs. The Now Playing pill shows **Bit-perfect · 192 kHz** when everything lines up.
- **DSD with DoP:** choose **Settings > Advanced > DSD Playback > DoP**. The first time, **turn your DAC's volume down**. A DAC that doesn't recognise DoP plays it as loud noise. If the DAC can't run at the DoP rate (DSD64 needs 176.4 kHz, DSD128 needs 352.8 kHz), the app switches to PCM conversion on its own.
- **DSD to PCM:** 176.4 kHz is a good default. 352.8 kHz keeps more of the ultrasonic band, if your DAC supports it. The level is **Auto** by default: the app measures an album's loudest peak in the background and plays it as loud as it can without clipping (up to +6 dB, the usual CD-like level). Until it is measured, it plays at 0 dB. You can also set 0, +3 or +6 dB yourself.
- **AirPods Pro / AirPods Max over Bluetooth:** iOS always re-encodes to AAC, whatever app you use. The app shows "Bluetooth · AAC".
- **LDAC headphones (Sony and others) through a USB-C transmitter:** the transmitter gets the file untouched, then re-encodes it with LDAC, which is lossy (up to 990 kbps). Set the transmitter to its highest quality if it has a setting. If Settings > Advanced > Signal Path > Device type doesn't say "Bluetooth transmitter (USB)", turn on the Bluetooth Transmitter switch in Advanced.
- **AirPods Max (USB-C) on the cable, or EarPods USB-C:** lossless, but at the headphone's own rate (usually 48 kHz). Higher-rate files are converted with the Mastering-quality converter.

## Hi-Res Connect and your privacy

Hi-Res Connect sends music from your iPhone to a Mac or iPad on the same Wi-Fi. Each Mac or iPad has to be paired with the iPhone once:

1. Open **Hi-Res Connect** on the iPhone.
2. On the Mac or iPad, tap **Pair…** next to the iPhone.
3. Both screens show a 6-digit code. Check that the two codes are the same.
4. If they match, tap **Pair** on both devices.

After that, the two devices connect by themselves, and everything between them is encrypted. A device that is not paired gets nothing and can't control the app. To end a pairing, go to **Options > Paired Devices > Remove**.

A paired device can control playback and receives the file of the song that is playing. Pair only your own devices, or devices of people you trust.

Build 30 and older can't connect to build 31 or later, so update the app on all your devices together.

To be honest about it: the pairing and encryption are the app's own protocol, built on Apple's CryptoKit. It has not been reviewed by a security expert.

Everything else stays on your devices. The app only goes online for the features you use: lyrics (LRCLIB), covers (MusicBrainz and the Cover Art Archive), and image search in your browser (DuckDuckGo).

## If something doesn't build

Check that you chose your own **Team** and **Bundle Identifier**, and that the packages finished downloading. To run the tests, double-click `Tools/Run Hi-Res Player Tests.command`, or run `Tools/run-tests.sh`.

The DTS decoder ships prebuilt in `Vendor/FFmpegDTS/FFmpegDTS.xcframework`. To rebuild it from the signed FFmpeg 9.1 source, run `scripts/build-ffmpeg-dts.sh`.

Things to check on the Mac the first time:

1. The SFBAudioEngine package resolves (version 0.15.x).
2. The app builds and plays a FLAC file through the iPhone speaker.
3. With your USB DAC, the Now Playing pill shows the file's rate and "Bit-perfect".
4. A DSF file plays in both DSD modes. Use a low volume for the first DoP test.
5. Two tracks from a gapless album (a live album, for example) play with no gap.

## Project layout

```
HiResPlayer.xcodeproj        Xcode project (uses the SFBAudioEngine Swift package)
Config/Info.plist            background audio, file sharing, file types (DSF, DFF, APE, WV)
HiResPlayer/App              app entry point
HiResPlayer/Audio            playback engine, DSD converter, sources, audio session, queue/controller
HiResPlayer/Library          tag scanning, albums/artists, artwork, importing, playlists, lyrics, text encodings
HiResPlayer/Settings         persisted settings, EQ presets, EQ profiles and the AutoEq reader
HiResPlayer/Views            SwiftUI screens (Library, Now Playing, Queue, Lyrics, Playlists, Settings, EQ, Folders)
```

## Licence

The code of this app is under the **MIT licence** (see `LICENSE`). It uses other people's software under their own licences. The main one is SFBAudioEngine (MIT). Some decoders are LGPL (FFmpeg, mpg123, LAME, libsndfile, Musepack, TTA), and TagLib is MPL. The full list and texts are in the app under **Settings > About > Open-Source Licences**, in `HiResPlayer/Assets.xcassets/Licences`, and in `Vendor/FFmpegDTS/NOTICE.md`.
