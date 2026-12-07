// SVG pictures through nanosvg (zlib license), pinned in build.zig.zon.
#include "vector.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#define NANOSVG_IMPLEMENTATION
#include "nanosvg.h"
#define NANOSVGRAST_IMPLEMENTATION
#include "nanosvgrast.h"

struct CutVector {
  NSVGimage *image;
  NSVGrasterizer *rasterizer;
};

int cut_is_vector_path(const char *path) {
  size_t n = strlen(path);
  return n > 4 && strcasecmp(path + n - 4, ".svg") == 0;
}

CutVector *cut_vector_open(const char *path) {
  CutVector *v = calloc(1, sizeof *v);
  if (!v)
    return NULL;
  // CSS pixels: 96 per inch.
  v->image = nsvgParseFromFile(path, "px", 96);
  v->rasterizer = nsvgCreateRasterizer();
  if (!v->image || !v->rasterizer || v->image->width <= 0 ||
      v->image->height <= 0) {
    cut_vector_close(v);
    return NULL;
  }
  return v;
}

void cut_vector_size(CutVector *v, float *width, float *height) {
  *width = v->image->width;
  *height = v->image->height;
}

int cut_vector_render(CutVector *v, int width, int height, uint8_t *rgba) {
  if (width <= 0 || height <= 0)
    return -1;
  memset(rgba, 0, (size_t)width * height * 4);
  // The picture keeps its shape: it's scaled to the width, and the height
  // follows within a pixel.
  float scale = (float)width / v->image->width;
  nsvgRasterize(v->rasterizer, v->image, 0, 0, scale, rgba, width, height,
                width * 4);
  return 0;
}

void cut_vector_close(CutVector *v) {
  if (!v)
    return;
  if (v->rasterizer)
    nsvgDeleteRasterizer(v->rasterizer);
  if (v->image)
    nsvgDelete(v->image);
  free(v);
}

int cut_vector_probe(const char *path, CutMediaInfo *info, int max_w,
                     int max_h) {
  memset(info, 0, sizeof *info);
  CutVector *v = cut_vector_open(path);
  if (!v)
    return -1;
  info->has_video = 1;
  info->still = 1;
  info->width = (int)ceilf(v->image->width);
  info->height = (int)ceilf(v->image->height);
  snprintf(info->video_codec, sizeof info->video_codec, "svg");
  if (max_w > 0 && max_h > 0) {
    float fit = fminf(max_w / v->image->width, max_h / v->image->height);
    int w = (int)fmaxf(1, roundf(v->image->width * fit));
    int h = (int)fmaxf(1, roundf(v->image->height * fit));
    info->poster = malloc((size_t)w * h * 4);
    if (info->poster && cut_vector_render(v, w, h, info->poster) == 0) {
      info->poster_width = w;
      info->poster_height = h;
    } else {
      free(info->poster);
      info->poster = NULL;
    }
  }
  cut_vector_close(v);
  return 0;
}
