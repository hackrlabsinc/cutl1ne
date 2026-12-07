// Frame-accurate video reading, speed-adjusted audio reading, and encoding.
#include "stream.h"
#include "decode.h"

#include <libavcodec/avcodec.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavformat/avformat.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/channel_layout.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// --- Shared ------------------------------------------------------------------

typedef struct {
  AVFormatContext *format;
  AVCodecContext *codec;
  AVStream *stream;
  int index;
  AVPacket *packet;
  AVFrame *frame;
  int eof;
} Input;

static int input_open(Input *in, const char *path, enum AVMediaType type) {
  memset(in, 0, sizeof *in);
  av_log_set_level(AV_LOG_ERROR);
  if (avformat_open_input(&in->format, path, NULL, NULL) < 0)
    return -1;
  if (avformat_find_stream_info(in->format, NULL) < 0)
    return -1;
  const AVCodec *decoder = NULL;
  in->index = av_find_best_stream(in->format, type, -1, -1, &decoder, 0);
  if (in->index < 0 || !decoder)
    return -1;
  in->stream = in->format->streams[in->index];
  in->codec = avcodec_alloc_context3(decoder);
  in->packet = av_packet_alloc();
  in->frame = av_frame_alloc();
  if (!in->codec || !in->packet || !in->frame ||
      avcodec_parameters_to_context(in->codec, in->stream->codecpar) < 0)
    return -1;
  in->codec->thread_count = 0;
  return avcodec_open2(in->codec, decoder, NULL) < 0 ? -1 : 0;
}

static void input_close(Input *in) {
  av_frame_free(&in->frame);
  av_packet_free(&in->packet);
  avcodec_free_context(&in->codec);
  avformat_close_input(&in->format);
}

static double frame_seconds(Input *in, AVFrame *frame) {
  int64_t pts = frame->best_effort_timestamp;
  if (pts == AV_NOPTS_VALUE)
    pts = frame->pts;
  if (pts == AV_NOPTS_VALUE)
    return 0;
  int64_t start =
      in->stream->start_time == AV_NOPTS_VALUE ? 0 : in->stream->start_time;
  return (pts - start) * av_q2d(in->stream->time_base);
}

static void input_seek(Input *in, double seconds) {
  int64_t start =
      in->stream->start_time == AV_NOPTS_VALUE ? 0 : in->stream->start_time;
  int64_t target = start + (int64_t)(seconds / av_q2d(in->stream->time_base));
  av_seek_frame(in->format, in->index, target, AVSEEK_FLAG_BACKWARD);
  avcodec_flush_buffers(in->codec);
  in->eof = 0;
}

// Decodes the next frame into in->frame. Returns 0, or -1 at the end.
static int input_next(Input *in) {
  for (;;) {
    int r = avcodec_receive_frame(in->codec, in->frame);
    if (r == 0)
      return 0;
    if (r == AVERROR_EOF)
      return -1;
    if (in->eof)
      return -1;
    r = av_read_frame(in->format, in->packet);
    if (r < 0) {
      in->eof = 1;
      avcodec_send_packet(in->codec, NULL);
      continue;
    }
    if (in->packet->stream_index == in->index)
      avcodec_send_packet(in->codec, in->packet);
    av_packet_unref(in->packet);
  }
}

// --- Video -------------------------------------------------------------------

struct CutVideo {
  Input in;
  // A single picture, shown whatever the time.
  int still;
  // How long an animation that loops takes once round, in seconds, or 0.
  double loop;
  AVFrame *shown;
  double shown_at, shown_until;
  int have;
  struct SwsContext *sws;
  // Where converted pictures go: a frame around the caller's pixels.
  AVFrame *out;
};

// The scaler's own threads: enough to keep up with 4K at 60 fps without
// crowding out decoding and the rest of the editor.
#define SCALER_THREADS 8

