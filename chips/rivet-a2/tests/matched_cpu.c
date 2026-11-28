#define _POSIX_C_SOURCE 200809L
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#if __has_include(<openssl/evp.h>)
#include <openssl/evp.h>
#else
/* The managed host ships the OpenSSL 3 runtime but not its development headers. */
typedef struct evp_cipher_ctx_st EVP_CIPHER_CTX;
typedef struct evp_cipher_st EVP_CIPHER;
typedef struct engine_st ENGINE;
extern EVP_CIPHER_CTX *EVP_CIPHER_CTX_new(void);
extern void EVP_CIPHER_CTX_free(EVP_CIPHER_CTX *);
extern const EVP_CIPHER *EVP_aes_128_gcm(void);
extern int EVP_CipherInit_ex(EVP_CIPHER_CTX *, const EVP_CIPHER *, ENGINE *,
                            const unsigned char *, const unsigned char *, int);
extern int EVP_CipherUpdate(EVP_CIPHER_CTX *, unsigned char *, int *, const unsigned char *, int);
extern int EVP_CipherFinal_ex(EVP_CIPHER_CTX *, unsigned char *, int *);
extern int EVP_CIPHER_CTX_ctrl(EVP_CIPHER_CTX *, int, int, void *);
extern const char *OpenSSL_version(int);
#define EVP_CTRL_GCM_GET_TAG 0x10
#define EVP_CTRL_GCM_SET_TAG 0x11
#define OPENSSL_VERSION 0
#endif

#if __has_include(<lz4.h>)
#include <lz4.h>
#else
extern int LZ4_decompress_safe(const char *, char *, int, int);
extern const char *LZ4_versionString(void);
#endif

enum { MAX_PLAIN = 131072, MAX_RECORD = MAX_PLAIN + MAX_PLAIN / 255 + 96 };
typedef uint8_t u8;
static uint32_t crc_table[256];
static int slots[4096];
static u8 coded[MAX_RECORD], scratch[MAX_RECORD], record[MAX_RECORD];
static EVP_CIPHER_CTX *ctx;

struct times {
    uint64_t seal_ns, open_ns, seal_bytes, open_bytes, seals, opens, descriptor_rejections;
};

static void check(int ok, const char *message)
{
    if (!ok) {
        fprintf(stderr, "%s\n", message);
        exit(1);
    }
}

static uint64_t now(void)
{
    struct timespec t;
    check(clock_gettime(CLOCK_MONOTONIC, &t) == 0, "clock_gettime failed");
    return (uint64_t)t.tv_sec * 1000000000 + (uint64_t)t.tv_nsec;
}

static uint32_t get32(const u8 *p)
{
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static void put32(u8 *p, uint32_t n)
{
    for (int j = 0; j < 4; ++j) p[j] = (u8)(n >> (8 * j));
}

static uint32_t crc32c(const u8 *p, size_t n)
{
    uint32_t crc = UINT32_MAX;
    while (n--) crc = (crc >> 8) ^ crc_table[(crc ^ *p++) & 255];
    return ~crc;
}

static u8 *length_ext(u8 *p, size_t len)
{
    if (len >= 15) {
        len -= 15;
        while (len >= 255) {
            *p++ = 255;
            len -= 255;
        }
        *p++ = (u8)len;
    }
    return p;
}

static size_t canonical_lz4(const u8 *src, size_t n)
{
    for (size_t j = 0; j < 4096; ++j) slots[j] = -1;
    size_t i = 0, anchor = 0;
    u8 *out = coded;
    while (i + 12 <= n) {
        uint32_t prefix = get32(src + i);
        size_t hash = (uint32_t)(prefix * UINT32_C(0x9e3779b1)) >> 20;
        int ref = slots[hash];
        slots[hash] = (int)i;
        if (ref < 0 || i - (size_t)ref > 65535 || prefix != get32(src + ref)) {
            ++i;
            continue;
        }
        size_t match = 4;
        while (i + match + 5 < n && src[i + match] == src[ref + match]) ++match;
        size_t literals = i - anchor, tail = match - 4, offset = i - (size_t)ref;
        *out++ = (u8)((literals < 15 ? literals : 15) * 16 + (tail < 15 ? tail : 15));
        out = length_ext(out, literals);
        memcpy(out, src + anchor, literals);
        out += literals;
        *out++ = (u8)offset;
        *out++ = (u8)(offset >> 8);
        out = length_ext(out, tail);
        i += match;
        anchor = i;
    }
    size_t len = n - anchor;
    *out++ = (u8)((len < 15 ? len : 15) * 16);
    out = length_ext(out, len);
    memcpy(out, src + anchor, len);
    return (size_t)(out + len - coded);
}

static int gcm(int seal, const u8 *key, const u8 *header, const u8 *aad, int an,
               const u8 *src, int n, u8 *output, u8 *tag)
{
    int amount, rest;
    check(EVP_CipherInit_ex(ctx, EVP_aes_128_gcm(), NULL, key, header + 24, seal) == 1
          && EVP_CipherUpdate(ctx, NULL, &amount, header, 64) == 1
          && EVP_CipherUpdate(ctx, NULL, &amount, aad, an) == 1
          && EVP_CipherUpdate(ctx, output, &amount, src, n) == 1 && amount == n,
          "OpenSSL EVP setup/update failed");
    if (!seal)
        check(EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, 16, tag) == 1, "EVP set tag failed");
    int ok = EVP_CipherFinal_ex(ctx, output + n, &rest);
    if (!seal && ok != 1) return 0;
    check(ok == 1 && rest == 0, "EVP finalization failed");
    if (seal)
        check(EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, 16, tag) == 1, "EVP get tag failed");
    return 1;
}

