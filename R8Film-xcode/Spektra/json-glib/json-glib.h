/* Minimal json-glib stand-in for the vendored spektra engine (R8Film glue, GPLv3). */
#pragma once
#include "../glib.h"

typedef enum { SF_JSON_NULL, SF_JSON_BOOL, SF_JSON_NUMBER, SF_JSON_STRING, SF_JSON_ARRAY, SF_JSON_OBJECT } sf_json_kind_t;
typedef struct JsonNode JsonNode;
typedef struct JsonArray JsonArray;
typedef struct JsonObject JsonObject;
typedef struct JsonParser JsonParser;

struct JsonArray { JsonNode **items; unsigned n, cap; };
struct JsonObject { char **keys; JsonNode **values; unsigned n, cap; };
struct JsonNode {
  sf_json_kind_t kind;
  double number;
  int boolean;
  char *string;
  JsonArray array;
  JsonObject object;
};

#define JSON_NODE_HOLDS_ARRAY(n) ((n) && (n)->kind == SF_JSON_ARRAY)
#define JSON_NODE_HOLDS_OBJECT(n) ((n) && (n)->kind == SF_JSON_OBJECT)
#define JSON_NODE_HOLDS_NULL(n) ((n) && (n)->kind == SF_JSON_NULL)
#define JSON_NODE_HOLDS_VALUE(n) ((n) && (n)->kind != SF_JSON_ARRAY && (n)->kind != SF_JSON_OBJECT && (n)->kind != SF_JSON_NULL)

JsonParser *json_parser_new(void);
gboolean json_parser_load_from_file(JsonParser *p, const char *path, GError **err);
JsonNode *json_parser_get_root(JsonParser *p);

gboolean json_node_is_null(JsonNode *n);
JsonArray *json_node_get_array(JsonNode *n);
JsonObject *json_node_get_object(JsonNode *n);
double json_node_get_double(JsonNode *n);
const char *json_node_get_string(JsonNode *n);

guint json_array_get_length(JsonArray *a);
JsonNode *json_array_get_element(JsonArray *a, guint i);
JsonArray *json_array_get_array_element(JsonArray *a, guint i);
JsonObject *json_array_get_object_element(JsonArray *a, guint i);
double json_array_get_double_element(JsonArray *a, guint i);

gboolean json_object_has_member(JsonObject *o, const char *key);
JsonNode *json_object_get_member(JsonObject *o, const char *key);
JsonObject *json_object_get_object_member(JsonObject *o, const char *key);
JsonArray *json_object_get_array_member(JsonObject *o, const char *key);
const char *json_object_get_string_member(JsonObject *o, const char *key);
double json_object_get_double_member(JsonObject *o, const char *key);
long long json_object_get_int_member(JsonObject *o, const char *key);
gboolean json_object_get_boolean_member(JsonObject *o, const char *key);
GList *json_object_get_members(JsonObject *o);