// Scales and converts frame `f` into `pixels`, `width` x `height` in
// `format`, with rows `stride` bytes apart. Colors convert with the frame's
// own matrix and range: unmarked video is taken as Rec. 709 from HD up, as
// most cameras record it, and Rec. 601 below. With `stored`, levels stay as
// the file stores them rather than stretching video levels to full.
static int convert(CutVideo *v, AVFrame *f, int width, int height,
                   enum AVPixelFormat format, uint8_t *pixels, int stride,
                   int stored) {
  if (!v->sws) {
    if (!(v->sws = sws_alloc_context()))
      return -1;
    v->sws->flags = SWS_BILINEAR;
    v->sws->threads = SCALER_THREADS;
  }
  if (!v->out && !(v->out = av_frame_alloc()))
    return -1;
  enum AVColorSpace space = f->colorspace;
  enum AVColorRange range = f->color_range;
  if (space == AVCOL_SPC_UNSPECIFIED || space == AVCOL_SPC_RESERVED)
    f->colorspace = f->height >= 720 ? AVCOL_SPC_BT709 : AVCOL_SPC_SMPTE170M;
  if (stored)
    f->color_range = AVCOL_RANGE_JPEG;
  AVFrame *o = v->out;
  o->format = format;
  o->width = width;
  o->height = height;
  o->data[0] = pixels;
  o->linesize[0] = stride;
  o->color_range = AVCOL_RANGE_JPEG;
  o->colorspace = AVCOL_SPC_RGB;
  // Same primaries and transfer as the source, so only the matrix and levels
  // change; grading handles the rest.
  o->color_primaries = f->color_primaries;
  o->color_trc = f->color_trc;
  int r = sws_scale_frame(v->sws, o, f);
  o->data[0] = NULL;
  f->colorspace = space;
  f->color_range = range;
  return r < 0 ? -1 : 0;
}

CutVideo *cut_video_open(const char *path) {
  CutVideo *v = calloc(1, sizeof *v);
  if (!v)
    return NULL;
  if (input_open(&v->in, path, AVMEDIA_TYPE_VIDEO) < 0 ||
      !(v->shown = av_frame_alloc())) {
    cut_video_close(v);
    return NULL;
  }
  v->still = cut_is_still_format(v->in.format->iformat->name);
  if (cut_is_looping_format(v->in.format->iformat->name) &&
      v->in.format->duration > 0)
    v->loop = (double)v->in.format->duration / AV_TIME_BASE;
  return v;
}

void cut_video_close(CutVideo *v) {
  if (!v)
    return;
  sws_free_context(&v->sws);
  av_frame_free(&v->out);
  av_frame_free(&v->shown);
  input_close(&v->in);
  free(v);
}

static double frame_length(CutVideo *v, AVFrame *frame) {
  if (frame->duration > 0)
    return frame->duration * av_q2d(v->in.stream->time_base);
  AVRational rate = v->in.stream->avg_frame_rate.num
                        ? v->in.stream->avg_frame_rate
                        : v->in.stream->r_frame_rate;
  return rate.num ? av_q2d(av_inv_q(rate)) : 1.0 / 30;
}

static int render(CutVideo *v, int width, int height, uint8_t *rgba) {
  AVFrame *f = v->shown;
  memset(rgba, 0, (size_t)width * height * 4);
  for (size_t i = 3; i < (size_t)width * height * 4; i += 4)
    rgba[i] = 255;
  double scale = fmin((double)width / f->width, (double)height / f->height);
  int w = (int)(f->width * scale + 0.5) & ~1,
      h = (int)(f->height * scale + 0.5) & ~1;
  if (w < 2)
    w = 2;
  if (h < 2)
    h = 2;
  if (w > width)
    w = width;
  if (h > height)
    h = height;
  uint8_t *corner =
      rgba + ((size_t)((height - h) / 2) * width + (width - w) / 2) * 4;
  return convert(v, f, w, h, AV_PIX_FMT_RGBA, corner, width * 4, 0);
}

