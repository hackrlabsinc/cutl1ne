// Finds fields of the project table using Luau's parser, so the editor can
// change them without disturbing the rest of the file.
#include "locate.h"

#include "Luau/Ast.h"
#include "Luau/Parser.h"

#include <cstring>

using namespace Luau;

static CutPosition at(Position p) { return {p.line, p.column}; }

// `cutl1ne.project({...})` or `cutl1ne.project{...}`, or a bare `{...}` when
// `bare` is set, as it is for the file's return value.
static AstExprTable *projectTable(AstExpr *expr, bool bare) {
  if (auto table = expr->as<AstExprTable>())
    return bare ? table : nullptr;
  auto call = expr->as<AstExprCall>();
  if (!call || call->args.size < 1)
    return nullptr;
  auto index = call->func->as<AstExprIndexName>();
  if (!index || std::strcmp(index->index.value, "project") != 0)
    return nullptr;
  auto global = index->expr->as<AstExprGlobal>();
  if (!global || std::strcmp(global->name.value, "cutl1ne") != 0)
    return nullptr;
  return call->args.data[0]->as<AstExprTable>();
}

static AstExprTable *findProject(AstStatBlock *root) {
  for (AstStat *stat : root->body) {
    if (auto ret = stat->as<AstStatReturn>(); ret && ret->list.size > 0)
      if (auto table = projectTable(ret->list.data[0], true))
        return table;
    // `local project = cutl1ne.project({...})` followed by `return project`.
    if (auto local = stat->as<AstStatLocal>(); local && local->values.size > 0)
      if (auto table = projectTable(local->values.data[0], false))
        return table;
  }
  return nullptr;
}

static CutTable describe(AstExprTable *table) {
  CutTable out = {};
  out.open = at(table->location.begin);
  out.close = {table->location.end.line, table->location.end.column - 1};
  out.has_items = table->items.size > 0;
  if (out.has_items) {
    const AstExprTable::Item &first = table->items.data[0];
    const AstExprTable::Item &last = table->items.data[table->items.size - 1];
    out.first =
        at(first.key ? first.key->location.begin : first.value->location.begin);
    out.last_end = at(last.value->location.end);
  }
  return out;
}

extern "C" void cut_locate_field(const char *source, size_t size,
                                 const char *name, CutField *out) {
  std::memset(out, 0, sizeof *out);
  Allocator allocator;
  AstNameTable names(allocator);
  ParseResult result = Parser::parse(source, size, names, allocator);
  if (!result.errors.empty()) {
    out->status = CUT_PARSE_ERROR;
    out->error_at = at(result.errors[0].getLocation().begin);
    std::strncpy(out->error, result.errors[0].getMessage().c_str(),
                 sizeof out->error - 1);
    return;
  }
  AstExprTable *project = findProject(result.root);
  if (!project) {
    out->status = CUT_NO_PROJECT;
    return;
  }
  out->project = describe(project);
  const size_t length = std::strlen(name);
  for (const AstExprTable::Item &item : project->items) {
    auto key = item.key ? item.key->as<AstExprConstantString>() : nullptr;
    if (item.kind != AstExprTable::Item::Kind::Record || !key ||
        key->value.size != length ||
        std::memcmp(key->value.data, name, length) != 0)
      continue;
    out->present = 1;
    out->key = at(item.key->location.begin);
    out->value_begin = at(item.value->location.begin);
    out->value_end = at(item.value->location.end);
    if (auto table = item.value->as<AstExprTable>()) {
      out->literal = 1;
      out->value = describe(table);
    }
    break;
  }
  out->status = CUT_FOUND;
}
