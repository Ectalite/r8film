/* R8Film glue for the vendored spektra engine: just enough GLib / json-glib /
   darktable to build spektra_sim.c and spektra_core.c. GPLv3, like the engine. */
#include "glib.h"
#include "json-glib/json-glib.h"
#include "common/gaussian.h"
#include <ctype.h>
#include <math.h>

/* ------------------------------------------------------------------ glib -- */

void g_list_free(GList *list)
{
  while(list) { GList *n = list->next; free(list); list = n; }
}

void g_clear_error(GError **err)
{
  if(err && *err) { free((*err)->message); free(*err); *err = NULL; }
}

char *g_strdup(const char *s)
{
  if(!s) return NULL;
  const size_t n = strlen(s) + 1;
  char *d = malloc(n);
  if(d) memcpy(d, s, n);
  return d;
}

size_t g_strlcpy(char *dst, const char *src, size_t size)
{
  const size_t n = strlen(src);
  if(size)
  {
    const size_t c = n < size - 1 ? n : size - 1;
    memcpy(dst, src, c);
    dst[c] = 0;
  }
  return n;
}

char *g_strdup_vprintf(const char *fmt, va_list ap)
{
  char *out = NULL;
  if(vasprintf(&out, fmt, ap) < 0) return NULL;
  return out;
}

char *g_build_filename(const char *first, ...)
{
  size_t len = 0;
  va_list ap;
  va_start(ap, first);
  for(const char *s = first; s; s = va_arg(ap, const char *)) len += strlen(s) + 1;
  va_end(ap);
  char *out = malloc(len + 1);
  if(!out) return NULL;
  out[0] = 0;
  va_start(ap, first);
  for(const char *s = first; s; s = va_arg(ap, const char *))
  {
    size_t o = strlen(out);
    if(o && out[o - 1] != '/') { out[o++] = '/'; out[o] = 0; }
    strcat(out, s[0] == '/' && o ? s + 1 : s);
  }
  va_end(ap);
  return out;
}

unsigned long long g_ascii_strtoull(const char *nptr, char **endptr, unsigned base)
{
  return strtoull(nptr, endptr, (int)base);
}

unsigned g_str_hash(const void *v)
{
  unsigned h = 5381;
  for(const unsigned char *p = v; *p; p++) h = (h << 5) + h + *p;
  return h;
}

gboolean g_str_equal(const void *a, const void *b) { return strcmp(a, b) == 0; }
void g_free_func(void *p) { free(p); }

/* tiny linear-probe table: the engine stores a few dozen illuminants/filters */
struct GHashTable { char **keys; void **values; unsigned n, cap; };

GHashTable *g_hash_table_new_full_(GHashFunc h, GEqualFunc e, GDestroyNotify kd, GDestroyNotify vd)
{
  (void)h; (void)e; (void)kd; (void)vd;
  return calloc(1, sizeof(GHashTable));
}

void g_hash_table_insert(GHashTable *t, void *key, void *value)
{
  for(unsigned i = 0; i < t->n; i++)
    if(!strcmp(t->keys[i], key)) { free(key); free(t->values[i]); t->values[i] = value; return; }
  if(t->n == t->cap)
  {
    t->cap = t->cap ? t->cap * 2 : 16;
    t->keys = realloc(t->keys, sizeof(char *) * t->cap);
    t->values = realloc(t->values, sizeof(void *) * t->cap);
  }
  t->keys[t->n] = key;
  t->values[t->n++] = value;
}

void *g_hash_table_lookup(GHashTable *t, const void *key)
{
  if(!t || !key) return NULL;
  for(unsigned i = 0; i < t->n; i++)
    if(!strcmp(t->keys[i], key)) return t->values[i];
  return NULL;
}

void g_hash_table_destroy(GHashTable *t)
{
  if(!t) return;
  for(unsigned i = 0; i < t->n; i++) { free(t->keys[i]); free(t->values[i]); }
  free(t->keys);
  free(t->values);
  free(t);
}

/* ------------------------------------------------------------- json-glib -- */

struct JsonParser { JsonNode *root; };