// Makes `v->shown` the frame shown at `seconds`. Returns 0 on success.
static int show(CutVideo *v, double seconds) {
  // A single picture is decoded once and kept. Picture files can't seek, so
  // it's read straight from the start.
  if (v->still) {
    if (v->have)
      return 0;
    if (input_next(&v->in) < 0)
      return -1;
    av_frame_unref(v->shown);
    av_frame_move_ref(v->shown, v->in.frame);
    v->have = 1;
    return 0;
  }
  if (v->loop > 0)
    seconds = fmod(seconds, v->loop);
  if (v->have && seconds >= v->shown_at && seconds < v->shown_until)
    return 0;
  // Short jumps forward decode through; anything else seeks.
  if (!v->have || seconds < v->shown_at || seconds > v->shown_until + 2.0) {
    input_seek(&v->in, seconds);
    v->have = 0;
  }
  while (input_next(&v->in) == 0) {
    double at = frame_seconds(&v->in, v->in.frame);
    double until = at + frame_length(v, v->in.frame);
    // Frames before the target are skipped once a later one is in reach.
    if (until <= seconds && !v->in.eof) {
      av_frame_unref(v->shown);
      av_frame_move_ref(v->shown, v->in.frame);
      v->shown_at = at;
      v->shown_until = until;
      v->have = 1;
      continue;
    }
    av_frame_unref(v->shown);
    av_frame_move_ref(v->shown, v->in.frame);
    v->shown_at = at;
    v->shown_until = until;
    v->have = 1;
    if (until > seconds)
      break;
  }
  if (!v->have)
    return -1;
  // Past the end, the last frame stays up.
  if (seconds >= v->shown_until)
    v->shown_until = seconds + 1;
  return 0;
}

int cut_video_frame(CutVideo *v, double seconds, int width, int height,
                    uint8_t *rgba) {
  return show(v, seconds) < 0 ? -1 : render(v, width, height, rgba);
}

void cut_video_size(CutVideo *v, int *width, int *height) {
  *width = v->in.codec->width;
  *height = v->in.codec->height;
}

int cut_video_has_alpha(CutVideo *v) {
  enum AVPixelFormat format = v->in.codec->pix_fmt;
  const AVPixFmtDescriptor *d = av_pix_fmt_desc_get(format);
  // GIFs decode to a palette, whose colors can be see-through.
  return format == AV_PIX_FMT_PAL8 || (d && (d->flags & AV_PIX_FMT_FLAG_ALPHA));
}

int cut_video_picture(CutVideo *v, double seconds, int width, int height,
                      uint8_t *rgba) {
  if (show(v, seconds) < 0)
    return -1;
  return convert(v, v->shown, width, height, AV_PIX_FMT_RGBA, rgba, width * 4,
                 0);
}

int cut_video_picture16(CutVideo *v, double seconds, int width, int height,
                        uint16_t *rgba, int stored) {
  if (show(v, seconds) < 0)
    return -1;
  return convert(v, v->shown, width, height, AV_PIX_FMT_RGBA64,
                 (uint8_t *)rgba, width * 8, stored);
}

// --- Audio -------------------------------------------------------------------

struct CutAudio {
  Input in;
  int rate;
  double speed;
  AVFilterGraph *graph;
  AVFilterContext *source, *sink;
  AVFrame *out;
  // Output frames still to deliver from `out`.
  int out_offset;
  // Source time that the next delivered frame corresponds to.
  double position;
  // Output frames to drop after a seek, to land exactly on the target.
  int64_t skip;
  int drained;
};

