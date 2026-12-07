#pragma once
#include "decode.h"
#include <stdint.h>

// SVG pictures, drawn at any size by nanosvg. Each is used from one thread at
// a time; each thread opens its own.

typedef struct CutVector CutVector;

/// Whether `path` names an SVG file, by its extension.
int cut_is_vector_path(const char *path);
CutVector *cut_vector_open(const char *path);
/// The picture's own size, in pixels.
void cut_vector_size(CutVector *vector, float *width, float *height);
/// Draws all of the picture at exactly `width` x `height` RGBA, with its alpha.
/// Returns 0 on success.
int cut_vector_render(CutVector *vector, int width, int height, uint8_t *rgba);
void cut_vector_close(CutVector *vector);
/// Fills `info` for an SVG file, as cut_probe does for others: a still picture
/// of its own size, with a poster that fits max_w x max_h.
int cut_vector_probe(const char *path, CutMediaInfo *info, int max_w, int max_h);