static void _node_free(JsonNode *n)
{
  if(!n) return;
  if(n->kind == SF_JSON_STRING) free(n->string);
  if(n->kind == SF_JSON_ARRAY)
  {
    for(unsigned i = 0; i < n->array.n; i++) _node_free(n->array.items[i]);
    free(n->array.items);
  }
  if(n->kind == SF_JSON_OBJECT)
  {
    for(unsigned i = 0; i < n->object.n; i++) { free(n->object.keys[i]); _node_free(n->object.values[i]); }
    free(n->object.keys);
    free(n->object.values);
  }
  free(n);
}

void g_object_unref(void *object)
{
  JsonParser *p = object;
  if(!p) return;
  _node_free(p->root);
  free(p);
}

JsonParser *json_parser_new(void) { return calloc(1, sizeof(JsonParser)); }
JsonNode *json_parser_get_root(JsonParser *p) { return p ? p->root : NULL; }

typedef struct { const char *s, *end; } _cur_t;

static void _ws(_cur_t *c) { while(c->s < c->end && isspace((unsigned char)*c->s)) c->s++; }
static JsonNode *_parse(_cur_t *c, int depth);

static char *_parse_string(_cur_t *c)
{
  if(c->s >= c->end || *c->s != '"') return NULL;
  c->s++;
  size_t cap = 32, n = 0;
  char *out = malloc(cap);
  while(c->s < c->end && *c->s != '"')
  {
    char ch = *c->s++;
    if(ch == '\\' && c->s < c->end)
    {
      char e = *c->s++;
      switch(e)
      {
        case 'n': ch = '\n'; break;
        case 't': ch = '\t'; break;
        case 'r': ch = '\r'; break;
        case 'b': ch = '\b'; break;
        case 'f': ch = '\f'; break;
        case 'u':
        {
          unsigned cp = 0;
          for(int i = 0; i < 4 && c->s < c->end; i++)
          {
            const char h = *c->s++;
            cp = cp * 16 + (unsigned)(isdigit((unsigned char)h) ? h - '0' : (tolower((unsigned char)h) - 'a' + 10));
          }
          /* UTF-8 encode (BMP only; names in the pack are ASCII) */
          char buf[3];
          int len = 0;
          if(cp < 0x80) buf[len++] = (char)cp;
          else if(cp < 0x800) { buf[len++] = (char)(0xC0 | (cp >> 6)); buf[len++] = (char)(0x80 | (cp & 0x3F)); }
          else { buf[len++] = (char)(0xE0 | (cp >> 12)); buf[len++] = (char)(0x80 | ((cp >> 6) & 0x3F)); buf[len++] = (char)(0x80 | (cp & 0x3F)); }
          for(int i = 0; i < len; i++)
          {
            if(n + 2 > cap) out = realloc(out, cap *= 2);
            out[n++] = buf[i];
          }
          continue;
        }
        default: ch = e; break;
      }
    }
    if(n + 2 > cap) out = realloc(out, cap *= 2);
    out[n++] = ch;
  }
  if(c->s >= c->end) { free(out); return NULL; }
  c->s++;
  out[n] = 0;
  return out;
}

