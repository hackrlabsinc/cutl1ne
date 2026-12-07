#pragma once
#include <stdint.h>

typedef struct {
  int64_t duration_us;
  int has_video, has_audio;
  int width, height;
  int fps_num, fps_den;
  int channels, sample_rate;
  char video_codec[32];
  char audio_codec[32];
  /// RGBA pixels of a frame near the start, or NULL. Free with cut_media_free.
  uint8_t *poster;
  int poster_width, poster_height;
  /// A single picture, such as a PNG or JPEG, which shows for as long as its
  /// clip lasts. Its duration is 0.
  int still;
  /// An animated GIF, which plays over and over for as long as its clip lasts.
  int loops;
} CutMediaInfo;

/// Whether FFmpeg's demuxer `name` reads animations that loop.
int cut_is_looping_format(const char *name);

/// Whether FFmpeg's demuxer `name` reads single pictures rather than video.
int cut_is_still_format(const char *name);

/// Returns 0 when the file has a video or audio stream FFmpeg can read. The
/// poster frame fits max_w × max_h; pass 0 to skip decoding it.
int cut_probe(const char *path, CutMediaInfo *info, int max_w, int max_h);
void cut_media_free(CutMediaInfo *info);
