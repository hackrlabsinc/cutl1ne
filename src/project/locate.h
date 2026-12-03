#pragma once
#include <stddef.h>

// Positions are zero-based lines and byte columns.
typedef struct {
  unsigned line, column;
} CutPosition;

typedef enum {
  CUT_FOUND = 0,
  CUT_PARSE_ERROR = 1,
  // No `return cutl1ne.project({...})` or `return {...}` at the top level.
  CUT_NO_PROJECT = 2,
} CutLocateStatus;

typedef struct {
  CutPosition open, close, last_end;
  int has_items;
  // Where the table's first item starts, for matching indentation.
  CutPosition first;
} CutTable;

typedef struct {
  CutLocateStatus status;
  // The project table.
  CutTable project;
  // Whether the field exists, and whether its value is a table literal.
  int present, literal;
  // The field's key, and its value's extent.
  CutPosition key, value_begin, value_end;
  // The value's layout when it is a table literal.
  CutTable value;
  CutPosition error_at;
  char error[160];
} CutField;

#ifdef __cplusplus
extern "C"
#endif
    void cut_locate_field(const char *source, size_t size, const char *name,
                          CutField *out);