static JsonNode *_parse(_cur_t *c, int depth)
{
  if(depth > 64) return NULL;
  _ws(c);
  if(c->s >= c->end) return NULL;
  JsonNode *n = calloc(1, sizeof(JsonNode));
  const char ch = *c->s;
  if(ch == '{')
  {
    n->kind = SF_JSON_OBJECT;
    c->s++;
    _ws(c);
    if(c->s < c->end && *c->s == '}') { c->s++; return n; }
    for(;;)
    {
      _ws(c);
      char *key = _parse_string(c);
      if(!key) goto fail;
      _ws(c);
      if(c->s >= c->end || *c->s != ':') { free(key); goto fail; }
      c->s++;
      JsonNode *v = _parse(c, depth + 1);
      if(!v) { free(key); goto fail; }
      JsonObject *o = &n->object;
      if(o->n == o->cap)
      {
        o->cap = o->cap ? o->cap * 2 : 8;
        o->keys = realloc(o->keys, sizeof(char *) * o->cap);
        o->values = realloc(o->values, sizeof(JsonNode *) * o->cap);
      }
      o->keys[o->n] = key;
      o->values[o->n++] = v;
      _ws(c);
      if(c->s < c->end && *c->s == ',') { c->s++; continue; }
      if(c->s < c->end && *c->s == '}') { c->s++; return n; }
      goto fail;
    }
  }
  if(ch == '[')
  {
    n->kind = SF_JSON_ARRAY;
    c->s++;
    _ws(c);
    if(c->s < c->end && *c->s == ']') { c->s++; return n; }
    for(;;)
    {
      JsonNode *v = _parse(c, depth + 1);
      if(!v) goto fail;
      JsonArray *a = &n->array;
      if(a->n == a->cap)
      {
        a->cap = a->cap ? a->cap * 2 : 8;
        a->items = realloc(a->items, sizeof(JsonNode *) * a->cap);
      }
      a->items[a->n++] = v;
      _ws(c);
      if(c->s < c->end && *c->s == ',') { c->s++; continue; }
      if(c->s < c->end && *c->s == ']') { c->s++; return n; }
      goto fail;
    }
  }
  if(ch == '"')
  {
    n->kind = SF_JSON_STRING;
    n->string = _parse_string(c);
    if(!n->string) goto fail;
    return n;
  }
  if(!strncmp(c->s, "true", 4)) { n->kind = SF_JSON_BOOL; n->boolean = 1; c->s += 4; return n; }
  if(!strncmp(c->s, "false", 5)) { n->kind = SF_JSON_BOOL; c->s += 5; return n; }
  if(!strncmp(c->s, "null", 4)) { n->kind = SF_JSON_NULL; c->s += 4; return n; }
  /* Python's json writes NaN / Infinity for non-finite floats */
  if(!strncmp(c->s, "NaN", 3)) { n->kind = SF_JSON_NUMBER; n->number = NAN; c->s += 3; return n; }
  if(!strncmp(c->s, "Infinity", 8)) { n->kind = SF_JSON_NUMBER; n->number = INFINITY; c->s += 8; return n; }
  if(!strncmp(c->s, "-Infinity", 9)) { n->kind = SF_JSON_NUMBER; n->number = -INFINITY; c->s += 9; return n; }
  {
    char *endp = NULL;
    n->kind = SF_JSON_NUMBER;
    n->number = strtod(c->s, &endp);
    if(endp == c->s) goto fail;
    c->s = endp;
    return n;
  }
fail:
  _node_free(n);
  return NULL;
}

gboolean json_parser_load_from_file(JsonParser *p, const char *path, GError **err)
{
  FILE *f = fopen(path, "rb");
  if(!f) goto error;
  fseek(f, 0, SEEK_END);
  const long len = ftell(f);
  fseek(f, 0, SEEK_SET);
  char *buf = malloc((size_t)len + 1);
  const size_t got = buf ? fread(buf, 1, (size_t)len, f) : 0;
  fclose(f);
  if(!buf || got != (size_t)len) { free(buf); goto error; }
  buf[len] = 0;
  _cur_t c = { buf, buf + len };
  _node_free(p->root);
  p->root = _parse(&c, 0);
  free(buf);
  if(p->root) return TRUE;
error:
  if(err)
  {
    *err = calloc(1, sizeof(GError));
    (*err)->message = g_strdup("could not read or parse JSON file");
  }
  return FALSE;
}

gboolean json_node_is_null(JsonNode *n) { return !n || n->kind == SF_JSON_NULL; }
JsonArray *json_node_get_array(JsonNode *n) { return n && n->kind == SF_JSON_ARRAY ? &n->array : NULL; }
JsonObject *json_node_get_object(JsonNode *n) { return n && n->kind == SF_JSON_OBJECT ? &n->object : NULL; }
double json_node_get_double(JsonNode *n)
{
  if(!n) return 0.0;
  if(n->kind == SF_JSON_NUMBER) return n->number;
  if(n->kind == SF_JSON_BOOL) return n->boolean;
  /* json-glib returns 0 for null; the engine maps nulls to NaN itself */
  return 0.0;
}
const char *json_node_get_string(JsonNode *n) { return n && n->kind == SF_JSON_STRING ? n->string : NULL; }