static uint32_t seal_record(const u8 *key, const u8 *nonce, const u8 *aad, uint32_t an,
                            const u8 *plain, uint32_t n)
{
    uint32_t k = (uint32_t)canonical_lz4(plain, n);
    int raw = k >= n;
    if (raw) k = n;
    memset(record, 0, 64);
    memcpy(record, "RVA2\1", 5);
    record[5] = (u8)raw;
    record[6] = 64;
    put32(record + 8, n);
    put32(record + 12, k);
    put32(record + 16, an);
    put32(record + 20, crc32c(plain, n));
    memcpy(record + 24, nonce, 12);
    gcm(1, key, record, aad, (int)an, raw ? plain : coded, (int)k, record + 64, record + 64 + k);
    return k + 80;
}

static int open_record(const u8 *key, const u8 *aad, uint32_t an, uint32_t bytes, uint32_t cap,
                       u8 *out, uint32_t *len, uint32_t *crc)
{
    *len = *crc = 0;
    if (bytes < 80 || memcmp(record, "RVA2\1", 5) != 0 || record[5] > 1 || record[6] != 64
            || record[7] != 0 || memcmp(record + 36, (u8[28]){0}, 28) != 0) return 1;
    uint32_t n = get32(record + 8), k = get32(record + 12);
    if (n > MAX_PLAIN || n > cap || k != bytes - 80 || get32(record + 16) != an
            || (record[5] ? k != n : k > n + n / 255 + 16)) return 1;
    if (!gcm(0, key, record, aad, (int)an, record + 64, (int)k, coded, record + 64 + k)) return 3;
    const u8 *plain = coded;
    if (!record[5]) {
        if (LZ4_decompress_safe((const char *)coded, (char *)scratch, (int)k, (int)n) != (int)n)
            return 4;
        plain = scratch;
    }
    uint32_t actual = crc32c(plain, n);
    if (actual != get32(record + 20)) return 5;
    *len = n;
    *crc = actual;
    memcpy(out, plain, n);
    return 0;
}

static void result(u8 *p, unsigned code, uint32_t length, uint32_t crc)
{
    put32(p, (code << 8) | 2 | (code == 3 ? 32 : code == 4 ? 128 : code == 5 ? 64 : 0));
    put32(p + 4, length);
    put32(p + 8, crc);
    put32(p + 12, (length + 63) / 64);
}

