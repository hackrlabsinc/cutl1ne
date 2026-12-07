#pragma once
#include <stdint.h>

// Readers are used from one thread at a time; each thread opens its own.

typedef struct CutVideo CutVideo;
CutVideo *cut_video_open(const char *path);
// Renders the frame displayed at `seconds` into `rgba` (width × height × 4),
// fitted inside it with black bars. Reading forward continues decoding; reading
// elsewhere seeks first. Returns 0 on success.
int cut_video_frame(CutVideo *video, double seconds, int width, int height,
                    uint8_t *rgba);
// The size of the video's pictures, and whether they have see-through parts.
void cut_video_size(CutVideo *video, int *width, int *height);
int cut_video_has_alpha(CutVideo *video);
// Decodes the frame shown at `seconds` and scales all of it to exactly
// `width` x `height` RGBA, keeping its alpha. Returns 0 on success.
int cut_video_picture(CutVideo *video, double seconds, int width, int height,
                      uint8_t *rgba);
// The same at 16 bits a channel, for color changes that would band at 8. With
// `stored`, values come out as the file stores them, without stretching video
// levels to full: log curves are defined on the stored code values.
int cut_video_picture16(CutVideo *video, double seconds, int width, int height,
                        uint16_t *rgba, int stored);
void cut_video_close(CutVideo *video);

// Audio comes out as interleaved stereo float at the requested sample rate.
typedef struct CutAudio CutAudio;
// `speed` above 1 plays faster; pitch is kept.
CutAudio *cut_audio_open(const char *path, int sample_rate, double speed);
// Fills `frames` stereo frames of output starting at source time `seconds`.
// Consecutive reads continue where the last one ended; others seek. Missing
// audio past the end is silence. Returns 0 on success.
int cut_audio_read(CutAudio *audio, double seconds, float *out, int frames);
void cut_audio_close(CutAudio *audio);

typedef struct CutEncoder CutEncoder;
// Opens an output file; the container follows the path's extension. Codec
// names are FFmpeg encoder names, such as "libx264" and "aac". `quality` is a
// constant-quality value from 0 (best) to 51. `error` receives a message.
CutEncoder *cut_encoder_open(const char *path, int width, int height,
                             int fps_num, int fps_den, const char *video_codec,
                             int quality, const char *audio_codec,
                             int sample_rate, char *error, int error_size);
// Frames are encoded in order: one video frame of width × height × 4 RGBA...
int cut_encoder_video(CutEncoder *encoder, const uint8_t *rgba);
// ...and any number of interleaved stereo float audio frames.
int cut_encoder_audio(CutEncoder *encoder, const float *samples, int frames);
// Flushes and closes the file. Returns 0 on success.
int cut_encoder_finish(CutEncoder *encoder);
// Closes without finishing, for cancelled exports.
void cut_encoder_abort(CutEncoder *encoder);

// The FFmpeg build in use: its release, its license, and its build options.
const char *cut_ffmpeg_version(void);
const char *cut_ffmpeg_license(void);
const char *cut_ffmpeg_configuration(void);