guint json_array_get_length(JsonArray *a) { return a ? a->n : 0; }
JsonNode *json_array_get_element(JsonArray *a, guint i) { return a && i < a->n ? a->items[i] : NULL; }
JsonArray *json_array_get_array_element(JsonArray *a, guint i) { return json_node_get_array(json_array_get_element(a, i)); }
JsonObject *json_array_get_object_element(JsonArray *a, guint i) { return json_node_get_object(json_array_get_element(a, i)); }
double json_array_get_double_element(JsonArray *a, guint i) { return json_node_get_double(json_array_get_element(a, i)); }

JsonNode *json_object_get_member(JsonObject *o, const char *key)
{
  if(!o || !key) return NULL;
  for(unsigned i = 0; i < o->n; i++)
    if(!strcmp(o->keys[i], key)) return o->values[i];
  return NULL;
}
gboolean json_object_has_member(JsonObject *o, const char *key) { return json_object_get_member(o, key) != NULL; }
JsonObject *json_object_get_object_member(JsonObject *o, const char *key) { return json_node_get_object(json_object_get_member(o, key)); }
JsonArray *json_object_get_array_member(JsonObject *o, const char *key) { return json_node_get_array(json_object_get_member(o, key)); }
const char *json_object_get_string_member(JsonObject *o, const char *key) { return json_node_get_string(json_object_get_member(o, key)); }
double json_object_get_double_member(JsonObject *o, const char *key) { return json_node_get_double(json_object_get_member(o, key)); }
long long json_object_get_int_member(JsonObject *o, const char *key) { return (long long)json_node_get_double(json_object_get_member(o, key)); }
gboolean json_object_get_boolean_member(JsonObject *o, const char *key)
{
  JsonNode *n = json_object_get_member(o, key);
  return n && (n->kind == SF_JSON_BOOL ? n->boolean : n->kind == SF_JSON_NUMBER ? n->number != 0.0 : 0);
}
GList *json_object_get_members(JsonObject *o)
{
  GList *head = NULL, *tail = NULL;
  for(unsigned i = 0; o && i < o->n; i++)
  {
    GList *l = calloc(1, sizeof(GList));
    l->data = o->keys[i];
    l->prev = tail;
    if(tail) tail->next = l; else head = l;
    tail = l;
  }
  return head;
}

/* ------------------------------------------- darktable common/gaussian.c -- */
/* Verbatim from darktable src/common/gaussian.c (GPLv3). */

void dt_gaussian_yvv_coeffs(const float sigma,
                            float out[4])
{
  const double s = (double)sigma;
  const double q = (s >= 2.5) ? (0.98711 * s - 0.96330)
                              : (3.97156 - 4.14554 * sqrt(1.0 - 0.26891 * s));
  const double q2 = q * q, q3 = q2 * q;
  const double b0 = 1.57825 + 2.44413 * q + 1.4281 * q2 + 0.422205 * q3;
  const double b1 = 2.44413 * q + 2.85619 * q2 + 1.26661 * q3;
  const double b2 = -(1.4281 * q2 + 1.26661 * q3);
  const double b3 = 0.422205 * q3;
  out[1] = (float)(b1 / b0);
  out[2] = (float)(b2 / b0);
  out[3] = (float)(b3 / b0);
  out[0] = (float)(1.0 - (b1 + b2 + b3) / b0);
}

int dt_gaussian_kernel_1d(const float sigma,
                          float *const kernel,
                          const int max_radius)
{
  int radius = (int)(3.0f * sigma + 0.5f);
  if(radius < 1) radius = 1;
  if(radius > max_radius) radius = max_radius;
  double sum = 0.0;
  const double inv2s2 = 1.0 / (2.0 * (double)sigma * (double)sigma);
  for(int i = -radius; i <= radius; i++)
  {
    const double v = exp(-(double)(i * i) * inv2s2);
    kernel[i + radius] = (float)v;
    sum += v;
  }
  const float invsum = (float)(1.0 / sum);
  for(int i = 0; i < 2 * radius + 1; i++) kernel[i] *= invsum;
  return radius;
}