static int build_graph(CutAudio *a) {
  avfilter_graph_free(&a->graph);
  a->graph = avfilter_graph_alloc();
  if (!a->graph)
    return -1;
  AVCodecContext *c = a->in.codec;
  char layout[64];
  av_channel_layout_describe(&c->ch_layout, layout, sizeof layout);
  char args[256];
  snprintf(args, sizeof args,
           "time_base=1/%d:sample_rate=%d:sample_fmt=%s:channel_layout=%s",
           c->sample_rate, c->sample_rate,
           av_get_sample_fmt_name(c->sample_fmt), layout);
  if (avfilter_graph_create_filter(&a->source, avfilter_get_by_name("abuffer"),
                                   "in", args, NULL, a->graph) < 0 ||
      avfilter_graph_create_filter(&a->sink,
                                   avfilter_get_by_name("abuffersink"), "out",
                                   NULL, NULL, a->graph) < 0)
    return -1;
  // atempo handles 0.5–2 per instance, so larger changes chain several.
  char chain[512] = "";
  double remaining = a->speed;
  while (remaining > 2.0 + 1e-9) {
    strcat(chain, "atempo=2,");
    remaining /= 2;
  }
  while (remaining < 0.5 - 1e-9) {
    strcat(chain, "atempo=0.5,");
    remaining /= 0.5;
  }
  if (fabs(remaining - 1) > 1e-9) {
    char step[48];
    snprintf(step, sizeof step, "atempo=%.6f,", remaining);
    strcat(chain, step);
  }
  char description[700];
  snprintf(description, sizeof description,
           "%saresample=%d,aformat=sample_fmts=flt:channel_layouts=stereo",
           chain, a->rate);
  AVFilterInOut *outputs = avfilter_inout_alloc(),
                *inputs = avfilter_inout_alloc();
  outputs->name = av_strdup("in");
  outputs->filter_ctx = a->source;
  inputs->name = av_strdup("out");
  inputs->filter_ctx = a->sink;
  int r =
      avfilter_graph_parse_ptr(a->graph, description, &inputs, &outputs, NULL);
  avfilter_inout_free(&inputs);
  avfilter_inout_free(&outputs);
  if (r < 0 || avfilter_graph_config(a->graph, NULL) < 0)
    return -1;
  a->drained = 0;
  return 0;
}

CutAudio *cut_audio_open(const char *path, int sample_rate, double speed) {
  CutAudio *a = calloc(1, sizeof *a);
  if (!a)
    return NULL;
  a->rate = sample_rate;
  a->speed = speed > 0 ? speed : 1;
  a->position = -1;
  if (input_open(&a->in, path, AVMEDIA_TYPE_AUDIO) < 0 ||
      !(a->out = av_frame_alloc()) || build_graph(a) < 0) {
    cut_audio_close(a);
    return NULL;
  }
  return a;
}

void cut_audio_close(CutAudio *a) {
  if (!a)
    return;
  av_frame_free(&a->out);
  avfilter_graph_free(&a->graph);
  input_close(&a->in);
  free(a);
}

static void audio_seek(CutAudio *a, double seconds) {
  input_seek(&a->in, seconds);
  build_graph(a);
  av_frame_unref(a->out);
  a->out_offset = 0;
  a->position = seconds;
  a->skip = -1; // Measured from the first decoded frame.
}

// Refills a->out from the filter graph. Returns 0, or -1 when audio has ended.
static int audio_refill(CutAudio *a, double target) {
  for (;;) {
    av_frame_unref(a->out);
    int r = av_buffersink_get_frame(a->sink, a->out);
    if (r >= 0) {
      a->out_offset = 0;
      return 0;
    }
    if (r != AVERROR(EAGAIN) || a->drained)
      return -1;
    if (input_next(&a->in) < 0) {
      av_buffersrc_add_frame(a->source, NULL);
      a->drained = 1;
      continue;
    }
    if (a->skip < 0) {
      // The first frame after a seek may start early; drop output up to target.
      double early = target - frame_seconds(&a->in, a->in.frame);
      a->skip = early > 0 ? (int64_t)(early / a->speed * a->rate + 0.5) : 0;
    }
    a->in.frame->pts = AV_NOPTS_VALUE;
    av_buffersrc_add_frame(a->source, a->in.frame);
  }
}

