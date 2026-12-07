// Reads a media file's properties and decodes one poster frame with FFmpeg.
#include "decode.h"
#include "vector.h"

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/imgutils.h>
#include <libswscale/swscale.h>
#include <stdlib.h>
#include <string.h>

static void copy_name(char *out, size_t size, const char *name) {
  snprintf(out, size, "%s", name ? name : "");
}

// Decodes the first video frame at or after `target` (in stream time base) and
// scales it to fit max_w × max_h as RGBA. Returns NULL when nothing decodes.
static uint8_t *poster(AVFormatContext *format, int index,
                       const AVCodec *decoder, int64_t target, int max_w,
                       int max_h, int *out_w, int *out_h) {
  AVStream *stream = format->streams[index];
  AVCodecContext *codec = avcodec_alloc_context3(decoder);
  AVPacket *packet = av_packet_alloc();
  AVFrame *frame = av_frame_alloc();
  uint8_t *rgba = NULL;
  if (!codec || !packet || !frame ||
      avcodec_parameters_to_context(codec, stream->codecpar) < 0 ||
      avcodec_open2(codec, decoder, NULL) < 0)
    goto done;
  if (target > 0)
    av_seek_frame(format, index, target, AVSEEK_FLAG_BACKWARD);
  int decoded = 0;
  // Bound the work for files whose seeks land far from a keyframe.
  for (int reads = 0;
       !decoded && reads < 2000 && av_read_frame(format, packet) >= 0;
       ++reads) {
    if (packet->stream_index == index &&
        avcodec_send_packet(codec, packet) >= 0)
      while (avcodec_receive_frame(codec, frame) >= 0) {
        if (frame->pts == AV_NOPTS_VALUE || frame->pts >= target) {
          decoded = 1;
          break;
        }
      }
    av_packet_unref(packet);
  }
  if (!decoded) {
    avcodec_send_packet(codec, NULL);
    decoded = avcodec_receive_frame(codec, frame) >= 0;
  }
  if (!decoded || frame->width <= 0 || frame->height <= 0)
    goto done;
  double scale = (double)max_w / frame->width;
  if (frame->height * scale > max_h)
    scale = (double)max_h / frame->height;
  if (scale > 1)
    scale = 1;
  int w = frame->width * scale, h = frame->height * scale;
  if (w < 1)
    w = 1;
  if (h < 1)
    h = 1;
  struct SwsContext *sws =
      sws_getContext(frame->width, frame->height, frame->format, w, h,
                     AV_PIX_FMT_RGBA, SWS_BILINEAR, NULL, NULL, NULL);
  if (!sws)
    goto done;
  rgba = malloc((size_t)w * h * 4);
  if (rgba) {
    uint8_t *planes[4] = {rgba, NULL, NULL, NULL};
    int strides[4] = {w * 4, 0, 0, 0};
    sws_scale(sws, (const uint8_t *const *)frame->data, frame->linesize, 0,
              frame->height, planes, strides);
    *out_w = w;
    *out_h = h;
  }
  sws_freeContext(sws);
done:
  av_frame_free(&frame);
  av_packet_free(&packet);
  avcodec_free_context(&codec);
  return rgba;
}

int cut_is_still_format(const char *name) {
  // Picture files read through "image2", or a "_pipe" demuxer such as
  // "png_pipe". Animated GIFs have their own demuxer, and play as video.
  size_t n = strlen(name);
  return strcmp(name, "image2") == 0 ||
         (n > 5 && strcmp(name + n - 5, "_pipe") == 0);
}

int cut_is_looping_format(const char *name) {
  return strcmp(name, "gif") == 0;
}

int cut_probe(const char *path, CutMediaInfo *info, int max_w, int max_h) {
  // SVG files are drawn by nanosvg rather than read by FFmpeg.
  if (cut_is_vector_path(path))
    return cut_vector_probe(path, info, max_w, max_h);
  memset(info, 0, sizeof *info);
  av_log_set_level(AV_LOG_ERROR);
  AVFormatContext *format = NULL;
  if (avformat_open_input(&format, path, NULL, NULL) < 0)
    return -1;
  if (avformat_find_stream_info(format, NULL) < 0) {
    avformat_close_input(&format);
    return -1;
  }
  if (format->duration != AV_NOPTS_VALUE)
    info->duration_us = format->duration;

  const AVCodec *audio_decoder = NULL;
  int audio = av_find_best_stream(format, AVMEDIA_TYPE_AUDIO, -1, -1,
                                  &audio_decoder, 0);
  if (audio >= 0) {
    AVCodecParameters *p = format->streams[audio]->codecpar;
    info->has_audio = 1;
    info->channels = p->ch_layout.nb_channels;
    info->sample_rate = p->sample_rate;
    copy_name(info->audio_codec, sizeof info->audio_codec,
              avcodec_get_name(p->codec_id));
  }

  const AVCodec *video_decoder = NULL;
  int video = av_find_best_stream(format, AVMEDIA_TYPE_VIDEO, -1, -1,
                                  &video_decoder, 0);
  // Cover art in audio files is an attached picture, not video.
  if (video >= 0 &&
      !(format->streams[video]->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
    AVStream *stream = format->streams[video];
    info->has_video = 1;
    info->width = stream->codecpar->width;
    info->height = stream->codecpar->height;
    AVRational rate = stream->avg_frame_rate.num ? stream->avg_frame_rate
                                                 : stream->r_frame_rate;
    info->fps_num = rate.num;
    info->fps_den = rate.den;
    copy_name(info->video_codec, sizeof info->video_codec,
              avcodec_get_name(stream->codecpar->codec_id));
    if (cut_is_still_format(format->iformat->name)) {
      info->still = 1;
      info->duration_us = 0;
    }
    info->loops = cut_is_looping_format(format->iformat->name) &&
                  info->duration_us > 0;
    if (video_decoder && max_w > 0 && max_h > 0) {
      // A frame a tenth of the way in, capped at two seconds, avoids black
      // leaders.
      int64_t offset_us = info->duration_us / 10;
      if (offset_us > 2000000)
        offset_us = 2000000;
      int64_t start =
          stream->start_time == AV_NOPTS_VALUE ? 0 : stream->start_time;
      int64_t target =
          start + av_rescale_q(offset_us, AV_TIME_BASE_Q, stream->time_base);
      info->poster = poster(format, video, video_decoder, target, max_w, max_h,
                            &info->poster_width, &info->poster_height);
    }
  }
  avformat_close_input(&format);
  return info->has_video || info->has_audio ? 0 : -1;
}

void cut_media_free(CutMediaInfo *info) {
  free(info->poster);
  info->poster = NULL;
}