static size_t execute(const u8 *input, size_t size, u8 *out, size_t out_cap,
                      const u8 *expected, struct times *t)
{
    const u8 *limit = input + size;
    size_t total = 0, steps = 0;
    while (input != limit) {
        check((size_t)(limit - input) >= 56, "truncated workload header");
        uint32_t mode = get32(input), guard = get32(input + 4), change = get32(input + 8);
        uint32_t an = get32(input + 12), n = get32(input + 16), k = get32(input + 20);
        uint32_t cap = get32(input + 24);
        const u8 *key = input + 28, *iv = input + 44, *aad = input + 56;
        check(mode <= 1 && guard <= 5 && change <= 4 && an <= 1024 && n <= MAX_PLAIN
              && k <= MAX_RECORD && cap <= MAX_PLAIN && (size_t)(limit - aad) >= an + n + k,
              "invalid matched workload input length or mode");
        const u8 *plain = aad + an;
        input = plain + n + k;
        unsigned code = 0;
        uint32_t len = 0, crc = 0;
        size_t start = total;
        if (guard) {
            code = guard == 5 ? 2 : 1;
            if (t) ++t->descriptor_rejections;
        } else {
            if (mode == 0) {
                uint64_t begin = t ? now() : 0;
                k = seal_record(key, iv, aad, an, plain, n);
                if (t) {
                    t->seal_ns += now() - begin;
                    t->seal_bytes += n;
                    ++t->seals;
                }
                check(total + 16 + k <= out_cap, "SEAL exceeded expected byte budget");
                result(out + total, 0, k, get32(record + 20));
                memcpy(out + total + 16, record, k);
                total += 16 + k;
            } else {
                memcpy(record, plain + n, k);
            }
            u8 aad_changed[1024];
            if (change == 4) {
                check(an != 0, "missing AAD to mutate");
                memcpy(aad_changed, aad, an);
                aad_changed[0] ^= 1;
                aad = aad_changed;
            } else if (change != 0) {
                check(k >= 80, "missing record bytes to mutate");
                record[change == 1 ? k - 1 : change == 2 ? 64 : 20] ^= 1;
            }
            check(total + 17 + cap <= out_cap, "UNSEAL exceeded expected byte budget");
            uint64_t begin = t ? now() : 0;
            code = (unsigned)open_record(key, aad, an, k, cap, out + total + 16, &len, &crc);
            if (t) {
                t->open_ns += now() - begin;
                t->open_bytes += k;
                ++t->opens;
            }
        }
        check(total + 17 + cap <= out_cap, "destination exceeded expected byte budget");
        result(out + total, code, len, crc);
        memset(out + total + 16 + len, 0xa7, cap + 1 - len);
        total += 17 + cap;
        if (expected && memcmp(out + start, expected + start, total - start) != 0) {
            size_t i = start;
            while (out[i] == expected[i]) ++i;
            fprintf(stderr, "CPU byte mismatch at step %zu byte %zu (expected %02x, got %02x)\n",
                    steps, i - start, expected[i], out[i]);
            exit(1);
        }
        ++steps;
    }
    check(total == out_cap, "matched output length differs");
    return steps;
}

static u8 *load(const char *name, size_t *size)
{
    FILE *f = fopen(name, "rb");
    check(f && fseek(f, 0, SEEK_END) == 0, "cannot open workload input");
    long length = ftell(f);
    check(length > 0 && fseek(f, 0, SEEK_SET) == 0, "cannot size workload input");
    *size = (size_t)length;
    u8 *data = malloc(*size);
    check(data && fread(data, 1, *size, f) == *size && fclose(f) == 0, "cannot read workload input");
    return data;
}

int main(int argc, char **argv)
{
    check(argc == 3, "usage: matched_cpu INPUT EXPECTED");
    uint64_t start = now();
    size_t size, out_size;
    u8 *input = load(argv[1], &size);
    u8 *expected = load(argv[2], &out_size);
    u8 *actual = malloc(out_size);
    ctx = EVP_CIPHER_CTX_new();
    check(actual && ctx, "CPU setup allocation failed");
    for (unsigned i = 0; i < 256; ++i) {
        uint32_t c = i;
        for (int bit = 0; bit < 8; ++bit) c = (c >> 1) ^ ((c & 1) ? 0x82f63b78u : 0);
        crc_table[i] = c;
    }
    uint64_t setup = now() - start;
    size_t steps = execute(input, size, actual, out_size, expected, NULL);
    struct times t = {0};
    enum { REPEATS = 8 };
    start = now();
    for (int i = 0; i < REPEATS; ++i) execute(input, size, actual, out_size, NULL, &t);
    uint64_t steady = now() - start;
    check(memcmp(actual, expected, out_size) == 0, "CPU steady-state output changed after timing");
    printf("{\"openssl\":\"%s\",\"lz4\":\"%s\",\"setup_ns\":%" PRIu64
           ",\"steady_ns\":%" PRIu64 ",\"steps\":%zu,\"bytes_compared\":%zu,\"repeats\":%d"
           ",\"seal\":{\"ns\":%" PRIu64 ",\"jobs\":%" PRIu64 ",\"bytes\":%" PRIu64 "}"
           ",\"unseal\":{\"ns\":%" PRIu64 ",\"jobs\":%" PRIu64 ",\"bytes\":%" PRIu64 "}"
           ",\"descriptor_rejections\":%" PRIu64 "}\n",
           OpenSSL_version(OPENSSL_VERSION), LZ4_versionString(), setup, steady, steps, out_size, REPEATS,
           t.seal_ns, t.seals, t.seal_bytes, t.open_ns, t.opens, t.open_bytes, t.descriptor_rejections);
    EVP_CIPHER_CTX_free(ctx);
    free(input);
    free(expected);
    free(actual);
    return 0;
}
