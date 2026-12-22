// 仅读取 GGUF 元数据，不分配权重或创建推理上下文。
#include "ITXLlama.h"
#include "gguf.h"

#include <stdio.h>
#include <string.h>

static uint32_t read_dimension(const struct gguf_context *meta, const char *arch,
                               const char *field, uint32_t fallback) {
    char key[96];
    snprintf(key, sizeof(key), "%s.%s", arch, field);
    int64_t id = gguf_find_key(meta, key);
    if (id < 0) return fallback;
    // 不把逐层变化的维度误当成标量。
    return gguf_get_kv_type(meta, id) == GGUF_TYPE_UINT32 ? gguf_get_val_u32(meta, id) : 0;
}

static itx_kv_layout read_layout(const struct gguf_context *meta) {
    itx_kv_layout layout = {0};
    int64_t id = gguf_find_key(meta, "general.architecture");
    if (id < 0 || gguf_get_kv_type(meta, id) != GGUF_TYPE_STRING) return layout;
    const char *arch = gguf_get_val_str(meta, id);
    bool hybrid = strcmp(arch, "qwen35") == 0 || strcmp(arch, "qwen35moe") == 0;
    if (!hybrid && strcmp(arch, "llama") && strcmp(arch, "qwen2") &&
        strcmp(arch, "qwen3") && strcmp(arch, "qwen3moe")) return layout;

    layout.trained_context = read_dimension(meta, arch, "context_length", 0);
    uint32_t layers = read_dimension(meta, arch, "block_count", 0);
    uint32_t heads = read_dimension(meta, arch, "attention.head_count", 0);
    uint32_t kv = read_dimension(meta, arch, "attention.head_count_kv", heads);
    uint32_t embd = read_dimension(meta, arch, "embedding_length", 0);
    uint32_t dim = heads && embd % heads == 0 ? embd / heads : 0;
    uint32_t k = read_dimension(meta, arch, "attention.key_length", dim);
    uint32_t v = read_dimension(meta, arch, "attention.value_length", dim);
    if (!layers || layers > 1024 || !kv || kv > 1024 || !k || !v ||
        k > 8192 || v > 8192 || k % 32 || v % 32) return layout;

    if (hybrid) {
        // 对齐 llama.cpp b12397 的 Qwen3.5 层选择顺序。
        char key[96];
        snprintf(key, sizeof(key), "%s.attention.recurrent_layers", arch);
        int64_t recurrent = gguf_find_key(meta, key);
        if (recurrent >= 0) {
            if (gguf_get_kv_type(meta, recurrent) != GGUF_TYPE_ARRAY ||
                gguf_get_arr_type(meta, recurrent) != GGUF_TYPE_BOOL ||
                gguf_get_arr_n(meta, recurrent) != layers) return layout;
            const int8_t *flags = gguf_get_arr_data(meta, recurrent);
            if (!flags) return layout;
            uint32_t full = 0;
            for (uint32_t i = 0; i < layers; ++i) full += !flags[i];
            layers = full;
        } else {
            uint32_t interval = read_dimension(meta, arch, "full_attention_interval", 4);
            if (!interval) return layout;
            layers /= interval;
        }
    }
    // 仅估算随上下文增长的注意力缓存。Q8_0 每 32 个值另有 2 字节缩放系数。
    uint64_t elements = (uint64_t)layers * kv * (k + v);
    layout.f16_bytes_per_token = elements * 2;
    layout.q8_bytes_per_token = (elements / 32) * 34;
    return layout;
}

itx_kv_layout itx_read_kv_layout(const char *path) {
    if (path == NULL || path[0] == '\0') return (itx_kv_layout){0};
    struct gguf_init_params params = { .no_alloc = true, .ctx = NULL };
    struct gguf_context *meta = gguf_init_from_file(path, params);
    if (!meta) return (itx_kv_layout){0};
    itx_kv_layout layout = read_layout(meta);
    gguf_free(meta);
    return layout;
}