int cut_audio_read(CutAudio *a, double seconds, float *out, int frames) {
  // Anything other than the continuation of the previous read seeks.
  if (a->position < 0 || fabs(seconds - a->position) > 0.02)
    audio_seek(a, seconds < 0 ? 0 : seconds);
  int written = 0;
  while (written < frames) {
    int available = a->out->nb_samples - a->out_offset;
    if (available <= 0) {
      if (audio_refill(a, seconds) < 0)
        break;
      continue;
    }
    if (a->skip > 0) {
      int drop = a->skip < available ? (int)a->skip : available;
      a->skip -= drop;
      a->out_offset += drop;
      continue;
    }
    int n = available < frames - written ? available : frames - written;
    memcpy(out + written * 2,
           (float *)a->out->data[0] + (size_t)a->out_offset * 2,
           (size_t)n * 2 * sizeof(float));
    a->out_offset += n;
    written += n;
  }
  memset(out + written * 2, 0, (size_t)(frames - written) * 2 * sizeof(float));
  a->position = seconds + (double)frames / a->rate * a->speed;
  return 0;
}

// --- Encoding ----------------------------------------------------------------

struct CutEncoder {
  AVFormatContext *format;
  AVCodecContext *video, *audio;
  AVStream *video_stream, *audio_stream;
  AVFrame *picture, *samples;
  AVPacket *packet;
  struct SwsContext *sws;
  SwrContext *swr;
  AVAudioFifo *fifo;
  int64_t next_video, next_audio;
  int width, height;
};

static void say(char *error, int size, const char *message, int code) {
  if (!error || size <= 0)
    return;
  if (code < 0) {
    char reason[128];
    av_strerror(code, reason, sizeof reason);
    snprintf(error, size, "%s: %s", message, reason);
  } else
    snprintf(error, size, "%s", message);
}

static int write_packets(CutEncoder *e, AVCodecContext *codec,
                         AVStream *stream) {
  for (;;) {
    int r = avcodec_receive_packet(codec, e->packet);
    if (r == AVERROR(EAGAIN) || r == AVERROR_EOF)
      return 0;
    if (r < 0)
      return r;
    av_packet_rescale_ts(e->packet, codec->time_base, stream->time_base);
    e->packet->stream_index = stream->index;
    r = av_interleaved_write_frame(e->format, e->packet);
    if (r < 0)
      return r;
  }
}

static int encode(CutEncoder *e, AVCodecContext *codec, AVStream *stream,
                  AVFrame *frame) {
  int r = avcodec_send_frame(codec, frame);
  return r < 0 ? r : write_packets(e, codec, stream);
}

