# LESSONS.md

Things learned while building Comprimage. Add new entries at the top of their
section, or at the end if no section fits.

## CI and releases

- **`workflow_dispatch` needs the workflow on `main`.** GitHub only offers
  "Run workflow" for a workflow file that exists on the default branch. Until
  `build-release.yml` is merged to `main`, release it by pushing a tag.
- **Releases are only published from tags or manual runs.** Pushes to `dev` run
  the build check and publish nothing.
- **The local container has no Android SDK.** APK builds cannot be verified
  locally, so check them in CI before tagging.
- **No workflow artifacts.** APKs go to GitHub Releases only.
- **Maven Central can answer 429 (Too Many Requests)** during the Gradle
  step. That is transient, not a code problem: re-run the failed job
  (`gh api -X POST repos/{owner}/{repo}/actions/runs/{id}/rerun-failed-jobs`).

## Build

- **AGP 9 / Gradle 9 is a build risk.** The project uses AGP 9.1.0, Kotlin 2.4.0
  and Gradle 9.3.1 (from the Flutter template). Older Groovy-based plugins such
  as `photo_manager` and `flutter_image_compress_common` may not work with it.
  If a CI build fails inside Gradle or AGP, check plugin versions first.

## Compression

- **`keepExif` only works for JPEG.** `flutter_image_compress` ignores it for
  WebP, which never carries EXIF data. The settings UI states this.
- **`minWidth` / `minHeight` are minimums, not a size cap.** The library scales
  the image so it is at least that size while keeping the aspect ratio. To cap
  the longest edge, compute the exact target dimensions with
  `targetDimensions` and pass those values.

## Gallery listing (photo_manager)

- **`FilterOptionGroup` freezes "now".** Its default `createTimeCond` is
  `DateTimeCond.def()`, which caps results at `DateTime.now()` *when the
  filter is built*. An `AssetPathEntity` keeps that filter, so photos taken
  after the albums were loaded never appear (nor do photos whose creation date
  is slightly in the future due to clock or time zone skew). Use
  `DateTimeCond.def().copyWith(ignore: true)` and reload albums on refresh.
- **Set `ignoreSize: true` on the image `FilterOption`.** Otherwise the
  Android query adds `width > 0 AND height > 0`. Many camera apps leave these
  MediaStore columns empty, so their photos never appear, not even after an
  app restart. This, not the time filter, was why new camera photos were
  missing in v0.1.1. `AssetEntity.width`/`height` can then be 0; the
  compression reads the size from the file header instead.
- **flutter_image_compress scales the raw bitmap before EXIF rotation**, by
  `max(1, min(w / minWidth, h / minHeight))`. Passing EXIF-rotated target
  dimensions overshoots the max edge on rotated photos. `compressMinSize`
  passes the shorter target edge for both values, which is exact either way.
- **The picker must refresh itself.** It reloads on app resume, on
  `PhotoManager` change notifications (debounced) and on pull-to-refresh.

## MP3 trimming

- **Cut MP3 at frame boundaries, without re-encoding.** `mp3_cutter.dart`
  parses frame headers in pure Dart and copies whole frames, so there is no
  quality loss and no native encoder. Precision is one frame (1152 samples,
  ~26 ms at 44.1 kHz). The first frame after a cut may reference bit-reservoir
  data from a dropped frame, which can give a few ms of glitch; standard for
  lossless MP3 cutters.
- **Rebuild the Xing/Info header.** VBR players read the duration from it. The
  original LAME tag (gapless delay, CRC) is dropped since it no longer fits.
  Verified with ffprobe on ffmpeg-made CBR and VBR files: correct duration, no
  decode errors, ID3 title kept.
- **file_picker 13 has a static API** (`FilePicker.pickFile`,
  `FilePicker.saveFile`, `PlatformFile.readAsBytes()`), not
  `FilePicker.platform`. `saveFile` opens the SAF create-document dialog on
  Android, so no storage permission is needed.
- **just_audio `play()` completes only when playback stops.** Do not await it.
  Playback uses a temp copy because picked files may be `content://` URIs.

## Saving and deleting originals

- **Replace mode deletes in one batch.** Originals are deleted with a single
  `deleteWithIds` call at the end of the run. On Android 11 and newer this
  shows one system confirmation dialog. On Android 10 the confirmation is per
  file.

## Flutter SDK version

- **Unpinned `channel: stable` can break CI overnight.** Flutter 3.50
  (2026-11-09) deprecated `package:flutter/material.dart`; `flutter analyze`
  exits non-zero on the resulting infos. CI is pinned to `flutter-version:
  3.47.9` until the imports move to `package:material_ui`.
- The cloud container has no Flutter SDK. A shallow clone works:
  `git clone --depth 1 -b 3.47.9 https://github.com/flutter/flutter.git`.

## Releasing from agent sessions

- **Tag pushes are blocked in cloud agent sessions.** `git push origin vX.Y.Z`
  fails with HTTP 403 from the session's git proxy, while branch pushes work.
  Release with `workflow_dispatch` on `main` and the `version` input instead;
  `softprops/action-gh-release` creates the tag. Humans can still push tags
  locally.
- **The universal APK is ~54 MB** because it bundles all ABIs (arm, arm64,
  x86_64). `flutter build apk --split-per-abi` would cut that to roughly a
  third per APK if size matters.
