/* Minimal GLib stand-in for the vendored spektra engine (R8Film glue, GPLv3). */
#pragma once
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <stdint.h>
#include <stdarg.h>
#include <stdatomic.h>

typedef int gboolean;
typedef int gint;
typedef unsigned int guint;
typedef char gchar;
typedef size_t gsize;
typedef void *gpointer;
typedef const void *gconstpointer;
#ifndef TRUE
#define TRUE 1
#define FALSE 0
#endif

typedef struct GList { void *data; struct GList *next; struct GList *prev; } GList;
void g_list_free(GList *list);

typedef struct GError { int code; char *message; } GError;
void g_clear_error(GError **err);

#define g_free(p) free((void *)(p))
#define g_new(type, n) ((type *)malloc(sizeof(type) * (size_t)(n)))
#define g_new0(type, n) ((type *)calloc((size_t)(n), sizeof(type)))
#define g_malloc0(n) calloc(1, (size_t)(n))
#define g_malloc(n) malloc((size_t)(n))
char *g_strdup(const char *s);
size_t g_strlcpy(char *dst, const char *src, size_t size);
char *g_strdup_vprintf(const char *fmt, va_list ap);
char *g_build_filename(const char *first, ...);
unsigned long long g_ascii_strtoull(const char *nptr, char **endptr, unsigned base);
#define g_warning(...) do { fprintf(stderr, "[spektra] " __VA_ARGS__); fputc('\n', stderr); } while(0)

#define g_atomic_int_inc(p) atomic_fetch_add_explicit((_Atomic int *)(p), 1, memory_order_relaxed)
#define g_atomic_int_dec_and_test(p) (atomic_fetch_sub_explicit((_Atomic int *)(p), 1, memory_order_acq_rel) == 1)

/* string-keyed hash table (only what the engine uses) */
typedef unsigned (*GHashFunc)(const void *);
typedef gboolean (*GEqualFunc)(const void *, const void *);
typedef void (*GDestroyNotify)(void *);
typedef struct GHashTable GHashTable;
unsigned g_str_hash(const void *v);
gboolean g_str_equal(const void *a, const void *b);
void g_free_func(void *p);
GHashTable *g_hash_table_new_full_(GHashFunc h, GEqualFunc e, GDestroyNotify kd, GDestroyNotify vd);
#define g_hash_table_new_full(h, e, kd, vd) g_hash_table_new_full_((h), (e), g_free_func, g_free_func)
void g_hash_table_insert(GHashTable *t, void *key, void *value);
void *g_hash_table_lookup(GHashTable *t, const void *key);
void g_hash_table_destroy(GHashTable *t);

void g_object_unref(void *object); /* JsonParser only */