CutEncoder *cut_encoder_open(const char *path, int width, int height,
                             int fps_num, int fps_den, const char *video_codec,
                             int quality, const char *audio_codec,
                             int sample_rate, char *error, int error_size) {
  av_log_set_level(AV_LOG_ERROR);
  CutEncoder *e = calloc(1, sizeof *e);
  if (!e)
    return NULL;
  e->width = width;
  e->height = height;
  int r = avformat_alloc_output_context2(&e->format, NULL, NULL, path);
  if (r < 0 || !e->format) {
    say(error, error_size, "Unknown output format for this file extension", r);
    goto fail;
  }
  const AVCodec *vc = avcodec_find_encoder_by_name(video_codec);
  if (!vc) {
    say(error, error_size, "This video codec isn't available", 0);
    goto fail;
  }
  e->video = avcodec_alloc_context3(vc);
  e->video->width = width;
  e->video->height = height;
  e->video->time_base = (AVRational){fps_den, fps_num};
  e->video->framerate = (AVRational){fps_num, fps_den};
  e->video->pix_fmt = strcmp(video_codec, "prores_ks") == 0
                          ? AV_PIX_FMT_YUV422P10LE
                          : AV_PIX_FMT_YUV420P;
  e->video->gop_size = 12 * (fps_num / fps_den > 0 ? fps_num / fps_den : 1) / 6;
  e->video->thread_count = 0;
  char value[16];
  if (strcmp(video_codec, "libsvtav1") == 0)
    snprintf(value, sizeof value, "%d", quality * 63 / 51);
  else if (strcmp(video_codec, "libvpx-vp9") == 0)
    snprintf(value, sizeof value, "%d", quality * 63 / 51);
  else
    snprintf(value, sizeof value, "%d", quality);
  if (strcmp(video_codec, "prores_ks") != 0)
    av_opt_set(e->video->priv_data, "crf", value, 0);
  if (strcmp(video_codec, "libvpx-vp9") == 0)
    av_opt_set_int(e->video, "b", 0, 0);
  if (strcmp(video_codec, "libx264") == 0 ||
      strcmp(video_codec, "libx265") == 0)
    av_opt_set(e->video->priv_data, "preset", "medium", 0);
  if (e->format->oformat->flags & AVFMT_GLOBALHEADER)
    e->video->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
  if ((r = avcodec_open2(e->video, vc, NULL)) < 0) {
    say(error, error_size, "Could not start the video encoder", r);
    goto fail;
  }
  e->video_stream = avformat_new_stream(e->format, NULL);
  avcodec_parameters_from_context(e->video_stream->codecpar, e->video);
  e->video_stream->time_base = e->video->time_base;

  if (audio_codec && *audio_codec) {
    const AVCodec *ac = avcodec_find_encoder_by_name(audio_codec);
    if (!ac) {
      say(error, error_size, "This audio codec isn't available", 0);
      goto fail;
    }
    e->audio = avcodec_alloc_context3(ac);
    e->audio->sample_rate = sample_rate;
    av_channel_layout_default(&e->audio->ch_layout, 2);
    const enum AVSampleFormat *formats = NULL;
    int count = 0;
    avcodec_get_supported_config(NULL, ac, AV_CODEC_CONFIG_SAMPLE_FORMAT, 0,
                                 (const void **)&formats, &count);
    e->audio->sample_fmt = count > 0 ? formats[0] : AV_SAMPLE_FMT_FLTP;
    for (int i = 0; i < count; i++)
      if (formats[i] == AV_SAMPLE_FMT_FLTP)
        e->audio->sample_fmt = AV_SAMPLE_FMT_FLTP;
    e->audio->time_base = (AVRational){1, sample_rate};
    if (strcmp(audio_codec, "aac") == 0 ||
        strcmp(audio_codec, "libopus") == 0 ||
        strcmp(audio_codec, "libmp3lame") == 0)
      e->audio->bit_rate = 192000;
    if (e->format->oformat->flags & AVFMT_GLOBALHEADER)
      e->audio->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    if ((r = avcodec_open2(e->audio, ac, NULL)) < 0) {
      say(error, error_size, "Could not start the audio encoder", r);
      goto fail;
    }
    e->audio_stream = avformat_new_stream(e->format, NULL);
    avcodec_parameters_from_context(e->audio_stream->codecpar, e->audio);
    e->audio_stream->time_base = e->audio->time_base;
    AVChannelLayout stereo = AV_CHANNEL_LAYOUT_STEREO;
    if (swr_alloc_set_opts2(&e->swr, &e->audio->ch_layout, e->audio->sample_fmt,
                            sample_rate, &stereo, AV_SAMPLE_FMT_FLT,
                            sample_rate, 0, NULL) < 0 ||
        swr_init(e->swr) < 0) {
      say(error, error_size, "Could not set up audio conversion", 0);
      goto fail;
    }
    e->fifo = av_audio_fifo_alloc(e->audio->sample_fmt, 2, 4096);
    e->samples = av_frame_alloc();
  }

  if (!(e->format->oformat->flags & AVFMT_NOFILE) &&
      (r = avio_open(&e->format->pb, path, AVIO_FLAG_WRITE)) < 0) {
    say(error, error_size, "Could not create the file", r);
    goto fail;
  }
  if ((r = avformat_write_header(e->format, NULL)) < 0) {
    say(error, error_size,
        "This file type can't hold the chosen codecs; try .mkv", r);
    goto fail;
  }
  e->picture = av_frame_alloc();
  e->picture->format = e->video->pix_fmt;
  e->picture->width = width;
  e->picture->height = height;
  av_frame_get_buffer(e->picture, 0);
  e->packet = av_packet_alloc();
  e->sws = sws_getContext(width, height, AV_PIX_FMT_RGBA, width, height,
                          e->video->pix_fmt, SWS_BICUBIC, NULL, NULL, NULL);
  return e;
fail:
  cut_encoder_abort(e);
  return NULL;
}

int cut_encoder_video(CutEncoder *e, const uint8_t *rgba) {
  if (av_frame_make_writable(e->picture) < 0)
    return -1;
  const uint8_t *planes[4] = {rgba};
  int strides[4] = {e->width * 4};
  sws_scale(e->sws, planes, strides, 0, e->height, e->picture->data,
            e->picture->linesize);
  e->picture->pts = e->next_video++;
  return encode(e, e->video, e->video_stream, e->picture) < 0 ? -1 : 0;
}

// Encodes whole encoder frames from the FIFO; with `flush`, also the remainder.
static int drain_audio(CutEncoder *e, int flush) {
  int size = e->audio->frame_size > 0 ? e->audio->frame_size : 1024;
  while (av_audio_fifo_size(e->fifo) >= size ||
         (flush && av_audio_fifo_size(e->fifo) > 0)) {
    int n =
        av_audio_fifo_size(e->fifo) < size ? av_audio_fifo_size(e->fifo) : size;
    av_frame_unref(e->samples);
    e->samples->nb_samples = n;
    e->samples->format = e->audio->sample_fmt;
    e->samples->sample_rate = e->audio->sample_rate;
    av_channel_layout_copy(&e->samples->ch_layout, &e->audio->ch_layout);
    if (av_frame_get_buffer(e->samples, 0) < 0)
      return -1;
    av_audio_fifo_read(e->fifo, (void **)e->samples->data, n);
    e->samples->pts = e->next_audio;
    e->next_audio += n;
    if (encode(e, e->audio, e->audio_stream, e->samples) < 0)
      return -1;
  }
  return 0;
}

int cut_encoder_audio(CutEncoder *e, const float *samples, int frames) {
  if (!e->audio)
    return 0;
  uint8_t **converted = NULL;
  if (av_samples_alloc_array_and_samples(&converted, NULL, 2, frames,
                                         e->audio->sample_fmt, 0) < 0)
    return -1;
  const uint8_t *in[1] = {(const uint8_t *)samples};
  int n = swr_convert(e->swr, converted, frames, in, frames);
  if (n > 0)
    av_audio_fifo_write(e->fifo, (void **)converted, n);
  av_freep(&converted[0]);
  av_freep(&converted);
  return n < 0 ? -1 : drain_audio(e, 0);
}

int cut_encoder_finish(CutEncoder *e) {
  int r = encode(e, e->video, e->video_stream, NULL);
  if (r >= 0 && e->audio) {
    r = drain_audio(e, 1);
    if (r >= 0)
      r = encode(e, e->audio, e->audio_stream, NULL);
  }
  if (r >= 0)
    r = av_write_trailer(e->format);
  cut_encoder_abort(e);
  return r < 0 ? -1 : 0;
}

void cut_encoder_abort(CutEncoder *e) {
  if (!e)
    return;
  if (e->format && !(e->format->oformat->flags & AVFMT_NOFILE))
    avio_closep(&e->format->pb);
  avformat_free_context(e->format);
  avcodec_free_context(&e->video);
  avcodec_free_context(&e->audio);
  av_frame_free(&e->picture);
  av_frame_free(&e->samples);
  av_packet_free(&e->packet);
  sws_freeContext(e->sws);
  swr_free(&e->swr);
  if (e->fifo)
    av_audio_fifo_free(e->fifo);
  free(e);
}

const char *cut_ffmpeg_version(void) { return av_version_info(); }

const char *cut_ffmpeg_license(void) { return avcodec_license(); }

const char *cut_ffmpeg_configuration(void) { return avcodec_configuration(); }
